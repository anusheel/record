import Foundation
import SQLite3
#if APP_STORE_SANDBOX
import EventKit
#endif
#if canImport(FoundationModels)
import FoundationModels
#endif

/// 100% on-device live call insights backed by macOS SQLite3 (Mail, Notes, Calendar, Transcripts)
/// + Apple FoundationModels (zero external GPU, zero Python).
actor LocalInsightsEngine {
    struct ContextItem: Codable, Sendable, Equatable {
        let ref: String
        let source: String          // "Mail" | "Notes" | "Calendar" | "Transcript"
        let title: String
        let senderName: String?
        let dateLabel: String
        let shortDate: String
        let searchText: String      // lowercased searchable text
        let compactLine: String     // compact line for LLM prompt
        let fullText: String        // clean detail text for left side-panel
        var startDate: Date? = nil
        var isRecurring: Bool? = nil
    }

    struct SharedPacket: Codable, Sendable {
        let updatedAt: Date
        let items: [ContextItem]
    }

    private static let fourWeeksSec: Double = 28 * 86_400
    private static let appleEpochOffset: Double = 978_307_200
    private static let noiseSenders = [
        "noreply", "no-reply", "donotreply", "mailer-daemon", "notifications@",
        "newsletter", "marketing@", "updates@", "digest@", "billing@", "receipts@",
        "calendar-notification", "automated@", "bounce@", "linkedin.com", "github.com",
        "stripe.com", "substack.com", "medium.com", "facebookmail.com", "x.com",
    ]
    /// Builds the local index off the main thread, respecting per-source user toggles, and syncs it into the unified `InsightsEngine`.
    func prepareIndex(excludingSessionDir: URL? = nil) async {
        let engine = InsightsEngine.shared
        let gen = await engine.beginGeneration()

        #if APP_STORE_SANDBOX
        let mail: [ContextItem] = []
        let notes: [ContextItem] = []
        #else
        let mail = (!AppSettings.isSandboxed && AppSettings.useMailInsights) ? Self.loadMail() : []
        let notes = (!AppSettings.isSandboxed && AppSettings.useNotesInsights) ? Self.loadNotes() : []
        #endif
        let cal = AppSettings.useCalendarInsights ? Self.loadCalendar() : []
        let transcripts = AppSettings.usePastRecordingsInsights ? Self.loadTranscripts(excluding: excludingSessionDir) : []

        let mailRecs = mail.map { Self.toInsightRecord($0, source: .mail) }
        let noteRecs = notes.map { Self.toInsightRecord($0, source: .notes) }
        let calRecs = cal.map { Self.toInsightRecord($0, source: .calendar) }
        let transcriptPassages = transcripts.flatMap { item -> [InsightRecord] in
            InsightsEngine.chunkTranscript(
                idPrefix: item.ref,
                title: item.title,
                date: item.startDate,
                dateLabel: item.dateLabel,
                rawMarkdown: item.fullText
            )
        }
        let committed = await engine.replaceAllSources(
            generation: gen,
            mail: mailRecs,
            notes: noteRecs,
            calendar: calRecs,
            transcripts: transcriptPassages
        )
        guard committed else { return }
        await engine.prewarmModel()

        // Only export compact Mail/Notes/Calendar packet + matching Float16 vectors to private iCloud Drive if explicitly opted in.
        // Snapshot candidate vectors BEFORE entering syncQueue, then re-verify per-source consent synchronously inside syncQueue
        // so zero unconsented sources or local transcripts can ever race into iCloud.
        if AppSettings.syncInsightsToiCloud {
            let candidateHashes = Set((mail + notes + cal).map { InsightsEngine.contentHash64(title: $0.title, passageText: $0.fullText) })
            let vectorPool = await engine.snapshotVectors(for: candidateHashes)
            Self.exportSharedPacket(mail: mail, notes: notes, calendar: cal, vectorPool: vectorPool)
        } else if UserDefaults.standard.bool(forKey: Self.pendingScrubKey)
            || !(UserDefaults.standard.stringArray(forKey: Self.privateInsightsRootsKey) ?? []).isEmpty
            || FileManager.default.fileExists(atPath: AppSettings.recordingsFolder.appendingPathComponent(".context", isDirectory: true).path) {
            Self.revokeSharedPacket()
        }
    }

    private static func toInsightRecord(_ item: ContextItem, source: InsightSource) -> InsightRecord {
        let contentID = InsightsEngine.opaqueID(for: "\(source.rawValue)|\(item.title)|\(item.senderName ?? "")|\(item.dateLabel)")
        return InsightRecord(
            stableID: "\(source.rawValue):\(contentID)",
            source: source,
            title: item.title,
            senderName: item.senderName,
            attendees: item.senderName.map { [$0] } ?? [],
            startDate: item.startDate,
            dateLabel: item.dateLabel,
            passageText: item.fullText,
            fullText: item.fullText,
            isRecurring: item.isRecurring ?? false
        )
    }

    private static let pendingScrubKey = "record.insights.pendingScrub"
    private static let privateInsightsRootsKey = "record.insights.privateRootsV2"
    private static let excludedAliasesKey = "record.insights.excludedAliases"
    private static let legacyPrivateInsightsRootsKey = "record.insights.privateRoots"
    private static let legacyPrivateInsightsBookmarksKey = "record.insights.privateRootBookmarks"
    private static let syncQueue = DispatchQueue(label: "ai.imagine.record.insights.sync")
    private nonisolated(unsafe) static var scrubGeneration: UInt64 = 0

    private struct StoredPrivateRoot: Codable, Sendable {
        let identityKey: String
        var path: String
        var bookmark: Data?
        var historicalPaths: [String]

        init(identityKey: String, path: String, bookmark: Data?, historicalPaths: [String] = []) {
            self.identityKey = identityKey
            self.path = path
            self.bookmark = bookmark
            self.historicalPaths = Array(Set(historicalPaths + [path]))
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            identityKey = try c.decode(String.self, forKey: .identityKey)
            path = try c.decode(String.self, forKey: .path)
            bookmark = try c.decodeIfPresent(Data.self, forKey: .bookmark)
            let saved = (try? c.decodeIfPresent([String].self, forKey: .historicalPaths)) ?? []
            historicalPaths = Array(Set(saved + [path]))
        }
    }

    private struct ScrubRootTarget: Sendable {
        let identityKey: String?
        let fallbackURL: URL
        let bookmark: Data?
        let required: Bool
    }

    private nonisolated static func verifiedDirectoryIdentityKey(for url: URL) -> String? {
        let path = url.standardizedFileURL.path
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        return "dev:\(st.st_dev):ino:\(st.st_ino)"
    }

    private nonisolated static func directoryIdentityKey(for url: URL) -> String {
        verifiedDirectoryIdentityKey(for: url) ?? "unresolved:\(url.standardizedFileURL.path)"
    }

    private nonisolated static func loadStoredPrivateRootsLocked() -> [StoredPrivateRoot] {
        if let data = UserDefaults.standard.data(forKey: privateInsightsRootsKey),
           let decoded = try? JSONDecoder().decode([StoredPrivateRoot].self, from: data) {
            // Retry resolving any previously unresolved entries and promote them ONLY when a verified dev:ino identity is obtained.
            var promoted = false
            var result: [StoredPrivateRoot] = []
            var indexByKey: [String: Int] = [:]
            for var entry in decoded {
                let wasPromoted: Bool
                if (entry.identityKey.hasPrefix("legacy-unresolved:") || entry.identityKey.hasPrefix("unresolved:")),
                   let bm = entry.bookmark {
                    var isStale = false
                    if let resolved = (try? URL(resolvingBookmarkData: bm, options: .withSecurityScope, relativeTo: nil, bookmarkDataIsStale: &isStale))
                        ?? (try? URL(resolvingBookmarkData: bm, options: [], relativeTo: nil, bookmarkDataIsStale: &isStale)) {
                        let didStart = resolved.startAccessingSecurityScopedResource()
                        let std = resolved.standardizedFileURL
                        let verifiedId = verifiedDirectoryIdentityKey(for: std)
                        let freshBM = isStale ? (makeBookmarkData(for: std) ?? bm) : bm
                        if didStart { resolved.stopAccessingSecurityScopedResource() }
                        if let newId = verifiedId {
                            let allPaths = Array(Set(entry.historicalPaths + [entry.path, std.path]))
                            entry = StoredPrivateRoot(identityKey: newId, path: std.path, bookmark: freshBM, historicalPaths: allPaths)
                            promoted = true
                            wasPromoted = true
                        } else {
                            wasPromoted = false
                        }
                    } else {
                        wasPromoted = false
                    }
                } else {
                    wasPromoted = false
                }
                if let existingIdx = indexByKey[entry.identityKey] {
                    // Merge duplicates: preserve all historical path aliases and prefer a validated/non-nil bookmark.
                    var existing = result[existingIdx]
                    existing.historicalPaths = Array(Set(existing.historicalPaths + entry.historicalPaths + [existing.path, entry.path]))
                    if wasPromoted || existing.bookmark == nil {
                        existing.path = entry.path
                        if let bm = entry.bookmark { existing.bookmark = bm }
                    }
                    result[existingIdx] = existing
                    promoted = true
                } else {
                    indexByKey[entry.identityKey] = result.count
                    result.append(entry)
                }
            }
            if promoted {
                saveStoredPrivateRootsLocked(result)
            }
            return result
        }
        // Migrate any legacy path/bookmark entries once: resolve bookmarks before deriving identity,
        // keep unverified entries unresolved, merge duplicates, and persist V2 state before returning.
        let legacyPaths = UserDefaults.standard.stringArray(forKey: legacyPrivateInsightsRootsKey) ?? []
        let legacyBookmarks = (UserDefaults.standard.dictionary(forKey: legacyPrivateInsightsBookmarksKey) as? [String: Data]) ?? [:]
        guard !legacyPaths.isEmpty else { return [] }
        var migrated: [StoredPrivateRoot] = []
        var indexByKey: [String: Int] = [:]
        for p in legacyPaths where !p.isEmpty {
            let u = URL(fileURLWithPath: p, isDirectory: true).standardizedFileURL
            let candidate: StoredPrivateRoot
            if let bm = legacyBookmarks[u.path] {
                var isStale = false
                if let resolved = (try? URL(resolvingBookmarkData: bm, options: .withSecurityScope, relativeTo: nil, bookmarkDataIsStale: &isStale))
                    ?? (try? URL(resolvingBookmarkData: bm, options: [], relativeTo: nil, bookmarkDataIsStale: &isStale)) {
                    let didStart = resolved.startAccessingSecurityScopedResource()
                    let std = resolved.standardizedFileURL
                    let verifiedId = verifiedDirectoryIdentityKey(for: std)
                    let freshBM = isStale ? (makeBookmarkData(for: std) ?? bm) : bm
                    if didStart { resolved.stopAccessingSecurityScopedResource() }
                    if let id = verifiedId {
                        candidate = StoredPrivateRoot(identityKey: id, path: std.path, bookmark: freshBM, historicalPaths: [u.path, std.path])
                    } else {
                        candidate = StoredPrivateRoot(identityKey: "legacy-unresolved:\(u.path)", path: u.path, bookmark: bm, historicalPaths: [u.path])
                    }
                } else {
                    candidate = StoredPrivateRoot(identityKey: "legacy-unresolved:\(u.path)", path: u.path, bookmark: bm, historicalPaths: [u.path])
                }
            } else {
                // Bookmarkless legacy path cannot prove which directory originally occupied this path.
                candidate = StoredPrivateRoot(identityKey: "legacy-unresolved:\(u.path)", path: u.path, bookmark: nil, historicalPaths: [u.path])
            }
            if let idx = indexByKey[candidate.identityKey] {
                var existing = migrated[idx]
                existing.historicalPaths = Array(Set(existing.historicalPaths + candidate.historicalPaths + [existing.path, candidate.path]))
                if existing.bookmark == nil, let bm = candidate.bookmark {
                    existing.bookmark = bm
                    existing.path = candidate.path
                }
                migrated[idx] = existing
            } else {
                indexByKey[candidate.identityKey] = migrated.count
                migrated.append(candidate)
            }
        }
        saveStoredPrivateRootsLocked(migrated)
        UserDefaults.standard.removeObject(forKey: legacyPrivateInsightsRootsKey)
        UserDefaults.standard.removeObject(forKey: legacyPrivateInsightsBookmarksKey)
        return migrated
    }

    private nonisolated static func saveStoredPrivateRootsLocked(_ items: [StoredPrivateRoot]) {
        if let data = try? JSONEncoder().encode(items) {
            UserDefaults.standard.set(data, forKey: privateInsightsRootsKey)
        }
    }

    private nonisolated static func makeBookmarkData(for url: URL) -> Data? {
        (try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil))
            ?? (try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil))
    }

    nonisolated static func recordPrivateInsightsRoot(_ root: URL) {
        syncQueue.sync {
            recordPrivateInsightsRootLocked(root)
        }
    }

    /// Serializes session `insights.json` persistence with revocation and root registration so an in-flight write
    /// cannot republish private Mail/Notes/Calendar cards after `revokeSharedPacket()` has run.
    nonisolated static func persistSessionInsights(_ updated: [CallInsight], to insightsURL: URL, root: URL) {
        syncQueue.sync {
            let persistable: [CallInsight] = AppSettings.syncInsightsToiCloud
                ? updated
                : updated.filter { $0.source.caseInsensitiveCompare("transcript") == .orderedSame }
            if !persistable.isEmpty {
                if AppSettings.syncInsightsToiCloud,
                   persistable.contains(where: { $0.source.caseInsensitiveCompare("transcript") != .orderedSame }) {
                    recordPrivateInsightsRootLocked(root)
                }
                if let data = try? JSONEncoder().encode(persistable) {
                    try? data.write(to: insightsURL, options: .atomic)
                }
            } else if FileManager.default.fileExists(atPath: insightsURL.path) {
                try? Data("[]".utf8).write(to: insightsURL, options: .atomic)
            }
        }
    }

    private nonisolated static func recordPrivateInsightsRootLocked(_ root: URL) {
        scrubGeneration &+= 1
        let standardized = root.standardizedFileURL
        let path = standardized.path
        let idKey = directoryIdentityKey(for: standardized)
        var stored = loadStoredPrivateRootsLocked()
        let freshBookmark = makeBookmarkData(for: standardized)
        if let idx = stored.firstIndex(where: { $0.identityKey == idKey }) {
            stored[idx].historicalPaths = Array(Set(stored[idx].historicalPaths + [stored[idx].path, path]))
            stored[idx].path = path
            if let bm = freshBookmark { stored[idx].bookmark = bm }
        } else {
            stored.append(StoredPrivateRoot(identityKey: idKey, path: path, bookmark: freshBookmark, historicalPaths: [path]))
        }
        saveStoredPrivateRootsLocked(stored)
    }

    private nonisolated static func isPathExcluded(_ path: String, excludedPaths: Set<String>) -> Bool {
        let candidate = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.path
        for ex in excludedPaths {
            if candidate == ex { return true }
            let prefix = ex.hasSuffix("/") ? ex : ex + "/"
            if candidate.hasPrefix(prefix) { return true }
        }
        return false
    }

    private nonisolated static func collectScrubTargetsLocked() -> (targets: [ScrubRootTarget], excludedPaths: Set<String>, verifiedIdentities: Set<String>) {
        let fm = FileManager.default
        var targets: [ScrubRootTarget] = []
        var seenIdentities: Set<String> = []
        var verifiedIdentities: Set<String> = []
        var historicalPaths: Set<String> = Set(
            (UserDefaults.standard.stringArray(forKey: excludedAliasesKey) ?? [])
                .filter { !$0.isEmpty }
                .map { URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL.path }
        )
        var seenUnkeyedPaths: Set<String> = []

        // 1. All historical roots that ever received private insights (tracked by directory identity + bookmark).
        for entry in loadStoredPrivateRootsLocked() {
            historicalPaths.insert(URL(fileURLWithPath: entry.path, isDirectory: true).standardizedFileURL.path)
            for alias in entry.historicalPaths where !alias.isEmpty {
                historicalPaths.insert(URL(fileURLWithPath: alias, isDirectory: true).standardizedFileURL.path)
            }
            if entry.identityKey.hasPrefix("dev:") {
                verifiedIdentities.insert(entry.identityKey)
            }
            if seenIdentities.insert(entry.identityKey).inserted {
                targets.append(ScrubRootTarget(
                    identityKey: entry.identityKey,
                    fallbackURL: URL(fileURLWithPath: entry.path, isDirectory: true).standardizedFileURL,
                    bookmark: entry.bookmark,
                    required: true
                ))
            }
        }

        // 2. Current iCloud container, Mobile Documents fallback, and active recordings folder.
        // Capture observed directory identity at collection time and exclude paths that equal or lie beneath
        // a historical root's path so an unrelated replacement directory cannot re-enter the scrub.
        var cloudAvailable = false
        var containerRecordings: URL?
        if let container = fm.url(forUbiquityContainerIdentifier: "iCloud.iCloud.ai.imagine.record") {
            let r = container.appendingPathComponent("Documents/Recordings", isDirectory: true).standardizedFileURL
            containerRecordings = r
            if reachability(of: r) == .present { cloudAvailable = true }
            let verifiedId = verifiedDirectoryIdentityKey(for: r)
            let idKey = verifiedId ?? "unresolved:\(r.path)"
            if !seenIdentities.contains(idKey), !isPathExcluded(r.path, excludedPaths: historicalPaths), seenUnkeyedPaths.insert(r.path).inserted {
                targets.append(ScrubRootTarget(identityKey: verifiedId, fallbackURL: r, bookmark: nil, required: false))
            }
        }
        let fallback = fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/iCloud~iCloud~ai~imagine~record/Documents/Recordings", isDirectory: true)
            .standardizedFileURL
        if reachability(of: fallback) == .present { cloudAvailable = true }
        let fallbackVerifiedId = verifiedDirectoryIdentityKey(for: fallback)
        let fallbackId = fallbackVerifiedId ?? "unresolved:\(fallback.path)"
        if !seenIdentities.contains(fallbackId), !isPathExcluded(fallback.path, excludedPaths: historicalPaths), seenUnkeyedPaths.insert(fallback.path).inserted {
            targets.append(ScrubRootTarget(
                identityKey: fallbackVerifiedId,
                fallbackURL: fallback,
                bookmark: nil,
                required: (!cloudAvailable && fm.ubiquityIdentityToken != nil && containerRecordings == nil)
            ))
        }
        if !cloudAvailable && fm.ubiquityIdentityToken != nil, let cr = containerRecordings, !isPathExcluded(cr.path, excludedPaths: historicalPaths) {
            if let idx = targets.firstIndex(where: { $0.bookmark == nil && $0.fallbackURL.path == cr.path }) {
                targets[idx] = ScrubRootTarget(identityKey: targets[idx].identityKey, fallbackURL: cr, bookmark: nil, required: true)
            } else {
                targets.append(ScrubRootTarget(identityKey: verifiedDirectoryIdentityKey(for: cr), fallbackURL: cr, bookmark: nil, required: true))
            }
        }
        let activeFolder = AppSettings.recordingsFolder.standardizedFileURL
        let activeVerifiedId = verifiedDirectoryIdentityKey(for: activeFolder)
        let activeId = activeVerifiedId ?? "unresolved:\(activeFolder.path)"
        if !seenIdentities.contains(activeId), !isPathExcluded(activeFolder.path, excludedPaths: historicalPaths), seenUnkeyedPaths.insert(activeFolder.path).inserted {
            targets.append(ScrubRootTarget(identityKey: activeVerifiedId, fallbackURL: activeFolder, bookmark: nil, required: false))
        }
        return (targets, historicalPaths, verifiedIdentities)
    }

    /// Resolves a scrub target and validates that the resolved directory matches its stored directory identity.
    /// Returns `nil` if a bookmarked root fails to resolve or resolves to an unverified/mismatched directory identity (caller must retain pendingScrubKey).
    private nonisolated static func resolveRootTarget(_ target: ScrubRootTarget, refreshBookmarkIfStale: Bool) -> (url: URL, stopAccess: () -> Void)? {
        let matchesIdentity: (URL) -> Bool = { url in
            guard let expected = target.identityKey, expected.hasPrefix("dev:") else { return false }
            return verifiedDirectoryIdentityKey(for: url) == expected
        }
        if let data = target.bookmark {
            var isStale = false
            if let resolved = try? URL(resolvingBookmarkData: data, options: .withSecurityScope, relativeTo: nil, bookmarkDataIsStale: &isStale) {
                let didStart = resolved.startAccessingSecurityScopedResource()
                let stop: () -> Void = { if didStart { resolved.stopAccessingSecurityScopedResource() } }
                guard matchesIdentity(resolved) else {
                    stop()
                    return nil
                }
                if isStale, refreshBookmarkIfStale, let idKey = target.identityKey,
                   let refreshed = makeBookmarkData(for: resolved.standardizedFileURL) {
                    syncQueue.sync {
                        var stored = loadStoredPrivateRootsLocked()
                        if let idx = stored.firstIndex(where: { $0.identityKey == idKey }) {
                            let newPath = resolved.standardizedFileURL.path
                            stored[idx].historicalPaths = Array(Set(stored[idx].historicalPaths + [stored[idx].path, newPath]))
                            stored[idx].path = newPath
                            stored[idx].bookmark = refreshed
                            saveStoredPrivateRootsLocked(stored)
                        }
                    }
                }
                return (resolved, stop)
            }
            if let resolved = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &isStale) {
                guard matchesIdentity(resolved) else { return nil }
                if isStale, refreshBookmarkIfStale, let idKey = target.identityKey,
                   let refreshed = makeBookmarkData(for: resolved.standardizedFileURL) {
                    syncQueue.sync {
                        var stored = loadStoredPrivateRootsLocked()
                        if let idx = stored.firstIndex(where: { $0.identityKey == idKey }) {
                            let newPath = resolved.standardizedFileURL.path
                            stored[idx].historicalPaths = Array(Set(stored[idx].historicalPaths + [stored[idx].path, newPath]))
                            stored[idx].path = newPath
                            stored[idx].bookmark = refreshed
                            saveStoredPrivateRootsLocked(stored)
                        }
                    }
                }
                return (resolved, {})
            }
            // Bookmark failed to resolve: never blindly fall back to the old path (which may now point to a different directory).
            return nil
        }
        guard matchesIdentity(target.fallbackURL) else { return nil }
        return (target.fallbackURL, {})
    }

    private nonisolated static func clearPendingScrubLocked(expectedGeneration: UInt64) {
        guard !AppSettings.syncInsightsToiCloud && scrubGeneration == expectedGeneration else { return }
        // Preserve historical path aliases independently of pending scrub state so a replacement directory
        // at a previously moved root's path cannot re-enter later unkeyed scrubs.
        var aliases = Set(UserDefaults.standard.stringArray(forKey: excludedAliasesKey) ?? [])
        for entry in loadStoredPrivateRootsLocked() {
            aliases.insert(URL(fileURLWithPath: entry.path, isDirectory: true).standardizedFileURL.path)
            for p in entry.historicalPaths where !p.isEmpty {
                aliases.insert(URL(fileURLWithPath: p, isDirectory: true).standardizedFileURL.path)
            }
        }
        if !aliases.isEmpty {
            UserDefaults.standard.set(Array(aliases), forKey: excludedAliasesKey)
        }
        UserDefaults.standard.set(false, forKey: pendingScrubKey)
        UserDefaults.standard.removeObject(forKey: privateInsightsRootsKey)
        UserDefaults.standard.removeObject(forKey: legacyPrivateInsightsRootsKey)
        UserDefaults.standard.removeObject(forKey: legacyPrivateInsightsBookmarksKey)
    }

    /// Opens a directory descriptor without following symlinks and verifies its `dev:ino` identity via `fstat`.
    private nonisolated static func openVerifiedDirFD(at url: URL, expectedIdentity: String) -> Int32 {
        guard expectedIdentity.hasPrefix("dev:") else { return -1 }
        let fd = open(url.standardizedFileURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { return -1 }
        var st = stat()
        guard fstat(fd, &st) == 0, "dev:\(st.st_dev):ino:\(st.st_ino)" == expectedIdentity else {
            close(fd)
            return -1
        }
        return fd
    }

    /// Walks relative path components under an open verified root FD using `openat(..., O_NOFOLLOW)` so renames cannot redirect writes.
    private nonisolated static func openRelativeDirFD(under rootFD: Int32, relativeComponents: [String]) -> Int32 {
        var curFD = dup(rootFD)
        guard curFD >= 0 else { return -1 }
        for comp in relativeComponents where !comp.isEmpty && comp != "." {
            guard comp != ".." else {
                close(curFD)
                return -1
            }
            let nextFD = openat(curFD, comp, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            close(curFD)
            guard nextFD >= 0 else { return -1 }
            curFD = nextFD
        }
        return curFD
    }

    /// Unlinks a file inside a subdirectory anchored to an open root FD (`1` = removed or ENOENT, `0` = error).
    private nonisolated static func unlinkInSubdir(rootFD: Int32, subdir: String, filename: String) -> Int {
        let subFD = openat(rootFD, subdir, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        if subFD < 0 {
            return errno == ENOENT ? 1 : 0
        }
        defer { close(subFD) }
        if unlinkat(subFD, filename, 0) == 0 || errno == ENOENT {
            return 1
        }
        return 0
    }

    /// Reads a regular file anchored to an open directory FD without following symlinks.
    private nonisolated static func readFileAnchored(in dirFD: Int32, filename: String) -> Data? {
        let fd = openat(dirFD, filename, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 65_536)
        while true {
            let n = read(fd, &buf, buf.count)
            if n > 0 {
                data.append(contentsOf: buf[0..<n])
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                return nil
            }
        }
        return data
    }

    /// Atomically replaces a file anchored to an open directory FD using `openat` + `renameat`.
    private nonisolated static func atomicReplaceFileAnchored(in dirFD: Int32, filename: String, data: Data) -> Bool {
        let tmpName = ".\(filename).tmp.\(UUID().uuidString.prefix(8))"
        let fd = openat(dirFD, tmpName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return false }
        let wroteAll = data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var offset = 0
            while offset < raw.count {
                let n = write(fd, base.advanced(by: offset), raw.count - offset)
                if n > 0 {
                    offset += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
        let closedOK = (close(fd) == 0)
        guard wroteAll && closedOK else {
            _ = unlinkat(dirFD, tmpName, 0)
            return false
        }
        if renameat(dirFD, tmpName, dirFD, filename) != 0 {
            _ = unlinkat(dirFD, tmpName, 0)
            return false
        }
        return true
    }

    /// Serializes consent changes (`syncInsightsToiCloud`) and revocation on `syncQueue` so enabling sync
    /// can never race an in-flight scrub deletion or rewrite.
    nonisolated static func setSyncInsightsConsent(_ enabled: Bool, key: String) {
        let revokeSnapshot: (gen: UInt64, targets: [ScrubRootTarget], excludedPaths: Set<String>, verifiedIdentities: Set<String>)? = syncQueue.sync {
            scrubGeneration &+= 1
            UserDefaults.standard.set(enabled, forKey: key)
            guard !enabled else { return nil }
            let gen = scrubGeneration
            UserDefaults.standard.set(true, forKey: pendingScrubKey)
            let collected = collectScrubTargetsLocked()
            for target in collected.targets {
                guard let expectedId = target.identityKey,
                      let access = resolveRootTarget(target, refreshBookmarkIfStale: false) else { continue }
                defer { access.stopAccess() }
                let rootFD = openVerifiedDirFD(at: access.url, expectedIdentity: expectedId)
                guard rootFD >= 0 else { continue }
                defer { close(rootFD) }
                _ = unlinkInSubdir(rootFD: rootFD, subdir: ".context", filename: "insights_context.json")
                _ = unlinkInSubdir(rootFD: rootFD, subdir: ".context", filename: "insights_vectors.bin")
            }
            return (gen, collected.targets, collected.excludedPaths, collected.verifiedIdentities)
        }
        if let snapshot = revokeSnapshot {
            Task.detached(priority: .utility) {
                let allClean = await Self.performInsightsScrub(
                    targets: snapshot.targets,
                    excludedPaths: snapshot.excludedPaths,
                    verifiedIdentities: snapshot.verifiedIdentities,
                    expectedGeneration: snapshot.gen
                )
                if allClean {
                    Self.syncQueue.sync {
                        Self.clearPendingScrubLocked(expectedGeneration: snapshot.gen)
                    }
                }
            }
        }
    }

    nonisolated static func revokeSharedPacket() {
        let snapshot: (gen: UInt64, targets: [ScrubRootTarget], excludedPaths: Set<String>, verifiedIdentities: Set<String>)? = syncQueue.sync {
            guard !AppSettings.syncInsightsToiCloud else { return nil }
            scrubGeneration &+= 1
            let gen = scrubGeneration
            UserDefaults.standard.set(true, forKey: pendingScrubKey)
            let collected = collectScrubTargetsLocked()
            for target in collected.targets {
                guard let expectedId = target.identityKey,
                      let access = resolveRootTarget(target, refreshBookmarkIfStale: false) else { continue }
                defer { access.stopAccess() }
                let rootFD = openVerifiedDirFD(at: access.url, expectedIdentity: expectedId)
                guard rootFD >= 0 else { continue }
                defer { close(rootFD) }
                _ = unlinkInSubdir(rootFD: rootFD, subdir: ".context", filename: "insights_context.json")
                _ = unlinkInSubdir(rootFD: rootFD, subdir: ".context", filename: "insights_vectors.bin")
            }
            return (gen, collected.targets, collected.excludedPaths, collected.verifiedIdentities)
        }
        guard let snapshot else { return }
        // Scrub any previously persisted private Mail/Notes/Calendar cards across all roots;
        // keep pendingScrubKey set if any evicted file times out, fails to write, any root is unavailable,
        // or a newer registration/revocation generation superseded this pass.
        Task.detached(priority: .utility) {
            let allClean = await Self.performInsightsScrub(
                targets: snapshot.targets,
                excludedPaths: snapshot.excludedPaths,
                verifiedIdentities: snapshot.verifiedIdentities,
                expectedGeneration: snapshot.gen
            )
            if allClean {
                Self.syncQueue.sync {
                    Self.clearPendingScrubLocked(expectedGeneration: snapshot.gen)
                }
            }
        }
    }

    nonisolated static func retryPendingScrubIfNeeded() async {
        let snapshot: (gen: UInt64, targets: [ScrubRootTarget], excludedPaths: Set<String>, verifiedIdentities: Set<String>)? = syncQueue.sync {
            guard !AppSettings.syncInsightsToiCloud,
                  UserDefaults.standard.bool(forKey: pendingScrubKey) else { return nil }
            let collected = collectScrubTargetsLocked()
            return (scrubGeneration, collected.targets, collected.excludedPaths, collected.verifiedIdentities)
        }
        guard let snapshot else { return }
        let allClean = await performInsightsScrub(
            targets: snapshot.targets,
            excludedPaths: snapshot.excludedPaths,
            verifiedIdentities: snapshot.verifiedIdentities,
            expectedGeneration: snapshot.gen
        )
        if allClean {
            syncQueue.sync {
                clearPendingScrubLocked(expectedGeneration: snapshot.gen)
            }
        }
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

    private nonisolated static func performInsightsScrub(
        targets: [ScrubRootTarget],
        excludedPaths: Set<String>,
        verifiedIdentities: Set<String>,
        expectedGeneration: UInt64
    ) async -> Bool {
        let fm = FileManager.default
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()
        var allClean = true
        // Collect all currently resolved target paths so parent enumeration never descends into a nested/relocated sibling target.
        var allTargetPaths = excludedPaths
        for t in targets {
            allTargetPaths.insert(t.fallbackURL.standardizedFileURL.path)
            if let acc = resolveRootTarget(t, refreshBookmarkIfStale: false) {
                allTargetPaths.insert(acc.url.standardizedFileURL.path)
                acc.stopAccess()
            }
        }
        for target in targets {
            let stillActive: Bool = syncQueue.sync {
                !AppSettings.syncInsightsToiCloud && Self.scrubGeneration == expectedGeneration
            }
            guard stillActive else { return false }
            guard let expectedRootIdentity = target.identityKey, expectedRootIdentity.hasPrefix("dev:") else {
                if target.required { allClean = false }
                continue
            }
            guard let access = resolveRootTarget(target, refreshBookmarkIfStale: true) else {
                if target.required {
                    allClean = false
                }
                continue
            }
            defer { access.stopAccess() }
            let root = access.url
            switch reachability(of: root) {
            case .missing:
                if target.required {
                    // Previously used root is currently unavailable — retain pendingScrubKey until it returns.
                    allClean = false
                }
                continue
            case .accessError: allClean = false; continue
            case .present: break
            }
            let rootFD = openVerifiedDirFD(at: root, expectedIdentity: expectedRootIdentity)
            guard rootFD >= 0 else {
                allClean = false
                continue
            }
            defer { close(rootFD) }
            let rootStillMatches: () -> Bool = {
                verifiedDirectoryIdentityKey(for: root) == expectedRootIdentity
            }
            // Retry removing the shared context packet AND any evicted iCloud placeholder anchored to rootFD.
            for packetName in ["insights_context.json", ".insights_context.json.icloud", "insights_vectors.bin", ".insights_vectors.bin.icloud"] {
                let deleteResult: Int = syncQueue.sync {
                    guard !AppSettings.syncInsightsToiCloud && Self.scrubGeneration == expectedGeneration else {
                        return -1 // Superseded by re-enable or newer revocation
                    }
                    guard rootStillMatches() else { return 0 }
                    return unlinkInSubdir(rootFD: rootFD, subdir: ".context", filename: packetName)
                }
                if deleteResult == -1 { return false }
                if deleteResult == 0 { allClean = false }
            }
            var enumFailed = false
            guard let enumerator = fm.enumerator(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [],
                errorHandler: { _, _ in
                    enumFailed = true
                    return true
                }
            ) else {
                allClean = false
                continue
            }
            let rootStdPath = root.standardizedFileURL.path
            let rootPrefix = rootStdPath.hasSuffix("/") ? rootStdPath : rootStdPath + "/"
            var candidateDirs: Set<URL> = []
            while let item = enumerator.nextObject() as? URL {
                let stdPath = item.standardizedFileURL.path
                // Always skip excluded or sibling target subtrees during parent enumeration; verified child roots are scrubbed via their own target.
                if stdPath != rootStdPath && allTargetPaths.contains(stdPath) {
                    enumerator.skipDescendants()
                    continue
                }
                let name = item.lastPathComponent
                if name == "insights.json" || name == ".insights.json.icloud" {
                    candidateDirs.insert(item.deletingLastPathComponent().standardizedFileURL)
                }
            }
            if enumFailed || !rootStillMatches() { allClean = false }
            for dir in candidateDirs {
                let insStub = dir.appendingPathComponent(".insights.json.icloud")
                let insURL = dir.appendingPathComponent("insights.json")
                switch reachability(of: insStub) {
                case .accessError:
                    allClean = false
                    continue
                case .present:
                    try? fm.startDownloadingUbiquitousItem(at: insStub)
                    for _ in 0..<65 {
                        if reachability(of: insStub) == .missing && reachability(of: insURL) == .present { break }
                        try? await Task.sleep(for: .milliseconds(300))
                    }
                    if reachability(of: insStub) != .missing || reachability(of: insURL) != .present {
                        allClean = false
                        continue
                    }
                case .missing:
                    break
                }
                switch reachability(of: insURL) {
                case .missing:
                    // File was present during enumeration and vanished mid-scrub (e.g. session renamed) — retry next pass.
                    allClean = false
                    continue
                case .accessError: allClean = false; continue
                case .present: break
                }
                var freshURL = URL(fileURLWithPath: insURL.path)
                freshURL.removeAllCachedResourceValues()
                let rv: URLResourceValues
                do {
                    rv = try freshURL.resourceValues(forKeys: [
                        .isUbiquitousItemKey,
                        .ubiquitousItemDownloadingStatusKey,
                        .ubiquitousItemIsUploadedKey,
                        .ubiquitousItemIsUploadingKey
                    ])
                } catch {
                    allClean = false
                    continue
                }
                guard let isUbiquitous = rv.isUbiquitousItem else {
                    allClean = false
                    continue
                }
                let isFreshLocalUpload = (rv.ubiquitousItemDownloadingStatus == nil)
                    && (rv.ubiquitousItemIsUploaded == false || rv.ubiquitousItemIsUploading == true)
                if isUbiquitous && !isFreshLocalUpload && rv.ubiquitousItemDownloadingStatus != .current {
                    try? fm.startDownloadingUbiquitousItem(at: freshURL)
                    var isCurrent = false
                    for _ in 0..<20 {
                        try? await Task.sleep(for: .milliseconds(250))
                        freshURL.removeAllCachedResourceValues()
                        if let updated = try? freshURL.resourceValues(forKeys: [
                            .ubiquitousItemDownloadingStatusKey,
                            .ubiquitousItemIsUploadedKey,
                            .ubiquitousItemIsUploadingKey
                        ]) {
                            let freshLocal = (updated.ubiquitousItemDownloadingStatus == nil)
                                && (updated.ubiquitousItemIsUploaded == false || updated.ubiquitousItemIsUploading == true)
                            if updated.ubiquitousItemDownloadingStatus == .current || freshLocal {
                                isCurrent = true
                                break
                            }
                        }
                    }
                    if !isCurrent {
                        allClean = false
                        continue
                    }
                }
                // Perform the read-filter-write anchored to rootFD inside syncQueue with consent, generation, and root identity recheck.
                let dirStdPath = dir.standardizedFileURL.path
                let relComponents: [String]
                if dirStdPath == rootStdPath {
                    relComponents = []
                } else if dirStdPath.hasPrefix(rootPrefix) {
                    relComponents = String(dirStdPath.dropFirst(rootPrefix.count))
                        .split(separator: "/")
                        .map(String.init)
                } else {
                    allClean = false
                    continue
                }
                let writeResult: Int = syncQueue.sync {
                    guard !AppSettings.syncInsightsToiCloud && Self.scrubGeneration == expectedGeneration else {
                        return -1
                    }
                    guard rootStillMatches() else { return 0 }
                    let sessionFD = openRelativeDirFD(under: rootFD, relativeComponents: relComponents)
                    guard sessionFD >= 0 else { return 0 }
                    defer { close(sessionFD) }
                    guard let data = readFileAnchored(in: sessionFD, filename: "insights.json"),
                          let items = try? decoder.decode([CallInsight].self, from: data) else {
                        return 0
                    }
                    let kept = items.filter { $0.source.caseInsensitiveCompare("transcript") == .orderedSame }
                    if kept.count != items.count {
                        guard let out = try? encoder.encode(kept),
                              atomicReplaceFileAnchored(in: sessionFD, filename: "insights.json", data: out) else {
                            return 0
                        }
                    }
                    return 1
                }
                if writeResult == -1 { return false }
                if writeResult == 0 { allClean = false }
            }
            if !rootStillMatches() { allClean = false }
        }
        return allClean
    }

    private static func exportSharedPacket(
        mail: [ContextItem],
        notes: [ContextItem],
        calendar: [ContextItem],
        vectorPool: [UInt64: [Float]]
    ) {
        syncQueue.sync {
            let fm = FileManager.default
            let baseRecordings: URL
            if let container = fm.url(forUbiquityContainerIdentifier: "iCloud.iCloud.ai.imagine.record") {
                baseRecordings = container.appendingPathComponent("Documents/Recordings", isDirectory: true)
            } else {
                let fallback = fm.homeDirectoryForCurrentUser
                    .appendingPathComponent("Library/Mobile Documents/iCloud~iCloud~ai~imagine~record/Documents/Recordings", isDirectory: true)
                guard fm.fileExists(atPath: fallback.path) else { return }
                baseRecordings = fallback
            }

            // Re-check per-source consent synchronously inside syncQueue (zero await gap before disk write).
            let allowMail = !AppSettings.isSandboxed && AppSettings.useMailInsights
            let allowNotes = !AppSettings.isSandboxed && AppSettings.useNotesInsights
            let allowCal = AppSettings.useCalendarInsights
            let authorizedItems = (allowMail ? mail : []) + (allowNotes ? notes : []) + (allowCal ? calendar : [])
            let capped = Array(authorizedItems.prefix(350))

            guard let rootId = verifiedDirectoryIdentityKey(for: baseRecordings) else { return }
            let rootFD = openVerifiedDirFD(at: baseRecordings, expectedIdentity: rootId)
            guard rootFD >= 0 else { return }
            defer { close(rootFD) }

            let cleanupAll: () -> Void = {
                for name in ["insights_context.json", ".insights_context.json.icloud", "insights_vectors.bin", ".insights_vectors.bin.icloud"] {
                    _ = unlinkInSubdir(rootFD: rootFD, subdir: ".context", filename: name)
                }
            }

            if capped.isEmpty || !(allowMail || allowNotes || allowCal) || !AppSettings.syncInsightsToiCloud {
                cleanupAll()
                return
            }

            // Symlink-safe anchored creation/open of .context directory (matches O_NOFOLLOW cleanup invariants).
            if mkdirat(rootFD, ".context", 0o700) != 0 && errno != EEXIST { return }
            let ctxFD = openat(rootFD, ".context", O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            guard ctxFD >= 0 else { return }
            defer { close(ctxFD) }

            recordPrivateInsightsRootLocked(baseRecordings)

            // Encode ONLY vectors matching the exact consent-filtered, 350-capped packet items (never local transcripts).
            var filteredVecs: [UInt64: [Float]] = [:]
            for item in capped {
                let h = InsightsEngine.contentHash64(title: item.title, passageText: item.fullText)
                if let v = vectorPool[h] { filteredVecs[h] = v }
            }
            let vectorData = InsightsEngine.encodeFloat16VectorSubset(filteredVecs, maxEntries: 350)

            let contextDir = baseRecordings.appendingPathComponent(".context", isDirectory: true)
            let fileURL = contextDir.appendingPathComponent("insights_context.json")
            let vecURL = contextDir.appendingPathComponent("insights_vectors.bin")

            if vectorData.isEmpty {
                for name in ["insights_vectors.bin", ".insights_vectors.bin.icloud"] {
                    _ = unlinkInSubdir(rootFD: rootFD, subdir: ".context", filename: name)
                }
            } else {
                let existingVec = InsightsEngine.readBoundedVectorFile(at: vecURL)
                if existingVec != vectorData {
                    try? vectorData.write(to: vecURL, options: .atomic)
                }
            }

            // Skip writing JSON if packet contents are unchanged to avoid unnecessary iCloud Drive sync churn.
            if let existingData = try? Data(contentsOf: fileURL),
               let existingPacket = try? JSONDecoder().decode(SharedPacket.self, from: existingData),
               existingPacket.items == capped {
                return
            }
            let packet = SharedPacket(updatedAt: .now, items: capped)
            if let data = try? JSONEncoder().encode(packet) {
                try? data.write(to: fileURL, options: .atomic)
            }
        }
    }

    /// Evaluates the latest live transcript lines locally via the unified `InsightsEngine` and appends any new high-signal insight.
    func analyze(liveTranscript: String, existing: [CallInsight]) async -> [CallInsight]? {
        var enabled: Set<InsightSource> = []
        #if !APP_STORE_SANDBOX
        if !AppSettings.isSandboxed && AppSettings.useMailInsights { enabled.insert(.mail) }
        if !AppSettings.isSandboxed && AppSettings.useNotesInsights { enabled.insert(.notes) }
        #endif
        if AppSettings.useCalendarInsights { enabled.insert(.calendar) }
        if AppSettings.usePastRecordingsInsights { enabled.insert(.transcript) }
        guard !enabled.isEmpty else { return nil }

        guard let match = await InsightsEngine.shared.analyze(
            liveText: liveTranscript,
            enabledSources: enabled,
            existingIDs: existing.compactMap(\.ref),
            existingTitles: existing.map { $0.subject ?? $0.title }
        ) else {
            return nil
        }
        let newCard = CallInsight(
            id: "\(Int(Date().timeIntervalSince1970 * 1000))-\(existing.count)",
            ref: match.stableID,
            title: match.title,
            source: match.source.rawValue,
            detail: match.detail,
            subject: match.subject,
            senderName: match.senderName,
            dateLabel: match.dateLabel,
            fullText: match.fullText,
            timestamp: ISO8601DateFormatter().string(from: Date())
        )
        return existing + [newCard]
    }

    // MARK: - Direct Read-Only SQLite & Disk Loaders

    private static func openRO(_ url: URL) -> OpaquePointer? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        var db: OpaquePointer?
        let encodedPath = url.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? url.path
        let uri = "file:\(encodedPath)?mode=ro"
        guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return nil
        }
        sqlite3_busy_timeout(db, 500)
        return db
    }

    private static func colText(_ stmt: OpaquePointer?, _ idx: Int32) -> String {
        guard let c = sqlite3_column_text(stmt, idx) else { return "" }
        return String(cString: c)
    }

    private static func cleanName(_ raw: String) -> String {
        var s = raw.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
        if s.isEmpty || s.contains("@") {
            let src = raw.contains("@") ? raw : s
            let local = src.split(separator: "@").first.map(String.init) ?? s
            s = local.replacingOccurrences(of: ".", with: " ")
                .replacingOccurrences(of: "_", with: " ")
                .replacingOccurrences(of: "-", with: " ")
                .capitalized
        }
        if s.contains(",") {
            let parts = s.split(separator: ",", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.count == 2 && !parts[1].isEmpty { s = "\(parts[1]) \(parts[0])" }
        }
        return s
    }

    private static func cleanBody(_ raw: String) -> String {
        var text = raw.replacingOccurrences(of: "\r\n", with: "\n")
        let cuts = [
            #"(?m)^On .{10,120} wrote:\s*$"#,
            #"(?m)^-{3,}\s*(?:Original Message|Forwarded message)\s*-{3,}"#,
            #"(?m)^_{8,}\s*$"#,
            #"(?m)^-::~:~::"#,
            #"(?m)^(?:One tap mobile|Dial by your location|Join with Google Meet|Join Zoom Meeting|Microsoft Teams meeting|Need to make changes to this event\?|Powered by Calendly)"#,
        ]
        for pat in cuts {
            if let r = text.range(of: pat, options: .regularExpression) {
                text = String(text[..<r.lowerBound])
            }
        }
        let headerRe = try? NSRegularExpression(pattern: #"^(?:From|To|Cc|Bcc|Sent|Date|Subject|Reply-To):\s*"#, options: [.caseInsensitive])
        let kept = text.split(separator: "\n", omittingEmptySubsequences: false).compactMap { sub -> String? in
            let line = String(sub)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix(">") { return nil }
            if let hr = headerRe, hr.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)) != nil {
                return nil
            }
            return trimmed.replacingOccurrences(of: #"\s*<[^>\s]+@[^>\s]+>"#, with: "", options: .regularExpression)
        }
        return kept.joined(separator: "\n")
            .replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func shortDate(_ date: Date) -> String {
        let fmt = DateFormatter()
        fmt.dateFormat = "MMM dd"
        return fmt.string(from: date)
    }

    private static func fullDate(_ date: Date) -> String {
        let fmt = DateFormatter()
        fmt.dateFormat = "EEE, MMM dd, yyyy 'at' hh:mm a"
        return fmt.string(from: date)
    }

    #if APP_STORE_SANDBOX
    nonisolated static func requestCalendarAccessIfNeeded(onGranted: @escaping @Sendable () -> Void) {
        let status = EKEventStore.authorizationStatus(for: .event)
        guard status == .notDetermined else {
            if status == .fullAccess { onGranted() }
            return
        }
        let store = EKEventStore()
        store.requestFullAccessToEvents { granted, _ in
            if granted { onGranted() }
        }
    }

    private static func loadCalendar() -> [ContextItem] {
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else { return [] }
        let store = EKEventStore()
        let now = Date()
        let start = now.addingTimeInterval(-fourWeeksSec)
        let end = now.addingTimeInterval(fourWeeksSec)
        let pred = store.predicateForEvents(withStart: start, end: end, calendars: nil)
        let rawEvents = store.events(matching: pred)
        var titleCounts: [String: Int] = [:]
        for ev in rawEvents {
            let t = (ev.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !t.isEmpty { titleCounts[t, default: 0] += 1 }
        }
        let events = rawEvents
            .sorted { abs($0.startDate.timeIntervalSince(now)) < abs($1.startDate.timeIntervalSince(now)) }
        var out: [ContextItem] = []
        var seen: Set<String> = []
        var idx = 0
        for ev in events {
            let title = (ev.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { continue }
            let sd = shortDate(ev.startDate)
            let dedupKey = "\(sd)|\(title)"
            if seen.contains(dedupKey) { continue }
            seen.insert(dedupKey)
            let loc = (ev.location ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let desc = cleanBody(ev.notes ?? "")
            let attendees = (ev.attendees ?? []).compactMap { a -> String? in
                let name = (a.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                return name.isEmpty ? nil : cleanName(name)
            }
            let whoSummary = attendees.prefix(5).joined(separator: ", ")
            idx += 1
            let stableKey = "\(ev.eventIdentifier ?? "C\(idx)")@\(Int(ev.startDate.timeIntervalSince1970))"
            var compact = "[\(stableKey) Calendar \(sd)] \(title)"
            if !whoSummary.isEmpty { compact += " | With \(whoSummary)" }
            if !loc.isEmpty { compact += " | \(loc.prefix(50))" }
            var full = "\(title)\nWhen: \(fullDate(ev.startDate))"
            if !loc.isEmpty { full += "\nWhere: \(loc)" }
            if !whoSummary.isEmpty { full += "\nAttendees: \(whoSummary)" }
            if !desc.isEmpty { full += "\n\n\(desc.prefix(2500))" }
            out.append(ContextItem(
                ref: stableKey,
                source: "Calendar",
                title: title,
                senderName: whoSummary.isEmpty ? nil : whoSummary,
                dateLabel: fullDate(ev.startDate),
                shortDate: sd,
                searchText: "\(title) \(whoSummary) \(loc) \(desc)".lowercased(),
                compactLine: compact,
                fullText: full,
                startDate: ev.startDate,
                isRecurring: (titleCounts[title.lowercased()] ?? 1) >= 3
            ))
            if out.count >= 250 { break }
        }
        return out
    }
    #else
    private static func loadMail() -> [ContextItem] {
        let mailRoot = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Mail")
        guard let vdirs = try? FileManager.default.contentsOfDirectory(at: mailRoot, includingPropertiesForKeys: nil) else {
            return []
        }
        let latestV = vdirs
            .filter { $0.lastPathComponent.hasPrefix("V") && Int($0.lastPathComponent.dropFirst()) != nil }
            .max { Int($0.lastPathComponent.dropFirst())! < Int($1.lastPathComponent.dropFirst())! }
        guard let dbURL = latestV?.appendingPathComponent("MailData/Envelope Index"),
              let db = openRO(dbURL) else { return [] }
        defer { sqlite3_close(db) }

        let cutoff = Int64(Date().timeIntervalSince1970 - fourWeeksSec)
        let sql = """
            SELECT m.date_received, COALESCE(s.subject,''), COALESCE(a.comment, a.address, ''), COALESCE(a.address,''), COALESCE(sm.summary,'')
            FROM messages m
            LEFT JOIN subjects s ON m.subject = s.ROWID
            LEFT JOIN addresses a ON m.sender = a.ROWID
            LEFT JOIN summaries sm ON m.summary = sm.ROWID
            WHERE m.deleted = 0 AND m.date_received >= ?
            ORDER BY m.date_received DESC
            LIMIT 800
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, cutoff)

        var out: [ContextItem] = []
        var idx = 0
        while sqlite3_step(stmt) == SQLITE_ROW && idx < 300 {
            let dt = Date(timeIntervalSince1970: Double(sqlite3_column_int64(stmt, 0)))
            let subj = colText(stmt, 1).trimmingCharacters(in: .whitespacesAndNewlines)
            let senderRaw = colText(stmt, 2)
            let addr = colText(stmt, 3).lowercased()
            if noiseSenders.contains(where: { addr.contains($0) }) { continue }
            let summary = cleanBody(colText(stmt, 4))
            idx += 1
            let ref = "M\(idx)"
            let title = subj.isEmpty ? "(No Subject)" : subj
            let sender = cleanName(senderRaw.isEmpty ? addr : senderRaw)
            let sd = shortDate(dt)
            let snip = String(summary.replacingOccurrences(of: "\n", with: " ").prefix(110))
            let compact = "[\(ref) Mail \(sd)] \(title) | From \(sender): \(snip)"
            out.append(ContextItem(
                ref: ref,
                source: "Mail",
                title: title,
                senderName: sender,
                dateLabel: fullDate(dt),
                shortDate: sd,
                searchText: "\(title) \(sender) \(addr) \(summary)".lowercased(),
                compactLine: compact,
                fullText: summary.isEmpty ? title : String(summary.prefix(4000))
            ))
        }
        return out
    }

    private static func loadNotes() -> [ContextItem] {
        let dbURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Group Containers/group.com.apple.notes/NoteStore.sqlite")
        guard let db = openRO(dbURL) else { return [] }
        defer { sqlite3_close(db) }

        let cutoff = Date().timeIntervalSince1970 - fourWeeksSec - appleEpochOffset
        let sql = """
            SELECT ZMODIFICATIONDATE1, COALESCE(ZTITLE1,''), COALESCE(ZSNIPPET,'')
            FROM ZICCLOUDSYNCINGOBJECT
            WHERE (ZMARKEDFORDELETION IS NULL OR ZMARKEDFORDELETION = 0)
              AND ZTITLE1 IS NOT NULL AND ZMODIFICATIONDATE1 >= ?
            ORDER BY ZMODIFICATIONDATE1 DESC
            LIMIT 120
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, cutoff)

        var out: [ContextItem] = []
        var idx = 0
        while sqlite3_step(stmt) == SQLITE_ROW {
            let dt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 0) + appleEpochOffset)
            let title = colText(stmt, 1).trimmingCharacters(in: .whitespacesAndNewlines)
            let snippet = colText(stmt, 2).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { continue }
            idx += 1
            let ref = "N\(idx)"
            let sd = shortDate(dt)
            let snip = String(snippet.replacingOccurrences(of: "\n", with: " ").prefix(110))
            out.append(ContextItem(
                ref: ref,
                source: "Notes",
                title: title,
                senderName: nil,
                dateLabel: fullDate(dt),
                shortDate: sd,
                searchText: "\(title) \(snippet)".lowercased(),
                compactLine: "[\(ref) Notes \(sd)] \(title) | \(snip)",
                fullText: snippet.isEmpty ? title : "\(title)\n\n\(snippet)"
            ))
        }
        return out
    }

    private static func loadCalendar() -> [ContextItem] {
        let dbURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Group Containers/group.com.apple.calendar/Calendar.sqlitedb")
        guard let db = openRO(dbURL) else { return [] }
        defer { sqlite3_close(db) }

        let nowApple = Date().timeIntervalSince1970 - appleEpochOffset
        let sql = """
            SELECT ci.start_date, COALESCE(ci.summary,''), COALESCE(ci.description,''),
                   (SELECT TRIM(COALESCE(l.title,'') || ' ' || COALESCE(l.address,'')) FROM Location l WHERE l.ROWID = ci.location_id),
                   (SELECT group_concat(
                        CASE
                            WHEN id.display_name IS NOT NULL AND id.display_name != '' AND COALESCE(p.email, id.address, '') != ''
                                THEN id.display_name || ' <' || COALESCE(p.email, id.address, '') || '>'
                            ELSE COALESCE(NULLIF(p.email,''), NULLIF(id.display_name,''), NULLIF(id.address,''), '')
                        END, ', ')
                    FROM Participant p LEFT JOIN Identity id ON p.identity_id = id.ROWID
                    WHERE p.owner_id = ci.ROWID)
            FROM CalendarItem ci
            WHERE ci.start_date BETWEEN ? AND ? AND ci.summary IS NOT NULL
            ORDER BY ABS(ci.start_date - ?) ASC
            LIMIT 300
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, nowApple - fourWeeksSec)
        sqlite3_bind_double(stmt, 2, nowApple + fourWeeksSec)
        sqlite3_bind_double(stmt, 3, nowApple)

        var out: [ContextItem] = []
        var seen: Set<String> = []
        var idx = 0
        while sqlite3_step(stmt) == SQLITE_ROW {
            let dt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 0) + appleEpochOffset)
            let title = colText(stmt, 1).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { continue }
            let sd = shortDate(dt)
            let dedupKey = "\(sd)|\(title)"
            if seen.contains(dedupKey) { continue }
            seen.insert(dedupKey)

            let rawDesc = colText(stmt, 2)
            let rawLoc = colText(stmt, 3).trimmingCharacters(in: .whitespacesAndNewlines)
            let rawWho = colText(stmt, 4)

            var rawWhoList: [String] = []
            var cleanNames: [String] = []
            for p in rawWho.components(separatedBy: ", ") {
                let s = p.trimmingCharacters(in: .whitespacesAndNewlines)
                let sl = s.lowercased()
                if s.isEmpty || sl.contains("calendar-invite@") || sl.contains("noreply@") { continue }
                rawWhoList.append(s)
                let nm = cleanName(s)
                if !nm.isEmpty && !cleanNames.contains(nm) { cleanNames.append(nm) }
            }

            idx += 1
            let ref = "C\(idx)"
            let locClean = rawLoc.hasPrefix("http") ? "" : rawLoc
            let descClean = cleanBody(rawDesc)
            var metaBits: [String] = []
            if !locClean.isEmpty { metaBits.append("@ \(locClean.prefix(65))") }
            if !rawWhoList.isEmpty { metaBits.append("With: \(rawWhoList.prefix(5).joined(separator: ", ").prefix(110))") }
            if !descClean.isEmpty { metaBits.append(String(descClean.replacingOccurrences(of: "\n", with: " ").prefix(80))) }
            let suffix = metaBits.isEmpty ? "" : " | " + metaBits.joined(separator: " | ")

            var detailBlocks: [String] = []
            if !locClean.isEmpty { detailBlocks.append("Location: \(locClean)") }
            if !cleanNames.isEmpty { detailBlocks.append("With: \(cleanNames.prefix(8).joined(separator: ", "))") }
            if !descClean.isEmpty { detailBlocks.append(String(descClean.prefix(3000))) }

            out.append(ContextItem(
                ref: ref,
                source: "Calendar",
                title: title,
                senderName: cleanNames.first,
                dateLabel: fullDate(dt),
                shortDate: sd,
                searchText: "\(title) \(locClean) \(rawWhoList.joined(separator: " ")) \(descClean)".lowercased(),
                compactLine: "[\(ref) Calendar \(sd)] \(title)\(suffix)",
                fullText: detailBlocks.isEmpty ? title : detailBlocks.joined(separator: "\n\n"),
                startDate: dt
            ))
        }
        return out
    }
    #endif

    private static func loadTranscripts(excluding excludeDir: URL?) -> [ContextItem] {
        let fm = FileManager.default
        let roots = [
            AppSettings.recordingsFolder,
        ]
        var files: [(URL, Date)] = []
        let cutoff = Date().addingTimeInterval(-fourWeeksSec)
        for root in roots {
            guard let en = fm.enumerator(at: root, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]) else { continue }
            for case let u as URL in en {
                guard u.pathExtension == "md" else { continue }
                let lowerName = u.lastPathComponent.lowercased()
                if lowerName == "summary.md" || lowerName == "notes.md" { continue }
                if u.path.contains("/_raw/") || u.path.contains("/current/") { continue }
                if let ex = excludeDir, u.deletingLastPathComponent().standardizedFileURL == ex.standardizedFileURL { continue }
                let mdate = (try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                if mdate >= cutoff { files.append((u, mdate)) }
            }
        }
        files.sort { $0.1 > $1.1 }

        var out: [ContextItem] = []
        for (u, mdate) in files.prefix(150) {
            guard let raw = try? String(contentsOf: u, encoding: .utf8), raw.count >= 20 else { continue }
            let stableKey = u.resolvingSymlinksInPath().standardizedFileURL.path
            let title = u.lastPathComponent == "transcript.md"
                ? u.deletingLastPathComponent().lastPathComponent
                : u.deletingPathExtension().lastPathComponent
            let sd = shortDate(mdate)
            let snip = String(raw.replacingOccurrences(of: "\n", with: " ").prefix(160))
            out.append(ContextItem(
                ref: stableKey,
                source: "Transcript",
                title: title,
                senderName: nil,
                dateLabel: fullDate(mdate),
                shortDate: sd,
                searchText: "\(title) \(raw.prefix(4000))".lowercased(),
                compactLine: "[\(InsightsEngine.opaqueID(for: stableKey)) Transcript \(sd)] \(title) | \(snip)",
                fullText: raw,
                startDate: mdate
            ))
        }
        return out
    }
}
