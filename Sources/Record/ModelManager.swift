import CryptoKit
import Foundation

/// Generic, manifest-driven model downloader & updater.
/// Swapping the ASR model later only requires uploading a new folder and updating `manifest.json` on Hugging Face.
actor ModelManager {
    static let defaultManifestURL = URL(string: "https://huggingface.co/anusheel/imagine-record-asr/resolve/a99bc1ca7bcf39151588274dbcf35987b398471f/manifest.json")!

    struct Manifest: Codable, Sendable {
        struct FileEntry: Codable, Sendable {
            let name: String
            let url: String
            let sha256: String
            let bytes: Int64
        }
        let version: String
        let files: [FileEntry]
    }

    struct Progress: Sendable {
        let fraction: Double
        let label: String
    }

    static var modelsRoot: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Record/models", isDirectory: true)
    }

    #if os(macOS)
    static var legacyCacheFolder: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/cohere-metal/nano", isDirectory: true)
    }

    static var fullCacheFolder: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/cohere-metal/full", isDirectory: true)
    }

    /// True on high-memory Macs (>= 32 GB unified RAM) that can comfortably run and keep
    /// the larger Full ASR model resident without memory pressure.
    static var isHighMemoryMac: Bool {
        ProcessInfo.processInfo.physicalMemory >= (32 as UInt64) * 1024 * 1024 * 1024
    }
    #endif

    private static var manifestURL: URL {
        if let env = ProcessInfo.processInfo.environment["RECORD_MODEL_MANIFEST_URL"],
           let url = URL(string: env.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return url
        }
        #if os(macOS)
        let cfg = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/record/config.env")
        if let raw = try? String(contentsOf: cfg, encoding: .utf8) {
            for line in raw.split(separator: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("RECORD_MODEL_MANIFEST_URL=") {
                    let val = String(trimmed.dropFirst("RECORD_MODEL_MANIFEST_URL=".count))
                        .trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
                    if let url = URL(string: val) { return url }
                }
            }
        }
        #endif
        if let saved = UserDefaults.standard.string(forKey: "modelManifestURL"),
           let url = URL(string: saved.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return url
        }
        return defaultManifestURL
    }

    /// Returns a ready-to-use local model directory if one is already cached (works 100% offline).
    static func existingLocalFolder() -> URL? {
        let fm = FileManager.default
        #if os(macOS)
        if isHighMemoryMac, isValidModelDir(fullCacheFolder, fm: fm) {
            return fullCacheFolder
        }
        #endif
        let current = modelsRoot.appendingPathComponent("current", isDirectory: true)
        if isValidModelDir(current, fm: fm) {
            return current.resolvingSymlinksInPath()
        }
        #if os(macOS)
        if isValidModelDir(legacyCacheFolder, fm: fm) {
            return legacyCacheFolder
        }
        #endif
        return nil
    }

    static func isValidModelDir(_ dir: URL, fm: FileManager = .default) -> Bool {
        let required = ["index.json", "vocab.json", "weights.bin"]
        return required.allSatisfy { name in
            let p = dir.appendingPathComponent(name).path
            guard fm.fileExists(atPath: p),
                  let size = (try? fm.attributesOfItem(atPath: p)[.size] as? NSNumber)?.int64Value,
                  size > 0 else { return false }
            return true
        }
    }

    private static func matchesManifestSizes(_ dir: URL, manifest: Manifest, fm: FileManager) -> Bool {
        for entry in manifest.files {
            guard entry.bytes > 0 else { return false }
            let p = dir.appendingPathComponent(entry.name)
            guard let size = (try? fm.attributesOfItem(atPath: p.path)[.size] as? NSNumber)?.int64Value,
                  size == entry.bytes else { return false }
        }
        return true
    }

    private static func matchesAllChecksums(_ dir: URL, manifest: Manifest) -> Bool {
        for entry in manifest.files {
            guard !entry.sha256.isEmpty else { return false }
            let p = dir.appendingPathComponent(entry.name)
            guard sha256Hex(of: p)?.lowercased() == entry.sha256.lowercased() else { return false }
        }
        return true
    }

    private var inFlightTask: Task<URL, Error>?

    /// Ensures the latest model from `manifest.json` is available locally.
    /// Concurrent callers share one in-flight install; failures fall back to any cached model.
    func ensureModel(onProgress: @escaping @Sendable (Progress) async -> Void) async throws -> URL {
        if let existing = inFlightTask {
            return try await existing.value
        }
        let task = Task<URL, Error> {
            try await self.performEnsureModel(onProgress: onProgress)
        }
        inFlightTask = task
        defer { inFlightTask = nil }
        return try await task.value
    }

    private static let lastManifestCheckKey = "record.model.lastManifestCheck"
    private static let lastManifestURLKey = "record.model.lastManifestURL"
    private static let maxTotalDownloadBytes: Int64 = 2_500_000_000 // 2.5 GB safety cap

    private func performEnsureModel(onProgress: @escaping @Sendable (Progress) async -> Void) async throws -> URL {
        #if os(macOS)
        if Self.isHighMemoryMac, Self.isValidModelDir(Self.fullCacheFolder, fm: FileManager.default) {
            return Self.fullCacheFolder
        }
        #endif
        let mURL = Self.manifestURL
        // Honor "one-time model download": if a valid cached model is already installed for this exact manifest URL
        // and we verified within 7 days, stay 100% offline with zero network calls on launch.
        if let cached = Self.existingLocalFolder() {
            let lastCheck = UserDefaults.standard.double(forKey: Self.lastManifestCheckKey)
            let lastURL = UserDefaults.standard.string(forKey: Self.lastManifestURLKey)
            if lastURL == mURL.absoluteString && lastCheck > 0 && Date().timeIntervalSince1970 - lastCheck < 7 * 86_400 {
                return cached
            }
        }
        guard mURL.scheme?.lowercased() == "https" else {
            if let cached = Self.existingLocalFolder() { return cached }
            throw NSError(domain: "ModelManager", code: 7, userInfo: [
                NSLocalizedDescriptionKey: "Model manifest URL must use HTTPS."
            ])
        }
        let manifest: Manifest
        do {
            var req = URLRequest(url: mURL)
            req.timeoutInterval = 12
            req.cachePolicy = .reloadIgnoringLocalCacheData
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
                if let cached = Self.existingLocalFolder() { return cached }
                throw NSError(domain: "ModelManager", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "Could not fetch model manifest from \(mURL.absoluteString)"
                ])
            }
            manifest = try JSONDecoder().decode(Manifest.self, from: data)
        } catch {
            if let cached = Self.existingLocalFolder() { return cached }
            throw error
        }

        let fm = FileManager.default
        // Strict manifest schema validation: no path traversal, reserved names, duplicates, non-positive sizes, or overflow/oversized totals.
        let cleanVer = manifest.version.trimmingCharacters(in: .whitespacesAndNewlines)
        let names = manifest.files.map(\.name)
        let uniqueNames = Set(names)
        var aggregateBytes: Int64 = 0
        var sizesValid = !manifest.files.isEmpty
        for entry in manifest.files {
            guard entry.bytes > 0, entry.bytes <= Self.maxTotalDownloadBytes else {
                sizesValid = false; break
            }
            let (sum, overflow) = aggregateBytes.addingReportingOverflow(entry.bytes)
            guard !overflow, sum <= Self.maxTotalDownloadBytes else {
                sizesValid = false; break
            }
            aggregateBytes = sum
        }
        guard !cleanVer.isEmpty, cleanVer != "current", cleanVer != ".", cleanVer != "..",
              !cleanVer.contains("/"), !cleanVer.contains(".."),
              sizesValid,
              uniqueNames.count == names.count,
              ["index.json", "vocab.json", "weights.bin"].allSatisfy({ uniqueNames.contains($0) }),
              manifest.files.allSatisfy({
                  !$0.name.isEmpty && $0.name != "." && $0.name != ".." && $0.name != "current"
                  && !$0.name.contains("/") && !$0.name.contains("..")
                  && $0.sha256.count == 64
              }) else {
            if let cached = Self.existingLocalFolder() { return cached }
            throw NSError(domain: "ModelManager", code: 6, userInfo: [
                NSLocalizedDescriptionKey: "Invalid model manifest entry."
            ])
        }
        let targetDir = Self.modelsRoot.appendingPathComponent(cleanVer, isDirectory: true)
        if Self.isValidModelDir(targetDir, fm: fm),
           Self.matchesManifestSizes(targetDir, manifest: manifest, fm: fm),
           Self.matchesAllChecksums(targetDir, manifest: manifest) {
            if linkCurrent(to: targetDir) {
                UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.lastManifestCheckKey)
                UserDefaults.standard.set(mURL.absoluteString, forKey: Self.lastManifestURLKey)
            }
            return targetDir
        }

        #if os(macOS)
        // Fast-path: reuse legacy ~/.cache/cohere-metal/nano only when ALL manifest sizes and checksums match.
        if Self.isValidModelDir(Self.legacyCacheFolder, fm: fm),
           Self.matchesManifestSizes(Self.legacyCacheFolder, manifest: manifest, fm: fm),
           Self.matchesAllChecksums(Self.legacyCacheFolder, manifest: manifest) {
            if linkCurrent(to: Self.legacyCacheFolder) {
                UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.lastManifestCheckKey)
                UserDefaults.standard.set(mURL.absoluteString, forKey: Self.lastManifestURLKey)
            }
            return Self.legacyCacheFolder
        }
        #endif

        try fm.createDirectory(at: Self.modelsRoot, withIntermediateDirectories: true)
        if let leftovers = try? fm.contentsOfDirectory(at: Self.modelsRoot, includingPropertiesForKeys: nil) {
            for item in leftovers where item.lastPathComponent.hasPrefix(".staging-") {
                try? fm.removeItem(at: item)
            }
        }
        let stagingDir = Self.modelsRoot.appendingPathComponent(".staging-\(manifest.version)-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)

        let totalBytes = max(1, manifest.files.reduce(Int64(0)) { $0 + max(0, $1.bytes) })
        var completedBytes: Int64 = 0

        do {
            for entry in manifest.files {
                try Task.checkCancellation()
                guard let fileURL = URL(string: entry.url, relativeTo: mURL)?.absoluteURL else {
                    throw NSError(domain: "ModelManager", code: 4, userInfo: [
                        NSLocalizedDescriptionKey: "Invalid manifest URL for \(entry.name)"
                    ])
                }
                let baseCompleted = completedBytes
                let expectedFileBytes = max(1, entry.bytes)
                await onProgress(Progress(
                    fraction: Double(baseCompleted) / Double(totalBytes),
                    label: "Downloading \(entry.name)…"
                ))
                let tmpFile = try await StreamingFileDownloader.download(from: fileURL) { written, expected in
                    let fileTotal = expected > 0 ? expected : expectedFileBytes
                    let overall = min(totalBytes, baseCompleted + written)
                    let frac = Double(overall) / Double(totalBytes)
                    let label: String
                    if fileTotal >= 1_048_576 {
                        let mbW = written / 1_048_576
                        let mbT = max(1, fileTotal / 1_048_576)
                        label = "Downloading \(entry.name) (\(mbW) / \(mbT) MB)…"
                    } else {
                        label = "Downloading \(entry.name)…"
                    }
                    await onProgress(Progress(fraction: frac, label: label))
                }
                guard !entry.sha256.isEmpty else {
                    try? fm.removeItem(at: tmpFile)
                    throw NSError(domain: "ModelManager", code: 3, userInfo: [
                        NSLocalizedDescriptionKey: "Missing SHA-256 checksum for \(entry.name)"
                    ])
                }
                await onProgress(Progress(
                    fraction: Double(min(totalBytes, baseCompleted + expectedFileBytes)) / Double(totalBytes),
                    label: "Verifying \(entry.name)…"
                ))
                let actual = Self.sha256Hex(of: tmpFile)
                guard actual?.lowercased() == entry.sha256.lowercased() else {
                    try? fm.removeItem(at: tmpFile)
                    throw NSError(domain: "ModelManager", code: 3, userInfo: [
                        NSLocalizedDescriptionKey: "Checksum mismatch for \(entry.name)"
                    ])
                }
                let dest = stagingDir.appendingPathComponent(entry.name)
                try? fm.removeItem(at: dest)
                try fm.moveItem(at: tmpFile, to: dest)
                completedBytes += max(0, entry.bytes)
            }

            guard Self.isValidModelDir(stagingDir, fm: fm) else {
                throw NSError(domain: "ModelManager", code: 5, userInfo: [
                    NSLocalizedDescriptionKey: "Downloaded model bundle is incomplete"
                ])
            }
            try? fm.removeItem(at: targetDir)
            try fm.moveItem(at: stagingDir, to: targetDir)
            if linkCurrent(to: targetDir) {
                UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.lastManifestCheckKey)
                UserDefaults.standard.set(mURL.absoluteString, forKey: Self.lastManifestURLKey)
            }
            return targetDir
        } catch {
            try? fm.removeItem(at: stagingDir)
            if let cached = Self.existingLocalFolder() { return cached }
            throw error
        }
    }

    @discardableResult
    private func linkCurrent(to dir: URL) -> Bool {
        let fm = FileManager.default
        try? fm.createDirectory(at: Self.modelsRoot, withIntermediateDirectories: true)
        var root = Self.modelsRoot
        var rv = URLResourceValues()
        rv.isExcludedFromBackup = true
        try? root.setResourceValues(rv)
        let link = Self.modelsRoot.appendingPathComponent("current")
        let previousTargetName = link.resolvingSymlinksInPath().lastPathComponent
        try? fm.removeItem(at: link)
        var linked = false
        do {
            try fm.createSymbolicLink(at: link, withDestinationURL: dir)
            linked = true
        } catch {
            linked = false
        }
        // Prune older model versions while preserving the immediately previous version in case an active transcriber still uses it.
        if linked, let items = try? fm.contentsOfDirectory(at: Self.modelsRoot, includingPropertiesForKeys: nil) {
            let keep: Set<String> = ["current", dir.lastPathComponent, previousTargetName]
            for item in items where !keep.contains(item.lastPathComponent) && !item.lastPathComponent.hasPrefix(".staging-") {
                try? fm.removeItem(at: item)
            }
        }
        return linked
    }

    nonisolated static func sha256Hex(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        var readFailed = false
        while autoreleasepool(invoking: {
            do {
                guard let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty else {
                    return false
                }
                hasher.update(data: chunk)
                return true
            } catch {
                readFailed = true
                return false
            }
        }) {}
        guard !readFailed else { return nil }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// URLSessionDownloadDelegate wrapper that streams real byte-level progress (throttled to ~200 ms)
/// with a generous 10-minute resource timeout for large model bundles over Wi-Fi/cellular.
private final class StreamingFileDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let onBytes: @Sendable (Int64, Int64) async -> Void
    private let lock = NSLock()
    private var continuation: CheckedContinuation<URL, Error>?
    private var lastReport = Date.distantPast
    private var session: URLSession?
    private var task: URLSessionDownloadTask?
    private var isFinished = false
    private var isCancelled = false

    private init(onBytes: @escaping @Sendable (Int64, Int64) async -> Void) {
        self.onBytes = onBytes
    }

    static func download(from url: URL, onBytes: @escaping @Sendable (Int64, Int64) async -> Void) async throws -> URL {
        let dl = StreamingFileDownloader(onBytes: onBytes)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                let cfg = URLSessionConfiguration.default
                cfg.timeoutIntervalForRequest = 60
                cfg.timeoutIntervalForResource = 1800
                cfg.waitsForConnectivity = true
                let s = URLSession(configuration: cfg, delegate: dl, delegateQueue: nil)
                let t = s.downloadTask(with: url)
                dl.lock.lock()
                if dl.isCancelled {
                    dl.isFinished = true
                    dl.lock.unlock()
                    s.invalidateAndCancel()
                    cont.resume(throwing: CancellationError())
                    return
                }
                dl.continuation = cont
                dl.session = s
                dl.task = t
                dl.lock.unlock()
                t.resume()
            }
        } onCancel: {
            dl.cancel()
        }
    }

    private func cancel() {
        lock.lock()
        isCancelled = true
        let t = task
        task = nil
        lock.unlock()
        t?.cancel()
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let now = Date()
        lock.lock()
        let shouldReport = !isFinished && now.timeIntervalSince(lastReport) >= 0.25
        if shouldReport { lastReport = now }
        lock.unlock()
        guard shouldReport else { return }
        let cb = onBytes
        Task { await cb(totalBytesWritten, totalBytesExpectedToWrite) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 200
        guard status == 200 else {
            finish(.failure(NSError(domain: "ModelManager", code: status, userInfo: [
                NSLocalizedDescriptionKey: "Download failed with HTTP \(status)"
            ])))
            return
        }
        let persisted = FileManager.default.temporaryDirectory
            .appendingPathComponent("record-dl-\(UUID().uuidString).tmp")
        do {
            try? FileManager.default.removeItem(at: persisted)
            try FileManager.default.moveItem(at: location, to: persisted)
            finish(.success(persisted))
        } catch {
            finish(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            finish(.failure(error))
        }
    }

    private func finish(_ result: Result<URL, Error>) {
        lock.lock()
        isFinished = true
        let cont = continuation
        continuation = nil
        let s = session
        session = nil
        lock.unlock()
        guard let cont else { return }
        s?.finishTasksAndInvalidate()
        cont.resume(with: result)
    }
}
