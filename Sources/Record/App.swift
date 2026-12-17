import AppKit
import AVFoundation
import Carbon.HIToolbox
import Foundation
import SwiftUI

enum SessionState: Equatable {
    case idle
    case starting
    case recording(mode: RecordingMode, startedAt: Date)
    case transcribing
}

/// Serializes transcript + live.txt + audio mix writes off the main thread.
private actor FileSync {
    func writeTranscript(_ segments: [TranscriptSegment], to session: SessionFiles) throws {
        try session.writeTranscript(segments)
    }

    func writeLive(_ text: String, to session: SessionFiles) {
        let url = session.directory.appendingPathComponent("live.txt")
        try? text.write(to: url, atomically: true, encoding: .utf8)
    }

    func mixAudio(for session: SessionFiles, remuxSingleVideo: Bool, expectedPriorSHA256: String?, deleteRawTracks: Bool = false) async throws -> Double {
        let priorSeconds = session.audioDurationSeconds()
        let duration = try session.mixAndFinalizeAudio(expectedPriorSHA256: expectedPriorSHA256, deleteRawTracks: deleteRawTracks)
        if remuxSingleVideo {
            await session.remuxVideoWithCleanAudio(audioStartSeconds: priorSeconds)
        }
        return duration
    }
}

@MainActor
@Observable
final class RecorderStore {
    static let shared = RecorderStore()

    var state: SessionState = .idle
    var streamingEnabled: Bool {
        didSet { UserDefaults.standard.set(streamingEnabled, forKey: "streamingEnabled") }
    }
    var insightsEnabled: Bool {
        didSet {
            UserDefaults.standard.set(insightsEnabled, forKey: "insightsEnabled")
            if !insightsEnabled {
                insightsTask?.cancel()
                insightsTask = nil
                Task.detached(priority: .utility) { await InsightsEngine.shared.purgeAll() }
            }
        }
    }
    var elapsedSeconds: Int = 0
    var isScreenCaptureActive: Bool = false
    var isTogglingScreen: Bool = false
    var segments: [TranscriptSegment] = []
    var insights: [CallInsight] = []
    var selectedInsight: CallInsight?
    var hasUnreadInsights = false
    var draftMe: String = ""
    var draftCall: String = ""
    var liveNotes: String = ""
    var lastSession: SessionFiles?
    var pendingDeleteSession: SessionFiles?
    var pendingDeleteRemaining: Int = 0
    private var pendingDeleteTask: Task<Void, Never>?
    private var notesSaveTask: Task<Void, Never>?
    var recentSessions: [SessionFiles.Recent] = []
    var modelDownloadStatus: String?
    var errorMessage: String?

    let overlay = TranscriptOverlay()
    private let modelManager = ModelManager()
    private let localInsights = LocalInsightsEngine()
    private let capture = CaptureEngine()
    private let fileSync = FileSync()
    private var transcriber: SessionTranscriber?
    private var activeSessionTranscriber: SessionTranscriber?
    private var activeCohereFolder: URL?
    private var pendingCohereFolder: URL?
    private var isSyncingModel = false
    private static let lastFinalizedSessionKey = "lastFinalizedSessionPath"
    private var activeSession: SessionFiles?
    private(set) var reservedSessionDirectory: URL?
    private var activeStreaming = false
    private var activeBaseOffset: Double = 0
    private var activePriorAudioSHA256: String?
    private var activePriorTranscriptSHA256: String?
    private var activePriorSegments: [TranscriptSegment] = []
    private var activeCurrentSegments: [TranscriptSegment] = []
    private var liveSpeakerOverrides: [(channel: Speaker, offset: Double, originalLabel: String, newLabel: String, applyToAll: Bool, isCurrentPart: Bool)] = []
    private var liveNotesDirty = false
    var resetToTranscriptTabTrigger: Int = 0
    private var startTask: Task<Void, Never>?
    private var timerTask: Task<Void, Never>?
    private var modelLoadTask: Task<Void, Never>?
    private var checkpointTask: Task<Void, Never>?
    private var liveWriteTask: Task<Void, Never>?
    private var insightsTask: Task<Void, Never>?
    private var stopTask: Task<Void, Never>?
    private var screenToggleTask: Task<Void, Never>?

    func isSessionProtected(_ directory: URL) -> Bool {
        let std = directory.resolvingSymlinksInPath().standardizedFileURL
        if let active = activeSession?.directory.resolvingSymlinksInPath().standardizedFileURL, active == std {
            return true
        }
        if let reserved = reservedSessionDirectory?.resolvingSymlinksInPath().standardizedFileURL, reserved == std {
            return true
        }
        return false
    }

    static func allowedStorageRoots() -> [URL] {
        var roots = [AppSettings.recordingsFolder]
        if let icloud = FileManager.default.url(forUbiquityContainerIdentifier: "iCloud.iCloud.ai.imagine.record")?
            .appendingPathComponent("Documents/Recordings", isDirectory: true) {
            roots.append(icloud)
        }
        let fallbackICloud = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/iCloud~iCloud~ai~imagine~record/Documents/Recordings", isDirectory: true)
        roots.append(fallbackICloud)
        return roots
    }
    private var sleepActivity: NSObjectProtocol?
    private var lastContextRefreshAt: Date = .distantPast
    private var contextRefreshTask: Task<Void, Never>?
    private var wakeObserver: NSObjectProtocol?
    private static let contextRefreshInterval: TimeInterval = 12 * 3600

    init() {
        let defaults = UserDefaults.standard
        self.streamingEnabled = defaults.object(forKey: "streamingEnabled") as? Bool ?? true
        self.insightsEnabled = false
        self.recentSessions = SessionFiles.recentSessions(limit: 10)

        if AppleSpeechEngine.isAvailableOnThisOS {
            // 0 MB instant start on macOS 26+ immediately; validate any cached Cohere weights before promoting.
            let instant = SessionTranscriber.appleInstant()
            self.transcriber = instant
            Task.detached(priority: .utility) {
                await instant.prewarmIfSupported()
            }
            if let localFolder = ModelManager.existingLocalFolder(),
               AppleSpeechEngine.effectiveCohereLanguage() != nil {
                Task { [weak self] in
                    _ = await self?.promoteCohereModel(folder: localFolder)
                }
            }
        } else if let localFolder = ModelManager.existingLocalFolder(),
                  AppleSpeechEngine.effectiveCohereLanguage() != nil {
            do {
                let t = try SessionTranscriber(modelFolder: localFolder)
                self.transcriber = t
                self.activeCohereFolder = localFolder
                Task.detached(priority: .utility) {
                    await t.prewarmIfSupported()
                }
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
        // Pre-warm recordings index in the background so ⌘K Search opens with the full list instantly.
        NativeSearchStore.shared.reload()
        // Retry any pending private-insights scrub if a prior opt-out timed out on evicted iCloud files.
        Task { await LocalInsightsEngine.retryPendingScrubIfNeeded() }
        // If user already opted into Live Insights, refresh the Mac -> iCloud context packet in the background.
        if self.insightsEnabled {
            self.scheduleContextRefreshIfStale(force: true)
        }
        // Keep the Mac -> iCloud context packet fresh at most once every 12 hours (plus on Mac wake if stale).
        self.contextRefreshTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.contextRefreshInterval))
                guard !Task.isCancelled else { break }
                self?.scheduleContextRefreshIfStale()
            }
        }
        self.wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.scheduleContextRefreshIfStale()
                if self.transcriber?.isCohereBacked != true && !self.isSyncingModel {
                    await self.syncModelFromManifest()
                }
            }
        }
        // Check voice model manifest.json on launch (downloads on first run or updates when manifest changes).
        Task { [weak self] in
            await self?.syncModelFromManifest()
        }
    }

    func checkForModelUpdate() {
        Task { [weak self] in
            await self?.syncModelFromManifest()
        }
    }

    func refreshInsightsSources() {
        guard insightsEnabled else { return }
        lastContextRefreshAt = Date()
        let engine = localInsights
        let activeDir = activeSession?.directory
        Task.detached(priority: .utility) {
            await engine.prepareIndex(excludingSessionDir: activeDir)
        }
    }

    private func scheduleContextRefreshIfStale(force: Bool = false) {
        guard insightsEnabled, state == .idle else { return }
        let now = Date()
        guard force || now.timeIntervalSince(lastContextRefreshAt) >= Self.contextRefreshInterval else { return }
        lastContextRefreshAt = now
        let engine = localInsights
        let activeDir = activeSession?.directory
        Task.detached(priority: .utility) {
            await engine.prepareIndex(excludingSessionDir: activeDir)
        }
    }

    /// Validates and promotes a downloaded Cohere model folder without ever replacing a working engine with a broken model.
    private func promoteCohereModel(folder: URL, allowDuringTranscribing: Bool = false) async -> Bool {
        // Keep Apple SpeechAnalyzer on macOS 26+ for device locales Cohere doesn't support.
        guard AppleSpeechEngine.effectiveCohereLanguage() != nil else { return false }
        do {
            let candidate = try SessionTranscriber(modelFolder: folder)
            try await candidate.validateModel()
            // Re-check session state after async validation so a concurrent recording start never gets mutated mid-capture.
            let canActivateNow = (self.state == .idle) || (allowDuringTranscribing && self.state == .transcribing)
            guard canActivateNow else {
                self.pendingCohereFolder = folder
                return false
            }
            self.transcriber = candidate
            self.activeCohereFolder = folder
            self.pendingCohereFolder = nil
            Task.detached(priority: .utility) {
                await candidate.prewarmIfSupported()
            }
            return true
        } catch {
            // Leave working Apple Instant active if Cohere fails GPU/weight validation.
            return false
        }
    }

    private func activatePendingCohereIfIdle() {
        guard case .idle = state, let readyFolder = pendingCohereFolder else { return }
        pendingCohereFolder = nil
        Task { [weak self] in
            _ = await self?.promoteCohereModel(folder: readyFolder)
        }
    }

    private func syncModelFromManifest() async {
        guard !isSyncingModel else { return }
        isSyncingModel = true
        defer { isSyncingModel = false }

        let hadInstant = (self.transcriber != nil)
        do {
            let folder = try await modelManager.ensureModel { [weak self] prog in
                await MainActor.run {
                    let pct = Int((prog.fraction * 100).rounded())
                    let isInstant = (self?.transcriber != nil && self?.transcriber?.isCohereBacked != true)
                    self?.modelDownloadStatus = isInstant
                        ? "Instant ready · High-accuracy model (\(pct)%)"
                        : "\(prog.label) (\(pct)%)"
                }
            }
            self.modelDownloadStatus = nil
            if self.state == .idle {
                if self.activeCohereFolder != folder || self.transcriber?.isCohereBacked != true {
                    _ = await self.promoteCohereModel(folder: folder)
                }
            } else if self.activeCohereFolder != folder || self.transcriber?.isCohereBacked != true {
                // Recording/stopping is active; auto-upgrade to Cohere on stop or next return to idle.
                self.pendingCohereFolder = folder
            }
        } catch {
            self.modelDownloadStatus = nil
            if !hadInstant {
                self.errorMessage = "Model download failed: \(error.localizedDescription)"
            }
        }
    }

    var formattedElapsed: String {
        String(format: "%02d:%02d", elapsedSeconds / 60, elapsedSeconds % 60)
    }

    var isRecording: Bool {
        if case .recording = state { return true }
        return false
    }

    var isBusy: Bool { state != .idle }
    var canResume: Bool { state == .idle && (lastSession != nil || !recentSessions.isEmpty) }
    var isPendingDelete: Bool { pendingDeleteSession != nil }

    func clearLastSessionIfMatching(_ dir: URL) {
        let std = dir.resolvingSymlinksInPath().standardizedFileURL
        if let persistedPath = UserDefaults.standard.string(forKey: Self.lastFinalizedSessionKey) {
            let persistedStd = URL(fileURLWithPath: persistedPath, isDirectory: true)
                .resolvingSymlinksInPath()
                .standardizedFileURL
            if persistedStd == std {
                UserDefaults.standard.removeObject(forKey: Self.lastFinalizedSessionKey)
            }
        }
        if pendingDeleteSession?.directory.resolvingSymlinksInPath().standardizedFileURL == std {
            pendingDeleteTask?.cancel()
            pendingDeleteTask = nil
            pendingDeleteSession = nil
            pendingDeleteRemaining = 0
        }
        if lastSession?.directory.resolvingSymlinksInPath().standardizedFileURL == std {
            lastSession = nil
            // Only clear live UI buffers if idle; never wipe an active recording B when deleting old recording A.
            if case .idle = state {
                segments = []
                insights = []
                closeInsightDetail()
                hasUnreadInsights = false
                draftMe = ""
                draftCall = ""
                liveNotes = ""
                elapsedSeconds = 0
            }
        }
        recentSessions = SessionFiles.recentSessions(limit: 10)
    }

    func toggle(mode: RecordingMode) {
        switch state {
        case .idle:
            start(mode: mode)
            if streamingEnabled { overlay.show(store: self) }
        case .recording(let currentMode, _):
            if currentMode == mode {
                // Pressing the active mode's shortcut again stops the recording.
                stop()
            } else {
                // Pressing the other mode's shortcut switches between Audio-Only and Screen+Audio seamlessly.
                toggleScreenCapture()
            }
        case .starting, .transcribing:
            break
        }
    }

    func start(mode: RecordingMode) {
        beginRecording(mode: mode, resuming: nil)
    }

    func resumeLast() {
        guard case .idle = state else { return }
        if let prev = lastSession, SessionFiles.isOwnedSessionDirectory(prev.directory) {
            do {
                let refreshed = try SessionFiles.existing(directory: prev.directory, startedAt: prev.startedAt, mode: prev.mode)
                beginRecording(mode: refreshed.mode, resuming: refreshed)
                if streamingEnabled { overlay.show(store: self) }
            } catch {
                errorMessage = "Couldn't inspect previous recording folder: \(error.localizedDescription)"
            }
            return
        }
        // Prefer the persisted last finalized/continued session across relaunches; fall back to newest owned session.
        let fm = FileManager.default
        let persistedDir: URL? = UserDefaults.standard.string(forKey: Self.lastFinalizedSessionKey)
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
            .flatMap { SessionFiles.isOwnedSessionDirectory($0, fm: fm) ? $0 : nil }
        guard let dir = persistedDir ?? recentSessions.first?.directory ?? SessionFiles.recentSessions(limit: 1).first?.directory else { return }
        let hasVideo = !SessionFiles.videoPartURLs(in: dir).isEmpty
        let startedAt = (try? dir.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
        resumeRecording(directory: dir, startedAt: startedAt, hasVideo: hasVideo)
    }

    func resumeRecording(directory: URL, startedAt: Date, hasVideo: Bool) {
        guard case .idle = state else { return }
        let mode: RecordingMode = hasVideo ? .voiceAndScreen : .voiceOnly
        do {
            let prev = try SessionFiles.existing(directory: directory, startedAt: startedAt, mode: mode)
            beginRecording(mode: mode, resuming: prev)
            if streamingEnabled { overlay.show(store: self) }
        } catch {
            errorMessage = "Couldn't inspect recording folder: \(error.localizedDescription)"
        }
    }

    private func beginRecording(mode: RecordingMode, resuming previousSession: SessionFiles?) {
        guard case .idle = state, stopTask == nil else { return }
        // If a delete is awaiting the 10s undo window and the user starts something else (e.g. New Recording), commit deletion now.
        if pendingDeleteSession != nil {
            if let prev = previousSession,
               prev.directory.standardizedFileURL == pendingDeleteSession?.directory.standardizedFileURL {
                undoPendingDelete()
            } else {
                commitPendingDelete()
            }
        }
        if let prev = previousSession {
            guard SessionFiles.isValidOwnedSessionDirectory(prev.directory, allowedRoots: Self.allowedStorageRoots()) else {
                errorMessage = "Cannot continue this item because it is not a valid Imagine Recall session folder."
                return
            }
            // Reserve synchronously before any suspension point so Delete cannot race startup.
            reservedSessionDirectory = prev.directory.resolvingSymlinksInPath().standardizedFileURL
        }
        // Transition synchronously so rapid double-clicks cannot race into two sessions.
        state = .starting
        errorMessage = nil
        liveNotesDirty = false
        let initialNotes = previousSession.map { MeetingSummaryGenerator.readUserNotes(in: $0.directory) } ?? ""

        let isFresh = (previousSession == nil)
        let useStreaming = streamingEnabled
        let useInsights = insightsEnabled
        startTask = Task { [weak self] in
            guard let self else { return }
            defer { self.startTask = nil }
            do {
                if self.transcriber == nil {
                    if let local = ModelManager.existingLocalFolder(), AppleSpeechEngine.effectiveCohereLanguage() != nil {
                        do {
                            let t = try SessionTranscriber(modelFolder: local)
                            self.transcriber = t
                            self.activeCohereFolder = local
                        } catch {
                            if AppleSpeechEngine.isAvailableOnThisOS {
                                self.transcriber = SessionTranscriber.appleInstant()
                            } else {
                                throw error
                            }
                        }
                    } else if AppleSpeechEngine.isAvailableOnThisOS {
                        self.transcriber = SessionTranscriber.appleInstant()
                    }
                }
                var priorSegments: [TranscriptSegment] = []
                var priorInsights: [CallInsight] = []
                var priorAudioSHA256: String? = nil
                var priorTranscriptSHA256: String? = nil
                var baseOffset: Double = 0
                var baseElapsed: Int = 0

                if let prev = previousSession {
                    let loaded = try await Task.detached(priority: .userInitiated) { () -> (Double, String?, String?, [TranscriptSegment], [CallInsight]) in
                        let checkPresent: (URL) throws -> Bool = { url in
                            do {
                                _ = try url.checkResourceIsReachable()
                                return true
                            } catch {
                                func isMissing(_ err: Error) -> Bool {
                                    let ns = err as NSError
                                    if ns.domain == NSCocoaErrorDomain && (ns.code == NSFileReadNoSuchFileError || ns.code == NSFileNoSuchFileError) { return true }
                                    if ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOENT) { return true }
                                    if let u = ns.userInfo[NSUnderlyingErrorKey] as? Error { return isMissing(u) }
                                    return false
                                }
                                if isMissing(error) { return false }
                                throw error
                            }
                        }
                        let stub = prev.directory.appendingPathComponent(".recording.m4a.icloud")
                        if try checkPresent(stub) {
                            throw NSError(domain: "Record", code: 503, userInfo: [
                                NSLocalizedDescriptionKey: "Previous audio is still in iCloud. Open the recording to download it before continuing."
                            ])
                        }
                        // Reject stale iCloud copies (.downloaded/.notDownloaded) before mutating an existing recording,
                        // while allowing freshly written local files that haven't finished uploading yet.
                        var freshAudio = URL(fileURLWithPath: prev.audioURL.path)
                        freshAudio.removeAllCachedResourceValues()
                        let audioRV = try freshAudio.resourceValues(forKeys: [
                            .isUbiquitousItemKey,
                            .ubiquitousItemDownloadingStatusKey,
                            .ubiquitousItemIsUploadedKey,
                            .ubiquitousItemIsUploadingKey
                        ])
                        guard let audioIsUbiq = audioRV.isUbiquitousItem else {
                            throw NSError(domain: "Record", code: 503, userInfo: [
                                NSLocalizedDescriptionKey: "Couldn't verify iCloud sync status for previous audio. Wait a moment before continuing."
                            ])
                        }
                        let audioFreshLocal = (audioRV.ubiquitousItemDownloadingStatus == nil)
                            && (audioRV.ubiquitousItemIsUploaded == false || audioRV.ubiquitousItemIsUploading == true)
                        if audioIsUbiq && !audioFreshLocal && audioRV.ubiquitousItemDownloadingStatus != .current {
                            throw NSError(domain: "Record", code: 503, userInfo: [
                                NSLocalizedDescriptionKey: "Previous recording has a newer version in iCloud. Wait for sync before continuing."
                            ])
                        }
                        var dur: Double = 0
                        if try checkPresent(prev.audioURL) {
                            let af = try AVAudioFile(forReading: prev.audioURL)
                            let sr = af.processingFormat.sampleRate
                            dur = sr > 0 ? Double(af.length) / sr : 0
                        }
                        let sha = ModelManager.sha256Hex(of: prev.audioURL)
                        guard dur > 0, let sha else {
                            throw NSError(domain: "Record", code: 504, userInfo: [
                                NSLocalizedDescriptionKey: "Couldn't read previous audio to continue. Wait for iCloud download or start a new recording."
                            ])
                        }
                        // Refuse continuation if an earlier part left unmixed non-empty or evicted raw WAVs behind.
                        let wavCheck = try RecordingStorage.inspectUnmixedRawWavParts(in: prev.directory)
                        for emptyURL in wavCheck.emptyLeftoverURLs {
                            try? FileManager.default.removeItem(at: emptyURL)
                        }
                        if wavCheck.hasBlockingParts {
                            throw NSError(domain: "Record", code: 505, userInfo: [
                                NSLocalizedDescriptionKey: "A previous recording part did not finish mixing. Recover or inspect the folder before continuing."
                            ])
                        }
                        var segs: [TranscriptSegment] = []
                        var trSHA: String? = nil
                        let jsonStub = prev.directory.appendingPathComponent(".transcript.json.icloud")
                        if try checkPresent(jsonStub) {
                            throw NSError(domain: "Record", code: 503, userInfo: [
                                NSLocalizedDescriptionKey: "Previous transcript is still in iCloud. Open the recording to download it before continuing."
                            ])
                        }
                        if try checkPresent(prev.transcriptJSONURL) {
                            var freshJSON = URL(fileURLWithPath: prev.transcriptJSONURL.path)
                            freshJSON.removeAllCachedResourceValues()
                            let jsonRV = try freshJSON.resourceValues(forKeys: [
                                .isUbiquitousItemKey,
                                .ubiquitousItemDownloadingStatusKey,
                                .ubiquitousItemIsUploadedKey,
                                .ubiquitousItemIsUploadingKey
                            ])
                            guard let jsonIsUbiq = jsonRV.isUbiquitousItem else {
                                throw NSError(domain: "Record", code: 503, userInfo: [
                                    NSLocalizedDescriptionKey: "Couldn't verify iCloud sync status for previous transcript. Wait a moment before continuing."
                                ])
                            }
                            let jsonFreshLocal = (jsonRV.ubiquitousItemDownloadingStatus == nil)
                                && (jsonRV.ubiquitousItemIsUploaded == false || jsonRV.ubiquitousItemIsUploading == true)
                            if jsonIsUbiq && !jsonFreshLocal && jsonRV.ubiquitousItemDownloadingStatus != .current {
                                throw NSError(domain: "Record", code: 503, userInfo: [
                                    NSLocalizedDescriptionKey: "Previous transcript has a newer version in iCloud. Wait for sync before continuing."
                                ])
                            }
                            trSHA = ModelManager.sha256Hex(of: prev.transcriptJSONURL)
                            let data = try Data(contentsOf: prev.transcriptJSONURL)
                            let stored = try JSONDecoder().decode([StoredSegment].self, from: data)
                            segs = stored.map { s in
                                TranscriptSegment(
                                    speaker: s.speaker.lowercased() == "me" ? .me : .call,
                                    speakerLabel: s.speaker,
                                    offsetSeconds: s.t,
                                    text: s.text,
                                    words: s.words.map { WordTimestamp(w: $0.w, t: $0.t) }
                                )
                            }
                        } else {
                            let mdStub = prev.directory.appendingPathComponent(".transcript.md.icloud")
                            if try checkPresent(mdStub) {
                                throw NSError(domain: "Record", code: 503, userInfo: [
                                    NSLocalizedDescriptionKey: "Previous Markdown transcript is still in iCloud. Open the recording to download it before continuing."
                                ])
                            }
                            if try checkPresent(prev.transcriptURL) {
                                var freshMD = URL(fileURLWithPath: prev.transcriptURL.path)
                                freshMD.removeAllCachedResourceValues()
                                let mdRV = try freshMD.resourceValues(forKeys: [
                                    .isUbiquitousItemKey,
                                    .ubiquitousItemDownloadingStatusKey,
                                    .ubiquitousItemIsUploadedKey,
                                    .ubiquitousItemIsUploadingKey
                                ])
                                guard let mdIsUbiq = mdRV.isUbiquitousItem else {
                                    throw NSError(domain: "Record", code: 503, userInfo: [
                                        NSLocalizedDescriptionKey: "Couldn't verify iCloud sync status for previous Markdown transcript. Wait a moment before continuing."
                                    ])
                                }
                                let mdFreshLocal = (mdRV.ubiquitousItemDownloadingStatus == nil)
                                    && (mdRV.ubiquitousItemIsUploaded == false || mdRV.ubiquitousItemIsUploading == true)
                                if mdIsUbiq && !mdFreshLocal && mdRV.ubiquitousItemDownloadingStatus != .current {
                                    throw NSError(domain: "Record", code: 503, userInfo: [
                                        NSLocalizedDescriptionKey: "Previous Markdown transcript has a newer version in iCloud. Wait for sync before continuing."
                                    ])
                                }
                                trSHA = ModelManager.sha256Hex(of: prev.transcriptURL)
                                let md = try String(contentsOf: prev.transcriptURL, encoding: .utf8)
                                let strict = RecordingStorage.parseMarkdownSegmentsStrict(md)
                                if strict.hasUnparsedContent {
                                    throw NSError(domain: "Record", code: 504, userInfo: [
                                        NSLocalizedDescriptionKey: "Previous Markdown transcript contains custom or multiline formatting. Start a new recording instead of overwriting it."
                                    ])
                                }
                                segs = strict.segments.map { p in
                                    TranscriptSegment(
                                        speaker: p.speaker.lowercased() == "me" ? .me : .call,
                                        speakerLabel: p.speaker,
                                        offsetSeconds: p.offsetSeconds,
                                        text: p.text,
                                        words: []
                                    )
                                }
                            }
                        }
                        let ins = prev.readInsights()
                        return (dur, sha, trSHA, segs, ins)
                    }.value
                    baseOffset = loaded.0
                    baseElapsed = Int(loaded.0.rounded())
                    priorAudioSHA256 = loaded.1
                    priorTranscriptSHA256 = loaded.2
                    priorSegments = loaded.3
                    priorInsights = loaded.4
                }
                try Task.checkCancellation()

                let session = try previousSession?.nextPart() ?? SessionFiles.create(mode: mode)
                self.reservedSessionDirectory = session.directory.resolvingSymlinksInPath().standardizedFileURL
                let sessionTranscriber = self.transcriber
                self.activeSessionTranscriber = sessionTranscriber
                let ingestTranscriber = useStreaming ? sessionTranscriber : nil
                ingestTranscriber?.prepareBuffers()

                // Start capture FIRST so cold model loading never delays or misses the start of a call.
                let captureBaseOffset = baseOffset
                try await self.capture.start(
                    session: session,
                    initialVideoOffset: captureBaseOffset,
                    onAudio: { speaker, offset, samples in
                        ingestTranscriber?.ingest(speaker: speaker, offsetSeconds: captureBaseOffset + offset, samples: samples)
                    },
                    onStreamError: { [weak self] error in
                        Task { @MainActor [weak self] in
                            guard let self, self.isRecording || self.state == .starting else { return }
                            self.errorMessage = error.localizedDescription
                            self.stop()
                        }
                    },
                    onVideoStopped: { [weak self] seg, error in
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            if let seg, let active = self.activeSession {
                                var existing = SessionFiles.loadVideoSegments(in: active.directory)
                                existing.append(seg)
                                SessionFiles.saveVideoSegments(existing, in: active.directory)
                            }
                            self.isScreenCaptureActive = false
                            if case .recording(_, let startedAt) = self.state {
                                self.state = .recording(mode: .voiceOnly, startedAt: startedAt)
                            }
                            if let error {
                                self.errorMessage = "Screen video stopped (audio still recording): \(error.localizedDescription)"
                            }
                        }
                    }
                )
                try Task.checkCancellation()

                // Always initialize ALL session state cleanly AFTER capture.start succeeds (never corrupt displayed UI on startup failure).
                self.activePriorAudioSHA256 = isFresh ? nil : priorAudioSHA256
                self.activePriorTranscriptSHA256 = isFresh ? nil : priorTranscriptSHA256
                self.activePriorSegments = isFresh ? [] : priorSegments
                self.activeCurrentSegments = []
                self.liveSpeakerOverrides = []
                self.segments = self.activePriorSegments
                self.liveNotes = initialNotes
                self.liveNotesDirty = false
                self.insights = isFresh ? [] : priorInsights
                self.closeInsightDetail()
                self.hasUnreadInsights = false
                self.elapsedSeconds = baseElapsed
                self.isScreenCaptureActive = (mode == .voiceAndScreen)
                self.isTogglingScreen = false
                self.draftMe = ""
                self.draftCall = ""
                session.linkAsCurrent()
                self.activeSession = session
                self.activeStreaming = useStreaming
                self.activeBaseOffset = baseOffset
                if let old = self.sleepActivity { ProcessInfo.processInfo.endActivity(old) }
                self.sleepActivity = ProcessInfo.processInfo.beginActivity(
                    options: [.idleSystemSleepDisabled, .suddenTerminationDisabled, .automaticTerminationDisabled],
                    reason: "Recording audio and screen"
                )

                let captureStartedAt = Date.now
                self.state = .recording(mode: mode, startedAt: captureStartedAt)
                self.startTimer(from: captureStartedAt, baseElapsed: baseElapsed)
                let seedIDs = self.insights.map(\.id)
                let seedTitles = self.insights.compactMap(\.subject)
                Task.detached(priority: .utility) {
                    await InsightsEngine.shared.resetSession(existingStableIDs: seedIDs, existingTitles: seedTitles)
                }
                self.startInsightsLoop(session: session, runHook: useStreaming && useInsights)

                // Load live streaming transcriber concurrently; if Cohere fails, disable ingestion cleanly (batch fallback still runs on stop).
                if useStreaming, let transcriber = sessionTranscriber {
                    self.modelLoadTask = Task { [weak self] in
                        do {
                            try await transcriber.startStreamingLoop { [weak self] update in
                                await MainActor.run {
                                    self?.applyLiveUpdate(update)
                                }
                            }
                        } catch {
                            transcriber.disableIngestion()
                            await MainActor.run {
                                self?.errorMessage = "Live transcription unavailable: \(error.localizedDescription)"
                            }
                        }
                    }
                }
            } catch {
                _ = await self.capture.stop()
                if let prev = previousSession {
                    // Clean up any confirmed 0-frame WAV remnants created during failed continuation startup.
                    if let wavCheck = try? RecordingStorage.inspectUnmixedRawWavParts(in: prev.directory) {
                        for emptyURL in wavCheck.emptyLeftoverURLs {
                            try? FileManager.default.removeItem(at: emptyURL)
                        }
                    }
                }
                self.activeSession = nil
                self.activeSessionTranscriber = nil
                self.activePriorAudioSHA256 = nil
                self.activePriorTranscriptSHA256 = nil
                self.activePriorSegments = []
                self.activeCurrentSegments = []
                self.liveSpeakerOverrides = []
                self.reservedSessionDirectory = nil
                if case .starting = self.state, self.stopTask == nil {
                    self.state = .idle
                    self.activatePendingCohereIfIdle()
                }
                if !(error is CancellationError) {
                    self.errorMessage = error.localizedDescription
                }
            }
        }
    }

    /// Seamlessly toggles screen video ON or OFF mid-recording without interrupting audio or live transcription.
    func toggleScreenCapture() {
        guard case .recording(_, let startedAt) = state,
              let session = activeSession,
              !isTogglingScreen else { return }
        isTogglingScreen = true
        errorMessage = nil

        let turningOn = !isScreenCaptureActive
        let currentOffset = activeBaseOffset + capture.currentAudioOffsetSeconds
        screenToggleTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.isTogglingScreen = false
                self.screenToggleTask = nil
            }
            if turningOn {
                let videoURL = session.videoPartURL(forIndex: session.nextAvailableVideoPartIndex())
                do {
                    try await self.capture.startScreenVideo(outputURL: videoURL, startOffset: currentOffset)
                    if case .recording(_, _) = self.state {
                        self.isScreenCaptureActive = true
                        self.state = .recording(mode: .voiceAndScreen, startedAt: startedAt)
                    }
                } catch {
                    self.errorMessage = "Screen video unavailable (audio still recording): \(error.localizedDescription)"
                }
            } else {
                let (seg, err) = await self.capture.stopScreenVideo()
                if let seg {
                    var existing = SessionFiles.loadVideoSegments(in: session.directory)
                    if !existing.contains(where: { $0.file == seg.file }) {
                        existing.append(seg)
                        SessionFiles.saveVideoSegments(existing, in: session.directory)
                    }
                }
                self.isScreenCaptureActive = false
                if case .recording(_, _) = self.state {
                    self.state = .recording(mode: .voiceOnly, startedAt: startedAt)
                }
                if let err {
                    self.errorMessage = err.localizedDescription
                }
            }
        }
    }

    func stop() {
        _ = stopAndWaitTask()
    }

    func stopAndWait() async {
        await stopAndWaitTask()?.value
    }

    @discardableResult
    private func stopAndWaitTask() -> Task<Void, Never>? {
        if let existing = stopTask { return existing }
        if case .starting = state {
            let pendingStart = startTask
            startTask?.cancel()
            let task = Task { [weak self] in
                guard let self else { return }
                // Synchronously cut off audio acceptance even if startup is waiting on screen permissions.
                await self.capture.stopAudioImmediately()
                await pendingStart?.value
                if case .recording = self.state {
                    self.stopTask = nil
                    await self.stopAndWaitTask()?.value
                } else {
                    _ = await self.capture.stop()
                    self.activeSession = nil
                    self.reservedSessionDirectory = nil
                    self.state = .idle
                    self.stopTask = nil
                }
            }
            stopTask = task
            return task
        }
        guard case .recording = state else { return nil }

        timerTask?.cancel()
        timerTask = nil
        liveWriteTask?.cancel()
        liveWriteTask = nil
        let pendingModelLoad = modelLoadTask
        modelLoadTask?.cancel()
        modelLoadTask = nil
        let pendingScreenToggle = screenToggleTask
        screenToggleTask = nil
        insightsTask?.cancel()
        insightsTask = nil
        state = .transcribing

        let session = activeSession
        let pinnedTranscriber = activeSessionTranscriber ?? transcriber
        let wasStreaming = activeStreaming
        let batchBaseOffset = activeBaseOffset
        let expectedPriorAudioSHA = activePriorAudioSHA256
        let expectedPriorTranscriptSHA = activePriorTranscriptSHA256

        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if let act = self.sleepActivity {
                    ProcessInfo.processInfo.endActivity(act)
                    self.sleepActivity = nil
                }
                self.isScreenCaptureActive = false
                self.isTogglingScreen = false
                self.activeSession = nil
                self.activeSessionTranscriber = nil
                self.activePriorAudioSHA256 = nil
                self.activePriorTranscriptSHA256 = nil
                self.activePriorSegments = []
                self.activeCurrentSegments = []
                self.liveSpeakerOverrides = []
                self.liveNotesDirty = false
                self.reservedSessionDirectory = nil
                self.stopTask = nil
                self.state = .idle
                self.activatePendingCohereIfIdle()
            }

            // Cut off physical microphone & system audio IMMEDIATELY before waiting on any delayed screen toggle or video writer!
            await self.capture.stopAudioImmediately()
            await pendingScreenToggle?.value
            if let captureErr = await self.capture.stop() {
                self.errorMessage = captureErr.localizedDescription
            }
            let newlyCompletedVideoSegments = self.capture.drainCompletedVideoSegments()
            if let session, !newlyCompletedVideoSegments.isEmpty {
                var merged = SessionFiles.loadVideoSegments(in: session.directory)
                for seg in newlyCompletedVideoSegments where !merged.contains(where: { $0.file == seg.file }) {
                    merged.append(seg)
                }
                SessionFiles.saveVideoSegments(merged, in: session.directory)
            }
            // Join any in-flight model load before stopping streaming so startStreamingLoop can't race stopStreaming.
            await pendingModelLoad?.value

            var transcriptionFailed = false
            if wasStreaming {
                if let finalUpdate = await pinnedTranscriber?.stopStreaming(unloadModel: false) {
                    self.applyLiveUpdate(finalUpdate, finalFlush: true)
                }
                self.draftMe = ""
                self.draftCall = ""
            }

            // If Cohere finished downloading during capture, validate & promote it before the post-call pass.
            if let readyFolder = self.pendingCohereFolder {
                self.pendingCohereFolder = nil
                _ = await self.promoteCohereModel(folder: readyFolder, allowDuringTranscribing: true)
            }

            let genericCallLabels: Set<String> = ["call", "speaker 1", "remote"]
            let applyLiveOverrides: ([TranscriptSegment]) -> [TranscriptSegment] = { input in
                guard !self.liveSpeakerOverrides.isEmpty else { return input }
                var out = input
                let currentCallAllOverrides = self.liveSpeakerOverrides.filter { $0.channel == .call && $0.applyToAll && $0.isCurrentPart }
                let unambiguousSingleCallRename = Set(currentCallAllOverrides.map { $0.originalLabel.lowercased() }).count == 1
                for ov in self.liveSpeakerOverrides {
                    if ov.applyToAll {
                        let exactMatches = out.indices.filter {
                            out[$0].speaker == ov.channel
                                && out[$0].displaySpeaker.caseInsensitiveCompare(ov.originalLabel) == .orderedSame
                        }
                        if !exactMatches.isEmpty {
                            for i in exactMatches { out[i].speakerLabel = ov.newLabel }
                        } else if ov.channel == .call && ov.isCurrentPart && unambiguousSingleCallRename {
                            // Fallback ONLY when batch produced a genuinely generic label (e.g. "Call") and there was
                            // one unambiguous current-part remote rename (never rename unrelated named participants!).
                            let callIndices = out.indices.filter { out[$0].speaker == .call }
                            let distinctCallLabels = Set(callIndices.map { out[$0].displaySpeaker.lowercased() })
                            if distinctCallLabels.count == 1,
                               let onlyLabel = distinctCallLabels.first,
                               genericCallLabels.contains(onlyLabel) {
                                for i in callIndices { out[i].speakerLabel = ov.newLabel }
                            }
                        }
                    } else if ov.isCurrentPart {
                        // Restrict single-segment replay strictly to matching physical channel (.me vs .call)!
                        let sameChannel = out.indices.filter { out[$0].speaker == ov.channel }
                        if let nearest = sameChannel.min(by: { abs(out[$0].offsetSeconds - ov.offset) < abs(out[$1].offsetSeconds - ov.offset) }),
                           abs(out[nearest].offsetSeconds - ov.offset) <= 4.0 {
                            out[nearest].speakerLabel = ov.newLabel
                        }
                    }
                }
                return out
            }

            let batchTranscriber = self.transcriber ?? pinnedTranscriber
            if let session, let transcriber = batchTranscriber {
                do {
                    let batch = applyLiveOverrides(try await transcriber.transcribeSession(session, baseOffset: batchBaseOffset))
                    if !batch.isEmpty {
                        self.segments = (self.activePriorSegments + batch).sorted { $0.offsetSeconds < $1.offsetSeconds }
                    }
                } catch {
                    // If Cohere failed at runtime, fall back to 0 MB Apple SpeechAnalyzer so the transcript isn't lost.
                    if transcriber.isCohereBacked && AppleSpeechEngine.isAvailableOnThisOS {
                        do {
                            let fallback = applyLiveOverrides(try await SessionTranscriber.appleInstant().transcribeSession(session, baseOffset: batchBaseOffset))
                            if !fallback.isEmpty {
                                self.segments = (self.activePriorSegments + fallback).sorted { $0.offsetSeconds < $1.offsetSeconds }
                            }
                            self.transcriber = SessionTranscriber.appleInstant()
                            self.activeCohereFolder = nil
                        } catch {
                            transcriptionFailed = true
                            self.errorMessage = "Transcription failed: \(error.localizedDescription)"
                        }
                    } else {
                        transcriptionFailed = true
                        self.errorMessage = "Transcription failed: \(error.localizedDescription)"
                    }
                }
            } else {
                // Missing speech engine (e.g. macOS 15 before Cohere downloads): treat as pending so audio is NEVER deleted.
                transcriptionFailed = true
                if self.errorMessage == nil {
                    self.errorMessage = "Audio saved — transcription pending model download."
                }
                if wasStreaming {
                    await pinnedTranscriber?.unload()
                }
            }

            // Wait for any pending checkpoint and write the final authoritative transcript.
            await self.checkpointTask?.value
            if let session {
                // Measure raw WAV files directly (recording.m4a does not exist yet on a fresh recording).
                let capturedDur = [session.meWavURL, session.callWavURL].compactMap { url -> Double? in
                    guard let f = try? AVAudioFile(forReading: url), f.processingFormat.sampleRate > 0 else { return nil }
                    return Double(f.length) / f.processingFormat.sampleRate
                }.max() ?? 0
                let allVideoSegments = SessionFiles.loadVideoSegments(in: session.directory)
                // Never delete a recording if transcription failed, video was captured, or >1.5s of audio was captured.
                if !transcriptionFailed && allVideoSegments.isEmpty && session.mode == .voiceOnly && session.partIndex == 1 && self.segments.isEmpty && capturedDur < 1.5 {
                    try? FileManager.default.removeItem(at: session.directory)
                } else {
                    // Publish verified audio FIRST (retaining raw WAVs until transcript is ALSO durably written).
                    let remuxSingle = (allVideoSegments.count == 1 && allVideoSegments[0].startOffset < 1.0 && session.partIndex == 1)
                    var mixedOK = false
                    do {
                        let duration = try await self.fileSync.mixAudio(
                            for: session,
                            remuxSingleVideo: remuxSingle,
                            expectedPriorSHA256: expectedPriorAudioSHA,
                            deleteRawTracks: false
                        )
                        mixedOK = true
                        if duration > 0 {
                            self.elapsedSeconds = Int(duration.rounded())
                        }
                    } catch {
                        self.errorMessage = "Failed to mix recording.m4a: \(error.localizedDescription)"
                    }
                    guard mixedOK else {
                        self.lastSession = nil
                        self.recentSessions = SessionFiles.recentSessions(limit: 10)
                        NativeSearchStore.shared.reload()
                        SessionFiles.unlinkCurrent()
                        return
                    }

                    // Reconcile concurrent transcript edits (JSON or Markdown-only) without truncating concurrent additions!
                    var finalSegments = self.segments
                    if session.partIndex > 1, let expectedTrSHA = expectedPriorTranscriptSHA {
                        let priorCount = self.activePriorSegments.count
                        let newPart = Array(self.segments.dropFirst(min(priorCount, self.segments.count)))
                        let cutoff = max(0, batchBaseOffset - 0.15)
                        if FileManager.default.fileExists(atPath: session.transcriptJSONURL.path),
                           let currentSHA = ModelManager.sha256Hex(of: session.transcriptJSONURL),
                           currentSHA != expectedTrSHA,
                           let data = try? Data(contentsOf: session.transcriptJSONURL),
                           let stored = try? JSONDecoder().decode([StoredSegment].self, from: data) {
                            let refreshedPrior = stored.filter { $0.t < cutoff }.map { s in
                                TranscriptSegment(
                                    speaker: s.speaker.lowercased() == "me" ? .me : .call,
                                    speakerLabel: s.speaker,
                                    offsetSeconds: s.t,
                                    text: s.text,
                                    words: s.words.map { WordTimestamp(w: $0.w, t: $0.t) }
                                )
                            }
                            finalSegments = (refreshedPrior + newPart).sorted { $0.offsetSeconds < $1.offsetSeconds }
                            self.segments = finalSegments
                        } else if !FileManager.default.fileExists(atPath: session.transcriptJSONURL.path),
                                  FileManager.default.fileExists(atPath: session.transcriptURL.path),
                                  let currentSHA = ModelManager.sha256Hex(of: session.transcriptURL),
                                  currentSHA != expectedTrSHA,
                                  let md = try? String(contentsOf: session.transcriptURL, encoding: .utf8) {
                            let strict = RecordingStorage.parseMarkdownSegmentsStrict(md)
                            if !strict.hasUnparsedContent {
                                let refreshedPrior = strict.segments.filter { $0.offsetSeconds < cutoff }.map { p in
                                    TranscriptSegment(
                                        speaker: p.speaker.lowercased() == "me" ? .me : .call,
                                        speakerLabel: p.speaker,
                                        offsetSeconds: p.offsetSeconds,
                                        text: p.text,
                                        words: []
                                    )
                                }
                                finalSegments = (refreshedPrior + newPart).sorted { $0.offsetSeconds < $1.offsetSeconds }
                                self.segments = finalSegments
                            }
                        }
                    }

                    var transcriptSavedOK = false
                    do {
                        try await self.fileSync.writeTranscript(finalSegments, to: session)
                        transcriptSavedOK = true
                    } catch {
                        self.errorMessage = "Failed to save transcript.md: \(error.localizedDescription)"
                    }
                    guard transcriptSavedOK else {
                        // Keep raw WAV tracks intact when transcript save fails so audio/transcript are never silently lost.
                        self.lastSession = nil
                        self.recentSessions = SessionFiles.recentSessions(limit: 10)
                        NativeSearchStore.shared.reload()
                        SessionFiles.unlinkCurrent()
                        return
                    }
                    // Both canonical M4A and transcript artifacts are durable — now remove temporary raw WAVs.
                    session.removeRawWavTracks()
                    self.lastSession = session
                    UserDefaults.standard.set(session.directory.path, forKey: Self.lastFinalizedSessionKey)

                    let fullText = finalSegments.map(\.text).joined(separator: " ")
                    let sessionDir = session.directory
                    // Only write notes if the user actually modified notes during this session (never clobber newer notes from iCloud on unchanged Continue).
                    let notesDidMutate = self.liveNotesDirty || (session.partIndex == 1 && !self.liveNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if notesDidMutate {
                        if !MeetingSummaryGenerator.writeUserNotes(self.liveNotes, in: sessionDir) {
                            self.errorMessage = self.errorMessage ?? "Failed to save session notes."
                        }
                    }
                    let notesForSummary = notesDidMutate
                        ? self.liveNotes
                        : MeetingSummaryGenerator.readUserNotes(in: sessionDir)
                    Task.detached(priority: .utility) {
                        if let newTitle = await RecordingTitleGenerator.generateAndSave(transcript: fullText, in: sessionDir) {
                            await MainActor.run { NativeSearchStore.shared.applyTitle(newTitle, forDirectory: sessionDir) }
                        }
                        _ = await MeetingSummaryGenerator.generateAndSave(
                            transcript: fullText,
                            userNotes: notesForSummary,
                            in: sessionDir,
                            force: true
                        )
                    }
                }
                self.recentSessions = SessionFiles.recentSessions(limit: 10)
                NativeSearchStore.shared.reload()
            }
            SessionFiles.unlinkCurrent()
        }
        stopTask = task
        return task
    }

    private func applyLiveUpdate(_ update: SessionTranscriber.LiveUpdate, finalFlush: Bool = false) {
        if !update.committed.isEmpty {
            activeCurrentSegments.append(contentsOf: update.committed)
            activeCurrentSegments = SessionTranscriber.deduplicateSpeakerBleed(activeCurrentSegments)
            segments = activePriorSegments + activeCurrentSegments
            if !finalFlush, let session = activeSession {
                scheduleCheckpoint(segments: segments, session: session)
            }
        }
        draftCall = update.draftCall
        draftMe = SessionTranscriber.isEchoDraft(
            update.draftMe,
            against: update.draftCall,
            recentSegments: segments,
            currentElapsed: Double(elapsedSeconds)
        )
            ? ""
            : update.draftMe
        if !finalFlush, let session = activeSession {
            liveWriteTask?.cancel()
            // Persist ALL committed segments to live.txt (not just last 40) for full crash recovery without mutating canonical transcript.md.
            let committedLines = segments.map(\.markdownLine)
            let dMe = draftMe
            let dCall = draftCall
            liveWriteTask = Task { [fileSync] in
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled else { return }
                var lines = committedLines
                if !dMe.isEmpty { lines.append("[live] **Me:** \(dMe)") }
                if !dCall.isEmpty { lines.append("[live] **Call:** \(dCall)") }
                await fileSync.writeLive(lines.joined(separator: "\n"), to: session)
            }
        }
    }

    private func scheduleCheckpoint(segments: [TranscriptSegment], session: SessionFiles) {
        // Canonical transcript.md/transcript.json are published ONLY after verified audio finalization on Stop;
        // live crash recovery is written continuously to `live.txt`.
    }

    func toggleInsightDetail(_ item: CallInsight) {
        if selectedInsight?.id == item.id {
            closeInsightDetail()
        } else {
            selectedInsight = item
            overlay.showDetail(item, store: self)
        }
    }

    func closeInsightDetail() {
        selectedInsight = nil
        overlay.showDetail(nil, store: self)
    }

    func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func copyTranscript() {
        copy(segments.map(\.markdownLine).joined(separator: "\n"))
    }

    /// Updates speaker attribution for a live or recently-finished segment in the Recall Panel,
    /// persists to disk if a session folder exists, and records the correction in SpeakerProfileStore.
    func updateSpeaker(segmentID: UUID, newLabel: String, applyToAll: Bool) {
        let trimmed = newLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let idx = segments.firstIndex(where: { $0.id == segmentID }) else { return }
        let oldLabel = segments[idx].displaySpeaker
        let targetChannel = segments[idx].speaker
        let targetOffset = segments[idx].offsetSeconds
        let isCurrentPartSegment = activeCurrentSegments.contains(where: { $0.id == segmentID })

        if applyToAll {
            for i in segments.indices where segments[i].speaker == targetChannel && segments[i].displaySpeaker.caseInsensitiveCompare(oldLabel) == .orderedSame {
                segments[i].speakerLabel = trimmed
            }
            for i in activePriorSegments.indices where activePriorSegments[i].speaker == targetChannel && activePriorSegments[i].displaySpeaker.caseInsensitiveCompare(oldLabel) == .orderedSame {
                activePriorSegments[i].speakerLabel = trimmed
            }
            for i in activeCurrentSegments.indices where activeCurrentSegments[i].speaker == targetChannel && activeCurrentSegments[i].displaySpeaker.caseInsensitiveCompare(oldLabel) == .orderedSame {
                activeCurrentSegments[i].speakerLabel = trimmed
            }
        } else {
            segments[idx].speakerLabel = trimmed
            if let pIdx = activePriorSegments.firstIndex(where: { $0.id == segmentID }) {
                activePriorSegments[pIdx].speakerLabel = trimmed
            }
            if let cIdx = activeCurrentSegments.firstIndex(where: { $0.id == segmentID }) {
                activeCurrentSegments[cIdx].speakerLabel = trimmed
            }
        }
        // Record overrides for current-part segments (or applyToAll) across both .recording and .transcribing;
        // never replay a single-segment historical edit onto newly recorded segments!
        let isInFlightSession: Bool
        switch state {
        case .recording, .transcribing: isInFlightSession = true
        case .idle, .starting: isInFlightSession = false
        }
        if isInFlightSession && (applyToAll || isCurrentPartSegment) {
            liveSpeakerOverrides.append((channel: targetChannel, offset: targetOffset, originalLabel: oldLabel, newLabel: trimmed, applyToAll: applyToAll, isCurrentPart: isCurrentPartSegment))
        }

        let dir = (activeSession ?? lastSession)?.directory
        if let dir, case .idle = state {
            let records = segments.map { ($0.displaySpeaker, $0.offsetSeconds, $0.text, $0.words) }
            try? SessionFiles.saveUpdatedSpeakerLabels(records: records, in: dir)
            NativeSearchStore.shared.reload()
        }

        let audioSlice = dir.flatMap { SessionFiles.extractAudioSlice16k(in: $0, startSeconds: targetOffset) }
        SpeakerProfileStore.shared.recordCorrection(
            recordingDirectory: dir,
            originalLabel: oldLabel,
            correctedLabel: trimmed,
            audioSample16k: audioSlice
        )
    }

    func updateLiveNotes(_ text: String) {
        liveNotes = text
        liveNotesDirty = true
        let dir = (activeSession ?? lastSession)?.directory
        notesSaveTask?.cancel()
        guard let dir else { return }
        notesSaveTask = Task {
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            MeetingSummaryGenerator.writeUserNotes(text, in: dir)
        }
    }

    func openLastSession() {
        commitPendingDelete()
        guard let url = lastSession?.directory ?? recentSessions.first?.directory else { return }
        NativeSearchWindowController.shared.show(selectingDirectory: url)
    }

    /// Starts a 10-second reversible delete countdown for the finished recording.
    /// Actual disk deletion occurs when 10s elapse or when the user takes another action (e.g. New Recording).
    func requestDeleteLastSession() {
        guard case .idle = state, let target = lastSession, pendingDeleteSession == nil else { return }
        pendingDeleteTask?.cancel()
        pendingDeleteSession = target
        pendingDeleteRemaining = 10
        pendingDeleteTask = Task { @MainActor [weak self] in
            for remaining in stride(from: 9, through: 0, by: -1) {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self, self.pendingDeleteSession != nil else { return }
                if remaining == 0 {
                    self.commitPendingDelete()
                } else {
                    self.pendingDeleteRemaining = remaining
                }
            }
        }
    }

    func undoPendingDelete() {
        pendingDeleteTask?.cancel()
        pendingDeleteTask = nil
        pendingDeleteSession = nil
        pendingDeleteRemaining = 0
    }

    func commitPendingDelete() {
        pendingDeleteTask?.cancel()
        pendingDeleteTask = nil
        guard let target = pendingDeleteSession else { return }
        pendingDeleteSession = nil
        pendingDeleteRemaining = 0
        deleteSessionImmediately(target)
    }

    func confirmDeleteLastSession(in window: NSWindow? = nil) {
        guard case .idle = state, let target = lastSession else { return }
        let targetDir = target.directory.resolvingSymlinksInPath().standardizedFileURL
        let title = NativeSearchStore.shared.recordings.first(where: {
            $0.dirURL.resolvingSymlinksInPath().standardizedFileURL == targetDir
        })?.title
            ?? recentSessions.first(where: {
                $0.directory.resolvingSymlinksInPath().standardizedFileURL == targetDir
            })?.label
            ?? "this recording"
        // Capture the exact immutable session at confirmation time so a background change never deletes a different recording.
        let capturedTarget = target
        RecallDeleteConfirmation.confirm(.recording(title: title), in: window ?? overlay.currentPanel) {
            guard case .idle = self.state else { return }
            self.pendingDeleteTask?.cancel()
            self.pendingDeleteTask = nil
            self.pendingDeleteSession = nil
            self.pendingDeleteRemaining = 0
            self.deleteSessionImmediately(capturedTarget)
        }
    }

    private func deleteSessionImmediately(_ target: SessionFiles) {
        let targetDir = target.directory.resolvingSymlinksInPath().standardizedFileURL
        if FileManager.default.fileExists(atPath: targetDir.path) {
            do {
                _ = try SessionFiles.deleteSafely(targetDir, allowedRoots: Self.allowedStorageRoots())
            } catch {
                errorMessage = error.localizedDescription
                return
            }
        }
        let transcriptKey = target.transcriptURL.resolvingSymlinksInPath().standardizedFileURL.path
        Task.detached(priority: .utility) {
            await InsightsEngine.shared.removeTranscript(rawKey: transcriptKey)
        }
        clearLastSessionIfMatching(targetDir)
        NativeSearchStore.shared.removeRecordingForDirectory(targetDir)
        NativeSearchStore.shared.reload()
    }

    func openSession(_ url: URL) {
        commitPendingDelete()
        NativeSearchWindowController.shared.show(selectingDirectory: url)
    }

    func openRecordingsSearch() {
        commitPendingDelete()
        NativeSearchWindowController.shared.show()
    }

    func toggleRecordingsSearch() {
        if !NativeSearchWindowController.shared.isOpen {
            commitPendingDelete()
        }
        NativeSearchWindowController.shared.toggleWindow()
    }

    /// Opens the Recall overlay ready to start a new recording.
    /// If idle with a finished session still displayed, clears it so the Ready to record screen is shown immediately.
    func openOverlayForNewRecording() {
        if case .idle = state {
            commitPendingDelete()
            segments = []
            draftMe = ""
            draftCall = ""
            liveNotes = ""
            lastSession = nil
            insights = []
            hasUnreadInsights = false
            selectedInsight = nil
            overlay.showDetail(nil, store: self)
            resetToTranscriptTabTrigger &+= 1
        }
        overlay.show(store: self, activate: true)
    }

    static func hasFullDiskAccess() -> Bool {
        #if APP_STORE_SANDBOX
        return true
        #else
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let mailDir = home.appendingPathComponent("Library/Mail")
        if (try? fm.contentsOfDirectory(atPath: mailDir.path)) != nil { return true }
        let notesDB = home.appendingPathComponent("Library/Group Containers/group.com.apple.notes/NoteStore.sqlite")
        return fm.isReadableFile(atPath: notesDB.path)
        #endif
    }

    func openFullDiskAccessSettings() {
        #if !APP_STORE_SANDBOX
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
        #endif
    }

    func requestEnableInsights() {
        #if APP_STORE_SANDBOX
        insightsEnabled = true
        LocalInsightsEngine.requestCalendarAccessIfNeeded { [weak self] in
            Task { @MainActor in self?.refreshInsightsSources() }
        }
        #else
        if Self.hasFullDiskAccess() {
            insightsEnabled = true
            return
        }
        let alert = NSAlert()
        alert.messageText = "Grant Full Disk Access for Live Insights"
        alert.informativeText = "Imagine Recall reads your local Mail, Notes, and Calendar databases privately on-device to surface relevant context while you speak. Nothing is ever sent to any third-party server; optional iPhone sync in Settings uses only your private iCloud Drive.\n\nOr choose Use Past Recordings Only to surface insights from your previous recordings without granting Full Disk Access."
        alert.addButton(withTitle: "Open Full Disk Access")
        alert.addButton(withTitle: "Use Past Recordings Only")
        alert.addButton(withTitle: "Not Now")
        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            openFullDiskAccessSettings()
            insightsEnabled = true
        } else if response == .alertSecondButtonReturn {
            AppSettings.useMailInsights = false
            AppSettings.useNotesInsights = false
            AppSettings.useCalendarInsights = false
            AppSettings.usePastRecordingsInsights = true
            insightsEnabled = true
        }
        #endif
    }

    func openRecordingsFolder() {
        try? FileManager.default.createDirectory(at: SessionFiles.rootFolder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(SessionFiles.rootFolder)
    }

    private func startTimer(from startDate: Date, baseElapsed: Int = 0) {
        timerTask?.cancel()
        timerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self else { break }
                self.elapsedSeconds = baseElapsed + max(0, Int(Date.now.timeIntervalSince(startDate)))
            }
        }
    }

    /// Runs 100% local on-device live call insights (SQLite + Apple FoundationModels).
    private func startInsightsLoop(session: SessionFiles, runHook: Bool) {
        insightsTask?.cancel()
        guard runHook else { return }

        insightsTask = Task { [weak self, localInsights] in
            await localInsights.prepareIndex(excludingSessionDir: session.directory)
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let self else { break }
                let snapshot: (text: String, existing: [CallInsight]) = await MainActor.run {
                    var lines = self.segments.suffix(25).map(\.markdownLine)
                    if !self.draftMe.isEmpty { lines.append("[live] **Me:** \(self.draftMe)") }
                    if !self.draftCall.isEmpty { lines.append("[live] **Call:** \(self.draftCall)") }
                    return (lines.joined(separator: "\n"), self.insights)
                }
                if let updated = await localInsights.analyze(liveTranscript: snapshot.text, existing: snapshot.existing) {
                    let stillActive = await MainActor.run { () -> Bool in
                        guard !Task.isCancelled, self.insightsEnabled, self.activeSession?.directory == session.directory else { return false }
                        let grew = updated.count > self.insights.count
                        self.insights = updated
                        if grew { self.hasUnreadInsights = true }
                        return true
                    }
                    if stillActive {
                        LocalInsightsEngine.persistSessionInsights(
                            updated,
                            to: session.insightsURL,
                            root: session.directory.deletingLastPathComponent()
                        )
                    }
                }
            }
        }
    }
}

/// Lightweight Carbon global hotkey manager (works system-wide without Accessibility permission).
@MainActor
private final class GlobalHotKeys {
    private var refs: [EventHotKeyRef?] = []
    private var handlerRef: EventHandlerRef?
    private var callbackRef: Unmanaged<CallbackBox>?

    func register(onTrigger: @escaping @MainActor (UInt32) -> Void) {
        unregister()
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let retained = Unmanaged.passRetained(CallbackBox(onTrigger))
        callbackRef = retained

        InstallEventHandler(
            GetEventDispatcherTarget(),
            { _, event, userData in
                guard let event, let userData else { return OSStatus(eventNotHandledErr) }
                var hotKeyID = EventHotKeyID()
                let status = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                guard status == noErr else { return status }
                let cb = Unmanaged<CallbackBox>.fromOpaque(userData).takeUnretainedValue()
                let id = hotKeyID.id
                Task { @MainActor in cb.handler(id) }
                return noErr
            },
            1,
            &eventType,
            retained.toOpaque(),
            &handlerRef
        )

        let sig: OSType = 0x52435244 // 'RCRD'
        let mods = AppSettings.shortcutModifier.carbonMask
        let pairs: [(UInt32, UInt32)] = [
            (1, AppSettings.carbonKeyCode(for: AppSettings.voiceKey)),
            (2, AppSettings.carbonKeyCode(for: AppSettings.screenKey)),
            (3, AppSettings.carbonKeyCode(for: AppSettings.overlayKey)),
            (4, AppSettings.carbonKeyCode(for: AppSettings.searchKey)),
            (5, AppSettings.carbonKeyCode(for: AppSettings.continueKey)),
        ]
        for (id, keyCode) in pairs {
            var ref: EventHotKeyRef?
            let hkID = EventHotKeyID(signature: sig, id: id)
            if RegisterEventHotKey(keyCode, mods, hkID, GetEventDispatcherTarget(), 0, &ref) == noErr {
                refs.append(ref)
            }
        }
    }

    func unregister() {
        for case let ref? in refs { UnregisterEventHotKey(ref) }
        refs.removeAll()
        if let handlerRef {
            RemoveEventHandler(handlerRef)
            self.handlerRef = nil
        }
        callbackRef?.release()
        callbackRef = nil
    }

    private final class CallbackBox {
        let handler: @MainActor (UInt32) -> Void
        init(_ handler: @escaping @MainActor (UInt32) -> Void) { self.handler = handler }
    }
}

/// Floating, translucent top-right overlay + optional left-docked detail sub-panel.
@MainActor
final class TranscriptOverlay: NSObject, NSWindowDelegate {
    private var panel: NSPanel?
    private var detailPanel: NSPanel?
    private var keyMonitor: Any?
    var currentPanel: NSPanel? { panel }

    /// Recall Panel always uses standard `.normal` macOS window layering so clicking any other
    /// app or the main Recall App naturally moves it into the background without interrupting recording.
    func setFloating(_ floating: Bool) {
        for p in [panel, detailPanel].compactMap({ $0 }) {
            p.isFloatingPanel = false
            p.level = .normal
        }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        if let w = notification.object as? NSWindow, w === panel {
            w.orderFront(nil)
        }
    }

    func show(store: RecorderStore, activate: Bool = false) {
        let p = panel ?? makeMainPanel(store: store)
        p.isFloatingPanel = false
        p.level = .normal
        if !p.isVisible {
            p.layoutIfNeeded()
            positionTopRight(p)
        }
        if activate {
            NSApp.activate(ignoringOtherApps: true)
            p.makeKeyAndOrderFront(nil)
        } else {
            p.orderFront(nil)
        }
        // Re-clamp once SwiftUI finishes initial hosting layout so the panel never extends past the right edge.
        DispatchQueue.main.async { [weak self, weak p] in
            guard let self, let p, p.isVisible else { return }
            self.clampWithinScreen(p)
        }
    }

    func focusIfVisible() {
        guard let p = panel, p.isVisible else { return }
        NSApp.activate(ignoringOtherApps: true)
        p.makeKeyAndOrderFront(nil)
    }

    func toggle(store: RecorderStore) {
        if let p = panel, p.isVisible, NSApp.isActive, p.isKeyWindow {
            detailPanel?.orderOut(nil)
            store.selectedInsight = nil
            p.orderOut(nil)
        } else {
            // Bring Recall Panel into the foreground (opening it if closed, or raising it if behind another app).
            show(store: store, activate: true)
        }
    }

    func showDetail(_ item: CallInsight?, store: RecorderStore) {
        guard item != nil else {
            if let dp = detailPanel {
                panel?.removeChildWindow(dp)
                dp.orderOut(nil)
            }
            return
        }
        let dp = detailPanel ?? makeDetailPanel(store: store)
        if dp.frame.width < 390 || dp.frame.height < 220 {
            dp.setContentSize(NSSize(width: 410, height: 360))
        }
        positionLeftOfMain(dp)
        if let main = panel, dp.parent !== main {
            main.addChildWindow(dp, ordered: .below)
        }
        dp.orderFrontRegardless()
    }

    private func configureFloatingPanel(_ p: NSPanel) {
        p.isFloatingPanel = false
        p.isReleasedWhenClosed = false
        p.level = .normal
        p.delegate = self
        p.hidesOnDeactivate = false
        p.sharingType = .none // Excludes legacy window capture; our own ScreenCaptureKit capture also excludes our app.
        p.collectionBehavior = [.moveToActiveSpace]
        p.titleVisibility = .hidden
        p.titlebarAppearsTransparent = true
        p.isMovableByWindowBackground = true
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = true
    }

    private func makeMainPanel(store: RecorderStore) -> NSPanel {
        let p = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 430),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        configureFloatingPanel(p)
        p.title = "Recall Panel"
        p.minSize = NSSize(width: 400, height: 300)
        let host = NSHostingView(rootView: TranscriptView(store: store))
        p.contentView = host
        p.layoutIfNeeded()
        positionTopRight(p)
        self.panel = p
        installKeyMonitor(for: p, store: store)
        return p
    }

    private func installKeyMonitor(for panel: NSPanel, store: RecorderStore) {
        if let existing = keyMonitor {
            NSEvent.removeMonitor(existing)
            keyMonitor = nil
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak panel, weak store] event in
            guard let panel, let store,
                  event.keyCode == 49, // Space
                  event.modifierFlags.intersection([.command, .option, .control]).isEmpty,
                  panel.isVisible,
                  panel.isKeyWindow,
                  !(panel.firstResponder is NSTextView),
                  store.canResume,
                  !store.isPendingDelete,
                  let session = store.lastSession else {
                return event
            }
            NativeSearchWindowController.shared.show(selectingDirectory: session.directory)
            return nil
        }
    }

    private func makeDetailPanel(store: RecorderStore) -> NSPanel {
        let p = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 360),
            styleMask: [.nonactivatingPanel, .titled, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        configureFloatingPanel(p)
        p.standardWindowButton(.closeButton)?.isHidden = true
        p.standardWindowButton(.miniaturizeButton)?.isHidden = true
        p.standardWindowButton(.zoomButton)?.isHidden = true
        p.minSize = NSSize(width: 390, height: 220)
        p.contentView = NSHostingView(rootView: InsightDetailPanelView(store: store))
        self.detailPanel = p
        return p
    }

    private func positionTopRight(_ p: NSPanel) {
        guard let screen = p.screen ?? NSScreen.main ?? NSScreen.screens.first else { return }
        let visible = screen.visibleFrame
        let margin: CGFloat = 14
        let width = min(max(p.frame.width, p.minSize.width), visible.width - margin * 2)
        let height = min(max(p.frame.height, p.minSize.height), visible.height - margin * 2)
        let origin = NSPoint(
            x: max(visible.minX + margin, visible.maxX - width - margin),
            y: max(visible.minY + margin, visible.maxY - height - margin)
        )
        p.setFrame(NSRect(origin: origin, size: NSSize(width: width, height: height)), display: true)
    }

    private func clampWithinScreen(_ p: NSPanel) {
        guard let screen = p.screen ?? NSScreen.main ?? NSScreen.screens.first else { return }
        let visible = screen.visibleFrame
        let margin: CGFloat = 14
        var f = p.frame
        if f.width > visible.width - margin * 2 {
            f.size.width = visible.width - margin * 2
        }
        if f.height > visible.height - margin * 2 {
            f.size.height = visible.height - margin * 2
        }
        if f.maxX > visible.maxX - margin {
            f.origin.x = visible.maxX - f.width - margin
        }
        if f.minX < visible.minX + margin {
            f.origin.x = visible.minX + margin
        }
        if f.maxY > visible.maxY - margin {
            f.origin.y = visible.maxY - f.height - margin
        }
        if f.minY < visible.minY + margin {
            f.origin.y = visible.minY + margin
        }
        if f != p.frame {
            p.setFrame(f, display: true)
        }
    }

    private func positionLeftOfMain(_ dp: NSPanel) {
        guard let mainFrame = panel?.frame else {
            positionTopRight(dp)
            return
        }
        let gap: CGFloat = 8
        let screenMinX = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame.minX ?? 0
        let x = max(screenMinX + 10, mainFrame.minX - dp.frame.width - gap)
        let y = mainFrame.maxY - dp.frame.height
        dp.setFrameOrigin(NSPoint(x: x, y: y))
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let hotKeys = GlobalHotKeys()

    func applicationDidFinishLaunching(_ notification: Notification) {
        registerHotKeys()
        NotificationCenter.default.addObserver(
            forName: .recordHotKeysChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.registerHotKeys() }
        }
    }

    private func registerHotKeys() {
        hotKeys.register { id in
            let store = RecorderStore.shared
            switch id {
            case 1: store.toggle(mode: .voiceOnly)
            case 2: store.toggle(mode: .voiceAndScreen)
            case 3: store.overlay.toggle(store: store)
            case 4: NativeSearchWindowController.shared.toggle()
            case 5: store.resumeLast()
            default: break
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        RecorderStore.shared.commitPendingDelete()
        hotKeys.unregister()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let store = RecorderStore.shared
        guard store.isBusy else { return .terminateNow }
        Task { @MainActor in
            await store.stopAndWait()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

@main
struct RecordApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var store = RecorderStore.shared

    var body: some Scene {
        MenuBarExtra {
            menuContent
        } label: {
            menuLabel
        }
    }

    @ViewBuilder
    private var menuLabel: some View {
        switch store.state {
        case .idle, .transcribing:
            Image(systemName: "circle")
        case .recording(let mode, _):
            Image(systemName: mode == .voiceAndScreen ? "circle.circle" : "record.circle")
        case .starting:
            Image(systemName: "circle.dotted")
        }
    }

    @ViewBuilder
    private var menuContent: some View {
        let mod = AppSettings.shortcutModifier.swiftUIModifier
        switch store.state {
        case .idle:
            if store.canResume {
                Button("Continue Previous Recording") {
                    store.resumeLast()
                }
                .keyboardShortcut(AppSettings.keyEquivalent(for: AppSettings.continueKey), modifiers: mod)
                Divider()
            }

            Button("Record Voice") {
                store.toggle(mode: .voiceOnly)
            }
            .keyboardShortcut(AppSettings.keyEquivalent(for: AppSettings.voiceKey), modifiers: mod)

            Button("Record Voice + Screen") {
                store.toggle(mode: .voiceAndScreen)
            }
            .keyboardShortcut(AppSettings.keyEquivalent(for: AppSettings.screenKey), modifiers: mod)

        case .starting:
            Text("Starting recording…")

        case .recording(let mode, _):
            Button("Stop \(mode.rawValue) Recording (\(store.formattedElapsed))") {
                store.stop()
            }
            .keyboardShortcut(
                AppSettings.keyEquivalent(for: mode == .voiceOnly ? AppSettings.voiceKey : AppSettings.screenKey),
                modifiers: mod
            )
            Button(store.isScreenCaptureActive ? "Switch to Audio Only (Stop Screen)" : "Add Screen Video") {
                store.toggleScreenCapture()
            }
            .keyboardShortcut(
                AppSettings.keyEquivalent(for: mode == .voiceOnly ? AppSettings.screenKey : AppSettings.voiceKey),
                modifiers: mod
            )
            .disabled(store.isTogglingScreen)

        case .transcribing:
            Text("Finalizing & transcribing…")
        }

        Button("Open Recall Panel") {
            store.overlay.show(store: store, activate: true)
        }
        .keyboardShortcut(AppSettings.keyEquivalent(for: AppSettings.overlayKey), modifiers: AppSettings.shortcutModifier.swiftUIModifier)

        Button("Open Recall App") {
            store.openRecordingsSearch()
        }
        .keyboardShortcut(AppSettings.keyEquivalent(for: AppSettings.searchKey), modifiers: AppSettings.shortcutModifier.swiftUIModifier)

        Divider()

        Toggle("Live Streaming Transcription", isOn: $store.streamingEnabled)
            .disabled(store.isBusy)

        if let status = store.modelDownloadStatus {
            Text(status)
        }

        Divider()

        if store.lastSession != nil || !store.recentSessions.isEmpty {
            Button("Open Last Recording") { store.openLastSession() }
            if store.canResume {
                Button("Delete Last Recording") { store.confirmDeleteLastSession() }
            }
            Menu("History") {
                ForEach(store.recentSessions) { item in
                    Button(item.label) { store.openSession(item.directory) }
                }
            }
        }
        Button("Open Recordings Folder") { store.openRecordingsFolder() }

        if let err = store.errorMessage {
            Divider()
            Text("Error: \(err)")
                .lineLimit(3)
        }

        Button("Settings…") {
            SettingsWindowController.shared.show(store: store)
        }
        .keyboardShortcut(",")

        Divider()

        Button("Quit Imagine Recall") {
            NSApplication.shared.terminate(nil)
        }
        .keyboardShortcut("q")
    }
}

/// Native macOS HIG typography, spacing, and surface tokens for the Recall Panel (Transcript and Notes).
private enum OverlayTheme {
    static let headingFont: Font = .headline
    static let bodyFont: Font = .body
    static let secondaryFont: Font = .callout
    static let labelFont: Font = .subheadline.weight(.semibold)
    static let metaFont: Font = .footnote
    static let badgeFont: Font = .caption.weight(.medium)
    static let buttonFont: Font = .callout.weight(.medium)

    static let bodyLineSpacing: CGFloat = 3.0
    static let secondaryLineSpacing: CGFloat = 2.5

    static let outerPadding: CGFloat = 16
    static let barPadH: CGFloat = 14
    static let barPadV: CGFloat = 9
    static let sectionSpacing: CGFloat = 14
    static let itemSpacing: CGFloat = 12
    static let cardPadding: CGFloat = 12
    static let cardRadius: CGFloat = 10
    static let buttonRadius: CGFloat = 8
    static let buttonPadH: CGFloat = 12
    static let buttonPadV: CGFloat = 7
    static let cardFill: Color = Color.primary.opacity(0.04)
    static let cardBorder: Color = Color.primary.opacity(0.085)
}

struct TranscriptView: View {
    enum Tab: String, CaseIterable {
        case transcript = "Transcript"
        case notes = "Notes"
    }

    let store: RecorderStore
    @State private var tab: Tab = .transcript
    @State private var autoScrollPaused = false
    @State private var resumeScrollTask: Task<Void, Never>?
    @State private var editingSpeakerSegmentID: UUID? = nil
    @State private var transcriptCopied = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if store.isRecording {
                recordingStatusBar
                Divider()
            } else if store.canResume, let session = store.lastSession {
                postRecordingBar(session: session)
                Divider()
            }
            Group {
                if tab == .transcript {
                    transcriptList
                } else {
                    notesEditor
                }
            }
            .opacity(store.isPendingDelete ? 0.45 : 1.0)
            .allowsHitTesting(!store.isPendingDelete)
        }
        .frame(minWidth: 400, maxWidth: .infinity, minHeight: 300, maxHeight: .infinity)
        .background(.ultraThinMaterial)
        .onChange(of: store.resetToTranscriptTabTrigger) { _, _ in
            tab = .transcript
        }
    }

    private var transcriptList: some View {
        Group {
            if store.segments.isEmpty && store.draftMe.isEmpty && store.draftCall.isEmpty && store.state == .idle && store.lastSession == nil {
                VStack(alignment: .leading, spacing: 0) {
                    VStack(alignment: .leading, spacing: OverlayTheme.sectionSpacing) {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("Ready to record")
                                .font(OverlayTheme.headingFont)
                                .foregroundStyle(.primary)
                            Text("Start a voice or screen recording with live on-device transcription.")
                                .font(OverlayTheme.secondaryFont)
                                .lineSpacing(OverlayTheme.secondaryLineSpacing)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        HStack(spacing: 8) {
                            Button {
                                store.start(mode: .voiceOnly)
                            } label: {
                                Label("Record Voice", systemImage: "record.circle.fill")
                                    .font(OverlayTheme.buttonFont)
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, OverlayTheme.buttonPadH)
                                    .padding(.vertical, OverlayTheme.buttonPadV)
                                    .background(Color.red, in: RoundedRectangle(cornerRadius: OverlayTheme.buttonRadius, style: .continuous))
                            }
                            .buttonStyle(.plain)

                            Button {
                                store.start(mode: .voiceAndScreen)
                            } label: {
                                Label("Record Voice + Screen", systemImage: "rectangle.dashed.badge.record")
                                    .font(OverlayTheme.buttonFont.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .padding(.horizontal, OverlayTheme.buttonPadH)
                                    .padding(.vertical, OverlayTheme.buttonPadV)
                                    .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: OverlayTheme.buttonRadius, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: OverlayTheme.buttonRadius, style: .continuous)
                                            .strokeBorder(OverlayTheme.cardBorder, lineWidth: 0.75)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(OverlayTheme.cardPadding + 2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(OverlayTheme.cardFill, in: RoundedRectangle(cornerRadius: OverlayTheme.cardRadius, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: OverlayTheme.cardRadius, style: .continuous)
                            .strokeBorder(OverlayTheme.cardBorder, lineWidth: 0.75)
                    )

                    Spacer(minLength: 16)

                    privacyBenefitsFooter
                }
                .padding(OverlayTheme.outerPadding)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: OverlayTheme.itemSpacing) {
                            if store.segments.isEmpty && store.draftMe.isEmpty && store.draftCall.isEmpty {
                                Text(placeholderText)
                                    .font(OverlayTheme.secondaryFont)
                                    .lineSpacing(OverlayTheme.secondaryLineSpacing)
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(OverlayTheme.cardPadding + 2)
                                    .background(OverlayTheme.cardFill, in: RoundedRectangle(cornerRadius: OverlayTheme.cardRadius, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: OverlayTheme.cardRadius, style: .continuous)
                                            .strokeBorder(OverlayTheme.cardBorder, lineWidth: 0.75)
                                    )
                            }
                            ForEach(store.segments) { seg in
                                segmentRow(segmentID: seg.id, speakerLabel: seg.displaySpeaker, timestamp: seg.formattedTimestamp, text: seg.text, isDraft: false)
                                    .id(seg.id)
                            }
                            if !store.draftMe.isEmpty {
                                segmentRow(segmentID: nil, speakerLabel: "Me", timestamp: "live", text: store.draftMe, isDraft: true)
                                    .id("draft-me")
                            }
                            if !store.draftCall.isEmpty {
                                segmentRow(segmentID: nil, speakerLabel: "Speaker 1", timestamp: "live", text: store.draftCall, isDraft: true)
                                    .id("draft-call")
                            }
                            Color.clear.frame(height: 1).id("live-bottom")
                        }
                        .padding(OverlayTheme.outerPadding)
                    }
                    .onScrollPhaseChange { _, newPhase in
                        if newPhase == .interacting || newPhase == .tracking || newPhase == .decelerating {
                            autoScrollPaused = true
                            resumeScrollTask?.cancel()
                            resumeScrollTask = nil
                        } else if newPhase == .idle && autoScrollPaused {
                            resumeScrollTask?.cancel()
                            resumeScrollTask = Task {
                                try? await Task.sleep(for: .seconds(10))
                                guard !Task.isCancelled else { return }
                                autoScrollPaused = false
                                withAnimation(.easeOut(duration: 0.22)) {
                                    proxy.scrollTo("live-bottom", anchor: .bottom)
                                }
                            }
                        }
                    }
                    .onChange(of: store.segments.count) { _, _ in
                        guard !autoScrollPaused else { return }
                        withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("live-bottom", anchor: .bottom) }
                    }
                    .onChange(of: store.draftMe) { _, _ in
                        guard !autoScrollPaused else { return }
                        withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("live-bottom", anchor: .bottom) }
                    }
                    .onChange(of: store.draftCall) { _, _ in
                        guard !autoScrollPaused else { return }
                        withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("live-bottom", anchor: .bottom) }
                    }
                    .onDisappear { resumeScrollTask?.cancel(); resumeScrollTask = nil }
                }
            }
        }
    }

    private var privacyBenefitsFooter: some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider().opacity(0.45)

            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 8) {
                    Image(systemName: "cpu")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.tertiary)
                        .frame(width: 15, alignment: .center)
                    Text("100% on-device AI")
                        .font(OverlayTheme.metaFont)
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 8) {
                    Image(systemName: "icloud.slash")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.tertiary)
                        .frame(width: 15, alignment: .center)
                    Text("Zero cloud storage")
                        .font(OverlayTheme.metaFont)
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 8) {
                    Image(systemName: "airplane")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.tertiary)
                        .frame(width: 15, alignment: .center)
                    Text("AI works entirely offline")
                        .font(OverlayTheme.metaFont)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var notesEditor: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Text("Session Notes")
                        .font(OverlayTheme.labelFont)
                        .foregroundStyle(.primary)
                    Spacer()
                    Text("Blended into AI summary on stop")
                        .font(OverlayTheme.metaFont)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }

                ZStack(alignment: .topLeading) {
                    TextEditor(text: Binding(
                        get: { store.liveNotes },
                        set: { store.updateLiveNotes($0) }
                    ))
                    .font(OverlayTheme.bodyFont)
                    .lineSpacing(OverlayTheme.bodyLineSpacing)
                    .scrollContentBackground(.hidden)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 8)

                    if store.liveNotes.isEmpty {
                        Text("Jot rough bullets, key decisions, or follow-ups…")
                            .font(OverlayTheme.bodyFont)
                            .lineSpacing(OverlayTheme.bodyLineSpacing)
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 13)
                            .padding(.vertical, 8)
                            .allowsHitTesting(false)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(OverlayTheme.cardFill, in: RoundedRectangle(cornerRadius: OverlayTheme.cardRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: OverlayTheme.cardRadius, style: .continuous)
                        .strokeBorder(OverlayTheme.cardBorder, lineWidth: 0.75)
                )
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Spacer().frame(height: 16)

            privacyBenefitsFooter
        }
        .padding(OverlayTheme.outerPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var header: some View {
        HStack(spacing: 6) {
            Picker("", selection: $tab) {
                Text("Transcript").tag(Tab.transcript)
                Text(store.liveNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Notes" : "Notes •").tag(Tab.notes)
            }
            .pickerStyle(.segmented)
            .controlSize(.small)
            .labelsHidden()
            .fixedSize()

            Spacer(minLength: 4)

            if !store.segments.isEmpty && tab == .transcript && !store.isPendingDelete {
                Button {
                    store.copyTranscript()
                    transcriptCopied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { transcriptCopied = false }
                } label: {
                    Image(systemName: transcriptCopied ? "checkmark" : "doc.on.doc")
                        .foregroundStyle(transcriptCopied ? Color.green : Color.primary)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize()
                .help(transcriptCopied ? "Copied Transcript" : "Copy Transcript")
            }

            let isMainAppOpen = NativeSearchWindowController.shared.isOpen
            Button {
                store.toggleRecordingsSearch()
            } label: {
                Image(systemName: "arrow.up.forward.app")
                    .foregroundStyle(isMainAppOpen ? Color.accentColor : Color.primary)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .fixedSize()
            .help(isMainAppOpen ? "Close Recall App" : "Open Recall App")
        }
        .padding(.horizontal, OverlayTheme.barPadH)
        .padding(.vertical, OverlayTheme.barPadV)
    }

    private var recordingStatusBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                RecordingPulseDot()
                Text("Recording")
                    .font(OverlayTheme.buttonFont)
                    .foregroundStyle(.red)
                Text("·")
                    .font(OverlayTheme.buttonFont)
                    .foregroundStyle(.red.opacity(0.6))
                Text(store.formattedElapsed)
                    .font(OverlayTheme.buttonFont.monospacedDigit())
                    .foregroundStyle(.primary)
            }
            .lineLimit(1)
            .fixedSize()

            Spacer(minLength: 8)

            Button {
                store.toggleScreenCapture()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: store.isScreenCaptureActive ? "video.fill" : "video.slash")
                        .font(.system(size: 11, weight: .semibold))
                    Text(store.isScreenCaptureActive ? "Screen On" : "Add Screen")
                        .font(OverlayTheme.buttonFont)
                }
                .foregroundStyle(store.isScreenCaptureActive ? .white : .primary)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    store.isScreenCaptureActive ? Color.accentColor : Color.primary.opacity(0.08),
                    in: RoundedRectangle(cornerRadius: OverlayTheme.buttonRadius, style: .continuous)
                )
            }
            .buttonStyle(.plain)
            .disabled(store.isTogglingScreen)
            .fixedSize()
            .help(store.isScreenCaptureActive ? "Stop screen video and keep recording audio" : "Start recording screen video mid-call")

            Button {
                store.stop()
                store.overlay.focusIfVisible()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 10.5, weight: .bold))
                    Text("Stop")
                        .font(OverlayTheme.buttonFont)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, OverlayTheme.buttonPadH)
                .padding(.vertical, 6)
                .background(Color.red, in: RoundedRectangle(cornerRadius: OverlayTheme.buttonRadius, style: .continuous))
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help("Stop Recording")
        }
        .padding(.horizontal, OverlayTheme.barPadH)
        .padding(.vertical, OverlayTheme.barPadV)
        .background(Color.red.opacity(0.05))
    }

    private func postRecordingBar(session: SessionFiles) -> some View {
        HStack(spacing: 8) {
            if store.isPendingDelete {
                HStack(spacing: 6) {
                    Image(systemName: "trash.fill")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.red)
                    Text("Deleting in \(store.pendingDeleteRemaining)s…")
                        .font(OverlayTheme.buttonFont.weight(.medium))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                .lineLimit(1)
                .fixedSize()

                Spacer(minLength: 4)

                Button {
                    store.undoPendingDelete()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.uturn.backward")
                            .font(.system(size: 11, weight: .semibold))
                        Text("Undo")
                            .font(OverlayTheme.buttonFont)
                    }
                    .foregroundStyle(.orange)
                    .padding(.horizontal, OverlayTheme.buttonPadH - 2)
                    .padding(.vertical, 6)
                    .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: OverlayTheme.buttonRadius, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: OverlayTheme.buttonRadius, style: .continuous)
                            .strokeBorder(Color.orange.opacity(0.32), lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .fixedSize()
                .help("Cancel deletion and keep this recording")

                Button {
                    store.commitPendingDelete()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "trash.fill")
                            .font(.system(size: 11, weight: .semibold))
                        Text("Delete Now")
                            .font(OverlayTheme.buttonFont)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, OverlayTheme.buttonPadH - 2)
                    .padding(.vertical, 6)
                    .background(Color.red, in: RoundedRectangle(cornerRadius: OverlayTheme.buttonRadius, style: .continuous))
                }
                .buttonStyle(.plain)
                .fixedSize()
                .help("Delete this recording immediately")
            } else {
                // Primary action: Review Recording
                Button {
                    NativeSearchWindowController.shared.show(selectingDirectory: session.directory)
                } label: {
                    HStack(spacing: 5.5) {
                        Image(systemName: "play.circle.fill")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(Color.imagineAccent)
                        Text("Review Recording")
                            .font(OverlayTheme.buttonFont)
                            .foregroundStyle(.primary)
                        Text("Space")
                            .font(OverlayTheme.badgeFont.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 4.5)
                            .padding(.vertical, 1.5)
                            .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    }
                    .padding(.horizontal, 9.5)
                    .padding(.vertical, 6)
                    .background(Color.imagineAccent.opacity(0.12), in: RoundedRectangle(cornerRadius: OverlayTheme.buttonRadius, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: OverlayTheme.buttonRadius, style: .continuous)
                            .strokeBorder(Color.imagineAccent.opacity(0.28), lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .fixedSize()
                .help("Open this recording in Imagine Recall to play audio and view summary (Space)")

                Spacer(minLength: 6)

                // Grouped recording lifecycle actions: Continue | New | Delete
                HStack(spacing: 6) {
                    Button {
                        store.resumeLast()
                    } label: {
                        HStack(spacing: 4.5) {
                            Image(systemName: "mic.badge.plus")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(.green)
                            Text("Continue")
                                .font(OverlayTheme.buttonFont.weight(.medium))
                                .foregroundStyle(.primary)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .background(Color.green.opacity(0.11), in: RoundedRectangle(cornerRadius: OverlayTheme.buttonRadius, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: OverlayTheme.buttonRadius, style: .continuous)
                                .strokeBorder(Color.green.opacity(0.28), lineWidth: 0.75)
                        )
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .help("Continue adding to this recording")

                    Button {
                        store.start(mode: session.mode)
                    } label: {
                        HStack(spacing: 4.5) {
                            Image(systemName: "record.circle")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(.red)
                            Text("New")
                                .font(OverlayTheme.buttonFont.weight(.medium))
                                .foregroundStyle(.primary)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: OverlayTheme.buttonRadius, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: OverlayTheme.buttonRadius, style: .continuous)
                                .strokeBorder(OverlayTheme.cardBorder, lineWidth: 0.75)
                        )
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .help("Start a new recording")

                    Button {
                        store.requestDeleteLastSession()
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.red.opacity(0.85))
                            .frame(width: 28, height: 26)
                            .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: OverlayTheme.buttonRadius, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .help("Delete Recording (10s Undo)")
                }
            }
        }
        .padding(.horizontal, OverlayTheme.barPadH)
        .padding(.vertical, OverlayTheme.barPadV)
        .background(Color.primary.opacity(0.03))
    }

    private var placeholderText: String {
        switch store.state {
        case .idle:
            return "Start a recording from the menu bar."
        case .starting:
            return "Starting recording…"
        case .recording:
            return store.streamingEnabled ? "Listening… live transcript will appear here." : "Recording (live streaming is off — transcript will generate on stop)."
        case .transcribing:
            return "Transcribing recording on Metal GPU…"
        }
    }

    private func segmentRow(segmentID: UUID?, speakerLabel: String, timestamp: String, text: String, isDraft: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                if let segID = segmentID, !isDraft {
                    Button {
                        editingSpeakerSegmentID = segID
                    } label: {
                        Text(speakerLabel)
                            .font(OverlayTheme.labelFont)
                            .foregroundStyle(SpeakerPalette.color(for: speakerLabel))
                    }
                    .buttonStyle(.plain)
                    .help("Click to rename or identify speaker")
                    .popover(isPresented: Binding(
                        get: { editingSpeakerSegmentID == segID },
                        set: { if !$0 && editingSpeakerSegmentID == segID { editingSpeakerSegmentID = nil } }
                    ), arrowEdge: .bottom) {
                        let existing = Array(Set(store.segments.map(\.displaySpeaker))).sorted()
                        SpeakerAttributionPopover(
                            currentLabel: speakerLabel,
                            existingLabels: existing,
                            allowRenameAll: true,
                            onApply: { newLabel, applyToAll in
                                store.updateSpeaker(segmentID: segID, newLabel: newLabel, applyToAll: applyToAll)
                            },
                            onDismiss: { editingSpeakerSegmentID = nil }
                        )
                    }
                } else {
                    Text(speakerLabel)
                        .font(OverlayTheme.labelFont)
                        .foregroundStyle(SpeakerPalette.color(for: speakerLabel))
                }
                Text(timestamp)
                    .font(OverlayTheme.metaFont)
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
            }
            Text(text)
                .font(OverlayTheme.bodyFont)
                .lineSpacing(OverlayTheme.bodyLineSpacing)
                .foregroundStyle(isDraft ? .secondary : .primary)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct RecordingPulseDot: View {
    @State private var pulsing = false

    var body: some View {
        ZStack {
            Circle()
                .fill(Color.red.opacity(0.35))
                .frame(width: 12, height: 12)
                .scaleEffect(pulsing ? 1.25 : 0.7)
                .opacity(pulsing ? 0.15 : 0.7)
            Circle()
                .fill(Color.red)
                .frame(width: 7, height: 7)
                .opacity(pulsing ? 1.0 : 0.45)
        }
        .frame(width: 12, height: 12)
        .onAppear {
            withAnimation(.easeInOut(duration: 0.75).repeatForever(autoreverses: true)) {
                pulsing = true
            }
        }
    }
}

private struct InsightsActiveView: View {
    let store: RecorderStore
    @State private var showSources = false
    @State private var useMail = AppSettings.useMailInsights
    @State private var useNotes = AppSettings.useNotesInsights
    @State private var useCalendar = AppSettings.useCalendarInsights
    @State private var usePast = AppSettings.usePastRecordingsInsights

    private var activeSourceNames: [String] {
        var names: [String] = []
        #if !APP_STORE_SANDBOX
        if useMail && RecorderStore.hasFullDiskAccess() { names.append("Mail") }
        if useNotes && RecorderStore.hasFullDiskAccess() { names.append("Notes") }
        #endif
        if useCalendar { names.append("Calendar") }
        if usePast { names.append("Past Recordings") }
        return names
    }

    private var activeSummary: String {
        activeSourceNames.isEmpty ? "No sources selected" : activeSourceNames.joined(separator: ", ")
    }

    private var isPastRecordingsOnly: Bool {
        activeSourceNames == ["Past Recordings"]
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: OverlayTheme.itemSpacing) {
                // Always-visible context bar: shows active sources + inline Sources toggle
                HStack(spacing: 8) {
                    Circle()
                        .fill(activeSourceNames.isEmpty ? Color.orange : Color.green)
                        .frame(width: 6.5, height: 6.5)
                    Text(activeSummary)
                        .font(OverlayTheme.metaFont)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            showSources.toggle()
                        }
                    } label: {
                        Label(showSources ? "Done" : "Sources", systemImage: showSources ? "checkmark" : "slider.horizontal.3")
                            .font(OverlayTheme.metaFont.weight(.semibold))
                            .foregroundStyle(showSources ? Color.imagineAccent : Color.primary)
                            .padding(.horizontal, 8.5)
                            .padding(.vertical, 4)
                            .background(
                                showSources ? Color.imagineAccent.opacity(0.13) : Color.primary.opacity(0.06),
                                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                            )
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                }

                // Inline Sources & Controls panel (no navigation trap, easy toggle or turn off)
                if showSources {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Insight Sources")
                            .font(OverlayTheme.labelFont)
                            .foregroundStyle(.primary)

                        VStack(alignment: .leading, spacing: 8) {
                            Toggle("Past Recordings", isOn: $usePast)
                                .onChange(of: usePast) { _, v in
                                    AppSettings.usePastRecordingsInsights = v
                                    store.refreshInsightsSources()
                                }
                            Toggle("Apple Calendar", isOn: $useCalendar)
                                .onChange(of: useCalendar) { _, v in
                                    AppSettings.useCalendarInsights = v
                                    store.refreshInsightsSources()
                                }
                            #if !APP_STORE_SANDBOX
                            Toggle("Apple Mail", isOn: $useMail)
                                .onChange(of: useMail) { _, v in
                                    AppSettings.useMailInsights = v
                                    store.refreshInsightsSources()
                                }
                            Toggle("Apple Notes", isOn: $useNotes)
                                .onChange(of: useNotes) { _, v in
                                    AppSettings.useNotesInsights = v
                                    store.refreshInsightsSources()
                                }
                            #endif
                        }
                        .font(OverlayTheme.secondaryFont)
                        .toggleStyle(.checkbox)

                        #if !APP_STORE_SANDBOX
                        if !RecorderStore.hasFullDiskAccess() {
                            Button {
                                store.openFullDiskAccessSettings()
                            } label: {
                                Label("Grant Full Disk Access for Mail & Notes", systemImage: "lock.shield")
                                    .font(OverlayTheme.metaFont.weight(.semibold))
                                    .foregroundStyle(.imagineAccent)
                            }
                            .buttonStyle(.plain)
                        }
                        #endif

                        Divider().opacity(0.5)

                        HStack {
                            Button {
                                store.insightsEnabled = false
                            } label: {
                                Text("Turn Off Live Insights")
                                    .font(OverlayTheme.metaFont.weight(.medium))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            Spacer()
                        }
                    }
                    .padding(OverlayTheme.cardPadding)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(OverlayTheme.cardFill, in: RoundedRectangle(cornerRadius: OverlayTheme.cardRadius, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: OverlayTheme.cardRadius, style: .continuous)
                            .strokeBorder(OverlayTheme.cardBorder, lineWidth: 0.75)
                    )
                    .transition(.opacity)
                }

                if store.insights.isEmpty && !showSources {
                    VStack(alignment: .leading, spacing: 10) {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(store.isRecording ? "Listening for insights…" : "Live Insights ready")
                                .font(OverlayTheme.headingFont)
                                .foregroundStyle(.primary)
                            Text(store.isRecording
                                 ? "Watching your live transcript for relevant context from \(activeSummary)."
                                 : "Relevant context from \(activeSummary) will appear here automatically while you record.")
                                .font(OverlayTheme.secondaryFont)
                                .lineSpacing(OverlayTheme.secondaryLineSpacing)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        HStack(spacing: 8) {
                            if isPastRecordingsOnly {
                                Button {
                                    withAnimation(.easeInOut(duration: 0.18)) { showSources = true }
                                } label: {
                                    Label("Add Mail, Notes & Calendar", systemImage: "plus.circle")
                                        .font(OverlayTheme.buttonFont.weight(.medium))
                                        .foregroundStyle(.imagineAccent)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 6)
                                        .background(Color.imagineAccent.opacity(0.11), in: RoundedRectangle(cornerRadius: OverlayTheme.buttonRadius, style: .continuous))
                                }
                                .buttonStyle(.plain)
                            }

                            Button {
                                store.insightsEnabled = false
                            } label: {
                                Text("Back to Overview")
                                    .font(OverlayTheme.buttonFont.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: OverlayTheme.buttonRadius, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(OverlayTheme.cardPadding + 2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(OverlayTheme.cardFill, in: RoundedRectangle(cornerRadius: OverlayTheme.cardRadius, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: OverlayTheme.cardRadius, style: .continuous)
                            .strokeBorder(OverlayTheme.cardBorder, lineWidth: 0.75)
                    )
                }

                ForEach(store.insights.reversed()) { item in
                    let isSelected = store.selectedInsight?.id == item.id
                    Button {
                        store.toggleInsightDetail(item)
                    } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 6) {
                                RecallSourceBadge(source: item.source)
                                Text(item.title)
                                    .font(OverlayTheme.labelFont)
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Spacer()
                                if let date = item.dateLabel {
                                    Text(date.components(separatedBy: " at ").first ?? date)
                                        .font(OverlayTheme.metaFont)
                                        .foregroundStyle(.imagineAccent.opacity(0.9))
                                        .lineLimit(1)
                                }
                            }
                            Text(item.detail)
                                .font(OverlayTheme.bodyFont)
                                .lineSpacing(OverlayTheme.bodyLineSpacing)
                                .foregroundStyle(.primary)
                                .multilineTextAlignment(.leading)
                        }
                        .padding(OverlayTheme.cardPadding)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            isSelected ? Color.imagineAccent.opacity(0.14) : OverlayTheme.cardFill,
                            in: RoundedRectangle(cornerRadius: OverlayTheme.cardRadius, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: OverlayTheme.cardRadius, style: .continuous)
                                .strokeBorder(isSelected ? Color.imagineAccent.opacity(0.55) : OverlayTheme.cardBorder, lineWidth: isSelected ? 1 : 0.75)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(OverlayTheme.outerPadding)
        }
        .onAppear {
            useMail = AppSettings.useMailInsights
            useNotes = AppSettings.useNotesInsights
            useCalendar = AppSettings.useCalendarInsights
            usePast = AppSettings.usePastRecordingsInsights
        }
    }
}

private struct InsightsTeaserView: View {
    let store: RecorderStore
    @State private var step = 0

    private let demos: [(quote: String, source: String, title: String, date: String, detail: String)] = [
        (
            "“Did Sarah send over the updated Q2 pricing deck?”",
            "Mail",
            "Q2 Enterprise Pricing — Final",
            "Yesterday",
            "Sarah confirmed the $48k/yr tier and attached the revised deck before Friday's review."
        ),
        (
            "“When is our next partner sync with Sequoia?”",
            "Calendar",
            "Partner Sync · Sand Hill Rd",
            "Thu 2:00 PM",
            "With Alex & Priya · Agenda: Q3 pilot metrics and deployment timeline."
        ),
    ]

    var body: some View {
        let demo = demos[step % demos.count]
        ScrollView {
            VStack(alignment: .leading, spacing: OverlayTheme.sectionSpacing) {
                // Clear purpose & how it works
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text("Live Insights")
                            .font(OverlayTheme.headingFont)
                            .foregroundStyle(.primary)
                        Spacer()
                        Label("100% On-Device", systemImage: "lock.fill")
                            .font(OverlayTheme.badgeFont.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                    #if APP_STORE_SANDBOX
                    Text("While you record, Imagine Recall automatically surfaces relevant **Calendar events** and **Past Recordings** here. Click any card to view details.")
                        .font(OverlayTheme.secondaryFont)
                        .lineSpacing(OverlayTheme.secondaryLineSpacing)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    #else
                    Text("While you record, Imagine Recall automatically surfaces relevant **Mail, Notes, Calendar events, and Past Recordings** here. Click any card to read the full item.")
                        .font(OverlayTheme.secondaryFont)
                        .lineSpacing(OverlayTheme.secondaryLineSpacing)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    #endif
                }

                // Stable, fixed-height example preview (zero layout shift)
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 6) {
                        Text("EXAMPLE")
                            .font(OverlayTheme.badgeFont)
                            .tracking(0.6)
                            .foregroundStyle(.secondary)
                        Spacer()
                        HStack(spacing: 5) {
                            ForEach(Array(demos.enumerated()), id: \.offset) { idx, item in
                                Button {
                                    withAnimation(.easeInOut(duration: 0.3)) { step = idx }
                                } label: {
                                    Text(item.source)
                                        .font(OverlayTheme.badgeFont)
                                        .foregroundStyle(step % demos.count == idx ? Color.imagineAccent : Color.secondary)
                                        .padding(.horizontal, 6.5)
                                        .padding(.vertical, 2)
                                        .background(
                                            step % demos.count == idx ? Color.imagineAccent.opacity(0.14) : Color.clear,
                                            in: Capsule()
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("Heard: \(demo.quote)")
                            .font(OverlayTheme.secondaryFont.italic())
                            .lineSpacing(OverlayTheme.secondaryLineSpacing)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)

                        VStack(alignment: .leading, spacing: 5) {
                            HStack(spacing: 6) {
                                RecallSourceBadge(source: demo.source)
                                Text(demo.title)
                                    .font(OverlayTheme.labelFont)
                                    .lineLimit(1)
                                Spacer()
                                Text(demo.date)
                                    .font(OverlayTheme.metaFont)
                                    .foregroundStyle(.imagineAccent)
                            }
                            Text(demo.detail)
                                .font(OverlayTheme.secondaryFont)
                                .lineSpacing(OverlayTheme.secondaryLineSpacing)
                                .foregroundStyle(.primary.opacity(0.92))
                                .lineLimit(2)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.imagineAccent.opacity(0.09), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.imagineAccent.opacity(0.24), lineWidth: 0.75))
                    }
                    .frame(height: 112, alignment: .topLeading)
                    .animation(.easeInOut(duration: 0.35), value: step)
                }
                .padding(OverlayTheme.cardPadding)
                .background(OverlayTheme.cardFill, in: RoundedRectangle(cornerRadius: OverlayTheme.cardRadius, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: OverlayTheme.cardRadius, style: .continuous).strokeBorder(OverlayTheme.cardBorder, lineWidth: 0.75))

                // Clear setup action
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Button {
                            store.requestEnableInsights()
                        } label: {
                            Label(
                                RecorderStore.hasFullDiskAccess() ? "Enable Live Insights" : "Grant Full Disk Access",
                                systemImage: RecorderStore.hasFullDiskAccess() ? "sparkles" : "lock.shield"
                            )
                            .font(OverlayTheme.buttonFont)
                            .foregroundStyle(.white)
                            .padding(.horizontal, OverlayTheme.buttonPadH)
                            .padding(.vertical, OverlayTheme.buttonPadV)
                            .background(Color.imagineAccent, in: RoundedRectangle(cornerRadius: OverlayTheme.buttonRadius, style: .continuous))
                        }
                        .buttonStyle(.plain)

                        if !RecorderStore.hasFullDiskAccess() {
                            Button {
                                AppSettings.useMailInsights = false
                                AppSettings.useNotesInsights = false
                                AppSettings.useCalendarInsights = false
                                AppSettings.usePastRecordingsInsights = true
                                store.insightsEnabled = true
                            } label: {
                                Text("Past Recordings Only")
                                    .font(OverlayTheme.buttonFont.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .padding(.horizontal, OverlayTheme.buttonPadH)
                                    .padding(.vertical, OverlayTheme.buttonPadV)
                                    .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: OverlayTheme.buttonRadius, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: OverlayTheme.buttonRadius, style: .continuous)
                                            .strokeBorder(OverlayTheme.cardBorder, lineWidth: 0.75)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    #if !APP_STORE_SANDBOX
                    if !RecorderStore.hasFullDiskAccess() {
                        Text("Full Disk Access is only used locally to read Mail, Notes, and Calendar on your Mac.")
                            .font(OverlayTheme.metaFont)
                            .foregroundStyle(.tertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    #endif
                }
            }
            .padding(OverlayTheme.outerPadding)
        }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5.5))
                if Task.isCancelled { break }
                withAnimation(.easeInOut(duration: 0.35)) { step = (step + 1) % demos.count }
            }
        }
    }
}

/// Clean left-docked side panel showing the full email/note/event without opening Mail or Notes.
struct InsightDetailPanelView: View {
    let store: RecorderStore

    var body: some View {
        Group {
            if let item = store.selectedInsight {
                VStack(spacing: 0) {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            RecallSourceBadge(source: item.source)

                            if let date = item.dateLabel, !date.isEmpty {
                                Text(date)
                                    .font(OverlayTheme.metaFont)
                                    .foregroundStyle(.imagineAccent)
                            }

                            Spacer()

                            Button("Copy") { store.copy(item.fullText ?? item.detail) }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)

                            Button {
                                store.closeInsightDetail()
                            } label: {
                                Image(systemName: "xmark")
                                    .font(OverlayTheme.metaFont.weight(.semibold))
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                        }

                        Text(item.subject ?? item.title)
                            .font(OverlayTheme.headingFont)
                            .foregroundStyle(.primary)
                            .textSelection(.enabled)

                        if let sender = item.senderName, !sender.isEmpty {
                            HStack(spacing: 4) {
                                Text("From")
                                    .font(OverlayTheme.secondaryFont)
                                    .foregroundStyle(.secondary)
                                Text(sender)
                                    .font(OverlayTheme.labelFont)
                                    .foregroundStyle(.imagineAccent)
                            }
                        }
                    }
                    .padding(.horizontal, OverlayTheme.outerPadding)
                    .padding(.vertical, 12)

                    Divider()

                    ScrollView {
                        Text(item.fullText ?? item.detail)
                            .font(OverlayTheme.bodyFont)
                            .lineSpacing(OverlayTheme.bodyLineSpacing)
                            .foregroundStyle(.primary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(OverlayTheme.outerPadding)
                    }
                }
            }
        }
        .frame(minWidth: 400, maxWidth: .infinity, minHeight: 300, maxHeight: .infinity)
        .background(.ultraThinMaterial)
    }
}

