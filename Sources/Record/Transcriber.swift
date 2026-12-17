import AVFoundation
import CohereMetal
import Foundation
import os

/// Live streaming + post-recording transcriber backed by local Cohere Transcribe 2.0 (Full or Nano) on Metal GPU.
/// Automatically adapts memory residency, draft context, and GPU keep-warm to the Mac's hardware tier.
final class SessionTranscriber: @unchecked Sendable {
    private static let sampleRate = 16_000.0
    private static let speechRMSThreshold: Float = 0.008
    private static let silenceCommitSamples = 16_000        // 1.0 s of silence commits an utterance
    private static let maxWindowSamples = 16_000 * 20       // 20 s max rolling window per utterance
    private static let minLiveSamples = 16_000 / 2          // 0.5 s minimum for intermediate live ticks
    private static let batchChunkSamples = 16_000 * 30      // 30 s bounded chunks for post-recording batch mode

    private let isHighMemoryMac: Bool
    private let keepModelResident: Bool
    private let supportsWordTimestamps: Bool
    private let maxDraftSamples: Int
    private let liveTickInterval: Duration

    struct LiveUpdate: Sendable {
        let committed: [TranscriptSegment]
        let draftMe: String
        let draftCall: String
    }

    private struct ChannelBuffer {
        var samples: [Float] = []
        var utteranceStartSeconds: Double = 0
        var trailingSilenceSamples: Int = 0
        var hasSpeech: Bool = false
        var dirty: Bool = false
        var lastDraft: String = ""

        mutating func append(_ chunk: [Float], offsetSeconds: Double) {
            let hardCap = SessionTranscriber.maxWindowSamples * 2
            if Self.rms(chunk) >= SessionTranscriber.speechRMSThreshold {
                if !hasSpeech {
                    utteranceStartSeconds = offsetSeconds
                    hasSpeech = true
                }
                trailingSilenceSamples = 0
                samples.append(contentsOf: chunk)
                dirty = true
            } else if hasSpeech {
                trailingSilenceSamples += chunk.count
                samples.append(contentsOf: chunk)
                dirty = true
            }
            if samples.count > hardCap {
                let dropCount = samples.count - hardCap
                samples.removeFirst(dropCount)
                utteranceStartSeconds += Double(dropCount) / SessionTranscriber.sampleRate
            }
        }

        /// Atomically detaches the current utterance BEFORE async GPU inference so incoming speech is never erased.
        mutating func detachUtterance() -> (audio: [Float], startSec: Double) {
            let detached = samples
            let start = utteranceStartSeconds
            samples = []
            trailingSilenceSamples = 0
            hasSpeech = false
            dirty = false
            lastDraft = ""
            return (detached, start)
        }

        static func rms(_ buf: [Float]) -> Float {
            guard !buf.isEmpty else { return 0 }
            var sum: Float = 0
            for x in buf { sum += x * x }
            return sqrt(sum / Float(buf.count))
        }
    }

    private enum Backend: @unchecked Sendable {
        case cohere(CohereTranscriber)
        case appleInstant
    }

    private let backend: Backend
    private let cohereLanguage: String
    private let buffers = OSAllocatedUnfairLock(initialState: (enabled: true, me: ChannelBuffer(), call: ChannelBuffer()))
    private let diarizerLock = OSAllocatedUnfairLock(initialState: SessionDiarizer())
    private let streamingTaskLock = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)

    var isCohereBacked: Bool {
        if case .cohere = backend { return true }
        return false
    }

    init(modelFolder: URL = Model.defaultFolder, language: String? = nil) throws {
        // Reject missing/incomplete weight folders upfront so a broken wrapper never masquerades as ready.
        guard ModelManager.isValidModelDir(modelFolder, fm: FileManager.default) else {
            throw NSError(domain: "SessionTranscriber", code: 404, userInfo: [
                NSLocalizedDescriptionKey: "High-accuracy speech model weights are not yet installed."
            ])
        }
        let highMem = ModelManager.isHighMemoryMac
        self.isHighMemoryMac = highMem
        self.keepModelResident = highMem
        self.maxDraftSamples = highMem ? (16_000 * 16) : (16_000 * 8)
        self.liveTickInterval = highMem ? .milliseconds(300) : .milliseconds(500)
        self.cohereLanguage = language ?? AppleSpeechEngine.effectiveCohereLanguage() ?? "en"
        // Cohere forced alignment rejects ja/zh in Engine+Timestamps.swift; gate alignment cleanly here.
        let alignmentFile = FileManager.default.fileExists(
            atPath: modelFolder.appendingPathComponent("alignment.json").path
        )
        self.supportsWordTimestamps = alignmentFile && self.cohereLanguage != "ja" && self.cohereLanguage != "zh"
        // Always init non-blocking (preload: false); validated via `validateModel()` before promoting over Apple Instant.
        self.backend = .cohere(try CohereTranscriber(folder: modelFolder, preload: false))
    }

    private init(appleInstant: Void) {
        self.isHighMemoryMac = false
        self.keepModelResident = false
        self.supportsWordTimestamps = true
        self.maxDraftSamples = 16_000 * 10
        self.liveTickInterval = .milliseconds(800)
        self.cohereLanguage = AppleSpeechEngine.effectiveCohereLanguage() ?? "en"
        self.backend = .appleInstant
    }

    /// Zero-download instant transcriber backed by Apple's `SpeechAnalyzer` (macOS 26+) while Cohere downloads.
    static func appleInstant() -> SessionTranscriber {
        SessionTranscriber(appleInstant: ())
    }

    /// Validates that weights actually load on this GPU before promoting a downloaded Cohere model over Apple Instant.
    func validateModel() async throws {
        if case .cohere(let engine) = backend {
            try await engine.load()
            if !keepModelResident {
                await engine.unload()
            }
        }
    }

    /// Pre-loads GPU weights in the background on high-memory Macs (>= 32 GB), or warms Apple SpeechAnalyzer locale.
    func prewarmIfSupported() async {
        switch backend {
        case .cohere(let engine):
            guard keepModelResident else { return }
            try? await engine.load()
        case .appleInstant:
            // Kick off OS speech asset warm-up detached so Stop never blocks on network asset installation.
            Task.detached(priority: .utility) {
                _ = await AppleSpeechEngine.ensureLocaleReady()
            }
        }
    }

    /// Resets live audio buffers immediately (non-blocking, called before capture starts).
    @MainActor
    func prepareBuffers() {
        let newDiarizer = SessionDiarizer(
            provider: SpeakerProfileStore.shared.provider(),
            knownProfiles: SpeakerProfileStore.shared.snapshotProfiles()
        )
        diarizerLock.withLock { $0 = newDiarizer }
        buffers.withLock {
            $0.enabled = true
            $0.me = ChannelBuffer()
            $0.call = ChannelBuffer()
        }
    }

    /// Disables live ingestion and releases buffered audio (e.g. if live model loading fails).
    func disableIngestion() {
        buffers.withLock {
            $0.enabled = false
            $0.me = ChannelBuffer()
            $0.call = ChannelBuffer()
        }
    }

    /// Non-blocking audio ingest called from CaptureEngine's audioQueue.
    func ingest(speaker: Speaker, offsetSeconds: Double, samples: [Float]) {
        buffers.withLock { b in
            guard b.enabled else { return }
            switch speaker {
            case .me: b.me.append(samples, offsetSeconds: offsetSeconds)
            case .call: b.call.append(samples, offsetSeconds: offsetSeconds)
            }
        }
    }

    private func swapStreamingTask(_ newTask: Task<Void, Never>?) -> Task<Void, Never>? {
        streamingTaskLock.withLock { t in
            let prev = t
            t = newTask
            return prev
        }
    }

    /// Loads the model and starts the background live transcription loop.
    func startStreamingLoop(onUpdate: @escaping @Sendable (LiveUpdate) async -> Void) async throws {
        switch backend {
        case .cohere(let engine):
            try await engine.load()
            if isHighMemoryMac {
                await engine.startKeepingWarm(interval: .milliseconds(250))
            }
        case .appleInstant:
            // Kick off OS speech asset warm-up detached so Stop never blocks on network asset installation.
            Task.detached(priority: .utility) {
                _ = await AppleSpeechEngine.ensureLocaleReady()
            }
        }

        let tickInterval = self.liveTickInterval
        let newTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: tickInterval)
                guard !Task.isCancelled, let self else { break }
                if let update = await self.processTick(flush: false) {
                    await onUpdate(update)
                }
            }
        }
        swapStreamingTask(newTask)?.cancel()
    }

    /// Cancels and joins the active streaming loop, flushes any remaining spoken audio, and optionally unloads GPU weights.
    func stopStreaming(unloadModel: Bool = true) async -> LiveUpdate? {
        if let task = swapStreamingTask(nil) {
            task.cancel()
            await task.value
        }
        if case .cohere(let engine) = backend {
            await engine.stopKeepingWarm()
        }
        let finalUpdate = await processTick(flush: true)
        if case .cohere(let engine) = backend, unloadModel && !keepModelResident {
            await engine.unload()
        }
        return finalUpdate
    }

    func unload() async {
        if case .cohere(let engine) = backend {
            await engine.stopKeepingWarm()
            if !keepModelResident {
                await engine.unload()
            }
        }
    }

    /// Post-recording chunked transcription when live streaming was OFF (bounded RAM, no track-wide silence drop).
    func transcribeSession(_ session: SessionFiles, baseOffset: Double = 0) async throws -> [TranscriptSegment] {
        if case .cohere(let engine) = backend {
            try await engine.load()
        }
        let result: Result<[TranscriptSegment], Error>
        do {
            let diarizer = await MainActor.run {
                SessionDiarizer(
                    provider: SpeakerProfileStore.shared.provider(),
                    knownProfiles: SpeakerProfileStore.shared.snapshotProfiles()
                )
            }
            diarizerLock.withLock { $0 = diarizer }

            var allSegments: [TranscriptSegment] = []
            for (speaker, url) in [(Speaker.me, session.meWavURL), (Speaker.call, session.callWavURL)] {
                guard FileManager.default.fileExists(atPath: url.path) else { continue }
                let turns: [TranscriptSegment]
                switch backend {
                case .cohere:
                    turns = try await transcribeWavChunked(url: url, speaker: speaker, baseOffset: baseOffset)
                case .appleInstant:
                    turns = try await transcribeWavAppleInstant(url: url, speaker: speaker, baseOffset: baseOffset)
                }
                allSegments.append(contentsOf: turns)
            }
            result = .success(Self.deduplicateSpeakerBleed(allSegments))
        } catch {
            result = .failure(error)
        }
        if case .cohere(let engine) = backend, !keepModelResident {
            await engine.unload()
        }
        return try result.get()
    }

    // MARK: - Acoustic Echo / Speaker-Bleed Deduplication (MacBook Speakers -> Mic)

    private static let negationWords: Set<String> = [
        "no", "not", "never", "none", "nothing", "neither", "nor", "without", "disagree", "reject", "decline", "cancel",
        "dont", "doesnt", "didnt", "wont", "wouldnt", "cant", "cannot", "couldnt",
        "shouldnt", "isnt", "arent", "wasnt", "werent", "hasnt", "havent", "hadnt"
    ]

    private static let spokenNumberWords: Set<String> = [
        "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten",
        "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen",
        "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety",
        "hundred", "thousand", "million", "billion"
    ]

    private static let antonymPairs: [(String, String)] = [
        ("approve", "reject"), ("approved", "rejected"), ("yes", "no"),
        ("agree", "disagree"), ("accept", "decline"), ("start", "stop"),
        ("enable", "disable"), ("add", "remove"), ("increase", "decrease")
    ]

    private static let currencySymbols: Set<Character> = ["$", "€", "£", "¥", "₹"]

    private static func hasSemanticContradiction(meWords: [String], callWords: [String]) -> Bool {
        let meSet = Set(meWords)
        let callSet = Set(callWords)
        // Symmetric polarity/negation check (both "I do not approve" vs "I approve" AND reverse!).
        if meSet.intersection(negationWords) != callSet.intersection(negationWords) { return true }
        // Ordered numeric & currency-preserving check (catches "$500" vs "€500", "$10.50" vs "$50.10", "fifteen" vs "fifty").
        let isNumericOrCurrency: (String) -> Bool = { w in
            spokenNumberWords.contains(w) || w.contains(where: \.isNumber) || w.contains(where: { currencySymbols.contains($0) })
        }
        if meWords.filter(isNumericOrCurrency) != callWords.filter(isNumericOrCurrency) { return true }
        // Direct antonym flips (e.g. "approve" vs "reject").
        for (a, b) in antonymPairs {
            if (meSet.contains(a) && callSet.contains(b)) || (meSet.contains(b) && callSet.contains(a)) {
                return true
            }
        }
        return false
    }

    /// Ordered longest-common-subsequence length between two word arrays (preserves phrase order unlike bag-of-words).
    private static func orderedSubsequenceMatches(_ a: [String], _ b: [String]) -> Int {
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        var prev = [Int](repeating: 0, count: b.count + 1)
        var curr = [Int](repeating: 0, count: b.count + 1)
        for wa in a {
            for j in 0..<b.count {
                curr[j + 1] = (wa == b[j]) ? (prev[j] + 1) : max(prev[j + 1], curr[j])
            }
            swap(&prev, &curr)
            for j in 0...b.count { curr[j] = 0 }
        }
        return prev[b.count]
    }

    /// Removes `.me` segments caused by remote Zoom/call speaker audio bleeding into the local Mac microphone,
    /// while preserving genuine user speech, negations/disagreements, distinct numbers/currencies, antonyms, and double-talk.
    static func deduplicateSpeakerBleed(_ segments: [TranscriptSegment]) -> [TranscriptSegment] {
        let sorted = segments.sorted { $0.offsetSeconds < $1.offsetSeconds }
        let callEntries: [(start: Double, end: Double, ordered: [String], words: Set<String>)] = sorted.compactMap { seg in
            guard seg.speaker == .call else { return nil }
            let words = normalizedWords(seg.text)
            guard !words.isEmpty else { return nil }
            let (s, e) = estimatedSpan(seg, wordCount: words.count)
            return (s, e, words, Set(words))
        }
        guard !callEntries.isEmpty else { return sorted }

        return sorted.filter { seg in
            guard seg.speaker == .me else { return true }
            let words = normalizedWords(seg.text)
            guard !words.isEmpty else { return false }
            let (mStart, mEnd) = estimatedSpan(seg, wordCount: words.count)

            if words.count <= 2 {
                let wSet = Set(words)
                let echoed = callEntries.contains { c in
                    mStart >= c.start - 1.2 && mStart <= c.end + 0.4
                        && !hasSemanticContradiction(meWords: words, callWords: c.ordered)
                        && wSet.isSubset(of: c.words)
                }
                return !echoed
            }

            let overlapping = callEntries.filter { $0.end >= mStart - 2.5 && $0.start <= mEnd + 2.5 }
            guard !overlapping.isEmpty else { return true }

            var callOrderedPool: [String] = []
            for c in overlapping {
                callOrderedPool.append(contentsOf: c.ordered)
            }
            if hasSemanticContradiction(meWords: words, callWords: callOrderedPool) { return true }

            let orderedHits = orderedSubsequenceMatches(words, callOrderedPool)
            let orderedRatio = Double(orderedHits) / Double(words.count)
            return orderedRatio < 0.72
        }
    }

    /// Suppresses live `draftMe` text when it is merely echoing the active `draftCall` or an immediately preceding `.call` turn.
    static func isEchoDraft(_ draftMe: String, against draftCall: String, recentSegments: [TranscriptSegment], currentElapsed: Double? = nil) -> Bool {
        let meWords = normalizedWords(draftMe)
        guard !meWords.isEmpty else { return false }
        var callOrdered = normalizedWords(draftCall)
        if let last = recentSegments.last, last.speaker == .call {
            let lastWords = normalizedWords(last.text)
            let isRecent: Bool
            if let elapsed = currentElapsed {
                let (_, lastEnd) = estimatedSpan(last, wordCount: lastWords.count)
                isRecent = lastEnd >= elapsed - 3.0
            } else {
                isRecent = true
            }
            if isRecent {
                callOrdered = lastWords + callOrdered
            }
        }
        guard !callOrdered.isEmpty else { return false }
        if hasSemanticContradiction(meWords: meWords, callWords: callOrdered) { return false }
        let orderedHits = orderedSubsequenceMatches(meWords, callOrdered)
        return Double(orderedHits) / Double(meWords.count) >= 0.72
    }

    private static func normalizedWords(_ text: String) -> [String] {
        // Strip apostrophes & thousands commas before splitting, while keeping currency symbols attached to numbers!
        let collapsed = text.lowercased()
            .replacingOccurrences(of: "'", with: "")
            .replacingOccurrences(of: "\u{2019}", with: "")
            .replacingOccurrences(of: ",", with: "")
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "$€£¥₹")
        return collapsed
            .components(separatedBy: allowed.inverted)
            .filter { !$0.isEmpty }
    }

    private static func estimatedSpan(_ seg: TranscriptSegment, wordCount: Int) -> (Double, Double) {
        let start = seg.offsetSeconds
        let lastWordT = seg.words.map(\.t).max() ?? start
        let end = max(lastWordT + 0.6, start + max(0.8, Double(wordCount) * 0.35))
        return (start, end)
    }

    // MARK: - Streaming Internals

    private func processTick(flush: Bool) async -> LiveUpdate? {
        let hadDraft = buffers.withLock { !$0.me.lastDraft.isEmpty || !$0.call.lastDraft.isEmpty }
        var committed: [TranscriptSegment] = []

        for speaker in Speaker.allCases {
            enum Action {
                case none
                case commit(audio: [Float], startSec: Double)
                case draft(audio: [Float])
            }

            let action: Action = buffers.withLock { b in
                let ch = speaker == .me ? b.me : b.call
                guard ch.hasSpeech, !ch.samples.isEmpty else { return .none }

                let shouldCommit = flush
                    || ch.trailingSilenceSamples >= Self.silenceCommitSamples
                    || ch.samples.count >= Self.maxWindowSamples

                if shouldCommit {
                    // Detach under lock BEFORE awaiting GPU so incoming speech is never lost.
                    let detached = speaker == .me ? b.me.detachUtterance() : b.call.detachUtterance()
                    return .commit(audio: detached.audio, startSec: detached.startSec)
                }

                guard ch.dirty, ch.samples.count >= Self.minLiveSamples else { return .none }
                if speaker == .me { b.me.dirty = false } else { b.call.dirty = false }
                let draftSlice = ch.samples.count > self.maxDraftSamples
                    ? Array(ch.samples.suffix(self.maxDraftSamples))
                    : ch.samples
                return .draft(audio: draftSlice)
            }

            switch action {
            case .none:
                continue
            case .commit(var audio, let startSec):
                if audio.count < Self.minLiveSamples {
                    audio.append(contentsOf: repeatElement(Float(0), count: Self.minLiveSamples - audio.count))
                }
                let rawText: String?
                switch backend {
                case .cohere(let engine):
                    rawText = (try? await engine.transcribe(audio, mode: .clean, language: cohereLanguage, timestamps: false))?.text
                case .appleInstant:
                    rawText = try? await AppleSpeechEngine.transcribeSamples(audio)
                }
                if let text = rawText?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                    let diarizer = diarizerLock.withLock { $0 }
                    let label = diarizer.assignLabel(channel: speaker, audio16k: audio)
                    committed.append(TranscriptSegment(speaker: speaker, speakerLabel: label, offsetSeconds: startSec, text: text))
                }
            case .draft(let audio):
                let rawText: String?
                switch backend {
                case .cohere(let engine):
                    rawText = (try? await engine.transcribe(audio, mode: .clean, language: cohereLanguage, timestamps: false))?.text
                case .appleInstant:
                    rawText = try? await AppleSpeechEngine.transcribeSamples(audio)
                }
                if let text = rawText?.trimmingCharacters(in: .whitespacesAndNewlines) {
                    buffers.withLock { b in
                        if speaker == .me && b.me.hasSpeech { b.me.lastDraft = text }
                        if speaker == .call && b.call.hasSpeech { b.call.lastDraft = text }
                    }
                }
            }
        }

        let (draftMe, draftCall) = buffers.withLock { ($0.me.lastDraft, $0.call.lastDraft) }
        guard !committed.isEmpty || !draftMe.isEmpty || !draftCall.isEmpty || hadDraft || flush else { return nil }
        return LiveUpdate(committed: committed, draftMe: draftMe, draftCall: draftCall)
    }

    // MARK: - Chunked Post-Recording Internals

    private func transcribeWavAppleInstant(url: URL, speaker: Speaker, baseOffset: Double = 0) async throws -> [TranscriptSegment] {
        // Uses installed-only OS speech assets so Stop never blocks on network downloads.
        let appleSegments = try await AppleSpeechEngine.transcribeFile(
            url: url,
            baseOffset: baseOffset
        )
        return appleSegments.map { seg in
            let words = seg.words.map { WordTimestamp(w: $0.text, t: $0.start) }
            return TranscriptSegment(
                speaker: speaker,
                speakerLabel: speaker.rawValue,
                offsetSeconds: seg.start,
                text: seg.text,
                words: words
            )
        }
    }

    private func transcribeWavChunked(url: URL, speaker: Speaker, baseOffset: Double = 0) async throws -> [TranscriptSegment] {
        guard case .cohere(let engine) = backend else {
            return try await transcribeWavAppleInstant(url: url, speaker: speaker, baseOffset: baseOffset)
        }
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let chunkFrames = AVAudioFrameCount(Self.batchChunkSamples)
        guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunkFrames) else { return [] }

        var segments: [TranscriptSegment] = []
        var offsetSeconds: Double = baseOffset

        while file.framePosition < file.length {
            let remaining = AVAudioFrameCount(min(Int64(chunkFrames), file.length - file.framePosition))
            buf.frameLength = 0
            try file.read(into: buf, frameCount: remaining)
            guard buf.frameLength > 0, let ptr = buf.floatChannelData?[0] else { break }

            var samples = Array(UnsafeBufferPointer(start: ptr, count: Int(buf.frameLength)))
            let chunkDuration = Double(samples.count) / format.sampleRate
            defer { offsetSeconds += chunkDuration }

            // Check per-chunk peak/RMS rather than whole-track RMS so brief replies in long calls are never dropped.
            guard Self.hasSpeechActivity(samples) else { continue }
            if samples.count < Self.minLiveSamples {
                samples.append(contentsOf: repeatElement(Float(0), count: Self.minLiveSamples - samples.count))
            }

            if supportsWordTimestamps {
                let result: Engine.Transcript
                do {
                    result = try await engine.transcribe(samples, mode: .clean, language: cohereLanguage, timestamps: true)
                } catch {
                    // Retry without word timestamps if alignment fails on a chunk (matches iOS resilience).
                    result = try await engine.transcribe(samples, mode: .clean, language: cohereLanguage, timestamps: false)
                }
                let diarizer = diarizerLock.withLock { $0 }
                let label = diarizer.assignLabel(channel: speaker, audio16k: samples)
                let chunkSegments = Self.groupWordsIntoSegments(
                    result.words,
                    speaker: speaker,
                    speakerLabel: label,
                    baseOffset: offsetSeconds,
                    fallbackText: result.text
                )
                segments.append(contentsOf: chunkSegments)
            } else {
                // Full 2.0 model does not support forced word-alignment timestamps: split chunk on natural
                // speech/silence boundaries (~0.8 s pause) so each turn gets an accurate timestamp.
                let utterances = Self.splitIntoUtterances(samples, sampleRate: format.sampleRate)
                for utt in utterances {
                    var uttAudio = utt.audio
                    if uttAudio.count < Self.minLiveSamples {
                        uttAudio.append(contentsOf: repeatElement(Float(0), count: Self.minLiveSamples - uttAudio.count))
                    }
                    let result = try await engine.transcribe(uttAudio, mode: .clean, language: cohereLanguage, timestamps: false)
                    let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty {
                        let diarizer = diarizerLock.withLock { $0 }
                        let label = diarizer.assignLabel(channel: speaker, audio16k: uttAudio)
                        segments.append(TranscriptSegment(
                            speaker: speaker,
                            speakerLabel: label,
                            offsetSeconds: offsetSeconds + utt.startOffset,
                            text: text
                        ))
                    }
                }
            }
        }
        return segments
    }

    private static func hasSpeechActivity(_ samples: [Float]) -> Bool {
        let window = 1600 // 100 ms windows
        var idx = 0
        while idx < samples.count {
            let end = min(idx + window, samples.count)
            var sum: Float = 0
            for i in idx..<end { sum += samples[i] * samples[i] }
            if sqrt(sum / Float(end - idx)) >= speechRMSThreshold { return true }
            idx = end
        }
        return false
    }

    /// Splits a 30 s audio chunk into speech utterances separated by >= 0.8 s of silence (for models without word alignment).
    private static func splitIntoUtterances(_ samples: [Float], sampleRate: Double) -> [(startOffset: Double, audio: [Float])] {
        let win = 1600 // 100 ms
        let silenceSplitWindows = 8 // 0.8 s pause splits turns
        var result: [(Double, [Float])] = []
        var curStartIdx: Int?
        var lastSpeechEndIdx = 0
        var silentRuns = 0

        var idx = 0
        while idx < samples.count {
            let end = min(idx + win, samples.count)
            var sum: Float = 0
            for i in idx..<end { sum += samples[i] * samples[i] }
            let isSpeech = sqrt(sum / Float(end - idx)) >= speechRMSThreshold
            if isSpeech {
                if curStartIdx == nil { curStartIdx = max(0, idx - win) }
                lastSpeechEndIdx = min(samples.count, end + win)
                silentRuns = 0
            } else if curStartIdx != nil {
                silentRuns += 1
                if silentRuns >= silenceSplitWindows {
                    let s = curStartIdx!
                    result.append((Double(s) / sampleRate, Array(samples[s..<lastSpeechEndIdx])))
                    curStartIdx = nil
                    silentRuns = 0
                }
            }
            idx = end
        }
        if let s = curStartIdx, lastSpeechEndIdx > s {
            result.append((Double(s) / sampleRate, Array(samples[s..<lastSpeechEndIdx])))
        }
        return result
    }

    private static func groupWordsIntoSegments(
        _ words: [Engine.Word],
        speaker: Speaker,
        speakerLabel: String? = nil,
        baseOffset: Double,
        fallbackText: String
    ) -> [TranscriptSegment] {
        let trimmedFallback = fallbackText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else {
            return trimmedFallback.isEmpty ? [] : [TranscriptSegment(speaker: speaker, speakerLabel: speakerLabel, offsetSeconds: baseOffset, text: trimmedFallback)]
        }

        var segments: [TranscriptSegment] = []
        var currentWords: [WordTimestamp] = []
        var turnStart = words[0].start
        var lastEnd = words[0].end

        for w in words {
            if !currentWords.isEmpty && (w.start - lastEnd) > 1.2 {
                let text = currentWords.map(\.w).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    segments.append(TranscriptSegment(
                        speaker: speaker,
                        speakerLabel: speakerLabel,
                        offsetSeconds: baseOffset + turnStart,
                        text: text,
                        words: currentWords
                    ))
                }
                currentWords.removeAll(keepingCapacity: true)
                turnStart = w.start
            }
            currentWords.append(WordTimestamp(w: w.text, t: ((baseOffset + w.start) * 10).rounded() / 10))
            lastEnd = max(lastEnd, w.end)
        }

        if !currentWords.isEmpty {
            let text = currentWords.map(\.w).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                segments.append(TranscriptSegment(
                    speaker: speaker,
                    speakerLabel: speakerLabel,
                    offsetSeconds: baseOffset + turnStart,
                    text: text,
                    words: currentWords
                ))
            }
        }

        // Preserve decoded text as authoritative only if partial alignment dropped a substantial fraction
        // of alphanumeric characters (>10%), so normal punctuation/token-merge differences never strip word timestamps.
        let decodedChars = trimmedFallback.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.count
        let alignedChars = segments.reduce(0) { sum, seg in
            sum + seg.words.reduce(0) { wSum, w in
                wSum + w.w.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.count
            }
        }
        if !trimmedFallback.isEmpty && (segments.isEmpty || (decodedChars >= 12 && alignedChars < Int(Double(decodedChars) * 0.90))) {
            return [TranscriptSegment(speaker: speaker, speakerLabel: speakerLabel, offsetSeconds: baseOffset, text: trimmedFallback)]
        }
        return segments
    }
}
