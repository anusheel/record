import Foundation
import SwiftUI
import UniformTypeIdentifiers
#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif
#if canImport(FoundationModels)
import FoundationModels
#endif

extension Color {
    /// Lighter Imagine sky/azure blue accent shared across macOS and iOS.
    static let imagineAccent = Color(red: 0.22, green: 0.59, blue: 0.98)
}

extension ShapeStyle where Self == Color {
    static var imagineAccent: Color { Color.imagineAccent }
}

/// Shared multi-color source pill for Live Insights cards across the overlay and main app.
struct RecallSourceBadge: View {
    let source: String

    private var color: Color {
        switch source.lowercased() {
        case "mail": return .blue
        case "notes": return .yellow
        case "calendar": return .red
        case "transcript": return .green
        default: return .purple
        }
    }

    var body: some View {
        Text(source)
            .font(.system(size: 10, weight: .semibold))
            .padding(.horizontal, 6.5)
            .padding(.vertical, 2)
            .background(color.opacity(0.16), in: Capsule())
            .foregroundStyle(color)
    }
}

struct DataSovereigntyPillar: Identifiable, Sendable {
    var id: String { title }
    let icon: String
    let color: Color
    let title: String
    let detail: String

    static func pillars(gpuLabel: String) -> [DataSovereigntyPillar] {
        [
            DataSovereigntyPillar(
                icon: "person.crop.circle.badge.xmark",
                color: .imagineAccent,
                title: "No Login. No Backend. No Database.",
                detail: "We don't even have a backend or database on our side. No accounts, no servers, and nothing is ever sent to us."
            ),
            DataSovereigntyPillar(
                icon: "airplane",
                color: .green,
                title: "Works in Airplane Mode (100% On-Device)",
                detail: "Recording, transcription (\(gpuLabel)), summaries, and search run completely offline via Apple Silicon and Apple Intelligence."
            ),
            DataSovereigntyPillar(
                icon: "eye.slash",
                color: .blue,
                title: "Zero Tracking",
                detail: "Zero analytics, zero telemetry, and zero third-party analytics or tracking SDKs."
            ),
            DataSovereigntyPillar(
                icon: "arrow.down.circle",
                color: .purple,
                title: "One-Time Model Download",
                detail: "Only external dependency is the [open voice model](https://huggingface.co/anusheel/imagine-record-asr) downloaded once at startup (SHA-256 verified). Sync uses only your private iCloud Drive."
            ),
            DataSovereigntyPillar(
                icon: "chevron.left.forwardslash.chevron.right",
                color: .teal,
                title: "Open Source & Provided As-Is",
                detail: "Download, build, and run it yourself. This app is provided as-is: if something isn't working, sorry we can't help, please submit a code fix on GitHub."
            ),
        ]
    }
}

/// 100% on-device Apple Intelligence 1-line recording title generator (saved to `title.txt` so it syncs via iCloud).
enum RecordingTitleGenerator {
    static func readTitle(in directory: URL) -> String? {
        let url = directory.appendingPathComponent("title.txt")
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let cleaned = sanitize(raw)
        return cleaned.isEmpty ? nil : cleaned
    }

    static func sanitize(_ raw: String) -> String {
        let firstLine = raw
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? ""
        var s = firstLine
        while let first = s.first, first == "#" || first == "*" || first == "\"" || first == "'" || first == "-" || first == "•" {
            s.removeFirst()
            s = s.trimmingCharacters(in: .whitespaces)
        }
        while let last = s.last, last == "\"" || last == "'" || last == "*" || last == "." {
            s.removeLast()
            s = s.trimmingCharacters(in: .whitespaces)
        }
        if s.count > 68 {
            s = String(s.prefix(67)).trimmingCharacters(in: .whitespaces) + "…"
        }
        return s
    }

    static func generateAndSave(transcript: String, in directory: URL) async -> String? {
        let body = transcript
            .replacingOccurrences(of: #"(?m)^#.*$"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\[[^\]]+\]\s*"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\*\*[^*]+\*\*\s*"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard body.count >= 45 else { return nil }

        #if canImport(FoundationModels)
        if #available(macOS 26.0, iOS 26.0, *) {
            let model = SystemLanguageModel(guardrails: .permissiveContentTransformations)
            guard model.isAvailable else { return nil }
            let snippet = String(body.prefix(1800))
            do {
                let session = LanguageModelSession(model: model, instructions: """
                    Write a clear, concise 3 to 6 word title summarizing the main topic of this voice recording transcript.
                    Return ONLY the title text. No quotes, no markdown, no labels, no trailing punctuation.
                    """)
                let resp = try await session.respond(to: snippet)
                let title = sanitize(resp.content)
                guard title.count >= 4 else { return nil }
                let url = directory.appendingPathComponent("title.txt")
                try? title.write(to: url, atomically: true, encoding: .utf8)
                return title
            } catch {
                return nil
            }
        }
        #endif
        return nil
    }
}

/// Full-transcript on-device Q&A helper using Apple FoundationModels.
/// For short recordings (<= 9,000 chars), sends the entire transcript in 1 pass.
/// For long recordings (e.g. 45-60 min calls), scans overlapping chunks across 100% of the transcript
/// so the AI reads every word without brittle keyword filtering, then synthesizes a grounded answer.
enum OnDeviceTranscriptQA {
    static let insufficientInfoMessage = "I couldn’t find enough relevant information in your recordings to answer this question."

    /// Detects when an on-device model reply is a pure abstention (no supported facts found),
    /// while preserving partial answers that include supported facts alongside what was missing.
    static func isPureAbstention(_ text: String, citedCount: Int) -> Bool {
        let norm = text
            .replacingOccurrences(of: "’", with: "'")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if norm.isEmpty { return true }
        if norm.hasPrefix("i couldn't find enough relevant information")
            || norm.hasPrefix("i could not find enough relevant information")
            || norm.hasPrefix("there is not enough relevant information")
            || norm.hasPrefix("no relevant information") {
            return true
        }
        guard citedCount == 0 else { return false }
        let hasBullets = norm.contains("\n- ") || norm.contains("\n* ") || norm.hasPrefix("- ") || norm.hasPrefix("* ")
        guard !hasBullets else { return false }
        let phrases = [
            "couldn't find enough relevant information",
            "could not find enough relevant information",
            "couldn't find any relevant information",
            "could not find any relevant information",
            "couldn't find any mention",
            "could not find any mention",
            "no mention of",
            "not mentioned in the provided recordings",
            "not mentioned in your recordings",
            "not mentioned in this recording",
            "do not contain any information",
            "don't contain any information",
            "does not contain any information",
            "doesn't contain any information",
            "none of the provided recordings"
        ]
        return phrases.contains { norm.contains($0) }
    }

    static func chunkTranscript(_ text: String, chunkSize: Int = 7_500, overlap: Int = 400) -> [String] {
        guard text.count > chunkSize else { return [text] }
        var chunks: [String] = []
        var start = text.startIndex
        let step = max(1000, chunkSize - overlap)
        while start < text.endIndex {
            let end = text.index(start, offsetBy: chunkSize, limitedBy: text.endIndex) ?? text.endIndex
            chunks.append(String(text[start..<end]))
            if end == text.endIndex { break }
            start = text.index(start, offsetBy: step, limitedBy: text.endIndex) ?? text.endIndex
            if chunks.count >= 32 { break } // Covers ~230k chars (~38,000 words / 4+ hours of speech)
        }
        return chunks
    }

    /// Scans all chunks of a long recording and returns a combined context of every relevant finding/quote.
    /// Returns `nil` if the transcript fits in a single pass (caller can pass `fullText` directly).
    static func extractRelevantNotesFromLongTranscript(
        fullText: String,
        title: String,
        question: String,
        historyBlock: String
    ) async -> String? {
        guard fullText.count > 9_000 else { return nil }
        #if canImport(FoundationModels)
        if #available(macOS 26.0, iOS 26.0, *) {
            let model = SystemLanguageModel(guardrails: .permissiveContentTransformations)
            guard model.isAvailable else { return nil }
            let chunks = chunkTranscript(fullText)
            var findings: [String] = []
            for (idx, chunk) in chunks.enumerated() {
                if Task.isCancelled { return nil }
                do {
                    let session = LanguageModelSession(model: model, instructions: """
                        You are reading part \(idx + 1) of \(chunks.count) of a recorded conversation titled "\(title)".
                        Extract ONLY facts, quotes, or explicit mentions directly relevant to the user's question.
                        Never guess, infer unstated facts, or fabricate details.
                        Keep timestamps if present. If this part has NOTHING directly relevant, reply ONLY: NONE
                        """)
                    let prompt = "\(historyBlock)QUESTION: \(question)\n\nTRANSCRIPT PART \(idx + 1)/\(chunks.count):\n\(chunk)"
                    let resp = try await session.respond(to: prompt, options: GenerationOptions(sampling: .greedy))
                    let ans = resp.content.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !ans.isEmpty && ans.uppercased() != "NONE" && !ans.uppercased().hasPrefix("NONE.") {
                        findings.append("[Part \(idx + 1)/\(chunks.count)]\n\(ans)")
                    }
                } catch {
                    continue
                }
            }
            if !findings.isEmpty {
                return findings.joined(separator: "\n\n")
            }
            // Every chunk returned NONE: signal that the full transcript had no relevant information.
            return ""
        }
        #endif
        return nil
    }
}

/// Matches Markdown answer lines to their cited recordings so each search result can render
/// its clickable recording link inline right below that bullet/paragraph instead of dumping all links at the end.
enum InlineSourceMatcher {
    struct Candidate: Sendable {
        let id: String
        let title: String
        let date: Date
        let dateLabel: String
    }

    private static let stopWords: Set<String> = [
        "the", "and", "for", "with", "from", "about", "that", "this", "into", "over",
        "your", "have", "call", "meeting", "recording", "session", "notes", "discussion"
    ]

    private static func normalize(_ s: String) -> String {
        let stripped = s
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "__", with: "")
            .replacingOccurrences(of: "`", with: "")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .replacingOccurrences(of: "\u{202F}", with: " ")
            .lowercased()
        return stripped.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func significantWords(_ normalized: String) -> [String] {
        normalized
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count >= 3 && !stopWords.contains($0) }
    }

    static func matchLine(_ rawLine: String, candidates: [Candidate], allowSingleCandidate: Bool = false) -> [String] {
        guard candidates.count > 1 || (allowSingleCandidate && candidates.count == 1) else { return [] }
        let normLine = normalize(rawLine)
        guard !normLine.isEmpty else { return [] }

        // Extract the lead label (text before the first ":" or "(") for fuzzy title matching
        // so incidental topic words deep inside a bullet body never trigger a false match.
        let leadPrefix: String = {
            var s = normLine
            if s.hasPrefix("- ") || s.hasPrefix("* ") { s = String(s.dropFirst(2)) }
            if let cut = s.firstIndex(where: { $0 == ":" || $0 == "(" || $0 == "—" }) {
                return String(s[..<cut]).trimmingCharacters(in: .whitespaces)
            }
            return String(s.prefix(80))
        }()

        var matched: [String] = []
        var seen: Set<String> = []

        // Pass 1: Explicit date + time citations first (disambiguates recurring meetings with identical titles).
        for c in candidates {
            guard !seen.contains(c.id) else { continue }
            let monthDay = normalize(c.date.formatted(.dateTime.month(.abbreviated).day()))
            let timePart = normalize(c.date.formatted(date: .omitted, time: .shortened))
            if !monthDay.isEmpty && !timePart.isEmpty && normLine.contains(monthDay) && normLine.contains(timePart) {
                matched.append(c.id); seen.insert(c.id); continue
            }
            let normDateLabel = normalize(c.dateLabel)
            if normDateLabel.count >= 8 && normLine.contains(normDateLabel) {
                matched.append(c.id); seen.insert(c.id); continue
            }
        }
        if !matched.isEmpty { return matched }

        // Pass 2: Direct full-title or lead-label match (only when no date+time disambiguator matched).
        for c in candidates {
            guard !seen.contains(c.id) else { continue }
            let normTitle = normalize(c.title)
            if normTitle.count >= 8 && normLine.contains(normTitle) {
                matched.append(c.id); seen.insert(c.id); continue
            }
            let titleWords = significantWords(normTitle)
            if titleWords.count >= 3 && !leadPrefix.isEmpty {
                let needed = max(3, Int(ceil(Double(titleWords.count) * 0.75)))
                let hits = titleWords.filter { leadPrefix.contains($0) }.count
                if hits >= needed {
                    matched.append(c.id); seen.insert(c.id); continue
                }
            }
        }
        return matched
    }

    /// Precomputes per-line matches and returns any candidate IDs that did not match any line.
    /// Single-source answers (including recording-scoped threads) keep their single link cleanly at the bottom
    /// instead of interrupting an arbitrary bullet in the middle of the summary.
    static func mapLines(_ markdown: String, candidates: [Candidate]) -> (lineMatches: [[String]], unmatchedIDs: [String]) {
        let lines = markdown.components(separatedBy: "\n")
        guard candidates.count > 1 else {
            return (Array(repeating: [], count: lines.count), candidates.map(\.id))
        }
        var placed: Set<String> = []
        let perLine: [[String]] = lines.map { raw in
            let ids = matchLine(raw, candidates: candidates)
            for id in ids { placed.insert(id) }
            return ids
        }
        let unmatched = candidates.map(\.id).filter { !placed.contains($0) }
        return (perLine, unmatched)
    }

    /// Returns only the candidate IDs actually cited anywhere in `markdown`, preserving order.
    static func citedIDs(in markdown: String, candidates: [Candidate]) -> [String] {
        guard !candidates.isEmpty else { return [] }
        var seen: Set<String> = []
        var ordered: [String] = []
        for raw in markdown.components(separatedBy: "\n") {
            for id in matchLine(raw, candidates: candidates, allowSingleCandidate: true) {
                if seen.insert(id).inserted {
                    ordered.append(id)
                }
            }
        }
        return ordered
    }
}

// MARK: - On-Device Structured Meeting Summary & Scratchpad Notes (macOS & iOS)

enum MeetingSummaryGenerator {
    static let summaryFilename = "summary.md"
    static let notesFilename = "notes.md"
    static let promptFilename = "notes-prompt.md"
    static let customPromptKey = "imagine_custom_notes_prompt"

    /// Resolves `notes-prompt.md` inside the shared iCloud Drive Documents folder (sibling of `Recordings/`)
    /// so custom summary prompts sync across macOS, iOS, and iPadOS without polluting the recordings list.
    private static func iCloudPromptURL() -> URL? {
        let fm = FileManager.default
        if let container = fm.url(forUbiquityContainerIdentifier: "iCloud.iCloud.ai.imagine.record") {
            let docs = container.appendingPathComponent("Documents", isDirectory: true)
            try? fm.createDirectory(at: docs, withIntermediateDirectories: true)
            return docs.appendingPathComponent(promptFilename)
        }
        #if os(macOS)
        let mobileDocs = fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/iCloud~iCloud~ai~imagine~record/Documents", isDirectory: true)
        if fm.fileExists(atPath: mobileDocs.path) {
            return mobileDocs.appendingPathComponent(promptFilename)
        }
        #endif
        return nil
    }

    private static func readCustomPrompt() -> String? {
        let fm = FileManager.default
        if let url = iCloudPromptURL() {
            let stub = url.deletingLastPathComponent().appendingPathComponent(".\(promptFilename).icloud")
            if fm.fileExists(atPath: stub.path) {
                try? fm.startDownloadingUbiquitousItem(at: stub)
            }
            if let raw = try? String(contentsOf: url, encoding: .utf8) {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    UserDefaults.standard.set(trimmed, forKey: customPromptKey)
                    return trimmed
                }
            }
        }
        let saved = (UserDefaults.standard.string(forKey: customPromptKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return saved.isEmpty ? nil : saved
    }

    static let defaultPrompt: String = """
    Write high-signal, scannable meeting notes from the transcript and any user-provided notes, as if taken by an attentive, highly capable colleague.

    Structure & Formatting:
    - Start directly with a concise, descriptive `#` title reflecting the primary subject. No preamble or intro filler.
    - Include `## Attendees` ONLY if participant names (and affiliations/roles, if stated) are explicitly spoken in the transcript or written in user notes. Never guess identities or confuse people merely mentioned with actual attendees.
    - Organize the body under dynamic, topic-specific `##` headings based solely on what was actually discussed. Avoid rigid templates. Use concise bullets (`- `) and nested bullets (`  - `) for supporting detail, with selective **bolding** for key terms, decisions, or figures.
    - Include `## Next Steps` ONLY when concrete action items, commitments, deadlines, or unresolved questions were actually stated.
    - Omit any section that has no real content. If the transcript is very brief or a quick test, write only 1-2 plain sentences summarizing what was actually said.

    Substance & User Notes:
    - If the user provided manual notes, treat them as the priority backbone: preserve every point they noted, enrich each with relevant context and specifics from the transcript, and include important transcript points they missed without duplicating anything.
    - Capture key discussion points, insights, reasoning, decisions, disagreements, trade-offs, and exact facts, figures, dates, and examples.
    - Scale depth and length strictly to the substance and complexity of the conversation. Eliminate repetition, small talk, and filler while preserving nuance.

    Accuracy:
    - Ground every statement strictly in the transcript and user-provided notes.
    - Never fabricate details, attendees, projects, decisions, commitments, numbers, or speaker identities.
    """

    static var activePrompt: String {
        readCustomPrompt() ?? defaultPrompt
    }

    static var hasCustomPrompt: Bool {
        let saved = (UserDefaults.standard.string(forKey: customPromptKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return !saved.isEmpty && saved != defaultPrompt
    }

    static func saveCustomPrompt(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let isDefault = trimmed.isEmpty || trimmed == defaultPrompt
        if isDefault {
            UserDefaults.standard.removeObject(forKey: customPromptKey)
            if let url = iCloudPromptURL() {
                try? FileManager.default.removeItem(at: url)
            }
        } else {
            UserDefaults.standard.set(trimmed, forKey: customPromptKey)
            if let url = iCloudPromptURL() {
                try? trimmed.write(to: url, atomically: true, encoding: .utf8)
            }
        }
    }

    static func readSummary(in directory: URL, fallbackMarkdown: String? = nil) -> String? {
        let url = directory.appendingPathComponent(summaryFilename)
        if let raw = try? String(contentsOf: url, encoding: .utf8) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        if let md = fallbackMarkdown, let embedded = extractEmbeddedSummary(from: md) {
            return embedded
        }
        return nil
    }

    /// Extracts an existing `## Summary` or `## Notes` section from imported Markdown files that store
    /// summary and transcript in one document (stopping before `## Transcript`).
    static func extractEmbeddedSummary(from markdown: String) -> String? {
        let lines = markdown.components(separatedBy: "\n")
        var capturing = false
        var collected: [String] = []
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let lower = trimmed.lowercased()
            if lower.hasPrefix("## transcript") || lower.hasPrefix("# transcript") {
                break
            }
            if lower.hasPrefix("## summary") || lower.hasPrefix("## notes") || lower.hasPrefix("## meeting notes") || lower.hasPrefix("## key takeaways") {
                capturing = true
                collected.append(line)
                continue
            }
            if capturing {
                collected.append(line)
            }
        }
        let result = collected.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return result.count >= 24 ? result : nil
    }

    static func writeSummary(_ text: String, in directory: URL) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        try? trimmed.write(to: directory.appendingPathComponent(summaryFilename), atomically: true, encoding: .utf8)
    }

    static func readUserNotes(in directory: URL) -> String {
        let url = directory.appendingPathComponent(notesFilename)
        let stub = directory.appendingPathComponent(".\(notesFilename).icloud")
        if FileManager.default.fileExists(atPath: stub.path) {
            try? FileManager.default.startDownloadingUbiquitousItem(at: stub)
        }
        return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }

    @discardableResult
    static func writeUserNotes(_ text: String, in directory: URL) -> Bool {
        let fm = FileManager.default
        let url = directory.appendingPathComponent(notesFilename)
        let stub = directory.appendingPathComponent(".\(notesFilename).icloud")
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            var ok = true
            if fm.fileExists(atPath: url.path) {
                do { try fm.removeItem(at: url) } catch { ok = false }
            }
            if fm.fileExists(atPath: stub.path) {
                do { try fm.removeItem(at: stub) } catch { ok = false }
            }
            return ok
        } else {
            do {
                try text.write(to: url, atomically: true, encoding: .utf8)
                return true
            } catch {
                return false
            }
        }
    }

    /// Strips Markdown `# Recording ...` headers, `[MM:SS]` timestamps, and `**Speaker:**` prefixes
    /// to extract only actual spoken words so silent or test recordings never trigger summary generation.
    static func extractSpokenBody(from transcript: String) -> String {
        let lines = transcript.components(separatedBy: .newlines)
        var bodyLines: [String] = []
        for raw in lines {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("# ") || trimmed.hasPrefix("## ") {
                continue
            }
            // Strip leading "[00:05] " and "**Speaker:** "
            var text = trimmed
            if let r = text.range(of: #"^\[\d{2}:\d{2}\]\s*"#, options: .regularExpression) {
                text.removeSubrange(r)
            }
            if let r = text.range(of: #"^\*\*[^*]+:\*\*\s*"#, options: .regularExpression) {
                text.removeSubrange(r)
            }
            let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty {
                bodyLines.append(clean)
            }
        }
        return bodyLines.joined(separator: "\n")
    }

    private static func wordCount(_ text: String) -> Int {
        text.components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .count
    }

    /// Rejects clearly fabricated on-device summaries (e.g., synthetic placeholder names or extreme
    /// expansion on short transcripts).
    private static func isLikelyHallucinated(summary: String, sourceTranscript: String, userNotes: String) -> Bool {
        let combinedSourceLower = (sourceTranscript + "\n" + userNotes).lowercased()
        let summaryLower = summary.lowercased()

        // Classic synthetic persona names small LLMs hallucinate when given sparse input.
        let syntheticPersonas = ["alice johnson", "bob smith", "charlie brown", "dana white", "john doe", "jane doe"]
        for name in syntheticPersonas {
            if summaryLower.contains(name) && !combinedSourceLower.contains(name) {
                return true
            }
        }

        // Guard against extreme expansion on brief recordings (< 80 source words).
        let sourceWords = wordCount(sourceTranscript) + wordCount(userNotes)
        let summaryWords = wordCount(summary)
        if sourceWords < 80 && summaryWords > max(sourceWords * 3, 60) {
            return true
        }
        return false
    }

    /// Generates and caches a high-signal structured meeting summary on-device using Apple FoundationModels.
    static func generateAndSave(
        transcript: String,
        userNotes: String = "",
        in directory: URL,
        force: Bool = false
    ) async -> String? {
        if !force, let existing = readSummary(in: directory) {
            return existing
        }
        let spokenBody = extractSpokenBody(from: transcript)
        let spokenWords = wordCount(spokenBody)
        let cleanNotes = userNotes.trimmingCharacters(in: .whitespacesAndNewlines)
        let notesWords = wordCount(cleanNotes)

        // Require genuine spoken content (>= 15 words) or substantive user notes (>= 6 words)
        // so silent screen recordings and brief mic tests never trigger fabricated summaries.
        guard spokenWords >= 15 || notesWords >= 6 else { return nil }

        // Pass the original transcript (without the `# Recording ...` header line) so speaker labels stay intact.
        let cleanTranscript = transcript
            .components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("# Recording") }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        #if canImport(FoundationModels)
        if #available(macOS 26.0, iOS 26.0, *) {
            let model = SystemLanguageModel(guardrails: .permissiveContentTransformations)
            guard model.availability == .available else { return nil }
            let instructions = activePrompt

            // For long recordings, distill chunks first so nothing is truncated before final synthesis.
            let preparedSource: String
            if cleanTranscript.count > 9_000 {
                let chunks = splitChunks(cleanTranscript, maxChars: 7_500, maxChunks: 32)
                var distilled: [String] = []
                for (idx, chunk) in chunks.enumerated() {
                    if Task.isCancelled { return nil }
                    let s = LanguageModelSession(model: model, instructions: "Extract only concrete facts, decisions, trade-offs, disagreements, numbers, names, dates, and action items in terse plain bullets. Never invent details. No preamble or filler.")
                    if let resp = try? await s.respond(to: "Part \(idx + 1)/\(chunks.count):\n\(chunk)", options: GenerationOptions(sampling: .greedy)) {
                        let t = resp.content.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !t.isEmpty { distilled.append(t) }
                    }
                }
                preparedSource = distilled.isEmpty ? String(cleanTranscript.prefix(9_000)) : distilled.joined(separator: "\n\n")
            } else {
                preparedSource = cleanTranscript
            }

            if Task.isCancelled { return nil }
            var prompt = ""
            if !cleanNotes.isEmpty {
                prompt += "USER SCRATCHPAD NOTES (prioritize and expand with transcript facts):\n\(String(cleanNotes.prefix(2_500)))\n\n"
            }
            if !preparedSource.isEmpty {
                prompt += "TRANSCRIPT:\n\(String(preparedSource.prefix(9_500)))"
            }

            do {
                let session = LanguageModelSession(model: model, instructions: instructions)
                let resp = try await session.respond(to: prompt, options: GenerationOptions(sampling: .greedy))
                if Task.isCancelled { return nil }
                let cleaned = sanitizeOutput(resp.content)
                guard cleaned.count >= 16,
                      !isLikelyHallucinated(summary: cleaned, sourceTranscript: spokenBody, userNotes: cleanNotes) else {
                    return nil
                }
                writeSummary(cleaned, in: directory)
                return cleaned
            } catch {
                return nil
            }
        }
        #endif
        return nil
    }

    private static func splitChunks(_ text: String, maxChars: Int, maxChunks: Int) -> [String] {
        var out: [String] = []
        var idx = text.startIndex
        while idx < text.endIndex && out.count < maxChunks {
            let end = text.index(idx, offsetBy: maxChars, limitedBy: text.endIndex) ?? text.endIndex
            out.append(String(text[idx..<end]))
            idx = end
        }
        return out
    }

    /// Strips one or more leading markdown/unicode bullet markers (`- `, `* `, `• `, `◦ `) so UI never renders `• - text`.
    static func stripLeadingBulletMarkers(_ trimmedLine: String) -> String {
        var cur = trimmedLine.trimmingCharacters(in: .whitespaces)
        while true {
            if cur.hasPrefix("- ") || cur.hasPrefix("* ") || cur.hasPrefix("• ") || cur.hasPrefix("◦ ") {
                cur = String(cur.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            } else {
                break
            }
        }
        return cur
    }

    private static func sanitizeOutput(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Strip accidental code fences if the model wrapped markdown in ```markdown ... ```
        if s.hasPrefix("```") {
            let lines = s.components(separatedBy: "\n")
            if lines.count >= 3 && lines.last?.trimmingCharacters(in: .whitespaces) == "```" {
                s = lines.dropFirst().dropLast().joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        // Replace em-dashes with commas/colons to enforce plain punctuation style.
        s = s.replacingOccurrences(of: " — ", with: ": ")
        s = s.replacingOccurrences(of: "—", with: ", ")
        // Collapse accidental double bullet markers (e.g. "- - Item" or "• - Item") into a single "- Item".
        let normalized = s.components(separatedBy: "\n").map { line -> String in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("• ") || trimmed.hasPrefix("◦ ") {
                let indent = (line.hasPrefix("  ") || line.hasPrefix("\t")) ? "  " : ""
                return "\(indent)- \(stripLeadingBulletMarkers(trimmed))"
            }
            return line
        }
        return normalized.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Copies Markdown summaries and answers onto the system pasteboard as HTML, RTF, and plain Markdown
/// so pasting into Slack, Apple Notes, Notion, Gmail, or Google Docs renders crisp headings and bullets,
/// while plain-text editors (Obsidian, Cursor, VS Code, Terminal) receive clean Markdown.
/// Rich-text transferable wrapper for sharing meeting summaries while preserving
/// headings, bullet points, nested lists, and bold formatting across macOS share targets.
struct ShareableSummary: Transferable, Sendable {
    let title: String
    let markdown: String

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .rtf) { item in
            let rtf = await MainActor.run { RichTextPasteboard.renderRTF(item.markdown) }
            return rtf ?? Data(item.markdown.utf8)
        }
        DataRepresentation(exportedContentType: .html) { item in
            Data(RichTextPasteboard.renderHTML(item.markdown).utf8)
        }
        ProxyRepresentation(exporting: \.markdown)
    }
}

enum RichTextPasteboard {
    private enum Block {
        case heading(level: Int, text: String)
        case bullet(level: Int, text: String)
        case numbered(index: Int, text: String)
        case paragraph(String)
    }

    private enum InlineSpan {
        case text(String)
        case bold(String)
        case italic(String)
        case code(String)
        case link(label: String, url: String)
    }

    @MainActor
    static func copyMarkdown(_ markdown: String) {
        let html = renderHTML(markdown)
        let rtf = renderRTF(markdown)
        #if canImport(AppKit)
        let pb = NSPasteboard.general
        pb.clearContents()
        let item = NSPasteboardItem()
        item.setString(markdown, forType: .string)
        item.setString(html, forType: .html)
        if let rtf {
            item.setData(rtf, forType: .rtf)
        }
        pb.writeObjects([item])
        #elseif canImport(UIKit)
        var item: [String: Any] = [
            UTType.utf8PlainText.identifier: markdown,
            UTType.html.identifier: Data(html.utf8),
        ]
        if let rtf {
            item[UTType.rtf.identifier] = rtf
        }
        UIPasteboard.general.setItems([item], options: [:])
        #endif
    }

    static func renderHTML(_ markdown: String) -> String {
        let blocks = parseBlocks(markdown)
        var out = "<meta charset=\"utf-8\"><div style=\"font-family: -apple-system, BlinkMacSystemFont, 'SF Pro Text', sans-serif; font-size: 14px; line-height: 1.45;\">"
        var inUL = false
        var inSubUL = false
        var inOL = false

        func closeLists() {
            if inSubUL { out += "</ul></li>"; inSubUL = false }
            if inUL { out += "</ul>"; inUL = false }
            if inOL { out += "</ol>"; inOL = false }
        }

        for (idx, block) in blocks.enumerated() {
            switch block {
            case .heading(let level, let text):
                closeLists()
                let tag = level <= 1 ? "h1" : (level == 2 ? "h2" : "h3")
                let size = level <= 1 ? "18px" : (level == 2 ? "15px" : "14px")
                let marginTop = idx == 0 ? "0" : "14px"
                out += "<\(tag) style=\"font-size: \(size); font-weight: 600; margin: \(marginTop) 0 6px 0;\">\(renderInlineHTML(text))</\(tag)>"

            case .bullet(let level, let text):
                if inOL { out += "</ol>"; inOL = false }
                let clamped = level > 0 ? 1 : 0
                if clamped == 0 {
                    if inSubUL { out += "</ul></li>"; inSubUL = false }
                    if !inUL { out += "<ul style=\"margin: 4px 0 8px 0; padding-left: 20px;\">"; inUL = true }
                    // Peek ahead: if next block is a nested sub-bullet, keep this <li> open to nest <ul> cleanly.
                    let nextIsSub: Bool = {
                        guard idx + 1 < blocks.count else { return false }
                        if case .bullet(let nl, _) = blocks[idx + 1] { return nl > 0 }
                        return false
                    }()
                    out += "<li style=\"margin: 2px 0;\">\(renderInlineHTML(text))"
                    if !nextIsSub { out += "</li>" }
                } else {
                    if !inUL {
                        out += "<ul style=\"margin: 4px 0 8px 0; padding-left: 20px;\"><li style=\"list-style: none;\">"
                        inUL = true
                    }
                    if !inSubUL {
                        out += "<ul style=\"margin: 2px 0 4px 0; padding-left: 18px;\">"
                        inSubUL = true
                    }
                    out += "<li style=\"margin: 2px 0;\">\(renderInlineHTML(text))</li>"
                }

            case .numbered(_, let text):
                if inSubUL { out += "</ul></li>"; inSubUL = false }
                if inUL { out += "</ul>"; inUL = false }
                if !inOL { out += "<ol style=\"margin: 4px 0 8px 0; padding-left: 20px;\">"; inOL = true }
                out += "<li style=\"margin: 2px 0;\">\(renderInlineHTML(text))</li>"

            case .paragraph(let text):
                closeLists()
                out += "<p style=\"margin: 0 0 8px 0;\">\(renderInlineHTML(text))</p>"
            }
        }
        closeLists()
        out += "</div>"
        return out
    }

    @MainActor
    static func renderRTF(_ markdown: String) -> Data? {
        #if canImport(AppKit)
        typealias PlatformFont = NSFont
        let boldFont: (CGFloat) -> NSFont = { .boldSystemFont(ofSize: $0) }
        let semiboldFont: (CGFloat) -> NSFont = { .systemFont(ofSize: $0, weight: .semibold) }
        let bodyFont = NSFont.systemFont(ofSize: 13)
        let italicFont = NSFontManager.shared.convert(bodyFont, toHaveTrait: .italicFontMask)
        let monoFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        #elseif canImport(UIKit)
        typealias PlatformFont = UIFont
        let boldFont: (CGFloat) -> UIFont = { .boldSystemFont(ofSize: $0) }
        let semiboldFont: (CGFloat) -> UIFont = { .systemFont(ofSize: $0, weight: .semibold) }
        let bodyFont = UIFont.systemFont(ofSize: 14)
        let italicDescriptor = bodyFont.fontDescriptor.withSymbolicTraits(.traitItalic)
        let italicFont = italicDescriptor.map { UIFont(descriptor: $0, size: 14) } ?? bodyFont
        let monoFont = UIFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        #else
        return nil
        #endif

        let blocks = parseBlocks(markdown)
        let doc = NSMutableAttributedString()
        let discList = NSTextList(markerFormat: .disc, options: 0)
        let circleList = NSTextList(markerFormat: .circle, options: 0)
        let decimalList = NSTextList(markerFormat: .decimal, options: 0)

        func appendInline(_ text: String, baseFont: PlatformFont, boldBase: PlatformFont, paragraphStyle: NSParagraphStyle) {
            for span in parseInline(text) {
                switch span {
                case .text(let s):
                    doc.append(NSAttributedString(string: s, attributes: [
                        .font: baseFont,
                        .paragraphStyle: paragraphStyle,
                    ]))
                case .bold(let s):
                    doc.append(NSAttributedString(string: s, attributes: [
                        .font: boldBase,
                        .paragraphStyle: paragraphStyle,
                    ]))
                case .italic(let s):
                    doc.append(NSAttributedString(string: s, attributes: [
                        .font: italicFont,
                        .paragraphStyle: paragraphStyle,
                    ]))
                case .code(let s):
                    doc.append(NSAttributedString(string: s, attributes: [
                        .font: monoFont,
                        .paragraphStyle: paragraphStyle,
                    ]))
                case .link(let label, let urlString):
                    var attrs: [NSAttributedString.Key: Any] = [
                        .font: baseFont,
                        .paragraphStyle: paragraphStyle,
                    ]
                    if let url = URL(string: urlString) {
                        attrs[.link] = url
                    }
                    doc.append(NSAttributedString(string: label, attributes: attrs))
                }
            }
        }

        for (idx, block) in blocks.enumerated() {
            if idx > 0 {
                doc.append(NSAttributedString(string: "\n"))
            }
            switch block {
            case .heading(let level, let text):
                let para = NSMutableParagraphStyle()
                para.paragraphSpacingBefore = idx == 0 ? 0 : (level <= 1 ? 10 : 8)
                para.paragraphSpacing = 3
                let font = level <= 1 ? boldFont(16) : (level == 2 ? semiboldFont(14.5) : semiboldFont(13.5))
                appendInline(text, baseFont: font, boldBase: boldFont(font.pointSize), paragraphStyle: para)

            case .bullet(let level, let text):
                let isSub = level > 0
                let para = NSMutableParagraphStyle()
                para.textLists = isSub ? [discList, circleList] : [discList]
                let indent: CGFloat = isSub ? 36 : 18
                para.firstLineHeadIndent = indent - 12
                para.headIndent = indent
                para.paragraphSpacing = 2.5
                para.tabStops = [
                    NSTextTab(textAlignment: .left, location: indent - 12),
                    NSTextTab(textAlignment: .left, location: indent),
                ]
                let marker = isSub ? "\t◦\t" : "\t•\t"
                doc.append(NSAttributedString(string: marker, attributes: [
                    .font: bodyFont,
                    .paragraphStyle: para,
                ]))
                appendInline(text, baseFont: bodyFont, boldBase: boldFont(bodyFont.pointSize), paragraphStyle: para)

            case .numbered(let number, let text):
                let para = NSMutableParagraphStyle()
                para.textLists = [decimalList]
                para.firstLineHeadIndent = 6
                para.headIndent = 22
                para.paragraphSpacing = 2.5
                para.tabStops = [
                    NSTextTab(textAlignment: .left, location: 6),
                    NSTextTab(textAlignment: .left, location: 22),
                ]
                doc.append(NSAttributedString(string: "\t\(number).\t", attributes: [
                    .font: bodyFont,
                    .paragraphStyle: para,
                ]))
                appendInline(text, baseFont: bodyFont, boldBase: boldFont(bodyFont.pointSize), paragraphStyle: para)

            case .paragraph(let text):
                let para = NSMutableParagraphStyle()
                para.paragraphSpacing = 6
                appendInline(text, baseFont: bodyFont, boldBase: boldFont(bodyFont.pointSize), paragraphStyle: para)
            }
        }

        return try? doc.data(
            from: NSRange(location: 0, length: doc.length),
            documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]
        )
    }

    private static func parseBlocks(_ markdown: String) -> [Block] {
        var blocks: [Block] = []
        for rawLine in markdown.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            if trimmed.hasPrefix("### ") {
                blocks.append(.heading(level: 3, text: String(trimmed.dropFirst(4)).trimmingCharacters(in: .whitespaces)))
            } else if trimmed.hasPrefix("## ") {
                blocks.append(.heading(level: 2, text: String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)))
            } else if trimmed.hasPrefix("# ") {
                blocks.append(.heading(level: 1, text: String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)))
            } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("• ") || trimmed.hasPrefix("◦ ") {
                let isSub = rawLine.hasPrefix("  ") || rawLine.hasPrefix("\t")
                let body = MeetingSummaryGenerator.stripLeadingBulletMarkers(trimmed)
                blocks.append(.bullet(level: isSub ? 1 : 0, text: body))
            } else if let (num, rest) = parseNumberedLine(trimmed) {
                blocks.append(.numbered(index: num, text: rest))
            } else {
                blocks.append(.paragraph(trimmed))
            }
        }
        return blocks
    }

    private static func parseNumberedLine(_ trimmed: String) -> (Int, String)? {
        var i = trimmed.startIndex
        while i < trimmed.endIndex, trimmed[i].isNumber {
            i = trimmed.index(after: i)
        }
        guard i > trimmed.startIndex, i < trimmed.endIndex, trimmed[i] == "." else { return nil }
        let afterDot = trimmed.index(after: i)
        guard afterDot < trimmed.endIndex, trimmed[afterDot] == " " else { return nil }
        guard let n = Int(trimmed[..<i]) else { return nil }
        let rest = String(trimmed[trimmed.index(after: afterDot)...]).trimmingCharacters(in: .whitespaces)
        return rest.isEmpty ? nil : (n, rest)
    }

    private static func parseInline(_ text: String) -> [InlineSpan] {
        var spans: [InlineSpan] = []
        var buffer = ""
        var i = text.startIndex

        func flush() {
            if !buffer.isEmpty {
                spans.append(.text(buffer))
                buffer.removeAll(keepingCapacity: true)
            }
        }

        while i < text.endIndex {
            // Bold: **...**
            if text[i...].hasPrefix("**"),
               let start = text.index(i, offsetBy: 2, limitedBy: text.endIndex),
               let endRange = text.range(of: "**", range: start..<text.endIndex),
               endRange.lowerBound > start {
                flush()
                spans.append(.bold(String(text[start..<endRange.lowerBound])))
                i = endRange.upperBound
                continue
            }
            // Inline code: `...`
            if text[i] == "`",
               let start = text.index(i, offsetBy: 1, limitedBy: text.endIndex),
               let end = text[start...].firstIndex(of: "`"),
               end > start {
                flush()
                spans.append(.code(String(text[start..<end])))
                i = text.index(after: end)
                continue
            }
            // Link: [label](https://...)
            if text[i] == "[",
               let closeBracket = text[text.index(after: i)...].firstIndex(of: "]"),
               let openParen = text.index(closeBracket, offsetBy: 1, limitedBy: text.endIndex),
               openParen < text.endIndex,
               text[openParen] == "(",
               let urlStart = text.index(openParen, offsetBy: 1, limitedBy: text.endIndex),
               let closeParen = text[urlStart...].firstIndex(of: ")") {
                let label = String(text[text.index(after: i)..<closeBracket])
                let url = String(text[urlStart..<closeParen]).trimmingCharacters(in: .whitespaces)
                if !label.isEmpty && (url.hasPrefix("https://") || url.hasPrefix("http://")) {
                    flush()
                    spans.append(.link(label: label, url: url))
                    i = text.index(after: closeParen)
                    continue
                }
            }
            // Italic: *...* (single asterisk, not followed by space)
            if text[i] == "*",
               let start = text.index(i, offsetBy: 1, limitedBy: text.endIndex),
               start < text.endIndex,
               text[start] != " ",
               text[start] != "*",
               let end = text[start...].firstIndex(of: "*"),
               end > start {
                flush()
                spans.append(.italic(String(text[start..<end])))
                i = text.index(after: end)
                continue
            }
            buffer.append(text[i])
            i = text.index(after: i)
        }
        flush()
        return spans
    }

    private static func escapeHTML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    private static func renderInlineHTML(_ text: String) -> String {
        parseInline(text).map { span in
            switch span {
            case .text(let s):
                return escapeHTML(s)
            case .bold(let s):
                return "<strong>\(escapeHTML(s))</strong>"
            case .italic(let s):
                return "<em>\(escapeHTML(s))</em>"
            case .code(let s):
                return "<code style=\"font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: 0.92em;\">\(escapeHTML(s))</code>"
            case .link(let label, let url):
                return "<a href=\"\(escapeHTML(url))\">\(escapeHTML(label))</a>"
            }
        }.joined()
    }
}
