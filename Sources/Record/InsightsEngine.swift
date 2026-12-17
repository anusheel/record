import Accelerate
import Foundation
import NaturalLanguage
import SQLite3
#if canImport(FoundationModels)
import FoundationModels
#endif

// MARK: - Strict Typed IR (Shared across macOS & iOS)

enum InsightSource: String, Codable, Sendable, CaseIterable {
    case calendar = "Calendar"
    case mail = "Mail"
    case notes = "Notes"
    case transcript = "Transcript"
}

struct InsightRecord: Sendable {
    let stableID: String
    let source: InsightSource
    let title: String
    let senderName: String?
    let attendees: [String]
    let startDate: Date?
    let endDate: Date?
    let location: String?
    let dateLabel: String
    let passageText: String
    let fullText: String
    let isRecurring: Bool
    let isSummary: Bool

    init(
        stableID: String,
        source: InsightSource,
        title: String,
        senderName: String?,
        attendees: [String],
        startDate: Date?,
        endDate: Date? = nil,
        location: String? = nil,
        dateLabel: String,
        passageText: String,
        fullText: String,
        isRecurring: Bool,
        isSummary: Bool = false
    ) {
        self.stableID = stableID
        self.source = source
        self.title = title
        self.senderName = senderName
        self.attendees = attendees
        self.startDate = startDate
        self.endDate = endDate
        self.location = location
        self.dateLabel = dateLabel
        self.passageText = passageText
        self.fullText = fullText
        self.isRecurring = isRecurring
        self.isSummary = isSummary
    }
}

struct InsightMatch: Sendable {
    let stableID: String
    let source: InsightSource
    let title: String
    let detail: String
    let subject: String
    let senderName: String?
    let dateLabel: String
    let fullText: String
}

// MARK: - Unified On-Device Insights Engine V3
// Pipeline:
//   S1 Utterance Buffer -> S2 Semantic Prototype Pre-Gate (NLEmbedding + vDSP, ~5ms)
//   -> S3 Candidate-Blind NeedIR (µ-call #1, greedy, sees ONLY speech)
//   -> S4 Deterministic Calendar Fast-Paths (B3 Free/Busy Conflict + Schedule Lookup)
//         OR Targeted Hybrid Retrieval (In-Memory FTS5 BM25 + vDSP Cosine + Group IDF + Dual Summary/Transcript)
//   -> S5 Single-Candidate Extractive Verifier (µ-call #2, greedy, verbatim span FIRST)
//   -> S6 Host Grounding, Type, Novelty & Pacing Invariants

actor InsightsEngine {
    static let shared = InsightsEngine()

    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private static let stopwords: Set<String> = [
        "about", "actually", "after", "again", "all", "also", "and", "any", "are",
        "been", "but", "call", "can", "care", "could", "did", "discussed", "does",
        "earlier", "for", "from", "get", "getting", "going", "got", "had", "has",
        "have", "here", "his", "her", "how", "information", "its", "just", "know",
        "last", "let", "like", "looking", "making", "may", "maybe", "meeting",
        "more", "not", "now", "okay", "one", "our", "out", "people", "probably",
        "really", "remember", "said", "say", "see", "she", "some", "someone",
        "something", "that", "the", "their", "them", "then", "there", "these",
        "they", "thing", "things", "think", "thinking", "this", "time", "today",
        "tomorrow", "trying", "two", "very", "want", "was", "way", "week", "were",
        "what", "when", "where", "which", "who", "will", "with", "would", "yeah",
        "yes", "yesterday", "you", "your",
    ]

    // Semantic prototype bank for S2 zero-regex pre-gate (embedded once at init via NLEmbedding).
    private static let positiveNeedPrototypes: [String] = [
        "What time is my meeting with Ben today?",
        "What is on my calendar tomorrow afternoon?",
        "Where is the kickoff meeting tomorrow?",
        "Who emailed me about acquiring the company last week?",
        "What pricing did Daniel quote for the enterprise plan?",
        "What target SLA uptime did we agree on for the pilot?",
        "Blanking on the name of that partner who reached out to us.",
        "I need to pull up the confirmation number for my flight.",
        "I completely lost track of the updated launch freeze date.",
        "Trying to recall which law firm she recommended for the audit.",
        "No idea which hotel they booked for our trip.",
        "Wait, I think they quoted us forty thousand a year, right?",
        "Did she move the release deadline to October?",
        "Pretty sure they mentioned thirty five million valuation, wasn't it?",
        "We already committed to delivering the rollout by August first.",
        "The annual contract pricing is twenty five thousand dollars.",
        "Let's schedule our design review for tomorrow at four pm.",
        "Does today at three fifteen work for a quick call?",
        "Can we move that sync to Thursday afternoon at two?",
        "When did we promise to send them the final proposal?",
        "Remind me what we decided about the pricing tier.",
        "Who owns the security review action item?",
        "What address did they put on the calendar invite?",
        "Check if I have anything booked tomorrow morning.",
    ]

    private static let negativeChatPrototypes: [String] = [
        "San Francisco has been so foggy today, I need another coffee.",
        "Are you in different houses today or just different rooms?",
        "How does that even happen in enterprise software?",
        "We should definitely find time next quarter to revisit the roadmap.",
        "I really enjoyed meeting him, he is a super thoughtful guy.",
        "He wrote a great chapter about wartime leadership.",
        "She is doing an awesome job leading the launch prep.",
        "Do you think they are going to win enterprise coding this year?",
        "If they ever came back with a higher offer we would think about it.",
        "What time does your flight land tomorrow?",
        "Yesterday we spent three hours debugging the GPU kernel.",
        "I think we should raise our next round sometime next spring.",
        "So we were talking about the platform roadmap earlier.",
        "Yeah tomorrow after standup we can review the pull request.",
        "That makes total sense, let's keep iterating on the UX.",
        "How was your weekend, did you get a chance to relax?",
        "Sounds good, I will send over a draft later tonight.",
        "We are seeing strong momentum across all three customer segments.",
        "It's been a busy week with back to back demos.",
        "Let me know what you think once you have a chance to read it.",
        "Right, exactly, that is the core tradeoff we need to navigate.",
        "I agree with that direction completely.",
    ]

    private struct StoredPassage {
        let record: InsightRecord
        let parentDocID: String
        let contentHash: String
        let normVector: [Float]?
        let peopleTokens: Set<String>
        let allTokens: Set<String>
    }

    private struct NeedIR {
        enum Kind: String {
            case none
            case lookup
            case uncertainClaim
            case assertedClaim
            case proposedTime
        }
        enum AnswerType: String {
            case time, date, person, organization, amount, location, code, commitment, none
        }
        enum PreferredSource: String {
            case calendar, mail, notes, transcript, any
        }

        let quote: String
        let kind: Kind
        let answerType: AnswerType
        let preferredSource: PreferredSource
        let entities: [String]
        let timePhrase: String
        let claimedValue: String
        let question: String
    }

    private struct EvidenceVerdict {
        enum Support: String {
            case statesAnswer
            case contradictsClaim
            case partial
            case relatedOnly
            case unrelated
        }
        let evidence: String
        let answer: String
        let support: Support
    }

    /// In-memory SQLite FTS5 handle — zero private Mail/Notes/Transcript text ever written to disk.
    private nonisolated(unsafe) var db: OpaquePointer?
    private let sentenceEmbedder: NLEmbedding?
    private let posProtoVectors: [[Float]]
    private let negProtoVectors: [[Float]]
    private var passages: [String: StoredPassage] = [:]
    private var vectorCache: [UInt64: [Float]] = [:] // contentHash64 -> L2-normalized 512-dim vector (cross-device shareable, zero plaintext)
    private var tokenIDF: [String: Double] = [:]
    private var backgroundTokens: Set<String> = []
    private var knownNames: Set<String> = []
    private var shownStableIDs: Set<String> = []
    private var shownTitles: Set<String> = []
    private var shownAnswerKeys: Set<String> = []
    private var cardsShownCount = 0
    private var lastEvaluatedUtterance = ""
    private var recentEntities: [(name: String, at: Date)] = []
    private var lastEmittedAt: Date = .distantPast
    private var prewarmedNeedPrefix: String?
    private var prewarmedVerifyPrefix: String?
    private var currentGeneration: UInt64 = 0
    private var sessionGeneration: UInt64 = 0
    private var isAnalyzing = false

    init() {
        Self.removeLegacyOnDiskDatabase()
        self.db = Self.openInMemoryDatabase()
        let embedder = NLEmbedding.sentenceEmbedding(for: .english)
        self.sentenceEmbedder = embedder
        if let embedder {
            self.posProtoVectors = Self.positiveNeedPrototypes.compactMap { Self.normalizedVector(for: $0, using: embedder) }
            self.negProtoVectors = Self.negativeChatPrototypes.compactMap { Self.normalizedVector(for: $0, using: embedder) }
        } else {
            self.posProtoVectors = []
            self.negProtoVectors = []
        }
        if let localCache = Self.loadLocalVectorCache(expectedDim: embedder?.dimension ?? 512) {
            self.vectorCache = localCache
        }
    }

    deinit {
        if let db { sqlite3_close(db) }
    }

    // MARK: - Dual-Granularity Transcript & Summary Chunking

    static func opaqueID(for rawKey: String) -> String {
        stableHash(rawKey)
    }

    static func chunkTranscript(
        idPrefix: String,
        title: String,
        date: Date?,
        dateLabel: String,
        rawMarkdown: String
    ) -> [InsightRecord] {
        let safePrefix = opaqueID(for: idPrefix)
        let (summarySection, transcriptSection) = splitSummaryAndTranscript(rawMarkdown)
        var out: [InsightRecord] = []
        var part = 0

        // 1. High-density Summary chunks (boosted in retrieval for clean decisions/commitments/numbers).
        if let summaryRaw = summarySection {
            let cleanSummary = stripMarkup(summaryRaw)
            for slice in sliceText(cleanSummary, maxChars: 440, overlapChars: 60, maxChunks: 24) {
                out.append(InsightRecord(
                    stableID: "Transcript:\(safePrefix)#s\(part)",
                    source: .transcript,
                    title: title,
                    senderName: nil,
                    attendees: [],
                    startDate: date,
                    dateLabel: dateLabel,
                    passageText: slice,
                    fullText: slice,
                    isRecurring: false,
                    isSummary: true
                ))
                part += 1
            }
        }

        // 2. Verbatim Transcript windows (preserves exact numbers/quotes omitted from summaries).
        let cleanTranscript = stripMarkup(transcriptSection)
        let slices = sliceText(cleanTranscript, maxChars: 520, overlapChars: 100, maxChunks: 96)
        for slice in slices {
            out.append(InsightRecord(
                stableID: "Transcript:\(safePrefix)#p\(part)",
                source: .transcript,
                title: title,
                senderName: nil,
                attendees: [],
                startDate: date,
                dateLabel: dateLabel,
                passageText: slice,
                fullText: slice,
                isRecurring: false,
                isSummary: false
            ))
            part += 1
        }
        return out
    }

    private static func splitSummaryAndTranscript(_ raw: String) -> (summary: String?, transcript: String) {
        let lines = raw.components(separatedBy: .newlines)
        var summaryLines: [String] = []
        var transcriptLines: [String] = []
        enum Mode { case preamble, summary, transcript }
        var mode: Mode = .preamble

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("## ") {
                let heading = trimmed.dropFirst(3).lowercased()
                if heading.contains("summary") || heading.contains("notes") || heading.contains("action") || heading.contains("overview") {
                    mode = .summary
                    continue
                } else if heading.contains("transcript") {
                    mode = .transcript
                    continue
                }
            }
            switch mode {
            case .summary: summaryLines.append(line)
            case .transcript, .preamble: transcriptLines.append(line)
            }
        }

        let sumStr = summaryLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        let transStr = transcriptLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return (sumStr.count >= 24 ? sumStr : nil, transStr)
    }

    private static func sliceText(_ clean: String, maxChars: Int, overlapChars: Int, maxChunks: Int) -> [String] {
        guard clean.count >= 24 else { return [] }
        if clean.count <= maxChars { return [clean] }
        var out: [String] = []
        var idx = clean.startIndex
        while idx < clean.endIndex && out.count < maxChunks {
            let limit = clean.index(idx, offsetBy: maxChars, limitedBy: clean.endIndex) ?? clean.endIndex
            var end = limit
            if end < clean.endIndex,
               let boundary = clean[idx..<limit].lastIndex(where: { $0 == "\n" || $0 == "." }),
               clean.distance(from: idx, to: boundary) > maxChars / 2 {
                end = clean.index(after: boundary)
            }
            let slice = String(clean[idx..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
            if slice.count >= 24 { out.append(slice) }
            if end >= clean.endIndex { break }
            let back = clean.index(end, offsetBy: -overlapChars, limitedBy: idx) ?? idx
            idx = back > idx ? back : end
        }
        return out
    }

    static func stripMarkup(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: #"(?m)^\[live\]\s*\*\*[^*]+:\*\*\s*"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"(?m)^\[[0-9:]+\]\s*\*\*[^*]+:\*\*\s*"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"(?m)^#{1,6}\s+.*$"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"(?m)^.*(?:Workspace:|ID:\s*`?[0-9a-f-]{6,}).*$"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\b\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z?\b"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\*\*([^*]+)\*\*"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Session Lifecycle & Atomic Transactional Indexing

    func beginGeneration() -> UInt64 {
        currentGeneration &+= 1
        return currentGeneration
    }

    func resetSession(existingStableIDs: [String] = [], existingTitles: [String] = []) {
        sessionGeneration &+= 1
        shownStableIDs = Set(existingStableIDs)
        shownTitles = Set(existingTitles.map { $0.lowercased() })
        shownAnswerKeys = []
        cardsShownCount = existingStableIDs.count
        lastEvaluatedUtterance = ""
        recentEntities = []
        lastEmittedAt = .distantPast
    }

    static func contentHash64(title: String, passageText: String) -> UInt64 {
        stableHash64("\(title)|\(passageText.prefix(200))")
    }

    @discardableResult
    func replaceAllSources(
        generation: UInt64,
        mail: [InsightRecord],
        notes: [InsightRecord],
        calendar: [InsightRecord],
        transcripts: [InsightRecord],
        importedVectorData: Data? = nil
    ) -> Bool {
        guard generation == currentGeneration else { return false }
        let all = mail + notes + calendar + transcripts
        guard replaceSQLiteSnapshot(with: all) else { return false }

        // Merge Mac-precomputed Float16 vectors ONLY after verifying generation (prevents cancelled/purged repopulation).
        let oldCacheKeys = Set(vectorCache.keys)
        var lookupCache = vectorCache
        if let importedVectorData, !importedVectorData.isEmpty {
            let expectedDim = sentenceEmbedder?.dimension ?? 512
            let decoded = Self.decodeFloat16Vectors(importedVectorData, expectedDim: expectedDim)
            for (k, v) in decoded where lookupCache[k] == nil {
                lookupCache[k] = v
            }
        }

        // Prioritize fresh NLEmbedding vectors for Mail, Notes, Calendar, and Summary chunks.
        // Mac precomputes up to 1,200 vectors offline; iPhone loads precomputed Float16 vectors in <10ms.
        let prioritized = all.sorted { a, b in
            let pa = (a.source != .transcript || a.isSummary) ? 1 : 0
            let pb = (b.source != .transcript || b.isSummary) ? 1 : 0
            if pa != pb { return pa > pb }
            return (a.startDate ?? .distantPast) > (b.startDate ?? .distantPast)
        }
        #if os(iOS)
        let freshBudget = 200
        #else
        let freshBudget = 1_200
        #endif
        let embedBudgetIDs = Set(prioritized.prefix(freshBudget).map(\.stableID))

        var nextPassages: [String: StoredPassage] = [:]
        nextPassages.reserveCapacity(all.count)
        var nextCache: [UInt64: [Float]] = [:]
        nextCache.reserveCapacity(min(all.count, 1_200))
        var computedFresh = 0

        for rec in all {
            let peopleStr = ([rec.senderName].compactMap { $0 } + rec.attendees).joined(separator: " ")
            let parentID = Self.parentDocumentID(for: rec)
            let cHash64 = Self.contentHash64(title: rec.title, passageText: rec.passageText)
            let cHash = String(cHash64, radix: 16)
            let vec: [Float]?
            if let cached = lookupCache[cHash64] {
                vec = cached
            } else if embedBudgetIDs.contains(rec.stableID), let embedder = sentenceEmbedder {
                vec = Self.normalizedVector(for: "\(rec.title). \(rec.passageText.prefix(200))", using: embedder)
                if vec != nil { computedFresh += 1 }
            } else {
                vec = nil
            }
            if let vec { nextCache[cHash64] = vec }
            let allToks = Self.tokenize("\(rec.title) \(peopleStr) \(rec.location ?? "") \(rec.passageText)")
            nextPassages[rec.stableID] = StoredPassage(
                record: rec,
                parentDocID: parentID,
                contentHash: cHash,
                normVector: vec,
                peopleTokens: Self.tokenize(peopleStr),
                allTokens: allToks
            )
        }
        passages = nextPassages
        vectorCache = nextCache
        if computedFresh > 0 || Set(nextCache.keys) != oldCacheKeys {
            Self.saveLocalVectorCache(nextCache)
        }
        rebuildCorpusStatistics()
        return true
    }

    /// Snapshots cached vectors for the caller to consent-filter & encode synchronously inside its publication lock.
    func snapshotVectors(for hashes: Set<UInt64>) -> [UInt64: [Float]] {
        var out: [UInt64: [Float]] = [:]
        out.reserveCapacity(hashes.count)
        for h in hashes {
            if let v = vectorCache[h] { out[h] = v }
        }
        return out
    }

    /// Deterministically encodes a pre-filtered subset of L2-normalized vectors as compact IEEE-754 Float16 binary ("VE01").
    nonisolated static func encodeFloat16VectorSubset(_ map: [UInt64: [Float]], maxEntries: Int = 1_500) -> Data {
        encodeFloat16Vectors(map, maxEntries: maxEntries)
    }

    /// Bounded read helper (caps allocation at 1.6 MB) before importing any vector binary from iCloud or local cache.
    nonisolated static func readBoundedVectorFile(at url: URL) -> Data? {
        let maxBytes = 1_600_000
        if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > maxBytes {
            return nil
        }
        guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }
        guard let data = try? fh.read(upToCount: maxBytes + 1), data.count <= maxBytes else { return nil }
        return data
    }

    func purgeAll() {
        currentGeneration &+= 1
        sessionGeneration &+= 1
        passages.removeAll()
        vectorCache.removeAll()
        tokenIDF.removeAll()
        backgroundTokens.removeAll()
        knownNames.removeAll()
        Self.removeLocalVectorCache()
        if let db { sqlite3_exec(db, "DELETE FROM passages_fts;", nil, nil, nil) }
    }

    func removeTranscript(rawKey: String) {
        currentGeneration &+= 1
        let prefix = "Transcript:\(Self.opaqueID(for: rawKey))#"
        let toRemove = passages.keys.filter { $0.hasPrefix(prefix) }
        if toRemove.isEmpty && passages.isEmpty {
            // Deleted before passages were loaded: clear disk cache so deleted recording vectors cannot reload.
            vectorCache.removeAll()
            Self.removeLocalVectorCache()
        } else {
            for k in toRemove {
                if let removed = passages.removeValue(forKey: k),
                   let h = UInt64(removed.contentHash, radix: 16) {
                    vectorCache.removeValue(forKey: h)
                }
            }
            if !toRemove.isEmpty {
                Self.saveLocalVectorCache(vectorCache)
            }
        }
        deleteSQLiteByExactPrefix(prefix)
        rebuildCorpusStatistics()
    }

    func prewarmModel() async {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, iOS 26.0, *) {
            let model = SystemLanguageModel(guardrails: .permissiveContentTransformations)
            guard model.isAvailable else { return }
            let needPrefix = Self.needInstructions()
            if prewarmedNeedPrefix != needPrefix {
                LanguageModelSession(model: model, instructions: needPrefix).prewarm()
                prewarmedNeedPrefix = needPrefix
            }
            let verifyPrefix = Self.verifyInstructions()
            if prewarmedVerifyPrefix != verifyPrefix {
                LanguageModelSession(model: model, instructions: verifyPrefix).prewarm()
                prewarmedVerifyPrefix = verifyPrefix
            }
        }
        #endif
    }

    // MARK: - End-to-End V3 Pipeline

    func analyze(
        liveText: String,
        enabledSources: Set<InsightSource>,
        existingIDs: [String] = [],
        existingTitles: [String] = []
    ) async -> InsightMatch? {
        #if canImport(FoundationModels)
        guard #available(macOS 26.0, iOS 26.0, *) else { return nil }
        guard SystemLanguageModel(guardrails: .permissiveContentTransformations).isAvailable else { return nil }
        #else
        return nil
        #endif

        guard !isAnalyzing, !enabledSources.isEmpty, !passages.isEmpty else { return nil }

        for id in existingIDs { shownStableIDs.insert(id) }
        for t in existingTitles { shownTitles.insert(t.lowercased()) }

        // S1: Clean utterance & rising pacing cooldown (25s + 10s * cardsShown, capped at 90s).
        let cleaned = Self.stripMarkup(liveText)
        guard cleaned.count >= 16 else { return nil }
        let (priorTurn, utterance) = Self.extractPriorAndCurrentUtterance(from: cleaned)
        guard utterance.count >= 14, utterance != lastEvaluatedUtterance else { return nil }
        let cooldown = min(90.0, 25.0 + Double(cardsShownCount) * 10.0)
        guard Date.now.timeIntervalSince(lastEmittedAt) >= cooldown else { return nil }

        let now = Date.now
        let newlyNamed = Self.extractEntities(from: utterance, knownNames: knownNames)
        for n in newlyNamed { recentEntities.append((n, now)) }
        recentEntities.removeAll { now.timeIntervalSince($0.at) > 120 }

        // S2: Zero-regex Semantic Prototype + Corpus-Grounded Structural Pre-Gate (~5 ms).
        // When live speech uses a pronoun (he/she/they/him/her/it/that), carry entities from priorTurn into anchor detection.
        let hasPronoun = utterance.lowercased().range(of: #"\b(he|she|they|him|her|them|it|that|his|her|their)\b"#, options: .regularExpression) != nil
        let gateEntities = (hasPronoun && !priorTurn.isEmpty)
            ? newlyNamed.union(Self.extractEntities(from: priorTurn, knownNames: knownNames))
            : newlyNamed
        let spokenDateHint = Self.parseSpokenDate(from: utterance, relativeTo: now)
        guard passesSemanticPreGate(utterance: utterance, namedEntities: gateEntities, dateHint: spokenDateHint) else {
            lastEvaluatedUtterance = utterance
            return nil
        }

        // Lock execution against reentrancy and capture snapshot generations.
        let snapGen = currentGeneration
        let snapSession = sessionGeneration
        isAnalyzing = true
        defer { isAnalyzing = false }

        // S3: µ-Call #1 — Candidate-Blind NeedIR (sees ONLY live speech, NEVER candidates).
        let (need, needOK) = await extractNeedBlind(prior: priorTurn, live: utterance)
        guard !Task.isCancelled, snapGen == currentGeneration, snapSession == sessionGeneration else { return nil }
        if needOK { lastEvaluatedUtterance = utterance }
        guard let need, need.kind != .none else { return nil }

        // S4A: Deterministic Calendar Fast-Path — B3 Proposed Time Conflict Check (0ms LLM).
        if need.kind == .proposedTime {
            guard enabledSources.contains(.calendar) else { return nil }
            let resolvedTime = Self.parseSpokenDate(
                from: need.timePhrase.isEmpty ? utterance : "\(need.timePhrase) \(utterance)",
                relativeTo: now
            )
            if let conflict = findCalendarConflict(for: resolvedTime, utterance: utterance) {
                return commitMatchIfFresh(conflict)
            }
            return nil // User is free — stay silent!
        }

        // S4B: Deterministic Calendar Fast-Path — Pure Schedule / Availability Query.
        // Only short-circuit to Calendar-only when asking for a meeting time/availability (e.g. "on my calendar", "meeting with X", "anything at 2pm").
        // Deadlines ("beta freeze date") and non-meeting locations ("hotel in London") fall through to Hybrid Retrieval if Calendar has no match.
        let timeText = need.timePhrase.isEmpty ? utterance : "\(need.timePhrase) \(utterance)"
        let resolvedDate = Self.parseSpokenDate(from: timeText, relativeTo: now)
        let isPureScheduleQuery = (need.preferredSource == .calendar) && (need.answerType == .time || resolvedDate.explicitHour != nil)
        if need.preferredSource == .calendar && [.time, .date, .location].contains(need.answerType) && enabledSources.contains(.calendar) {
            if let calMatch = resolveCalendarLookup(need: need, dateInfo: resolvedDate, utterance: utterance) {
                return commitMatchIfFresh(calMatch)
            }
            if isPureScheduleQuery {
                return nil // Strictly stay silent if no calendar event matches a schedule/time slot query!
            }
        }

        // S4C: Targeted Hybrid Retrieval (FTS5 BM25 + vDSP Cosine + Group IDF + Summary boost).
        let candidates = retrieveCandidates(
            need: need,
            utterance: utterance,
            dateInfo: resolvedDate,
            enabledSources: enabledSources
        )
        guard !candidates.isEmpty else { return nil }

        // S5 + S6: Pairwise Single-Candidate Extractive Verification (µ-call #2, stop on first verified pass).
        for rec in candidates.prefix(2) {
            if Task.isCancelled || snapGen != currentGeneration || snapSession != sessionGeneration { return nil }
            guard passages[rec.stableID] != nil, enabledSources.contains(rec.source) else { continue }

            // Calendar event surfaced through general retrieval: format deterministically if verified.
            let (verdict, _) = await verifySingleCandidate(need: need, utterance: utterance, candidate: rec)
            guard !Task.isCancelled, snapGen == currentGeneration, snapSession == sessionGeneration else { return nil }
            guard let verdict else { continue }

            if let match = validateAndBuildMatch(need: need, verdict: verdict, candidate: rec, utterance: utterance) {
                return commitMatchIfFresh(match)
            }
        }
        return nil
    }

    private func commitMatchIfFresh(_ match: InsightMatch) -> InsightMatch? {
        guard passages[match.stableID] != nil,
              !shownStableIDs.contains(match.stableID),
              !shownTitles.contains(match.subject.lowercased()) else { return nil }
        let ansKey = Self.stableHash("\(match.source.rawValue)|\(Self.tokenize(match.detail).sorted().prefix(6).joined(separator: "_"))")
        guard !shownAnswerKeys.contains(ansKey) else { return nil }
        shownStableIDs.insert(match.stableID)
        shownTitles.insert(match.subject.lowercased())
        shownAnswerKeys.insert(ansKey)
        cardsShownCount += 1
        lastEmittedAt = Date.now
        return match
    }

    // MARK: - S2: Zero-Regex Semantic Prototype + Corpus-Grounded Pre-Gate (~5 ms)

    private func passesSemanticPreGate(
        utterance: String,
        namedEntities: Set<String>,
        dateHint: SpokenDateInfo
    ) -> Bool {
        let toks = Self.extractContentTokens(from: utterance)
        guard !toks.isEmpty || dateHint.hasDate || dateHint.explicitHour != nil else { return false }

        // Check if utterance has at least ONE corpus-groundable anchor (saves LLM calls on pure small talk / unknown topics).
        let hasTemporal = dateHint.hasDate || dateHint.explicitHour != nil
        let hasNumeric = utterance.range(of: #"(?:\$\s?\d|\d+\s?(?:%|k\b|m\b|million|thousand|billion|weeks|months|days|years|hours)|(?:jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)[a-z]*\s+\d{1,2}|\b(?:one|two|three|four|five|six|seven|eight|nine|ten|twelve|fifteen|twenty|thirty|forty|fifty|sixty|seventy|eighty|ninety|hundred|thousand|million)\b)"#, options: [.regularExpression, .caseInsensitive]) != nil
        let nonBgEntities = namedEntities.filter { !backgroundTokens.contains($0) && tokenIDF[$0] != nil }
        let corpusEntities = namedEntities.filter { tokenIDF[$0] != nil }
        let highIDFTokens = toks.filter { !backgroundTokens.contains($0) && (tokenIDF[$0] ?? 0) >= 1.8 }
        let hasCorpusAnchor = hasTemporal
            || !nonBgEntities.isEmpty
            || (!corpusEntities.isEmpty && (utterance.contains("?") || hasNumeric || !highIDFTokens.isEmpty))
            || (hasNumeric && !toks.filter { tokenIDF[$0] != nil }.isEmpty)
            || highIDFTokens.count >= 2
            || (highIDFTokens.count >= 1 && utterance.contains("?"))
        guard hasCorpusAnchor else { return false }

        // Semantic need margin via NLEmbedding + vDSP dot product (~5 ms, zero keyword list).
        guard let embedder = sentenceEmbedder,
              let qVec = Self.normalizedVector(for: utterance, using: embedder),
              !posProtoVectors.isEmpty, !negProtoVectors.isEmpty else {
            return utterance.contains("?") || hasTemporal || hasNumeric
        }

        let posTop = posProtoVectors.map { Self.dot($0, qVec) }.sorted(by: >)
        let negTop = negProtoVectors.map { Self.dot($0, qVec) }.sorted(by: >)
        let posScore = posTop.prefix(3).reduce(0, +) / Double(min(3, posTop.count))
        let negScore = negTop.prefix(3).reduce(0, +) / Double(min(3, negTop.count))
        let maxPos = posTop.first ?? 0
        let margin = posScore - negScore

        if margin >= -0.015 { return true }
        if maxPos >= 0.58 { return true }
        if !nonBgEntities.isEmpty && hasTemporal { return true }
        if utterance.contains("?") && (!nonBgEntities.isEmpty || hasTemporal || highIDFTokens.count >= 1) { return true }
        if hasNumeric && (!nonBgEntities.isEmpty || highIDFTokens.count >= 1) { return true }
        if hasTemporal && dateHint.explicitHour != nil { return true }
        return false
    }

    // MARK: - S3: µ-Call #1 — Candidate-Blind NeedIR

    private static func needInstructions() -> String {
        let today = Date.now.formatted(date: .complete, time: .omitted)
        return """
        Analyze ONLY the speaker's LIVE speech (use PRIOR only to resolve pronouns). Today is \(today).
        Decide if a concrete fact from the user's OWN personal records (Calendar, Mail, Notes, or past meetings) would directly help right now.

        Set kind to:
        - "lookup": speaker asks for or tries to recall a SPECIFIC concrete fact from personal records (a time, date, person name, company/firm name, number/price/percentage/duration, location/hotel/room, confirmation code, or specific agreed commitment) — even without a question mark ("blanking on...", "lost track of...", "need to pull up...").
        - "uncertainClaim": speaker hedges or checks a specific concrete fact ("I think we said $40k, right?", "didn't she move it to Oct 18?", "pretty sure...").
        - "assertedClaim": speaker confidently states a specific number, price, deadline, firm, or agreed commitment that could be contradicted by records ("We committed to August 1", "The pricing is $25,000", "Sarah recommended Latham").
        - "proposedTime": speaker proposes scheduling a NEW call/meeting/drink at a specific day and clock time ("Let's schedule for tomorrow at 4pm", "Does today at 3:15pm work?", "Why don't we grab a drink tonight at 8?"). NEVER use proposedTime when stating an already-scheduled event ("Priya and I are meeting at Sightglass tomorrow at 4").
        - "none": small talk, storytelling, open-ended strategy or brainstorming questions ("How do we expand?", "Why is that complicated?", "What are repeatable playbooks?", "How do we know when we're winning?"), definitions/philosophy, meta-commentary ("not going to be a long call"), opinions ("Do you think X will win?"), hypotheticals ("Let's say if...", "Suppose we raised..."), rhetorical questions, questions directed at the other person on the call ("How did your presentation go?", "What time does your flight land?", "Have you started school?"), or routine statements without a checkable specific fact.

        If no concrete typed fact (time, date, person, organization, amount, location, code, commitment) is needed, set kind="none" and answerType="none".
        Copy quote, entities, timePhrase, and claimedValue verbatim from LIVE/PRIOR (empty string if absent). Never invent facts.
        """
    }

    private func extractNeedBlind(prior: String, live: String) async -> (need: NeedIR?, succeeded: Bool) {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, iOS 26.0, *) {
            let model = SystemLanguageModel(guardrails: .permissiveContentTransformations)
            guard model.isAvailable else { return (nil, false) }

            // Declaration-order grounding: quote FIRST, then kind/slots, then question.
            let kindSchema = DynamicGenerationSchema(
                name: "NeedKind",
                anyOf: ["none", "lookup", "uncertainClaim", "assertedClaim", "proposedTime"]
            )
            let typeSchema = DynamicGenerationSchema(
                name: "AnswerType",
                anyOf: ["time", "date", "person", "organization", "amount", "location", "code", "commitment", "none"]
            )
            let srcSchema = DynamicGenerationSchema(
                name: "PreferredSource",
                anyOf: ["calendar", "mail", "notes", "transcript", "any"]
            )
            let rootSchema = DynamicGenerationSchema(
                name: "NeedIR",
                properties: [
                    .init(name: "quote", description: "Exact words from LIVE asking for, forgetting, asserting, or proposing a checkable fact; empty string if none", schema: DynamicGenerationSchema(type: String.self)),
                    .init(name: "kind", description: "Need category (default 'none')", schema: kindSchema),
                    .init(name: "answerType", description: "Type of concrete fact needed", schema: typeSchema),
                    .init(name: "preferredSource", description: "Best record source ('calendar' for schedules/availability/meeting location, else 'any')", schema: srcSchema),
                    .init(name: "entities", description: "Comma-separated people, companies, or projects named in LIVE/PRIOR (empty if none)", schema: DynamicGenerationSchema(type: String.self)),
                    .init(name: "timePhrase", description: "Exact day/time phrase from LIVE (e.g. 'tomorrow at 4pm', 'last week'), or empty string", schema: DynamicGenerationSchema(type: String.self)),
                    .init(name: "claimedValue", description: "Exact value asserted or hedged (e.g. '$25,000', 'August 1', 'October 18'), or empty string", schema: DynamicGenerationSchema(type: String.self)),
                    .init(name: "question", description: "One standalone factual question answering the need (empty if kind is none)", schema: DynamicGenerationSchema(type: String.self)),
                ]
            )
            guard let schema = try? GenerationSchema(root: rootSchema, dependencies: []) else {
                return (nil, false)
            }

            let prompt = prior.isEmpty ? "LIVE: \(live)" : "PRIOR: \(prior)\nLIVE: \(live)"
            do {
                let session = LanguageModelSession(model: model, instructions: Self.needInstructions())
                let opts = GenerationOptions(sampling: .greedy)
                let resp = try await session.respond(to: prompt, schema: schema, options: opts)
                let c = resp.content
                let quote = ((try? c.value(String.self, forProperty: "quote")) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let kindRaw = (try? c.value(String.self, forProperty: "kind")) ?? "none"
                let typeRaw = (try? c.value(String.self, forProperty: "answerType")) ?? "detail"
                let srcRaw = (try? c.value(String.self, forProperty: "preferredSource")) ?? "any"
                let entStr = (try? c.value(String.self, forProperty: "entities")) ?? ""
                let timePhrase = ((try? c.value(String.self, forProperty: "timePhrase")) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let claimedValue = ((try? c.value(String.self, forProperty: "claimedValue")) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let question = ((try? c.value(String.self, forProperty: "question")) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

                let kind = NeedIR.Kind(rawValue: kindRaw) ?? .none
                let answerType = NeedIR.AnswerType(rawValue: typeRaw) ?? .none
                guard kind != .none, answerType != .none, !quote.isEmpty else { return (nil, true) }

                // Verify quote grounds in LIVE (prevents hallucinated needs).
                let liveToks = Self.tokenize(live)
                let quoteToks = Self.tokenize(quote)
                if !quoteToks.isEmpty {
                    let overlap = Double(quoteToks.intersection(liveToks).count) / Double(quoteToks.count)
                    guard overlap >= 0.5 else { return (nil, true) }
                }

                // Reject assertedClaim with no concrete claimedValue (ordinary declarative statements).
                if kind == .assertedClaim && claimedValue.isEmpty {
                    return (nil, true)
                }

                let entities = entStr
                    .components(separatedBy: CharacterSet(charactersIn: ",;"))
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { $0.count >= 2 }

                return (NeedIR(
                    quote: quote,
                    kind: kind,
                    answerType: answerType,
                    preferredSource: NeedIR.PreferredSource(rawValue: srcRaw) ?? .any,
                    entities: Array(entities.prefix(4)),
                    timePhrase: timePhrase,
                    claimedValue: claimedValue,
                    question: question.isEmpty ? live : question
                ), true)
            } catch {
                return (nil, false)
            }
        }
        #endif
        return (nil, false)
    }

    // MARK: - S4A & S4B: Deterministic Calendar Fast-Paths (0ms LLM)

    private func findCalendarConflict(for info: SpokenDateInfo, utterance: String) -> InsightMatch? {
        let cal = Calendar.current
        guard let day = info.matchedDay, let hour = info.explicitHour else { return nil }
        let minute = info.explicitMinute ?? 0
        // For bare ambiguous hours ("at 4", "at 8"), never assume 1am-6am overnight slots unless explicitly spoken as AM.
        let candidateHours: [Int]
        if info.ambiguousMeridiem {
            let pmH = (hour % 12) + 12
            candidateHours = (hour >= 7 && hour <= 11) ? [hour, pmH] : [pmH]
        } else {
            candidateHours = [hour]
        }
        let uttToks = Self.tokenize(utterance)

        var conflicts: [InsightRecord] = []
        for entry in passages.values where entry.record.source == .calendar {
            let rec = entry.record
            guard let start = rec.startDate,
                  !shownStableIDs.contains(rec.stableID),
                  !shownTitles.contains(rec.title.lowercased()),
                  cal.isDate(start, inSameDayAs: day) else { continue }
            let end = rec.endDate ?? start.addingTimeInterval(3600)
            for h in candidateHours {
                guard let proposedStart = cal.date(bySettingHour: h, minute: minute, second: 0, of: day) else { continue }
                let proposedEnd = proposedStart.addingTimeInterval(1800)
                if start < proposedEnd && end > proposedStart {
                    // If the speaker is literally describing THIS already-scheduled event (names its attendee/title + exact slot), it is NOT a conflict — stop!
                    let evKeyToks = Self.tokenize("\(rec.title) \(rec.attendees.joined(separator: " "))").filter { $0.count >= 4 && !Self.stopwords.contains($0) && !backgroundTokens.contains($0) }
                    if !evKeyToks.isEmpty && !evKeyToks.intersection(uttToks).isEmpty {
                        return nil
                    }
                    // Skip unmentioned recurring daily standups unless they start at the exact proposed minute.
                    if rec.isRecurring && start != proposedStart { continue }
                    conflicts.append(rec)
                    break
                }
            }
        }

        guard let ev = conflicts.sorted(by: { ($0.isRecurring ? 1 : 0) < ($1.isRecurring ? 1 : 0) }).first else {
            return nil
        }
        let localDate = ev.startDate?.formatted(date: .abbreviated, time: .shortened) ?? ev.dateLabel
        let who = ev.attendees.isEmpty ? "" : " with \(ev.attendees.prefix(4).joined(separator: ", "))"
        let loc = Self.extractLocation(from: ev).map { " at \($0)" } ?? ""
        return InsightMatch(
            stableID: ev.stableID,
            source: .calendar,
            title: "Conflict: \(String(ev.title.prefix(54)))",
            detail: "You already have \(ev.title) on \(localDate)\(who)\(loc).",
            subject: ev.title,
            senderName: ev.senderName,
            dateLabel: localDate,
            fullText: ev.fullText
        )
    }

    private func resolveCalendarLookup(need: NeedIR, dateInfo: SpokenDateInfo, utterance: String) -> InsightMatch? {
        let cal = Calendar.current
        let queryEntityToks = Set(need.entities.flatMap { Self.tokenize($0) }.filter { $0.count >= 3 && !Self.stopwords.contains($0) })
        let questionToks = Self.extractContentTokens(from: need.question).union(queryEntityToks)

        var matches: [(score: Double, rec: InsightRecord)] = []
        for entry in passages.values where entry.record.source == .calendar {
            let rec = entry.record
            guard !shownStableIDs.contains(rec.stableID),
                  !shownTitles.contains(rec.title.lowercased()),
                  let start = rec.startDate else { continue }

            // Hard reject explicit hour/day conflicts for pure schedule lookups.
            if Self.hasExplicitHourConflict(start: start, info: dateInfo, cal: cal) { continue }
            if let day = dateInfo.matchedDay, !cal.isDate(start, inSameDayAs: day) { continue }

            let entityHits = queryEntityToks.intersection(entry.allTokens).count
            let titleToks = Self.tokenize(rec.title).filter { $0.count >= 3 && !Self.stopwords.contains($0) }
            let titleHits = titleToks.intersection(questionToks).count
            let exactTimeMatch = Self.calendarMatchesSpokenDate(start: start, info: dateInfo)

            // For location queries, require the event to have a location AND the query to actually reference this meeting/event (not "Where does Ben live?" or "which hotel Priya booked").
            if need.answerType == .location {
                guard let loc = Self.extractLocation(from: rec), !loc.isEmpty else { continue }
                let lowerQ = "\(need.question) \(utterance)".lowercased()
                let isEventLocationQuery = lowerQ.range(of: #"\b(meeting|meet|kickoff|dinner|coffee|lunch|call|sync|appointment|prep|room|zoom|address|catchup)\b"#, options: .regularExpression) != nil
                guard isEventLocationQuery else { continue }
                let nonPersonTitleToks = Self.tokenize(rec.title).subtracting(entry.peopleTokens).filter { $0.count >= 3 && !Self.stopwords.contains($0) }
                let titleOrLocMatch = !nonPersonTitleToks.intersection(questionToks).isEmpty || !Self.tokenize(loc).intersection(questionToks).isEmpty
                guard titleOrLocMatch || dateInfo.hasDate || lowerQ.contains("meeting") || lowerQ.contains("room") else { continue }
            }

            // Must match either a named entity/title OR an exact spoken day+hour.
            guard entityHits > 0 || titleHits > 0 || exactTimeMatch else { continue }
            if rec.isRecurring && entityHits == 0 && titleHits == 0 { continue }

            var score = Double(entityHits) * 3.0 + Double(titleHits) * 2.0 + (exactTimeMatch ? 2.5 : 0.0)
            if rec.isRecurring { score -= 1.5 }
            matches.append((score, rec))
        }

        let sorted = matches.sorted { $0.score > $1.score }
        guard let top = sorted.first, top.score >= 2.0 else { return nil }
        // Ambiguity -> silence if top 2 non-recurring events tie closely with different start times.
        if sorted.count >= 2, sorted[0].score - sorted[1].score < 0.5, sorted[0].rec.startDate != sorted[1].rec.startDate {
            return nil
        }

        let ev = top.rec
        let localDate = ev.startDate?.formatted(date: .abbreviated, time: .shortened) ?? ev.dateLabel
        let who = ev.attendees.isEmpty ? "" : " with \(ev.attendees.prefix(4).joined(separator: ", "))"
        let loc = Self.extractLocation(from: ev)
        let detail: String
        if need.answerType == .location, let loc, !loc.isEmpty {
            detail = "\(ev.title) is at \(loc) on \(localDate)\(who)."
        } else if let loc, !loc.isEmpty {
            detail = "\(ev.title) on \(localDate)\(who) at \(loc)."
        } else {
            detail = "\(ev.title) on \(localDate)\(who)."
        }

        // Novelty guard: if user already stated this exact event's name AND time (and location if asked) without hedging, stay silent!
        let hasHedgeOrQ = utterance.contains("?") || utterance.lowercased().range(of: #"\b(think|pretty sure|wasn't|didn't|isn't|confirm|check|remember)\b|right\?"#, options: .regularExpression) != nil
        if !(need.kind == .uncertainClaim && hasHedgeOrQ) && Self.isAlreadyKnownInUtterance(
            detail: detail,
            utterance: utterance,
            isCalendar: true,
            eventTitle: ev.title,
            eventAttendees: ev.attendees,
            eventStart: ev.startDate,
            eventLocation: loc,
            answerType: need.answerType
        ) {
            return nil
        }

        return InsightMatch(
            stableID: ev.stableID,
            source: .calendar,
            title: String(ev.title.prefix(64)),
            detail: detail,
            subject: ev.title,
            senderName: ev.senderName,
            dateLabel: localDate,
            fullText: ev.fullText
        )
    }

    private static func extractLocation(from rec: InsightRecord) -> String? {
        if let loc = rec.location?.trimmingCharacters(in: .whitespacesAndNewlines), !loc.isEmpty {
            return loc
        }
        if let range = rec.passageText.range(of: #"(?i)location:\s*([^\n.]+)"#, options: .regularExpression) {
            let raw = String(rec.passageText[range])
                .replacingOccurrences(of: #"(?i)^location:\s*"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !raw.isEmpty { return raw }
        }
        return nil
    }

    // MARK: - S4C: Targeted Hybrid Retrieval (FTS5 BM25 + vDSP Cosine + Group IDF + Dual Summary/Transcript)

    private func retrieveCandidates(
        need: NeedIR,
        utterance: String,
        dateInfo: SpokenDateInfo,
        enabledSources: Set<InsightSource>
    ) -> [InsightRecord] {
        let query = "\(need.question) \(need.entities.joined(separator: " ")) \(need.claimedValue)"
        let contentTokens = Self.extractContentTokens(from: query)
        let entityTokens = Set(need.entities.flatMap { Self.tokenize($0) }.filter { $0.count >= 3 && !Self.stopwords.contains($0) })
        let fuzzyExpanded = Self.expandFuzzyNames(tokens: contentTokens.union(entityTokens), knownNames: knownNames)
        let ftsTokens = contentTokens.union(entityTokens).union(fuzzyExpanded)

        // 1. Lexical FTS5 BM25 ranking
        let bm25Hits = queryFTS5(tokens: ftsTokens, enabledSources: enabledSources)

        // 2. Fast vDSP cosine ranking over pre-normalized 512-dim vectors
        var semanticRanks: [String: (rank: Int, sim: Double)] = [:]
        if let embedder = sentenceEmbedder,
           let qVec = Self.normalizedVector(for: need.question, using: embedder) {
            var sims: [(Double, String)] = []
            for (id, entry) in passages where enabledSources.contains(entry.record.source) {
                guard !shownStableIDs.contains(id),
                      !shownTitles.contains(entry.record.title.lowercased()),
                      let v = entry.normVector else { continue }
                let sim = Self.dot(qVec, v)
                if sim >= 0.50 { sims.append((sim, id)) }
            }
            for (idx, item) in sims.sorted(by: { $0.0 > $1.0 }).prefix(16).enumerated() {
                semanticRanks[item.1] = (idx + 1, item.0)
            }
        }

        // 3. Fuse via RRF + Group-IDF specificity + Summary boost + Temporal validation
        let candidateIDs = Set(bm25Hits.keys).union(semanticRanks.keys)
        let nonBgEntities = entityTokens.filter { !backgroundTokens.contains($0) }
        let bgEntities = entityTokens.filter { backgroundTokens.contains($0) }
        let cal = Calendar.current

        var scored: [(score: Double, rec: InsightRecord)] = []
        for id in candidateIDs {
            guard let entry = passages[id] else { continue }
            let rec = entry.record
            guard enabledSources.contains(rec.source),
                  !shownStableIDs.contains(id),
                  !shownTitles.contains(rec.title.lowercased()) else { continue }

            var score = 0.0
            if let hit = bm25Hits[id] {
                score += 1.0 / Double(60 + hit.rank)
                // Preserve BM25 IDF magnitude (rare exact terms like "acquiring" outrank common-word matches).
                score += min(0.032, max(0.0, -hit.bm25) * 0.0024)
            }
            if let sem = semanticRanks[id] {
                score += 0.85 / Double(60 + sem.rank)
            }

            // Group-IDF entity specificity: non-background entities drive discovery; background entities only filter/disambiguate.
            let nonBgHits = nonBgEntities.intersection(entry.allTokens)
            let bgHits = bgEntities.intersection(entry.allTokens)
            if !nonBgEntities.isEmpty && nonBgHits.isEmpty {
                // Penalize candidates that miss all specific named entities requested.
                score -= 0.014
            } else {
                let idfSum = nonBgHits.reduce(0.0) { $0 + min(5.0, tokenIDF[$1] ?? 2.5) }
                score += idfSum * 0.0055
            }
            if !bgEntities.isEmpty && !bgHits.isEmpty {
                // Small filter confirmation bonus ONLY when specific topic tokens also match.
                let topicHits = contentTokens.filter { !backgroundTokens.contains($0) && entry.allTokens.contains($0) }.count
                if topicHits >= 1 { score += 0.006 }
            }

            // High-IDF content token overlap (catches rare terms like "acquiring", "flight", "SLA", "freeze", "hotel")
            let specificTopicHits = contentTokens.filter { !backgroundTokens.contains($0) && entry.allTokens.contains($0) }
            let topicIDF = specificTopicHits.reduce(0.0) { $0 + min(5.0, tokenIDF[$1] ?? 2.0) }
            score += topicIDF * 0.0042

            // Prefer structured Summary chunks and Mail/Notes over raw transcript ramble on ties.
            if rec.isSummary { score += 0.005 }
            if rec.source == .mail || rec.source == .notes { score += 0.006 }
            if need.preferredSource.rawValue.lowercased() == rec.source.rawValue.lowercased() {
                score += 0.010
            }

            if rec.source == .calendar, let start = rec.startDate {
                if Self.hasExplicitHourConflict(start: start, info: dateInfo, cal: cal) { continue }
                if let day = dateInfo.matchedDay, !cal.isDate(start, inSameDayAs: day) { score -= 0.015 }
                if Self.calendarMatchesSpokenDate(start: start, info: dateInfo) { score += 0.022 }
                if rec.isRecurring { score -= 0.020 }
            }

            // Require at least 2 independent matching content/entity tokens (prevents single-word coincidental hits on real calls like "school" or "agencies").
            let distinctMatched = nonBgHits.count + specificTopicHits.count + (bgHits.isEmpty ? 0 : 1)
            if distinctMatched < 2 && (semanticRanks[id]?.sim ?? 0) < 0.68 {
                continue
            }

            if score >= 0.026 {
                scored.append((score, rec))
            }
        }

        // Deduplicate by parent document so we test distinct documents in µ-call #2.
        var picked: [InsightRecord] = []
        var seenParents: Set<String> = []
        for item in scored.sorted(by: { $0.score > $1.score }) {
            let parent = Self.parentDocumentID(for: item.rec)
            guard seenParents.insert(parent).inserted else { continue }
            picked.append(item.rec)
            if picked.count >= 2 { break }
        }
        return picked
    }

    // MARK: - S5: µ-Call #2 — Pairwise Single-Candidate Extractive Verifier

    private static func verifyInstructions() -> String {
        return """
        Verify whether ONE personal record directly answers or contradicts ONE live call question/claim. Most records do NOT.

        Rules:
        1. Copy the single shortest exact sentence or clause from RECORD that establishes the answer or contradiction into evidence (empty string if none).
        2. Write 1 crisp factual sentence into answer using ONLY facts from evidence (never just a title or date; empty string if none).
        3. Choose support LAST:
           - "statesAnswer": evidence EXPLICITLY gives the exact requested fact (name, confirmation code, price, date, location, SLA, recommendation, decision).
           - "contradictsClaim": speaker stated a concrete value/date/price, and evidence EXPLICITLY states a DIFFERENT value/date/price for the same thing.
           - "relatedOnly": RECORD mentions the same person, company, or topic, OR repeats a claim the speaker already got right, OR does NOT mention the specific thing asked about.
           - "partial" or "unrelated": missing the specific fact requested.

        NEVER write "did not mention", "does not mention", or "no information" as an answer — if the fact is absent from RECORD, choose "relatedOnly" or "unrelated" and leave evidence and answer empty!
        Never infer or guess facts absent from RECORD. When in doubt, choose "relatedOnly" or "unrelated".
        """
    }

    private func verifySingleCandidate(
        need: NeedIR,
        utterance: String,
        candidate: InsightRecord
    ) async -> (verdict: EvidenceVerdict?, succeeded: Bool) {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, iOS 26.0, *) {
            let model = SystemLanguageModel(guardrails: .permissiveContentTransformations)
            guard model.isAvailable else { return (nil, false) }

            // Declaration-order grounding: evidence FIRST -> answer SECOND -> support LAST!
            let supportSchema = DynamicGenerationSchema(
                name: "SupportKind",
                anyOf: ["statesAnswer", "contradictsClaim", "partial", "relatedOnly", "unrelated"]
            )
            let rootSchema = DynamicGenerationSchema(
                name: "EvidenceVerdict",
                properties: [
                    .init(name: "evidence", description: "Shortest exact sentence/clause copied verbatim from RECORD establishing the fact (empty if none)", schema: DynamicGenerationSchema(type: String.self)),
                    .init(name: "answer", description: "1 crisp factual sentence answering QUESTION using ONLY evidence (never a title/header; empty if none)", schema: DynamicGenerationSchema(type: String.self)),
                    .init(name: "support", description: "Whether evidence explicitly states the answer or contradicts the claim", schema: supportSchema),
                ]
            )
            guard let schema = try? GenerationSchema(root: rootSchema, dependencies: []) else {
                return (nil, false)
            }

            let dateStr = candidate.startDate?.formatted(date: .abbreviated, time: .shortened) ?? candidate.dateLabel
            let who = ([candidate.senderName].compactMap { $0 } + candidate.attendees).prefix(4).joined(separator: ", ")
            let whoStr = who.isEmpty ? "" : " | People: \(who)"
            let locStr = Self.extractLocation(from: candidate).map { " | Location: \($0)" } ?? ""
            let body = candidate.passageText.replacingOccurrences(of: "\n", with: " ").prefix(560)
            let claimLine = need.claimedValue.isEmpty ? "" : "\nSPEAKER CLAIMED: \(need.claimedValue)"
            let prompt = """
            NEED (\(need.kind.rawValue), expecting \(need.answerType.rawValue)): \(need.question)\(claimLine)
            LIVE SPEECH: \(utterance)
            RECORD (\(candidate.source.rawValue), \(dateStr)\(whoStr)\(locStr)):
            Title: \(candidate.title)
            Text: \(body)
            """

            do {
                let session = LanguageModelSession(model: model, instructions: Self.verifyInstructions())
                let opts = GenerationOptions(sampling: .greedy)
                let resp = try await session.respond(to: prompt, schema: schema, options: opts)
                let c = resp.content
                let evidence = ((try? c.value(String.self, forProperty: "evidence")) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let answer = ((try? c.value(String.self, forProperty: "answer")) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let supportRaw = (try? c.value(String.self, forProperty: "support")) ?? "unrelated"
                let support = EvidenceVerdict.Support(rawValue: supportRaw) ?? .unrelated
                return (EvidenceVerdict(evidence: evidence, answer: answer, support: support), true)
            } catch {
                return (nil, false)
            }
        }
        #endif
        return (nil, false)
    }

    // MARK: - S6: Host Grounding, Type, Novelty & Contradiction Invariants

    private func validateAndBuildMatch(
        need: NeedIR,
        verdict: EvidenceVerdict,
        candidate: InsightRecord,
        utterance: String
    ) -> InsightMatch? {
        // 1. Strict verdict policy by NeedKind:
        //    - assertedClaim: ONLY surface contradictions (never interrupt to agree with a confident true claim!).
        //    - lookup / uncertainClaim: accept statesAnswer or contradictsClaim.
        switch need.kind {
        case .assertedClaim:
            guard verdict.support == .contradictsClaim else { return nil }
        case .lookup, .uncertainClaim:
            guard verdict.support == .statesAnswer || verdict.support == .contradictsClaim else { return nil }
        case .none, .proposedTime:
            return nil
        }

        // 2. Verbatim evidence grounding check against candidate text/metadata (kills hallucinations).
        guard !verdict.evidence.isEmpty else { return nil }
        let recordHaystack = Self.tokenize("\(candidate.title) \(candidate.senderName ?? "") \(candidate.attendees.joined(separator: " ")) \(candidate.location ?? "") \(candidate.passageText)")
        let evTokens = Self.tokenize(verdict.evidence).filter { $0.count >= 3 && !Self.stopwords.contains($0) }
        guard !evTokens.isEmpty else { return nil }
        let groundedRatio = Double(evTokens.intersection(recordHaystack).count) / Double(evTokens.count)
        guard groundedRatio >= 0.65 else { return nil }

        // 3. Calendar deterministic formatting vs text card quality + strict concrete AnswerType invariants.
        let localDateLabel = candidate.startDate?.formatted(date: .abbreviated, time: .shortened) ?? candidate.dateLabel
        let finalDetail: String
        if candidate.source == .calendar {
            if need.answerType == .location {
                let lowerQ = "\(need.question) \(utterance)".lowercased()
                let isEventLoc = lowerQ.range(of: #"\b(meeting|meet|kickoff|dinner|coffee|lunch|call|sync|appointment|prep|room|zoom|address|catchup)\b"#, options: .regularExpression) != nil
                guard isEventLoc else { return nil }
            }
            let who = candidate.attendees.isEmpty ? "" : " with \(candidate.attendees.prefix(4).joined(separator: ", "))"
            let loc = Self.extractLocation(from: candidate).map { " at \($0)" } ?? ""
            finalDetail = "\(candidate.title) on \(localDateLabel)\(who)\(loc)."
        } else {
            let text = verdict.answer.isEmpty ? verdict.evidence : verdict.answer
            guard !Self.isLowValueDetail(text, title: candidate.title, dateLabel: localDateLabel) else { return nil }
            // Concrete typed-slot invariant (eliminates vague conceptual/strategy noise on real calls):
            guard Self.satisfiesAnswerType(text: text, evidence: verdict.evidence, type: need.answerType, utterance: utterance, isContradiction: verdict.support == .contradictsClaim) else {
                return nil
            }
            // Contradiction check for assertedClaim: reject if claimed number equals record number.
            if need.kind == .assertedClaim && !need.claimedValue.isEmpty {
                let claimedNums = Self.extractNormalizedNumbers(from: need.claimedValue)
                let answerNums = Self.extractNormalizedNumbers(from: text)
                if !claimedNums.isEmpty && claimedNums == answerNums {
                    return nil
                }
            }
            finalDetail = text
        }

        // 4. Entity & distinctive topic-word grounding guard (kills entity sycophancy like "Does Daniel play golf?" or "Where did Daniel go to grad school?").
        let reqNonBg = Set(need.entities.flatMap { Self.tokenize($0) }.filter { $0.count >= 3 && !Self.stopwords.contains($0) && !backgroundTokens.contains($0) })
        if !reqNonBg.isEmpty && reqNonBg.intersection(recordHaystack).isEmpty {
            return nil
        }
        let qProper = Self.extractProperNouns(from: need.question).filter { $0.count >= 3 && !Self.stopwords.contains($0) && !backgroundTokens.contains($0) }
        if !qProper.isEmpty {
            for pn in qProper {
                if !recordHaystack.contains(pn) {
                    let hasFuzzy = recordHaystack.contains { abs($0.count - pn.count) <= 1 && $0.first == pn.first && Self.editDistance($0, pn) <= 1 }
                    if !hasFuzzy { return nil }
                }
            }
        }
        // Check distinctive non-entity subject nouns in question (e.g. "golf", "phone", "grad", "school", "agencies"):
        // if the question asks about a rare concrete predicate not present in the record at all, reject!
        let genericQuestionWords: Set<String> = [
            "time", "date", "when", "where", "what", "which", "who", "much", "many", "long",
            "cost", "price", "pricing", "amount", "number", "name", "firm", "company", "person",
            "quote", "quoted", "said", "say", "tell", "told", "mention", "mentioned", "email", "emailed",
            "send", "sent", "book", "booked", "recommend", "recommended", "agree", "agreed", "commit",
            "committed", "promise", "promised", "confirm", "confirmed", "approve", "approved", "move",
            "moved", "discuss", "discussed", "plan", "planning", "scheduled", "schedule", "meet", "meeting",
            "room", "place", "location", "address", "deadline", "target", "status", "decision", "value",
            "valuation", "percentage", "percent", "rate", "figure", "total", "year", "month", "week",
            "day", "days", "weeks", "months", "years", "hours", "current", "updated", "final", "initial",
            "new", "old", "next", "last", "past", "recent", "work", "working", "put", "take", "takes",
            "hit", "give", "gave", "open", "started", "start", "finish", "end", "signed", "draft"
        ]
        let qNouns = Self.extractNouns(from: need.question)
            .subtracting(reqNonBg)
            .subtracting(Set(need.entities.flatMap { Self.tokenize($0) }))
            .subtracting(genericQuestionWords)
            .subtracting(Self.stopwords)
            .filter { $0.count >= 4 && !backgroundTokens.contains($0) }
        if !qNouns.isEmpty {
            let matchedNouns = qNouns.filter { n in
                recordHaystack.contains(n) || recordHaystack.contains { $0.hasPrefix(String(n.prefix(4))) && abs($0.count - n.count) <= 3 }
            }
            if matchedNouns.isEmpty {
                // Allow genuine semantic paraphrases (e.g. "hotel" -> "booked rooms at The Ned") when sentence similarity is strong.
                var semSim = 0.0
                if let embedder = sentenceEmbedder,
                   let qVec = Self.normalizedVector(for: need.question, using: embedder),
                   let recVec = passages[candidate.stableID]?.normVector ?? Self.normalizedVector(for: "\(candidate.title). \(candidate.passageText.prefix(240))", using: embedder) {
                    semSim = Self.dot(qVec, recVec)
                }
                if !semSim.isFinite || semSim < 0.56 {
                    return nil
                }
            }
        }

        // 5. Novelty guard (Information-Theoretic): unless user explicitly asked for confirmation (uncertainClaim + hedge/question),
        //    the card MUST convey concrete information NOT already stated in utterance!
        let hasHedgeOrQ = utterance.contains("?") || utterance.lowercased().range(of: #"\b(think|pretty sure|wasn't|didn't|isn't|confirm|check|remember)\b|right\?"#, options: .regularExpression) != nil
        if !(need.kind == .uncertainClaim && hasHedgeOrQ) && Self.isAlreadyKnownInUtterance(
            detail: finalDetail,
            utterance: utterance,
            isCalendar: candidate.source == .calendar,
            eventTitle: candidate.title,
            eventAttendees: candidate.attendees,
            eventStart: candidate.startDate,
            eventLocation: Self.extractLocation(from: candidate),
            answerType: need.answerType
        ) {
            return nil
        }

        return InsightMatch(
            stableID: candidate.stableID,
            source: candidate.source,
            title: String(candidate.title.prefix(64)),
            detail: finalDetail,
            subject: candidate.title,
            senderName: candidate.senderName,
            dateLabel: localDateLabel,
            fullText: candidate.fullText
        )
    }

    private static func satisfiesAnswerType(
        text: String,
        evidence: String,
        type: NeedIR.AnswerType,
        utterance: String,
        isContradiction: Bool
    ) -> Bool {
        let combined = "\(text) \(evidence)"
        let hasNumber = combined.range(of: #"\d|\b(?:one|two|three|four|five|six|seven|eight|nine|ten|twelve|fifteen|twenty|thirty|forty|fifty|sixty|seventy|eighty|ninety|hundred|thousand|million|billion|zero)\b"#, options: [.regularExpression, .caseInsensitive]) != nil
        let hasDateOrTime = combined.range(of: #"(?i)\b(?:jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec|mon|tue|wed|thu|fri|sat|sun|q[1-4]|202[4-9]|today|tomorrow|am|pm|\d{1,2}:\d{2}|week|month|year|day)\b"#, options: .regularExpression) != nil
        let hasProper = !extractProperNouns(from: text).isEmpty || text.range(of: #"\b[A-Z][a-zA-Z0-9]{2,}\b"#, options: .regularExpression) != nil

        switch type {
        case .none:
            return false
        case .amount:
            return hasNumber
        case .time, .date:
            return hasDateOrTime || hasNumber
        case .code:
            return text.range(of: #"\b[A-Z0-9]{4,}\b|\d{3,}"#, options: .regularExpression) != nil
        case .person, .organization, .location:
            return hasProper
        case .commitment:
            // Commitments must state a concrete deliverable/date/number/owner or contradiction (kills vague conceptual commentary).
            return isContradiction || hasNumber || hasDateOrTime || hasProper
        }
    }

    private static func isAlreadyKnownInUtterance(
        detail: String,
        utterance: String,
        isCalendar: Bool,
        eventTitle: String,
        eventAttendees: [String],
        eventStart: Date?,
        eventLocation: String?,
        answerType: NeedIR.AnswerType
    ) -> Bool {
        let uttToks = tokenize(utterance).filter { $0.count >= 3 && !stopwords.contains($0) }
        let detToks = tokenize(detail).filter { $0.count >= 3 && !stopwords.contains($0) }
        if isCalendar, let start = eventStart {
            let parsedUtt = parseSpokenDate(from: utterance, relativeTo: Date.now)
            let cal = Calendar.current
            let knowsTime = parsedUtt.explicitHour != nil && !hasExplicitHourConflict(start: start, info: parsedUtt, cal: cal)
            let evNameToks = tokenize("\(eventTitle) \(eventAttendees.joined(separator: " "))").filter { $0.count >= 3 && !stopwords.contains($0) }
            let knowsEvent = !evNameToks.isEmpty && !evNameToks.intersection(uttToks).isEmpty
            if answerType == .location, let loc = eventLocation {
                let locToks = tokenize(loc).filter { $0.count >= 4 && !stopwords.contains($0) }
                let knowsLoc = !locToks.isEmpty && !locToks.intersection(uttToks).isEmpty
                if knowsEvent && knowsLoc { return true }
            } else if knowsEvent && knowsTime {
                return true
            }
            return false
        }
        guard !detToks.isEmpty else { return true }
        let novelToks = detToks.subtracting(uttToks)
        // If utterance already contains >= 70% of the answer's content tokens AND every number/code in detail, user already knows it!
        let overlapRatio = Double(detToks.intersection(uttToks).count) / Double(detToks.count)
        let detNums = extractNormalizedNumbers(from: detail)
        let uttNums = extractNormalizedNumbers(from: utterance)
        let numsKnown = detNums.isEmpty || detNums.isSubset(of: uttNums)
        let detProper = extractProperNouns(from: detail).filter { $0.count >= 3 && !stopwords.contains($0) }
        let properKnown = !detProper.isEmpty && detProper.isSubset(of: uttToks)
        if overlapRatio >= 0.65 && numsKnown { return true }
        if properKnown && numsKnown && novelToks.count < 4 { return true }
        if novelToks.count < 2 && numsKnown { return true }
        return false
    }

    private static func extractNouns(from text: String) -> Set<String> {
        var out: Set<String> = []
        let tagger = NLTagger(tagSchemes: [.lexicalClass])
        tagger.string = text
        let opts: NLTagger.Options = [.omitPunctuation, .omitWhitespace]
        tagger.enumerateTags(in: text.startIndex..<text.endIndex, unit: .word, scheme: .lexicalClass, options: opts) { tag, range in
            if tag == .noun {
                let tok = String(text[range]).lowercased()
                if tok.count >= 4 { out.insert(tok) }
            }
            return true
        }
        return out
    }

    private static func isLowValueDetail(_ detail: String, title: String, dateLabel: String) -> Bool {
        let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count < 16 { return true }
        let lower = trimmed.lowercased()
        let absencePhrases = [
            "did not mention", "does not mention", "doesn't mention", "not mentioned",
            "did not confirm", "does not confirm", "doesn't confirm", "not confirmed",
            "no mention of", "does not specify", "not specified", "without specifying",
            "does not state", "no information", "cannot determine", "undetermined",
            "not stated in", "not provided", "not clear from"
        ]
        if absencePhrases.contains(where: { lower.contains($0) }) { return true }
        if trimmed.contains("Workspace:") || trimmed.contains("Recording (") || trimmed.contains("ID: `") { return true }
        if trimmed.range(of: #"\b\d{4}-\d{2}-\d{2}T\d{2}:\d{2}"#, options: .regularExpression) != nil { return true }
        let detailTokens = tokenize(trimmed).filter { $0.count >= 3 && !stopwords.contains($0) }
        guard detailTokens.count >= 2 else { return true }
        let headerTokens = tokenize("\(title) \(dateLabel)").filter { $0.count >= 3 && !stopwords.contains($0) }
        let novelTokens = detailTokens.subtracting(headerTokens)
        return novelTokens.count < 2
    }

    private static func extractNormalizedNumbers(from text: String) -> Set<String> {
        let lower = text.lowercased().replacingOccurrences(of: ",", with: "")
        guard let re = try? NSRegularExpression(pattern: #"\b(\d+(?:\.\d+)?)\s*(k|m|b|million|thousand|%)?\b"#) else { return [] }
        let range = NSRange(lower.startIndex..<lower.endIndex, in: lower)
        var out: Set<String> = []
        for m in re.matches(in: lower, range: range) {
            guard let nRange = Range(m.range(at: 1), in: lower), let val = Double(lower[nRange]) else { continue }
            var scaled = val
            if m.range(at: 2).location != NSNotFound, let uRange = Range(m.range(at: 2), in: lower) {
                switch lower[uRange] {
                case "k", "thousand": scaled *= 1_000
                case "m", "million": scaled *= 1_000_000
                case "b": scaled *= 1_000_000_000
                default: break
                }
            }
            out.insert(String(format: "%.2f", scaled))
        }
        return out
    }

    // MARK: - Corpus Statistics (Group-Level IDF & Background Set B)

    private static func parentDocumentID(for rec: InsightRecord) -> String {
        if let hashIdx = rec.stableID.firstIndex(of: "#") {
            return String(rec.stableID[..<hashIdx])
        }
        if rec.source == .calendar {
            return "CalendarSeries:\(rec.title.lowercased())"
        }
        return rec.stableID
    }

    private func rebuildCorpusStatistics() {
        var docTokens: [String: Set<String>] = [:]
        var names: Set<String> = []
        for entry in passages.values {
            docTokens[entry.parentDocID, default: []].formUnion(entry.allTokens)
            for t in entry.peopleTokens where t.count >= 3 { names.insert(t) }
        }
        knownNames = names

        let nDocs = max(1, docTokens.count)
        var df: [String: Int] = [:]
        for toks in docTokens.values {
            for t in toks where t.count >= 3 && !Self.stopwords.contains(t) {
                df[t, default: 0] += 1
            }
        }

        var idfMap: [String: Double] = [:]
        var bg: Set<String> = []
        let bgCutoff = nDocs >= 12 ? max(4, Int(Double(nDocs) * 0.25)) : Int.max
        for (tok, count) in df {
            idfMap[tok] = log(Double(nDocs + 1) / Double(count + 1))
            if count >= bgCutoff {
                bg.insert(tok)
            }
        }
        tokenIDF = idfMap
        backgroundTokens = bg
    }

    // MARK: - NLP, Fuzzy Names, Temporal & Vector Helpers

    private static func tokenize(_ text: String) -> Set<String> {
        Set(
            text.lowercased()
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { $0.count >= 2 }
        )
    }

    private static func extractContentTokens(from text: String) -> Set<String> {
        var out: Set<String> = []
        let tagger = NLTagger(tagSchemes: [.lexicalClass])
        tagger.string = text
        let opts: NLTagger.Options = [.omitPunctuation, .omitWhitespace]
        tagger.enumerateTags(in: text.startIndex..<text.endIndex, unit: .word, scheme: .lexicalClass, options: opts) { tag, range in
            if tag == .noun || tag == .verb || tag == .adjective || tag == .number || tag == .otherWord {
                let tok = String(text[range]).lowercased()
                if tok.count >= 3 && !stopwords.contains(tok) {
                    out.insert(tok)
                }
            }
            return true
        }
        return out.isEmpty ? tokenize(text) : out
    }

    private static func extractPriorAndCurrentUtterance(from cleaned: String) -> (prior: String, current: String) {
        let lines = cleaned.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if lines.count >= 2 {
            let curr = String(lines.last!.suffix(320))
            let prev = String(lines.dropLast().suffix(2).joined(separator: " ").suffix(220))
            return (prev, curr)
        }
        let tail = String(cleaned.suffix(340))
        if cleaned.count > 340, let firstSpace = tail.firstIndex(where: \.isWhitespace) {
            return ("", String(tail[firstSpace...]).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return ("", tail.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func extractProperNouns(from text: String) -> Set<String> {
        var out: Set<String> = []
        let tagger = NLTagger(tagSchemes: [.nameType])
        tagger.string = text
        let opts: NLTagger.Options = [.omitPunctuation, .omitWhitespace, .joinNames]
        tagger.enumerateTags(in: text.startIndex..<text.endIndex, unit: .word, scheme: .nameType, options: opts) { tag, range in
            if tag == .personalName || tag == .organizationName || tag == .placeName {
                let raw = String(text[range]).lowercased()
                for part in raw.components(separatedBy: CharacterSet.alphanumerics.inverted) where part.count >= 3 && !stopwords.contains(part) {
                    out.insert(part)
                }
            }
            return true
        }
        return out
    }

    private static func extractEntities(from text: String, knownNames: Set<String>) -> Set<String> {
        var out: Set<String> = []
        let tagger = NLTagger(tagSchemes: [.nameType])
        tagger.string = text
        let opts: NLTagger.Options = [.omitPunctuation, .omitWhitespace, .joinNames]
        tagger.enumerateTags(in: text.startIndex..<text.endIndex, unit: .word, scheme: .nameType, options: opts) { tag, range in
            if tag == .personalName || tag == .organizationName {
                let raw = String(text[range]).lowercased()
                for part in raw.components(separatedBy: CharacterSet.alphanumerics.inverted) where part.count >= 3 && !stopwords.contains(part) {
                    out.insert(part)
                }
            }
            return true
        }
        for tok in tokenize(text) where tok.count >= 3 && knownNames.contains(tok) {
            out.insert(tok)
        }
        return out
    }

    private static func expandFuzzyNames(tokens: Set<String>, knownNames: Set<String>) -> Set<String> {
        guard !knownNames.isEmpty else { return [] }
        var extra: Set<String> = []
        for tok in tokens where tok.count >= 4 {
            for name in knownNames where abs(name.count - tok.count) <= 2 && name.first == tok.first {
                let maxDist = tok.count >= 6 ? 2 : 1
                if editDistance(tok, name) <= maxDist {
                    extra.insert(name)
                }
            }
        }
        return extra
    }

    private static func editDistance(_ a: String, _ b: String) -> Int {
        let aChars = Array(a), bChars = Array(b)
        var dp = Array(0...bChars.count)
        for i in 1...aChars.count {
            var prev = dp[0]
            dp[0] = i
            for j in 1...bChars.count {
                let temp = dp[j]
                let cost = aChars[i - 1] == bChars[j - 1] ? 0 : 1
                dp[j] = min(dp[j] + 1, dp[j - 1] + 1, prev + cost)
                prev = temp
            }
        }
        return dp[bChars.count]
    }

    private struct SpokenDateInfo {
        var matchedDay: Date?
        var explicitHour: Int? // 0...23
        var explicitMinute: Int?
        var ambiguousMeridiem = false
        var hasDate: Bool { matchedDay != nil }
    }

    private static func parseSpokenDate(from sentence: String, relativeTo now: Date) -> SpokenDateInfo {
        var info = SpokenDateInfo()
        let normalized = sentence
            .replacingOccurrences(of: #"(?i)\ba\.m\."#, with: "am", options: .regularExpression)
            .replacingOccurrences(of: #"(?i)\bp\.m\."#, with: "pm", options: .regularExpression)
        let lower = normalized.lowercased()
        let cal = Calendar.current

        if lower.contains("day after tomorrow") {
            info.matchedDay = cal.date(byAdding: .day, value: 2, to: cal.startOfDay(for: now))
        } else if lower.contains("tomorrow") {
            info.matchedDay = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: now))
        } else if lower.contains("yesterday") {
            info.matchedDay = cal.date(byAdding: .day, value: -1, to: cal.startOfDay(for: now))
        } else if lower.contains("today") || lower.contains("tonight") || lower.contains("this evening") || lower.contains("this afternoon") || lower.contains("this morning") {
            info.matchedDay = cal.startOfDay(for: now)
        } else if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.date.rawValue) {
            let nsRange = NSRange(normalized.startIndex..<normalized.endIndex, in: normalized)
            if let match = detector.firstMatch(in: normalized, options: [], range: nsRange), let d = match.date {
                let matchedStr = (normalized as NSString).substring(with: match.range).lowercased()
                let hasDayWord = matchedStr.range(of: #"(mon|tue|wed|thu|fri|sat|sun|jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec|next|last|\d+/\d+)"#, options: .regularExpression) != nil
                if hasDayWord {
                    info.matchedDay = cal.startOfDay(for: d)
                }
            }
        }

        let pmContext = lower.contains("tonight") || lower.contains("evening") || lower.contains("afternoon")
        let amContext = lower.contains("morning")

        if let regex12 = try? NSRegularExpression(pattern: #"\b(1[0-2]|0?[1-9])(?::([0-5][0-9]))?\s*(am|pm)\b"#, options: .caseInsensitive),
           let m = regex12.firstMatch(in: lower, options: [], range: NSRange(lower.startIndex..<lower.endIndex, in: lower)),
           let hRange = Range(m.range(at: 1), in: lower),
           let apRange = Range(m.range(at: 3), in: lower),
           var h = Int(lower[hRange]) {
            let ap = String(lower[apRange])
            if ap == "pm" && h != 12 { h += 12 }
            if ap == "am" && h == 12 { h = 0 }
            info.explicitHour = h
            info.explicitMinute = (m.range(at: 2).location != NSNotFound) ? Int(lower[Range(m.range(at: 2), in: lower)!]) : nil
        } else if let regex24 = try? NSRegularExpression(pattern: #"\b([01]?[0-9]|2[0-3]):([0-5][0-9])\b"#),
                  let m = regex24.firstMatch(in: lower, options: [], range: NSRange(lower.startIndex..<lower.endIndex, in: lower)),
                  let hRange = Range(m.range(at: 1), in: lower),
                  let minRange = Range(m.range(at: 2), in: lower),
                  var h = Int(lower[hRange]),
                  let min = Int(lower[minRange]) {
            if pmContext && h >= 1 && h <= 11 {
                h += 12
                info.ambiguousMeridiem = false
            } else if amContext && h >= 1 && h <= 11 {
                info.ambiguousMeridiem = false
            } else {
                info.ambiguousMeridiem = (h >= 1 && h <= 12)
            }
            info.explicitHour = h
            info.explicitMinute = min
        } else if let regexBare = try? NSRegularExpression(pattern: #"\b(?:at|around|by|for)\s+(1[0-2]|0?[1-9])\b"#),
                  let m = regexBare.firstMatch(in: lower, options: [], range: NSRange(lower.startIndex..<lower.endIndex, in: lower)),
                  let hRange = Range(m.range(at: 1), in: lower),
                  var h = Int(lower[hRange]) {
            if pmContext && h >= 1 && h <= 11 {
                h += 12
                info.ambiguousMeridiem = false
            } else if amContext && h >= 1 && h <= 11 {
                info.ambiguousMeridiem = false
            } else {
                info.ambiguousMeridiem = true
            }
            info.explicitHour = h
            info.explicitMinute = nil
        }
        return info
    }

    private static func hasExplicitHourConflict(start: Date, info: SpokenDateInfo, cal: Calendar) -> Bool {
        guard let h = info.explicitHour else { return false }
        let startH = cal.component(.hour, from: start)
        let hourMatches = info.ambiguousMeridiem ? (startH == h || startH == (h % 12) + 12) : (startH == h)
        if !hourMatches { return true }
        if let m = info.explicitMinute, cal.component(.minute, from: start) != m { return true }
        return false
    }

    private static func calendarMatchesSpokenDate(start: Date, info: SpokenDateInfo) -> Bool {
        let cal = Calendar.current
        guard let day = info.matchedDay, cal.isDate(start, inSameDayAs: day), let h = info.explicitHour else {
            return false
        }
        let startH = cal.component(.hour, from: start)
        return info.ambiguousMeridiem ? (startH == h || startH == (h % 12) + 12) : (startH == h)
    }

    private static func normalizedVector(for text: String, using embedder: NLEmbedding) -> [Float]? {
        guard let raw = embedder.vector(for: text), !raw.isEmpty else { return nil }
        var vec = raw.map { Float($0) }
        var sumSq: Float = 0
        vDSP_svesq(vec, 1, &sumSq, vDSP_Length(vec.count))
        let norm = sqrt(sumSq)
        guard norm > 0 else { return nil }
        var inv = 1.0 / norm
        vDSP_vsmul(vec, 1, &inv, &vec, 1, vDSP_Length(vec.count))
        return vec
    }

    private static func dot(_ a: [Float], _ b: [Float]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var res: Float = 0
        vDSP_dotpr(a, 1, b, 1, &res, vDSP_Length(a.count))
        return Double(res)
    }

    private static func stableHash64(_ s: String) -> UInt64 {
        var h: UInt64 = 14695981039346656037
        for b in s.utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
        return h
    }

    private static func stableHash(_ s: String) -> String {
        String(stableHash64(s), radix: 16)
    }

    // MARK: - Compact Float16 Precomputed Vector Cache (No Stored Text — Content Hash -> Float16[512])

    private static var localVectorCacheURL: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Record", isDirectory: true)
            .appendingPathComponent("insights_vec_v3.bin")
    }

    private static func saveLocalVectorCache(_ map: [UInt64: [Float]]) {
        guard let url = localVectorCacheURL else { return }
        let data = encodeFloat16Vectors(map, maxEntries: 1_500)
        if data.isEmpty {
            removeLocalVectorCache()
            return
        }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    private static func loadLocalVectorCache(expectedDim: Int = 512) -> [UInt64: [Float]]? {
        guard let url = localVectorCacheURL, let data = readBoundedVectorFile(at: url) else { return nil }
        let decoded = decodeFloat16Vectors(data, expectedDim: expectedDim)
        return decoded.isEmpty ? nil : decoded
    }

    private static func removeLocalVectorCache() {
        if let url = localVectorCacheURL { try? FileManager.default.removeItem(at: url) }
    }

    private static func encodeFloat16Vectors(_ map: [UInt64: [Float]], maxEntries: Int) -> Data {
        guard let dim = map.values.first?.count, dim > 0, dim <= 2048 else { return Data() }
        // Deterministic key ordering avoids redundant rewrites/iCloud sync churn on unchanged caches.
        let entries = map
            .filter { $0.value.count == dim && $0.value.allSatisfy(\.isFinite) }
            .sorted { $0.key < $1.key }
            .prefix(maxEntries)
        guard !entries.isEmpty else { return Data() }
        var out = Data(capacity: 10 + entries.count * (8 + dim * 2))
        out.append(contentsOf: [0x56, 0x45, 0x30, 0x31]) // "VE01"
        var countLE = UInt32(entries.count).littleEndian
        var dimLE = UInt16(dim).littleEndian
        withUnsafeBytes(of: &countLE) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &dimLE) { out.append(contentsOf: $0) }
        for (key, vec) in entries {
            var kLE = key.littleEndian
            withUnsafeBytes(of: &kLE) { out.append(contentsOf: $0) }
            for f in vec {
                var bits = Float16(f).bitPattern.littleEndian
                withUnsafeBytes(of: &bits) { out.append(contentsOf: $0) }
            }
        }
        return out
    }

    private static func decodeFloat16Vectors(_ data: Data, expectedDim: Int) -> [UInt64: [Float]] {
        guard data.count >= 10,
              data.starts(with: [0x56, 0x45, 0x30, 0x31]) else { return [:] }
        let count = Int(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self).littleEndian })
        let dim = Int(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 8, as: UInt16.self).littleEndian })
        guard dim == expectedDim, dim > 0, count > 0, count <= 1_500 else { return [:] }
        let stride = 8 + dim * 2
        // Enforce exact serialized length (no trailing bytes or truncation).
        guard data.count == 10 + count * stride else { return [:] }

        var result: [UInt64: [Float]] = [:]
        result.reserveCapacity(count)
        data.withUnsafeBytes { raw in
            var offset = 10
            for _ in 0..<count {
                let key = raw.loadUnaligned(fromByteOffset: offset, as: UInt64.self).littleEndian
                offset += 8
                var vec = [Float](repeating: 0, count: dim)
                var allFinite = true
                for j in 0..<dim {
                    let bits = raw.loadUnaligned(fromByteOffset: offset + j * 2, as: UInt16.self).littleEndian
                    let val = Float(Float16(bitPattern: bits))
                    if !val.isFinite {
                        allFinite = false
                        break
                    }
                    vec[j] = val
                }
                offset += dim * 2
                guard allFinite else { continue }
                var sumSq: Float = 0
                vDSP_svesq(vec, 1, &sumSq, vDSP_Length(dim))
                let norm = sqrt(sumSq)
                guard norm.isFinite, norm > 0.1 else { continue }
                var inv = 1.0 / norm
                vDSP_vsmul(vec, 1, &inv, &vec, 1, vDSP_Length(dim))
                result[key] = vec
            }
        }
        return result
    }

    // MARK: - In-Memory SQLite FTS5 Store (Zero Private Text Written to Disk)

    private static func removeLegacyOnDiskDatabase() {
        let fm = FileManager.default
        guard let dir = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Record", isDirectory: true) else { return }
        for name in ["insights_v2.sqlite", "insights_v2.sqlite-wal", "insights_v2.sqlite-shm"] {
            try? fm.removeItem(at: dir.appendingPathComponent(name))
        }
    }

    private static func openInMemoryDatabase() -> OpaquePointer? {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(":memory:", &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK,
              let handle else {
            if let handle { sqlite3_close(handle) }
            return nil
        }
        let createSQL = """
        CREATE VIRTUAL TABLE passages_fts USING fts5(
            stable_id UNINDEXED,
            source UNINDEXED,
            title,
            people,
            body,
            tokenize='porter unicode61'
        );
        """
        guard sqlite3_exec(handle, createSQL, nil, nil, nil) == SQLITE_OK else {
            sqlite3_close(handle)
            return nil
        }
        return handle
    }

    private func replaceSQLiteSnapshot(with records: [InsightRecord]) -> Bool {
        guard let db else { return true }
        guard sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK else { return false }
        var ok = sqlite3_exec(db, "DELETE FROM passages_fts;", nil, nil, nil) == SQLITE_OK
        var stmt: OpaquePointer?
        if ok {
            let sql = "INSERT INTO passages_fts(stable_id, source, title, people, body) VALUES(?, ?, ?, ?, ?);"
            ok = sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK
        }
        if ok, let stmt {
            for rec in records {
                let people = ([rec.senderName].compactMap { $0 } + rec.attendees).joined(separator: " ")
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                sqlite3_bind_text(stmt, 1, rec.stableID, -1, Self.sqliteTransient)
                sqlite3_bind_text(stmt, 2, rec.source.rawValue, -1, Self.sqliteTransient)
                sqlite3_bind_text(stmt, 3, rec.title, -1, Self.sqliteTransient)
                sqlite3_bind_text(stmt, 4, people, -1, Self.sqliteTransient)
                sqlite3_bind_text(stmt, 5, rec.passageText, -1, Self.sqliteTransient)
                if sqlite3_step(stmt) != SQLITE_DONE {
                    ok = false
                    break
                }
            }
        }
        sqlite3_finalize(stmt)
        if ok {
            return sqlite3_exec(db, "COMMIT;", nil, nil, nil) == SQLITE_OK
        } else {
            sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
            return false
        }
    }

    private func deleteSQLiteByExactPrefix(_ prefix: String) {
        guard let db else { return }
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM passages_fts WHERE substr(stable_id, 1, ?1) = ?2;", -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_int(stmt, 1, Int32(prefix.count))
            sqlite3_bind_text(stmt, 2, prefix, -1, Self.sqliteTransient)
            sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
    }

    private func queryFTS5(tokens: Set<String>, enabledSources: Set<InsightSource>) -> [String: (rank: Int, bm25: Double)] {
        guard let db, !tokens.isEmpty, !enabledSources.isEmpty else { return [:] }
        // Prioritize highest-IDF terms so noisy words never crowd out specific entities/topics.
        let rankedTokens = tokens.sorted { (tokenIDF[$0] ?? 2.5) > (tokenIDF[$1] ?? 2.5) }
        let safeTerms = rankedTokens.compactMap { t -> String? in
            let clean = t.filter { $0.isLetter || $0.isNumber }
            guard clean.count >= 3 else { return nil }
            return clean.count >= 4 ? "\"\(clean)\"*" : "\"\(clean)\""
        }.prefix(16)
        guard !safeTerms.isEmpty else { return [:] }
        let matchQuery = safeTerms.joined(separator: " OR ")
        let orderedSources = enabledSources.map(\.rawValue).sorted()
        let placeholders = orderedSources.enumerated().map { "?\($0.offset + 2)" }.joined(separator: ",")

        var hits: [String: (rank: Int, bm25: Double)] = [:]
        var stmt: OpaquePointer?
        let sql = """
        SELECT stable_id, bm25(passages_fts, 0.0, 0.0, 4.0, 3.0, 1.0) AS score
        FROM passages_fts
        WHERE passages_fts MATCH ?1 AND source IN (\(placeholders))
        ORDER BY score ASC
        LIMIT 50;
        """
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, matchQuery, -1, Self.sqliteTransient)
            for (idx, src) in orderedSources.enumerated() {
                sqlite3_bind_text(stmt, Int32(idx + 2), src, -1, Self.sqliteTransient)
            }
            var rank = 0
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let idC = sqlite3_column_text(stmt, 0) else { continue }
                let id = String(cString: idC)
                let score = sqlite3_column_double(stmt, 1)
                rank += 1
                hits[id] = (rank, score)
            }
        }
        sqlite3_finalize(stmt)
        return hits
    }
}
