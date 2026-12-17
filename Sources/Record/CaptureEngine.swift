@preconcurrency import AVFoundation
import CoreAudio
@preconcurrency import CoreMedia
import Foundation
import os
@preconcurrency import ScreenCaptureKit

enum CaptureError: LocalizedError {
    case microphoneDenied
    case noDisplayFound
    case alreadyRunning
    case recordingFinalizeTimedOut
    case audioTapFailed(OSStatus)

    var errorDescription: String? {
        switch self {
        case .microphoneDenied:
            return "Microphone access is denied. Enable Record in System Settings → Privacy & Security → Microphone."
        case .noDisplayFound:
            return "No active display found for ScreenCaptureKit."
        case .alreadyRunning:
            return "A recording session is already in progress."
        case .recordingFinalizeTimedOut:
            return "Screen recording timed out while finalizing recording.mov."
        case .audioTapFailed(let status):
            return "System audio capture failed (OSStatus \(status)). Enable Record in System Settings → Privacy & Security → Screen & System Audio Recording → System Audio Recording Only."
        }
    }
}

/// Resamples arbitrary ScreenCaptureKit CMSampleBuffers (speakers, AirPods HFP/A2DP, mono/stereo) to 16 kHz mono Float.
private final class PCM16kResampler {
    static let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false
    )!

    private var lastFormat: AVAudioFormat?
    private var converter: AVAudioConverter?

    func convert(_ sampleBuffer: CMSampleBuffer) -> [Float] {
        guard CMSampleBufferIsValid(sampleBuffer),
              CMSampleBufferDataIsReady(sampleBuffer),
              let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc)
        else { return [] }

        let frameCount = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
        guard frameCount > 0 else { return [] }

        var asbd = asbdPtr.pointee
        guard let inFormat = AVAudioFormat(streamDescription: &asbd),
              let inBuffer = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: frameCount)
        else { return [] }
        inBuffer.frameLength = frameCount

        let copyStatus = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer,
            at: 0,
            frameCount: Int32(frameCount),
            into: inBuffer.mutableAudioBufferList
        )
        guard copyStatus == noErr else { return [] }
        return convert(inBuffer)
    }

    func convert(_ inBuffer: AVAudioPCMBuffer) -> [Float] {
        let inFormat = inBuffer.format
        let frameCount = inBuffer.frameLength
        guard frameCount > 0 else { return [] }

        var output: [Float] = []
        if converter != nil && lastFormat != inFormat {
            output.append(contentsOf: drain())
        }
        if converter == nil || lastFormat != inFormat {
            converter = AVAudioConverter(from: inFormat, to: Self.targetFormat)
            converter?.downmix = true
            lastFormat = inFormat
        }
        guard let converter else { return output }

        let ratio = Self.targetFormat.sampleRate / inFormat.sampleRate
        guard inFormat.sampleRate > 0, ratio.isFinite, ratio > 0 else { return output }
        let outCap = AVAudioFrameCount(ceil(Double(frameCount) * ratio)) + 32
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: Self.targetFormat, frameCapacity: outCap) else { return output }

        var provided = false
        var err: NSError?
        converter.convert(to: outBuffer, error: &err) { _, outStatus in
            if provided {
                outStatus.pointee = .noDataNow
                return nil
            }
            provided = true
            outStatus.pointee = .haveData
            return inBuffer
        }
        if err == nil, outBuffer.frameLength > 0, let ptr = outBuffer.floatChannelData?[0] {
            output.append(contentsOf: UnsafeBufferPointer(start: ptr, count: Int(outBuffer.frameLength)))
        }
        return output
    }

    func drain() -> [Float] {
        guard let converter else { return [] }
        defer { self.converter = nil; self.lastFormat = nil }
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: Self.targetFormat, frameCapacity: 4096) else { return [] }
        var err: NSError?
        converter.convert(to: outBuffer, error: &err) { _, outStatus in
            outStatus.pointee = .endOfStream
            return nil
        }
        guard err == nil, outBuffer.frameLength > 0, let ptr = outBuffer.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: ptr, count: Int(outBuffer.frameLength)))
    }
}

/// Streams 16 kHz mono 16-bit PCM WAV via AVAudioFile with timeline gap padding and latched I/O error reporting.
private final class TrackRecorder {
    private var file: AVAudioFile?
    private let resampler = PCM16kResampler()
    private var writtenSamples: Int = 0
    private(set) var firstError: Error?

    init(url: URL) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16_000.0,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        self.file = try AVAudioFile(
            forWriting: url,
            settings: settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
    }

    /// Processes a ScreenCaptureKit sample buffer aligned to `originSeconds`, returning `(offsetSeconds, samples)`.
    func process(_ sampleBuffer: CMSampleBuffer, originSeconds: Double) -> (Double, [Float]) {
        let pcm = resampler.convert(sampleBuffer)
        guard !pcm.isEmpty else { return (0, []) }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard pts.isValid && pts.isNumeric else { return (0, []) }
        let offsetSeconds = max(0, CMTimeGetSeconds(pts) - originSeconds)
        return appendAligned(pcm, offsetSeconds: offsetSeconds)
    }

    /// Processes an AVAudioPCMBuffer (CoreAudio Process Tap / AVAudioEngine) aligned to `offsetSeconds`.
    func process(_ pcmBuffer: AVAudioPCMBuffer, offsetSeconds: Double) -> (Double, [Float]) {
        let pcm = resampler.convert(pcmBuffer)
        guard !pcm.isEmpty else { return (0, []) }
        return appendAligned(pcm, offsetSeconds: max(0, offsetSeconds))
    }

    private func appendAligned(_ pcm: [Float], offsetSeconds: Double) -> (Double, [Float]) {
        let expectedSample = Int(offsetSeconds * 16_000.0)
        // Pad gaps > 50 ms in bounded 1s silence chunks so Me and Call WAVs stay time-aligned even across long outages.
        var gap = expectedSample - writtenSamples
        if gap > 800 && gap < 16_000 * 86_400 {
            let chunk = [Float](repeating: 0, count: 16_000)
            while gap > 0 && firstError == nil {
                let n = min(gap, chunk.count)
                writePCM(n == chunk.count ? chunk : Array(chunk.prefix(n)))
                gap -= n
            }
        }
        let actualOffset = Double(writtenSamples) / 16_000.0
        writePCM(pcm)
        return (actualOffset, pcm)
    }

    func finish() -> [Float] {
        let tail = resampler.drain()
        if !tail.isEmpty { writePCM(tail) }
        file = nil // Explicitly closes AVAudioFile and finalizes WAV header synchronously.
        return tail
    }

    private func writePCM(_ samples: [Float]) {
        guard firstError == nil, let file, !samples.isEmpty else { return }
        guard let buf = AVAudioPCMBuffer(
            pcmFormat: PCM16kResampler.targetFormat,
            frameCapacity: AVAudioFrameCount(samples.count)
        ), let dst = buf.floatChannelData?[0] else { return }
        buf.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { src in
            guard let base = src.baseAddress else { return }
            dst.update(from: base, count: samples.count)
        }
        do {
            try file.write(from: buf)
            writtenSamples += samples.count
        } catch {
            if firstError == nil { firstError = error }
        }
    }
}

/// Hardware-accelerated quality-based VBR HEVC video writer for ScreenCaptureKit `.screen` frames.
/// Prioritizes sharp UI text and smooth motion (quality 0.80 @ 20 fps, 5 s keyframes) while letting
/// VBR stay compact on static screens. Audio is remuxed cleanly after AEC in `SessionFiles.remuxVideoWithCleanAudio`.
private final class ScreenVideoWriter: @unchecked Sendable {
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private var sessionStarted = false
    private var lastPTS: CMTime = .invalid
    private(set) var firstError: Error?

    init(url: URL, width: Int, height: Int, fps: Int = 20, quality: Float = 0.80) throws {
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoQualityKey: quality,
                AVVideoMaxKeyFrameIntervalDurationKey: 5.0,
                AVVideoExpectedSourceFrameRateKey: fps,
                AVVideoAllowFrameReorderingKey: false,
            ],
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        input.expectsMediaDataInRealTime = true
        guard writer.canAdd(input) else {
            throw NSError(domain: "Record.Capture", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "AVAssetWriter cannot add HEVC video input."
            ])
        }
        writer.add(input)
        guard writer.startWriting() else {
            throw writer.error ?? NSError(domain: "Record.Capture", code: -2, userInfo: [
                NSLocalizedDescriptionKey: "AVAssetWriter failed to start writing."
            ])
        }
        self.writer = writer
        self.input = input
    }

    /// Must be called exclusively on `videoQueue`.
    func append(_ sampleBuffer: CMSampleBuffer) {
        guard writer.status == .writing,
              CMSampleBufferIsValid(sampleBuffer),
              CMSampleBufferDataIsReady(sampleBuffer),
              CMSampleBufferGetImageBuffer(sampleBuffer) != nil
        else { return }

        // Only encode complete frames (skip ScreenCaptureKit idle/blank/suspended frames).
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let rawStatus = attachments.first?[.status] as? Int,
           let status = SCFrameStatus(rawValue: rawStatus),
           status != .complete {
            return
        }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard pts.isValid && pts.isNumeric else { return }
        if lastPTS.isValid && CMTimeCompare(pts, lastPTS) <= 0 { return }

        if !sessionStarted {
            writer.startSession(atSourceTime: pts)
            sessionStarted = true
        }
        guard input.isReadyForMoreMediaData else { return }
        if input.append(sampleBuffer) {
            lastPTS = pts
        } else if firstError == nil {
            firstError = writer.error
        }
    }

    func finish() async -> Error? {
        guard sessionStarted else {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: writer.outputURL)
            return firstError
        }
        guard writer.status == .writing else {
            return firstError ?? writer.error
        }
        input.markAsFinished()
        await writer.finishWriting()
        return firstError ?? writer.error
    }
}

/// Unified ScreenCaptureKit capture engine for Voice-Only and Voice+Screen modes (speakers & AirPods).
final class CaptureEngine: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    typealias AudioCallback = @Sendable (Speaker, Double, [Float]) -> Void

    private let tapIOQueue = DispatchQueue(label: "record.capture.tapio", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "record.capture.audio", qos: .userInitiated)
    private let videoQueue = DispatchQueue(label: "record.capture.video", qos: .utility)
    private let stateLock = OSAllocatedUnfairLock(initialState: State())

    // Accessed exclusively on `audioQueue`.
    private var meTrack: TrackRecorder?
    private var callTrack: TrackRecorder?
    private var micRestartGeneration: UInt64 = 0

    // Accessed exclusively on `videoQueue`.
    private var videoWriter: ScreenVideoWriter?

    private final class TapFormatHolder: @unchecked Sendable {
        var format: AVAudioFormat
        init(_ format: AVAudioFormat) { self.format = format }
    }

    private struct CoreAudioSession: @unchecked Sendable {
        var micEngine: AVAudioEngine
        var configObserver: NSObjectProtocol?
        var tapID: AudioObjectID
        var aggregateDeviceID: AudioObjectID
        var ioProcID: AudioDeviceIOProcID?
        var tapFormatListener: AudioObjectPropertyListenerBlock?
        var startUptime: Double
    }

    private struct ActiveVideoSession: @unchecked Sendable {
        var stream: SCStream
        var outputURL: URL
        var startOffset: Double
    }

    private struct State: @unchecked Sendable {
        var isReserved = false
        var acceptingAudio = false
        var activeVideo: ActiveVideoSession?
        var completedVideoSegments: [VideoSegment] = []
        var coreAudio: CoreAudioSession?
        var onAudio: AudioCallback?
        var onStreamError: (@Sendable (Error) -> Void)?
        var onVideoStopped: (@Sendable (VideoSegment?, Error?) -> Void)?
    }

    var isScreenVideoActive: Bool {
        stateLock.withLock { $0.activeVideo != nil }
    }

    /// Exact elapsed seconds on the continuous CoreAudio capture clock (matches `TrackRecorder` timestamps).
    var currentAudioOffsetSeconds: Double {
        stateLock.withLock { s in
            guard let start = s.coreAudio?.startUptime else { return 0 }
            return max(0, ProcessInfo.processInfo.systemUptime - start)
        }
    }

    func drainCompletedVideoSegments() -> [VideoSegment] {
        stateLock.withLock { s in
            let segs = s.completedVideoSegments
            s.completedVideoSegments = []
            return segs
        }
    }

    func start(
        session: SessionFiles,
        microphoneDeviceID: String? = nil,
        initialVideoOffset: Double = 0,
        onAudio: @escaping AudioCallback,
        onStreamError: @escaping @Sendable (Error) -> Void,
        onVideoStopped: (@Sendable (VideoSegment?, Error?) -> Void)? = nil
    ) async throws {
        let reserved = stateLock.withLock { s -> Bool in
            guard !s.isReserved else { return false }
            s.isReserved = true
            s.completedVideoSegments = []
            s.onVideoStopped = onVideoStopped
            return true
        }
        guard reserved else { throw CaptureError.alreadyRunning }

        do {
            let micGranted = await AVCaptureDevice.requestAccess(for: .audio)
            try Task.checkCancellation()
            guard micGranted else { throw CaptureError.microphoneDenied }

            let meTrack = try TrackRecorder(url: session.meWavURL)
            let callTrack = try TrackRecorder(url: session.callWavURL)

            audioQueue.sync {
                self.meTrack = meTrack
                self.callTrack = callTrack
            }

            // Enable audio sample acceptance right before starting capture; stopAudioImmediately() flips this false synchronously.
            stateLock.withLock { $0.acceptingAudio = true }

            // Always run audio on CoreAudio Process Tap + AVAudioEngine so toggling screen capture
            // mid-recording never drops a single audio frame or interrupts live transcription.
            try startCoreAudioVoiceOnly(onAudio: onAudio, onStreamError: onStreamError)

            if session.mode == .voiceAndScreen {
                let videoURL = session.videoPartURL(forIndex: session.nextAvailableVideoPartIndex())
                try await startScreenVideo(outputURL: videoURL, startOffset: initialVideoOffset)
            }
        } catch {
            _ = await finalizeCapture(stopStream: false)
            throw error
        }
    }

    private static var tapFormatAddress: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    private func startCoreAudioVoiceOnly(
        onAudio: @escaping AudioCallback,
        onStreamError: @escaping @Sendable (Error) -> Void
    ) throws {
        let startUptime = ProcessInfo.processInfo.systemUptime

        // 1. Global stereo CoreAudio Process Tap for system/call audio (speakers & AirPods).
        let tapDesc = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        tapDesc.name = "Record System Audio Tap"
        tapDesc.isPrivate = true
        tapDesc.muteBehavior = .unmuted

        var tapID = AudioObjectID(kAudioObjectUnknown)
        let tapStatus = AudioHardwareCreateProcessTap(tapDesc, &tapID)
        guard tapStatus == noErr else { throw CaptureError.audioTapFailed(tapStatus) }

        var tapFormatAddr = Self.tapFormatAddress
        var tapASBD = AudioStreamBasicDescription()
        var tapASBDSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let fmtStatus = AudioObjectGetPropertyData(tapID, &tapFormatAddr, 0, nil, &tapASBDSize, &tapASBD)
        guard fmtStatus == noErr, let initialTapFormat = AVAudioFormat(streamDescription: &tapASBD) else {
            AudioHardwareDestroyProcessTap(tapID)
            throw CaptureError.audioTapFailed(fmtStatus)
        }
        // Accessed exclusively on serial `tapIOQueue` (both property listener and IOProc run on `tapIOQueue`).
        let tapFormatHolder = TapFormatHolder(initialTapFormat)
        let tapIDForListener = tapID
        let tapFormatListener: AudioObjectPropertyListenerBlock = { _, _ in
            var addr = Self.tapFormatAddress
            var asbd = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            if AudioObjectGetPropertyData(tapIDForListener, &addr, 0, nil, &size, &asbd) == noErr,
               let updated = AVAudioFormat(streamDescription: &asbd),
               updated.sampleRate > 0, updated.channelCount > 0 {
                tapFormatHolder.format = updated
            }
        }
        AudioObjectAddPropertyListenerBlock(tapID, &tapFormatAddr, tapIOQueue, tapFormatListener)
        let teardownTap = {
            var addr = Self.tapFormatAddress
            AudioObjectRemovePropertyListenerBlock(tapIDForListener, &addr, self.tapIOQueue, tapFormatListener)
            AudioHardwareDestroyProcessTap(tapIDForListener)
        }

        let aggUID = "ai.imagine.record.tap.\(UUID().uuidString)"
        let aggDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Record Tap Device",
            kAudioAggregateDeviceUIDKey: aggUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: tapDesc.uuid.uuidString,
                    kAudioSubTapDriftCompensationKey: true,
                ],
            ],
        ]
        var aggID = AudioObjectID(kAudioObjectUnknown)
        let aggStatus = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &aggID)
        guard aggStatus == noErr else {
            teardownTap()
            throw CaptureError.audioTapFailed(aggStatus)
        }

        var ioProcID: AudioDeviceIOProcID?
        // Run IOProc on dedicated lightweight tapIOQueue and hand off to audioQueue so CoreAudio never blocks on disk I/O.
        let ioStatus = AudioDeviceCreateIOProcIDWithBlock(&ioProcID, aggID, tapIOQueue) { [weak self] _, inInputData, _, _, _ in
            guard let self, self.stateLock.withLock({ $0.acceptingAudio }) else { return }
            let bufList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
            guard let first = bufList.first, first.mDataByteSize > 0 else { return }
            let currentFormat = tapFormatHolder.format
            let bytesPerFrame = max(1, Int(currentFormat.streamDescription.pointee.mBytesPerFrame))
            let frames = AVAudioFrameCount(Int(first.mDataByteSize) / bytesPerFrame)
            guard let pcmBuf = Self.copyPCMBuffer(from: bufList, format: currentFormat, frames: frames) else { return }
            let bufDur = currentFormat.sampleRate > 0 ? Double(frames) / currentFormat.sampleRate : 0
            let elapsed = max(0, (ProcessInfo.processInfo.systemUptime - startUptime) - bufDur)
            self.audioQueue.async {
                if let (offset, pcm) = self.callTrack?.process(pcmBuf, offsetSeconds: elapsed), !pcm.isEmpty {
                    let cb = self.stateLock.withLock { $0.onAudio }
                    cb?(.call, offset, pcm)
                }
            }
        }
        guard ioStatus == noErr, let ioProcID else {
            AudioHardwareDestroyAggregateDevice(aggID)
            teardownTap()
            throw CaptureError.audioTapFailed(ioStatus)
        }

        // 2. AVAudioEngine for microphone (MacBook Mic & AirPods, auto-restarts on route/sample-rate change).
        // All install/restart/teardown operations are serialized on `audioQueue` to prevent bus-0 races.
        let micEngine = AVAudioEngine()
        let installMicTap: @Sendable () -> Bool = { [weak self, weak micEngine] in
            guard let self, let micEngine else { return false }
            let input = micEngine.inputNode
            input.removeTap(onBus: 0)
            let hw = input.inputFormat(forBus: 0)
            guard hw.sampleRate > 0, hw.channelCount > 0 else { return false }
            // Pass `format: nil` so AVAudioEngine binds to the live hardware format (critical when WhatsApp/Zoom switches AirPods into HFP 16kHz/24kHz).
            input.installTap(onBus: 0, bufferSize: 4096, format: nil) { [weak self] buffer, _ in
                guard let self, self.stateLock.withLock({ $0.acceptingAudio }),
                      buffer.frameLength > 0, buffer.format.sampleRate > 0 else { return }
                let bufDur = Double(buffer.frameLength) / buffer.format.sampleRate
                let elapsed = max(0, (ProcessInfo.processInfo.systemUptime - startUptime) - bufDur)
                let srcList = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
                guard let copy = Self.copyPCMBuffer(from: srcList, format: buffer.format, frames: buffer.frameLength) else { return }
                self.audioQueue.async {
                    if let (offset, pcm) = self.meTrack?.process(copy, offsetSeconds: elapsed), !pcm.isEmpty {
                        let cb = self.stateLock.withLock { $0.onAudio }
                        cb?(.me, offset, pcm)
                    }
                }
            }
            return true
        }

        let observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: micEngine,
            queue: nil
        ) { [weak self, weak micEngine] _ in
            guard let self, let micEngine else { return }
            self.audioQueue.async {
                self.micRestartGeneration &+= 1
                let gen = self.micRestartGeneration
                self.restartMicEngine(micEngine, attempt: 1, generation: gen, installMicTap: installMicTap)
            }
        }

        let finalTapID = tapID
        let finalAggID = aggID
        let coreAudioSession = CoreAudioSession(
            micEngine: micEngine,
            configObserver: observer,
            tapID: finalTapID,
            aggregateDeviceID: finalAggID,
            ioProcID: ioProcID,
            tapFormatListener: tapFormatListener,
            startUptime: startUptime
        )
        stateLock.withLock {
            $0.coreAudio = coreAudioSession
            $0.onAudio = onAudio
            $0.onStreamError = onStreamError
        }

        let micStartErr: Error? = audioQueue.sync {
            guard installMicTap() else {
                return NSError(domain: "Record.Capture", code: -10851, userInfo: [NSLocalizedDescriptionKey: "No active microphone input device found."])
            }
            do {
                try micEngine.start()
                return nil
            } catch {
                return error
            }
        }
        if let micStartErr { throw micStartErr }
        let startStatus = AudioDeviceStart(aggID, ioProcID)
        guard startStatus == noErr else { throw CaptureError.audioTapFailed(startStatus) }
    }

    private func restartMicEngine(
        _ micEngine: AVAudioEngine,
        attempt: Int,
        generation: UInt64,
        installMicTap: @escaping @Sendable () -> Bool
    ) {
        guard generation == self.micRestartGeneration else { return }
        guard stateLock.withLock({ $0.coreAudio?.micEngine === micEngine }) else { return }
        micEngine.stop()
        micEngine.reset()
        if installMicTap() {
            do {
                try micEngine.start()
                return
            } catch {
                if attempt >= 5 {
                    let cb = stateLock.withLock { $0.onStreamError }
                    cb?(error)
                    return
                }
            }
        } else if attempt >= 5 {
            let cb = stateLock.withLock { $0.onStreamError }
            cb?(NSError(domain: "Record.Capture", code: -10851, userInfo: [NSLocalizedDescriptionKey: "Microphone input unavailable after audio route change."]))
            return
        }
        audioQueue.asyncAfter(deadline: .now() + 0.5) { [weak self, weak micEngine] in
            guard let self, let micEngine else { return }
            self.restartMicEngine(micEngine, attempt: attempt + 1, generation: generation, installMicTap: installMicTap)
        }
    }

    private static func copyPCMBuffer(
        from srcList: UnsafeMutableAudioBufferListPointer,
        format: AVAudioFormat,
        frames: AVAudioFrameCount
    ) -> AVAudioPCMBuffer? {
        guard frames > 0, let copy = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
        copy.frameLength = frames
        let dstList = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        for i in 0..<min(srcList.count, dstList.count) {
            guard let s = srcList[i].mData, let d = dstList[i].mData else { continue }
            memcpy(d, s, min(Int(srcList[i].mDataByteSize), Int(dstList[i].mDataByteSize)))
        }
        return copy
    }

    /// Starts a video-only ScreenCaptureKit stream + hardware HEVC writer while audio continues uninterrupted.
    func startScreenVideo(outputURL: URL, startOffset: Double) async throws {
        let alreadyActive = stateLock.withLock { $0.activeVideo != nil }
        guard !alreadyActive else { return }

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first else { throw CaptureError.noDisplayFound }

        let ownPID = ProcessInfo.processInfo.processIdentifier
        let excludedApps = content.applications.filter { $0.processID == ownPID }
        let filter = SCContentFilter(display: display, excludingApplications: excludedApps, exceptingWindows: [])

        let config = SCStreamConfiguration()
        config.capturesAudio = false
        config.captureMicrophone = false

        let scale = min(1.0, min(1920.0 / Double(display.width), 1080.0 / Double(display.height)))
        let videoWidth = max(2, Int(Double(display.width) * scale) & ~1)
        let videoHeight = max(2, Int(Double(display.height) * scale) & ~1)
        config.width = videoWidth
        config.height = videoHeight
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.minimumFrameInterval = CMTime(value: 1, timescale: 20)
        config.queueDepth = 5

        let writer = try ScreenVideoWriter(
            url: outputURL,
            width: videoWidth,
            height: videoHeight,
            fps: 20,
            quality: 0.80
        )
        videoQueue.sync {
            self.videoWriter = writer
        }

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)

        stateLock.withLock {
            $0.activeVideo = ActiveVideoSession(stream: stream, outputURL: outputURL, startOffset: max(0, startOffset))
        }

        do {
            try await stream.startCapture()
        } catch {
            _ = await stopScreenVideo(stopStream: false)
            throw error
        }
    }

    /// Stops the active video-only ScreenCaptureKit stream and finalizes its `.mov` segment without affecting audio.
    func stopScreenVideo(stopStream: Bool = true) async -> (segment: VideoSegment?, error: Error?) {
        let active = stateLock.withLock { s -> ActiveVideoSession? in
            let v = s.activeVideo
            s.activeVideo = nil
            return v
        }
        guard let active else { return (nil, nil) }

        var firstError: Error?
        if stopStream {
            do {
                try await active.stream.stopCapture()
            } catch {
                firstError = error
            }
        }

        let writerToFinish: ScreenVideoWriter? = await withCheckedContinuation { cont in
            videoQueue.async {
                let w = self.videoWriter
                self.videoWriter = nil
                cont.resume(returning: w)
            }
        }
        if let writerToFinish {
            if let videoErr = await writerToFinish.finish(), firstError == nil {
                firstError = videoErr
            }
        }

        var segment: VideoSegment?
        if FileManager.default.fileExists(atPath: active.outputURL.path) {
            let asset = AVURLAsset(url: active.outputURL)
            if let dur = try? await asset.load(.duration), dur.isValid, dur.seconds > 0.05 {
                let seg = VideoSegment(
                    file: active.outputURL.lastPathComponent,
                    startOffset: active.startOffset,
                    duration: dur.seconds
                )
                segment = seg
                stateLock.withLock { $0.completedVideoSegments.append(seg) }
            } else {
                try? FileManager.default.removeItem(at: active.outputURL)
            }
        }
        return (segment, firstError)
    }

    /// Synchronously cuts off sample acceptance and stops physical microphone and system audio capture.
    func stopAudioImmediately() async {
        let coreAudio = stateLock.withLock { s -> CoreAudioSession? in
            s.acceptingAudio = false
            let ca = s.coreAudio
            s.coreAudio = nil
            return ca
        }
        guard let ca = coreAudio else { return }
        if let obs = ca.configObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        let engineToStop = ca.micEngine
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            audioQueue.async {
                engineToStop.inputNode.removeTap(onBus: 0)
                engineToStop.stop()
                cont.resume()
            }
        }
        if let ioProcID = ca.ioProcID {
            AudioDeviceStop(ca.aggregateDeviceID, ioProcID)
            AudioDeviceDestroyIOProcID(ca.aggregateDeviceID, ioProcID)
        }
        if let listener = ca.tapFormatListener {
            var addr = Self.tapFormatAddress
            AudioObjectRemovePropertyListenerBlock(ca.tapID, &addr, tapIOQueue, listener)
        }
        AudioHardwareDestroyAggregateDevice(ca.aggregateDeviceID)
        AudioHardwareDestroyProcessTap(ca.tapID)
    }

    /// Stops capture, finalizes MOV & WAV files synchronously before returning, and returns the first I/O or recording error if any.
    func stop() async -> Error? {
        await finalizeCapture(stopStream: true)
    }

    private func finalizeCapture(stopStream: Bool) async -> Error? {
        // 1. Cut off physical microphone and system audio FIRST so delayed video shutdown never extends audio capture past Stop.
        await stopAudioImmediately()

        // 2. Finalize any active screen video segment independently.
        let (_, videoErr) = await stopScreenVideo(stopStream: stopStream)
        var firstError: Error? = videoErr

        // Drain audioQueue, flush resampler tails, and close both WAV files BEFORE returning.
        let ioError: Error? = await withCheckedContinuation { cont in
            audioQueue.async {
                let callback = self.stateLock.withLock { $0.onAudio }
                if let tail = self.meTrack?.finish(), !tail.isEmpty {
                    callback?(.me, 0, tail)
                }
                if let tail = self.callTrack?.finish(), !tail.isEmpty {
                    callback?(.call, 0, tail)
                }
                let err = self.meTrack?.firstError ?? self.callTrack?.firstError
                self.meTrack = nil
                self.callTrack = nil
                cont.resume(returning: err)
            }
        }
        if firstError == nil { firstError = ioError }

        stateLock.withLock {
            $0.isReserved = false
            $0.activeVideo = nil
            $0.coreAudio = nil
            $0.onAudio = nil
            $0.onStreamError = nil
            $0.onVideoStopped = nil
        }
        return firstError
    }

    // MARK: - SCStreamOutput (video runs exclusively on videoQueue)

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen else { return }
        let isCurrent = stateLock.withLock { $0.activeVideo?.stream === stream }
        guard isCurrent else { return }
        videoWriter?.append(sampleBuffer)
    }

    // MARK: - SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        // Screen stream stopped unexpectedly (e.g. display disconnected): finalize just the video segment
        // and notify UI while keeping audio capture running uninterrupted!
        let (isCurrent, handler) = stateLock.withLock { s in
            (s.activeVideo?.stream === stream, s.onVideoStopped)
        }
        guard isCurrent else { return }
        Task {
            let (seg, _) = await self.stopScreenVideo(stopStream: false)
            handler?(seg, error)
        }
    }
}
