import AVFoundation
import Foundation

/// Shared cross-platform video segment metadata (`video_segments.json`) used by both macOS and iOS players.
struct SharedVideoSegment: Codable, Sendable, Equatable {
    let file: String
    let startOffset: Double
    let duration: Double
}

/// Canonical cross-platform recording storage helpers (ownership validation, iCloud placeholder normalization,
/// unmixed raw WAV inspection, strict Markdown parsing, and segmented video composition).
enum RecordingStorage {
    struct ParsedMarkdownSegment: Sendable, Equatable {
        let offsetSeconds: Double
        let speaker: String
        let text: String
    }

    struct RawWavInspection: Sendable, Equatable {
        let blockingNames: [String]
        let emptyLeftoverURLs: [URL]
        var hasBlockingParts: Bool { !blockingNames.isEmpty }
    }

    /// Normalizes an iCloud eviction placeholder name (`.foo.icloud` -> `foo`).
    static func normalizeCloudFilename(_ rawName: String) -> String {
        if rawName.hasPrefix("."), rawName.hasSuffix(".icloud") {
            return String(rawName.dropFirst().dropLast(".icloud".count))
        }
        return rawName
    }

    /// Strict ownership verification shared by macOS and iOS before recursive deletion or continuation.
    /// Requires `directory` to reside strictly inside one of `approvedRoots` AND either carry
    /// `.imagine-session` OR match a Recall timestamp folder name paired with an independent recording artifact.
    static func isOwnedSessionDirectory(
        _ directory: URL,
        approvedRoots: [URL],
        fm: FileManager = .default
    ) -> Bool {
        let resolved = directory.resolvingSymlinksInPath().standardizedFileURL
        let resolvedPath = resolved.path
        let normalizedRoots = approvedRoots.map { $0.resolvingSymlinksInPath().standardizedFileURL.path }
        // Explicitly reject equality with EVERY approved root (even if one root is nested inside another!).
        guard !normalizedRoots.contains(resolvedPath) else { return false }
        guard normalizedRoots.contains(where: { resolvedPath.hasPrefix($0 + "/") }) else { return false }

        let hasMarker = fm.fileExists(atPath: resolved.appendingPathComponent(".imagine-session").path)
            || fm.fileExists(atPath: resolved.appendingPathComponent("..imagine-session.icloud").path)
        if hasMarker { return true }

        let folderName = resolved.lastPathComponent
        let hasTimestampName = folderName.count >= 16
            && folderName.range(of: #"^\d{4}-\d{2}-\d{2}[_-]\d{2}-\d{2}"#, options: .regularExpression) != nil
        guard hasTimestampName else { return false }

        let artifacts = ["recording.m4a", "recording.mov", "transcript.json", "me.wav"]
        return artifacts.contains { name in
            fm.fileExists(atPath: resolved.appendingPathComponent(name).path)
                || fm.fileExists(atPath: resolved.appendingPathComponent(".\(name).icloud").path)
        }
    }

    /// Inspects a session folder for unfinished raw WAV parts (`me.wav`, `call.wav`, `me_N.wav`, `call_N.wav`),
    /// including evicted `.icloud` placeholders. Propagates enumeration errors (fail-closed) while distinguishing
    /// confirmed 0-frame startup remnants from real audio tracks.
    static func inspectUnmixedRawWavParts(in directory: URL, fm: FileManager = .default) throws -> RawWavInspection {
        let entries = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        var blocking: [String] = []
        var emptyLeftovers: [URL] = []

        for url in entries {
            let rawName = url.lastPathComponent
            let isCloudStub = rawName.hasPrefix(".") && rawName.hasSuffix(".icloud")
            let logical = normalizeCloudFilename(rawName)
            guard logical.lowercased().hasSuffix(".wav") else { continue }
            let isRawTrack = logical == "me.wav" || logical == "call.wav"
                || logical.hasPrefix("me_") || logical.hasPrefix("call_")
            guard isRawTrack else { continue }

            if isCloudStub {
                // Evicted raw WAV in iCloud cannot be proven empty — fail closed.
                blocking.append(logical)
                continue
            }
            if let af = try? AVAudioFile(forReading: url), af.length == 0 {
                emptyLeftovers.append(url)
            } else {
                // Non-empty or temporarily unreadable raw WAV — block continuation so audio is never skipped.
                blocking.append(logical)
            }
        }
        return RawWavInspection(blockingNames: blocking.sorted(), emptyLeftoverURLs: emptyLeftovers)
    }

    private static let exactPlaceholders: Set<String> = [
        "_Audio saved (transcription pending)._",
        "_Audio saved (no speech detected)._",
        "_No speech detected._",
        "_(No speech detected)_",
    ]

    /// Strict Markdown transcript parser for continuation fallback when `transcript.json` is absent.
    /// - Supports colons inside custom speaker names (e.g. `**Alex: PM:**`).
    /// - Validates seconds `0..<60`.
    /// - Recognizes ONLY Recall's exact generated title header (`# Recording (...)` / `# Recording — ...`),
    ///   horizontal rules (`---`), and exact placeholder lines. Any other heading or body line sets
    ///   `hasUnparsedContent = true` so callers never silently discard custom/multiline Markdown content.
    static func parseMarkdownSegmentsStrict(_ markdown: String) -> (segments: [ParsedMarkdownSegment], hasUnparsedContent: Bool) {
        var out: [ParsedMarkdownSegment] = []
        var hasUnparsed = false
        let pattern = #"^\[(\d{1,3}):(\d{2})\]\s+\*\*([^*]+):\*\*\s*(.+)$"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return ([], !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        var sawFirstContentLine = false
        for rawLine in markdown.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line == "---" { continue }
            if !sawFirstContentLine {
                sawFirstContentLine = true
                // Accept ONLY Recall's exact generated title header on the very first non-empty line:
                // macOS: "# Recording (Voice) — <date>" / "# Recording (Voice + Screen) — <date>"
                // iOS:   "# Recording (<date containing digits>)"
                let isExactDateHeader: Bool
                if line.hasPrefix("# Recording ("), line.hasSuffix(")"),
                   line.filter({ $0 == "(" || $0 == ")" }).count == 2 {
                    let inner = line.dropFirst("# Recording (".count).dropLast()
                    isExactDateHeader = inner.contains(where: \.isNumber)
                } else {
                    isExactDateHeader = false
                }
                let isExactHeader = (line == "# Recording")
                    || line.hasPrefix("# Recording (Voice) — ")
                    || line.hasPrefix("# Recording (Voice + Screen) — ")
                    || isExactDateHeader
                if isExactHeader {
                    continue
                }
            }
            if exactPlaceholders.contains(line) { continue }

            let range = NSRange(line.startIndex..., in: line)
            guard let m = regex.firstMatch(in: line, range: range),
                  let minR = Range(m.range(at: 1), in: line),
                  let secR = Range(m.range(at: 2), in: line),
                  let spkR = Range(m.range(at: 3), in: line),
                  let txtR = Range(m.range(at: 4), in: line),
                  let mins = Int(line[minR]),
                  let secs = Int(line[secR]),
                  secs >= 0 && secs < 60 else {
                hasUnparsed = true
                continue
            }
            let speaker = String(line[spkR]).trimmingCharacters(in: .whitespaces)
            let text = String(line[txtR]).trimmingCharacters(in: .whitespaces)
            guard !speaker.isEmpty, !text.isEmpty else {
                hasUnparsed = true
                continue
            }
            out.append(ParsedMarkdownSegment(offsetSeconds: Double(mins * 60 + secs), speaker: speaker, text: text))
        }
        return (out, hasUnparsed)
    }

    static func loadVideoSegments(in directory: URL) -> [SharedVideoSegment] {
        let url = directory.appendingPathComponent("video_segments.json")
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([SharedVideoSegment].self, from: data) else {
            return []
        }
        return decoded.filter { $0.duration > 0.05 }.sorted { $0.startOffset < $1.startOffset }
    }

    /// Composes a continuous `recording.m4a` audio track with one or more time-stamped screen video
    /// segments placed at their exact `startOffset` positions (used by both macOS and iOS players).
    static func buildSegmentedComposition(
        audioURL: URL,
        segments: [SharedVideoSegment],
        dirURL: URL
    ) async -> AVMutableComposition? {
        let comp = AVMutableComposition()
        let audioAsset = AVURLAsset(url: audioURL)
        guard let audioDur = try? await audioAsset.load(.duration), audioDur.seconds > 0,
              let srcAudio = try? await audioAsset.loadTracks(withMediaType: .audio).first,
              let compAudio = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            return nil
        }
        do {
            try compAudio.insertTimeRange(CMTimeRange(start: .zero, duration: audioDur), of: srcAudio, at: .zero)
        } catch {
            return nil
        }

        if let compVideo = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) {
            var prevEndSec: Double = 0
            for seg in segments {
                let segURL = dirURL.appendingPathComponent(seg.file)
                let vAsset = AVURLAsset(url: segURL)
                guard let vDur = try? await vAsset.load(.duration), vDur.seconds > 0,
                      let srcVideo = try? await vAsset.loadTracks(withMediaType: .video).first else { continue }
                let startSec = max(prevEndSec, max(0, seg.startOffset))
                let maxDurSec = max(0, audioDur.seconds - startSec)
                guard maxDurSec > 0.05 else { continue }
                let insertSec = min(vDur.seconds, maxDurSec)
                let atTime = CMTime(seconds: startSec, preferredTimescale: 600)
                let clampedDur = CMTime(seconds: insertSec, preferredTimescale: 600)
                do {
                    try compVideo.insertTimeRange(CMTimeRange(start: .zero, duration: clampedDur), of: srcVideo, at: atTime)
                    prevEndSec = startSec + insertSec
                } catch {
                    continue
                }
            }
        }
        return comp
    }
}
