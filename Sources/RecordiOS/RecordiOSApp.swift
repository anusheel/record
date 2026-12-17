import AVFoundation
import AVKit
import CohereMetal
import EventKit
import Foundation
import os
import SwiftUI
import UIKit
#if canImport(FoundationModels)
import FoundationModels
#endif

// MARK: - Models

struct IOSWord: Codable, Sendable, Equatable { let w: String; let t: Double }

struct IOSSegment: Identifiable, Codable, Sendable, Equatable {
    var id: String { "\(t)-\(text.prefix(16))" }
    let speaker: String
    let t: Double
    let text: String
    let words: [IOSWord]
    var formattedTimestamp: String { String(format: "%02d:%02d", max(0, Int(t)) / 60, max(0, Int(t)) % 60) }
}

/// Lightweight row metadata for fast 120Hz SwiftUI lists (full transcript text lives off-main in `TextIndex`).
struct IOSRecording: Identifiable, Sendable, Hashable {
    let id: String
    let fileURL: URL
    let directory: URL
    let isSessionFolder: Bool
    let date: Date
    var title: String
    let preview: String
    let hasAudio: Bool
    let hasVideo: Bool
    let wordCount: Int
    let isCloudPlaceholder: Bool
    var tag: String? = nil

    var audioURL: URL { directory.appendingPathComponent("recording.m4a") }
    var videoURL: URL { directory.appendingPathComponent("recording.mov") }
    var tagURL: URL { directory.appendingPathComponent("tag.txt") }
    var dateLabel: String { date.formatted(date: .abbreviated, time: .shortened) }
    var timeLabel: String { date.formatted(date: .omitted, time: .shortened) }
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id
            && lhs.title == rhs.title
            && lhs.preview == rhs.preview
            && lhs.hasAudio == rhs.hasAudio
            && lhs.hasVideo == rhs.hasVideo
            && lhs.wordCount == rhs.wordCount
            && lhs.isCloudPlaceholder == rhs.isCloudPlaceholder
            && lhs.tag == rhs.tag
    }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

struct IOSRecordingSection: Identifiable, Equatable, Sendable {
    var id: String { title }
    let title: String
    let items: [IOSRecording]
}

enum IOSTimeframe: String, CaseIterable, Identifiable {
    case all = "All", last = "Last", day = "24h", week = "7d", month = "30d"
    var id: String { rawValue }
    var seconds: Double? {
        switch self {
        case .all, .last: nil
        case .day: 86_400
        case .week: 86_400 * 7
        case .month: 86_400 * 30
        }
    }
}

struct IOSChatMessage: Identifiable, Codable, Equatable, Sendable {
    var id = UUID()
    let isUser: Bool
    let text: String
    let sourceIDs: [String]
}

struct IOSChatThread: Identifiable, Codable, Equatable, Sendable {
    var id = UUID()
    var title: String
    var updatedAt: Date
    var messages: [IOSChatMessage]
    var scopedRecordingID: String? = nil
    var scopedRecordingTitle: String? = nil
}

// MARK: - Audio Capture (16 kHz mono WAV -> M4A)

private final class IOSAudioRecorder: @unchecked Sendable {
    private var engine = AVAudioEngine()
    private let queue = DispatchQueue(label: "ai.imagine.record.ios.audio")
    private var wavFile: AVAudioFile?
    private var converter: AVAudioConverter?
    private var lastLevelAt = CFAbsoluteTimeGetCurrent()
    private var writtenFrames: Int64 = 0
    private var isCapturing = false
    private var stopRequested = false
    private var onLevelCallback: (@Sendable (Float) -> Void)?
    private var onSamplesCallback: (@Sendable ([Float]) -> Void)?
    private var onStateChangeCallback: (@Sendable (Bool, String?) -> Void)?
    private var observers: [NSObjectProtocol] = []
    private var resumeRetryWorkItem: DispatchWorkItem?
    private var hasInputTap = false
    private let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!

    var capturedSeconds: Double {
        queue.sync { Double(writtenFrames) / 16_000.0 }
    }

    func start(
        wavURL: URL,
        onLevel: @escaping @Sendable (Float) -> Void,
        onSamples: @escaping @Sendable ([Float]) -> Void,
        onStateChange: @escaping @Sendable (Bool, String?) -> Void
    ) throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothHFP, .mixWithOthers])
        try session.setActive(true)

        let wavSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16_000.0,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        let file = try AVAudioFile(forWriting: wavURL, settings: wavSettings, commonFormat: .pcmFormatFloat32, interleaved: false)

        queue.sync {
            self.wavFile = file
            self.writtenFrames = 0
            self.lastLevelAt = CFAbsoluteTimeGetCurrent()
            self.onLevelCallback = onLevel
            self.onSamplesCallback = onSamples
            self.onStateChangeCallback = onStateChange
            self.stopRequested = false
            self.isCapturing = true
        }

        do {
            try configureAndStartEngine(rebuildEngine: true)
            installObservers()
        } catch {
            removeObservers()
            resumeRetryWorkItem?.cancel()
            resumeRetryWorkItem = nil
            if hasInputTap {
                engine.inputNode.removeTap(onBus: 0)
                hasInputTap = false
            }
            engine.stop()
            queue.sync {
                self.isCapturing = false
                self.wavFile = nil
                self.converter = nil
                self.onLevelCallback = nil
                self.onSamplesCallback = nil
                self.onStateChangeCallback = nil
            }
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            throw error
        }
    }

    private func configureAndStartEngine(rebuildEngine: Bool = false) throws {
        if hasInputTap {
            engine.inputNode.removeTap(onBus: 0)
            hasInputTap = false
        }
        engine.stop()
        if rebuildEngine {
            engine = AVAudioEngine()
        } else {
            engine.reset()
        }

        let session = AVAudioSession.sharedInstance()
        guard session.isInputAvailable, session.inputNumberOfChannels > 0 else {
            throw NSError(domain: "IOSAudioRecorder", code: 1, userInfo: [NSLocalizedDescriptionKey: "Microphone input unavailable."])
        }

        let input = engine.inputNode
        let hwFormat = input.inputFormat(forBus: 0)
        let outFormat = input.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0,
              outFormat.sampleRate > 0, outFormat.channelCount > 0 else {
            throw NSError(domain: "IOSAudioRecorder", code: 2, userInfo: [NSLocalizedDescriptionKey: "Audio route transitioning; microphone format not ready."])
        }

        queue.sync { self.converter = nil }

        // Pass `format: nil` so AVAudioEngine binds to the input node's live hardware format instead of throwing an
        // uncatchable ObjC NSException on format mismatch after AirPods/Bluetooth/interruption route changes.
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 2048, format: nil) { [weak self] buf, _ in
            guard let self, buf.frameLength > 0, buf.format.sampleRate > 0, buf.format.channelCount > 0 else { return }
            // Copy PCM samples synchronously before returning from the real-time audio tap.
            guard let copy = AVAudioPCMBuffer(pcmFormat: buf.format, frameCapacity: buf.frameLength) else { return }
            copy.frameLength = buf.frameLength
            let srcList = UnsafeMutableAudioBufferListPointer(buf.mutableAudioBufferList)
            let dstList = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
            for i in 0..<min(srcList.count, dstList.count) {
                guard let src = srcList[i].mData, let dst = dstList[i].mData else { continue }
                let nBytes = min(Int(srcList[i].mDataByteSize), Int(dstList[i].mDataByteSize))
                if nBytes > 0 { memcpy(dst, src, nBytes) }
            }
            self.queue.async {
                guard self.isCapturing, let file = self.wavFile else { return }
                if self.converter == nil || !self.converter!.inputFormat.isEqual(copy.format) {
                    guard let conv = AVAudioConverter(from: copy.format, to: self.targetFormat) else { return }
                    conv.downmix = true
                    self.converter = conv
                }
                guard let conv = self.converter else { return }
                let ratio = self.targetFormat.sampleRate / copy.format.sampleRate
                let outCap = AVAudioFrameCount(ceil(Double(copy.frameLength) * ratio)) + 32
                guard let outBuf = AVAudioPCMBuffer(pcmFormat: self.targetFormat, frameCapacity: outCap) else { return }
                var provided = false
                var err: NSError?
                let status = conv.convert(to: outBuf, error: &err) { _, inStatus in
                    if provided { inStatus.pointee = .noDataNow; return nil }
                    provided = true; inStatus.pointee = .haveData; return copy
                }
                guard status != .error, err == nil, outBuf.frameLength > 0, let ptr = outBuf.floatChannelData?[0] else { return }
                do {
                    try file.write(from: outBuf)
                    self.writtenFrames += Int64(outBuf.frameLength)
                } catch {
                    self.onStateChangeCallback?(true, "Audio write failed: \(error.localizedDescription)")
                    return
                }

                let n = Int(outBuf.frameLength)
                self.onSamplesCallback?(Array(UnsafeBufferPointer(start: ptr, count: n)))

                let now = CFAbsoluteTimeGetCurrent()
                guard now - self.lastLevelAt >= 0.065 else { return }
                self.lastLevelAt = now
                var sumSq: Float = 0
                for i in 0..<n { let s = ptr[i]; sumSq += s * s }
                self.onLevelCallback?(min(1.0, max(0.06, pow(sqrt(sumSq / Float(max(1, n))) * 5.5, 0.72))))
            }
        }
        hasInputTap = true
        engine.prepare()
        try engine.start()
    }

    private func installObservers() {
        removeObservers()
        let nc = NotificationCenter.default
        let o1 = nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            guard let self,
                  let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            switch type {
            case .began:
                self.engine.pause()
                self.onStateChangeCallback?(true, nil)
            case .ended:
                self.resumeIfNeeded()
            @unknown default:
                break
            }
        }
        let o2 = nc.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            self?.resumeIfNeeded()
        }
        let o3 = nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.engine = AVAudioEngine()
            self.installObservers()
            self.resumeIfNeeded()
        }
        observers = [o1, o2, o3]
    }

    private func removeObservers() {
        let nc = NotificationCenter.default
        for o in observers { nc.removeObserver(o) }
        observers.removeAll()
    }

    func resumeIfNeeded(attempt: Int = 0) {
        resumeRetryWorkItem?.cancel()
        resumeRetryWorkItem = nil
        let active = queue.sync { self.isCapturing && !self.stopRequested && self.wavFile != nil }
        guard active else { return }
        if engine.isRunning {
            onStateChangeCallback?(false, nil)
            return
        }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothHFP, .mixWithOthers])
            try session.setActive(true)
            try configureAndStartEngine(rebuildEngine: true)
            installObservers()
            onStateChangeCallback?(false, nil)
        } catch {
            onStateChangeCallback?(true, nil)
            // Audio route transitions (Bluetooth/AirPods/phone calls) often settle 200-1200ms after foregrounding.
            let delays: [TimeInterval] = [0.25, 0.65, 1.3]
            if attempt < delays.count {
                let item = DispatchWorkItem { [weak self] in
                    self?.resumeIfNeeded(attempt: attempt + 1)
                }
                resumeRetryWorkItem = item
                DispatchQueue.main.asyncAfter(deadline: .now() + delays[attempt], execute: item)
            }
        }
    }

    func stop() async {
        queue.sync { self.stopRequested = true }
        resumeRetryWorkItem?.cancel()
        resumeRetryWorkItem = nil
        removeObservers()
        if hasInputTap {
            engine.inputNode.removeTap(onBus: 0)
            hasInputTap = false
        }
        engine.stop()
        await withCheckedContinuation { cont in
            queue.async {
                // Flush any remaining converter tail before closing the WAV file.
                if let conv = self.converter, let file = self.wavFile,
                   let outBuf = AVAudioPCMBuffer(pcmFormat: self.targetFormat, frameCapacity: 4096) {
                    var err: NSError?
                    let status = conv.convert(to: outBuf, error: &err) { _, inStatus in
                        inStatus.pointee = .endOfStream
                        return nil
                    }
                    if status != .error, err == nil, outBuf.frameLength > 0 {
                        try? file.write(from: outBuf)
                        self.writtenFrames += Int64(outBuf.frameLength)
                    }
                }
                self.isCapturing = false
                self.wavFile = nil
                self.converter = nil
                self.onLevelCallback = nil
                self.onSamplesCallback = nil
                self.onStateChangeCallback = nil
                cont.resume()
            }
        }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    nonisolated static func convertWavToM4A(
        wavURL: URL,
        m4aURL: URL,
        prependExisting: URL? = nil,
        isContinuation: Bool = false,
        expectedPriorSHA256: String? = nil,
        onPreparedSHA256: ((String) throws -> Void)? = nil
    ) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: wavURL.path) else {
            throw NSError(domain: "IOSAudioRecorder", code: 1, userInfo: [NSLocalizedDescriptionKey: "Recorded WAV file is missing."])
        }
        let inFile = try AVAudioFile(forReading: wavURL)
        guard inFile.length > 0, inFile.processingFormat.sampleRate > 0 else {
            throw NSError(domain: "IOSAudioRecorder", code: 1, userInfo: [NSLocalizedDescriptionKey: "Recorded WAV file is empty."])
        }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 16_000.0,
            AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 48_000,
        ]
        let tmp = m4aURL.deletingLastPathComponent()
            .appendingPathComponent("recording.\(UUID().uuidString.prefix(8).lowercased()).tmp.m4a")
        try? fm.removeItem(at: tmp)
        do {
            var expectedDuration: Double = Double(inFile.length) / inFile.processingFormat.sampleRate
            do {
                let outFile = try AVAudioFile(forWriting: tmp, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
                let cap: AVAudioFrameCount = 16_000 * 4
                if let existing = prependExisting {
                    let prevFile = try AVAudioFile(forReading: existing)
                    guard prevFile.length > 0, prevFile.processingFormat.sampleRate > 0 else {
                        throw NSError(domain: "IOSAudioRecorder", code: 2, userInfo: [NSLocalizedDescriptionKey: "Existing recording is empty."])
                    }
                    expectedDuration += Double(prevFile.length) / prevFile.processingFormat.sampleRate
                    let prevFmt = prevFile.processingFormat
                    let dstFmt = outFile.processingFormat
                    if prevFmt.sampleRate == dstFmt.sampleRate && prevFmt.channelCount == dstFmt.channelCount {
                        guard let buf = AVAudioPCMBuffer(pcmFormat: prevFmt, frameCapacity: cap) else {
                            throw NSError(domain: "IOSAudioRecorder", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed to allocate prior audio buffer."])
                        }
                        while prevFile.framePosition < prevFile.length {
                            buf.frameLength = 0
                            try prevFile.read(into: buf, frameCount: AVAudioFrameCount(min(Int64(cap), prevFile.length - prevFile.framePosition)))
                            guard buf.frameLength > 0 else {
                                throw NSError(domain: "IOSAudioRecorder", code: 6, userInfo: [NSLocalizedDescriptionKey: "Unexpected end of prior audio."])
                            }
                            try outFile.write(from: buf)
                        }
                    } else {
                        guard let conv = AVAudioConverter(from: prevFmt, to: dstFmt),
                              let inBuf = AVAudioPCMBuffer(pcmFormat: prevFmt, frameCapacity: cap) else {
                            throw NSError(domain: "IOSAudioRecorder", code: 7, userInfo: [NSLocalizedDescriptionKey: "Failed to initialize prior audio converter."])
                        }
                        let ratio = dstFmt.sampleRate / prevFmt.sampleRate
                        let outCap = AVAudioFrameCount(ceil(Double(cap) * ratio)) + 64
                        guard let outBuf = AVAudioPCMBuffer(pcmFormat: dstFmt, frameCapacity: outCap) else {
                            throw NSError(domain: "IOSAudioRecorder", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed to allocate converted audio buffer."])
                        }
                        while prevFile.framePosition < prevFile.length {
                            inBuf.frameLength = 0
                            try prevFile.read(into: inBuf, frameCount: AVAudioFrameCount(min(Int64(cap), prevFile.length - prevFile.framePosition)))
                            guard inBuf.frameLength > 0 else {
                                throw NSError(domain: "IOSAudioRecorder", code: 6, userInfo: [NSLocalizedDescriptionKey: "Unexpected end of prior audio."])
                            }
                            var provided = false
                            var err: NSError?
                            let status = conv.convert(to: outBuf, error: &err) { _, st in
                                if provided { st.pointee = .noDataNow; return nil }
                                provided = true; st.pointee = .haveData; return inBuf
                            }
                            if let err { throw err }
                            if status == .error {
                                throw NSError(domain: "IOSAudioRecorder", code: 8, userInfo: [NSLocalizedDescriptionKey: "Prior audio conversion failed."])
                            }
                            if outBuf.frameLength > 0 { try outFile.write(from: outBuf) }
                        }
                    }
                }
                guard let buf = AVAudioPCMBuffer(pcmFormat: inFile.processingFormat, frameCapacity: cap) else {
                    throw NSError(domain: "IOSAudioRecorder", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed to allocate audio buffer."])
                }
                while inFile.framePosition < inFile.length {
                    buf.frameLength = 0
                    try inFile.read(into: buf, frameCount: AVAudioFrameCount(min(Int64(cap), inFile.length - inFile.framePosition)))
                    guard buf.frameLength > 0 else {
                        throw NSError(domain: "IOSAudioRecorder", code: 6, userInfo: [NSLocalizedDescriptionKey: "Unexpected end of recorded audio."])
                    }
                    try outFile.write(from: buf)
                }
                // Flush and finalize the AAC/MP4 header explicitly BEFORE opening for duration verification.
                outFile.close()
            }
            let durCheck = try AVAudioFile(forReading: tmp)
            let actualDur = durCheck.processingFormat.sampleRate > 0 ? Double(durCheck.length) / durCheck.processingFormat.sampleRate : 0
            // Verify full expected duration for BOTH fresh and continuation recordings so truncated fresh M4As never pass!
            if actualDur + 0.75 < expectedDuration {
                throw NSError(domain: "IOSAudioRecorder", code: 9, userInfo: [
                    NSLocalizedDescriptionKey: "Encoded audio was shorter than expected; original recording preserved."
                ])
            }
        } catch {
            try? fm.removeItem(at: tmp); throw error
        }
        // Verify the newly encoded temp file is readable and journal its exact SHA-256 BEFORE replacing recording.m4a.
        let verify = try AVAudioFile(forReading: tmp)
        guard verify.length > 0 else {
            try? fm.removeItem(at: tmp)
            throw NSError(domain: "IOSAudioRecorder", code: 4, userInfo: [NSLocalizedDescriptionKey: "Encoded audio was empty."])
        }
        guard let sha = ModelManager.sha256Hex(of: tmp) else {
            try? fm.removeItem(at: tmp)
            throw NSError(domain: "IOSAudioRecorder", code: 5, userInfo: [NSLocalizedDescriptionKey: "Failed to hash encoded audio."])
        }
        do {
            try onPreparedSHA256?(sha)
        } catch {
            try? fm.removeItem(at: tmp)
            throw error
        }
        var coordErr: NSError?
        var moveErr: Error?
        NSFileCoordinator().coordinate(writingItemAt: m4aURL, options: .forReplacing, error: &coordErr) { dest in
            do {
                guard ModelManager.sha256Hex(of: tmp) == sha else {
                    moveErr = NSError(domain: "IOSAudioRecorder", code: 409, userInfo: [
                        NSLocalizedDescriptionKey: "Prepared audio file changed unexpectedly before publication."
                    ])
                    return
                }
                let destExists = fm.fileExists(atPath: dest.path)
                if isContinuation {
                    guard destExists,
                          let expectedPrior = expectedPriorSHA256,
                          ModelManager.sha256Hex(of: dest) == expectedPrior else {
                        moveErr = NSError(domain: "IOSAudioRecorder", code: 409, userInfo: [
                            NSLocalizedDescriptionKey: "Recording was modified or removed on another device during save."
                        ])
                        return
                    }
                    _ = try fm.replaceItemAt(dest, withItemAt: tmp)
                } else {
                    let destDir = dest.deletingLastPathComponent()
                    let existingEntries = try fm.contentsOfDirectory(at: destDir, includingPropertiesForKeys: nil)
                    let conflictingEntries = existingEntries.filter { $0.lastPathComponent != tmp.lastPathComponent }
                    guard !destExists && conflictingEntries.isEmpty else {
                        moveErr = NSError(domain: "IOSAudioRecorder", code: 409, userInfo: [
                            NSLocalizedDescriptionKey: "Destination already contains recording files."
                        ])
                        return
                    }
                    try fm.moveItem(at: tmp, to: dest)
                }
            } catch {
                moveErr = error
            }
        }
        if let e = moveErr ?? coordErr {
            try? fm.removeItem(at: tmp)
            throw e
        }
    }
}

// MARK: - Off-Main Text Index Actor

/// Holds full transcript bodies off-main so SwiftUI never diffs megabytes of text on tab switches.
private actor IOSTextIndex {
    private var texts: [String: String] = [:]
    func replace(_ map: [String: String]) { texts = map }
    func text(for id: String) -> String { texts[id] ?? "" }
    func remove(_ ids: Set<String>) { for id in ids { texts.removeValue(forKey: id) } }

    func filter(_ items: [IOSRecording], query: String) -> [IOSRecording] {
        items.filter { rec in
            rec.title.localizedCaseInsensitiveContains(query)
                || rec.preview.localizedCaseInsensitiveContains(query)
                || (texts[rec.id]?.localizedCaseInsensitiveContains(query) ?? false)
        }
    }

    private static let stopWords: Set<String> = [
        "about", "action", "all", "and", "any", "are", "call", "calls", "came",
        "could", "did", "follow", "for", "from", "have", "items", "just", "key",
        "last", "latest", "like", "meeting", "meetings", "month", "most", "notes",
        "open", "our", "past", "recent", "recording", "recordings", "said", "some",
        "still", "summarize", "summary", "takeaways", "tell", "that", "the",
        "their", "them", "this", "today", "ups", "was", "week", "what", "when",
        "where", "which", "who", "with", "would", "yesterday", "your",
    ]

    /// Narrows the pool when the user asks about a specific natural-language time window ("this week", "today", "most recent", etc.).
    private static func applyQueryTimeWindow(_ items: [IOSRecording], query: String) -> (pool: [IOSRecording], singularLatest: Bool) {
        let q = query.lowercased()
        let cal = Calendar.current
        let now = Date.now
        if q.contains("most recent") || q.contains("latest meeting") || q.contains("latest call") || q.contains("last meeting") || q.contains("last call") {
            return (items, true)
        }
        if q.contains("today") {
            return (items.filter { cal.isDateInToday($0.date) }, false)
        }
        if q.contains("yesterday") {
            return (items.filter { cal.isDateInYesterday($0.date) }, false)
        }
        if q.contains("this week") {
            if let interval = cal.dateInterval(of: .weekOfYear, for: now) {
                return (items.filter { interval.contains($0.date) }, false)
            }
            return (items.filter { $0.date >= now.addingTimeInterval(-86_400 * 7) }, false)
        }
        if q.contains("past week") || q.contains("past 7 days") {
            let cut = now.addingTimeInterval(-86_400 * 7)
            return (items.filter { $0.date >= cut }, false)
        }
        if q.contains("last week") {
            if let thisWeek = cal.dateInterval(of: .weekOfYear, for: now),
               let prevWeekStart = cal.date(byAdding: .weekOfYear, value: -1, to: thisWeek.start) {
                let prevInterval = DateInterval(start: prevWeekStart, end: thisWeek.start)
                return (items.filter { prevInterval.contains($0.date) }, false)
            }
            let start = now.addingTimeInterval(-86_400 * 14)
            let end = now.addingTimeInterval(-86_400 * 7)
            return (items.filter { $0.date >= start && $0.date < end }, false)
        }
        if q.contains("this month") {
            if let interval = cal.dateInterval(of: .month, for: now) {
                return (items.filter { interval.contains($0.date) }, false)
            }
            return (items.filter { $0.date >= now.addingTimeInterval(-86_400 * 30) }, false)
        }
        if q.contains("past month") {
            let cut = now.addingTimeInterval(-86_400 * 30)
            return (items.filter { $0.date >= cut }, false)
        }
        return (items, false)
    }

    private static func bestExcerpt(_ body: String, terms: [String], maxChars: Int = 1600) -> String {
        guard body.count > maxChars else { return body }
        for t in terms {
            if let range = body.range(of: t, options: .caseInsensitive) {
                let startDist = body.distance(from: body.startIndex, to: range.lowerBound)
                let offset = max(0, startDist - maxChars / 3)
                let startIdx = body.index(body.startIndex, offsetBy: offset)
                let endIdx = body.index(startIdx, offsetBy: min(maxChars, body.distance(from: startIdx, to: body.endIndex)))
                return (offset > 0 ? "…" : "") + String(body[startIdx..<endIdx])
            }
        }
        return String(body.prefix(maxChars))
    }

    func rank(_ items: [IOSRecording], query: String, limit: Int) -> [(IOSRecording, String)] {
        let (windowed, singularLatest) = Self.applyQueryTimeWindow(items, query: query)
        let terms = query.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count >= 3 && !Self.stopWords.contains($0) }

        if singularLatest {
            if !terms.isEmpty {
                for rec in windowed {
                    if let body = texts[rec.id], !body.isEmpty,
                       terms.contains(where: { rec.title.range(of: $0, options: .caseInsensitive) != nil || body.range(of: $0, options: .caseInsensitive) != nil }) {
                        return [(rec, Self.bestExcerpt(body, terms: terms, maxChars: 2400))]
                    }
                }
            }
            for rec in windowed {
                if let body = texts[rec.id], !body.isEmpty {
                    return [(rec, Self.bestExcerpt(body, terms: terms, maxChars: 2400))]
                }
            }
            return []
        }

        // If no specific topical keywords (e.g. "What action items came up this week?" / "Key takeaways from recent calls"),
        // return the newest synced recordings in the time window directly.
        if terms.isEmpty {
            var out: [(IOSRecording, String)] = []
            for rec in windowed {
                if let body = texts[rec.id], !body.isEmpty {
                    out.append((rec, String(body.prefix(1600))))
                    if out.count >= limit { break }
                }
            }
            return out
        }

        var scored: [(rec: IOSRecording, body: String, score: Int)] = []
        scored.reserveCapacity(windowed.count)
        for rec in windowed {
            guard let body = texts[rec.id], !body.isEmpty else { continue }
            var s = 0
            for t in terms {
                if rec.title.range(of: t, options: .caseInsensitive) != nil { s += 3 }
                if body.range(of: t, options: .caseInsensitive) != nil { s += 1 }
            }
            if s > 0 { scored.append((rec, body, s)) }
        }
        if scored.isEmpty {
            return windowed.prefix(limit).compactMap { rec in
                texts[rec.id].map { (rec, String($0.prefix(1600))) }
            }
        }
        scored.sort { $0.score != $1.score ? $0.score > $1.score : $0.rec.date > $1.rec.date }
        return scored.prefix(limit).map { ($0.rec, Self.bestExcerpt($0.body, terms: terms, maxChars: 1600)) }
    }
}

// MARK: - Isolated Observable States (prevents cross-tab invalidation)

@MainActor @Observable final class IOSModelState {
    var status = "Checking model…"
    var progress: Double = 0
    var isDownloading = false
    var isReady = false
    var isUsingAppleInstant = false
    var isCohereReady = false
}

/// Lock-backed commit-and-tail audio buffer appended synchronously from the audio queue.
/// Commits completed utterances on silence or every 18s so live transcript accumulates chronologically without ever wiping earlier text.
private final class IOSLiveAudioBuffer: @unchecked Sendable {
    private struct State {
        var generation: UInt64 = 0
        var samples: [Float] = []
        var baseOffset: Int64 = 0
        var totalWritten: Int64 = 0
        var lastTranscribedTotal: Int64 = 0
        var trailingSilence: Int = 0
        var hasSpeech: Bool = false
        var committedText: String = ""
        var draftText: String = ""
    }
    private let lock = OSAllocatedUnfairLock(initialState: State())
    private static let maxSamples = 16_000 * 24
    private static let commitWindowSamples = 16_000 * 18
    private static let silenceCommitSamples = 16_000

    func reset() {
        lock.withLock { s in
            let nextGen = s.generation &+ 1
            s = State()
            s.generation = nextGen
        }
    }

    func append(_ chunk: [Float]) {
        guard !chunk.isEmpty else { return }
        var sumSq: Float = 0
        for x in chunk { sumSq += x * x }
        let rms = sqrt(sumSq / Float(chunk.count))
        let isSpeech = rms >= 0.008

        lock.withLock { s in
            if isSpeech {
                s.hasSpeech = true
                s.trailingSilence = 0
            } else if s.hasSpeech {
                s.trailingSilence += chunk.count
            }
            s.samples.append(contentsOf: chunk)
            s.totalWritten += Int64(chunk.count)
            // Safety cap if user is backgrounded for a long time without Metal running.
            if s.samples.count > Self.maxSamples {
                let drop = s.samples.count - Self.maxSamples
                s.samples.removeFirst(drop)
                s.baseOffset += Int64(drop)
            }
        }
    }

    func snapshotIfNew(minNewSamples: Int64 = 12_000) -> (samples: [Float], endOffset: Int64, shouldCommit: Bool, generation: UInt64)? {
        lock.withLock { s in
            guard s.hasSpeech, !s.samples.isEmpty else { return nil }
            let shouldCommit = s.samples.count >= Self.commitWindowSamples || s.trailingSilence >= Self.silenceCommitSamples
            guard shouldCommit || (s.totalWritten - s.lastTranscribedTotal >= minNewSamples) else { return nil }
            return (s.samples, s.totalWritten, shouldCommit, s.generation)
        }
    }

    enum RecordOutcome: Equatable, Sendable {
        case updated(String)
        case staleGeneration
        case droppedByCap
    }

    func recordResult(text: String, through endOffset: Int64, commit: Bool, generation: UInt64) -> RecordOutcome {
        lock.withLock { s in
            // Reject stale results from cancelled prior live tasks / sessions.
            guard s.generation == generation else { return .staleGeneration }
            // Buffer rolled past this snapshot while inference was in flight; keep live loop alive and retry current window.
            guard endOffset >= s.baseOffset else { return .droppedByCap }
            if endOffset > s.lastTranscribedTotal { s.lastTranscribedTotal = endOffset }
            let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if commit {
                if !clean.isEmpty {
                    s.committedText = s.committedText.isEmpty ? clean : "\(s.committedText) \(clean)"
                }
                s.draftText = ""
                let consumed = Int(max(0, min(Int64(s.samples.count), endOffset - s.baseOffset)))
                if consumed > 0 {
                    s.samples.removeFirst(consumed)
                    s.baseOffset += Int64(consumed)
                }
                // Recompute speech state using peak 100ms-frame RMS over remaining tail so short speech + silence isn't diluted.
                if s.samples.isEmpty {
                    s.hasSpeech = false
                    s.trailingSilence = 0
                } else {
                    let frameLen = 1_600
                    var detectedSpeech = false
                    var tailSilentSamples = 0
                    var idx = 0
                    while idx < s.samples.count {
                        let end = min(s.samples.count, idx + frameLen)
                        var sumSq: Float = 0
                        for i in idx..<end { let x = s.samples[i]; sumSq += x * x }
                        let rms = sqrt(sumSq / Float(end - idx))
                        if rms >= 0.008 {
                            detectedSpeech = true
                            tailSilentSamples = 0
                        } else if detectedSpeech {
                            tailSilentSamples += (end - idx)
                        }
                        idx = end
                    }
                    s.hasSpeech = detectedSpeech
                    s.trailingSilence = detectedSpeech ? tailSilentSamples : s.samples.count
                }
            } else {
                s.draftText = clean
            }
            if s.committedText.isEmpty { return .updated(s.draftText) }
            if s.draftText.isEmpty { return .updated(s.committedText) }
            return .updated("\(s.committedText) \(s.draftText)")
        }
    }

    func forceRetryPending() {
        lock.withLock { s in
            s.lastTranscribedTotal = s.baseOffset
        }
    }
}

struct IOSCallInsight: Identifiable, Codable, Equatable, Sendable {
    let id: String
    let ref: String?
    let title: String
    let source: String
    let detail: String
    let subject: String?
    let senderName: String?
    let dateLabel: String?
    let fullText: String?
    let timestamp: String
}

private struct IOSSharedContextItem: Codable, Sendable {
    let ref: String
    let source: String
    let title: String
    let senderName: String?
    let dateLabel: String
    let shortDate: String
    let searchText: String
    let compactLine: String
    let fullText: String
    var startDate: Date? = nil
    var isRecurring: Bool? = nil
}

private struct IOSSharedInsightsPacket: Codable, Sendable {
    let updatedAt: Date
    let items: [IOSSharedContextItem]
}

/// Thin iOS adapter over the unified `InsightsEngine` (SQLite FTS5 + NLEmbedding + FoundationModels).
private actor IOSLiveInsightsEngine {
    private var enabledSources: Set<InsightSource> = []

    func prepare(root: URL, recordings: [IOSRecording], textIndex: IOSTextIndex, useMacContext: Bool, useCalendar: Bool, useRecordings: Bool) async {
        let engine = InsightsEngine.shared
        let gen = await engine.beginGeneration()
        var enabled: Set<InsightSource> = []
        var mailRecords: [InsightRecord] = []
        var notesRecords: [InsightRecord] = []
        var macCalRecords: [InsightRecord] = []
        var localCalRecords: [InsightRecord] = []

        // 1. Load Mac -> iCloud Drive context packet (Mail, Notes, Calendar) + bounded Float16 vector cache if enabled and synced.
        var importedVectorData: Data? = nil
        if useMacContext {
            let vecURL = root.appendingPathComponent(".context/insights_vectors.bin")
            if await IOSRecorderStore.hydrateUbiquitousFile(vecURL), !Task.isCancelled {
                importedVectorData = InsightsEngine.readBoundedVectorFile(at: vecURL)
            }
            let packetURL = root.appendingPathComponent(".context/insights_context.json")
            if await IOSRecorderStore.hydrateUbiquitousFile(packetURL),
               !Task.isCancelled,
               let data = try? Data(contentsOf: packetURL),
               let packet = try? JSONDecoder().decode(IOSSharedInsightsPacket.self, from: data) {
                var calTitleCounts: [String: Int] = [:]
                for it in packet.items where it.source == "Calendar" {
                    calTitleCounts[it.title.lowercased(), default: 0] += 1
                }
                for it in packet.items {
                    guard let src = InsightSource(rawValue: it.source) else { continue }
                    let contentKey = InsightsEngine.opaqueID(for: "\(src.rawValue)|\(it.title)|\(it.senderName ?? "")|\(it.dateLabel)")
                    let rec = InsightRecord(
                        stableID: "\(src.rawValue):mac:\(contentKey)",
                        source: src,
                        title: it.title,
                        senderName: it.senderName,
                        attendees: it.senderName.map { [$0] } ?? [],
                        startDate: it.startDate,
                        dateLabel: it.dateLabel,
                        passageText: it.fullText,
                        fullText: it.fullText,
                        isRecurring: it.isRecurring ?? (src == .calendar && (calTitleCounts[it.title.lowercased()] ?? 0) >= 3)
                    )
                    switch src {
                    case .mail: mailRecords.append(rec)
                    case .notes: notesRecords.append(rec)
                    case .calendar: macCalRecords.append(rec)
                    case .transcript: break
                    }
                }
                if !mailRecords.isEmpty { enabled.insert(.mail) }
                if !notesRecords.isEmpty { enabled.insert(.notes) }
                if !macCalRecords.isEmpty { enabled.insert(.calendar) }
            }
        }
        guard !Task.isCancelled else { return }

        // 2. Standalone iOS Calendar events via EventKit (separate 200-event quota, deduplicated against Mac packet).
        var localCalKeys: Set<String> = []
        if useCalendar && EKEventStore.authorizationStatus(for: .event) == .fullAccess {
            enabled.insert(.calendar)
            let ek = EKEventStore()
            let now = Date.now
            let start = now.addingTimeInterval(-86_400 * 14)
            let end = now.addingTimeInterval(86_400 * 14)
            let rawEvents = ek.events(matching: ek.predicateForEvents(withStart: start, end: end, calendars: nil))
            var titleCounts: [String: Int] = [:]
            for ev in rawEvents {
                let t = (ev.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !t.isEmpty { titleCounts[t, default: 0] += 1 }
            }
            let events = rawEvents.sorted { abs($0.startDate.timeIntervalSince(now)) < abs($1.startDate.timeIntervalSince(now)) }
            for ev in events {
                let title = (ev.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !title.isEmpty else { continue }
                let epochMin = Int(ev.startDate.timeIntervalSince1970 / 60)
                let dedupKey = "\(title.lowercased())|\(epochMin)"
                guard localCalKeys.insert(dedupKey).inserted else { continue }
                let dl = ev.startDate.formatted(date: .abbreviated, time: .shortened)
                let attendees = (ev.attendees ?? []).compactMap { a -> String? in
                    let n = (a.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    return n.isEmpty ? nil : n
                }
                let loc = (ev.location ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let notes = String((ev.notes ?? "").prefix(600))
                let attendeeStr = attendees.isEmpty ? "" : " with \(attendees.prefix(6).joined(separator: ", "))"
                let locStr = loc.isEmpty ? "" : " at \(loc)"
                let detailText = notes.isEmpty ? "\(title) (\(dl))\(locStr)\(attendeeStr)" : "\(title) (\(dl))\(locStr)\(attendeeStr)\n\n\(notes)"
                let stableKey = InsightsEngine.opaqueID(for: "\(ev.eventIdentifier ?? title)@\(epochMin)")
                localCalRecords.append(InsightRecord(
                    stableID: "Calendar:\(stableKey)",
                    source: .calendar,
                    title: title,
                    senderName: attendees.first,
                    attendees: attendees,
                    startDate: ev.startDate,
                    endDate: ev.endDate,
                    location: loc.isEmpty ? nil : loc,
                    dateLabel: dl,
                    passageText: detailText,
                    fullText: detailText,
                    isRecurring: (titleCounts[title.lowercased()] ?? 1) >= 3
                ))
                if localCalRecords.count >= 200 { break }
            }
        }
        guard !Task.isCancelled else { return }

        // Prefer EventKit entries over Mac packet duplicates on (title, startMinute).
        let dedupedMacCal = macCalRecords.filter { rec in
            guard let dt = rec.startDate else { return true }
            let key = "\(rec.title.lowercased())|\(Int(dt.timeIntervalSince1970 / 60))"
            return !localCalKeys.contains(key)
        }
        let calRecords = localCalRecords + dedupedMacCal

        // 3. Recent locally synced recordings chunked into ~60-90s passages (opaque hashed IDs, no raw paths).
        var transcriptRecords: [InsightRecord] = []
        if useRecordings {
            enabled.insert(.transcript)
            for rec in recordings.prefix(150) where !rec.isCloudPlaceholder {
                if Task.isCancelled { return }
                let body = await textIndex.text(for: rec.id)
                let sourceText = body.isEmpty ? rec.preview : body
                let chunks = InsightsEngine.chunkTranscript(
                    idPrefix: rec.id,
                    title: rec.title,
                    date: rec.date,
                    dateLabel: rec.dateLabel,
                    rawMarkdown: sourceText
                )
                transcriptRecords.append(contentsOf: chunks)
            }
        }
        guard !Task.isCancelled else { return }

        enabledSources = enabled
        await engine.replaceAllSources(
            generation: gen,
            mail: mailRecords,
            notes: notesRecords,
            calendar: calRecords,
            transcripts: transcriptRecords,
            importedVectorData: importedVectorData
        )
        await engine.prewarmModel()
    }

    func analyze(liveText: String, existing: [IOSCallInsight]) async -> IOSCallInsight? {
        guard let match = await InsightsEngine.shared.analyze(
            liveText: liveText,
            enabledSources: enabledSources,
            existingIDs: existing.compactMap(\.ref),
            existingTitles: existing.map { $0.subject ?? $0.title }
        ) else {
            return nil
        }
        return IOSCallInsight(
            id: "\(Int(Date().timeIntervalSince1970 * 1000))-\(existing.count)",
            ref: match.stableID,
            title: match.title,
            source: match.source.rawValue,
            detail: match.detail,
            subject: match.subject,
            senderName: match.senderName,
            dateLabel: match.dateLabel,
            fullText: match.fullText,
            timestamp: ISO8601DateFormatter().string(from: .now)
        )
    }
}

@MainActor @Observable final class IOSCaptureState {
    var isRecording = false
    var isStarting = false
    var isFinalizing = false
    var isInterrupted = false
    var finalizingProgress: Double = 0
    var finalizingStatus = "Transcribing on-device…"
    var elapsed: Double = 0
    var liveText = ""
    var liveNotes = ""
    var liveInsights: [IOSCallInsight] = []
    var levels: [Float] = Array(repeating: 0.08, count: 32)
    var errorMessage: String?
}

// MARK: - Main Store

@MainActor @Observable final class IOSRecorderStore {
    static let shared = IOSRecorderStore()
    nonisolated static let iCloudContainerID = "iCloud.iCloud.ai.imagine.record"

    let model = IOSModelState()
    let capture = IOSCaptureState()

    var recordings: [IOSRecording] = []
    var sections: [IOSRecordingSection] = []
    var suggestedPrompts: [(icon: String, title: String, subtitle: String, prompt: String)] = [
        ("checklist", "Action items", "From this week", "What action items came up this week?"),
        ("sparkles", "Last meeting", "Quick summary", "Summarize my most recent meeting"),
        ("person.2", "Recent calls", "Key takeaways", "Key takeaways from recent calls"),
        ("clock", "Follow-ups", "Still open", "What follow-ups are still open?"),
    ]
    var libraryRevision = 0
    var pendingCloudCount = 0
    var isLoadingLibrary = false

    var chatThreads: [IOSChatThread] = []
    var activeThreadID: UUID?
    var activeScopedRecordingID: String?
    var activeScopedRecordingTitle: String?
    var chatMessages: [IOSChatMessage] = []
    var selectedTimeframe: IOSTimeframe = .all
    var isAsking = false
    var liveInsightsEnabled: Bool = (UserDefaults.standard.object(forKey: "liveInsightsEnabled") as? Bool) ?? true {
        didSet {
            UserDefaults.standard.set(liveInsightsEnabled, forKey: "liveInsightsEnabled")
            if !liveInsightsEnabled {
                liveInsightsTask?.cancel()
                liveInsightsTask = nil
                capture.liveInsights = []
                Task.detached(priority: .utility) { await InsightsEngine.shared.purgeAll() }
            } else if capture.isRecording {
                startLiveInsightsLoop(root: resolvediCloudRoot ?? Self.resolveRoot().0)
            }
        }
    }
    var useIOSCalendarInsights: Bool = (UserDefaults.standard.object(forKey: "useIOSCalendarInsights") as? Bool) ?? true {
        didSet {
            UserDefaults.standard.set(useIOSCalendarInsights, forKey: "useIOSCalendarInsights")
            if capture.isRecording && liveInsightsEnabled {
                startLiveInsightsLoop(root: resolvediCloudRoot ?? Self.resolveRoot().0)
            }
        }
    }
    var useMacContextInsights: Bool = (UserDefaults.standard.object(forKey: "useMacContextInsights") as? Bool) ?? true {
        didSet {
            UserDefaults.standard.set(useMacContextInsights, forKey: "useMacContextInsights")
            if capture.isRecording && liveInsightsEnabled {
                startLiveInsightsLoop(root: resolvediCloudRoot ?? Self.resolveRoot().0)
            }
        }
    }
    var usePastRecordingsInsights: Bool = (UserDefaults.standard.object(forKey: "usePastRecordingsInsights") as? Bool) ?? true {
        didSet {
            UserDefaults.standard.set(usePastRecordingsInsights, forKey: "usePastRecordingsInsights")
            if capture.isRecording && liveInsightsEnabled {
                startLiveInsightsLoop(root: resolvediCloudRoot ?? Self.resolveRoot().0)
            }
        }
    }

    private let modelManager = ModelManager()
    private let recorder = IOSAudioRecorder()
    private let liveBuffer = IOSLiveAudioBuffer()
    private let insightsEngine = IOSLiveInsightsEngine()
    private let textIndex = IOSTextIndex()
    private var transcriber: CohereTranscriber?
    private var transcriberFolder: URL?
    private var pendingCohereFolder: URL?
    private var activeSessionID: UUID?
    private var activeStagingDir: URL?
    private var activeDestDir: URL?
    private var recoveryDestDir: URL?
    private var isRecoveringOrphans = false
    private var needsOrphanRecovery = false
    private var liveNotesDirty = false
    private var continuingBaseOffset: Double = 0
    private var continuingPriorSegments: [IOSSegment] = []
    private var continuingPriorText: String = ""
    var selectedTab: Int = 0
    var askFocusTrigger: Int = 0
    var lastContinuableDir: URL?
    private var timerTask: Task<Void, Never>?
    private var liveTranscribeTask: Task<Void, Never>?
    private var liveTranscribeGen: UInt64 = 0
    private var liveInsightsTask: Task<Void, Never>?
    private var askTask: Task<Void, Never>?
    private var activeAskID: UUID?
    private var resolvediCloudRoot: URL?
    private var hasLoadedOnce = false
    private var pendingForceReload = false
    private var lastForegroundReloadAt: Date = .distantPast
    private var lifecycleObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var postFinalizeTasks: [URL: (token: UUID, task: Task<Void, Never>)] = [:]
    @ObservationIgnored private var deletingDirs: Set<URL> = []
    @ObservationIgnored private var deletingIDs: Set<String> = []
    @ObservationIgnored private var libraryMutationGen: UInt64 = 0

    nonisolated private static func canonicalDir(_ url: URL) -> URL {
        url.resolvingSymlinksInPath().standardizedFileURL
    }

    nonisolated private static func approvedRecordingRoots(cachedCloud: URL?) -> [URL] {
        var roots: [URL] = []
        if let cloud = cachedCloud ?? FileManager.default.url(forUbiquityContainerIdentifier: iCloudContainerID)?
            .appendingPathComponent("Documents/Recordings", isDirectory: true) {
            roots.append(canonicalDir(cloud))
        }
        if let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            roots.append(canonicalDir(docs.appendingPathComponent("Recordings", isDirectory: true)))
        }
        return roots
    }

    /// Strict ownership check delegating to the canonical cross-platform implementation.
    nonisolated private static func isVerifiedOwnedSessionDir(_ dir: URL, approvedRoots: [URL], fm: FileManager = .default) -> Bool {
        RecordingStorage.isOwnedSessionDirectory(dir, approvedRoots: approvedRoots, fm: fm)
    }

    nonisolated private static var stagingRoot: URL {
        var url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Record/Staging", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var rv = URLResourceValues()
        rv.isExcludedFromBackup = true
        try? url.setResourceValues(rv)
        return url
    }

    nonisolated private static var chatsURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Record/ios_chats.json")
    }

    init() {
        installLifecycleObservers()
        Task { await reloadLibrary() }
        Task {
            await syncModel()
            await recoverOrphanedSessions()
        }
        Task {
            let loaded = await Task.detached(priority: .utility) { () -> [IOSChatThread] in
                guard let data = try? Data(contentsOf: Self.chatsURL),
                      let decoded = try? JSONDecoder().decode([IOSChatThread].self, from: data) else { return [] }
                return decoded.sorted { $0.updatedAt > $1.updatedAt }
            }.value
            self.chatThreads = loaded
        }
    }

    private func installLifecycleObservers() {
        let nc = NotificationCenter.default
        let resign = nc.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // Stop scheduling new live Metal chunks as soon as app starts leaving foreground (e.g. lock button).
                self.liveTranscribeTask?.cancel()
                self.liveTranscribeTask = nil
            }
        }
        let bg = nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // Pause live Metal transcription while backgrounded; WAV capture keeps running uninterrupted.
                self.liveTranscribeTask?.cancel()
                self.liveTranscribeTask = nil
                if !self.capture.isRecording && !self.capture.isFinalizing, let engine = self.transcriber {
                    Task.detached(priority: .utility) { await engine.unload() }
                }
            }
        }
        let fg = nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let pendingFolder = self.pendingCohereFolder {
                    self.pendingCohereFolder = nil
                    await self.validateAndPromoteCohere(folder: pendingFolder)
                }
                if !self.model.isCohereReady && !self.model.isDownloading {
                    Task { await self.syncModel() }
                }
                if self.capture.isRecording {
                    self.recorder.resumeIfNeeded()
                    self.liveBuffer.forceRetryPending()
                    if self.liveTranscribeTask == nil, let sid = self.activeSessionID {
                        self.startLiveTranscribeLoop(sessionID: sid)
                    }
                } else if !self.capture.isFinalizing && !self.capture.isStarting {
                    if self.needsOrphanRecovery {
                        self.needsOrphanRecovery = false
                        Task { await self.recoverOrphanedSessions() }
                    }
                    if Date.now.timeIntervalSince(self.lastForegroundReloadAt) >= 15 {
                        self.lastForegroundReloadAt = .now
                        Task { await self.reloadLibrary(force: true) }
                    }
                }
            }
        }
        let mem = nc.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.capture.isRecording, !self.capture.isFinalizing, let engine = self.transcriber else { return }
                Task.detached(priority: .utility) { await engine.unload() }
            }
        }
        let ubiq = nc.addObserver(forName: .NSUbiquityIdentityDidChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // Bump generation so any in-flight scan cannot restore the previous iCloud container root.
                self.libraryMutationGen &+= 1
                self.resolvediCloudRoot = nil
                self.lastContinuableDir = nil
                Task { await self.reloadLibrary(force: true) }
            }
        }
        lifecycleObservers = [resign, bg, fg, mem, ubiq]
    }

    private static let persistQueue = DispatchQueue(label: "ai.imagine.record.ios.chats")

    private func persistThreads() {
        let snapshot = chatThreads
        Self.persistQueue.async {
            let url = Self.chatsURL
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    private func syncActiveThread() {
        guard !chatMessages.isEmpty else { return }
        let title = chatMessages.first(where: \.isUser)?.text.prefix(64).description ?? "New Chat"
        if let tid = activeThreadID, let idx = chatThreads.firstIndex(where: { $0.id == tid }) {
            chatThreads[idx].messages = chatMessages
            chatThreads[idx].updatedAt = .now
            chatThreads[idx].scopedRecordingID = activeScopedRecordingID
            chatThreads[idx].scopedRecordingTitle = activeScopedRecordingTitle
            let item = chatThreads.remove(at: idx)
            chatThreads.insert(item, at: 0)
        } else {
            let t = IOSChatThread(
                title: title,
                updatedAt: .now,
                messages: chatMessages,
                scopedRecordingID: activeScopedRecordingID,
                scopedRecordingTitle: activeScopedRecordingTitle
            )
            activeThreadID = t.id
            chatThreads.insert(t, at: 0)
        }
        if chatThreads.count > 60 { chatThreads = Array(chatThreads.prefix(60)) }
        persistThreads()
    }

    func selectThread(_ thread: IOSChatThread) {
        askTask?.cancel()
        activeAskID = nil
        isAsking = false
        activeThreadID = thread.id
        activeScopedRecordingID = thread.scopedRecordingID
        activeScopedRecordingTitle = thread.scopedRecordingTitle
        chatMessages = thread.messages
    }

    func deleteThreads(_ targets: [IOSChatThread]) {
        let ids = Set(targets.map(\.id))
        chatThreads.removeAll { ids.contains($0.id) }
        if let active = activeThreadID, ids.contains(active) {
            askTask?.cancel()
            activeAskID = nil
            isAsking = false
            activeThreadID = nil
            activeScopedRecordingID = nil
            activeScopedRecordingTitle = nil
            chatMessages = []
        }
        persistThreads()
    }

    func recordings(for ids: [String]) -> [IOSRecording] {
        let byID = Dictionary(uniqueKeysWithValues: recordings.map { ($0.id, $0) })
        return ids.compactMap { byID[$0] }
    }

    nonisolated static func resolveRoot() -> (url: URL, isCloud: Bool) {
        if let u = FileManager.default.url(forUbiquityContainerIdentifier: iCloudContainerID) {
            return (u.appendingPathComponent("Documents/Recordings", isDirectory: true), true)
        }
        let local = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Recordings", isDirectory: true)
        return (local, false)
    }

    /// Validates a Cohere folder on the foreground GPU before promoting it over Apple Instant (never loads Metal in background).
    private func validateAndPromoteCohere(folder: URL) async {
        guard AppleSpeechEngine.effectiveCohereLanguage() != nil else { return }
        guard UIApplication.shared.applicationState == .active else {
            pendingCohereFolder = folder
            return
        }
        if transcriber != nil && transcriberFolder == folder {
            pendingCohereFolder = nil
            return
        }
        guard transcriber == nil || (!capture.isRecording && !capture.isFinalizing) else {
            pendingCohereFolder = folder
            return
        }
        do {
            let candidate = try CohereTranscriber(folder: folder, preload: false)
            try await candidate.load()
            if !capture.isRecording && !capture.isFinalizing {
                await candidate.unload()
            }
            // Re-check activity state after async GPU load so an in-flight session isn't mutated mid-capture.
            guard transcriber == nil || (!capture.isRecording && !capture.isFinalizing) else {
                pendingCohereFolder = folder
                return
            }
            transcriber = candidate
            transcriberFolder = folder
            pendingCohereFolder = nil
            model.isCohereReady = true
            model.isUsingAppleInstant = false
            model.isReady = true
            model.status = "On-Device Ready"
            if capture.isRecording, liveTranscribeTask == nil, UIApplication.shared.applicationState == .active, let sid = activeSessionID {
                startLiveTranscribeLoop(sessionID: sid)
            }
        } catch {
            // Never clobber an already working Cohere transcriber if re-promotion to a newer folder fails.
            if transcriber == nil {
                transcriberFolder = nil
                model.isCohereReady = false
                model.isUsingAppleInstant = AppleSpeechEngine.isAvailableOnThisOS
                model.isReady = model.isUsingAppleInstant
                model.status = model.isUsingAppleInstant ? "Instant On-Device Ready" : "Model unavailable"
            }
        }
    }

    func syncModel() async {
        let cohereLang = AppleSpeechEngine.effectiveCohereLanguage()
        if AppleSpeechEngine.isAvailableOnThisOS && transcriber == nil {
            // 0 MB instant start immediately on iOS 26+; validate any cached Cohere weights before promoting.
            model.isUsingAppleInstant = true
            model.isCohereReady = false
            model.isReady = await AppleSpeechEngine.isAssetReadyNow()
            model.status = model.isReady
                ? "Ready to record · High-accuracy model 0%"
                : "Preparing instant speech…"
            Task.detached(priority: .utility) { [weak self] in
                let ok = (await AppleSpeechEngine.ensureLocaleReady()) != nil
                await MainActor.run {
                    guard let self, self.model.isUsingAppleInstant else { return }
                    self.model.isReady = ok
                    if ok && !self.model.isDownloading {
                        self.model.status = "Instant On-Device Ready"
                    }
                }
            }
        }
        if let local = ModelManager.existingLocalFolder(), cohereLang != nil {
            if transcriber == nil || transcriberFolder != local {
                await validateAndPromoteCohere(folder: local)
            }
        }
        guard cohereLang != nil else {
            model.isDownloading = false
            return
        }
        do {
            model.isDownloading = !model.isCohereReady
            let folder = try await modelManager.ensureModel { [weak self] prog in
                await MainActor.run {
                    guard let self, self.model.isDownloading else { return }
                    let pct = Int((prog.fraction * 100).rounded())
                    self.model.progress = prog.fraction
                    self.model.status = self.model.isUsingAppleInstant
                        ? "Ready to record · High-accuracy model \(pct)%"
                        : "\(prog.label) \(pct)%"
                }
            }
            model.isDownloading = false
            model.progress = 1.0
            await validateAndPromoteCohere(folder: folder)
        } catch {
            model.isDownloading = false
            if model.isUsingAppleInstant {
                model.isReady = await AppleSpeechEngine.isAssetReadyNow()
                model.status = model.isReady ? "Instant On-Device Ready" : "Speech asset unavailable offline"
            } else if !model.isReady {
                model.status = "Model download failed"
                capture.errorMessage = error.localizedDescription
            }
        }
    }

    func toggleRecording() {
        if capture.isRecording { stopRecording() } else { startRecording(continuingDir: nil) }
    }

    func startNewRecording() {
        guard !capture.isRecording, !capture.isStarting, !capture.isFinalizing else { return }
        startRecording(continuingDir: nil)
    }

    func stopRecordingIfActive() {
        guard capture.isRecording else { return }
        stopRecording()
    }

    func continueLastRecording() {
        guard !capture.isRecording, !capture.isStarting, !capture.isFinalizing else { return }
        guard let dir = lastContinuableDir ?? recordings.first(where: { $0.isSessionFolder && $0.hasAudio && !$0.hasVideo })?.directory else { return }
        startRecording(continuingDir: dir)
    }

    func continueRecording(_ recording: IOSRecording) {
        guard !capture.isRecording, !capture.isStarting, !capture.isFinalizing else { return }
        guard recording.isSessionFolder, recording.hasAudio, !recording.hasVideo else { return }
        selectedTab = 0
        startRecording(continuingDir: recording.directory)
    }

    func updateLiveNotes(_ text: String) {
        capture.liveNotes = text
        liveNotesDirty = true
        let dir = activeStagingDir ?? lastContinuableDir
        guard let dir else { return }
        _ = MeetingSummaryGenerator.writeUserNotes(text, in: dir)
        if let stagingDir = activeStagingDir {
            let jURL = stagingDir.appendingPathComponent(".staging_journal.json")
            if let data = try? Data(contentsOf: jURL),
               var journal = try? JSONDecoder().decode(IOSStagingJournal.self, from: data) {
                journal.notesCleared = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                if let encoded = try? JSONEncoder().encode(journal) {
                    try? encoded.write(to: jURL, options: .atomic)
                }
            }
        }
    }

    func deleteLastRecording(targetDir: URL? = nil) {
        guard !capture.isRecording, !capture.isStarting, !capture.isFinalizing else { return }
        guard let dir = targetDir ?? lastContinuableDir else { return }
        let canonDir = Self.canonicalDir(dir)
        let targetRec: IOSRecording
        if let existing = recordings.first(where: {
            $0.isSessionFolder
                && Self.canonicalDir($0.directory) == canonDir
                && $0.fileURL.lastPathComponent == "transcript.md"
        }) {
            targetRec = existing
        } else {
            // Route fallback through the exact same verified deletion + error reporting pipeline.
            let mdURL = dir.appendingPathComponent("transcript.md")
            targetRec = IOSRecording(
                id: mdURL.path, fileURL: mdURL, directory: dir, isSessionFolder: true,
                date: .now, title: "", preview: "", hasAudio: true, hasVideo: false,
                wordCount: 0, isCloudPlaceholder: false, tag: nil
            )
        }
        let accepted = delete([targetRec], notifySuccessOnComplete: true)
        if !accepted.isEmpty {
            capture.liveText = ""
            capture.liveNotes = ""
            capture.liveInsights = []
            capture.elapsed = 0
            capture.errorMessage = nil
        }
    }

    private func startRecording(continuingDir: URL? = nil) {
        guard !capture.isRecording, !capture.isStarting, !capture.isFinalizing, !isRecoveringOrphans else { return }
        if let contDir = continuingDir {
            let approvedRoots = Self.approvedRecordingRoots(cachedCloud: resolvediCloudRoot)
            guard Self.isVerifiedOwnedSessionDir(contDir, approvedRoots: approvedRoots) else {
                capture.errorMessage = "Cannot continue this item because it is not a valid Imagine Recall session folder."
                UINotificationFeedbackGenerator().notificationOccurred(.error)
                return
            }
        }
        capture.isStarting = true
        capture.errorMessage = nil
        liveNotesDirty = false
        // Reserve destination synchronously before async permissions/hydration so Delete cannot race startup.
        if let contDir = continuingDir {
            activeDestDir = contDir
        }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()

        Task {
            var startedSuccessfully = false
            defer {
                capture.isStarting = false
                if !startedSuccessfully {
                    activeDestDir = nil
                    if needsOrphanRecovery {
                        needsOrphanRecovery = false
                        Task { await self.recoverOrphanedSessions() }
                    }
                }
            }
            guard await AVAudioApplication.requestRecordPermission() else {
                capture.errorMessage = "Microphone permission is required."
                UINotificationFeedbackGenerator().notificationOccurred(.error)
                return
            }
            do {
                let root: URL
                if let cached = resolvediCloudRoot {
                    root = cached
                } else {
                    let rootGen = libraryMutationGen
                    let res = await Task.detached(priority: .userInitiated) { Self.resolveRoot() }.value
                    if res.isCloud && libraryMutationGen == rootGen { resolvediCloudRoot = res.url }
                    root = res.url
                }
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                let fmt = DateFormatter()
                fmt.locale = Locale(identifier: "en_US_POSIX")
                fmt.dateFormat = "yyyy-MM-dd_HH-mm-ss"
                let folderName = "\(fmt.string(from: .now))_\(UUID().uuidString.lowercased())"
                let stagingDir = Self.stagingRoot.appendingPathComponent(folderName, isDirectory: true)
                let destDir = continuingDir ?? root.appendingPathComponent(folderName, isDirectory: true)
                try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

                var baseOffset: Double = 0
                var priorAudioSHA256: String? = nil
                var priorTranscriptSHA256: String? = nil
                var priorSegs: [IOSSegment] = []
                var priorText = ""
                var priorInsights: [IOSCallInsight] = []
                var initialNotes = ""
                if let contDir = continuingDir {
                    // Block Continue if an earlier staging retry for this same destination is still pending.
                    if Self.hasPendingStaging(for: contDir) {
                        try? FileManager.default.removeItem(at: stagingDir)
                        throw NSError(domain: "IOSRecorderStore", code: 2, userInfo: [
                            NSLocalizedDescriptionKey: "A previous recording save for this session is still finishing. Please wait a moment and try again."
                        ])
                    }
                    // Also refuse continuation if an unfinished macOS raw WAV part exists in the shared folder.
                    let wavCheck = try RecordingStorage.inspectUnmixedRawWavParts(in: contDir)
                    if wavCheck.hasBlockingParts {
                        try? FileManager.default.removeItem(at: stagingDir)
                        throw NSError(domain: "IOSRecorderStore", code: 2, userInfo: [
                            NSLocalizedDescriptionKey: "An unmixed recording part from another device is still present. Wait for it to finish before continuing."
                        ])
                    }
                    let existingM4A = contDir.appendingPathComponent("recording.m4a")
                    let existingJSON = contDir.appendingPathComponent("transcript.json")
                    let existingJSONStub = contDir.appendingPathComponent(".transcript.json.icloud")
                    let existingMD = contDir.appendingPathComponent("transcript.md")
                    let existingMDStub = contDir.appendingPathComponent(".transcript.md.icloud")
                    let existingInsights = contDir.appendingPathComponent("insights.json")
                    let m4aOK = await Self.hydrateUbiquitousFile(existingM4A, requireCurrent: true)
                    let jsonReach = Self.reachability(of: existingJSON)
                    let jsonStubReach = Self.reachability(of: existingJSONStub)
                    if jsonReach == .accessError || jsonStubReach == .accessError {
                        try? FileManager.default.removeItem(at: stagingDir)
                        throw NSError(domain: "IOSRecorderStore", code: 2, userInfo: [
                            NSLocalizedDescriptionKey: "Couldn't verify previous transcript status. Please wait a moment and try again."
                        ])
                    }
                    let jsonExpected = (jsonReach == .present || jsonStubReach == .present)
                    let jsonOK = jsonExpected ? await Self.hydrateUbiquitousFile(existingJSON, requireCurrent: true) : true
                    var mdExpected = false
                    var mdOK = true
                    if !jsonExpected {
                        let mdReach = Self.reachability(of: existingMD)
                        let mdStubReach = Self.reachability(of: existingMDStub)
                        if mdReach == .accessError || mdStubReach == .accessError {
                            try? FileManager.default.removeItem(at: stagingDir)
                            throw NSError(domain: "IOSRecorderStore", code: 2, userInfo: [
                                NSLocalizedDescriptionKey: "Couldn't verify previous transcript status. Please wait a moment and try again."
                            ])
                        }
                        mdExpected = (mdReach == .present || mdStubReach == .present)
                        mdOK = mdExpected ? await Self.hydrateUbiquitousFile(existingMD, requireCurrent: true) : true
                    }
                    _ = await Self.hydrateUbiquitousFile(existingInsights)
                    guard m4aOK && jsonOK && mdOK else {
                        try? FileManager.default.removeItem(at: stagingDir)
                        throw NSError(domain: "IOSRecorderStore", code: 2, userInfo: [
                            NSLocalizedDescriptionKey: "Previous recording is still syncing from iCloud. Please wait a moment and try again."
                        ])
                    }
                    let loaded = try await Task.detached(priority: .userInitiated) { () -> (Double, String?, String?, [IOSSegment], [IOSCallInsight], String) in
                        var dur: Double = 0
                        if let f = try? AVAudioFile(forReading: existingM4A), f.processingFormat.sampleRate > 0 {
                            dur = Double(f.length) / f.processingFormat.sampleRate
                        }
                        let sha = ModelManager.sha256Hex(of: existingM4A)
                        var trSHA: String? = nil
                        var segs: [IOSSegment] = []
                        if jsonExpected {
                            trSHA = ModelManager.sha256Hex(of: existingJSON)
                            let d = try Data(contentsOf: existingJSON)
                            segs = try JSONDecoder().decode([IOSSegment].self, from: d)
                        } else if mdExpected {
                            trSHA = ModelManager.sha256Hex(of: existingMD)
                            let md = try String(contentsOf: existingMD, encoding: .utf8)
                            // Preserve existing Markdown transcript strictly when transcript.json is missing/legacy.
                            let strict = RecordingStorage.parseMarkdownSegmentsStrict(md)
                            if strict.hasUnparsedContent {
                                throw NSError(domain: "IOSRecorderStore", code: 3, userInfo: [
                                    NSLocalizedDescriptionKey: "Previous Markdown transcript contains custom or multiline formatting. Start a new recording instead of overwriting it."
                                ])
                            }
                            segs = strict.segments.map {
                                IOSSegment(speaker: $0.speaker, t: $0.offsetSeconds, text: $0.text, words: [])
                            }
                        }
                        var ins: [IOSCallInsight] = []
                        if let d = try? Data(contentsOf: existingInsights),
                           let dec = try? JSONDecoder().decode([IOSCallInsight].self, from: d) {
                            ins = dec
                        }
                        let notes = MeetingSummaryGenerator.readUserNotes(in: contDir)
                        return (dur, sha, trSHA, segs, ins, notes)
                    }.value
                    guard loaded.0 > 0, let sha = loaded.1 else {
                        try? FileManager.default.removeItem(at: stagingDir)
                        throw NSError(domain: "IOSRecorderStore", code: 2, userInfo: [
                            NSLocalizedDescriptionKey: "Couldn't open previous recording to continue. Wait for iCloud sync or start a new recording."
                        ])
                    }
                    baseOffset = loaded.0
                    priorAudioSHA256 = sha
                    priorTranscriptSHA256 = loaded.2
                    priorSegs = loaded.3
                    priorText = priorSegs.map(\.text).joined(separator: " ")
                    priorInsights = loaded.4
                    initialNotes = loaded.5
                }
                // Persist an atomic staging journal BEFORE capture starts (required — never silently fail).
                // Sanitize insights to transcript-only so private Mac Mail/Notes bodies are never persisted in staging.
                let sanitizedPriorInsights = priorInsights.filter { $0.source.caseInsensitiveCompare("transcript") == .orderedSame }
                let journal = IOSStagingJournal(
                    destPath: destDir.path,
                    baseOffset: baseOffset,
                    priorAudioSHA256: priorAudioSHA256,
                    priorTranscriptSHA256: priorTranscriptSHA256,
                    priorSegmentCount: priorSegs.count,
                    expectedAudioSHA256: nil,
                    priorSegments: priorSegs,
                    priorInsights: sanitizedPriorInsights,
                    audioPublished: false
                )
                let jData = try JSONEncoder().encode(journal)
                try jData.write(to: stagingDir.appendingPathComponent(".staging_journal.json"), options: .atomic)

                let sessionID = UUID()
                liveBuffer.reset()
                let buf = liveBuffer
                // Start audio hardware BEFORE mutating visible capture state so a failed startup NEVER
                // displays recording B while `lastContinuableDir` still points at recording A!
                do {
                    try recorder.start(
                        wavURL: stagingDir.appendingPathComponent("me.wav"),
                        onLevel: { [weak self] level in
                            Task { @MainActor [weak self] in
                                guard let self, self.capture.isRecording, self.activeSessionID == sessionID else { return }
                                var bars = self.capture.levels
                                bars.removeFirst(); bars.append(level)
                                self.capture.levels = bars
                            }
                        },
                        onSamples: { samples in
                            // Synchronous lock-backed append directly on audio queue (strict order, zero task spam).
                            buf.append(samples)
                        },
                        onStateChange: { [weak self] interrupted, errMsg in
                            Task { @MainActor [weak self] in
                                guard let self, self.activeSessionID == sessionID else { return }
                                self.capture.isInterrupted = interrupted
                                if let errMsg { self.capture.errorMessage = errMsg }
                            }
                        }
                    )
                } catch {
                    try? FileManager.default.removeItem(at: stagingDir)
                    throw error
                }
                continuingBaseOffset = baseOffset
                continuingPriorSegments = priorSegs
                continuingPriorText = priorText
                capture.liveText = priorText
                capture.liveNotes = initialNotes
                // Reset dirty flag AFTER recorder.start succeeds so edits to A during B's startup never mark B dirty!
                liveNotesDirty = false
                capture.liveInsights = priorInsights
                capture.isInterrupted = false
                capture.finalizingProgress = 0
                capture.levels = Array(repeating: 0.08, count: 32)
                activeSessionID = sessionID
                activeStagingDir = stagingDir
                activeDestDir = destDir
                startedSuccessfully = true
                capture.elapsed = baseOffset
                capture.isRecording = true
                timerTask?.cancel()
                timerTask = Task { [weak self] in
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .milliseconds(100))
                        guard let self, !Task.isCancelled, self.activeSessionID == sessionID else { break }
                        self.capture.elapsed = baseOffset + self.recorder.capturedSeconds
                    }
                }
                startLiveTranscribeLoop(sessionID: sessionID)
                if liveInsightsEnabled {
                    startLiveInsightsLoop(root: root, resetSession: true)
                }
            } catch {
                capture.errorMessage = error.localizedDescription
                UINotificationFeedbackGenerator().notificationOccurred(.error)
            }
        }
    }

    private func startLiveTranscribeLoop(sessionID: UUID) {
        liveTranscribeTask?.cancel()
        liveTranscribeTask = nil
        // Never start Metal / live decode while backgrounded; foreground observer restarts it cleanly.
        guard UIApplication.shared.applicationState == .active else { return }
        liveTranscribeGen &+= 1
        let loopGen = liveTranscribeGen
        let buf = liveBuffer
        let cohereLang = AppleSpeechEngine.effectiveCohereLanguage()

        enum LiveEngine: @unchecked Sendable {
            case cohere(CohereTranscriber, String)
            case appleInstant
        }
        let chosenEngine: LiveEngine
        if let engine = transcriber, let lang = cohereLang {
            chosenEngine = .cohere(engine, lang)
        } else if AppleSpeechEngine.isAvailableOnThisOS {
            chosenEngine = .appleInstant
        } else {
            return
        }

        // Unified live loop for both Cohere Metal and 0 MB Apple SpeechAnalyzer (single cancellation/commit state machine).
        liveTranscribeTask = Task.detached(priority: .userInitiated) { [weak self] in
            defer {
                Task { @MainActor [weak self] in
                    if let self, self.liveTranscribeGen == loopGen {
                        self.liveTranscribeTask = nil
                    }
                }
            }
            switch chosenEngine {
            case .cohere(let engine, _):
                let activeBeforeLoad = await MainActor.run { UIApplication.shared.applicationState == .active }
                guard activeBeforeLoad, !Task.isCancelled else { return }
                do {
                    try await engine.load()
                } catch {
                    await MainActor.run { [weak self] in
                        guard let self, !Task.isCancelled, self.capture.isRecording,
                              self.activeSessionID == sessionID, self.liveTranscribeGen == loopGen else { return }
                        self.transcriber = nil
                        self.transcriberFolder = nil
                        self.model.isCohereReady = false
                        if AppleSpeechEngine.isAvailableOnThisOS {
                            self.model.isUsingAppleInstant = true
                            self.model.isReady = true
                            self.model.status = "Instant On-Device Ready"
                            self.startLiveTranscribeLoop(sessionID: sessionID)
                        } else {
                            self.capture.errorMessage = "Model load failed: \(error.localizedDescription)"
                        }
                    }
                    return
                }
            case .appleInstant:
                // Trigger OS asset install detached so cancelling liveTranscribeTask on Stop never blocks on network!
                if (await AppleSpeechEngine.installedLocaleNow()) == nil {
                    Task.detached(priority: .utility) {
                        _ = await AppleSpeechEngine.ensureLocaleReady()
                    }
                }
            }

            var consecutiveFailures = 0
            while !Task.isCancelled {
                let intervalMs = ProcessInfo.processInfo.isLowPowerModeEnabled ? 3500 : 1600
                try? await Task.sleep(for: .milliseconds(intervalMs))
                if Task.isCancelled { break }
                // iOS forbids Metal GPU command buffers while backgrounded; WAV capture continues uninterrupted.
                let isForeground = await MainActor.run { UIApplication.shared.applicationState == .active }
                guard isForeground else { continue }
                if case .appleInstant = chosenEngine, (await AppleSpeechEngine.installedLocaleNow()) == nil {
                    continue
                }
                guard let snap = buf.snapshotIfNew(minNewSamples: 12_000) else { continue }
                do {
                    let decodedText: String
                    switch chosenEngine {
                    case .cohere(let engine, let lang):
                        decodedText = try await engine.transcribe(snap.samples, mode: .clean, language: lang, timestamps: false).text
                    case .appleInstant:
                        decodedText = try await AppleSpeechEngine.transcribeSamples(snap.samples)
                    }
                    guard !Task.isCancelled else { break }
                    switch buf.recordResult(text: decodedText, through: snap.endOffset, commit: snap.shouldCommit, generation: snap.generation) {
                    case .staleGeneration:
                        return
                    case .droppedByCap:
                        buf.forceRetryPending()
                        continue
                    case .updated(let accumulated):
                        consecutiveFailures = 0
                        if !accumulated.isEmpty {
                            await MainActor.run { [weak self] in
                                guard let self, self.capture.isRecording, self.activeSessionID == sessionID else { return }
                                self.capture.liveText = self.continuingPriorText.isEmpty ? accumulated : "\(self.continuingPriorText) \(accumulated)"
                            }
                        }
                    }
                } catch {
                    // Don't markTranscribed on failure so returning to foreground retries the exact window.
                    if case .cohere = chosenEngine {
                        consecutiveFailures += 1
                        let stillActive = await MainActor.run { UIApplication.shared.applicationState == .active }
                        if stillActive && consecutiveFailures >= 3 {
                            await MainActor.run { [weak self] in
                                guard let self, self.activeSessionID == sessionID else { return }
                                self.capture.errorMessage = "Live transcription paused: \(error.localizedDescription)"
                            }
                        }
                    }
                }
            }
        }
    }

    private func startLiveInsightsLoop(root: URL, resetSession: Bool = false) {
        liveInsightsTask?.cancel()
        let activeDirStd = activeDestDir?.standardizedFileURL
        let snapshotRecs = recordings.filter { rec in
            guard let activeDirStd else { return true }
            return rec.directory.standardizedFileURL != activeDirStd
        }
        let seedIDs = capture.liveInsights.compactMap(\.ref)
        let seedTitles = capture.liveInsights.compactMap(\.subject)
        let insEngine = insightsEngine
        let idx = textIndex
        let useMac = useMacContextInsights
        let useCal = useIOSCalendarInsights
        let useRecs = usePastRecordingsInsights
        liveInsightsTask = Task.detached(priority: .utility) { [weak self] in
            if resetSession {
                await InsightsEngine.shared.resetSession(existingStableIDs: seedIDs, existingTitles: seedTitles)
            }
            await insEngine.prepare(root: root, recordings: snapshotRecs, textIndex: idx, useMacContext: useMac, useCalendar: useCal, useRecordings: useRecs)
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(3200))
                if Task.isCancelled { break }
                let state: (active: Bool, enabled: Bool, recording: Bool, text: String, existing: [IOSCallInsight]) = await MainActor.run {
                    guard let self else { return (false, false, false, "", []) }
                    return (UIApplication.shared.applicationState == .active, self.liveInsightsEnabled, self.capture.isRecording, self.capture.liveText, self.capture.liveInsights)
                }
                guard state.recording, state.enabled else { break }
                guard state.active else { continue }
                let recentSpeech = String(state.text.suffix(360))
                if let card = await insEngine.analyze(liveText: recentSpeech, existing: state.existing) {
                    await MainActor.run {
                        guard let self, self.capture.isRecording, self.liveInsightsEnabled else { return }
                        let sourceAllowed: Bool
                        switch card.source {
                        case "Mail", "Notes": sourceAllowed = self.useMacContextInsights
                        case "Calendar": sourceAllowed = self.useIOSCalendarInsights || self.useMacContextInsights
                        case "Transcript": sourceAllowed = self.usePastRecordingsInsights
                        default: sourceAllowed = false
                        }
                        guard sourceAllowed, !self.capture.liveInsights.contains(where: { $0.id == card.id }) else { return }
                        self.capture.liveInsights.insert(card, at: 0)
                        UIImpactFeedbackGenerator(style: .soft).impactOccurred()
                    }
                }
            }
        }
    }

    func loadMacInsightsPacketStatus() async -> (synced: Bool, itemCount: Int) {
        let root = resolvediCloudRoot ?? Self.resolveRoot().0
        let packetURL = root.appendingPathComponent(".context/insights_context.json")
        _ = await Self.hydrateUbiquitousFile(packetURL)
        return await Task.detached(priority: .utility) {
            guard let data = try? Data(contentsOf: packetURL),
                  let packet = try? JSONDecoder().decode(IOSSharedInsightsPacket.self, from: data) else {
                return (false, 0)
            }
            return (true, packet.items.count)
        }.value
    }

    private func waitUntilForeground() async {
        while UIApplication.shared.applicationState != .active {
            capture.finalizingStatus = "Return to app to finish transcribing…"
            await withCheckedContinuation { cont in
                var token: NSObjectProtocol?
                token = NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
                    if let t = token { NotificationCenter.default.removeObserver(t) }
                    cont.resume()
                }
            }
        }
    }

    private func finalizeSession(
        stagingDir: URL,
        destDir: URL,
        insights: [IOSCallInsight],
        updateLiveUI: Bool,
        baseOffset: Double = 0,
        priorSegments: [IOSSegment] = [],
        ownsBackgroundTask: Bool = true
    ) async {
        var bgID: UIBackgroundTaskIdentifier = .invalid
        if ownsBackgroundTask {
            bgID = UIApplication.shared.beginBackgroundTask(withName: "FinalizeRecording") {
                let id = bgID
                bgID = .invalid
                if id != .invalid { UIApplication.shared.endBackgroundTask(id) }
            }
        }
        defer {
            let id = bgID
            bgID = .invalid
            if id != .invalid { UIApplication.shared.endBackgroundTask(id) }
        }

        let wavURL = stagingDir.appendingPathComponent("me.wav")
        var newPartSegments: [IOSSegment] = []
        var transcriptionFailed = false

        // Never block Stop on a network model download! If Cohere finished downloading and we're active, promote it now;
        // otherwise transcribe with Apple Instant or publish audio immediately with staging kept for later recovery.
        if let pendingFolder = pendingCohereFolder, UIApplication.shared.applicationState == .active {
            pendingCohereFolder = nil
            await validateAndPromoteCohere(folder: pendingFolder)
        }
        let cohereLang = AppleSpeechEngine.effectiveCohereLanguage()
        let useCohere = (transcriber != nil && cohereLang != nil)
        let hadTranscriber = useCohere || AppleSpeechEngine.isAvailableOnThisOS

        var transcribedSuccessfully = false
        if useCohere, let engine = transcriber, let lang = cohereLang, FileManager.default.fileExists(atPath: wavURL.path) {
            var cohereSegs: [IOSSegment] = []
            let wantTimestamps = (lang != "ja" && lang != "zh")
            do {
                await waitUntilForeground()
                capture.finalizingStatus = "Transcribing on-device…"
                try await engine.load()
                let file = try AVAudioFile(forReading: wavURL)
                guard file.processingFormat.sampleRate > 0 else {
                    throw NSError(domain: "IOSRecorderStore", code: 10, userInfo: [NSLocalizedDescriptionKey: "Invalid WAV sample rate."])
                }
                let totalFrames = max(Int64(1), file.length)
                let chunk: AVAudioFrameCount = 16_000 * 30
                guard let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: chunk) else {
                    throw NSError(domain: "IOSRecorderStore", code: 11, userInfo: [NSLocalizedDescriptionKey: "Failed to allocate transcription buffer."])
                }
                var offset = baseOffset
                while file.framePosition < file.length {
                    await waitUntilForeground()
                    buf.frameLength = 0
                    try file.read(into: buf, frameCount: AVAudioFrameCount(min(Int64(chunk), file.length - file.framePosition)))
                    guard buf.frameLength > 0, let ptr = buf.floatChannelData?[0] else {
                        throw NSError(domain: "IOSRecorderStore", code: 12, userInfo: [NSLocalizedDescriptionKey: "Unexpected end of recorded audio during transcription."])
                    }
                    let samples = Array(UnsafeBufferPointer(start: ptr, count: Int(buf.frameLength)))
                    let dur = Double(samples.count) / file.processingFormat.sampleRate
                    if samples.count >= 4_000 {
                        let res: Engine.Transcript
                        if wantTimestamps {
                            do {
                                res = try await engine.transcribe(samples, mode: .clean, language: lang, timestamps: true)
                            } catch {
                                await waitUntilForeground()
                                res = try await engine.transcribe(samples, mode: .clean, language: lang, timestamps: false)
                            }
                        } else {
                            res = try await engine.transcribe(samples, mode: .clean, language: lang, timestamps: false)
                        }
                        let txt = res.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !txt.isEmpty {
                            let words = res.words.map { IOSWord(w: $0.text, t: ((offset + $0.start) * 10).rounded() / 10) }
                            cohereSegs.append(IOSSegment(speaker: "Me", t: (offset * 10).rounded() / 10, text: txt, words: words))
                        }
                    }
                    offset += dur
                    let pct = min(1.0, Double(file.framePosition) / Double(totalFrames))
                    capture.finalizingProgress = pct
                    capture.finalizingStatus = "Transcribing on-device… \(Int((pct * 100).rounded()))%"
                }
                newPartSegments = cohereSegs
                transcribedSuccessfully = true
            } catch {
                // Invalidate broken Cohere wrapper and fall back cleanly to Apple SpeechAnalyzer below.
                transcriber = nil
                transcriberFolder = nil
                model.isCohereReady = false
                if !AppleSpeechEngine.isAvailableOnThisOS {
                    transcriptionFailed = true
                    if updateLiveUI {
                        capture.errorMessage = "Transcription error: \(error.localizedDescription)"
                    }
                }
            }
        }
        if !transcribedSuccessfully && AppleSpeechEngine.isAvailableOnThisOS && FileManager.default.fileExists(atPath: wavURL.path) {
            // Instant 0 MB finalization via already-installed Apple SpeechAnalyzer asset (never blocks Stop on network).
            do {
                capture.finalizingStatus = "Transcribing on-device…"
                capture.finalizingProgress = 0.25
                let appleSegments = try await AppleSpeechEngine.transcribeFile(
                    url: wavURL,
                    baseOffset: baseOffset
                )
                newPartSegments = appleSegments.map { seg in
                    let words = seg.words.map { IOSWord(w: $0.text, t: $0.start) }
                    return IOSSegment(speaker: "Me", t: seg.start, text: seg.text, words: words)
                }
                capture.finalizingProgress = 1.0
                transcribedSuccessfully = true
            } catch {
                transcriptionFailed = true
                if updateLiveUI {
                    capture.errorMessage = "Transcription error: \(error.localizedDescription)"
                }
            }
        }

        capture.finalizingStatus = "Saving recording…"
        let fm = FileManager.default
        try? fm.createDirectory(at: destDir, withIntermediateDirectories: true)

        let m4aURL = destDir.appendingPathComponent("recording.m4a")
        let journalURL = stagingDir.appendingPathComponent(".staging_journal.json")
        var journal = (try? Data(contentsOf: journalURL)).flatMap { try? JSONDecoder().decode(IOSStagingJournal.self, from: $0) }
        var audioAlreadyPublished = (journal?.audioPublished == true)
        let m4aOrStubExists = fm.fileExists(atPath: m4aURL.path)
            || fm.fileExists(atPath: destDir.appendingPathComponent(".recording.m4a.icloud").path)
        // Reconcile crash-between-replace-and-flag AND verify published audio by hydrated expected SHA-256 (never existence alone).
        var verifiedPublished = false
        if let j = journal, let expectedSHA = j.expectedAudioSHA256, m4aOrStubExists {
            if await Self.hydrateUbiquitousFile(m4aURL, requireCurrent: true),
               let currentSHA = await Task.detached(priority: .userInitiated, operation: { ModelManager.sha256Hex(of: m4aURL) }).value,
               currentSHA == expectedSHA {
                verifiedPublished = true
                if !audioAlreadyPublished {
                    audioAlreadyPublished = true
                    var updatedJ = j
                    updatedJ.audioPublished = true
                    journal = updatedJ
                    if let jd = try? JSONEncoder().encode(updatedJ) {
                        try? jd.write(to: journalURL, options: .atomic)
                    }
                }
            }
        }
        var convertedOK = verifiedPublished
        var detectedConflict = false
        if !convertedOK && !audioAlreadyPublished {
            var hydrationOK = true
            if baseOffset > 0 {
                hydrationOK = await Self.hydrateUbiquitousFile(m4aURL, requireCurrent: true)
            }
            // Verify another device hasn't mutated recording.m4a since Continue began.
            if hydrationOK, baseOffset > 0, let expectedPriorSHA = journal?.priorAudioSHA256 {
                let actualPriorSHA = await Task.detached(priority: .userInitiated, operation: { ModelManager.sha256Hex(of: m4aURL) }).value
                if actualPriorSHA != expectedPriorSHA {
                    hydrationOK = false
                    detectedConflict = true
                }
            }
            if hydrationOK {
                let isCont = baseOffset > 0
                let prependURL: URL? = isCont ? m4aURL : nil
                let expectedPriorSHA = isCont ? journal?.priorAudioSHA256 : nil
                let journalSnapshot = journal
                let res = await Task.detached(priority: .userInitiated) { () -> (ok: Bool, conflict: Bool) in
                    do {
                        var expectedSHA = ""
                        try IOSAudioRecorder.convertWavToM4A(
                            wavURL: wavURL,
                            m4aURL: m4aURL,
                            prependExisting: prependURL,
                            isContinuation: isCont,
                            expectedPriorSHA256: expectedPriorSHA
                        ) { preparedSHA in
                            guard var j = journalSnapshot else {
                                throw NSError(domain: "IOSRecorderStore", code: 500, userInfo: [
                                    NSLocalizedDescriptionKey: "Missing staging journal."
                                ])
                            }
                            expectedSHA = preparedSHA
                            j.expectedAudioSHA256 = preparedSHA
                            let jd = try JSONEncoder().encode(j)
                            try jd.write(to: journalURL, options: .atomic)
                        }
                        let publishedOK = !expectedSHA.isEmpty && ModelManager.sha256Hex(of: m4aURL) == expectedSHA
                        return (publishedOK, false)
                    } catch let err as NSError where err.code == 409 {
                        return (false, true)
                    } catch {
                        return (false, false)
                    }
                }.value
                convertedOK = res.ok
                if res.conflict { detectedConflict = true }
                if convertedOK {
                    if var j = (try? Data(contentsOf: journalURL)).flatMap({ try? JSONDecoder().decode(IOSStagingJournal.self, from: $0) }) ?? journal {
                        j.audioPublished = true
                        journal = j
                        if let jd = try? JSONEncoder().encode(j) {
                            try? jd.write(to: journalURL, options: .atomic)
                        }
                    }
                }
            }
        }
        // Require verified audio publication before writing ANY transcript, marker, or insights metadata.
        guard convertedOK && !detectedConflict else {
            // Schedule foreground orphan recovery so unresolved staging isn't stranded until app relaunch.
            needsOrphanRecovery = true
            if updateLiveUI {
                capture.errorMessage = detectedConflict
                    ? "Recording changed on another device; your new audio is preserved safely for conflict recovery."
                    : "Audio could not be finalized; raw recording retained in staging."
                lastContinuableDir = nil
                UINotificationFeedbackGenerator().notificationOccurred(.warning)
            }
            return
        }
        // Write ownership marker ONLY after verified audio publication (never before convertWavToM4A!).
        let markerURL = destDir.appendingPathComponent(".imagine-session")
        if !fm.fileExists(atPath: markerURL.path) {
            try? Data().write(to: markerURL, options: .atomic)
        }

        // Reconcile concurrent transcript edits safely without duplicating boundary segments or overwriting published edits!
        let alreadyPublishedTranscript = (journal?.transcriptPublished == true)
        var effectivePriorSegments = priorSegments
        var transcriptReconcileOK = true
        if !alreadyPublishedTranscript && baseOffset > 0, let expectedTrSHA = journal?.priorTranscriptSHA256 {
            let cutoff = max(0, baseOffset - 0.15)
            let destJSON = destDir.appendingPathComponent("transcript.json")
            let destMD = destDir.appendingPathComponent("transcript.md")
            if fm.fileExists(atPath: destJSON.path) {
                if let currentSHA = ModelManager.sha256Hex(of: destJSON) {
                    if currentSHA != expectedTrSHA {
                        if let data = try? Data(contentsOf: destJSON),
                           let latest = try? JSONDecoder().decode([IOSSegment].self, from: data) {
                            effectivePriorSegments = latest.filter { $0.t < cutoff }
                        } else {
                            transcriptReconcileOK = false
                        }
                    }
                } else {
                    transcriptReconcileOK = false
                }
            } else if fm.fileExists(atPath: destMD.path) {
                if let currentSHA = ModelManager.sha256Hex(of: destMD) {
                    if currentSHA != expectedTrSHA {
                        if let md = try? String(contentsOf: destMD, encoding: .utf8) {
                            let strict = RecordingStorage.parseMarkdownSegmentsStrict(md)
                            if !strict.hasUnparsedContent {
                                effectivePriorSegments = strict.segments.filter { $0.offsetSeconds < cutoff }.map {
                                    IOSSegment(speaker: $0.speaker, t: $0.offsetSeconds, text: $0.text, words: [])
                                }
                            } else {
                                transcriptReconcileOK = false
                            }
                        } else {
                            transcriptReconcileOK = false
                        }
                    }
                } else {
                    transcriptReconcileOK = false
                }
            }
        }
        let segments = effectivePriorSegments + newPartSegments

        let fullTranscript = segments.map(\.text).joined(separator: " ")
        var mdSavedOK = alreadyPublishedTranscript
        var jsonSavedOK = alreadyPublishedTranscript
        if !alreadyPublishedTranscript && transcriptReconcileOK && (transcribedSuccessfully || baseOffset == 0 || !fm.fileExists(atPath: destDir.appendingPathComponent("transcript.md").path)) {
            let body = segments.isEmpty
                ? ((!hadTranscriber || transcriptionFailed) ? "_Audio saved (transcription pending)._" : "_Audio saved (no speech detected)._")
                : segments.map { "[\($0.formattedTimestamp)] **\($0.speaker):** \($0.text)" }.joined(separator: "\n\n")
            do {
                try ("# Recording (\(Date.now.formatted(date: .abbreviated, time: .shortened)))\n\n" + body + "\n")
                    .write(to: destDir.appendingPathComponent("transcript.md"), atomically: true, encoding: .utf8)
                mdSavedOK = true
            } catch {
                capture.errorMessage = "Failed to save transcript: \(error.localizedDescription)"
            }
            jsonSavedOK = segments.isEmpty
            if !segments.isEmpty {
                do {
                    let data = try JSONEncoder().encode(segments)
                    try data.write(to: destDir.appendingPathComponent("transcript.json"), options: .atomic)
                    jsonSavedOK = true
                } catch {
                    jsonSavedOK = false
                }
            }
            if transcribedSuccessfully && mdSavedOK && jsonSavedOK, var updatedJ = journal {
                updatedJ.transcriptPublished = true
                journal = updatedJ
                if let jd = try? JSONEncoder().encode(updatedJ) {
                    try? jd.write(to: journalURL, options: .atomic)
                }
            }
        }
        // Only persist transcript-sourced insights into iCloud session folders (never write private Mac Mail/Notes bodies back to iCloud).
        let persistableInsights = insights.filter { $0.source.caseInsensitiveCompare("transcript") == .orderedSame }
        let insightsFileURL = destDir.appendingPathComponent("insights.json")
        if !persistableInsights.isEmpty {
            if let insData = try? JSONEncoder().encode(persistableInsights) {
                try? insData.write(to: insightsFileURL, options: .atomic)
            }
        } else if fm.fileExists(atPath: insightsFileURL.path) {
            try? Data("[]".utf8).write(to: insightsFileURL, options: .atomic)
        }

        // Persist ONLY unapplied user scratchpad mutations; once applied (or unchanged), read current destination notes for summary.
        let stagedNotes = MeetingSummaryGenerator.readUserNotes(in: stagingDir)
        let stagedHasNotes = !stagedNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let journalNotesCleared = (journal?.notesCleared == true)
        let notesAlreadyApplied = (journal?.notesApplied == true)
        let hasPendingNotesMutation = !notesAlreadyApplied && ((updateLiveUI && liveNotesDirty) || stagedHasNotes || journalNotesCleared)
        let finalNotes: String
        if !hasPendingNotesMutation {
            finalNotes = MeetingSummaryGenerator.readUserNotes(in: destDir)
        } else if updateLiveUI && liveNotesDirty {
            finalNotes = capture.liveNotes
        } else if stagedHasNotes {
            finalNotes = stagedNotes
        } else {
            finalNotes = ""
        }
        let notesTrimmed = finalNotes.trimmingCharacters(in: .whitespacesAndNewlines)
        var notesSavedOK = true
        if hasPendingNotesMutation {
            notesSavedOK = MeetingSummaryGenerator.writeUserNotes(finalNotes, in: destDir)
            if notesSavedOK {
                // Remove staged notes.md immediately upon applying so even a journal-write failure cannot replay stale notes!
                try? fm.removeItem(at: stagingDir.appendingPathComponent("notes.md"))
                if var updatedJ = journal {
                    updatedJ.notesApplied = true
                    updatedJ.notesCleared = false
                    journal = updatedJ
                    do {
                        let jd = try JSONEncoder().encode(updatedJ)
                        try jd.write(to: journalURL, options: .atomic)
                    } catch {
                        notesSavedOK = false
                    }
                }
            }
        }

        // Remove local staging folder ONLY when transcription completed cleanly AND canonical M4A + md + json + notes all succeeded.
        var allDurable = transcribedSuccessfully && !transcriptionFailed && convertedOK && mdSavedOK && jsonSavedOK && notesSavedOK
        if allDurable {
            do {
                try fm.removeItem(at: stagingDir)
            } catch {
                allDurable = false
                needsOrphanRecovery = true
            }
        } else {
            // Schedule automatic retry on next foreground activation so staging is never stranded until relaunch.
            needsOrphanRecovery = true
        }

        if updateLiveUI {
            // Update the on-screen transcript box with the full finalized transcript so it's never stale!
            capture.liveText = fullTranscript
            lastContinuableDir = allDurable ? destDir : nil
            UINotificationFeedbackGenerator().notificationOccurred(allDurable ? .success : .warning)
        }
        await reloadLibrary(force: true)
        if !fullTranscript.isEmpty || !notesTrimmed.isEmpty {
            let dirForTitle = destDir
            let dirKey = Self.canonicalDir(destDir)
            let textForTitle = fullTranscript
            let notesForSummary = finalNotes
            let taskToken = UUID()
            postFinalizeTasks[dirKey]?.task.cancel()
            let task = Task.detached(priority: .utility) { [weak self] in
                defer {
                    Task { @MainActor [weak self] in
                        if let self, self.postFinalizeTasks[dirKey]?.token == taskToken {
                            self.postFinalizeTasks.removeValue(forKey: dirKey)
                        }
                    }
                }
                guard !Task.isCancelled, FileManager.default.fileExists(atPath: dirForTitle.path) else { return }
                if !textForTitle.isEmpty,
                   let newTitle = await RecordingTitleGenerator.generateAndSave(transcript: textForTitle, in: dirForTitle) {
                    guard !Task.isCancelled, FileManager.default.fileExists(atPath: dirForTitle.path) else { return }
                    await self?.applyTitle(newTitle, forDirectory: dirForTitle)
                }
                guard !Task.isCancelled, FileManager.default.fileExists(atPath: dirForTitle.path) else { return }
                _ = await MeetingSummaryGenerator.generateAndSave(
                    transcript: textForTitle,
                    userNotes: notesForSummary,
                    in: dirForTitle,
                    force: true
                )
            }
            postFinalizeTasks[dirKey] = (taskToken, task)
        }
    }

    private struct IOSStagingJournal: Codable, Sendable {
        let destPath: String
        let baseOffset: Double
        let priorAudioSHA256: String?
        var priorTranscriptSHA256: String? = nil
        var priorSegmentCount: Int? = nil
        var expectedAudioSHA256: String?
        let priorSegments: [IOSSegment]
        let priorInsights: [IOSCallInsight]
        var audioPublished: Bool
        var transcriptPublished: Bool? = nil
        var notesCleared: Bool? = nil
        var notesApplied: Bool? = nil
    }

    private nonisolated static func isConfirmedMissing(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain && (ns.code == NSFileReadNoSuchFileError || ns.code == NSFileNoSuchFileError) {
            return true
        }
        if ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOENT) {
            return true
        }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? Error {
            return isConfirmedMissing(underlying)
        }
        return false
    }

    private enum ReachabilityState { case present, missing, accessError }

    private nonisolated static func reachability(of url: URL) -> ReachabilityState {
        do {
            _ = try url.checkResourceIsReachable()
            return .present
        } catch {
            return isConfirmedMissing(error) ? .missing : .accessError
        }
    }

    private static func hasPendingStaging(for destDir: URL) -> Bool {
        let targetPath = destDir.resolvingSymlinksInPath().standardizedFileURL.path
        let fm = FileManager.default
        let dirs: [URL]
        do {
            dirs = try fm.contentsOfDirectory(at: Self.stagingRoot, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        } catch {
            // Fail closed: if staging cannot be enumerated (non-ENOENT), block Continue until access succeeds.
            return !isConfirmedMissing(error)
        }
        for dir in dirs {
            let wav = dir.appendingPathComponent("me.wav")
            if reachability(of: wav) == .missing { continue }
            // Only ignore confirmed 0-frame captures; keep temporarily unreadable WAVs reserved for retry.
            if let af = try? AVAudioFile(forReading: wav), af.length == 0 { continue }
            let jURL = dir.appendingPathComponent(".staging_journal.json")
            switch reachability(of: jURL) {
            case .accessError:
                return true // Fail closed on unreadable journal
            case .present:
                guard let data = try? Data(contentsOf: jURL),
                      let j = try? JSONDecoder().decode(IOSStagingJournal.self, from: data) else {
                    return true // Fail closed on unreadable/corrupt journal
                }
                if URL(fileURLWithPath: j.destPath).resolvingSymlinksInPath().standardizedFileURL.path == targetPath {
                    return true
                }
            case .missing:
                let legacyURL = dir.appendingPathComponent(".dest_path")
                switch reachability(of: legacyURL) {
                case .accessError:
                    return true
                case .present:
                    guard let raw = try? String(contentsOf: legacyURL, encoding: .utf8) else {
                        return true // Fail closed if .dest_path exists but cannot be read
                    }
                    let p = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !p.isEmpty,
                       URL(fileURLWithPath: p).resolvingSymlinksInPath().standardizedFileURL.path == targetPath {
                        return true
                    }
                case .missing:
                    break
                }
            }
        }
        return false
    }

    private nonisolated static func removePublishedStagingForDeletedDestination(_ deletedDir: URL) {
        let deletedPath = deletedDir.resolvingSymlinksInPath().standardizedFileURL.path
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(at: Self.stagingRoot, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return }
        for dir in dirs {
            let jURL = dir.appendingPathComponent(".staging_journal.json")
            if let data = try? Data(contentsOf: jURL),
               let j = try? JSONDecoder().decode(IOSStagingJournal.self, from: data) {
                let destPath = URL(fileURLWithPath: j.destPath).resolvingSymlinksInPath().standardizedFileURL.path
                // Only remove staging whose audio was ALREADY published; never delete unpublished continuation WAVs!
                if destPath == deletedPath && j.audioPublished {
                    try? fm.removeItem(at: dir)
                }
            } else if fm.fileExists(atPath: dir.appendingPathComponent(".audio_published").path),
                      let legacyPath = (try? String(contentsOf: dir.appendingPathComponent(".dest_path"), encoding: .utf8))?
                        .trimmingCharacters(in: .whitespacesAndNewlines),
                      !legacyPath.isEmpty {
                let destPath = URL(fileURLWithPath: legacyPath).resolvingSymlinksInPath().standardizedFileURL.path
                if destPath == deletedPath {
                    try? fm.removeItem(at: dir)
                }
            }
        }
    }

    private func recoverOrphanedSessions() async {
        // Never race active recording startup, capture, or finalization; defer until idle.
        guard !capture.isStarting, !capture.isRecording, !capture.isFinalizing, !isRecoveringOrphans else {
            needsOrphanRecovery = true
            return
        }
        let fm = FileManager.default
        let staging = Self.stagingRoot
        let dirs: [URL]
        do {
            dirs = try fm.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        } catch {
            if !Self.isConfirmedMissing(error) { needsOrphanRecovery = true }
            return
        }
        guard !dirs.isEmpty else { return }
        let root = resolvediCloudRoot ?? Self.resolveRoot().0
        isRecoveringOrphans = true
        capture.isFinalizing = true
        var hadUnresolvedItems = false
        defer {
            isRecoveringOrphans = false
            capture.isFinalizing = false
            recoveryDestDir = nil
            if hadUnresolvedItems {
                needsOrphanRecovery = true
            }
            if !capture.isRecording, let pendingFolder = self.pendingCohereFolder {
                self.pendingCohereFolder = nil
                Task { await self.validateAndPromoteCohere(folder: pendingFolder) }
            }
        }
        for dir in dirs {
            // Never touch a staging folder belonging to a recording that just started.
            if let activeStg = activeStagingDir, Self.canonicalDir(activeStg) == Self.canonicalDir(dir) {
                hadUnresolvedItems = true
                continue
            }
            let wav = dir.appendingPathComponent("me.wav")
            do {
                _ = try wav.checkResourceIsReachable()
            } catch {
                // Only delete staging if WAV is confirmed absent (ENOENT); preserve & retry on access errors!
                if Self.isConfirmedMissing(error) {
                    try? fm.removeItem(at: dir)
                } else {
                    hadUnresolvedItems = true
                }
                continue
            }
            do {
                let af = try AVAudioFile(forReading: wav)
                if af.length == 0 {
                    // Remove only confirmed 0-frame captures so they never permanently block Continue.
                    try? fm.removeItem(at: dir)
                    continue
                }
            } catch {
                // Temporarily unreadable WAV: preserve staging and re-arm recovery for next foreground!
                hadUnresolvedItems = true
                continue
            }
            let journalURL = dir.appendingPathComponent(".staging_journal.json")
            switch Self.reachability(of: journalURL) {
            case .accessError:
                // Journal exists or is inaccessible — defer & re-arm recovery!
                hadUnresolvedItems = true
                continue
            case .present:
                guard let jData = try? Data(contentsOf: journalURL) else {
                    // Temporarily unreadable journal — defer & re-arm recovery.
                    hadUnresolvedItems = true
                    continue
                }
                guard let journal = try? JSONDecoder().decode(IOSStagingJournal.self, from: jData) else {
                    // Persistently corrupt JSON journal — quarantine it so standalone recovery runs on next pass
                    // instead of deadlocking Continue for every unrelated recording forever.
                    let corruptURL = dir.appendingPathComponent(".staging_journal.corrupt")
                    try? fm.removeItem(at: corruptURL)
                    try? fm.moveItem(at: journalURL, to: corruptURL)
                    hadUnresolvedItems = true
                    continue
                }
                let dest = URL(fileURLWithPath: journal.destPath, isDirectory: true)
                let destReach = Self.reachability(of: dest)
                if destReach == .accessError { hadUnresolvedItems = true; continue }
                // If audio was already published and the destination folder is CONFIRMED missing, clean up without resurrecting.
                if journal.audioPublished && destReach == .missing {
                    try? fm.removeItem(at: dir)
                    continue
                }
                // Check if another device (e.g. Mac) concurrently modified or deleted recording.m4a while this iOS recording was staged.
                let destM4A = dest.appendingPathComponent("recording.m4a")
                let destM4AStub = dest.appendingPathComponent(".recording.m4a.icloud")
                let m4aReach = Self.reachability(of: destM4A)
                let stubReach = Self.reachability(of: destM4AStub)
                if m4aReach == .accessError || stubReach == .accessError { hadUnresolvedItems = true; continue }
                let destHasAudioOrStub = (m4aReach == .present || stubReach == .present)
                let needsConflictRedirect: Bool
                if destHasAudioOrStub {
                    guard await Self.hydrateUbiquitousFile(destM4A, requireCurrent: true) else {
                        hadUnresolvedItems = true
                        continue // Defer recovery until iCloud sync settles
                    }
                    guard let currentSHA = await Task.detached(priority: .utility, operation: { ModelManager.sha256Hex(of: destM4A) }).value else {
                        hadUnresolvedItems = true
                        continue // Defer recovery if destination audio cannot be hashed cleanly
                    }
                    // Prior-SHA match is only valid while audio has NOT yet been published; a published journal whose
                    // destination reverted to priorSHA must be treated as a conflict.
                    let matchesPrior = (!journal.audioPublished && journal.baseOffset > 0 && currentSHA == journal.priorAudioSHA256)
                    let matchesExpected = (currentSHA == journal.expectedAudioSHA256)
                    needsConflictRedirect = (!matchesPrior && !matchesExpected)
                } else {
                    // Redirect to a standalone recovery folder if:
                    // - unpublished continuation whose original audio was confirmed deleted, OR
                    // - published journal whose destination folder survived but recording.m4a is confirmed missing, OR
                    // - unpublished zero-offset journal whose destination already contains synced metadata/files.
                    var destHasMetadata = false
                    if !journal.audioPublished && journal.baseOffset == 0 && destReach == .present {
                        guard let existingItems = try? fm.contentsOfDirectory(at: dest, includingPropertiesForKeys: nil) else {
                            hadUnresolvedItems = true
                            continue // Defer if destination directory cannot be inspected
                        }
                        destHasMetadata = !existingItems.isEmpty
                    }
                    needsConflictRedirect = (!journal.audioPublished && journal.baseOffset > 0) || journal.audioPublished || destHasMetadata
                }
                if needsConflictRedirect {
                    let conflictDest = root.appendingPathComponent("\(dir.lastPathComponent)_conflict_\(UUID().uuidString.prefix(4).lowercased())", isDirectory: true)
                    let freshJournal = IOSStagingJournal(
                        destPath: conflictDest.path,
                        baseOffset: 0,
                        priorAudioSHA256: nil,
                        expectedAudioSHA256: nil,
                        priorSegments: [],
                        priorInsights: [],
                        audioPublished: false
                    )
                    guard let fd = try? JSONEncoder().encode(freshJournal),
                          (try? fd.write(to: journalURL, options: .atomic)) != nil else {
                        hadUnresolvedItems = true
                        continue
                    }
                    try? fm.removeItem(at: dir.appendingPathComponent(".audio_published"))
                    recoveryDestDir = conflictDest
                    await finalizeSession(stagingDir: dir, destDir: conflictDest, insights: [], updateLiveUI: false)
                    if fm.fileExists(atPath: dir.path) { hadUnresolvedItems = true }
                    continue
                }
                recoveryDestDir = dest
                await finalizeSession(
                    stagingDir: dir,
                    destDir: dest,
                    insights: journal.priorInsights,
                    updateLiveUI: false,
                    baseOffset: journal.baseOffset,
                    priorSegments: journal.priorSegments
                )
                if fm.fileExists(atPath: dir.path) { hadUnresolvedItems = true }
            case .missing:
                // Confirmed missing journal -> legacy staging directory migration.
                let legacyDestURL = dir.appendingPathComponent(".dest_path")
                let dest: URL
                switch Self.reachability(of: legacyDestURL) {
                case .accessError:
                    hadUnresolvedItems = true
                    continue
                case .present:
                    guard let raw = try? String(contentsOf: legacyDestURL, encoding: .utf8) else {
                        hadUnresolvedItems = true
                        continue // Present but unreadable .dest_path — defer rather than guessing destination
                    }
                    let legacyDestPath = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    dest = !legacyDestPath.isEmpty
                        ? URL(fileURLWithPath: legacyDestPath, isDirectory: true)
                        : root.appendingPathComponent(dir.lastPathComponent, isDirectory: true)
                case .missing:
                    dest = root.appendingPathComponent(dir.lastPathComponent, isDirectory: true)
                }
                let legacyFlag = dir.appendingPathComponent(".audio_published")
                let flagReach = Self.reachability(of: legacyFlag)
                let destReach = Self.reachability(of: dest)
                if flagReach == .accessError || destReach == .accessError { hadUnresolvedItems = true; continue }
                // Never resurrect a legacy recording that was already published and confirmed deleted by the user.
                if flagReach == .present && destReach == .missing {
                    try? fm.removeItem(at: dir)
                    continue
                }
                var destHasExistingFiles = false
                if destReach == .present {
                    guard let existingItems = try? fm.contentsOfDirectory(at: dest, includingPropertiesForKeys: nil) else {
                        hadUnresolvedItems = true
                        continue // Defer if destination directory cannot be inspected
                    }
                    destHasExistingFiles = !existingItems.isEmpty
                }
                let finalDest = destHasExistingFiles
                    ? root.appendingPathComponent("\(dir.lastPathComponent)_recovered_\(UUID().uuidString.prefix(4).lowercased())", isDirectory: true)
                    : dest
                // Mandatory fresh journal for the recovered destination so retries and deletions stay idempotent.
                let migratedJournal = IOSStagingJournal(
                    destPath: finalDest.path,
                    baseOffset: 0,
                    priorAudioSHA256: nil,
                    expectedAudioSHA256: nil,
                    priorSegments: [],
                    priorInsights: [],
                    audioPublished: false
                )
                guard let md = try? JSONEncoder().encode(migratedJournal),
                      (try? md.write(to: journalURL, options: .atomic)) != nil else {
                    hadUnresolvedItems = true
                    continue
                }
                try? fm.removeItem(at: legacyFlag)
                recoveryDestDir = finalDest
                await finalizeSession(stagingDir: dir, destDir: finalDest, insights: [], updateLiveUI: false)
                if fm.fileExists(atPath: dir.path) { hadUnresolvedItems = true }
            }
        }
    }

    private func stopRecording() {
        guard capture.isRecording, let stagingDir = activeStagingDir, let destDir = activeDestDir else { return }
        // Acquire background assertion synchronously BEFORE stopping the microphone so locking immediately never suspends mid-save.
        var stopBgID: UIBackgroundTaskIdentifier = .invalid
        stopBgID = UIApplication.shared.beginBackgroundTask(withName: "StopAndFinalizeRecording") {
            let id = stopBgID
            stopBgID = .invalid
            if id != .invalid { UIApplication.shared.endBackgroundTask(id) }
        }
        UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
        capture.isRecording = false
        capture.isInterrupted = false
        capture.isFinalizing = true
        capture.finalizingProgress = 0
        capture.finalizingStatus = "Transcribing on-device…"
        timerTask?.cancel(); timerTask = nil
        liveTranscribeGen &+= 1
        let pendingLive = liveTranscribeTask
        pendingLive?.cancel(); liveTranscribeTask = nil
        liveInsightsTask?.cancel(); liveInsightsTask = nil
        capture.levels = Array(repeating: 0.08, count: 32)
        let savedInsights = capture.liveInsights
        let baseOffset = continuingBaseOffset
        let priorSegs = continuingPriorSegments

        Task {
            defer {
                capture.isFinalizing = false
                capture.finalizingProgress = 0
                activeSessionID = nil
                activeStagingDir = nil
                activeDestDir = nil
                continuingBaseOffset = 0
                continuingPriorSegments = []
                continuingPriorText = ""
                liveNotesDirty = false
                let id = stopBgID
                stopBgID = .invalid
                if id != .invalid { UIApplication.shared.endBackgroundTask(id) }
                if let pendingFolder = self.pendingCohereFolder {
                    self.pendingCohereFolder = nil
                    Task { await self.validateAndPromoteCohere(folder: pendingFolder) }
                }
                if needsOrphanRecovery {
                    needsOrphanRecovery = false
                    Task { await self.recoverOrphanedSessions() }
                }
            }
            // Stop the microphone immediately BEFORE awaiting any in-flight live Metal decode.
            await recorder.stop()
            await pendingLive?.value
            await finalizeSession(
                stagingDir: stagingDir,
                destDir: destDir,
                insights: savedInsights,
                updateLiveUI: true,
                baseOffset: baseOffset,
                priorSegments: priorSegs,
                ownsBackgroundTask: false
            )
        }
    }

    @discardableResult
    func delete(_ targets: [IOSRecording], notifySuccessOnComplete: Bool = false) -> Set<String> {
        // Protect both active capture and orphan-recovery destinations from deletion.
        var protectedDirs: Set<URL> = []
        if let d = activeDestDir { protectedDirs.insert(Self.canonicalDir(d)) }
        if let d = recoveryDestDir { protectedDirs.insert(Self.canonicalDir(d)) }
        let allowed = targets.filter { rec in
            !protectedDirs.contains(Self.canonicalDir(rec.directory))
        }
        guard !allowed.isEmpty else { return [] }
        libraryMutationGen &+= 1
        let ids = Set(allowed.map(\.id))
        let deletedDirs = Set(allowed.filter(\.isSessionFolder).map { Self.canonicalDir($0.directory) })
        for dir in deletedDirs {
            postFinalizeTasks[dir]?.task.cancel()
            postFinalizeTasks.removeValue(forKey: dir)
            deletingDirs.insert(dir)
        }
        deletingIDs.formUnion(ids)
        if let lastDir = lastContinuableDir, deletedDirs.contains(Self.canonicalDir(lastDir)) {
            lastContinuableDir = nil
            if !capture.isRecording && !capture.isFinalizing {
                capture.liveText = ""
                capture.liveNotes = ""
                capture.liveInsights = []
                capture.elapsed = 0
            }
        }
        if let scopedID = activeScopedRecordingID, ids.contains(scopedID) {
            activeScopedRecordingID = nil
            activeScopedRecordingTitle = nil
        }
        for i in chatThreads.indices {
            if let sid = chatThreads[i].scopedRecordingID, ids.contains(sid) {
                chatThreads[i].scopedRecordingID = nil
                chatThreads[i].scopedRecordingTitle = nil
            }
        }
        recordings.removeAll { ids.contains($0.id) }
        syncDerivedLibraryState()
        let approvedRoots = Self.approvedRecordingRoots(cachedCloud: resolvediCloudRoot)
        Task.detached(priority: .utility) { [weak self, textIndex] in
            let fm = FileManager.default
            await textIndex.remove(ids)
            var firstError: Error?
            for rec in allowed {
                let resolvedDir = Self.canonicalDir(rec.directory)
                let isVerifiedSession = rec.isSessionFolder && Self.isVerifiedOwnedSessionDir(resolvedDir, approvedRoots: approvedRoots, fm: fm)
                do {
                    let targetToRemove: URL
                    if rec.isSessionFolder {
                        guard isVerifiedSession else {
                            // Never downgrade an unverified session-folder delete to partial transcript-only deletion.
                            throw NSError(domain: "IOSRecorderStore", code: 403, userInfo: [
                                NSLocalizedDescriptionKey: "Refused to delete unverified session folder: \(resolvedDir.lastPathComponent)"
                            ])
                        }
                        targetToRemove = resolvedDir
                    } else if fm.fileExists(atPath: rec.fileURL.path) {
                        targetToRemove = rec.fileURL
                    } else {
                        targetToRemove = rec.fileURL.deletingLastPathComponent()
                            .appendingPathComponent(".\(rec.fileURL.lastPathComponent).icloud")
                    }
                    try fm.removeItem(at: targetToRemove)
                    await InsightsEngine.shared.removeTranscript(rawKey: rec.id)
                    if isVerifiedSession {
                        Self.removePublishedStagingForDeletedDestination(resolvedDir)
                    }
                } catch {
                    if !Self.isConfirmedMissing(error) && firstError == nil {
                        firstError = error
                    }
                }
            }
            let capturedError = firstError
            await MainActor.run { [weak self] in
                guard let self else { return }
                // Bump mutation generation again before clearing deletion guards so any concurrent disk scan is invalidated.
                self.libraryMutationGen &+= 1
                self.deletingIDs.subtract(ids)
                self.deletingDirs.subtract(deletedDirs)
                if let err = capturedError {
                    self.capture.errorMessage = "Couldn't delete recording: \(err.localizedDescription)"
                    UINotificationFeedbackGenerator().notificationOccurred(.error)
                    Task { await self.reloadLibrary(force: true) }
                } else if notifySuccessOnComplete {
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                }
            }
        }
        return ids
    }

    var availableTags: [(name: String, count: Int)] {
        var counts: [String: (display: String, count: Int)] = [:]
        for rec in recordings {
            guard let t = rec.tag?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { continue }
            let key = t.lowercased()
            if let existing = counts[key] {
                counts[key] = (existing.display, existing.count + 1)
            } else {
                counts[key] = (t, 1)
            }
        }
        return counts.values
            .map { (name: $0.display, count: $0.count) }
            .sorted { lhs, rhs in
                if lhs.count != rhs.count { return lhs.count > rhs.count }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
    }

    func setTag(_ rawTag: String?, for rec: IOSRecording) {
        let cleaned = rawTag?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized: String?
        if let c = cleaned, !c.isEmpty {
            let clipped = String(c.prefix(32))
            normalized = availableTags.first(where: { $0.name.caseInsensitiveCompare(clipped) == .orderedSame })?.name ?? clipped
        } else {
            normalized = nil
        }
        let finalTag = normalized

        if let idx = recordings.firstIndex(where: { $0.id == rec.id }) {
            recordings[idx].tag = finalTag
        }
        libraryMutationGen &+= 1
        syncDerivedLibraryState()

        let tagURL = rec.tagURL
        Task.detached(priority: .utility) {
            if let t = finalTag {
                try? t.write(to: tagURL, atomically: true, encoding: .utf8)
            } else {
                try? FileManager.default.removeItem(at: tagURL)
            }
        }
    }

    func deleteTagEverywhere(_ tagName: String) {
        var urlsToRemove: [URL] = []
        for idx in recordings.indices {
            if recordings[idx].tag?.caseInsensitiveCompare(tagName) == .orderedSame {
                recordings[idx].tag = nil
                urlsToRemove.append(recordings[idx].tagURL)
            }
        }
        libraryMutationGen &+= 1
        syncDerivedLibraryState()

        let targets = urlsToRemove
        Task.detached(priority: .utility) {
            let fm = FileManager.default
            for u in targets {
                try? fm.removeItem(at: u)
            }
        }
    }

    func searchLibrary(_ query: String, tag: String? = nil) async -> [IOSRecordingSection] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let tagFilter = tag?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasTag = !(tagFilter ?? "").isEmpty
        guard !q.isEmpty || hasTag else { return sections }
        let base: [IOSRecording]
        if let tf = tagFilter, !tf.isEmpty {
            base = recordings.filter { $0.tag?.caseInsensitiveCompare(tf) == .orderedSame }
        } else {
            base = recordings
        }
        if q.isEmpty { return Self.group(base) }
        let matched = await textIndex.filter(base, query: q)
        return Self.group(matched)
    }

    nonisolated static func hydrateUbiquitousFile(_ url: URL, requireCurrent: Bool = false) async -> Bool {
        let path = url.path
        let stubPath = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).icloud").path
        return await Task.detached(priority: .userInitiated) { () -> Bool in
            let fm = FileManager.default
            var needsWait = false
            if fm.fileExists(atPath: stubPath) {
                try? fm.startDownloadingUbiquitousItem(at: URL(fileURLWithPath: stubPath))
                needsWait = true
            } else {
                if !fm.fileExists(atPath: path) {
                    return false
                }
                var fresh = URL(fileURLWithPath: path)
                fresh.removeAllCachedResourceValues()
                guard let rv = try? fresh.resourceValues(forKeys: [
                    .isUbiquitousItemKey,
                    .ubiquitousItemDownloadingStatusKey,
                    .ubiquitousItemIsUploadedKey,
                    .ubiquitousItemIsUploadingKey,
                    .fileSizeKey
                ]), let isUbiq = rv.isUbiquitousItem else {
                    return false // Fail closed on unknown or unreadable cloud metadata
                }
                if isUbiq {
                    let status = rv.ubiquitousItemDownloadingStatus
                    let size = rv.fileSize ?? 0
                    // A freshly written local file in iCloud Drive that hasn't finished uploading yet
                    // often reports downloadingStatus == nil; it is already the newest local copy on this device.
                    let isFreshLocalUpload = (status == nil) && size > 0
                        && (rv.ubiquitousItemIsUploaded == false || rv.ubiquitousItemIsUploading == true)
                    let needsDownload: Bool
                    if isFreshLocalUpload {
                        needsDownload = false
                    } else if requireCurrent {
                        needsDownload = (status != .current)
                    } else {
                        needsDownload = (status == .notDownloaded) || (status == nil && size == 0)
                    }
                    if needsDownload {
                        try? fm.startDownloadingUbiquitousItem(at: fresh)
                        needsWait = true
                    }
                }
            }
            if !needsWait { return true }
            for _ in 0..<180 {
                if Task.isCancelled { return false }
                if !fm.fileExists(atPath: stubPath), fm.fileExists(atPath: path) {
                    // Always construct a fresh URL and clear cached resource values so iOS doesn't return stale .notDownloaded.
                    var fresh = URL(fileURLWithPath: path)
                    fresh.removeAllCachedResourceValues()
                    if let vals = try? fresh.resourceValues(forKeys: [
                        .isUbiquitousItemKey,
                        .ubiquitousItemDownloadingStatusKey,
                        .ubiquitousItemIsUploadedKey,
                        .ubiquitousItemIsUploadingKey,
                        .fileSizeKey
                    ]), let isUbiq = vals.isUbiquitousItem {
                        let status = vals.ubiquitousItemDownloadingStatus
                        let size = vals.fileSize ?? 0
                        let isFreshLocalUpload = (status == nil) && size > 0
                            && (vals.ubiquitousItemIsUploaded == false || vals.ubiquitousItemIsUploading == true)
                        let statusOK: Bool
                        if isUbiq {
                            if isFreshLocalUpload {
                                statusOK = true
                            } else {
                                statusOK = requireCurrent
                                    ? (status == .current)
                                    : (status == .current || status == .downloaded)
                            }
                        } else {
                            statusOK = true
                        }
                        if statusOK && size > 0 {
                            return true
                        }
                    }
                }
                try? await Task.sleep(for: .milliseconds(300))
            }
            return false
        }.value
    }

    func loadDetail(for rec: IOSRecording) async -> (text: String, segments: [IOSSegment]) {
        let cached = await textIndex.text(for: rec.id)
        if cached.isEmpty {
            _ = await Self.hydrateUbiquitousFile(rec.fileURL)
        }
        let jsonURL = rec.directory.appendingPathComponent("transcript.json")
        if rec.isSessionFolder {
            _ = await Self.hydrateUbiquitousFile(jsonURL)
        }
        return await Task.detached(priority: .userInitiated) {
            let text = cached.isEmpty ? ((try? String(contentsOf: rec.fileURL, encoding: .utf8)) ?? "") : cached
            var segs: [IOSSegment] = []
            if rec.isSessionFolder,
               let d = try? Data(contentsOf: jsonURL),
               let decoded = try? JSONDecoder().decode([IOSSegment].self, from: d) {
                segs = decoded
            }
            return (text, segs)
        }.value
    }

    nonisolated static func group(_ items: [IOSRecording]) -> [IOSRecordingSection] {
        let cal = Calendar.current
        let weekAgo = Date.now.addingTimeInterval(-86_400 * 7)
        var today: [IOSRecording] = [], yesterday: [IOSRecording] = [], week: [IOSRecording] = [], earlier: [IOSRecording] = []
        for r in items {
            if cal.isDateInToday(r.date) { today.append(r) }
            else if cal.isDateInYesterday(r.date) { yesterday.append(r) }
            else if r.date >= weekAgo { week.append(r) }
            else { earlier.append(r) }
        }
        return [("Today", today), ("Yesterday", yesterday), ("This Week", week), ("Earlier", earlier)]
            .compactMap { $0.1.isEmpty ? nil : IOSRecordingSection(title: $0.0, items: $0.1) }
    }

    nonisolated private static func scanDisk(cachedCloud: URL?) -> (root: URL, isCloud: Bool, items: [IOSRecording], texts: [String: String], pending: Int) {
        let fm = FileManager.default
        let resolved = cachedCloud.map { ($0, true) } ?? resolveRoot()
        let root = resolved.0
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        var roots: [URL] = [root]
        let localFallback = fm.urls(for: .documentDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Recordings", isDirectory: true)
        if localFallback.standardizedFileURL != root.standardizedFileURL,
           fm.fileExists(atPath: localFallback.path) {
            roots.append(localFallback)
        }
        let fmt1 = DateFormatter(); fmt1.locale = Locale(identifier: "en_US_POSIX"); fmt1.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let fmt2 = DateFormatter(); fmt2.locale = Locale(identifier: "en_US_POSIX"); fmt2.dateFormat = "yyyy-MM-dd_HH-mm"

        var items: [IOSRecording] = []
        var texts: [String: String] = [:]
        var seenKeys: Set<String> = []
        var pending = 0

        for scanRoot in roots {
            guard let en = fm.enumerator(at: scanRoot, includingPropertiesForKeys: [.contentModificationDateKey, .ubiquitousItemDownloadingStatusKey]) else {
                continue
            }
            for case let url as URL in en {
            let name = url.lastPathComponent
            if url.path.contains("/_raw/") { continue }
            if name.hasSuffix(".icloud") {
                if name.hasSuffix(".md.icloud") {
                    var logical = name.hasPrefix(".") ? String(name.dropFirst()) : name
                    logical = String(logical.dropLast(".icloud".count))
                    let lowerLogical = logical.lowercased()
                    if lowerLogical == "summary.md" || lowerLogical == "notes.md" { continue }
                    pending += 1
                    try? fm.startDownloadingUbiquitousItem(at: url)
                    let dir = url.deletingLastPathComponent()
                    let logicalURL = dir.appendingPathComponent(logical)
                    let isTr = logical == "transcript.md" && dir.standardizedFileURL != scanRoot.standardizedFileURL
                    let key = isTr ? dir.lastPathComponent : logicalURL.deletingPathExtension().lastPathComponent
                    guard seenKeys.insert(key).inserted else { continue }
                    let dt = (key.count >= 19 ? fmt1.date(from: String(key.prefix(19))) : nil)
                        ?? (key.count >= 16 ? fmt2.date(from: String(key.prefix(16))) : nil) ?? .distantPast
                    let clean = key.count > 17 ? String(key.dropFirst(17)).replacingOccurrences(of: "-", with: " ").capitalized : "Recording"
                    let hasVid = isTr && (
                        fm.fileExists(atPath: dir.appendingPathComponent("recording.mov").path)
                        || fm.fileExists(atPath: dir.appendingPathComponent(".recording.mov.icloud").path)
                        || fm.fileExists(atPath: dir.appendingPathComponent("video_segments.json").path)
                        || fm.fileExists(atPath: dir.appendingPathComponent(".video_segments.json.icloud").path)
                    )
                    items.append(IOSRecording(id: logicalURL.path, fileURL: logicalURL, directory: dir, isSessionFolder: isTr, date: dt, title: clean, preview: "Syncing from iCloud…", hasAudio: isTr, hasVideo: hasVid, wordCount: 0, isCloudPlaceholder: true))
                }
                continue
            }
            guard url.pathExtension == "md" else { continue }
            let lowerName = name.lowercased()
            if lowerName == "summary.md" || lowerName == "notes.md" { continue }
            if (try? url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]).ubiquitousItemDownloadingStatus) == .notDownloaded {
                pending += 1
                try? fm.startDownloadingUbiquitousItem(at: url)
                continue
            }
            guard let raw = try? String(contentsOf: url, encoding: .utf8), raw.count >= 20 else { continue }

            let dir = url.deletingLastPathComponent()
            let isTr = name == "transcript.md" && dir.standardizedFileURL != scanRoot.standardizedFileURL
            let key = isTr ? dir.lastPathComponent : url.deletingPathExtension().lastPathComponent
            guard seenKeys.insert(key).inserted else { continue }
            let fallback = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .now
            let dt = (key.count >= 19 ? fmt1.date(from: String(key.prefix(19))) : nil)
                ?? (key.count >= 16 ? fmt2.date(from: String(key.prefix(16))) : nil) ?? fallback

            let lines = raw.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            let heading = (lines.first?.hasPrefix("#") == true) ? String(lines[0].drop(while: { $0 == "#" || $0 == " " })) : ""
            let useHeading = !heading.isEmpty && !heading.hasPrefix("Recording (") && !heading.hasPrefix("Recording —")
            let savedTitle = isTr ? RecordingTitleGenerator.readTitle(in: dir) : nil
            let title = savedTitle ?? (useHeading ? String(heading.prefix(80)) : dt.formatted(date: .abbreviated, time: .shortened))
            let bodyLine = lines.dropFirst().first(where: { !$0.hasPrefix("#") && !$0.hasPrefix("---") }) ?? ""
            let preview = String(bodyLine.replacingOccurrences(of: "**", with: "").prefix(110))
            let hasAudio = isTr && (fm.fileExists(atPath: dir.appendingPathComponent("recording.m4a").path) || fm.fileExists(atPath: dir.appendingPathComponent(".recording.m4a.icloud").path))
            let hasVideo = isTr && (
                fm.fileExists(atPath: dir.appendingPathComponent("recording.mov").path)
                || fm.fileExists(atPath: dir.appendingPathComponent(".recording.mov.icloud").path)
                || fm.fileExists(atPath: dir.appendingPathComponent("video_segments.json").path)
                || fm.fileExists(atPath: dir.appendingPathComponent(".video_segments.json.icloud").path)
            )
            var tagValue: String? = nil
            if isTr {
                let tagURL = dir.appendingPathComponent("tag.txt")
                let tagStub = dir.appendingPathComponent(".tag.txt.icloud")
                if fm.fileExists(atPath: tagStub.path) {
                    try? fm.startDownloadingUbiquitousItem(at: tagStub)
                } else if let rawTag = try? String(contentsOf: tagURL, encoding: .utf8) {
                    let trimmed = rawTag.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { tagValue = String(trimmed.prefix(32)) }
                }
            }

            texts[url.path] = raw
            items.append(IOSRecording(
                id: url.path, fileURL: url, directory: dir, isSessionFolder: isTr,
                date: dt, title: title, preview: preview, hasAudio: hasAudio, hasVideo: hasVideo,
                wordCount: raw.split(whereSeparator: \.isWhitespace).count, isCloudPlaceholder: false,
                tag: tagValue
            ))
            }
        }
        items.sort { $0.date > $1.date }
        return (root, resolved.1, items, texts, pending)
    }

    nonisolated private static func buildSuggestions(from items: [IOSRecording]) -> [(icon: String, title: String, subtitle: String, prompt: String)] {
        var out: [(String, String, String, String)] = [
            ("checklist", "Action items", "From this week", "What action items came up this week?"),
        ]
        let named = items.filter { !$0.isCloudPlaceholder && $0.title.count >= 6 && $0.title != $0.dateLabel && !$0.title.hasPrefix("Recording") }
        var used: Set<String> = []
        for rec in named {
            let words = rec.title.split(whereSeparator: \.isWhitespace).map(String.init)
            let short = words.prefix(3).joined(separator: " ")
            let label = short.count > 22 ? String(short.prefix(21)) + "…" : short
            guard !label.isEmpty, used.insert(label.lowercased()).inserted else { continue }
            if out.count == 1 {
                out.append(("sparkles", label, "Summarize meeting", "Summarize my meeting about \(rec.title)"))
            } else if out.count == 2 {
                out.append(("arrow.turn.down.right", label, "Key follow-ups", "What were the key decisions and follow-ups from \(rec.title)?"))
                break
            }
        }
        if out.count < 2 { out.append(("sparkles", "Last meeting", "Quick summary", "Summarize my most recent meeting")) }
        if out.count < 3 { out.append(("person.2", "Recent calls", "Key takeaways", "Key takeaways from recent calls")) }
        out.append(("clock", "Follow-ups", "Still open", "What follow-ups are still open?"))
        return Array(out.prefix(4))
    }

    /// Rebuilds derived views (`sections`, `suggestedPrompts`) from the single canonical `recordings` list.
    private func syncDerivedLibraryState() {
        sections = Self.group(recordings)
        suggestedPrompts = Self.buildSuggestions(from: recordings)
        libraryRevision += 1
    }

    /// Updates a recording's title immediately in canonical store state so Record, Recordings, Detail, and Ask stay 100% in sync without waiting for a full disk rescan.
    func applyTitle(_ newTitle: String, forDirectory dir: URL) {
        let targetDir = Self.canonicalDir(dir)
        guard !deletingDirs.contains(targetDir), FileManager.default.fileExists(atPath: targetDir.path) else {
            return
        }
        if let idx = recordings.firstIndex(where: { Self.canonicalDir($0.directory) == targetDir }) {
            recordings[idx].title = newTitle
            if activeScopedRecordingID == recordings[idx].id {
                activeScopedRecordingTitle = newTitle
            }
            syncDerivedLibraryState()
        } else {
            Task { await reloadLibrary(force: true) }
        }
    }

    func reloadLibrary(force: Bool = false) async {
        if hasLoadedOnce && !force { return }
        if isLoadingLibrary {
            if force { pendingForceReload = true }
            return
        }
        isLoadingLibrary = true
        defer {
            isLoadingLibrary = false
            if pendingForceReload {
                pendingForceReload = false
                Task { await self.reloadLibrary(force: true) }
            }
        }

        let startGen = libraryMutationGen
        let cached = resolvediCloudRoot
        let res = await Task.detached(priority: .utility) { () -> (URL, Bool, [IOSRecording], [String: String], Int) in
            let s = Self.scanDisk(cachedCloud: cached)
            return (s.root, s.isCloud, s.items, s.texts, s.pending)
        }.value

        // Reject stale scan if a deletion/mutation occurred while disk enumeration was running.
        guard libraryMutationGen == startGen else {
            pendingForceReload = true
            return
        }
        let filteredItems = res.2.filter { rec in
            !deletingIDs.contains(rec.id) && !deletingDirs.contains(Self.canonicalDir(rec.directory))
        }
        let filteredTexts = res.3.filter { !deletingIDs.contains($0.key) }
        await textIndex.replace(filteredTexts)
        // Re-check mutation generation after async textIndex suspension so a concurrent delete can never be overwritten.
        guard libraryMutationGen == startGen else {
            pendingForceReload = true
            return
        }
        if res.1 { resolvediCloudRoot = res.0 }
        recordings = filteredItems
        pendingCloudCount = res.4
        hasLoadedOnce = true
        syncDerivedLibraryState()
    }

    func stopAsking() {
        askTask?.cancel()
        askTask = nil
        activeAskID = nil
        isAsking = false
    }

    func clearChat() {
        askTask?.cancel()
        activeAskID = nil
        activeThreadID = nil
        activeScopedRecordingID = nil
        activeScopedRecordingTitle = nil
        isAsking = false
        chatMessages.removeAll()
    }

    func askAboutRecording(_ recording: IOSRecording, query rawQuery: String) {
        let q = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        clearChat()
        activeScopedRecordingID = recording.id
        activeScopedRecordingTitle = recording.title
        selectedTab = 1
        sendChat(q)
    }

    func sendChat(_ rawQuery: String) {
        let q = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, !isAsking else { return }
        askTask?.cancel()
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        chatMessages.append(IOSChatMessage(isUser: true, text: q, sourceIDs: []))
        syncActiveThread()
        let askID = UUID()
        activeAskID = askID
        isAsking = true

        let scopedID = activeScopedRecordingID
        let scopedTitle = activeScopedRecordingTitle
        let pool: [IOSRecording]
        if let sid = scopedID {
            pool = recordings.filter { $0.id == sid }
        } else if selectedTimeframe == .last {
            pool = Array(recordings.prefix(1))
        } else if let sec = selectedTimeframe.seconds {
            let cutoff = Date.now.addingTimeInterval(-sec)
            pool = recordings.filter { $0.date >= cutoff }
        } else {
            pool = recordings
        }

        askTask = Task {
            defer { if self.activeAskID == askID { self.isAsking = false } }
            let priorTurns = chatMessages.dropLast(1).suffix(4).map { m in
                "\(m.isUser ? "User" : "Assistant"): \(String(m.text.prefix(400)))"
            }.joined(separator: "\n")
            let historyBlock = priorTurns.isEmpty ? "" : "PRIOR CONVERSATION:\n\(priorTurns)\n\n"

            let sourceIDs: [String]
            let ctx: String
            let fallbackExcerpt: String
            if let sid = scopedID, let rec = pool.first {
                // Full-transcript path: NEVER truncate a long recording to a 1,600-char keyword slice!
                var fullText = await textIndex.text(for: sid)
                if fullText.isEmpty {
                    let url = rec.fileURL
                    fullText = await Task.detached(priority: .userInitiated) {
                        (try? String(contentsOf: url, encoding: .utf8)) ?? ""
                    }.value
                }
                if Task.isCancelled || self.activeAskID != askID { return }
                guard !fullText.isEmpty else {
                    chatMessages.append(IOSChatMessage(isUser: false, text: "This recording's transcript isn't downloaded yet. Pull to refresh in Recordings.", sourceIDs: []))
                    syncActiveThread()
                    return
                }
                sourceIDs = [rec.id]
                fallbackExcerpt = "**\(rec.title)** (\(rec.dateLabel))\n\n\(String(fullText.prefix(600)))"
                if let scanned = await OnDeviceTranscriptQA.extractRelevantNotesFromLongTranscript(
                    fullText: fullText,
                    title: rec.title,
                    question: q,
                    historyBlock: historyBlock
                ) {
                    ctx = "=== \(rec.title) (\(rec.dateLabel)) [Full-Transcript Scan] ===\n\(String(scanned.prefix(8500)))"
                } else {
                    ctx = "=== \(rec.title) (\(rec.dateLabel)) ===\n\(String(fullText.prefix(9000)))"
                }
            } else {
                let ranked = await textIndex.rank(pool, query: q, limit: 5)
                if Task.isCancelled || self.activeAskID != askID { return }
                guard !ranked.isEmpty else {
                    chatMessages.append(IOSChatMessage(isUser: false, text: "No synced recordings matched this timeframe. Try **All** or pull to refresh in Recordings.", sourceIDs: []))
                    syncActiveThread()
                    return
                }
                sourceIDs = ranked.map(\.0.id)
                fallbackExcerpt = ranked.first.map { "**\($0.0.title)** (\($0.0.dateLabel))\n\n\(String($0.1.prefix(600)))" } ?? ""
                ctx = ranked.map { "=== \($0.0.title) (\($0.0.dateLabel)) ===\n\(String($0.1.prefix(2400)))" }.joined(separator: "\n\n")
            }
            if Task.isCancelled || self.activeAskID != askID { return }
            var reply = "On-device Apple Intelligence is unavailable on this device."
            #if canImport(FoundationModels)
            if #available(iOS 26.0, *) {
                let model = SystemLanguageModel(guardrails: .permissiveContentTransformations)
                if model.isAvailable {
                    do {
                        let today = Date.now.formatted(date: .complete, time: .shortened)
                        let session = LanguageModelSession(model: model, instructions: "Today is \(today). Recordings are listed newest first. Answer concisely in clean Markdown (short intro + bullet points where helpful) using ONLY the provided recordings. Cite specific meeting titles and dates.")
                        let scopeHeader = scopedTitle != nil ? "SINGLE RECORDING (\(scopedTitle!)):" : "RECORDINGS:"
                        reply = try await session.respond(to: "\(historyBlock)\(scopeHeader)\n\(ctx)\n\nQUESTION: \(q)").content
                    } catch LanguageModelSession.GenerationError.guardrailViolation {
                        reply = "Apple's on-device safety filter flagged words in this transcript. Direct excerpt:\n\n\(fallbackExcerpt)"
                    } catch {
                        reply = "Couldn't complete on-device search: \(error.localizedDescription)"
                    }
                }
            }
            #endif
            if Task.isCancelled || self.activeAskID != askID { return }
            chatMessages.append(IOSChatMessage(isUser: false, text: reply, sourceIDs: sourceIDs))
            syncActiveThread()
            UIImpactFeedbackGenerator(style: .soft).impactOccurred()
        }
    }
}

// MARK: - App Entry

@main struct RecordiOSApp: App {
    @State private var store = IOSRecorderStore.shared
    var body: some Scene {
        WindowGroup {
            TabView(selection: Binding(
                get: { store.selectedTab },
                set: { newTab in
                    if newTab == 1 {
                        store.clearChat()
                    }
                    store.selectedTab = newTab
                }
            )) {
                RecordTabView(store: store, capture: store.capture, model: store.model)
                    .tabItem { Label("Record", systemImage: "mic.fill") }
                    .tag(0)
                AskTabView(store: store)
                    .tabItem { Label("Ask", systemImage: "sparkles") }
                    .tag(1)
                LibraryTabView(store: store)
                    .tabItem { Label("Recordings", systemImage: "waveform") }
                    .tag(2)
            }
            .tint(.imagineAccent)
        }
    }
}

// MARK: - Record Tab (Apple Voice Memos Craft)

struct RecordTabView: View {
    let store: IOSRecorderStore
    let capture: IOSCaptureState
    let model: IOSModelState
    @State private var openLatest: IOSRecording?
    @State private var selectedInsight: IOSCallInsight?
    @State private var showPhilosophy = false
    @State private var showInsightsSheet = false
    @State private var seenInsightCount = 0
    @State private var showLiveNotesSheet = false
    @State private var showInsightsPane = false
    @State private var showDeleteConfirm = false
    @State private var pendingDeleteDir: URL?
    @State private var liveAutoScrollPaused = false
    @State private var resumeLiveScrollTask: Task<Void, Never>?

    private var timerText: String {
        let s = Int(capture.elapsed)
        return String(format: "%02d:%02d.%d", s / 60, s % 60, Int((capture.elapsed * 10).truncatingRemainder(dividingBy: 10)))
    }

    var body: some View {
        let showTranscript = capture.isRecording || !capture.liveText.isEmpty
        NavigationStack {
            VStack(spacing: 0) {
                if !showTranscript {
                    Spacer()
                }

                // Voice Memos-style live waveform
                HStack(alignment: .center, spacing: 3.5) {
                    ForEach(Array(capture.levels.enumerated()), id: \.offset) { idx, level in
                        let w = max(0.35, 1.0 - abs(Double(idx) - 16.0) / 18.0)
                        let maxBar: CGFloat = showTranscript ? 42 : 78
                        Capsule()
                            .fill(capture.isRecording ? Color.red : Color(.tertiaryLabel))
                            .frame(width: 3.5)
                            .frame(height: capture.isRecording ? max(6, CGFloat(level) * maxBar * CGFloat(w)) : max(5, 10 * CGFloat(w)))
                            .animation(.spring(response: 0.16, dampingFraction: 0.78), value: level)
                    }
                }
                .frame(height: showTranscript ? 46 : 84)
                .padding(.horizontal, 24)
                .padding(.top, showTranscript ? 6 : 0)

                Text(timerText)
                    .font(.system(size: showTranscript ? 40 : 58, weight: .light, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .foregroundStyle(capture.isRecording ? .primary : .secondary)
                    .padding(.top, showTranscript ? 6 : 20)

                Text(capture.isFinalizing
                     ? capture.finalizingStatus
                     : (capture.isRecording ? (capture.isInterrupted ? "Paused (Audio Interrupted)" : "Recording") : "Ready to record"))
                    .font(.subheadline)
                    .foregroundStyle(capture.isInterrupted ? .red : .secondary)
                    .padding(.top, 4)

                if !capture.liveInsights.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            ForEach(capture.liveInsights) { card in
                                Button {
                                    selectedInsight = card
                                } label: {
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack(spacing: 5) {
                                            Text(card.source)
                                                .font(.caption2.weight(.semibold))
                                                .foregroundStyle(.imagineAccent)
                                                .padding(.horizontal, 6).padding(.vertical, 2)
                                                .background(Color.imagineAccent.opacity(0.14), in: Capsule())
                                            Text(card.title)
                                                .font(.caption.weight(.semibold))
                                                .foregroundStyle(.primary)
                                                .lineLimit(1)
                                        }
                                        Text(card.detail)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(2)
                                            .multilineTextAlignment(.leading)
                                    }
                                    .frame(width: 240, alignment: .leading)
                                    .padding(10)
                                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.imagineAccent.opacity(0.28), lineWidth: 0.75))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 16)
                    }
                    .padding(.top, 14)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }

                if capture.isRecording || !capture.liveText.isEmpty {
                    ScrollViewReader { proxy in
                        ScrollView {
                            VStack(alignment: .leading, spacing: 0) {
                                Text(capture.liveText.isEmpty ? "Listening…" : capture.liveText)
                                    .font(.body)
                                    .foregroundStyle(capture.liveText.isEmpty ? .tertiary : .primary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(14)
                                Color.clear.frame(height: 1).id("live-bottom")
                            }
                        }
                        .onScrollPhaseChange { _, newPhase in
                            if newPhase == .interacting || newPhase == .tracking || newPhase == .decelerating {
                                liveAutoScrollPaused = true
                                resumeLiveScrollTask?.cancel()
                                resumeLiveScrollTask = nil
                            } else if newPhase == .idle && liveAutoScrollPaused {
                                resumeLiveScrollTask?.cancel()
                                resumeLiveScrollTask = Task {
                                    try? await Task.sleep(for: .seconds(10))
                                    guard !Task.isCancelled else { return }
                                    liveAutoScrollPaused = false
                                    withAnimation(.easeOut(duration: 0.22)) {
                                        proxy.scrollTo("live-bottom", anchor: .bottom)
                                    }
                                }
                            }
                        }
                        .onChange(of: capture.liveText) { _, _ in
                            guard !liveAutoScrollPaused else { return }
                            withAnimation(.easeOut(duration: 0.2)) {
                                proxy.scrollTo("live-bottom", anchor: .bottom)
                            }
                        }
                        .onDisappear { resumeLiveScrollTask?.cancel(); resumeLiveScrollTask = nil }
                    }
                    .frame(maxHeight: .infinity)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .padding(.bottom, 16)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                }

                if let err = capture.errorMessage {
                    Text(err)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)
                        .padding(.top, 8)
                }

                if !showTranscript {
                    Spacer()
                }

                // Voice Memos shutter button + symmetrical Delete (left) & Continue (right) controls
                HStack(spacing: 0) {
                    Group {
                        if !capture.isRecording && !capture.isFinalizing, let deletableDir = store.lastContinuableDir {
                            Button {
                                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                                // Bind Delete to the exact immutable directory displayed at tap time.
                                pendingDeleteDir = deletableDir
                                showDeleteConfirm = true
                            } label: {
                                VStack(spacing: 4) {
                                    Image(systemName: "trash")
                                        .font(.system(size: 16, weight: .semibold))
                                        .foregroundStyle(.red)
                                        .frame(width: 44, height: 44)
                                        .background(Color.red.opacity(0.12), in: Circle())
                                    Text("Delete")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .buttonStyle(.plain)
                            .disabled(capture.isStarting)
                            .accessibilityLabel("Delete Last Recording")
                            .transition(.opacity.combined(with: .scale(scale: 0.85)))
                            .confirmationDialog("Delete this recording?", isPresented: $showDeleteConfirm, titleVisibility: .visible) {
                                Button("Delete Recording", role: .destructive) {
                                    let target = pendingDeleteDir
                                    pendingDeleteDir = nil
                                    store.deleteLastRecording(targetDir: target)
                                }
                                Button("Cancel", role: .cancel) {
                                    pendingDeleteDir = nil
                                }
                            } message: {
                                Text("This permanently deletes the recording and its transcript.")
                            }
                        }
                    }
                    .frame(maxWidth: .infinity)

                    ZStack {
                        Circle()
                            .stroke(Color(.separator), lineWidth: 3.5)
                            .frame(width: 82, height: 82)
                        Button {
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.74)) { store.toggleRecording() }
                        } label: {
                            RoundedRectangle(cornerRadius: capture.isRecording ? 10 : 34, style: .continuous)
                                .fill(Color.red)
                                .frame(width: capture.isRecording ? 32 : 68, height: capture.isRecording ? 32 : 68)
                        }
                        .buttonStyle(.plain)
                        .disabled(capture.isFinalizing || capture.isStarting)
                        .accessibilityLabel(capture.isRecording ? "Stop Recording" : "Start Recording")
                    }

                    Group {
                        if !capture.isRecording && !capture.isFinalizing && store.lastContinuableDir != nil {
                            Button {
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.74)) { store.continueLastRecording() }
                            } label: {
                                VStack(spacing: 4) {
                                    Image(systemName: "mic.badge.plus")
                                        .font(.system(size: 16, weight: .semibold))
                                        .foregroundStyle(.imagineAccent)
                                        .frame(width: 44, height: 44)
                                        .background(Color.imagineAccent.opacity(0.14), in: Circle())
                                    Text("Continue")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .buttonStyle(.plain)
                            .disabled(capture.isStarting)
                            .accessibilityLabel("Continue Last Recording")
                            .transition(.opacity.combined(with: .scale(scale: 0.85)))
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)

                if model.isDownloading {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            if model.isUsingAppleInstant {
                                Circle()
                                    .fill(.green)
                                    .frame(width: 6, height: 6)
                            }
                            Text(model.status)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Spacer()
                        }
                        ProgressView(value: model.progress)
                            .tint(.imagineAccent)
                    }
                    .padding(14)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .padding(.horizontal, 16)
                    .padding(.bottom, 16)
                } else if let latest = store.recordings.first, !capture.isRecording, !capture.isFinalizing {
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        openLatest = latest
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: latest.hasVideo ? "video.fill" : (latest.hasAudio ? "waveform" : "doc.text"))
                                .font(.body.weight(.medium))
                                .foregroundStyle(latest.hasVideo ? .indigo : .imagineAccent)
                                .frame(width: 34, height: 34)
                                .background((latest.hasVideo ? Color.indigo : Color.imagineAccent).opacity(0.12), in: Circle())
                            VStack(alignment: .leading, spacing: 2) {
                                Text(latest.title)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Text(latest.title == latest.dateLabel
                                     ? (latest.wordCount > 0 ? "Latest · \(latest.wordCount) words" : "Latest recording")
                                     : "Latest · \(latest.dateLabel)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 11)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color(.separator).opacity(0.35), lineWidth: 0.5))
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 16)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Record")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    let hasUnreadInsights = capture.liveInsights.count > seenInsightCount
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        seenInsightCount = capture.liveInsights.count
                        withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
                            showInsightsPane = true
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "sparkles")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(store.liveInsightsEnabled ? Color.imagineAccent : Color.secondary)
                            Text("Insights")
                                .font(.caption.weight(hasUnreadInsights ? .semibold : .medium))
                                .foregroundStyle(hasUnreadInsights ? Color.imagineAccent : (store.liveInsightsEnabled ? Color.primary : Color.secondary))
                                .lineLimit(1)
                            if hasUnreadInsights {
                                Circle()
                                    .fill(Color.imagineAccent)
                                    .frame(width: 5.5, height: 5.5)
                                    .transition(.scale.combined(with: .opacity))
                            }
                        }
                        .padding(.horizontal, 4)
                        .fixedSize(horizontal: true, vertical: false)
                        .animation(.easeInOut(duration: 0.25), value: hasUnreadInsights)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(hasUnreadInsights ? "Live Insights (\(capture.liveInsights.count) new)" : "Live Insights Settings")
                }
                if capture.isRecording || store.lastContinuableDir != nil {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            showLiveNotesSheet = true
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "note.text")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(capture.liveNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? Color.secondary : Color.imagineAccent)
                                Text("Notes")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 4)
                            .fixedSize(horizontal: true, vertical: false)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Add Recording Notes")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        showPhilosophy = true
                    } label: {
                        HStack(spacing: 6) {
                            if capture.isFinalizing || (model.isDownloading && !model.isReady) {
                                ProgressView().controlSize(.mini)
                            } else {
                                Circle()
                                    .fill(capture.isRecording ? .red : (model.isReady ? .green : .imagineAccent))
                                    .frame(width: 7, height: 7)
                            }
                            Text(capture.isRecording ? "Live" : (model.isReady ? "On-Device" : "Syncing"))
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 4)
                        .fixedSize(horizontal: true, vertical: false)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("On-Device Data Sovereignty Philosophy")
                }
            }
            .navigationDestination(item: $openLatest) { IOSRecordingDetailView(store: store, recording: $0) }
            .sheet(item: $selectedInsight) { item in
                NavigationStack {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            HStack(spacing: 8) {
                                Text(item.source)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.imagineAccent)
                                    .padding(.horizontal, 8).padding(.vertical, 3)
                                    .background(Color.imagineAccent.opacity(0.14), in: Capsule())
                                if let d = item.dateLabel {
                                    Text(d).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Text(item.subject ?? item.title).font(.title3.weight(.semibold))
                            if let sender = item.senderName, !sender.isEmpty {
                                Text("From \(sender)").font(.subheadline).foregroundStyle(.secondary)
                            }
                            Divider()
                            Text(item.fullText ?? item.detail)
                                .font(.body)
                                .textSelection(.enabled)
                        }
                        .padding()
                    }
                    .navigationTitle("Live Insight")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("Done") { selectedInsight = nil }.fontWeight(.semibold)
                        }
                    }
                }
                .presentationDetents([.medium, .large])
            }
            .sheet(isPresented: $showPhilosophy) {
                IOSDataSovereigntySheet()
            }
            .sheet(isPresented: $showLiveNotesSheet) {
                NavigationStack {
                    ZStack(alignment: .topLeading) {
                        TextEditor(text: Binding(
                            get: { capture.liveNotes },
                            set: { store.updateLiveNotes($0) }
                        ))
                        .font(.body)
                        .padding(12)
                        if capture.liveNotes.isEmpty {
                            Text("Jot rough bullets during your recording…\nThey'll be blended into your AI summary when you stop.")
                                .font(.subheadline)
                                .foregroundStyle(.tertiary)
                                .padding(.horizontal, 18)
                                .padding(.vertical, 20)
                                .allowsHitTesting(false)
                        }
                    }
                    .navigationTitle("Recording Notes")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("Done") { showLiveNotesSheet = false }
                                .fontWeight(.semibold)
                        }
                    }
                }
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
            }
            .sheet(isPresented: $showInsightsSheet) {
                IOSLiveInsightsSheet(store: store)
            }
            .onChange(of: showInsightsPane) { _, open in
                if open { seenInsightCount = capture.liveInsights.count }
            }
            .onChange(of: capture.liveInsights.count) { _, newCount in
                if newCount == 0 {
                    seenInsightCount = 0
                } else if showInsightsPane {
                    seenInsightCount = newCount
                }
            }
            .onChange(of: store.libraryRevision) { _, _ in
                if let opened = openLatest, !store.recordings.contains(where: { $0.id == opened.id }) {
                    openLatest = nil
                }
            }
            .simultaneousGesture(
                DragGesture(minimumDistance: 24, coordinateSpace: .local)
                    .onEnded { value in
                        let dx = value.translation.width
                        let dy = value.translation.height
                        if dx > 55 && abs(dx) > abs(dy) * 1.8 && !showInsightsPane {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
                                showInsightsPane = true
                            }
                        }
                    }
            )
        }
        .overlay {
            if showInsightsPane {
                IOSLiveInsightsPane(
                    store: store,
                    capture: capture,
                    onBack: {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
                            showInsightsPane = false
                        }
                    },
                    onOpenSettings: {
                        showInsightsSheet = true
                    },
                    onSelectInsight: { card in
                        selectedInsight = card
                    }
                )
                .transition(.move(edge: .leading))
                .zIndex(2)
            }
        }
    }
}

// MARK: - Ask Tab (Native iOS ChatGPT / Apple Intelligence Flow)

struct AskTabView: View {
    let store: IOSRecorderStore
    @State private var query = ""
    @State private var selectedSource: IOSRecording?
    @State private var showHistory = false
    @State private var showChatDatePicker = false
    @State private var pickedChatDate: Date = .now
    @State private var scrollToChatID: UUID?
    @FocusState private var isInputFocused: Bool

    private let starters: [(icon: String, title: String, subtitle: String, prompt: String)] = [
        ("sparkles", "Last meeting", "Quick summary", "Summarize my most recent meeting"),
        ("checklist", "Action items", "From this week", "What action items came up this week?"),
        ("person.2", "Recent calls", "Key takeaways", "Key takeaways from recent calls"),
        ("clock", "Follow-ups", "Still open", "What follow-ups are still open?"),
    ]

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let scopedTitle = store.activeScopedRecordingTitle {
                    HStack(spacing: 8) {
                        Image(systemName: "waveform")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.imagineAccent)
                        Text("Scoped to:")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button {
                            if let sid = store.activeScopedRecordingID,
                               let rec = store.recordings.first(where: { $0.id == sid }) {
                                isInputFocused = false
                                selectedSource = rec
                            }
                        } label: {
                            Text(scopedTitle)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.imagineAccent)
                                .lineLimit(1)
                        }
                        .buttonStyle(.plain)
                        Spacer()
                        Button {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            withAnimation { store.clearChat() }
                            store.askFocusTrigger += 1
                        } label: {
                            Text("Ask All")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Color(.tertiarySystemFill), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(Color.imagineAccent.opacity(0.09))
                    Divider().opacity(0.45)
                } else {
                    // Native iOS segmented control
                    Picker("Timeframe", selection: Binding(
                        get: { store.selectedTimeframe },
                        set: {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            store.selectedTimeframe = $0
                        }
                    )) {
                        ForEach(IOSTimeframe.allCases) { tf in
                            Text(tf.rawValue).tag(tf)
                        }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 16)
                    .padding(.top, 4)
                    .padding(.bottom, 10)
                }

                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 20) {
                            if store.chatMessages.isEmpty {
                                VStack(spacing: 22) {
                                    VStack(spacing: 10) {
                                        IOSCatMarkView(size: 62)
                                            .foregroundStyle(.primary)
                                        Text("Ask your recordings")
                                            .font(.title3.weight(.semibold))
                                        Text("Private on-device search across \(store.recordings.count) recordings.")
                                            .font(.subheadline)
                                            .foregroundStyle(.secondary)
                                            .multilineTextAlignment(.center)
                                    }
                                    .frame(maxWidth: .infinity)

                                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                                        ForEach(store.suggestedPrompts, id: \.title) { item in
                                            Button { submit(item.prompt) } label: {
                                                VStack(alignment: .leading, spacing: 6) {
                                                    Image(systemName: item.icon)
                                                        .font(.subheadline.weight(.medium))
                                                        .foregroundStyle(.imagineAccent)
                                                    VStack(alignment: .leading, spacing: 2) {
                                                        Text(item.title)
                                                            .font(.subheadline.weight(.medium))
                                                            .foregroundStyle(.primary)
                                                            .lineLimit(1)
                                                        Text(item.subtitle)
                                                            .font(.caption)
                                                            .foregroundStyle(.secondary)
                                                            .lineLimit(1)
                                                    }
                                                }
                                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                                                .padding(13)
                                                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                                                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color(.separator).opacity(0.35), lineWidth: 0.5))
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    }
                                }
                                .padding(.top, 20)
                            } else {
                                ForEach(store.chatMessages) { msg in
                                    ChatBubbleView(message: msg, sources: store.recordings(for: msg.sourceIDs)) { rec in
                                        isInputFocused = false
                                        selectedSource = rec
                                    }
                                    .id(msg.id)
                                }
                                if store.isAsking {
                                    HStack(spacing: 10) {
                                        IOSCatSpinnerView()
                                        Text("Searching on-device…")
                                            .font(.subheadline)
                                            .foregroundStyle(.secondary)
                                    }
                                    .padding(.vertical, 4)
                                    .id("thinking")
                                }
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                        .padding(.bottom, 24)
                    }
                    .scrollDismissesKeyboard(.interactively)
                    .onTapGesture { isInputFocused = false }
                    .onChange(of: store.chatMessages.count) { _, _ in
                        if let last = store.chatMessages.last {
                            withAnimation(.easeOut(duration: 0.22)) { proxy.scrollTo(last.id, anchor: .bottom) }
                        }
                    }
                }

                VStack(spacing: 0) {
                    Divider().opacity(0.45)
                    composer
                }
                .background(Color(.systemGroupedBackground))
            }
            .background(Color(.systemGroupedBackground))
            .simultaneousGesture(
                DragGesture(minimumDistance: 24, coordinateSpace: .local)
                    .onEnded { value in
                        let dx = value.translation.width
                        let dy = value.translation.height
                        if dx > 55 && abs(dx) > abs(dy) * 1.8 && !showHistory {
                            isInputFocused = false
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
                                showHistory = true
                            }
                        }
                    }
            )
            .navigationTitle("Ask")
            .navigationBarTitleDisplayMode(store.chatMessages.isEmpty ? .large : .inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        isInputFocused = false
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
                            showHistory = true
                        }
                    } label: {
                        Image(systemName: "line.3.horizontal")
                    }
                    .accessibilityLabel("Chat History")
                }
                if isInputFocused {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Done") { isInputFocused = false }
                            .fontWeight(.semibold)
                    }
                } else if !store.chatMessages.isEmpty {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            withAnimation { store.clearChat() }
                            store.askFocusTrigger += 1
                        } label: {
                            Image(systemName: "square.and.pencil")
                        }
                        .accessibilityLabel("New Chat")
                    }
                }
            }
            .navigationDestination(item: $selectedSource) { IOSRecordingDetailView(store: store, recording: $0) }
        }
        .onChange(of: store.selectedTab) { _, newTab in
            if newTab != 1 {
                isInputFocused = false
                showHistory = false
            }
        }
        .onChange(of: store.askFocusTrigger) { _, _ in
            showHistory = false
            selectedSource = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                isInputFocused = true
            }
        }
        .overlay {
            if showHistory {
                ZStack(alignment: .leading) {
                    Color.black.opacity(0.28)
                        .ignoresSafeArea()
                        .onTapGesture {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
                                showHistory = false
                            }
                        }
                        .transition(.opacity)

                    VStack(spacing: 0) {
                        HStack {
                            Text("Chats")
                                .font(.headline)
                            Spacer()
                            Button {
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                showChatDatePicker = true
                            } label: {
                                Image(systemName: "calendar")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Jump to Date in Chats")
                            .padding(.trailing, 12)

                            Button {
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                store.clearChat()
                                withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
                                    showHistory = false
                                }
                                store.askFocusTrigger += 1
                            } label: {
                                Image(systemName: "square.and.pencil")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.imagineAccent)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("New Chat")
                            .padding(.trailing, 12)

                            Button {
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
                                    showHistory = false
                                }
                            } label: {
                                HStack(spacing: 3) {
                                    Text("Ask")
                                        .font(.subheadline.weight(.medium))
                                    Image(systemName: "chevron.right")
                                        .font(.caption.weight(.semibold))
                                }
                                .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 13)
                        .background(Color(.systemGroupedBackground))

                        Divider().opacity(0.5)

                        if store.chatThreads.isEmpty {
                            ContentUnavailableView(
                                "No Chat History",
                                systemImage: "bubble.left.and.bubble.right",
                                description: Text("Your past conversations will appear here.")
                            )
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(Color(.systemGroupedBackground))
                        } else {
                            ScrollViewReader { chatProxy in
                                ScrollView {
                                    LazyVStack(spacing: 8) {
                                        ForEach(store.chatThreads) { thread in
                                            Button {
                                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                                store.selectThread(thread)
                                                withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
                                                    showHistory = false
                                                }
                                            } label: {
                                                HStack {
                                                    VStack(alignment: .leading, spacing: 3) {
                                                        Text(thread.title)
                                                            .font(.subheadline.weight(.medium))
                                                            .foregroundStyle(.primary)
                                                            .lineLimit(1)
                                                        HStack(spacing: 4) {
                                                            if thread.scopedRecordingTitle != nil {
                                                                Image(systemName: "waveform")
                                                                    .font(.caption2.weight(.semibold))
                                                                    .foregroundStyle(.imagineAccent)
                                                            }
                                                            Text("\(thread.updatedAt.formatted(date: .abbreviated, time: .shortened)) · \(thread.messages.count) messages")
                                                                .font(.caption)
                                                                .foregroundStyle(.secondary)
                                                                .lineLimit(1)
                                                        }
                                                    }
                                                    Spacer()
                                                    if store.activeThreadID == thread.id {
                                                        Image(systemName: "checkmark")
                                                            .font(.caption.weight(.semibold))
                                                            .foregroundStyle(.imagineAccent)
                                                    }
                                                }
                                                .padding(.horizontal, 14)
                                                .padding(.vertical, 11)
                                                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                            }
                                            .buttonStyle(.plain)
                                            .id(thread.id)
                                            .contextMenu {
                                                Button(role: .destructive) {
                                                    store.deleteThreads([thread])
                                                } label: {
                                                    Label("Delete Chat", systemImage: "trash")
                                                }
                                            }
                                        }
                                    }
                                    .padding(14)
                                }
                                .background(Color(.systemGroupedBackground))
                                .onChange(of: scrollToChatID) { _, targetID in
                                    guard let id = targetID else { return }
                                    withAnimation(.easeInOut(duration: 0.25)) {
                                        chatProxy.scrollTo(id, anchor: .top)
                                    }
                                }
                            }
                        }
                    }
                    .frame(maxWidth: 320, maxHeight: .infinity)
                    .background(Color(.systemGroupedBackground))
                    .shadow(color: Color.black.opacity(0.16), radius: 14, x: 4, y: 0)
                    .transition(.move(edge: .leading))
                }
                .sheet(isPresented: $showChatDatePicker) {
                    NavigationStack {
                        DatePicker(
                            "Jump to Date",
                            selection: $pickedChatDate,
                            in: ...Date.now,
                            displayedComponents: .date
                        )
                        .datePickerStyle(.graphical)
                        .tint(.imagineAccent)
                        .padding()
                        .onChange(of: pickedChatDate) { _, newDate in
                            showChatDatePicker = false
                            let cal = Calendar.current
                            let target: IOSChatThread?
                            if let sameDay = store.chatThreads.first(where: { cal.isDate($0.updatedAt, inSameDayAs: newDate) }) {
                                target = sameDay
                            } else {
                                let endOfDay = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: newDate)) ?? newDate
                                target = store.chatThreads.first(where: { $0.updatedAt < endOfDay }) ?? store.chatThreads.last
                            }
                            if let match = target {
                                scrollToChatID = nil
                                DispatchQueue.main.async {
                                    scrollToChatID = match.id
                                }
                            }
                        }
                        .navigationTitle("Jump to Date")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .topBarTrailing) {
                                Button("Done") { showChatDatePicker = false }
                                    .fontWeight(.semibold)
                            }
                        }
                    }
                    .presentationDetents([.medium])
                }
                .simultaneousGesture(
                    DragGesture(minimumDistance: 24, coordinateSpace: .local)
                        .onEnded { value in
                            let dx = value.translation.width
                            let dy = value.translation.height
                            if dx < -55 && abs(dx) > abs(dy) * 1.8 {
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
                                    showHistory = false
                                }
                            }
                        }
                )
                .zIndex(2)
            }
        }
    }

    private var composer: some View {
        let canSend = !store.isAsking && !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let placeholder = store.activeScopedRecordingTitle != nil
            ? "Ask a follow-up about \(store.activeScopedRecordingTitle!)…"
            : "Ask anything…"
        return HStack(alignment: .bottom, spacing: 8) {
            TextField("", text: $query, prompt: Text(placeholder).foregroundStyle(.secondary), axis: .vertical)
                .lineLimit(1...4)
                .focused($isInputFocused)
                .submitLabel(.send)
                .onSubmit { submit(query) }
                .onKeyPress(.return, phases: .down) { press in
                    if press.modifiers.contains(.shift) {
                        return .ignored
                    }
                    if canSend {
                        submit(query)
                    }
                    return .handled
                }
                .onChange(of: query) { oldValue, newValue in
                    // Software keyboard Return on a multiline TextField inserts a single "\n" instead of firing onSubmit.
                    if newValue.count == oldValue.count + 1,
                       newValue.filter({ $0 == "\n" }).count == oldValue.filter({ $0 == "\n" }).count + 1 {
                        let cleaned = oldValue.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !cleaned.isEmpty && !store.isAsking {
                            submit(cleaned)
                        } else {
                            query = oldValue
                        }
                    }
                }
                .padding(.leading, 14)
                .padding(.vertical, 10)
            if store.isAsking {
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    store.stopAsking()
                } label: {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(Color(.systemBackground))
                        .frame(width: 30, height: 30)
                        .background(Color.primary, in: Circle())
                }
                .padding(.trailing, 5)
                .padding(.bottom, 5)
                .accessibilityLabel("Stop")
            } else {
                Button { submit(query) } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 30, height: 30)
                        .background(canSend ? Color.imagineAccent : Color(.tertiaryLabel), in: Circle())
                }
                .disabled(!canSend)
                .padding(.trailing, 5)
                .padding(.bottom, 5)
                .animation(.easeInOut(duration: 0.14), value: canSend)
            }
        }
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(isInputFocused ? Color.imagineAccent.opacity(0.75) : Color(.separator), lineWidth: isInputFocused ? 1.25 : 0.75)
        )
        .shadow(color: Color.black.opacity(0.08), radius: 8, x: 0, y: 2)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private func submit(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !store.isAsking else { return }
        query = ""
        isInputFocused = false
        store.sendChat(trimmed)
    }
}

private struct IOSCatMarkView: View {
    let size: CGFloat

    private static let cachedImage: UIImage? = {
        guard let url = Bundle.main.url(forResource: "CatMark", withExtension: "png"),
              let img = UIImage(contentsOfFile: url.path) else { return nil }
        return img.withRenderingMode(.alwaysTemplate)
    }()

    var body: some View {
        if let img = Self.cachedImage {
            Image(uiImage: img)
                .renderingMode(.template)
                .resizable()
                .interpolation(.none)
                .aspectRatio(contentMode: .fit)
                .frame(width: size, height: size)
        } else {
            Image(systemName: "sparkles")
                .font(.system(size: size * 0.6, weight: .medium))
                .frame(width: size, height: size)
        }
    }
}

private struct IOSCatSpinnerView: View {
    @State private var spinning = false

    var body: some View {
        IOSCatMarkView(size: 20)
            .foregroundStyle(.primary)
            .rotationEffect(.degrees(spinning ? 360 : 0))
            .scaleEffect(spinning ? 1.06 : 0.94)
            .onAppear {
                withAnimation(.linear(duration: 1.4).repeatForever(autoreverses: false)) {
                    spinning = true
                }
            }
    }
}

private struct ChatBubbleView: View {
    let message: IOSChatMessage
    let sources: [IOSRecording]
    let onTapSource: (IOSRecording) -> Void
    @State private var copied = false

    var body: some View {
        if message.isUser {
            HStack {
                Spacer(minLength: 52)
                Text(message.text)
                    .font(.body)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 15)
                    .padding(.vertical, 10)
                    .background(Color.imagineAccent, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                MarkdownTextView(
                    markdown: message.text,
                    sources: sources,
                    onTapSource: onTapSource
                )

                HStack {
                    Spacer()
                    Button {
                        RichTextPasteboard.copyMarkdown(message.text)
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        copied = true
                        Task {
                            try? await Task.sleep(for: .seconds(1.4))
                            copied = false
                        }
                    } label: {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .font(.caption)
                            .foregroundStyle(copied ? Color.imagineAccent : Color.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct MarkdownTextView: View {
    let markdown: String
    var sources: [IOSRecording] = []
    var onTapSource: ((IOSRecording) -> Void)? = nil

    var body: some View {
        let lines = markdown.components(separatedBy: "\n")
        let sourceByID = Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0) })
        let mapped = InlineSourceMatcher.mapLines(
            markdown,
            candidates: sources.map { .init(id: $0.id, title: $0.title, date: $0.date, dateLabel: $0.dateLabel) }
        )
        let unmatchedSources = mapped.unmatchedIDs.compactMap { sourceByID[$0] }

        VStack(alignment: .leading, spacing: 7) {
            ForEach(Array(lines.enumerated()), id: \.offset) { idx, raw in
                let line = raw.trimmingCharacters(in: .whitespaces)
                let lineSources = idx < mapped.lineMatches.count
                    ? mapped.lineMatches[idx].compactMap { sourceByID[$0] }
                    : []

                if line.isEmpty {
                    EmptyView()
                } else if line.hasPrefix("### ") {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(inline(String(line.dropFirst(4)))).font(.subheadline.weight(.semibold)).padding(.top, 3)
                        if !lineSources.isEmpty { inlineSourcePills(lineSources) }
                    }
                } else if line.hasPrefix("## ") {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(inline(String(line.dropFirst(3)))).font(.headline).padding(.top, 3)
                        if !lineSources.isEmpty { inlineSourcePills(lineSources) }
                    }
                } else if line.hasPrefix("- ") || line.hasPrefix("* ") {
                    HStack(alignment: .top, spacing: 8) {
                        Circle().fill(Color.imagineAccent.opacity(0.85)).frame(width: 5, height: 5).padding(.top, 8)
                        VStack(alignment: .leading, spacing: 6) {
                            Text(inline(String(line.dropFirst(2)))).font(.body).fixedSize(horizontal: false, vertical: true)
                            if !lineSources.isEmpty { inlineSourcePills(lineSources) }
                        }
                    }
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(inline(line)).font(.body).fixedSize(horizontal: false, vertical: true)
                        if !lineSources.isEmpty { inlineSourcePills(lineSources) }
                    }
                }
            }

            if !unmatchedSources.isEmpty, onTapSource != nil {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(unmatchedSources) { src in
                            sourcePill(src)
                        }
                    }
                }
                .padding(.top, 3)
            }
        }
        .textSelection(.enabled)
    }

    @ViewBuilder
    private func inlineSourcePills(_ items: [IOSRecording]) -> some View {
        if onTapSource != nil {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(items) { src in
                    sourcePill(src)
                }
            }
        }
    }

    private func sourcePill(_ src: IOSRecording) -> some View {
        Button { onTapSource?(src) } label: {
            HStack(spacing: 5) {
                Image(systemName: src.hasVideo ? "video.fill" : (src.hasAudio ? "waveform" : "doc.text"))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(src.hasVideo ? .indigo : .imagineAccent)
                Text(src.title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color(.secondarySystemGroupedBackground), in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(Color(.separator).opacity(0.45), lineWidth: 0.6)
            )
        }
        .buttonStyle(.plain)
    }

    private func inline(_ s: String) -> AttributedString {
        (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(s)
    }
}

// MARK: - Library Tab

struct LibraryTabView: View {
    let store: IOSRecorderStore
    @State private var searchText = ""
    @State private var selectedTagFilter: String? = nil
    @State private var searchResults: [IOSRecordingSection]?
    @State private var showDatePicker = false
    @State private var pickedDate = Date()
    @State private var scrollToRecordingID: String? = nil

    private var activeSections: [IOSRecordingSection] { searchResults ?? store.sections }
    private var activeCount: Int { searchResults.map { $0.reduce(0) { $0 + $1.items.count } } ?? store.recordings.count }
    private var isFiltered: Bool { !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || selectedTagFilter != nil }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                List {
                    if store.pendingCloudCount > 0 {
                        Section {
                            HStack(spacing: 10) {
                                ProgressView().tint(.imagineAccent)
                                Text("Syncing \(store.pendingCloudCount) recordings from iCloud…").font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                    }
                    if let activeTag = selectedTagFilter {
                        Section {
                            HStack(spacing: 8) {
                                Text(activeTag)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.imagineAccent)
                                    .padding(.horizontal, 9).padding(.vertical, 4)
                                    .background(Color.imagineAccent.opacity(0.12), in: Capsule())
                                Spacer()
                                Button {
                                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                    withAnimation { selectedTagFilter = nil }
                                } label: {
                                    HStack(spacing: 4) {
                                        Text("Clear")
                                        Image(systemName: "xmark.circle.fill")
                                    }
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    ForEach(activeSections) { section in
                        Section(section.title) {
                            ForEach(section.items) { rec in
                                NavigationLink { IOSRecordingDetailView(store: store, recording: rec) } label: {
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack(spacing: 6) {
                                            Text(rec.title).font(.body.weight(.semibold)).lineLimit(1)
                                            Spacer(minLength: 8)
                                            if rec.hasVideo {
                                                Image(systemName: "video.fill").font(.caption.weight(.semibold)).foregroundStyle(.blue)
                                            } else if rec.hasAudio {
                                                Image(systemName: "waveform").font(.caption.weight(.semibold)).foregroundStyle(.imagineAccent)
                                            }
                                            Text(rec.timeLabel).font(.caption).foregroundStyle(.tertiary)
                                        }
                                        if !rec.preview.isEmpty {
                                            Text(rec.preview).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                                        }
                                        HStack(spacing: 6) {
                                            if rec.wordCount > 0 {
                                                Text("\(rec.date.formatted(date: .abbreviated, time: .omitted)) · \(rec.wordCount) words")
                                                    .font(.caption2).foregroundStyle(.tertiary)
                                            } else {
                                                Text(rec.date.formatted(date: .abbreviated, time: .omitted))
                                                    .font(.caption2).foregroundStyle(.tertiary)
                                            }
                                            if let tag = rec.tag {
                                                Text(tag)
                                                    .font(.caption2.weight(.semibold))
                                                    .foregroundStyle(.imagineAccent)
                                                    .padding(.horizontal, 7).padding(.vertical, 2)
                                                    .background(Color.imagineAccent.opacity(0.12), in: Capsule())
                                                    .lineLimit(1)
                                            }
                                        }
                                    }
                                    .padding(.vertical, 2)
                                }
                                // Use non-destructive Button + red tint (UIContextualAction.Style.normal) instead of .onDelete / role: .destructive so UIKit never double-deletes a cell while SwiftUI removes an empty Section.
                                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                    Button {
                                        let accepted = store.delete([rec])
                                        if !accepted.isEmpty, let currentSearch = searchResults {
                                            searchResults = currentSearch.compactMap { sec -> IOSRecordingSection? in
                                                let remaining = sec.items.filter { !accepted.contains($0.id) }
                                                return remaining.isEmpty ? nil : IOSRecordingSection(title: sec.title, items: remaining)
                                            }
                                        }
                                    } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                    .tint(.red)
                                }
                            }
                        }
                    }
                }
                .listStyle(.insetGrouped)
                .scrollDismissesKeyboard(.interactively)
                .overlay {
                    if activeSections.isEmpty && !store.isLoadingLibrary {
                        ContentUnavailableView(
                            !isFiltered ? "No Recordings Yet" : "No Matches",
                            systemImage: !isFiltered ? "waveform" : "magnifyingglass",
                            description: Text(!isFiltered ? "Tap Record to capture your first on-device session." : "Try a different keyword or tag.")
                        )
                    }
                }
                .onChange(of: scrollToRecordingID) { _, targetID in
                    guard let id = targetID else { return }
                    withAnimation(.easeInOut(duration: 0.35)) {
                        proxy.scrollTo(id, anchor: .top)
                    }
                }
            }
            .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search transcripts & titles")
            .task(id: "\(searchText)-\(selectedTagFilter ?? "")-\(store.libraryRevision)") {
                if let activeTag = selectedTagFilter,
                   !store.availableTags.contains(where: { $0.name.caseInsensitiveCompare(activeTag) == .orderedSame }) {
                    selectedTagFilter = nil
                }
                let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
                if q.isEmpty && selectedTagFilter == nil { searchResults = nil; return }
                if !q.isEmpty {
                    try? await Task.sleep(for: .milliseconds(150))
                    guard !Task.isCancelled else { return }
                }
                let results = await store.searchLibrary(q, tag: selectedTagFilter)
                guard !Task.isCancelled else { return }
                searchResults = results
            }
            .navigationTitle("Recordings")
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        showDatePicker = true
                    } label: {
                        Image(systemName: "calendar")
                    }
                    .accessibilityLabel("Jump to Date")

                    Menu {
                        Button {
                            selectedTagFilter = nil
                        } label: {
                            if selectedTagFilter == nil {
                                Label("All Recordings", systemImage: "checkmark")
                            } else {
                                Text("All Recordings")
                            }
                        }
                        if store.availableTags.isEmpty {
                            Divider()
                            Text("No tags yet — add one in a recording")
                        } else {
                            Divider()
                            ForEach(store.availableTags, id: \.name) { item in
                                Button {
                                    if selectedTagFilter?.caseInsensitiveCompare(item.name) == .orderedSame {
                                        selectedTagFilter = nil
                                    } else {
                                        selectedTagFilter = item.name
                                    }
                                } label: {
                                    if selectedTagFilter?.caseInsensitiveCompare(item.name) == .orderedSame {
                                        Label("\(item.name) (\(item.count))", systemImage: "checkmark")
                                    } else {
                                        Text("\(item.name) (\(item.count))")
                                    }
                                }
                            }
                        }
                    } label: {
                        Image(systemName: selectedTagFilter == nil ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                            .foregroundStyle(selectedTagFilter == nil ? Color.primary : Color.imagineAccent)
                    }
                    .accessibilityLabel("Filter by Tag")

                    Text("\(activeCount)")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .sheet(isPresented: $showDatePicker) {
                NavigationStack {
                    DatePicker(
                        "Jump to Date",
                        selection: $pickedDate,
                        in: ...Date.now,
                        displayedComponents: .date
                    )
                    .datePickerStyle(.graphical)
                    .tint(.imagineAccent)
                    .padding()
                    .onChange(of: pickedDate) { _, newDate in
                        showDatePicker = false
                        let cal = Calendar.current
                        let visible = activeSections.flatMap(\.items)
                        let target: IOSRecording?
                        if let sameDay = visible.first(where: { cal.isDate($0.date, inSameDayAs: newDate) }) {
                            target = sameDay
                        } else {
                            let endOfDay = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: newDate)) ?? newDate
                            target = visible.first(where: { $0.date < endOfDay }) ?? visible.last
                        }
                        if let match = target {
                            scrollToRecordingID = nil
                            DispatchQueue.main.async {
                                scrollToRecordingID = match.id
                            }
                        }
                    }
                    .navigationTitle("Jump to Date")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("Done") { showDatePicker = false }
                                .fontWeight(.semibold)
                        }
                    }
                }
                .presentationDetents([.medium])
            }
            .refreshable { await store.reloadLibrary(force: true) }
        }
    }
}

struct IOSTagPickerSheet: View {
    let store: IOSRecorderStore
    let recording: IOSRecording
    let currentTag: String?
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @FocusState private var fieldFocused: Bool

    private var trimmed: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var matchingTags: [(name: String, count: Int)] {
        let all = store.availableTags
        guard !trimmed.isEmpty else { return all }
        return all.filter { $0.name.localizedCaseInsensitiveContains(trimmed) }
    }

    private var exactMatchExists: Bool {
        !trimmed.isEmpty && store.availableTags.contains { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 8) {
                        Image(systemName: "tag")
                            .foregroundStyle(.secondary)
                        TextField("Type a tag name…", text: $query)
                            .textInputAutocapitalization(.words)
                            .submitLabel(.done)
                            .focused($fieldFocused)
                            .onSubmit {
                                guard !trimmed.isEmpty else { return }
                                store.setTag(trimmed, for: recording)
                                dismiss()
                            }
                        if !query.isEmpty {
                            Button { query = "" } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.tertiary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                if !trimmed.isEmpty && !exactMatchExists {
                    Section {
                        Button {
                            store.setTag(trimmed, for: recording)
                            dismiss()
                        } label: {
                            Label("Create \"\(trimmed)\"", systemImage: "plus.circle.fill")
                                .fontWeight(.semibold)
                                .foregroundStyle(.imagineAccent)
                        }
                    }
                }

                if !matchingTags.isEmpty {
                    Section("Existing Tags") {
                        ForEach(matchingTags, id: \.name) { item in
                            let isSelected = currentTag?.caseInsensitiveCompare(item.name) == .orderedSame
                            Button {
                                store.setTag(item.name, for: recording)
                                dismiss()
                            } label: {
                                HStack {
                                    Text(item.name)
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    Text("\(item.count)")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                    if isSelected {
                                        Image(systemName: "checkmark")
                                            .font(.caption.weight(.bold))
                                            .foregroundStyle(.imagineAccent)
                                    }
                                }
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button {
                                    store.deleteTagEverywhere(item.name)
                                } label: {
                                    Label("Delete Everywhere", systemImage: "trash")
                                }
                                .tint(.red)
                            }
                        }
                    }
                }

                if currentTag != nil {
                    Section {
                        Button(role: .destructive) {
                            store.setTag(nil, for: recording)
                            dismiss()
                        } label: {
                            Label("Remove Tag from Recording", systemImage: "tag.slash")
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Tag Recording")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
            .onAppear {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    fieldFocused = true
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

// MARK: - Detail + Frosted Audio Player Deck

struct IOSAVPlayerView: UIViewControllerRepresentable {
    let player: AVPlayer

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let vc = AVPlayerViewController()
        vc.player = player
        vc.showsPlaybackControls = true
        vc.allowsVideoFrameAnalysis = false
        return vc
    }

    func updateUIViewController(_ vc: AVPlayerViewController, context: Context) {
        if vc.player !== player { vc.player = player }
    }
}

struct IOSRecordingDetailView: View {
    let store: IOSRecorderStore
    let recording: IOSRecording
    @Environment(\.dismiss) private var dismiss

    @State private var fullText = ""
    @State private var segments: [IOSSegment] = []
    @State private var loadingText = true
    @State private var videoPlayer: AVPlayer?
    @State private var videoTimeObserver: Any?
    @State private var videoSyncing = false
    @State private var videoPlaybackFailed = false
    @State private var pendingVideoSeek: Double?
    @State private var pendingAudioSeek: Double?
    @State private var audioSyncing = false
    @State private var player: AVAudioPlayer?
    @State private var playing = false
    @State private var currentTime: Double = 0
    @State private var duration: Double = 0
    @State private var playbackRate: Float = 1.0
    @State private var ticker: Task<Void, Never>?
    @State private var playbackTask: Task<Void, Never>?
    @State private var playbackAutoScrollPaused = false
    @State private var resumePlaybackScrollTask: Task<Void, Never>?
    @State private var showRecordingAsk = false
    @State private var recordingQuery = ""
    @State private var showTagSheet = false
    @State private var showNotesSheet = false
    @FocusState private var isQuestionFocused: Bool

    /// Always reads from `store.recordings` (single source of truth) so live title/tag updates reflect immediately.
    private var liveRecording: IOSRecording {
        store.recordings.first(where: { $0.id == recording.id }) ?? recording
    }

    private var currentTag: String? {
        liveRecording.tag
    }

    private var activeSegmentIndex: Int? {
        guard playing, !segments.isEmpty else { return nil }
        // Check word-level timestamps across all segments first so overlapping speakers highlight accurately.
        var bestIdx: Int?
        var bestT = -1.0
        for (idx, seg) in segments.enumerated() {
            if !seg.words.isEmpty {
                for w in seg.words where w.t <= currentTime + 0.15 && w.t >= bestT {
                    bestT = w.t
                    bestIdx = idx
                }
            } else if seg.t <= currentTime + 0.15 && seg.t >= bestT {
                bestT = seg.t
                bestIdx = idx
            }
        }
        return bestIdx
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header + pinned video player (stays visible while transcript follows along below)
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(liveRecording.title).font(.title2.weight(.bold)).lineLimit(2)
                    HStack(spacing: 6) {
                        if liveRecording.hasVideo {
                            Label("Screen Recording", systemImage: "video.fill")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.indigo)
                                .padding(.horizontal, 7).padding(.vertical, 2)
                                .background(Color.indigo.opacity(0.12), in: Capsule())
                        }
                        Text(liveRecording.dateLabel + (liveRecording.wordCount > 0 ? " · \(liveRecording.wordCount) words" : ""))
                            .font(.caption).foregroundStyle(.secondary)
                        if liveRecording.isSessionFolder {
                            Button {
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                showTagSheet = true
                            } label: {
                                Text(currentTag ?? "+ Tag")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(currentTag == nil ? Color.secondary : Color.imagineAccent)
                                    .padding(.horizontal, 8).padding(.vertical, 3)
                                    .background(
                                        (currentTag == nil ? Color(.tertiarySystemFill) : Color.imagineAccent.opacity(0.14)),
                                        in: Capsule()
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                if recording.hasVideo && !videoPlaybackFailed {
                    if let vp = videoPlayer {
                        IOSAVPlayerView(player: vp)
                            .frame(height: 220)
                            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    } else if videoSyncing {
                        HStack(spacing: 10) {
                            ProgressView().tint(.imagineAccent)
                            Text("Downloading screen recording from iCloud…")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                }
            }
            .padding(.horizontal)
            .padding(.top, 12)
            .padding(.bottom, 10)

            Divider()

            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if loadingText {
                            ProgressView().tint(.imagineAccent).padding(.top, 16)
                        } else if segments.isEmpty {
                            if fullText.isEmpty {
                                Text("Downloading transcript from iCloud… Pull to refresh in Recordings.")
                                    .font(.subheadline).foregroundStyle(.secondary).padding(.top, 12)
                            } else {
                                MarkdownTextView(markdown: fullText)
                            }
                        } else {
                            let currentActive = activeSegmentIndex
                            ForEach(Array(segments.enumerated()), id: \.offset) { idx, seg in
                                let active = currentActive == idx
                                VStack(alignment: .leading, spacing: 5) {
                                    Button { seekAndPlay(seg.t) } label: {
                                        HStack(spacing: 6) {
                                            Text(seg.formattedTimestamp)
                                                .font(.caption2.monospaced().weight(.semibold))
                                                .foregroundStyle(active ? .white : .imagineAccent)
                                                .padding(.horizontal, 7).padding(.vertical, 2)
                                                .background(active ? Color.imagineAccent : Color.imagineAccent.opacity(0.14), in: Capsule())
                                            Text(seg.speaker).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                        }
                                    }
                                    .buttonStyle(.plain)
                                    highlightedText(for: seg, isActive: active)
                                        .font(.body)
                                        .foregroundStyle(.primary)
                                }
                                .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                                .background(active ? Color.imagineAccent.opacity(0.12) : Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .strokeBorder(active ? Color.imagineAccent.opacity(0.45) : Color.clear, lineWidth: 1)
                                )
                                .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                                .onTapGesture {
                                    if seg.words.isEmpty && (recording.hasAudio || recording.hasVideo) {
                                        playbackAutoScrollPaused = false
                                        resumePlaybackScrollTask?.cancel()
                                        seekAndPlay(seg.t)
                                    }
                                }
                                .id("seg-\(idx)")
                            }
                        }
                    }
                    .padding()
                }
                .environment(\.openURL, OpenURLAction { url in
                    if url.scheme == "recordseek",
                       let host = url.host,
                       let t = Double(host),
                       (recording.hasAudio || recording.hasVideo) {
                        playbackAutoScrollPaused = false
                        resumePlaybackScrollTask?.cancel()
                        seekAndPlay(t)
                        return .handled
                    }
                    return .systemAction
                })
                .onScrollPhaseChange { _, newPhase in
                    if newPhase == .interacting || newPhase == .tracking || newPhase == .decelerating {
                        playbackAutoScrollPaused = true
                        resumePlaybackScrollTask?.cancel()
                        resumePlaybackScrollTask = nil
                    } else if newPhase == .idle && playbackAutoScrollPaused {
                        resumePlaybackScrollTask?.cancel()
                        resumePlaybackScrollTask = Task {
                            try? await Task.sleep(for: .seconds(10))
                            guard !Task.isCancelled else { return }
                            playbackAutoScrollPaused = false
                        }
                    }
                }
                .onChange(of: activeSegmentIndex) { _, newIdx in
                    guard let idx = newIdx, !playbackAutoScrollPaused else { return }
                    withAnimation(.easeInOut(duration: 0.25)) {
                        proxy.scrollTo("seg-\(idx)", anchor: .center)
                    }
                }
                .onDisappear { resumePlaybackScrollTask?.cancel(); resumePlaybackScrollTask = nil }
            }
        }
        .background(Color(.systemGroupedBackground))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if showRecordingAsk {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Cancel") {
                        isQuestionFocused = false
                        withAnimation(.easeInOut(duration: 0.2)) {
                            showRecordingAsk = false
                        }
                    }
                    .fontWeight(.medium)
                }
            } else {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        showNotesSheet = true
                    } label: {
                        Image(systemName: "note.text")
                    }
                    .accessibilityLabel("View AI Summary and Notes")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        withAnimation(.easeInOut(duration: 0.2)) {
                            showRecordingAsk = true
                        }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                            isQuestionFocused = true
                        }
                    } label: {
                        Image(systemName: "magnifyingglass")
                    }
                    .accessibilityLabel("Ask About This Recording")
                }
                if recording.isSessionFolder && recording.hasAudio && !recording.hasVideo {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            playbackTask?.cancel()
                            ticker?.cancel()
                            player?.stop()
                            playing = false
                            dismiss()
                            store.continueRecording(recording)
                        } label: {
                            Image(systemName: "mic.badge.plus")
                        }
                        .disabled(store.capture.isRecording || store.capture.isFinalizing || store.capture.isStarting)
                        .accessibilityLabel("Continue Recording")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                if recording.hasVideo || recording.hasAudio {
                    Menu {
                        if recording.hasVideo && FileManager.default.fileExists(atPath: recording.videoURL.path) {
                            ShareLink(item: recording.videoURL) {
                                Label("Share Video", systemImage: "video")
                            }
                        }
                        if recording.hasAudio && FileManager.default.fileExists(atPath: recording.audioURL.path) {
                            ShareLink(item: recording.audioURL) {
                                Label("Share Audio", systemImage: "waveform")
                            }
                        }
                        if !fullText.isEmpty {
                            ShareLink(item: fullText) {
                                Label("Share Transcript", systemImage: "doc.text")
                            }
                        }
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                    }
                } else if !fullText.isEmpty {
                    ShareLink(item: fullText) {
                        Image(systemName: "square.and.arrow.up")
                    }
                }
            }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if showRecordingAsk {
                VStack(spacing: 0) {
                    Divider().opacity(0.45)
                    recordingAskComposer
                }
                .background(Color(.systemGroupedBackground))
                .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if recording.hasAudio && (!recording.hasVideo || videoPlaybackFailed) {
                audioDeck
            }
        }
        .sheet(isPresented: $showNotesSheet) {
            IOSMeetingNotesSheet(recording: recording, transcript: fullText)
        }
        .task(id: recording.id) {
            let loaded = await store.loadDetail(for: recording)
            fullText = loaded.text
            segments = loaded.segments
            loadingText = false
            videoPlaybackFailed = false
            if recording.hasVideo {
                await prepareVideoPlayer()
            }
        }
        .sheet(isPresented: $showTagSheet) {
            IOSTagPickerSheet(store: store, recording: recording, currentTag: currentTag)
        }
        .onChange(of: store.libraryRevision) { _, _ in
            if !store.recordings.contains(where: { $0.id == recording.id }) {
                playbackTask?.cancel()
                playbackTask = nil
                ticker?.cancel()
                player?.stop()
                videoPlayer?.pause()
                showNotesSheet = false
                showTagSheet = false
                dismiss()
            }
        }
        .onDisappear {
            playbackTask?.cancel()
            playbackTask = nil
            ticker?.cancel()
            player?.stop()
            if let obs = videoTimeObserver {
                videoPlayer?.removeTimeObserver(obs)
                videoTimeObserver = nil
            }
            videoPlayer?.pause()
        }
    }

    private func prepareVideoPlayer() async {
        videoSyncing = true
        defer { videoSyncing = false }
        let segManifestURL = recording.directory.appendingPathComponent("video_segments.json")
        _ = await IOSRecorderStore.hydrateUbiquitousFile(segManifestURL)
        let videoSegments = RecordingStorage.loadVideoSegments(in: recording.directory)

        if !store.capture.isRecording {
            try? AVAudioSession.sharedInstance().setCategory(.playback)
            try? AVAudioSession.sharedInstance().setActive(true)
        }

        let playerItem: AVPlayerItem?
        if !videoSegments.isEmpty && recording.hasAudio {
            // Multi-segment or toggled Mac screen recording: compose continuous M4A audio + timed MOV segments.
            let audioReady = await IOSRecorderStore.hydrateUbiquitousFile(recording.audioURL)
            for seg in videoSegments {
                _ = await IOSRecorderStore.hydrateUbiquitousFile(recording.directory.appendingPathComponent(seg.file))
            }
            if audioReady, !Task.isCancelled,
               let comp = await RecordingStorage.buildSegmentedComposition(
                   audioURL: recording.audioURL,
                   segments: videoSegments,
                   dirURL: recording.directory
               ) {
                playerItem = AVPlayerItem(asset: comp)
            } else {
                playerItem = nil
            }
        } else {
            let ready = await IOSRecorderStore.hydrateUbiquitousFile(recording.videoURL)
            guard ready, !Task.isCancelled else {
                if !Task.isCancelled { videoPlaybackFailed = true }
                return
            }
            var asset = AVURLAsset(url: URL(fileURLWithPath: recording.videoURL.path))
            var playable = (try? await asset.load(.isPlayable)) ?? false
            if !playable {
                // Brief retry in case APFS is still finalizing the hydrated iCloud file.
                for _ in 0..<5 where !playable && !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(250))
                    asset = AVURLAsset(url: URL(fileURLWithPath: recording.videoURL.path))
                    playable = (try? await asset.load(.isPlayable)) ?? false
                }
            }
            playerItem = playable ? AVPlayerItem(asset: asset) : nil
        }

        guard let item = playerItem, !Task.isCancelled else {
            if !Task.isCancelled { videoPlaybackFailed = true }
            return
        }
        videoPlaybackFailed = false
        let vp = AVPlayer(playerItem: item)
        if let obs = videoTimeObserver {
            videoPlayer?.removeTimeObserver(obs)
            videoTimeObserver = nil
        }
        videoTimeObserver = vp.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.1, preferredTimescale: 600), queue: .main) { time in
            let sec = time.seconds
            let isPlayingNow = (vp.timeControlStatus == .playing)
            Task { @MainActor in
                if sec.isFinite && sec >= 0 { currentTime = sec }
                playing = isPlayingNow
            }
        }
        videoPlayer = vp
        // Only auto-play if the user explicitly tapped a timestamp while downloading (and never while recording).
        if let seekT = pendingVideoSeek {
            pendingVideoSeek = nil
            await vp.seek(to: CMTime(seconds: max(0, seekT), preferredTimescale: 600))
            if !store.capture.isRecording {
                vp.play()
            }
        }
    }

    private var recordingAskComposer: some View {
        let canSend = !recordingQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return HStack(alignment: .bottom, spacing: 8) {
            TextField("", text: $recordingQuery, prompt: Text("Ask about this recording…").foregroundStyle(.secondary), axis: .vertical)
                .lineLimit(1...3)
                .focused($isQuestionFocused)
                .submitLabel(.send)
                .onSubmit { submitRecordingQuestion() }
                .onChange(of: recordingQuery) { oldValue, newValue in
                    if newValue.count == oldValue.count + 1,
                       newValue.filter({ $0 == "\n" }).count == oldValue.filter({ $0 == "\n" }).count + 1 {
                        let cleaned = oldValue.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !cleaned.isEmpty {
                            recordingQuery = cleaned
                            submitRecordingQuestion()
                        } else {
                            recordingQuery = oldValue
                        }
                    }
                }
                .padding(.leading, 14)
                .padding(.vertical, 9)

            Button {
                submitRecordingQuestion()
            } label: {
                Image(systemName: "arrow.up")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 28, height: 28)
                    .background(canSend ? Color.imagineAccent : Color(.tertiaryLabel), in: Circle())
            }
            .disabled(!canSend)
            .padding(.trailing, 5)
            .padding(.bottom, 5)
            .animation(.easeInOut(duration: 0.14), value: canSend)
        }
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(isQuestionFocused ? Color.imagineAccent.opacity(0.75) : Color(.separator), lineWidth: isQuestionFocused ? 1.25 : 0.75)
        )
        .shadow(color: Color.black.opacity(0.08), radius: 8, x: 0, y: 2)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func submitRecordingQuestion() {
        let q = recordingQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        recordingQuery = ""
        isQuestionFocused = false
        showRecordingAsk = false
        playbackTask?.cancel()
        ticker?.cancel()
        player?.stop()
        videoPlayer?.pause()
        playing = false
        dismiss()
        store.askAboutRecording(recording, query: q)
    }

    private var audioDeck: some View {
        VStack(spacing: 8) {
            Slider(value: Binding(get: { currentTime }, set: { currentTime = $0; player?.currentTime = $0 }), in: 0...max(1, duration)).tint(.imagineAccent)
            HStack {
                Text(String(format: "%d:%02d", max(0, Int(currentTime)) / 60, max(0, Int(currentTime)) % 60))
                    .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                Spacer()
                HStack(spacing: 24) {
                    Button { skip(-5) } label: { Image(systemName: "gobackward.5").font(.title3) }
                    Button { togglePlay() } label: {
                        if audioSyncing {
                            ProgressView().tint(.imagineAccent).frame(width: 40, height: 40)
                        } else {
                            Image(systemName: playing ? "pause.circle.fill" : "play.circle.fill").font(.system(size: 40)).foregroundStyle(.imagineAccent)
                        }
                    }
                    Button { skip(5) } label: { Image(systemName: "goforward.5").font(.title3) }
                }
                .foregroundStyle(.primary)
                Spacer()
                Button { cycleRate() } label: {
                    Text(playbackRate == 1.0 ? "1×" : (playbackRate == 1.25 ? "1.25×" : (playbackRate == 1.5 ? "1.5×" : "2×")))
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(Color(.tertiarySystemFill), in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(.primary.opacity(0.08)))
        .shadow(color: .black.opacity(0.14), radius: 12, y: 4)
        .padding(.horizontal, 12).padding(.bottom, 6)
    }

    private func ensurePlayer() -> AVAudioPlayer? {
        if let p = player { return p }
        guard !store.capture.isRecording else { return nil }
        let fm = FileManager.default
        if !fm.fileExists(atPath: recording.audioURL.path) {
            let stub = recording.directory.appendingPathComponent(".recording.m4a.icloud")
            if fm.fileExists(atPath: stub.path) { try? fm.startDownloadingUbiquitousItem(at: stub) }
            return nil
        }
        try? AVAudioSession.sharedInstance().setCategory(.playback)
        try? AVAudioSession.sharedInstance().setActive(true)
        guard let p = try? AVAudioPlayer(contentsOf: recording.audioURL) else { return nil }
        p.enableRate = true; p.rate = playbackRate; p.prepareToPlay()
        player = p; duration = p.duration
        return p
    }

    private func highlightedText(for seg: IOSSegment, isActive: Bool) -> Text {
        guard !seg.words.isEmpty else {
            return Text(seg.text)
        }
        var activeIdx: Int?
        if isActive {
            for i in seg.words.indices {
                let nextT = i + 1 < seg.words.count ? seg.words[i + 1].t : .infinity
                if currentTime >= seg.words[i].t && currentTime < nextT {
                    activeIdx = i
                    break
                }
            }
        }
        let interactive = recording.hasAudio || recording.hasVideo
        var attributed = AttributedString()
        for (i, word) in seg.words.enumerated() {
            if i > 0 { attributed.append(AttributedString(" ")) }
            var piece = AttributedString(word.w)
            if interactive, let url = URL(string: String(format: "recordseek://%.3f", max(0, word.t))) {
                piece.link = url
                piece.foregroundColor = .primary
            }
            if i == activeIdx {
                piece.foregroundColor = .white
                piece.backgroundColor = Color.imagineAccent
                piece.font = .body.weight(.semibold)
            }
            attributed.append(piece)
        }
        return Text(attributed)
    }

    private func startTicker() {
        ticker?.cancel()
        ticker = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard let p = player else { break }
                currentTime = p.currentTime
                if !p.isPlaying { playing = false; break }
            }
        }
    }

    private func ensurePlayerWithRetry() async -> AVAudioPlayer? {
        for _ in 0..<6 {
            if let p = ensurePlayer() { return p }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return nil
    }

    private func togglePlay() {
        guard !store.capture.isRecording else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        if let p = player {
            if p.isPlaying { p.pause(); playing = false; ticker?.cancel() }
            else { p.rate = playbackRate; p.play(); playing = true; startTicker() }
            return
        }
        guard !audioSyncing else { return }
        audioSyncing = true
        playbackTask?.cancel()
        playbackTask = Task {
            defer { audioSyncing = false }
            guard await IOSRecorderStore.hydrateUbiquitousFile(recording.audioURL), !Task.isCancelled else { return }
            guard let p = await ensurePlayerWithRetry(), !Task.isCancelled else { return }
            p.rate = playbackRate; p.play(); playing = true; startTicker()
        }
    }

    private func seekAndPlay(_ t: Double) {
        guard !store.capture.isRecording else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        if recording.hasVideo && !videoPlaybackFailed {
            if let vp = videoPlayer {
                vp.seek(to: CMTime(seconds: max(0, t), preferredTimescale: 600))
                vp.play()
            } else {
                pendingVideoSeek = t
                if !videoSyncing {
                    playbackTask?.cancel()
                    playbackTask = Task { await prepareVideoPlayer() }
                }
            }
            return
        }
        if let p = player {
            p.currentTime = max(0, min(p.duration, t)); currentTime = p.currentTime
            p.rate = playbackRate; p.play(); playing = true; startTicker()
            return
        }
        if audioSyncing {
            pendingAudioSeek = t
            return
        }
        pendingAudioSeek = t
        audioSyncing = true
        playbackTask?.cancel()
        playbackTask = Task {
            defer { audioSyncing = false }
            guard await IOSRecorderStore.hydrateUbiquitousFile(recording.audioURL), !Task.isCancelled else { return }
            guard let p = await ensurePlayerWithRetry(), !Task.isCancelled else { return }
            let target = pendingAudioSeek ?? t
            pendingAudioSeek = nil
            p.currentTime = max(0, min(p.duration, target)); currentTime = p.currentTime
            if !store.capture.isRecording {
                p.rate = playbackRate; p.play(); playing = true; startTicker()
            }
        }
    }

    private func skip(_ delta: Double) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        if let p = player {
            p.currentTime = max(0, min(p.duration, p.currentTime + delta))
            currentTime = p.currentTime
        } else {
            togglePlay()
        }
    }

    private func cycleRate() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        let rates: [Float] = [1.0, 1.25, 1.5, 2.0]
        playbackRate = rates[((rates.firstIndex(of: playbackRate) ?? 0) + 1) % rates.count]
        player?.rate = playbackRate
    }
}

// MARK: - Data Sovereignty Philosophy Sheet

struct IOSDataSovereigntySheet: View {
    @Environment(\.dismiss) private var dismiss
    private let pillars = DataSovereigntyPillar.pillars(gpuLabel: "your device's GPU")

    var body: some View {
        NavigationStack {
            ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(Color.green)
                            .frame(width: 6, height: 6)
                        Text("ON-DEVICE BY DESIGN")
                            .font(.caption2.weight(.semibold))
                            .tracking(0.6)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3)
                    .background(Color.green.opacity(0.14), in: Capsule())

                    Text("Own Your Data & Intelligence")
                        .font(.title3.weight(.bold))

                    Text("Your voice, notes, and intelligence belong strictly to you, never locked behind a login or cloud.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                VStack(spacing: 8) {
                    ForEach(pillars, id: \.title) { p in
                        HStack(alignment: .top, spacing: 11) {
                            Image(systemName: p.icon)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(p.color)
                                .frame(width: 30, height: 30)
                                .background(p.color.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                            VStack(alignment: .leading, spacing: 2) {
                                Text(p.title)
                                    .font(.footnote.weight(.semibold))
                                Text(LocalizedStringKey(p.detail))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .tint(.imagineAccent)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                }

                VStack(spacing: 8) {
                    if let macURL = URL(string: "https://github.com/anusheel/record/releases/latest/download/Imagine-Recall-macOS.dmg") {
                        Link(destination: macURL) {
                            HStack(spacing: 10) {
                                Image(systemName: "laptopcomputer")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(.imagineAccent)
                                    .frame(width: 28, height: 28)
                                    .background(Color.imagineAccent.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Download Mac App (.dmg)")
                                        .font(.footnote.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    Text("Apple-notarized macOS installer for Live Insights from local Mail & Notes (or brew install --cask anusheel/tap/imagine-recall).")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .multilineTextAlignment(.leading)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                Spacer(minLength: 0)
                                Image(systemName: "arrow.up.right")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                    }

                    if let url = URL(string: "https://github.com/anusheel/record") {
                        Link(destination: url) {
                            HStack {
                                Image(systemName: "chevron.left.forwardslash.chevron.right")
                                    .font(.footnote.weight(.semibold))
                                Text("View Open-Source Code on GitHub")
                                    .font(.footnote.weight(.semibold))
                                Spacer()
                                Image(systemName: "arrow.up.right")
                                    .font(.caption2.weight(.semibold))
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                            .background(Color.imagineAccent, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                    }
                }
            }
            .padding(16)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Data Sovereignty")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }
}

// MARK: - Live Insights Settings Sheet

struct IOSMeetingNotesSheet: View {
    let recording: IOSRecording
    let transcript: String
    @Environment(\.dismiss) private var dismiss

    @State private var showPromptEditor = false
    @State private var draftPrompt = ""
    @State private var summaryText: String = ""
    @State private var userNotesText: String = ""
    @State private var isGenerating = false
    @State private var copied = false
    @State private var genTask: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 8) {
                        Button {
                            draftPrompt = MeetingSummaryGenerator.activePrompt
                            showPromptEditor = true
                        } label: {
                            Label("Prompt", systemImage: "slider.horizontal.3")
                                .font(.footnote.weight(.semibold))
                                .lineLimit(1)
                                .foregroundStyle(MeetingSummaryGenerator.hasCustomPrompt ? Color.imagineAccent : Color.primary)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 8)
                                .background(
                                    MeetingSummaryGenerator.hasCustomPrompt
                                        ? Color.imagineAccent.opacity(0.12)
                                        : Color(.secondarySystemGroupedBackground),
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                                )
                        }
                        .buttonStyle(.plain)
                        .fixedSize()

                        Button {
                            generate(force: true)
                        } label: {
                            Label("Regenerate", systemImage: "arrow.clockwise")
                                .font(.footnote.weight(.semibold))
                                .lineLimit(1)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 8)
                                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .fixedSize()
                        .disabled(isGenerating)

                        Spacer()

                        Button {
                            RichTextPasteboard.copyMarkdown(summaryText)
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            copied = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                        } label: {
                            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(copied ? Color.white : Color.imagineAccent)
                                .frame(width: 34, height: 34)
                                .background(
                                    copied ? Color.imagineAccent : Color.imagineAccent.opacity(0.12),
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                                )
                        }
                        .buttonStyle(.plain)
                        .disabled(summaryText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityLabel(copied ? "Copied Summary" : "Copy Summary")
                    }

                    if isGenerating {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("Synthesizing crisp notes on-device…")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 12)
                    } else if !summaryText.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(Array(summaryText.components(separatedBy: "\n").enumerated()), id: \.offset) { _, line in
                                let trimmed = line.trimmingCharacters(in: .whitespaces)
                                if trimmed.isEmpty {
                                    Spacer().frame(height: 4)
                                } else if trimmed.hasPrefix("## ") {
                                    Text(String(trimmed.dropFirst(3)))
                                        .font(.subheadline.weight(.semibold))
                                        .padding(.top, 6)
                                } else if trimmed.hasPrefix("# ") {
                                    Text(String(trimmed.dropFirst(2)))
                                        .font(.headline)
                                        .padding(.top, 4)
                                } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("• ") || trimmed.hasPrefix("◦ ") {
                                    let isSub = line.hasPrefix("  ") || line.hasPrefix("\t")
                                    let bulletBody = MeetingSummaryGenerator.stripLeadingBulletMarkers(trimmed)
                                    HStack(alignment: .top, spacing: 7) {
                                        Text(isSub ? "◦" : "•")
                                            .font(.subheadline.weight(.bold))
                                            .foregroundStyle(isSub ? AnyShapeStyle(.secondary) : AnyShapeStyle(Color.imagineAccent))
                                        Text(LocalizedStringKey(bulletBody))
                                            .font(.subheadline)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                    .padding(.leading, isSub ? 16 : 0)
                                } else {
                                    Text(LocalizedStringKey(trimmed))
                                        .font(.subheadline)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    } else {
                        Text("No summary yet. Tap Regenerate to synthesize notes on-device.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Label("My Scratchpad Notes", systemImage: "pencil.line")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("Blended on Regenerate")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                        ZStack(alignment: .topLeading) {
                            TextEditor(text: Binding(
                                get: { userNotesText },
                                set: { newVal in
                                    userNotesText = newVal
                                    MeetingSummaryGenerator.writeUserNotes(newVal, in: recording.directory)
                                }
                            ))
                            .font(.subheadline)
                            .scrollContentBackground(.hidden)
                            .frame(minHeight: 90)
                            .padding(8)
                            if userNotesText.isEmpty {
                                Text("Add key points, names, or follow-ups…")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                                    .padding(.horizontal, 13)
                                    .padding(.vertical, 12)
                                    .allowsHitTesting(false)
                            }
                        }
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                }
                .padding(16)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Notes & Summary")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
            .onAppear {
                userNotesText = MeetingSummaryGenerator.readUserNotes(in: recording.directory)
                if let existing = MeetingSummaryGenerator.readSummary(in: recording.directory, fallbackMarkdown: transcript) {
                    summaryText = existing
                } else {
                    generate(force: false)
                }
            }
            .onDisappear { genTask?.cancel() }
            .sheet(isPresented: $showPromptEditor) {
                NavigationStack {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Customize how on-device AI structures your meeting notes.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        TextEditor(text: $draftPrompt)
                            .font(.subheadline)
                            .scrollContentBackground(.hidden)
                            .padding(10)
                            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .padding(16)
                    .background(Color(.systemGroupedBackground))
                    .navigationTitle("Summary Prompt")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) {
                            Button("Reset") {
                                draftPrompt = MeetingSummaryGenerator.defaultPrompt
                                MeetingSummaryGenerator.saveCustomPrompt("")
                            }
                        }
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("Save") {
                                MeetingSummaryGenerator.saveCustomPrompt(draftPrompt)
                                showPromptEditor = false
                                generate(force: true)
                            }
                            .fontWeight(.semibold)
                        }
                    }
                }
                .presentationDetents([.medium, .large])
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    private func generate(force: Bool) {
        genTask?.cancel()
        isGenerating = true
        let dir = recording.directory
        let tr = transcript
        let notes = userNotesText
        genTask = Task {
            let result = await MeetingSummaryGenerator.generateAndSave(
                transcript: tr,
                userNotes: notes,
                in: dir,
                force: force
            )
            guard !Task.isCancelled else { return }
            await MainActor.run {
                if let result { summaryText = result }
                isGenerating = false
            }
        }
    }
}

struct IOSLiveInsightsSheet: View {
    @Bindable var store: IOSRecorderStore
    @Environment(\.dismiss) private var dismiss
    @State private var calStatus: EKAuthorizationStatus = EKEventStore.authorizationStatus(for: .event)
    @State private var macPacket: (synced: Bool, itemCount: Int) = (false, 0)
    @State private var requestingCal = false
    @State private var isSwipingHorizontal = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Toggle(isOn: $store.liveInsightsEnabled) {
                        Label {
                            Text("Live Insights")
                                .font(.body.weight(.medium))
                        } icon: {
                            Image(systemName: "sparkles")
                                .foregroundStyle(.imagineAccent)
                        }
                    }
                    .tint(.imagineAccent)
                } footer: {
                    Text("Surfaces relevant emails, notes, calendar events, and past recordings on-device while you record. Cards appear between the timer and live transcript.")
                }

                Section {
                    HStack(spacing: 12) {
                        Image(systemName: "calendar")
                            .foregroundStyle(.red)
                            .frame(width: 24)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("iOS Calendar")
                                .font(.subheadline.weight(.medium))
                            Text(calStatus == .fullAccess
                                 ? (store.useIOSCalendarInsights ? "Connected" : "Disconnected")
                                 : "Optional local calendar access")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if calStatus == .fullAccess {
                            Toggle("", isOn: $store.useIOSCalendarInsights)
                                .labelsHidden()
                                .tint(.imagineAccent)
                                .disabled(!store.liveInsightsEnabled)
                        } else if calStatus == .denied || calStatus == .restricted {
                            Button("Settings") {
                                if let url = URL(string: UIApplication.openSettingsURLString) {
                                    UIApplication.shared.open(url)
                                }
                            }
                            .font(.caption.weight(.semibold))
                            .buttonStyle(.bordered)
                            .tint(.imagineAccent)
                        } else {
                            Button(requestingCal ? "Allowing…" : "Allow") {
                                requestingCal = true
                                Task {
                                    let evStore = EKEventStore()
                                    let granted = (try? await evStore.requestFullAccessToEvents()) ?? false
                                    calStatus = EKEventStore.authorizationStatus(for: .event)
                                    if granted { store.useIOSCalendarInsights = true }
                                    requestingCal = false
                                }
                            }
                            .font(.caption.weight(.semibold))
                            .buttonStyle(.borderedProminent)
                            .tint(.imagineAccent)
                            .disabled(requestingCal || !store.liveInsightsEnabled)
                        }
                    }

                    HStack(spacing: 12) {
                        Image(systemName: "laptopcomputer")
                            .foregroundStyle(.blue)
                            .frame(width: 24)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Mac Mail, Notes & Calendar")
                                .font(.subheadline.weight(.medium))
                            Text(macPacket.synced
                                 ? (store.useMacContextInsights ? "\(macPacket.itemCount) items synced via iCloud" : "Disconnected")
                                 : "Install on your Mac and enable Insights to start seeing insights on iOS")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if !macPacket.synced, let dmgURL = URL(string: "https://github.com/anusheel/record/releases/latest/download/Imagine-Recall-macOS.dmg") {
                                Link(destination: dmgURL) {
                                    Label("Download Mac App (.dmg)", systemImage: "arrow.down.circle")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.imagineAccent)
                                }
                                .padding(.top, 2)
                            }
                        }
                        Spacer()
                        Toggle("", isOn: $store.useMacContextInsights)
                            .labelsHidden()
                            .tint(.imagineAccent)
                            .disabled(!store.liveInsightsEnabled)
                    }

                    HStack(spacing: 12) {
                        Image(systemName: "waveform")
                            .foregroundStyle(.imagineAccent)
                            .frame(width: 24)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Past Recordings")
                                .font(.subheadline.weight(.medium))
                            Text(store.usePastRecordingsInsights ? "\(store.recordings.count) synced transcripts ready" : "Disconnected")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Toggle("", isOn: $store.usePastRecordingsInsights)
                            .labelsHidden()
                            .tint(.imagineAccent)
                            .disabled(!store.liveInsightsEnabled)
                    }
                } header: {
                    Text("On-Device Sources")
                } footer: {
                    if calStatus == .fullAccess {
                        Button("Manage OS Permissions in iOS Settings") {
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(url)
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.imagineAccent)
                        .padding(.top, 4)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Live Insights")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
            .task {
                calStatus = EKEventStore.authorizationStatus(for: .event)
                macPacket = await store.loadMacInsightsPacketStatus()
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

// MARK: - Swipeable Live Insights Pane (with Sample Animation Preview)

struct IOSLiveInsightsPane: View {
    @Bindable var store: IOSRecorderStore
    let capture: IOSCaptureState
    let onBack: () -> Void
    let onOpenSettings: () -> Void
    let onSelectInsight: (IOSCallInsight) -> Void

    @State private var calStatus: EKAuthorizationStatus = EKEventStore.authorizationStatus(for: .event)
    @State private var macPacket: (synced: Bool, itemCount: Int) = (false, 0)
    @State private var requestingCal = false
    @State private var isSwipingHorizontal = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                if !capture.liveInsights.isEmpty {
                    Button(action: onOpenSettings) {
                        Image(systemName: "slider.horizontal.3")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 32, height: 32)
                            .background(Color(.secondarySystemGroupedBackground), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Live Insights Settings")
                } else {
                    Color.clear.frame(width: 64, height: 32)
                }

                Spacer()

                HStack(spacing: 5) {
                    Image(systemName: "sparkles")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.imagineAccent)
                    Text("Live Insights")
                        .font(.headline)
                }

                Spacer()

                Button(action: onBack) {
                    HStack(spacing: 4) {
                        Text("Record")
                            .font(.subheadline.weight(.medium))
                        Image(systemName: "chevron.right")
                            .font(.subheadline.weight(.semibold))
                    }
                    .foregroundStyle(.imagineAccent)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(Color(.systemGroupedBackground))

            Divider().opacity(0.5)

            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    if !capture.liveInsights.isEmpty {
                        ForEach(capture.liveInsights) { card in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 6) {
                                    Text(card.source)
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.imagineAccent)
                                        .padding(.horizontal, 7).padding(.vertical, 2)
                                        .background(Color.imagineAccent.opacity(0.14), in: Capsule())
                                    if let d = card.dateLabel, !d.isEmpty {
                                        Text(d)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.tertiary)
                                }
                                Text(card.title)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .multilineTextAlignment(.leading)
                                Text(card.detail)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.leading)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(14)
                            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.imagineAccent.opacity(0.25), lineWidth: 0.75))
                            .contentShape(Rectangle())
                            .onTapGesture {
                                guard !isSwipingHorizontal else { return }
                                onSelectInsight(card)
                            }
                        }
                    } else {
                        IOSLiveInsightsSampleAnimation()

                        // Inline Live Insights master toggle + all On-Device Sources right on this page
                        VStack(spacing: 12) {
                            Toggle(isOn: $store.liveInsightsEnabled) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Enable Live Insights")
                                        .font(.subheadline.weight(.semibold))
                                    Text("Surface matching emails, notes, calendar events, and past calls on-device while recording.")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .tint(.imagineAccent)

                            Divider()

                            // iOS Calendar
                            HStack(spacing: 12) {
                                Image(systemName: "calendar")
                                    .foregroundStyle(.red)
                                    .frame(width: 22)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("iOS Calendar")
                                        .font(.subheadline.weight(.medium))
                                    Text(calStatus == .fullAccess
                                         ? (store.useIOSCalendarInsights ? "Connected" : "Disconnected")
                                         : "Optional local calendar access")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if calStatus == .fullAccess {
                                    Toggle("", isOn: $store.useIOSCalendarInsights)
                                        .labelsHidden()
                                        .tint(.imagineAccent)
                                        .disabled(!store.liveInsightsEnabled)
                                } else if calStatus == .denied || calStatus == .restricted {
                                    Button("Settings") {
                                        if let url = URL(string: UIApplication.openSettingsURLString) {
                                            UIApplication.shared.open(url)
                                        }
                                    }
                                    .font(.caption.weight(.semibold))
                                    .buttonStyle(.bordered)
                                    .tint(.imagineAccent)
                                } else {
                                    Button(requestingCal ? "Allowing…" : "Allow") {
                                        requestingCal = true
                                        Task {
                                            let evStore = EKEventStore()
                                            let granted = (try? await evStore.requestFullAccessToEvents()) ?? false
                                            calStatus = EKEventStore.authorizationStatus(for: .event)
                                            if granted { store.useIOSCalendarInsights = true }
                                            requestingCal = false
                                        }
                                    }
                                    .font(.caption.weight(.semibold))
                                    .buttonStyle(.borderedProminent)
                                    .tint(.imagineAccent)
                                    .disabled(requestingCal || !store.liveInsightsEnabled)
                                }
                            }

                            Divider()

                            // Mac Mail, Notes & Calendar
                            HStack(spacing: 12) {
                                Image(systemName: "laptopcomputer")
                                    .foregroundStyle(.blue)
                                    .frame(width: 22)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Mac Mail, Notes & Calendar")
                                        .font(.subheadline.weight(.medium))
                                    Text(macPacket.synced
                                         ? (store.useMacContextInsights ? "\(macPacket.itemCount) items synced via iCloud" : "Disconnected")
                                         : "Install on your Mac and enable Insights to start seeing insights on iOS")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    if !macPacket.synced, let dmgURL = URL(string: "https://github.com/anusheel/record/releases/latest/download/Imagine-Recall-macOS.dmg") {
                                        Link(destination: dmgURL) {
                                            Label("Download Mac App (.dmg)", systemImage: "arrow.down.circle")
                                                .font(.caption2.weight(.semibold))
                                                .foregroundStyle(.imagineAccent)
                                        }
                                        .padding(.top, 2)
                                    }
                                }
                                Spacer()
                                Toggle("", isOn: $store.useMacContextInsights)
                                    .labelsHidden()
                                    .tint(.imagineAccent)
                                    .disabled(!store.liveInsightsEnabled)
                            }

                            Divider()

                            // Past Recordings
                            HStack(spacing: 12) {
                                Image(systemName: "waveform")
                                    .foregroundStyle(.imagineAccent)
                                    .frame(width: 22)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Past Recordings")
                                        .font(.subheadline.weight(.medium))
                                    Text(store.usePastRecordingsInsights ? "\(store.recordings.count) synced transcripts ready" : "Disconnected")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Toggle("", isOn: $store.usePastRecordingsInsights)
                                    .labelsHidden()
                                    .tint(.imagineAccent)
                                    .disabled(!store.liveInsightsEnabled)
                            }
                        }
                        .padding(14)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }

                    HStack(spacing: 6) {
                        Image(systemName: "hand.draw")
                            .font(.caption2)
                        Text("Swipe left anytime to return to Record")
                            .font(.caption)
                    }
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.top, 10)
                }
                .padding(.horizontal, 16)
                .padding(.top, 18)
                .padding(.bottom, 20)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemGroupedBackground))
        .task {
            calStatus = EKEventStore.authorizationStatus(for: .event)
            macPacket = await store.loadMacInsightsPacketStatus()
        }
        .simultaneousGesture(
            DragGesture(minimumDistance: 16, coordinateSpace: .local)
                .onChanged { value in
                    let dx = value.translation.width
                    let dy = value.translation.height
                    if abs(dx) > 14 && abs(dx) > abs(dy) * 1.2 {
                        isSwipingHorizontal = true
                    }
                }
                .onEnded { value in
                    let dx = value.translation.width
                    let dy = value.translation.height
                    if (dx < -45 || dx > 55) && abs(dx) > abs(dy) * 1.4 {
                        onBack()
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                        isSwipingHorizontal = false
                    }
                }
        )
    }
}

private struct IOSLiveInsightsSampleAnimation: View {
    private struct SampleCard: Identifiable {
        let id: Int
        let source: String
        let icon: String
        let tint: Color
        let speech: String
        let title: String
        let detail: String
        let meta: String
    }

    private let samples: [SampleCard] = [
        SampleCard(
            id: 0,
            source: "Mail",
            icon: "envelope.fill",
            tint: .imagineAccent,
            speech: "\"…did Maya send over the updated Q3 launch timeline yet?\"",
            title: "Re: Q3 Launch Timeline",
            detail: "Maya pushed beta freeze to Oct 18 and asked for sign-off on pricing.",
            meta: "2 days ago · Maya Lin"
        ),
        SampleCard(
            id: 1,
            source: "Calendar",
            icon: "calendar",
            tint: .red,
            speech: "\"…we should sync with Alex before the board prep session…\"",
            title: "Board Deck Dry Run",
            detail: "Tomorrow 2:00 PM with Alex Rivera · Conference Room B",
            meta: "Tomorrow · Calendar"
        ),
        SampleCard(
            id: 2,
            source: "Past Call",
            icon: "waveform",
            tint: .indigo,
            speech: "\"…what did we agree on for the enterprise pilot scope?\"",
            title: "Enterprise Pilot Kickoff",
            detail: "Agreed on 30-day pilot with 25 seats and weekly Friday check-ins.",
            meta: "Last week · Past Recording"
        ),
    ]

    @State private var step = 0

    var body: some View {
        let active = samples[step % samples.count]
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 6) {
                Text("SAMPLE ANIMATION")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.indigo)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.indigo.opacity(0.14), in: Capsule())
                Text("Example preview only")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                HStack(spacing: 4) {
                    ForEach(samples.indices, id: \.self) { idx in
                        Circle()
                            .fill(idx == step % samples.count ? Color.imagineAccent : Color(.tertiaryLabel))
                            .frame(width: 5, height: 5)
                    }
                }
            }

            // Simulated live speech bubble
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(Color.red.opacity(0.85))
                        .frame(width: 6, height: 6)
                    Text("LIVE TRANSCRIPT")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.secondary)
                }
                Text(active.speech)
                    .font(.footnote)
                    .italic()
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .id("speech-\(active.id)")
                    .transition(.opacity)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

            // Animated sample insight card
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Label(active.source, systemImage: active.icon)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(active.tint)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(active.tint.opacity(0.14), in: Capsule())
                    Text(active.meta)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Text(active.title)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.primary)
                Text(active.detail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .background(Color(.systemBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(active.tint.opacity(0.32), lineWidth: 1)
            )
            .id("card-\(active.id)")
            .transition(.asymmetric(
                insertion: .move(edge: .bottom).combined(with: .opacity),
                removal: .opacity
            ))
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color(.separator).opacity(0.35), lineWidth: 0.5)
        )
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3.0))
                guard !Task.isCancelled else { break }
                withAnimation(.spring(response: 0.42, dampingFraction: 0.84)) {
                    step = (step + 1) % samples.count
                }
            }
        }
    }
}
