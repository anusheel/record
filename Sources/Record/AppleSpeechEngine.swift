import AVFoundation
import Foundation
import os
#if canImport(Speech)
import Speech
#endif

/// Zero-download on-device speech recognizer backed by Apple's `SpeechAnalyzer` + `SpeechTranscriber` (iOS 26+ / macOS 26+).
/// Used automatically on first launch so users can record and transcribe immediately (0 MB download) while the
/// high-accuracy Cohere Metal model downloads in the background, then hands off seamlessly once Cohere is ready.
enum AppleSpeechEngine {
    /// Single-flight coordinator that caches a locale ONLY after its OS-managed speech asset is verified installed.
    /// Failed offline attempts clear `inFlight` so subsequent foreground/wake retries recover automatically.
    private actor LocaleCoordinator {
        private var cachedLocale: Locale?
        private var inFlight: Task<Locale, Error>?

        func ensureReady() async throws -> Locale {
            if let cached = cachedLocale {
                return cached
            }
            if let existing = inFlight {
                return try await existing.value
            }
            let task = Task<Locale, Error> {
                #if canImport(Speech)
                if #available(macOS 26.0, iOS 26.0, *) {
                    guard SpeechTranscriber.isAvailable else {
                        throw NSError(domain: "AppleSpeechEngine", code: 1, userInfo: [
                            NSLocalizedDescriptionKey: "On-device Apple SpeechAnalyzer is unavailable on this device."
                        ])
                    }
                    let preferred = Locale(identifier: "en-US")
                    let locale: Locale
                    if let currentMatch = await SpeechTranscriber.supportedLocale(equivalentTo: Locale.current) {
                        locale = currentMatch
                    } else if let enMatch = await SpeechTranscriber.supportedLocale(equivalentTo: preferred) {
                        locale = enMatch
                    } else {
                        locale = preferred
                    }
                    let transcriber = SpeechTranscriber(locale: locale, preset: .timeIndexedProgressiveTranscription)
                    if let req = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                        try await req.downloadAndInstall()
                    }
                    // Verify asset is actually installed before caching (never cache failed/cancelled installs).
                    if let stillPending = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                        _ = stillPending
                        throw NSError(domain: "AppleSpeechEngine", code: 3, userInfo: [
                            NSLocalizedDescriptionKey: "On-device speech asset is not yet installed."
                        ])
                    }
                    return locale
                }
                #endif
                throw NSError(domain: "AppleSpeechEngine", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: "SpeechAnalyzer requires iOS 26 / macOS 26 or later."
                ])
            }
            inFlight = task
            defer { inFlight = nil }
            let resolved = try await task.value
            cachedLocale = resolved
            return resolved
        }

        func cached() -> Locale? {
            cachedLocale
        }
    }

    private static let coordinator = LocaleCoordinator()

    /// Languages supported by Cohere Transcribe 2.0 (English-primary + major European/Asian languages).
    /// Non-English locales outside this set stay on Apple SpeechAnalyzer instead of being forced to English.
    private static let cohereSupportedLanguages: Set<String> = [
        "en", "fr", "de", "es", "it", "pt", "nl", "pl", "ja", "ko", "zh", "ar", "vi", "el"
    ]

    struct Word: Sendable {
        let text: String
        let start: Double
    }

    struct Segment: Sendable {
        let start: Double
        let text: String
        let words: [Word]
    }

    static var isAvailableOnThisOS: Bool {
        #if canImport(Speech)
        if #available(macOS 26.0, iOS 26.0, *) {
            return SpeechTranscriber.isAvailable
        }
        #endif
        return false
    }

    /// Returns the BCP-47 2-letter language code for Cohere if the current device locale is supported, or nil if unsupported.
    static func preferredCohereLanguage(for locale: Locale = .current) -> String? {
        let code = locale.language.languageCode?.identifier.lowercased() ?? "en"
        return cohereSupportedLanguages.contains(code) ? code : nil
    }

    /// Returns the Cohere language code to use for transcription: respects device locale when supported;
    /// on older OSes without Apple SpeechAnalyzer, falls back to `"en"` instead of disabling transcription.
    static func effectiveCohereLanguage(for locale: Locale = .current) -> String? {
        if let supported = preferredCohereLanguage(for: locale) {
            return supported
        }
        return isAvailableOnThisOS ? nil : "en"
    }

    /// Resolves an ALREADY-INSTALLED local SpeechTranscriber locale without starting any network download.
    /// Accepts ONLY the user's equivalent current locale or English (en-US) — never an arbitrary unrelated language.
    static func installedLocaleNow() async -> Locale? {
        #if canImport(Speech)
        if #available(macOS 26.0, iOS 26.0, *) {
            guard SpeechTranscriber.isAvailable else { return nil }
            let installed = await SpeechTranscriber.installedLocales
            guard !installed.isEmpty else { return nil }
            if let cached = await coordinator.cached(),
               installed.contains(where: { $0.identifier == cached.identifier }) {
                return cached
            }
            let preferred = Locale(identifier: "en-US")
            let want: Locale?
            if let currentMatch = await SpeechTranscriber.supportedLocale(equivalentTo: Locale.current) {
                want = currentMatch
            } else {
                want = await SpeechTranscriber.supportedLocale(equivalentTo: preferred)
            }
            if let w = want, installed.contains(where: { $0.identifier == w.identifier }) {
                return w
            }
            if let enMatch = installed.first(where: { $0.identifier == "en_US" || $0.identifier == "en-US" }) {
                return enMatch
            }
            return nil
        }
        #endif
        return nil
    }

    /// Background warm-up: downloads/verifies Apple's OS-managed speech asset without blocking any Stop or live path.
    static func ensureLocaleReady() async -> Locale? {
        try? await coordinator.ensureReady()
    }

    /// True if an acceptable OS speech asset is already verified installed locally (0 MB, ready offline right now).
    static func isAssetReadyNow() async -> Bool {
        (await installedLocaleNow()) != nil
    }

    /// Transcribes a complete audio file (WAV/M4A) in a single streaming Neural Engine pass (~70–100x real-time)
    /// using ONLY already-installed local OS assets (never triggers network downloads on Stop paths).
    static func transcribeFile(
        url: URL,
        baseOffset: Double = 0,
        contextualTerms: [String] = []
    ) async throws -> [Segment] {
        #if canImport(Speech)
        if #available(macOS 26.0, iOS 26.0, *) {
            guard let locale = await installedLocaleNow() else {
                throw NSError(domain: "AppleSpeechEngine", code: 3, userInfo: [
                    NSLocalizedDescriptionKey: "On-device speech asset is not yet installed."
                ])
            }
            let audioFile = try AVAudioFile(forReading: url)
            guard audioFile.length > 0 else { return [] }

            let transcriber = SpeechTranscriber(locale: locale, preset: .timeIndexedProgressiveTranscription)
            let analyzer = SpeechAnalyzer(modules: [transcriber])
            if !contextualTerms.isEmpty {
                let ctx = AnalysisContext()
                ctx.contextualStrings[.general] = contextualTerms
                try? await analyzer.setContext(ctx)
            }

            async let collected: [Segment] = {
                var segments: [Segment] = []
                for try await result in transcriber.results {
                    guard result.isFinal else { continue }
                    let rawText = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !rawText.isEmpty else { continue }

                    var words: [Word] = []
                    var firstWordStart: Double?
                    for run in result.text.runs {
                        let piece = String(result.text[run.range].characters).trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !piece.isEmpty else { continue }
                        let runStart: Double?
                        if let tr = run.audioTimeRange, tr.start.isValid, tr.start.isNumeric {
                            runStart = max(0, tr.start.seconds)
                        } else {
                            runStart = nil
                        }
                        if firstWordStart == nil, let s = runStart {
                            firstWordStart = s
                        }
                        let tokens = piece.split(whereSeparator: \.isWhitespace)
                        if tokens.count <= 1 {
                            let t = baseOffset + (runStart ?? firstWordStart ?? 0)
                            words.append(Word(text: piece, start: (t * 10).rounded() / 10))
                        } else {
                            let baseT = runStart ?? firstWordStart ?? 0
                            let span = (run.audioTimeRange?.duration.isNumeric == true) ? max(0, run.audioTimeRange!.duration.seconds) : 0
                            for (i, tok) in tokens.enumerated() {
                                let frac = Double(i) / Double(tokens.count)
                                let t = baseOffset + baseT + span * frac
                                words.append(Word(text: String(tok), start: (t * 10).rounded() / 10))
                            }
                        }
                    }

                    let segStart: Double
                    if let s = firstWordStart {
                        segStart = baseOffset + s
                    } else if result.range.start.isValid && result.range.start.isNumeric {
                        segStart = baseOffset + max(0, result.range.start.seconds)
                    } else {
                        segStart = baseOffset
                    }
                    segments.append(Segment(
                        start: (segStart * 10).rounded() / 10,
                        text: rawText,
                        words: words
                    ))
                }
                return segments
            }()

            if let lastSample = try await analyzer.analyzeSequence(from: audioFile) {
                try await analyzer.finalizeAndFinish(through: lastSample)
            } else {
                await analyzer.cancelAndFinishNow()
            }
            return try await collected
        }
        #endif
        throw NSError(domain: "AppleSpeechEngine", code: 2, userInfo: [
            NSLocalizedDescriptionKey: "SpeechAnalyzer requires iOS 26 / macOS 26 or later."
        ])
    }

    /// Transcribes an in-memory 16 kHz mono Float PCM slice using ONLY already-installed local OS assets.
    static func transcribeSamples(
        _ samples: [Float],
        sampleRate: Double = 16_000
    ) async throws -> String {
        guard samples.count >= 4_000 else { return "" }
        #if canImport(Speech)
        if #available(macOS 26.0, iOS 26.0, *) {
            guard let locale = await installedLocaleNow() else {
                throw NSError(domain: "AppleSpeechEngine", code: 3, userInfo: [
                    NSLocalizedDescriptionKey: "On-device speech asset is not yet installed."
                ])
            }
            let transcriber = SpeechTranscriber(
                locale: locale,
                transcriptionOptions: [],
                reportingOptions: [],
                attributeOptions: []
            )
            guard let srcFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: sampleRate,
                channels: 1,
                interleaved: false
            ),
            let srcBuf = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: AVAudioFrameCount(samples.count)) else {
                return ""
            }
            srcBuf.frameLength = AVAudioFrameCount(samples.count)
            if let ch = srcBuf.floatChannelData?[0] {
                samples.withUnsafeBufferPointer { ptr in
                    if let base = ptr.baseAddress {
                        ch.update(from: base, count: samples.count)
                    }
                }
            }

            let targetFormat = await SpeechAnalyzer.bestAvailableAudioFormat(
                compatibleWith: [transcriber],
                considering: srcFormat
            ) ?? srcFormat

            let inputBuffer: AVAudioPCMBuffer
            if targetFormat == srcFormat {
                inputBuffer = srcBuf
            } else if let converter = AVAudioConverter(from: srcFormat, to: targetFormat) {
                let ratio = targetFormat.sampleRate / srcFormat.sampleRate
                let outCap = AVAudioFrameCount(ceil(Double(samples.count) * ratio)) + 1024
                guard let outBuf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCap) else {
                    return ""
                }
                var convErr: NSError?
                var supplied = false
                converter.convert(to: outBuf, error: &convErr) { _, outStatus in
                    if supplied {
                        outStatus.pointee = .endOfStream
                        return nil
                    }
                    supplied = true
                    outStatus.pointee = .haveData
                    return srcBuf
                }
                guard convErr == nil, outBuf.frameLength > 0 else { return "" }
                inputBuffer = outBuf
            } else {
                return ""
            }

            let analyzer = SpeechAnalyzer(modules: [transcriber])
            async let collected: String = {
                var parts: [String] = []
                for try await result in transcriber.results {
                    if result.isFinal {
                        let s = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !s.isEmpty { parts.append(s) }
                    }
                }
                return parts.joined(separator: " ")
            }()

            let stream = AsyncStream<AnalyzerInput> { cont in
                cont.yield(AnalyzerInput(buffer: inputBuffer))
                cont.finish()
            }
            if let lastSample = try await analyzer.analyzeSequence(stream) {
                try await analyzer.finalizeAndFinish(through: lastSample)
            } else {
                await analyzer.cancelAndFinishNow()
            }
            return try await collected
        }
        #endif
        return ""
    }
}
