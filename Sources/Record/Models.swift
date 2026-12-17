import AVFoundation
import Foundation

enum RecordingMode: String, Sendable {
    case voiceOnly = "Voice"
    case voiceAndScreen = "Voice + Screen"
}

enum Speaker: String, Sendable, CaseIterable {
    case me = "Me"
    case call = "Call"
}

struct WordTimestamp: Codable, Sendable, Equatable {
    let w: String
    let t: Double
}

struct TranscriptSegment: Identifiable, Sendable, Equatable {
    let id = UUID()
    let speaker: Speaker
    var speakerLabel: String?
    let offsetSeconds: Double
    let text: String
    let words: [WordTimestamp]

    init(speaker: Speaker, speakerLabel: String? = nil, offsetSeconds: Double, text: String, words: [WordTimestamp] = []) {
        self.speaker = speaker
        self.speakerLabel = speakerLabel
        self.offsetSeconds = offsetSeconds
        self.text = text
        self.words = words
    }

    var displaySpeaker: String {
        let trimmed = speakerLabel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? speaker.rawValue : trimmed
    }

    var formattedTimestamp: String {
        let total = max(0, Int(offsetSeconds))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    var markdownLine: String {
        "[\(formattedTimestamp)] **\(displaySpeaker):** \(text)"
    }
}

private struct SegmentRecord: Codable {
    let speaker: String
    let t: Double
    let text: String
    let words: [WordTimestamp]
}

struct CallInsight: Identifiable, Codable, Sendable, Equatable {
    let id: String
    let ref: String?
    let title: String
    let source: String
    let detail: String
    let subject: String?
    let senderName: String?
    let dateLabel: String?
    let fullText: String?
    let timestamp: String?
}

struct VideoSegment: Codable, Sendable, Equatable, Identifiable {
    var id: String { "\(file)-\(Int((startOffset * 100).rounded()))" }
    let file: String          // e.g. "recording.mov", "recording_2.mov"
    let startOffset: Double   // seconds from start of recording.m4a
    let duration: Double      // seconds

    var endOffset: Double { startOffset + duration }
}

struct SessionFiles: Sendable {
    let directory: URL
    let mode: RecordingMode
    let startedAt: Date
    let partIndex: Int

    private var partSuffix: String { partIndex <= 1 ? "" : "_\(partIndex)" }

    var videoURL: URL { directory.appendingPathComponent("recording\(partSuffix).mov") }
    var videoSegmentsURL: URL { directory.appendingPathComponent("video_segments.json") }
    var audioURL: URL { directory.appendingPathComponent("recording.m4a") }
    var meWavURL: URL { directory.appendingPathComponent("me\(partSuffix).wav") }
    var callWavURL: URL { directory.appendingPathComponent("call\(partSuffix).wav") }
    var transcriptURL: URL { directory.appendingPathComponent("transcript.md") }
    var transcriptJSONURL: URL { directory.appendingPathComponent("transcript.json") }
    var insightsURL: URL { directory.appendingPathComponent("insights.json") }
    var markerURL: URL { directory.appendingPathComponent(".imagine-session") }

    func videoPartURL(forIndex index: Int) -> URL {
        let name = index <= 1 ? "recording.mov" : "recording_\(index).mov"
        return directory.appendingPathComponent(name)
    }

    func nextAvailableVideoPartIndex() -> Int {
        let existing = Self.videoPartURLs(in: directory)
        var maxIdx = 0
        for url in existing {
            let name = url.lastPathComponent
            if name == "recording.mov" {
                maxIdx = max(maxIdx, 1)
            } else if name.hasPrefix("recording_"), name.hasSuffix(".mov"),
                      let n = Int(name.dropFirst("recording_".count).dropLast(".mov".count)) {
                maxIdx = max(maxIdx, n)
            }
        }
        return maxIdx + 1
    }

    static func loadVideoSegments(in directory: URL) -> [VideoSegment] {
        RecordingStorage.loadVideoSegments(in: directory).map {
            VideoSegment(file: $0.file, startOffset: $0.startOffset, duration: $0.duration)
        }
    }

    static func saveVideoSegments(_ segments: [VideoSegment], in directory: URL) {
        let url = directory.appendingPathComponent("video_segments.json")
        let sorted = segments.filter { $0.duration > 0.05 }.sorted { $0.startOffset < $1.startOffset }
        guard !sorted.isEmpty, let data = try? JSONEncoder().encode(sorted) else { return }
        try? data.write(to: url, options: .atomic)
    }

    /// Returns all video part URLs (`recording.mov`, `recording_2.mov`, …) in chronological order,
    /// including evicted iCloud placeholder files (`.recording_N.mov.icloud`).
    static func videoPartURLs(in directory: URL) -> [URL] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return [] }
        var partsByIndex: [Int: URL] = [:]
        for rawName in names {
            let name = RecordingStorage.normalizeCloudFilename(rawName)
            if name == "recording.mov" {
                partsByIndex[1] = directory.appendingPathComponent(name)
            } else if name.hasPrefix("recording_"), name.hasSuffix(".mov") {
                let mid = name.dropFirst("recording_".count).dropLast(".mov".count)
                if let n = Int(mid), n >= 2 {
                    partsByIndex[n] = directory.appendingPathComponent(name)
                }
            }
        }
        return partsByIndex.sorted { $0.key < $1.key }.map(\.value)
    }

    /// Strict ownership check delegating to the canonical cross-platform implementation.
    static func isValidOwnedSessionDirectory(_ dir: URL, allowedRoots: [URL]) -> Bool {
        RecordingStorage.isOwnedSessionDirectory(dir, approvedRoots: allowedRoots)
    }

    /// Safely moves a validated session folder to Trash. Never silently falls back to permanent deletion or deletes a storage root.
    @discardableResult
    static func deleteSafely(_ dir: URL, allowedRoots: [URL]) throws -> Bool {
        guard isValidOwnedSessionDirectory(dir, allowedRoots: allowedRoots) else {
            throw NSError(domain: "Record", code: 403, userInfo: [
                NSLocalizedDescriptionKey: "Refused to delete unowned or root directory: \(dir.lastPathComponent)"
            ])
        }
        let resolved = dir.resolvingSymlinksInPath().standardizedFileURL
        var coordErr: NSError?
        var opErr: Error?
        NSFileCoordinator().coordinate(writingItemAt: resolved, options: .forDeleting, error: &coordErr) { target in
            do {
                try FileManager.default.trashItem(at: target, resultingItemURL: nil)
            } catch {
                opErr = error
            }
        }
        if let e = opErr ?? coordErr { throw e }
        return true
    }

    func nextPart() -> SessionFiles {
        SessionFiles(directory: directory, mode: mode, startedAt: startedAt, partIndex: partIndex + 1)
    }

    /// Reconstructs a `SessionFiles` handle for an existing session folder on disk so the user can continue it.
    static func existing(directory: URL, startedAt: Date, mode: RecordingMode) throws -> SessionFiles {
        let fm = FileManager.default
        let entries = try fm.contentsOfDirectory(atPath: directory.path)
        var maxPart = 1
        for rawName in entries {
            let name = RecordingStorage.normalizeCloudFilename(rawName)
            for prefix in ["me_", "call_", "recording_"] {
                if name.hasPrefix(prefix),
                   let dot = name.firstIndex(of: ".") {
                    let numStr = name[name.index(name.startIndex, offsetBy: prefix.count)..<dot]
                    if let n = Int(numStr), n > maxPart { maxPart = n }
                }
            }
        }
        return SessionFiles(directory: directory, mode: mode, startedAt: startedAt, partIndex: maxPart)
    }

    static var rootFolder: URL {
        AppSettings.recordingsFolder
    }

    static var currentLinkURL: URL {
        rootFolder.appendingPathComponent("current")
    }

    private static func isSymlink(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true
    }

    func linkAsCurrent() {
        let fm = FileManager.default
        let link = Self.currentLinkURL
        if fm.fileExists(atPath: link.path) {
            guard Self.isSymlink(link) else { return }
            try? fm.removeItem(at: link)
        }
        try? fm.createSymbolicLink(at: link, withDestinationURL: directory)
    }

    static func unlinkCurrent() {
        let link = currentLinkURL
        guard isSymlink(link) else { return }
        try? FileManager.default.removeItem(at: link)
    }

    func readInsights() -> [CallInsight] {
        guard let data = try? Data(contentsOf: insightsURL),
              let items = try? JSONDecoder().decode([CallInsight].self, from: data)
        else { return [] }
        return items
    }

    static func create(mode: RecordingMode, now: Date = .now) throws -> SessionFiles {
        try FileManager.default.createDirectory(at: rootFolder, withIntermediateDirectories: true)
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let base = fmt.string(from: now)
        let suffix = UUID().uuidString.prefix(4).lowercased()
        let dir = rootFolder.appendingPathComponent("\(base)_\(suffix)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        let session = SessionFiles(directory: dir, mode: mode, startedAt: now, partIndex: 1)
        try? UUID().uuidString.write(to: session.markerURL, atomically: true, encoding: .utf8)
        return session
    }

    func writeTranscript(_ segments: [TranscriptSegment]) throws {
        let header = "# Recording (\(mode.rawValue)) — \(startedAt.formatted(date: .abbreviated, time: .shortened))\n\n"
        let body = segments.map(\.markdownLine).joined(separator: "\n\n")
        try (header + body + "\n").write(to: transcriptURL, atomically: true, encoding: .utf8)

        let records = segments.map {
            SegmentRecord(
                speaker: $0.displaySpeaker,
                t: ($0.offsetSeconds * 10).rounded() / 10,
                text: $0.text,
                words: $0.words
            )
        }
        let data = try JSONEncoder().encode(records)
        try data.write(to: transcriptJSONURL, options: .atomic)
    }

    /// Rewrites `transcript.json` and `transcript.md` in `directory` after a manual speaker rename or correction,
    /// preserving the original Markdown heading line.
    static func saveUpdatedSpeakerLabels(
        records: [(speaker: String, t: Double, text: String, words: [WordTimestamp])],
        in directory: URL
    ) throws {
        let mdURL = directory.appendingPathComponent("transcript.md")
        let jsonURL = directory.appendingPathComponent("transcript.json")

        var header = "# Recording\n\n"
        if let existing = try? String(contentsOf: mdURL, encoding: .utf8),
           let firstLine = existing.components(separatedBy: .newlines).first,
           firstLine.hasPrefix("# ") {
            header = firstLine + "\n\n"
        }

        let body = records.map { rec -> String in
            let total = max(0, Int(rec.t))
            let ts = String(format: "%02d:%02d", total / 60, total % 60)
            return "[\(ts)] **\(rec.speaker):** \(rec.text)"
        }.joined(separator: "\n\n")
        try (header + body + "\n").write(to: mdURL, atomically: true, encoding: .utf8)

        let encoded = try JSONEncoder().encode(records.map {
            SegmentRecord(speaker: $0.speaker, t: ($0.t * 10).rounded() / 10, text: $0.text, words: $0.words)
        })
        try encoded.write(to: jsonURL, options: .atomic)
    }

    /// Extracts a bounded 16 kHz mono Float slice from `recording.m4a` for on-device voiceprint enrollment.
    static func extractAudioSlice16k(in directory: URL, startSeconds: Double, durationSeconds: Double = 4.0) -> [Float]? {
        let audioURL = directory.appendingPathComponent("recording.m4a")
        guard FileManager.default.fileExists(atPath: audioURL.path),
              let file = try? AVAudioFile(forReading: audioURL) else { return nil }
        let sr = file.processingFormat.sampleRate
        guard sr > 0 else { return nil }
        let startFrame = max(0, Int64(startSeconds * sr))
        guard startFrame < file.length else { return nil }
        let wanted = AVAudioFrameCount(min(Int64(durationSeconds * sr), file.length - startFrame))
        guard wanted > 0,
              let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: wanted) else { return nil }
        file.framePosition = startFrame
        do {
            try file.read(into: buf, frameCount: wanted)
        } catch {
            return nil
        }
        guard buf.frameLength > 0, let ptr = buf.floatChannelData?[0] else { return nil }
        return Array(UnsafeBufferPointer(start: ptr, count: Int(buf.frameLength)))
    }

    /// Returns exact duration in seconds of the combined `recording.m4a`, or 0 if not yet created.
    func audioDurationSeconds() -> Double {
        guard let f = try? AVAudioFile(forReading: audioURL) else { return 0 }
        let sr = f.processingFormat.sampleRate
        return sr > 0 ? Double(f.length) / sr : 0
    }

    /// Removes temporary raw WAV tracks for this session part once BOTH audio and transcript are durable.
    func removeRawWavTracks() {
        let fm = FileManager.default
        try? fm.removeItem(at: meWavURL)
        try? fm.removeItem(at: callWavURL)
    }

    /// Mixes `me.wav` + `call.wav` (appending after any existing `recording.m4a` on resume) into a single
    /// 16 kHz mono AAC `recording.m4a`. Verifies per-channel complete reads, full merged duration after explicit
    /// AAC close, unique per-operation temp identity, and prior SHA-256 inside `NSFileCoordinator` on continuation.
    func mixAndFinalizeAudio(expectedPriorSHA256: String? = nil, deleteRawTracks: Bool = true) throws -> Double {
        let fm = FileManager.default
        let hasMe = fm.fileExists(atPath: meWavURL.path)
        let hasCall = fm.fileExists(atPath: callWavURL.path)
        guard hasMe || hasCall else {
            throw NSError(domain: "Record", code: 404, userInfo: [
                NSLocalizedDescriptionKey: "No captured audio tracks found to mix."
            ])
        }

        let isContinuation = (partIndex > 1)
        if isContinuation {
            guard let expected = expectedPriorSHA256, !expected.isEmpty else {
                throw NSError(domain: "Record", code: 409, userInfo: [
                    NSLocalizedDescriptionKey: "Missing prior audio fingerprint for continuation; preserving raw tracks."
                ])
            }
        }

        let pcmFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let tmpURL = directory.appendingPathComponent("recording.\(UUID().uuidString.prefix(8).lowercased()).tmp.m4a")
        try? fm.removeItem(at: tmpURL)

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 16_000.0,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 48_000,
        ]
        var totalFrames: Int64 = 0
        var expectedDuration: Double = 0
        do {
            let outFile = try AVAudioFile(
                forWriting: tmpURL,
                settings: settings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            let chunkFrames: AVAudioFrameCount = 16_000 * 4 // 4 s chunks (~256 KB RAM)

            // 1. If resuming a prior session, copy existing recording.m4a frames first.
            let priorStub = directory.appendingPathComponent(".recording.m4a.icloud")
            if fm.fileExists(atPath: priorStub.path) {
                throw NSError(domain: "Record", code: 503, userInfo: [
                    NSLocalizedDescriptionKey: "Previous recording audio is still in iCloud. Download it before continuing."
                ])
            }
            if isContinuation {
                guard fm.fileExists(atPath: audioURL.path) else {
                    throw NSError(domain: "Record", code: 409, userInfo: [
                        NSLocalizedDescriptionKey: "Previous recording audio is no longer present; preserving new tracks."
                    ])
                }
                if let expected = expectedPriorSHA256, ModelManager.sha256Hex(of: audioURL) != expected {
                    throw NSError(domain: "Record", code: 409, userInfo: [
                        NSLocalizedDescriptionKey: "Recording was modified on another device; preserving new tracks safely."
                    ])
                }
                let prevFile = try AVAudioFile(forReading: audioURL)
                guard prevFile.length > 0, prevFile.processingFormat.sampleRate > 0 else {
                    throw NSError(domain: "Record", code: 500, userInfo: [
                        NSLocalizedDescriptionKey: "Previous recording audio was empty or unreadable."
                    ])
                }
                expectedDuration += Double(prevFile.length) / prevFile.processingFormat.sampleRate
                guard let prevBuf = AVAudioPCMBuffer(pcmFormat: prevFile.processingFormat, frameCapacity: chunkFrames) else {
                    throw NSError(domain: "Record", code: 500, userInfo: [
                        NSLocalizedDescriptionKey: "Failed to allocate audio buffer for previous recording."
                    ])
                }
                while prevFile.framePosition < prevFile.length {
                    let n = AVAudioFrameCount(min(Int64(chunkFrames), prevFile.length - prevFile.framePosition))
                    prevBuf.frameLength = 0
                    try prevFile.read(into: prevBuf, frameCount: n)
                    guard prevBuf.frameLength > 0 else {
                        throw NSError(domain: "Record", code: 500, userInfo: [
                            NSLocalizedDescriptionKey: "Unexpected end of previous recording audio; original preserved."
                        ])
                    }
                    try outFile.write(from: prevBuf)
                    totalFrames += Int64(prevBuf.frameLength)
                }
            }

            // 2. Mix the new part's me + call WAVs with reference-based Acoustic Echo Cancellation
            //    (removes speaker bleed from `me` using `call` as reference) and smooth overlap limiting.
            let meFile = hasMe ? try AVAudioFile(forReading: meWavURL) : nil
            let callFile = hasCall ? try AVAudioFile(forReading: callWavURL) : nil
            let maxLen = max(meFile?.length ?? 0, callFile?.length ?? 0)
            expectedDuration += Double(maxLen) / 16_000.0

            guard let meBuf = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: chunkFrames),
                  let callBuf = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: chunkFrames),
                  let mixBuf = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: chunkFrames),
                  let mixPtr = mixBuf.floatChannelData?[0]
            else {
                throw NSError(domain: "Record", code: 500, userInfo: [
                    NSLocalizedDescriptionKey: "Failed to allocate audio mixing buffers."
                ])
            }

            let aec: AcousticEchoCanceller? = (meFile != nil && callFile != nil) ? AcousticEchoCanceller() : nil
            var pendingCall: [Float] = []
            var meScratch = [Float](repeating: 0, count: Int(chunkFrames))
            var callScratch = [Float](repeating: 0, count: Int(chunkFrames))

            func writeMixed(_ cleanMe: [Float], _ refCall: ArraySlice<Float>) throws {
                let count = min(cleanMe.count, refCall.count)
                guard count > 0 else { return }
                var written = 0
                let refBase = refCall.startIndex
                while written < count {
                    let batch = min(Int(chunkFrames), count - written)
                    for i in 0..<batch {
                        let sum = cleanMe[written + i] + refCall[refBase + written + i]
                        mixPtr[i] = (sum > 0.9 || sum < -0.9) ? tanhf(sum) : sum
                    }
                    mixBuf.frameLength = AVAudioFrameCount(batch)
                    try outFile.write(from: mixBuf)
                    totalFrames += Int64(batch)
                    written += batch
                }
            }

            var pos: Int64 = 0
            var meFramesRead: Int64 = 0
            var callFramesRead: Int64 = 0
            while pos < maxLen {
                let n = AVAudioFrameCount(min(Int64(chunkFrames), maxLen - pos))
                var meCount = 0
                if let mf = meFile, mf.framePosition < mf.length {
                    let mr = AVAudioFrameCount(min(Int64(n), mf.length - mf.framePosition))
                    meBuf.frameLength = 0
                    try mf.read(into: meBuf, frameCount: mr)
                    meCount = Int(meBuf.frameLength)
                    guard meCount > 0 else {
                        throw NSError(domain: "Record", code: 500, userInfo: [
                            NSLocalizedDescriptionKey: "Unexpected end of microphone WAV during mix; preserving original tracks."
                        ])
                    }
                    meFramesRead += Int64(meCount)
                }
                var callCount = 0
                if let cf = callFile, cf.framePosition < cf.length {
                    let cr = AVAudioFrameCount(min(Int64(n), cf.length - cf.framePosition))
                    callBuf.frameLength = 0
                    try cf.read(into: callBuf, frameCount: cr)
                    callCount = Int(callBuf.frameLength)
                    guard callCount > 0 else {
                        throw NSError(domain: "Record", code: 500, userInfo: [
                            NSLocalizedDescriptionKey: "Unexpected end of call WAV during mix; preserving original tracks."
                        ])
                    }
                    callFramesRead += Int64(callCount)
                }
                let outCount = max(meCount, callCount)
                guard outCount > 0 else {
                    throw NSError(domain: "Record", code: 500, userInfo: [
                        NSLocalizedDescriptionKey: "Audio mix stalled before reaching expected length; preserving original tracks."
                    ])
                }

                let mePtr = meBuf.floatChannelData?[0]
                let callPtr = callBuf.floatChannelData?[0]
                if let aec {
                    for i in 0..<outCount {
                        meScratch[i] = i < meCount ? (mePtr?[i] ?? 0) : 0
                        callScratch[i] = i < callCount ? (callPtr?[i] ?? 0) : 0
                    }
                    pendingCall.append(contentsOf: callScratch[0..<outCount])
                    let cleanMe = meScratch.withUnsafeBufferPointer { mp in
                        callScratch.withUnsafeBufferPointer { cp in
                            aec.process(mic: mp, ref: cp, count: outCount)
                        }
                    }
                    if !cleanMe.isEmpty {
                        let take = min(cleanMe.count, pendingCall.count)
                        try writeMixed(cleanMe, pendingCall[0..<take])
                        pendingCall.removeFirst(take)
                    }
                } else {
                    for i in 0..<outCount {
                        let a = i < meCount ? (mePtr?[i] ?? 0) : 0
                        let b = i < callCount ? (callPtr?[i] ?? 0) : 0
                        let sum = a + b
                        mixPtr[i] = (sum > 0.9 || sum < -0.9) ? tanhf(sum) : sum
                    }
                    mixBuf.frameLength = AVAudioFrameCount(outCount)
                    try outFile.write(from: mixBuf)
                    totalFrames += Int64(outCount)
                }
                pos += Int64(outCount)
            }

            if let mf = meFile, meFramesRead < mf.length {
                throw NSError(domain: "Record", code: 500, userInfo: [
                    NSLocalizedDescriptionKey: "Microphone track read was incomplete; preserving original tracks."
                ])
            }
            if let cf = callFile, callFramesRead < cf.length {
                throw NSError(domain: "Record", code: 500, userInfo: [
                    NSLocalizedDescriptionKey: "Call track read was incomplete; preserving original tracks."
                ])
            }

            if let aec, !pendingCall.isEmpty {
                let tailMe = aec.flush(expectedRemaining: pendingCall.count)
                let take = min(tailMe.count, pendingCall.count)
                try writeMixed(tailMe, pendingCall[0..<take])
                pendingCall.removeFirst(take)
            }
            // Explicitly flush and close AAC writer before verifying duration.
            outFile.close()
        } catch {
            try? fm.removeItem(at: tmpURL)
            throw error
        }

        // Verify the newly encoded temp file is readable and full duration (for BOTH fresh and continuation) BEFORE publishing.
        let verifyFile = try AVAudioFile(forReading: tmpURL)
        let actualDur = verifyFile.processingFormat.sampleRate > 0 ? Double(verifyFile.length) / verifyFile.processingFormat.sampleRate : 0
        guard verifyFile.length > 0, actualDur + 0.75 >= expectedDuration else {
            try? fm.removeItem(at: tmpURL)
            throw NSError(domain: "Record", code: 500, userInfo: [
                NSLocalizedDescriptionKey: "Encoded audio was truncated or empty; preserving original tracks."
            ])
        }
        guard let preparedSHA = ModelManager.sha256Hex(of: tmpURL) else {
            try? fm.removeItem(at: tmpURL)
            throw NSError(domain: "Record", code: 500, userInfo: [
                NSLocalizedDescriptionKey: "Failed to verify encoded audio digest; preserving original tracks."
            ])
        }

        var coordErr: NSError?
        var moveErr: Error?
        NSFileCoordinator().coordinate(writingItemAt: audioURL, options: .forReplacing, error: &coordErr) { dest in
            do {
                guard ModelManager.sha256Hex(of: tmpURL) == preparedSHA else {
                    moveErr = NSError(domain: "Record", code: 409, userInfo: [
                        NSLocalizedDescriptionKey: "Temporary audio file changed unexpectedly before publication."
                    ])
                    return
                }
                let destExists = fm.fileExists(atPath: dest.path)
                if isContinuation {
                    guard destExists,
                          let expected = expectedPriorSHA256,
                          ModelManager.sha256Hex(of: dest) == expected else {
                        moveErr = NSError(domain: "Record", code: 409, userInfo: [
                            NSLocalizedDescriptionKey: "Recording was modified or removed on another device during save; preserving new tracks."
                        ])
                        return
                    }
                    _ = try fm.replaceItemAt(dest, withItemAt: tmpURL)
                } else if destExists {
                    moveErr = NSError(domain: "Record", code: 409, userInfo: [
                        NSLocalizedDescriptionKey: "Destination already contains recording audio."
                    ])
                    return
                } else {
                    try fm.moveItem(at: tmpURL, to: dest)
                }
            } catch {
                moveErr = error
            }
        }
        if let e = moveErr ?? coordErr {
            try? fm.removeItem(at: tmpURL)
            throw e
        }
        if deleteRawTracks {
            removeRawWavTracks()
        }
        return actualDur > 0 ? actualDur : Double(totalFrames) / 16_000.0
    }

    /// Replaces `recording.mov`'s raw SCRecordingOutput audio track (which mixes mic + system audio
    /// without echo cancellation) with the AEC-cleaned `recording.m4a` track via zero-reencode
    /// passthrough remuxing. On any failure, leaves the original `recording.mov` intact.
    func remuxVideoWithCleanAudio(audioStartSeconds: Double = 0) async {
        let fm = FileManager.default
        guard mode == .voiceAndScreen,
              fm.fileExists(atPath: videoURL.path),
              fm.fileExists(atPath: audioURL.path)
        else { return }

        let remuxURL = directory.appendingPathComponent("recording\(partSuffix).remux.tmp.mov")
        try? fm.removeItem(at: remuxURL)

        do {
            let videoAsset = AVURLAsset(url: videoURL)
            let audioAsset = AVURLAsset(url: audioURL)

            let videoTracks = try await videoAsset.loadTracks(withMediaType: .video)
            let audioTracks = try await audioAsset.loadTracks(withMediaType: .audio)
            guard let srcVideo = videoTracks.first, let srcAudio = audioTracks.first else { return }

            let videoDur = try await videoAsset.load(.duration)
            let audioDur = try await audioAsset.load(.duration)
            guard videoDur.isValid && videoDur.seconds > 0, audioDur.isValid && audioDur.seconds > 0 else { return }

            let composition = AVMutableComposition()
            guard let compVideo = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
                  let compAudio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { return }

            let videoRange = CMTimeRange(start: .zero, duration: videoDur)
            try compVideo.insertTimeRange(videoRange, of: srcVideo, at: .zero)
            compVideo.preferredTransform = try await srcVideo.load(.preferredTransform)

            let startSec = max(0, min(audioStartSeconds, audioDur.seconds))
            let availSec = max(0, audioDur.seconds - startSec)
            let audioInsertSec = min(videoDur.seconds, availSec)
            guard audioInsertSec > 0 else { return }

            let audioRange = CMTimeRange(
                start: CMTime(seconds: startSec, preferredTimescale: 16_000),
                duration: CMTime(seconds: audioInsertSec, preferredTimescale: 16_000)
            )
            try compAudio.insertTimeRange(audioRange, of: srcAudio, at: .zero)

            guard let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else { return }
            try await exporter.export(to: remuxURL, as: .mov)

            // Verify remuxed file has valid video + audio before replacing original.
            let verifyAsset = AVURLAsset(url: remuxURL)
            let vTracks = try await verifyAsset.loadTracks(withMediaType: .video)
            let aTracks = try await verifyAsset.loadTracks(withMediaType: .audio)
            guard !vTracks.isEmpty, !aTracks.isEmpty else {
                try? fm.removeItem(at: remuxURL)
                return
            }

            var coordErr: NSError?
            var moveErr: Error?
            NSFileCoordinator().coordinate(writingItemAt: videoURL, options: .forReplacing, error: &coordErr) { dest in
                do {
                    _ = try fm.replaceItemAt(dest, withItemAt: remuxURL)
                } catch {
                    moveErr = error
                }
            }
            if coordErr != nil || moveErr != nil {
                try? fm.removeItem(at: remuxURL)
            }
        } catch {
            try? fm.removeItem(at: remuxURL)
        }
    }

    struct Recent: Identifiable, Sendable {
        let directory: URL
        let label: String
        var id: URL { directory }
    }

    static func isOwnedSessionDirectory(_ dir: URL, fm: FileManager = .default) -> Bool {
        RecordingStorage.isOwnedSessionDirectory(dir, approvedRoots: [rootFolder], fm: fm)
    }

    static func recentSessions(limit: Int = 10) -> [Recent] {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: rootFolder,
            includingPropertiesForKeys: [.isDirectoryKey, .creationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        let dirs = urls.filter { url in
            (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                && isOwnedSessionDirectory(url, fm: fm)
        }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
            .prefix(limit)

        let parseFmt = DateFormatter()
        parseFmt.locale = Locale(identifier: "en_US_POSIX")
        parseFmt.dateFormat = "yyyy-MM-dd_HH-mm-ss"

        return dirs.map { dir in
            let name = dir.lastPathComponent
            let datePrefix = String(name.prefix(19))
            let title = parseFmt.date(from: datePrefix)?
                .formatted(date: .abbreviated, time: .shortened) ?? name
            let hasVideo = !videoPartURLs(in: dir).isEmpty
            return Recent(directory: dir, label: "\(title) · \(hasVideo ? "Screen" : "Voice")")
        }
    }
}
