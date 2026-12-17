import Accelerate
import CoreML
import Foundation
import os
import SwiftUI

// MARK: - On-Device Speaker Embedding Abstraction

/// Extracts an L2-normalized speaker voice embedding from 16 kHz mono Float PCM speech audio.
/// Runs 100% on-device. Drop a compiled CoreML neural speaker-embedding model (e.g. WeSpeaker or
/// ECAPA-TDNN) named `SpeakerEmbedding.mlmodelc` into Application Support or app Resources to
/// activate high-accuracy multi-speaker diarization and cross-recording "Me" recognition.
protocol SpeakerEmbeddingProvider: Sendable {
    var modelName: String { get }
    var isNeuralModel: Bool { get }
    func extractEmbedding(from pcm16k: [Float]) -> [Float]?
}

/// CoreML-backed neural speaker-embedding provider.
/// Automatically discovers `SpeakerEmbedding.mlmodelc` / `WeSpeaker.mlmodelc` / `ECAPATDNN.mlmodelc`
/// in `~/Library/Application Support/Imagine Recall/Models/` or the app bundle's Resources.
final class CoreMLSpeakerEmbeddingProvider: SpeakerEmbeddingProvider, @unchecked Sendable {
    private let model: MLModel
    private let inputName: String
    private let outputName: String
    let modelName: String
    let isNeuralModel = true

    static let candidateFilenames = [
        "SpeakerEmbedding.mlmodelc",
        "WeSpeaker.mlmodelc",
        "ECAPATDNN.mlmodelc",
    ]

    static func discoverAndLoad() -> CoreMLSpeakerEmbeddingProvider? {
        let fm = FileManager.default
        var searchDirs: [URL] = []
        if let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            searchDirs.append(appSupport.appendingPathComponent("Imagine Recall/Models", isDirectory: true))
        }
        if let resURL = Bundle.main.resourceURL {
            searchDirs.append(resURL)
        }

        let config = MLModelConfiguration()
        config.computeUnits = .all

        for dir in searchDirs {
            for name in candidateFilenames {
                let url = dir.appendingPathComponent(name, isDirectory: true)
                guard fm.fileExists(atPath: url.path) else { continue }
                if let loaded = try? MLModel(contentsOf: url, configuration: config),
                   let inDesc = loaded.modelDescription.inputDescriptionsByName.first,
                   let outDesc = loaded.modelDescription.outputDescriptionsByName.first {
                    return CoreMLSpeakerEmbeddingProvider(
                        model: loaded,
                        inputName: inDesc.key,
                        outputName: outDesc.key,
                        modelName: url.deletingPathExtension().lastPathComponent
                    )
                }
            }
        }
        return nil
    }

    private init(model: MLModel, inputName: String, outputName: String, modelName: String) {
        self.model = model
        self.inputName = inputName
        self.outputName = outputName
        self.modelName = modelName
    }

    func extractEmbedding(from pcm16k: [Float]) -> [Float]? {
        // Require at least 0.8s of speech at 16 kHz for a reliable voice embedding.
        guard pcm16k.count >= 12_800 else { return nil }
        let maxSamples = 16_000 * 6 // Cap at 6s per utterance for bounded latency (~20ms on ANE)
        let slice = pcm16k.count > maxSamples ? Array(pcm16k.prefix(maxSamples)) : pcm16k
        var rms: Float = 0
        vDSP_rmsqv(slice, 1, &rms, vDSP_Length(slice.count))
        guard rms.isFinite, rms >= 0.008 else { return nil }

        guard let inputArray = try? MLMultiArray(shape: [1, NSNumber(value: slice.count)], dataType: .float32) else {
            return nil
        }
        let dst = inputArray.dataPointer.assumingMemoryBound(to: Float.self)
        slice.withUnsafeBufferPointer { src in
            if let base = src.baseAddress {
                dst.update(from: base, count: slice.count)
            }
        }

        guard let provider = try? MLDictionaryFeatureProvider(dictionary: [inputName: MLFeatureValue(multiArray: inputArray)]),
              let output = try? model.prediction(from: provider),
              let outArray = output.featureValue(for: outputName)?.multiArrayValue else {
            return nil
        }

        let count = outArray.count
        guard count >= 32 else { return nil }
        var vec = [Float](repeating: 0, count: count)
        for i in 0..<count {
            vec[i] = outArray[i].floatValue
        }
        return SpeakerMath.l2Normalize(vec)
    }
}

enum SpeakerMath {
    static func l2Normalize(_ v: [Float]) -> [Float]? {
        guard !v.isEmpty, v.allSatisfy(\.isFinite) else { return nil }
        var sumSq: Float = 0
        vDSP_svesq(v, 1, &sumSq, vDSP_Length(v.count))
        let norm = sqrt(sumSq)
        guard norm.isFinite, norm > 1e-6 else { return nil }
        var inv = 1.0 / norm
        var out = [Float](repeating: 0, count: v.count)
        vDSP_vsmul(v, 1, &inv, &out, 1, vDSP_Length(v.count))
        return out
    }

    static func cosineSimilarity(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var dot: Float = 0
        vDSP_dotpr(a, 1, b, 1, &dot, vDSP_Length(a.count))
        return dot
    }

    /// Running L2-normalized centroid update for progressive on-device voice learning.
    static func updateCentroid(existing: [Float], existingWeight: Int, adding sample: [Float]) -> [Float] {
        guard existing.count == sample.count, existingWeight > 0 else {
            return l2Normalize(sample) ?? sample
        }
        let w = Float(existingWeight)
        let total = w + 1.0
        var blended = [Float](repeating: 0, count: existing.count)
        for i in 0..<existing.count {
            blended[i] = (existing[i] * w + sample[i]) / total
        }
        return l2Normalize(blended) ?? existing
    }
}

// MARK: - On-Device Speaker Profile Store

struct VoiceProfile: Codable, Sendable, Identifiable, Equatable {
    let id: String              // "me" for primary user, or UUID string for known speakers
    var displayName: String     // "Me" or user-assigned name
    var isPrimaryUser: Bool
    var embedding: [Float]      // L2-normalized voiceprint centroid (empty until neural samples exist)
    var sampleCount: Int
    var updatedAt: Date
}

struct SpeakerCorrectionRecord: Codable, Sendable {
    let recordingDirectory: String
    let originalLabel: String
    let correctedLabel: String
    let timestamp: Date
}

/// Persists on-device speaker voiceprints and user corrections in Application Support.
/// Never syncs raw audio or voiceprints to any cloud service.
@MainActor
@Observable
final class SpeakerProfileStore {
    static let shared = SpeakerProfileStore()

    /// High-confidence thresholds so uncertain matches fall back to generic "Speaker N" labels.
    nonisolated static let meMatchThreshold: Float = 0.72
    nonisolated static let knownSpeakerMatchThreshold: Float = 0.74
    nonisolated static let sessionClusterThreshold: Float = 0.68
    nonisolated static let minMeSamplesForAutoRecognition: Int = 2

    private(set) var profiles: [VoiceProfile] = []
    private(set) var correctionsCount: Int = 0
    private(set) var neuralModelName: String? = nil

    private let embeddingProvider: SpeakerEmbeddingProvider?
    private let lock = OSAllocatedUnfairLock(initialState: [VoiceProfile]())

    var hasNeuralDiarizationModel: Bool { embeddingProvider != nil }
    var primaryUserProfile: VoiceProfile? { profiles.first(where: \.isPrimaryUser) }

    /// Thread-safe snapshot of current profiles for background transcription workers.
    nonisolated func snapshotProfiles() -> [VoiceProfile] {
        lock.withLock { $0 }
    }

    nonisolated func provider() -> SpeakerEmbeddingProvider? {
        embeddingProvider
    }

    private static var storageURL: URL {
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        let dir = base.appendingPathComponent("Imagine Recall", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("speaker-profiles.json")
    }

    private struct PersistedState: Codable {
        var profiles: [VoiceProfile]
        var recentCorrections: [SpeakerCorrectionRecord]
    }

    private var recentCorrections: [SpeakerCorrectionRecord] = []

    private init() {
        let loadedProvider = CoreMLSpeakerEmbeddingProvider.discoverAndLoad()
        self.embeddingProvider = loadedProvider
        self.neuralModelName = loadedProvider?.modelName
        load()
    }

    private func load() {
        guard let data = try? Data(contentsOf: Self.storageURL),
              let decoded = try? JSONDecoder().decode(PersistedState.self, from: data) else {
            return
        }
        self.profiles = decoded.profiles
        self.recentCorrections = decoded.recentCorrections
        self.correctionsCount = decoded.recentCorrections.count
        lock.withLock { $0 = decoded.profiles }
    }

    private func persist() {
        let state = PersistedState(
            profiles: profiles,
            recentCorrections: Array(recentCorrections.suffix(200))
        )
        let snapshot = profiles
        lock.withLock { $0 = snapshot }
        if let data = try? JSONEncoder().encode(state) {
            try? data.write(to: Self.storageURL, options: .atomic)
        }
    }

    /// Learns a voice sample into the primary user ("Me") or named speaker profile.
    func enrollSample(displayName: String, isPrimaryUser: Bool, embedding: [Float]) {
        guard let normalized = SpeakerMath.l2Normalize(embedding) else { return }
        if isPrimaryUser {
            if let idx = profiles.firstIndex(where: \.isPrimaryUser) {
                let existing = profiles[idx]
                profiles[idx].embedding = SpeakerMath.updateCentroid(
                    existing: existing.embedding,
                    existingWeight: existing.sampleCount,
                    adding: normalized
                )
                profiles[idx].sampleCount += 1
                profiles[idx].updatedAt = .now
            } else {
                profiles.insert(VoiceProfile(
                    id: "me",
                    displayName: "Me",
                    isPrimaryUser: true,
                    embedding: normalized,
                    sampleCount: 1,
                    updatedAt: .now
                ), at: 0)
            }
        } else {
            let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            if let idx = profiles.firstIndex(where: { !$0.isPrimaryUser && $0.displayName.caseInsensitiveCompare(trimmed) == .orderedSame }) {
                let existing = profiles[idx]
                profiles[idx].embedding = SpeakerMath.updateCentroid(
                    existing: existing.embedding,
                    existingWeight: existing.sampleCount,
                    adding: normalized
                )
                profiles[idx].sampleCount += 1
                profiles[idx].updatedAt = .now
            } else {
                profiles.append(VoiceProfile(
                    id: UUID().uuidString,
                    displayName: trimmed,
                    isPrimaryUser: false,
                    embedding: normalized,
                    sampleCount: 1,
                    updatedAt: .now
                ))
            }
        }
        persist()
    }

    /// Records a manual speaker correction and, if a neural model + audio slice are available,
    /// updates the on-device voiceprint for future recordings.
    func recordCorrection(
        recordingDirectory: URL?,
        originalLabel: String,
        correctedLabel: String,
        audioSample16k: [Float]? = nil
    ) {
        let clean = correctedLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        recentCorrections.append(SpeakerCorrectionRecord(
            recordingDirectory: recordingDirectory?.lastPathComponent ?? "live",
            originalLabel: originalLabel,
            correctedLabel: clean,
            timestamp: .now
        ))
        correctionsCount = recentCorrections.count

        if !clean.lowercased().hasPrefix("speaker "),
           let audio = audioSample16k, let provider = embeddingProvider,
           let emb = provider.extractEmbedding(from: audio) {
            let isMe = clean.caseInsensitiveCompare("Me") == .orderedSame
            enrollSample(displayName: isMe ? "Me" : clean, isPrimaryUser: isMe, embedding: emb)
        } else {
            persist()
        }
    }

    /// Returns previously used custom speaker names (for quick-pick suggestions when renaming).
    var knownSpeakerNames: [String] {
        var names: [String] = []
        var seen: Set<String> = ["me"]
        for p in profiles where !p.isPrimaryUser {
            let key = p.displayName.lowercased()
            if seen.insert(key).inserted { names.append(p.displayName) }
        }
        for c in recentCorrections.reversed() {
            let label = c.correctedLabel
            let key = label.lowercased()
            if !key.hasPrefix("speaker "), seen.insert(key).inserted {
                names.append(label)
            }
            if names.count >= 8 { break }
        }
        return names
    }

    func resetVoiceProfiles() {
        profiles = []
        recentCorrections = []
        correctionsCount = 0
        persist()
    }
}

// MARK: - Per-Session Online Speaker Diarizer

/// Assigns confidence-gated speaker labels ("Me", "Speaker 1", "Speaker 2", …) during live
/// streaming and post-recording transcription.
/// - With a CoreML neural embedding model installed: performs online speaker clustering and
///   voiceprint verification against the user's on-device "Me" profile.
/// - Without a neural model: uses reliable audio-channel attribution (`.me` -> "Me", `.call` -> "Speaker 1")
///   without guessing multiple speakers from a single mono channel.
final class SessionDiarizer: @unchecked Sendable {
    private struct Cluster {
        let label: String
        var centroid: [Float]
        var count: Int
    }

    private let provider: SpeakerEmbeddingProvider?
    private let knownProfiles: [VoiceProfile]
    private let state = OSAllocatedUnfairLock(initialState: (clusters: [Cluster](), nextSpeakerNumber: 1))

    init(
        provider: SpeakerEmbeddingProvider? = nil,
        knownProfiles: [VoiceProfile] = []
    ) {
        self.provider = provider
        self.knownProfiles = knownProfiles
    }

    /// Resolves the speaker label for a single utterance.
    func assignLabel(channel: Speaker, audio16k: [Float]) -> String {
        guard let provider, let embedding = provider.extractEmbedding(from: audio16k) else {
            // No neural model or utterance too short: fall back to deterministic channel label.
            return channel == .me ? "Me" : "Speaker 1"
        }

        // 1. Check primary user ("Me") voiceprint if enough confirmed samples exist.
        if let meProfile = knownProfiles.first(where: { $0.isPrimaryUser && $0.sampleCount >= SpeakerProfileStore.minMeSamplesForAutoRecognition && !$0.embedding.isEmpty }) {
            let sim = SpeakerMath.cosineSimilarity(embedding, meProfile.embedding)
            if sim >= SpeakerProfileStore.meMatchThreshold {
                return "Me"
            }
        } else if channel == .me {
            // Before "Me" is enrolled, the isolated local microphone channel defaults to "Me".
            return "Me"
        }

        // 2. Check other named voiceprints with high confidence.
        var bestKnown: (name: String, sim: Float)?
        for profile in knownProfiles where !profile.isPrimaryUser && !profile.embedding.isEmpty {
            let sim = SpeakerMath.cosineSimilarity(embedding, profile.embedding)
            if sim >= SpeakerProfileStore.knownSpeakerMatchThreshold, sim > (bestKnown?.sim ?? 0) {
                bestKnown = (profile.displayName, sim)
            }
        }
        if let bestKnown {
            return bestKnown.name
        }

        // 3. Online session clustering ("Speaker 1", "Speaker 2", …).
        return state.withLock { s in
            var bestIdx: Int?
            var bestSim: Float = 0
            for (idx, cluster) in s.clusters.enumerated() {
                let sim = SpeakerMath.cosineSimilarity(embedding, cluster.centroid)
                if sim > bestSim {
                    bestSim = sim
                    bestIdx = idx
                }
            }
            if let idx = bestIdx, bestSim >= SpeakerProfileStore.sessionClusterThreshold {
                s.clusters[idx].centroid = SpeakerMath.updateCentroid(
                    existing: s.clusters[idx].centroid,
                    existingWeight: s.clusters[idx].count,
                    adding: embedding
                )
                s.clusters[idx].count += 1
                return s.clusters[idx].label
            }
            let label = "Speaker \(s.nextSpeakerNumber)"
            s.nextSpeakerNumber += 1
            s.clusters.append(Cluster(label: label, centroid: embedding, count: 1))
            return label
        }
    }
}

// MARK: - Shared Speaker Color & Attribution Editor Popover

enum SpeakerPalette {
    static func color(for label: String) -> Color {
        let lower = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower == "me" { return .accentColor }
        if lower == "speaker 1" || lower == "call" { return .orange }
        if lower == "speaker 2" { return .purple }
        if lower == "speaker 3" { return .teal }
        if lower == "speaker 4" { return .pink }
        // Deterministic palette color for custom speaker names.
        let palette: [Color] = [.orange, .purple, .teal, .indigo, .pink, .mint]
        var hash = 0
        for scalar in lower.unicodeScalars { hash = (hash &* 31) &+ Int(scalar.value) }
        return palette[abs(hash) % palette.count]
    }
}

struct SpeakerAttributionPopover: View {
    let currentLabel: String
    let existingLabels: [String]
    let allowRenameAll: Bool
    let onApply: (_ newLabel: String, _ applyToAll: Bool) -> Void
    let onDismiss: () -> Void

    @State private var customName: String = ""
    @State private var applyToAll: Bool = true
    @FocusState private var nameFocused: Bool

    private var quickOptions: [String] {
        var opts: [String] = []
        var seen: Set<String> = [currentLabel.lowercased()]
        if currentLabel.caseInsensitiveCompare("Me") != .orderedSame {
            opts.append("Me")
            seen.insert("me")
        }
        for label in existingLabels {
            let key = label.lowercased()
            if seen.insert(key).inserted {
                opts.append(label)
            }
        }
        for known in SpeakerProfileStore.shared.knownSpeakerNames {
            let key = known.lowercased()
            if seen.insert(key).inserted {
                opts.append(known)
            }
        }
        for generic in ["Speaker 1", "Speaker 2", "Speaker 3"] {
            let key = generic.lowercased()
            if seen.insert(key).inserted, opts.count < 6 {
                opts.append(generic)
            }
        }
        return opts
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Speaker Attribution")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Text(currentLabel)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(SpeakerPalette.color(for: currentLabel))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(SpeakerPalette.color(for: currentLabel).opacity(0.12), in: Capsule())
            }

            if allowRenameAll {
                Picker("", selection: $applyToAll) {
                    Text("All \"\(currentLabel)\"").tag(true)
                    Text("This turn only").tag(false)
                }
                .pickerStyle(.segmented)
                .controlSize(.small)
                .labelsHidden()
            }

            if currentLabel.caseInsensitiveCompare("Me") != .orderedSame {
                Button {
                    onApply("Me", applyToAll)
                    onDismiss()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "person.wave.2.fill")
                            .font(.system(size: 11))
                        Text("Identify as Me")
                            .font(.system(size: 12, weight: .semibold))
                        Spacer()
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: 6) {
                TextField("Rename speaker…", text: $customName)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12))
                    .focused($nameFocused)
                    .onSubmit { commitCustom() }

                Button("Save") { commitCustom() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(customName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            let choices = quickOptions.filter { $0.caseInsensitiveCompare("Me") != .orderedSame }
            if !choices.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Quick Assign")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 5) {
                            ForEach(choices, id: \.self) { label in
                                Button {
                                    onApply(label, applyToAll)
                                    onDismiss()
                                } label: {
                                    Text(label)
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(.primary)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3.5)
                                        .background(Color.primary.opacity(0.07), in: Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
        }
        .padding(12)
        .frame(width: 248)
    }

    private func commitCustom() {
        let trimmed = customName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        onApply(trimmed, applyToAll)
        onDismiss()
    }
}
