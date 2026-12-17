import AppKit
import AVFoundation
import AVKit
import Foundation
import SwiftUI
#if canImport(FoundationModels)
import FoundationModels
#endif

// MARK: - Data Models

struct SearchRecording: Identifiable, Sendable, Hashable {
    let id: String
    let source: String          // "record"
    var title: String
    let dtStr: String
    let date: Date
    let preview: String
    let hasAudio: Bool
    let hasVideo: Bool
    let insightsCount: Int
    let dirURL: URL
    let fileURL: URL
    let transcriptText: String  // Pure transcript only (never includes private Mail/Notes Live Insights)
    let text: String            // Searchable text (transcript + insights for Ask)
    let lower: String
    var titleLower: String
    var tag: String?
    let contentRevision: Double

    var audioURL: URL { dirURL.appendingPathComponent("recording.m4a") }
    var videoURL: URL { dirURL.appendingPathComponent("recording.mov") }
    var transcriptJSONURL: URL { dirURL.appendingPathComponent("transcript.json") }
    var insightsURL: URL { dirURL.appendingPathComponent("insights.json") }
    var tagURL: URL { dirURL.appendingPathComponent("tag.txt") }

    func hash(into hasher: inout Hasher) { hasher.combine(id) }
    static func == (lhs: SearchRecording, rhs: SearchRecording) -> Bool {
        lhs.id == rhs.id && lhs.contentRevision == rhs.contentRevision && lhs.tag == rhs.tag && lhs.title == rhs.title
    }
}

struct StoredSegment: Identifiable, Codable, Sendable {
    var id: String { "\(t)-\(text.prefix(16))" }
    var speaker: String
    let t: Double
    let text: String
    let words: [WordTimestamp]

    var displaySpeaker: String {
        let trimmed = speaker.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "Speaker 1" }
        if trimmed.caseInsensitiveCompare("Call") == .orderedSame { return "Speaker 1" }
        return trimmed
    }

    var formattedTimestamp: String {
        let s = max(0, Int(t))
        return String(format: "%02d:%02d", s / 60, s % 60)
    }
}

struct ChatEntry: Identifiable, Codable, Sendable {
    var id = UUID()
    let role: String            // "user" | "assistant"
    var content: String
    let timeframe: String?
    var meta: String?
    var sourceIDs: [String] = []
    var streaming: Bool = false

    enum CodingKeys: String, CodingKey { case id, role, content, timeframe, meta, sourceIDs }

    init(id: UUID = UUID(), role: String, content: String, timeframe: String?, meta: String? = nil, sourceIDs: [String] = [], streaming: Bool = false) {
        self.id = id
        self.role = role
        self.content = content
        self.timeframe = timeframe
        self.meta = meta
        self.sourceIDs = sourceIDs
        self.streaming = streaming
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        role = try c.decode(String.self, forKey: .role)
        content = try c.decode(String.self, forKey: .content)
        timeframe = try c.decodeIfPresent(String.self, forKey: .timeframe)
        meta = try c.decodeIfPresent(String.self, forKey: .meta)
        sourceIDs = try c.decodeIfPresent([String].self, forKey: .sourceIDs) ?? []
        streaming = false
    }
}

struct ChatThread: Identifiable, Codable, Sendable, Hashable {
    var id = UUID()
    var title: String
    var updatedAt: Date
    var messages: [ChatEntry]
    var scopedRecordingID: String? = nil
    var scopedRecordingTitle: String? = nil

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id && lhs.updatedAt == rhs.updatedAt && lhs.title == rhs.title }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

struct SearchSection: Identifiable, Sendable {
    var id: String { title }
    let title: String
    let items: [SearchRecording]
}

// MARK: - Store

@MainActor
@Observable
final class NativeSearchStore {
    static let shared = NativeSearchStore()

    enum Timeframe: String, CaseIterable, Identifiable {
        case all = "All"
        case last = "Last"
        case d1 = "1d"
        case d3 = "3d"
        case w1 = "1w"
        case m1 = "1m"
        var id: String { rawValue }
        var seconds: Double? {
            switch self {
            case .all, .last: return nil
            case .d1: return 86_400
            case .d3: return 3 * 86_400
            case .w1: return 7 * 86_400
            case .m1: return 30 * 86_400
            }
        }
    }

    var timeframe: Timeframe = .all
    var query: String = ""
    var sidebarFilter: String = ""
    var selectedTagFilter: String? = nil
    var recordings: [SearchRecording] = []
    var sections: [SearchSection] = []
    var suggestedPrompts: [(icon: String, label: String, prompt: String)] = [
        ("checklist", "Action items this week", "What action items came up this week?"),
        ("sparkles", "Summarize my last call", "Summarize my last call"),
        ("calendar", "Who did I meet this week?", "Who did I meet this week?"),
    ]
    var selected: SearchRecording?
    var scrollToRecordingID: String?
    var focusComposerTrigger: Int = 0
    var threads: [ChatThread] = []
    var activeThreadID: UUID?
    var activeScopedRecordingID: String?
    var activeScopedRecordingTitle: String?
    var showChatHistory = true
    var messages: [ChatEntry] = []
    var isAsking = false

    private var allDocs: [SearchRecording] = []
    private var askTask: Task<Void, Never>?
    private var activeAskID: UUID?
    private var reloadTask: Task<Void, Never>?
    private var titleBackfillTask: Task<Void, Never>?
    private var pendingSelectDirectory: URL?
    private var filterTask: Task<Void, Never>?
    var isLoading = false

    nonisolated private static var chatsFileURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Record/mac_chats.json")
    }

    private var folderObserver: NSObjectProtocol?

    init() {
        folderObserver = NotificationCenter.default.addObserver(
            forName: .recordStorageFolderChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.selected = nil
                self?.reload()
            }
        }
        Task {
            let loaded = await Task.detached(priority: .utility) { () -> [ChatThread] in
                guard let data = try? Data(contentsOf: Self.chatsFileURL),
                      let decoded = try? JSONDecoder().decode([ChatThread].self, from: data) else { return [] }
                return decoded.sorted { $0.updatedAt > $1.updatedAt }
            }.value
            self.threads = loaded
        }
    }

    private static let persistQueue = DispatchQueue(label: "ai.imagine.record.mac.chats")

    private func persistThreads() {
        let snapshot = threads
        Self.persistQueue.async {
            let url = Self.chatsFileURL
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    private func syncActiveThread() {
        guard !messages.isEmpty else { return }
        let title = messages.first(where: { $0.role == "user" })?.content.prefix(64).description ?? "New Chat"
        if let tid = activeThreadID, let idx = threads.firstIndex(where: { $0.id == tid }) {
            threads[idx].messages = messages
            threads[idx].updatedAt = .now
            threads[idx].scopedRecordingID = activeScopedRecordingID
            threads[idx].scopedRecordingTitle = activeScopedRecordingTitle
            let item = threads.remove(at: idx)
            threads.insert(item, at: 0)
        } else {
            let t = ChatThread(
                title: title,
                updatedAt: .now,
                messages: messages,
                scopedRecordingID: activeScopedRecordingID,
                scopedRecordingTitle: activeScopedRecordingTitle
            )
            activeThreadID = t.id
            threads.insert(t, at: 0)
        }
        if threads.count > 60 { threads = Array(threads.prefix(60)) }
        persistThreads()
    }

    func selectThread(_ thread: ChatThread) {
        askTask?.cancel()
        activeAskID = nil
        isAsking = false
        selected = nil
        activeThreadID = thread.id
        activeScopedRecordingID = thread.scopedRecordingID
        activeScopedRecordingTitle = thread.scopedRecordingTitle
        messages = thread.messages
    }

    func deleteThread(_ thread: ChatThread) {
        threads.removeAll { $0.id == thread.id }
        if activeThreadID == thread.id {
            askTask?.cancel()
            askTask = nil
            activeAskID = nil
            isAsking = false
            activeThreadID = nil
            activeScopedRecordingID = nil
            activeScopedRecordingTitle = nil
            messages = []
        }
        persistThreads()
    }

    func askAboutRecording(_ recording: SearchRecording, query rawQuery: String) {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        askTask?.cancel()
        activeAskID = nil
        activeThreadID = nil
        messages = []
        activeScopedRecordingID = recording.id
        activeScopedRecordingTitle = recording.title
        submitQuery(trimmed)
    }

    func openScopedRecording() {
        guard let sid = activeScopedRecordingID,
              let rec = allDocs.first(where: { $0.id == sid }) else { return }
        selected = rec
        scrollToRecordingID = nil
        DispatchQueue.main.async {
            self.scrollToRecordingID = rec.id
        }
    }

    var availableTags: [(name: String, count: Int)] {
        var counts: [String: (display: String, count: Int)] = [:]
        for doc in allDocs {
            guard let t = doc.tag, !t.isEmpty else { continue }
            let key = t.lowercased()
            if var cur = counts[key] {
                cur.count += 1
                counts[key] = cur
            } else {
                counts[key] = (t, 1)
            }
        }
        return counts.values
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.display.localizedCaseInsensitiveCompare($1.display) == .orderedAscending }
            .map { ($0.display, $0.count) }
    }

    func setTag(_ rawTag: String?, for rec: SearchRecording) {
        let cleaned = rawTag?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\n", with: " ")
        let normalized: String?
        if let c = cleaned, !c.isEmpty {
            let clipped = String(c.prefix(32))
            // Reuse existing tag casing so "work" and "Work" never duplicate.
            normalized = availableTags.first(where: { $0.name.caseInsensitiveCompare(clipped) == .orderedSame })?.name ?? clipped
        } else {
            normalized = nil
        }
        let finalTag = normalized

        if let idx = allDocs.firstIndex(where: { $0.id == rec.id }) {
            allDocs[idx].tag = finalTag
        }
        if selected?.id == rec.id {
            selected?.tag = finalTag
        }
        if let activeFilter = selectedTagFilter,
           !allDocs.contains(where: { $0.tag?.caseInsensitiveCompare(activeFilter) == .orderedSame }) {
            selectedTagFilter = nil
        }
        applyFilter()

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
        for idx in allDocs.indices {
            if allDocs[idx].tag?.caseInsensitiveCompare(tagName) == .orderedSame {
                allDocs[idx].tag = nil
                urlsToRemove.append(allDocs[idx].tagURL)
            }
        }
        if selected?.tag?.caseInsensitiveCompare(tagName) == .orderedSame {
            selected?.tag = nil
        }
        if selectedTagFilter?.caseInsensitiveCompare(tagName) == .orderedSame {
            selectedTagFilter = nil
        }
        applyFilter()

        let targets = urlsToRemove
        Task.detached(priority: .utility) {
            let fm = FileManager.default
            for u in targets {
                try? fm.removeItem(at: u)
            }
        }
    }

    func selectRecording(inDirectory dir: URL) {
        let std = dir.resolvingSymlinksInPath().standardizedFileURL
        if let match = allDocs.first(where: { $0.dirURL.resolvingSymlinksInPath().standardizedFileURL == std }) {
            pendingSelectDirectory = nil
            if !recordings.contains(where: { $0.id == match.id }) {
                timeframe = .all
                sidebarFilter = ""
                selectedTagFilter = nil
                applyFilter()
            }
            selected = match
            scrollToRecordingID = nil
            DispatchQueue.main.async {
                self.scrollToRecordingID = match.id
            }
        } else {
            pendingSelectDirectory = std
        }
    }

    private var pendingDeletedIDs: Set<String> = []

    func jumpToDate(_ date: Date) {
        let cal = Calendar.current
        let needsReset = timeframe != .all || !sidebarFilter.isEmpty || selectedTagFilter != nil
        if needsReset {
            timeframe = .all
            sidebarFilter = ""
            selectedTagFilter = nil
            // Synchronously update displayed recordings so ScrollViewReader immediately has the target row.
            recordings = allDocs
            sections = Self.groupByDate(allDocs)
        }
        let pool = allDocs
        let target: SearchRecording?
        if let sameDay = pool.first(where: { cal.isDate($0.date, inSameDayAs: date) }) {
            target = sameDay
        } else {
            let endOfDay = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: date)) ?? date
            target = pool.first(where: { $0.date < endOfDay }) ?? pool.last
        }
        guard let match = target else { return }
        scrollToRecordingID = nil
        DispatchQueue.main.async {
            self.scrollToRecordingID = match.id
        }
    }

    func deleteRecording(_ rec: SearchRecording) {
        let recDir = rec.fileURL.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        // Protect active or starting/reserved recording from deletion.
        if RecorderStore.shared.isSessionProtected(recDir) {
            return
        }
        pendingDeletedIDs.insert(rec.id)
        allDocs.removeAll { $0.id == rec.id }
        if selected?.id == rec.id {
            selected = nil
        }
        if activeScopedRecordingID == rec.id {
            activeScopedRecordingID = nil
            activeScopedRecordingTitle = nil
        }
        suggestedPrompts = Self.buildSuggestions(from: allDocs)
        applyFilter()
        RecorderStore.shared.clearLastSessionIfMatching(recDir)

        let fileURL = rec.fileURL
        let allowedRoots = RecorderStore.allowedStorageRoots()
        let recID = rec.id
        let isCanonicalTranscript = (fileURL.lastPathComponent == "transcript.md")
        Task.detached(priority: .utility) {
            let fm = FileManager.default
            var deleteFailed = false
            if isCanonicalTranscript && SessionFiles.isValidOwnedSessionDirectory(recDir, allowedRoots: allowedRoots) {
                do {
                    _ = try SessionFiles.deleteSafely(recDir, allowedRoots: allowedRoots)
                } catch {
                    deleteFailed = true
                }
            } else {
                do {
                    try fm.trashItem(at: fileURL, resultingItemURL: nil)
                } catch {
                    deleteFailed = true
                }
            }
            if !deleteFailed {
                await InsightsEngine.shared.removeTranscript(rawKey: fileURL.resolvingSymlinksInPath().standardizedFileURL.path)
            }
            let failed = deleteFailed
            await MainActor.run {
                _ = self.pendingDeletedIDs.remove(recID)
                if failed {
                    self.reload()
                }
            }
        }
    }

    /// Updates a recording's title immediately in canonical store state so sidebar, detail view, and suggestions stay in sync without a full disk rescan.
    func applyTitle(_ newTitle: String, forDirectory dir: URL) {
        let targetDir = dir.standardizedFileURL
        if let idx = allDocs.firstIndex(where: { $0.dirURL.standardizedFileURL == targetDir }) {
            allDocs[idx].title = newTitle
            allDocs[idx].titleLower = newTitle.lowercased()
            if selected?.id == allDocs[idx].id {
                selected = allDocs[idx]
            }
            suggestedPrompts = Self.buildSuggestions(from: allDocs)
            applyFilter()
        } else {
            reload()
        }
    }

    /// Immediately removes a recording deleted from the overlay so the main window updates on the same frame without waiting for a disk rescan.
    func removeRecordingForDirectory(_ dir: URL) {
        let targetDir = dir.resolvingSymlinksInPath().standardizedFileURL
        let removedIDs = Set(
            allDocs
                .filter { $0.dirURL.resolvingSymlinksInPath().standardizedFileURL == targetDir }
                .map(\.id)
        )
        allDocs.removeAll { $0.dirURL.resolvingSymlinksInPath().standardizedFileURL == targetDir }
        if let sel = selected,
           sel.dirURL.resolvingSymlinksInPath().standardizedFileURL == targetDir || removedIDs.contains(sel.id) {
            selected = nil
        }
        if let scopedID = activeScopedRecordingID, removedIDs.contains(scopedID) {
            activeScopedRecordingID = nil
            activeScopedRecordingTitle = nil
        }
        suggestedPrompts = Self.buildSuggestions(from: allDocs)
        applyFilter()
    }

    func reload() {
        reloadTask?.cancel()
        isLoading = allDocs.isEmpty
        let pendingDeleted = pendingDeletedIDs
        reloadTask = Task {
            let loaded = await Task.detached(priority: .userInitiated) {
                let recFolder = AppSettings.recordingsFolder
                let includeICloud = !AppSettings.hasCustomRecordingsFolder
                return Self.loadDocsFromDisk(recordingsFolder: recFolder, includeICloud: includeICloud)
            }.value
            if Task.isCancelled { return }
            let filteredLoaded = loaded.filter { !pendingDeleted.contains($0.id) && !self.pendingDeletedIDs.contains($0.id) }
            self.allDocs = filteredLoaded
            if let curSel = self.selected {
                if let refreshed = filteredLoaded.first(where: { $0.id == curSel.id }) {
                    self.selected = refreshed
                } else {
                    self.selected = nil
                }
            }
            self.suggestedPrompts = Self.buildSuggestions(from: filteredLoaded)
            self.isLoading = false
            self.applyFilter()
            if let pendingDir = self.pendingSelectDirectory {
                self.pendingSelectDirectory = nil
                self.selectRecording(inDirectory: pendingDir)
            }
            self.startTitleBackfillIfNeeded()
        }
    }

    /// Gently backfills 1-line Apple AI titles (`title.txt`) for recent untitled recordings off the main thread.
    private func startTitleBackfillIfNeeded() {
        guard titleBackfillTask == nil else { return }
        let candidates = allDocs
            .filter { doc in
                doc.fileURL.lastPathComponent == "transcript.md"
                && (doc.title == doc.dtStr || doc.title.hasPrefix("Recording"))
                && doc.text.count >= 60
                && !FileManager.default.fileExists(atPath: doc.dirURL.appendingPathComponent("title.txt").path)
            }
            .prefix(30)
            .map { (id: $0.id, dir: $0.dirURL, text: $0.text) }
        guard !candidates.isEmpty else { return }

        titleBackfillTask = Task.detached(priority: .utility) { [weak self] in
            defer {
                Task { @MainActor [weak self] in self?.titleBackfillTask = nil }
            }
            for item in candidates {
                if Task.isCancelled { break }
                if let newTitle = await RecordingTitleGenerator.generateAndSave(transcript: item.text, in: item.dir) {
                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        if let idx = self.allDocs.firstIndex(where: { $0.id == item.id }) {
                            self.allDocs[idx].title = newTitle
                            self.allDocs[idx].titleLower = newTitle.lowercased()
                        }
                        if self.selected?.id == item.id {
                            self.selected?.title = newTitle
                            self.selected?.titleLower = newTitle.lowercased()
                        }
                        self.applyFilter()
                    }
                }
            }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.suggestedPrompts = Self.buildSuggestions(from: self.allDocs)
            }
        }
    }

    nonisolated private static func loadDocsFromDisk(recordingsFolder: URL, includeICloud: Bool = true) -> [SearchRecording] {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let iCloudFolder = home.appendingPathComponent("Library/Mobile Documents/iCloud~iCloud~ai~imagine~record/Documents/Recordings", isDirectory: true)
        var roots: [(String, URL)] = [("record", recordingsFolder)]
        if includeICloud && iCloudFolder.standardizedFileURL != recordingsFolder.standardizedFileURL {
            roots.append(("record", iCloudFolder))
        }
        var loaded: [SearchRecording] = []
        var seenIDs: Set<String> = []
        let fmt1 = DateFormatter()
        fmt1.locale = Locale(identifier: "en_US_POSIX")
        fmt1.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let fmt2 = DateFormatter()
        fmt2.locale = Locale(identifier: "en_US_POSIX")
        fmt2.dateFormat = "yyyy-MM-dd_HH-mm"
        let disp = DateFormatter()
        disp.dateFormat = "MMM d, yyyy · h:mm a"

        for (src, root) in roots {
            guard let en = fm.enumerator(
                at: root,
                includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey],
                options: [.skipsPackageDescendants]
            ) else { continue }
            for case let url as URL in en {
                let entryName = url.lastPathComponent
                if entryName.hasPrefix(".") {
                    if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                        en.skipDescendants()
                    } else if entryName == ".transcript.md.icloud" {
                        try? fm.startDownloadingUbiquitousItem(at: url)
                    }
                    continue
                }
                guard url.pathExtension == "md" else { continue }
                let lowerName = url.lastPathComponent.lowercased()
                if lowerName == "summary.md" || lowerName == "notes.md" { continue }
                if url.path.contains("/_raw/") || url.path.contains("/current/") { continue }
                guard let raw = try? String(contentsOf: url, encoding: .utf8)
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                      raw.count >= 20 else { continue }

                let dir = url.deletingLastPathComponent()
                let isTr = url.lastPathComponent == "transcript.md" && dir.standardizedFileURL != root.standardizedFileURL
                let hasAudio = isTr && (
                    fm.fileExists(atPath: dir.appendingPathComponent("recording.m4a").path) ||
                    fm.fileExists(atPath: dir.appendingPathComponent(".recording.m4a.icloud").path)
                )
                let hasVideo = isTr && !SessionFiles.videoPartURLs(in: dir).isEmpty

                var insCount = 0
                var fullText = raw
                let insURL = dir.appendingPathComponent("insights.json")
                if isTr, let data = try? Data(contentsOf: insURL),
                   let arr = try? JSONDecoder().decode([CallInsight].self, from: data) {
                    insCount = arr.count
                    if !arr.isEmpty {
                        fullText += "\n\n### Live Insights\n" + arr.map {
                            "- **[\($0.source)] \($0.title):** \($0.detail)"
                        }.joined(separator: "\n")
                    }
                }

                let name = isTr ? dir.lastPathComponent : url.deletingPathExtension().lastPathComponent
                let fallbackDate = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .now
                let dt: Date = (name.count >= 19 ? fmt1.date(from: String(name.prefix(19))) : nil)
                    ?? (name.count >= 16 ? fmt2.date(from: String(name.prefix(16))) : nil)
                    ?? fallbackDate
                let dtStr = disp.string(from: dt)
                let lines = raw.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                let heading = (lines.first?.hasPrefix("#") == true)
                    ? String(lines[0].drop(while: { $0 == "#" || $0 == " " }))
                    : ""
                let savedTitle = isTr ? RecordingTitleGenerator.readTitle(in: dir) : nil
                let title: String
                if let t = savedTitle {
                    title = t
                } else if !heading.isEmpty && !heading.hasPrefix("Recording (") && !heading.hasPrefix("Recording —") {
                    title = heading
                } else {
                    title = dtStr
                }
                let preview: String
                if !heading.isEmpty && !heading.hasPrefix("Recording (") {
                    preview = String(heading.prefix(120))
                } else {
                    let body = lines.first { !$0.hasPrefix("#") && !$0.hasPrefix("**Date:**") } ?? ""
                    preview = String(body
                        .replacingOccurrences(of: #"^\[[^\]]+\]\s*"#, with: "", options: .regularExpression)
                        .replacingOccurrences(of: #"\*\*[^*]+\*\*\s*"#, with: "", options: .regularExpression)
                        .prefix(120))
                }

                let tagURL = dir.appendingPathComponent("tag.txt")
                let tagText: String? = isTr
                    ? (try? String(contentsOf: tagURL, encoding: .utf8))?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    : nil
                let tag = (tagText?.isEmpty == false) ? String(tagText!.prefix(32)) : nil

                let id = isTr
                    ? "r__\(dir.lastPathComponent)"
                    : "g__\(url.deletingPathExtension().lastPathComponent)"
                guard seenIDs.insert(id).inserted else { continue }
                let contentRev = fallbackDate.timeIntervalSince1970 + Double(raw.count) * 0.0001
                loaded.append(SearchRecording(
                    id: id,
                    source: src,
                    title: title,
                    dtStr: dtStr,
                    date: dt,
                    preview: preview,
                    hasAudio: hasAudio,
                    hasVideo: hasVideo,
                    insightsCount: insCount,
                    dirURL: dir,
                    fileURL: url,
                    transcriptText: raw,
                    text: fullText,
                    lower: fullText.lowercased(),
                    titleLower: title.lowercased(),
                    tag: tag,
                    contentRevision: contentRev
                ))
            }
        }
        return loaded.sorted { $0.date > $1.date }
    }

    nonisolated private static let stopWords: Set<String> = [
        "about", "action", "actions", "all", "and", "any", "are", "call", "calls", "came",
        "can", "could", "decision", "decisions", "did", "discussed", "discussion", "does",
        "everything", "follow", "followup", "followups", "for", "from", "happened", "have",
        "highlights", "how", "item", "items", "just", "key", "last", "latest", "like", "main",
        "meet", "meeting", "meetings", "mentioned", "met", "month", "more", "most", "notes",
        "open", "our", "overview", "past", "points", "recap", "recent", "recording", "recordings",
        "said", "session", "sessions", "should", "some", "still", "summarize", "summary",
        "takeaways", "talked", "tasks", "tell", "that", "the", "their", "them", "there", "these",
        "they", "this", "those", "today", "todo", "todos", "topics", "transcript", "transcripts",
        "ups", "was", "week", "were", "what", "when", "where", "which", "who", "why", "will",
        "with", "would", "yesterday", "you", "your",
    ]

    nonisolated private static func matchesTerm(_ text: String, term: String) -> Bool {
        if text.contains(term) { return true }
        // Light stem/prefix tolerance for plurals or minor ASR inflections (e.g. "budgets" <-> "budget").
        if term.count >= 5 {
            let stem = String(term.prefix(term.count - 1))
            if text.contains(stem) { return true }
        }
        return false
    }

    nonisolated private static func applyQueryTimeWindow(_ docs: [SearchRecording], query: String) -> (pool: [SearchRecording], singularLatest: Bool) {
        let q = query.lowercased()
        let cal = Calendar.current
        let now = Date.now
        if q.contains("most recent") || q.contains("latest meeting") || q.contains("latest call") || q.contains("last meeting") || q.contains("last call") {
            return (docs, true)
        }
        if q.contains("today") {
            return (docs.filter { cal.isDateInToday($0.date) }, false)
        }
        if q.contains("yesterday") {
            return (docs.filter { cal.isDateInYesterday($0.date) }, false)
        }
        if q.contains("this week") {
            if let interval = cal.dateInterval(of: .weekOfYear, for: now) {
                return (docs.filter { interval.contains($0.date) }, false)
            }
            return (docs.filter { $0.date >= now.addingTimeInterval(-86_400 * 7) }, false)
        }
        if q.contains("past week") || q.contains("past 7 days") {
            return (docs.filter { $0.date >= now.addingTimeInterval(-86_400 * 7) }, false)
        }
        if q.contains("last week") {
            if let thisWeek = cal.dateInterval(of: .weekOfYear, for: now),
               let prevWeekStart = cal.date(byAdding: .weekOfYear, value: -1, to: thisWeek.start) {
                let prevInterval = DateInterval(start: prevWeekStart, end: thisWeek.start)
                return (docs.filter { prevInterval.contains($0.date) }, false)
            }
            return (docs.filter { $0.date >= now.addingTimeInterval(-86_400 * 14) && $0.date < now.addingTimeInterval(-86_400 * 7) }, false)
        }
        if q.contains("this month") {
            if let interval = cal.dateInterval(of: .month, for: now) {
                return (docs.filter { interval.contains($0.date) }, false)
            }
            return (docs.filter { $0.date >= now.addingTimeInterval(-86_400 * 30) }, false)
        }
        if q.contains("past month") {
            return (docs.filter { $0.date >= now.addingTimeInterval(-86_400 * 30) }, false)
        }
        return (docs, false)
    }

    nonisolated private static func rankDocs(_ docs: [SearchRecording], query: String, priorSourceIDs: [String] = []) -> [SearchRecording] {
        let (windowed, singularLatest) = applyQueryTimeWindow(docs, query: query)
        let terms = query.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count >= 3 && !stopWords.contains($0) }
        if singularLatest {
            if !terms.isEmpty {
                let matched = windowed.filter { doc in
                    terms.contains { matchesTerm(doc.titleLower, term: $0) || matchesTerm(doc.lower, term: $0) }
                }
                return Array(matched.prefix(1))
            }
            return Array(windowed.prefix(1))
        }
        // Broad summary / temporal query (no specific topic/entity terms): inspect the windowed recordings.
        guard !terms.isEmpty else { return windowed }
        var scored: [(doc: SearchRecording, score: Double)] = []
        scored.reserveCapacity(windowed.count)
        for doc in windowed {
            var s = 0.0
            for t in terms {
                if matchesTerm(doc.titleLower, term: t) { s += 3 }
                else if matchesTerm(doc.lower, term: t) { s += 1.5 }
            }
            if s > 0 { scored.append((doc, s)) }
        }
        if scored.isEmpty {
            // For follow-up turns in an active conversation, fall back ONLY to recordings already cited in the prior turn.
            if !priorSourceIDs.isEmpty {
                let allowed = Set(priorSourceIDs)
                return windowed.filter { allowed.contains($0.id) }
            }
            // Specific factual query with zero matching recordings: never feed unrelated recordings to the LLM.
            return []
        }
        scored.sort { a, b in
            if a.score != b.score { return a.score > b.score }
            return a.doc.date > b.doc.date
        }
        return scored.map(\.doc)
    }

    nonisolated private static func filterAndRank(
        _ pool: [SearchRecording],
        timeframe: Timeframe,
        sidebarFilter: String,
        selectedTag: String? = nil,
        query: String = "",
        priorSourceIDs: [String] = []
    ) -> [SearchRecording] {
        var filtered = pool
        if timeframe == .last {
            filtered = Array(pool.prefix(1))
        } else if let sec = timeframe.seconds {
            let cutoff = Date().addingTimeInterval(-sec)
            filtered = pool.filter { $0.date >= cutoff }
        }
        if let tag = selectedTag, !tag.isEmpty {
            filtered = filtered.filter { $0.tag?.caseInsensitiveCompare(tag) == .orderedSame }
        }
        let sf = sidebarFilter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !sf.isEmpty {
            filtered = filtered.filter {
                $0.titleLower.contains(sf)
                || $0.lower.contains(sf)
                || $0.dtStr.lowercased().contains(sf)
                || ($0.tag?.lowercased().contains(sf) == true)
            }
        }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? filtered : rankDocs(filtered, query: trimmed, priorSourceIDs: priorSourceIDs)
    }

    nonisolated private static func buildSuggestions(from docs: [SearchRecording]) -> [(icon: String, label: String, prompt: String)] {
        var out: [(String, String, String)] = [
            ("checklist", "Action items this week", "What action items came up this week?"),
        ]
        // Pick up to 2 distinct, named recent meetings for contextual one-tap prompts.
        let named = docs.filter { doc in
            let t = doc.title.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.count >= 6 && t != doc.dtStr && !t.hasPrefix("Recording")
        }
        var used: Set<String> = []
        for doc in named {
            let short = shortenTopic(doc.title)
            guard !short.isEmpty, used.insert(short.lowercased()).inserted else { continue }
            if out.count == 1 {
                out.append(("sparkles", "Summarize \(short)", "Summarize my meeting about \(doc.title)"))
            } else if out.count == 2 {
                out.append(("arrow.turn.down.right", "Follow-ups: \(short)", "What were the key decisions and follow-ups from \(doc.title)?"))
                break
            }
        }
        if out.count < 2 {
            out.append(("sparkles", "Summarize my last call", "Summarize my last call"))
        }
        if out.count < 3 {
            out.append(("calendar", "Who did I meet this week?", "Who did I meet this week?"))
        }
        return out
    }

    nonisolated private static func shortenTopic(_ title: String) -> String {
        let words = title.split(whereSeparator: \.isWhitespace).map(String.init)
        let clipped = words.prefix(4).joined(separator: " ")
        return clipped.count > 28 ? String(clipped.prefix(27)) + "…" : clipped
    }

    nonisolated private static func groupByDate(_ items: [SearchRecording]) -> [SearchSection] {
        let cal = Calendar.current
        let weekAgo = Date.now.addingTimeInterval(-86_400 * 7)
        var today: [SearchRecording] = [], yesterday: [SearchRecording] = [], week: [SearchRecording] = [], earlier: [SearchRecording] = []
        for r in items {
            if cal.isDateInToday(r.date) { today.append(r) }
            else if cal.isDateInYesterday(r.date) { yesterday.append(r) }
            else if r.date >= weekAgo { week.append(r) }
            else { earlier.append(r) }
        }
        return [("Today", today), ("Yesterday", yesterday), ("This Week", week), ("Earlier", earlier)]
            .compactMap { $0.1.isEmpty ? nil : SearchSection(title: $0.0, items: $0.1) }
    }

    func applyFilter(debounced: Bool = false) {
        filterTask?.cancel()
        let pool = allDocs
        let tf = timeframe
        let sf = sidebarFilter
        let tagFilter = selectedTagFilter
        filterTask = Task {
            if debounced {
                try? await Task.sleep(for: .milliseconds(120))
                if Task.isCancelled { return }
            }
            let result = await Task.detached(priority: .userInitiated) { () -> ([SearchRecording], [SearchSection]) in
                let out = Self.filterAndRank(pool, timeframe: tf, sidebarFilter: sf, selectedTag: tagFilter)
                return (out, Self.groupByDate(out))
            }.value
            if Task.isCancelled { return }
            self.recordings = result.0
            self.sections = result.1
        }
    }

    func recordings(for ids: [String]) -> [SearchRecording] {
        guard !ids.isEmpty else { return [] }
        let byID = Dictionary(uniqueKeysWithValues: allDocs.map { ($0.id, $0) })
        return ids.compactMap { byID[$0] }
    }

    private func updateReply(id: UUID, _ mutate: (inout ChatEntry) -> Void) {
        guard let idx = messages.firstIndex(where: { $0.id == id }) else { return }
        mutate(&messages[idx])
    }

    func submitQuery(_ override: String? = nil) {
        let q = (override ?? query).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        askTask?.cancel()
        query = ""
        selected = nil

        let askID = UUID()
        activeAskID = askID
        let scopedID = activeScopedRecordingID
        let scopedTitle = activeScopedRecordingTitle
        messages.append(ChatEntry(role: "user", content: q, timeframe: scopedTitle ?? timeframe.rawValue))
        let reply = ChatEntry(role: "assistant", content: "", timeframe: nil, meta: nil, streaming: true)
        let replyID = reply.id
        messages.append(reply)
        isAsking = true

        let pool = allDocs
        let tf = timeframe
        let sf = sidebarFilter
        let activeTag = selectedTagFilter
        let tfLabel = timeframe.rawValue
        let priorSourceIDs = messages.dropLast(2).last(where: { $0.role == "assistant" && !$0.sourceIDs.isEmpty })?.sourceIDs ?? []

        askTask = Task {
            defer {
                if self.activeAskID == askID { self.isAsking = false }
            }
            let t0 = Date()
            let chosen: [SearchRecording]
            if let sid = scopedID {
                chosen = pool.filter { $0.id == sid }
            } else {
                chosen = await Task.detached(priority: .userInitiated) {
                    Array(Self.filterAndRank(pool, timeframe: tf, sidebarFilter: sf, selectedTag: activeTag, query: q, priorSourceIDs: priorSourceIDs).prefix(5))
                }.value
            }
            if Task.isCancelled || self.activeAskID != askID { return }
            guard !chosen.isEmpty else {
                let sec = String(format: "%.2fs", Date().timeIntervalSince(t0))
                updateReply(id: replyID) {
                    $0.content = scopedTitle != nil
                        ? "This recording is no longer available on disk."
                        : (pool.isEmpty ? "No recordings found in timeframe \(tfLabel)." : OnDeviceTranscriptQA.insufficientInfoMessage)
                    $0.meta = "\(sec) · No matching recordings · On-Device AI"
                    $0.sourceIDs = []
                    $0.streaming = false
                }
                syncActiveThread()
                return
            }
            let priorTurns = messages.dropLast(2).suffix(4).map { m in
                "\(m.role == "user" ? "User" : "Assistant"): \(String(m.content.prefix(400)))"
            }.joined(separator: "\n")
            let historyBlock = priorTurns.isEmpty ? "" : "PRIOR CONVERSATION:\n\(priorTurns)\n\n"

            let ctx: String
            if scopedID != nil, let doc = chosen.first,
               let scanned = await OnDeviceTranscriptQA.extractRelevantNotesFromLongTranscript(
                fullText: doc.text,
                title: doc.title,
                question: q,
                historyBlock: historyBlock
               ) {
                if scanned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let sec = String(format: "%.2fs", Date().timeIntervalSince(t0))
                    updateReply(id: replyID) {
                        $0.content = OnDeviceTranscriptQA.insufficientInfoMessage
                        $0.meta = "\(sec) · No matching details · On-Device AI"
                        $0.sourceIDs = []
                        $0.streaming = false
                    }
                    syncActiveThread()
                    return
                }
                ctx = "=== \(doc.dtStr) — \(doc.title) [Full-Transcript Scan] ===\n\(String(scanned.prefix(8_500)))"
            } else {
                let terms = q.lowercased()
                    .components(separatedBy: CharacterSet.alphanumerics.inverted)
                    .filter { $0.count >= 3 && !Self.stopWords.contains($0) }
                let perBudget = max(1000, 8_500 / max(1, chosen.count))
                ctx = chosen.map { doc -> String in
                    let excerpt: String
                    if doc.text.count > perBudget, let match = terms.compactMap({ doc.text.range(of: $0, options: .caseInsensitive) }).first {
                        let dist = doc.text.distance(from: doc.text.startIndex, to: match.lowerBound)
                        let off = max(0, dist - perBudget / 3)
                        let start = doc.text.index(doc.text.startIndex, offsetBy: off)
                        let end = doc.text.index(start, offsetBy: min(perBudget, doc.text.distance(from: start, to: doc.text.endIndex)))
                        excerpt = (off > 0 ? "…" : "") + String(doc.text[start..<end])
                    } else {
                        excerpt = String(doc.text.prefix(perBudget))
                    }
                    return "=== \(doc.dtStr) — \(doc.title) ===\n\(excerpt)"
                }.joined(separator: "\n\n")
            }
            if Task.isCancelled || self.activeAskID != askID { return }

            #if canImport(FoundationModels)
            if #available(macOS 26.0, *) {
                let model = SystemLanguageModel(guardrails: .permissiveContentTransformations)
                if model.isAvailable {
                    do {
                        let today = Date.now.formatted(date: .complete, time: .shortened)
                        let session = LanguageModelSession(model: model, instructions: """
                            You are a strict, evidence-grounded on-device search assistant over the user's recorded call transcripts and notes.
                            Today is \(today). Recordings are listed newest first.

                            STRICT GROUNDING RULES (accuracy and user trust always take precedence over answering):
                            1. Answer ONLY using facts explicitly stated in the provided recordings. Never guess, extrapolate, or use outside knowledge.
                            2. If the provided recordings do NOT contain enough relevant information to answer the question, respond ONLY with:
                               "\(OnDeviceTranscriptQA.insufficientInfoMessage)"
                               Do NOT cite any recording when there is insufficient information.
                            3. If the recordings only partially answer the question, share only the supported facts and explicitly state what information could not be found in the recordings.
                            4. For every supported fact, cite the exact recording title and date/time from its header. Never cite a recording that does not directly support the statement.
                            5. Account for minor speech-to-text spelling variations, but never invent names, numbers, dates, or claims not present in the text.
                            """)
                        let scopeHeader = scopedTitle != nil
                            ? "SINGLE RECORDING (scoped strictly to \(scopedTitle!)):"
                            : "RECORDINGS (\(tfLabel), \(chosen.count) files):"
                        let prompt = "\(historyBlock)\(scopeHeader)\n\(ctx)\n\nQUESTION: \(q)"
                        var lastUIUpdate = Date.distantPast
                        var latestText = ""
                        for try await snap in session.streamResponse(to: prompt, options: GenerationOptions(sampling: .greedy)) {
                            if Task.isCancelled || self.activeAskID != askID { return }
                            latestText = snap.content
                            let now = Date()
                            if now.timeIntervalSince(lastUIUpdate) >= 0.08 {
                                lastUIUpdate = now
                                updateReply(id: replyID) { $0.content = latestText }
                            }
                        }
                        if Task.isCancelled || self.activeAskID != askID { return }
                        let sec = String(format: "%.2fs", Date().timeIntervalSince(t0))
                        let candidates = chosen.map {
                            InlineSourceMatcher.Candidate(id: $0.id, title: $0.title, date: $0.date, dateLabel: $0.dtStr)
                        }
                        let citedIDs = InlineSourceMatcher.citedIDs(in: latestText, candidates: candidates)
                        let isAbstention = OnDeviceTranscriptQA.isPureAbstention(latestText, citedCount: citedIDs.count)

                        let verifiedSourceIDs: [String]
                        let scopeMeta: String
                        if isAbstention {
                            verifiedSourceIDs = []
                            scopeMeta = "No matching sources"
                        } else if !citedIDs.isEmpty {
                            verifiedSourceIDs = citedIDs
                            scopeMeta = scopedTitle != nil
                                ? "Scoped to: \(scopedTitle!)"
                                : "\(citedIDs.count) \(citedIDs.count == 1 ? "recording" : "recordings")"
                        } else if scopedID != nil || chosen.count == 1 {
                            verifiedSourceIDs = chosen.map(\.id)
                            scopeMeta = scopedTitle != nil ? "Scoped to: \(scopedTitle!)" : "1 recording"
                        } else {
                            verifiedSourceIDs = []
                            scopeMeta = "\(chosen.count) recordings reviewed"
                        }

                        let finalText = latestText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            ? OnDeviceTranscriptQA.insufficientInfoMessage
                            : latestText
                        updateReply(id: replyID) {
                            $0.content = finalText
                            $0.meta = "\(sec) · \(scopeMeta) · On-Device AI"
                            $0.sourceIDs = verifiedSourceIDs
                            $0.streaming = false
                        }
                        syncActiveThread()
                        return
                    } catch {
                        if Task.isCancelled || self.activeAskID != askID { return }
                        let msg: String
                        if case LanguageModelSession.GenerationError.guardrailViolation = error {
                            let excerpt = chosen.first.map { "**\($0.title)** (\($0.dtStr))\n\n\(String($0.text.prefix(600)))" } ?? ""
                            msg = "Apple's on-device safety filter flagged words in this transcript. Here is the direct excerpt:\n\n\(excerpt)"
                        } else {
                            msg = "Error: \(error.localizedDescription)"
                        }
                        updateReply(id: replyID) {
                            $0.content = msg
                            $0.streaming = false
                        }
                        syncActiveThread()
                        return
                    }
                }
            }
            #endif
            updateReply(id: replyID) {
                $0.content = "Apple FoundationModels is unavailable on this Mac."
                $0.streaming = false
            }
            syncActiveThread()
        }
    }

    func stopAsking() {
        askTask?.cancel()
        askTask = nil
        activeAskID = nil
        isAsking = false
        for i in messages.indices where messages[i].streaming {
            messages[i].streaming = false
            if messages[i].content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                messages[i].content = "_Stopped._"
            } else {
                messages[i].meta = "Stopped"
            }
        }
        syncActiveThread()
    }

    func clearChat() {
        askTask?.cancel()
        activeAskID = nil
        activeThreadID = nil
        activeScopedRecordingID = nil
        activeScopedRecordingTitle = nil
        isAsking = false
        messages = []
        selected = nil
        applyFilter()
    }
}

// MARK: - Window Controller

@MainActor
@Observable
final class NativeSearchWindowController: NSObject, NSWindowDelegate {
    static let shared = NativeSearchWindowController()
    private var window: NSWindow?
    var currentWindow: NSWindow? { window }
    private(set) var isOpen: Bool = false

    func toggle() {
        if let w = window, w.isVisible, NSApp.isActive {
            close()
            return
        }
        show()
    }

    /// Toggles the main Recall window regardless of app activation state (used by the floating overlay button).
    func toggleWindow() {
        if let w = window, w.isVisible {
            close()
            return
        }
        show()
    }

    func close() {
        window?.orderOut(nil)
        isOpen = false
        RecorderStore.shared.overlay.setFloating(true)
    }

    func windowWillClose(_ notification: Notification) {
        isOpen = false
        RecorderStore.shared.overlay.setFloating(true)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        RecorderStore.shared.overlay.setFloating(false)
    }

    func windowDidBecomeMain(_ notification: Notification) {
        RecorderStore.shared.overlay.setFloating(false)
    }

    func show(selectingDirectory dir: URL? = nil) {
        isOpen = true
        RecorderStore.shared.overlay.setFloating(false)
        if let w = window {
            w.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            if let dir {
                NativeSearchStore.shared.selectRecording(inDirectory: dir)
            } else {
                NativeSearchStore.shared.focusComposerTrigger += 1
            }
            NativeSearchStore.shared.reload()
            return
        }
        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1180, height: 740),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        w.title = "Imagine Recall"
        w.titleVisibility = .hidden
        w.titlebarAppearsTransparent = true
        w.isMovableByWindowBackground = false
        w.minSize = NSSize(width: 780, height: 500)
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.center()
        w.contentView = NSHostingView(rootView: NativeSearchView(store: NativeSearchStore.shared))
        self.window = w
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if let dir {
            NativeSearchStore.shared.selectRecording(inDirectory: dir)
        } else {
            NativeSearchStore.shared.focusComposerTrigger += 1
        }
        NativeSearchStore.shared.reload()
    }
}

// MARK: - Unified Delete Confirmation

@MainActor
enum RecallDeleteConfirmation {
    enum ItemKind {
        case chat(title: String)
        case recording(title: String)

        var alertTitle: String {
            switch self {
            case .chat: return "Delete Chat?"
            case .recording: return "Delete Recording?"
            }
        }

        var alertMessage: String {
            switch self {
            case .chat(let title):
                return "This will permanently delete \"\(title)\". Are you sure you want to continue?"
            case .recording(let title):
                return "This will permanently delete \"\(title)\". Are you sure you want to continue?"
            }
        }
    }

    static func confirm(_ kind: ItemKind, in window: NSWindow? = nil, onConfirm: @escaping @MainActor () -> Void) {
        if AppSettings.skipDeleteConfirmation {
            onConfirm()
            return
        }

        let targetWindow = [window, NSApp.keyWindow, NativeSearchWindowController.shared.currentWindow]
            .compactMap { $0 }
            .first(where: \.isVisible)
        if let w = targetWindow, w.attachedSheet != nil {
            return
        }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = kind.alertTitle
        alert.informativeText = kind.alertMessage
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Don’t ask me again"

        let deleteButton = alert.addButton(withTitle: "Delete")
        deleteButton.hasDestructiveAction = true

        let cancelButton = alert.addButton(withTitle: "Cancel")

        // AppKit's NSAlert.layout() clears keyEquivalent="\r" on buttons with hasDestructiveAction=true.
        // Re-assert default button & focus after layout, and guard Return/Enter/Escape on the alert window.
        let applyKeyboardDefaults = {
            deleteButton.keyEquivalent = "\r"
            cancelButton.keyEquivalent = "\u{1b}"
            alert.window.defaultButtonCell = deleteButton.cell as? NSButtonCell
            alert.window.makeFirstResponder(deleteButton)
        }
        alert.layout()
        applyKeyboardDefaults()

        var keyMonitor: Any?
        let removeMonitor = {
            if let monitor = keyMonitor {
                NSEvent.removeMonitor(monitor)
                keyMonitor = nil
            }
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak alertWindow = alert.window, weak deleteButton, weak cancelButton] event in
            guard let alertWindow, event.window === alertWindow else { return event }
            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            guard mods.isEmpty else { return event }
            if event.keyCode == 36 || event.keyCode == 76 { // Return or Numpad Enter
                if let cancelButton, alertWindow.firstResponder === cancelButton {
                    cancelButton.performClick(nil)
                } else {
                    deleteButton?.performClick(nil)
                }
                return nil
            }
            if event.keyCode == 53 { // Escape
                cancelButton?.performClick(nil)
                return nil
            }
            return event
        }

        let handleResponse: @MainActor (NSApplication.ModalResponse) -> Void = { response in
            removeMonitor()
            guard response == .alertFirstButtonReturn else { return }
            if alert.suppressionButton?.state == .on {
                AppSettings.skipDeleteConfirmation = true
            }
            onConfirm()
        }

        if let w = targetWindow {
            if w is NSPanel {
                NSApp.activate(ignoringOtherApps: true)
            }
            alert.beginSheetModal(for: w) { response in
                Task { @MainActor in
                    handleResponse(response)
                }
            }
            DispatchQueue.main.async {
                applyKeyboardDefaults()
            }
        } else {
            DispatchQueue.main.async {
                applyKeyboardDefaults()
            }
            handleResponse(alert.runModal())
        }
    }
}

private struct WorkspaceDeleteButton: View {
    let help: String
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "trash")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.red)
                .frame(width: 26, height: 26)
                .background(
                    Color.red.opacity(isHovered ? 0.16 : 0.09),
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                )
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(help)
    }
}

private struct UtilityIconButton: View {
    let systemImage: String
    let help: String
    var foreground: Color = .primary
    var tint: Color? = nil
    var disabled: Bool = false
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(disabled ? foreground.opacity(0.35) : foreground)
                .frame(width: 26, height: 26)
                .background(
                    (tint ?? Color.primary).opacity(isHovered && !disabled ? (tint != nil ? 0.18 : 0.11) : (tint != nil ? 0.11 : 0.06)),
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                )
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .onHover { isHovered = $0 }
        .help(help)
    }
}

private struct SummaryPromptEditorPopover: View {
    let onCancel: () -> Void
    let onSave: (_ prompt: String, _ regenerate: Bool) -> Void
    @State private var draftPrompt: String

    init(
        initialPrompt: String,
        onCancel: @escaping () -> Void,
        onSave: @escaping (_ prompt: String, _ regenerate: Bool) -> Void
    ) {
        self.onCancel = onCancel
        self.onSave = onSave
        let seed = initialPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        _draftPrompt = State(initialValue: seed.isEmpty ? MeetingSummaryGenerator.defaultPrompt : seed)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Edit Summary Prompt")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Button("Reset to Default") {
                    draftPrompt = MeetingSummaryGenerator.defaultPrompt
                    MeetingSummaryGenerator.saveCustomPrompt("")
                }
                .buttonStyle(.plain)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.secondary)
                .help("Restore the default summary prompt")
            }

            Text("Review or customize how on-device AI structures your meeting notes.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)

            TextEditor(text: $draftPrompt)
                .font(.system(size: 12))
                .scrollContentBackground(.hidden)
                .padding(6)
                .frame(width: 440, height: 280)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.primary.opacity(0.04))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.1), lineWidth: 1)
                        )
                )

            HStack(spacing: 8) {
                Spacer()
                Button("Cancel") {
                    onCancel()
                }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)

                Button("Save") {
                    onSave(draftPrompt, false)
                }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.primary)
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 7, style: .continuous))

                Button("Save & Regenerate") {
                    onSave(draftPrompt, true)
                }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.imagineAccent, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
        }
        .padding(14)
        .onAppear {
            if draftPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                draftPrompt = MeetingSummaryGenerator.activePrompt
            }
        }
    }
}

private struct SidebarHeaderActionButton: View {
    let systemImage: String
    let help: String
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(isHovered ? Color.primary : Color.secondary)
                .frame(width: 26, height: 26)
                .background(
                    Color.primary.opacity(isHovered ? 0.10 : 0.05),
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(help)
    }
}

// MARK: - Main Workspace View

struct NativeSearchView: View {
    @Bindable var store: NativeSearchStore
    @FocusState private var searchFocused: Bool
    @Namespace private var tfNamespace
    @State private var showPhilosophy = false
    @State private var hoverOnDevice = false
    @State private var hoverHome = false
    @State private var deleteKeyMonitor: Any?
    @State private var showDatePicker = false
    @State private var pickedDate: Date = .now
    @State private var showTagFilter = false
    @State private var chatFilter: String = ""

    private struct ChatSection: Identifiable {
        var id: String { title }
        let title: String
        let items: [ChatThread]
    }

    private var groupedChatSections: [ChatSection] {
        let threads = filteredThreads
        let cal = Calendar.current
        let weekAgo = Date.now.addingTimeInterval(-86_400 * 7)
        var today: [ChatThread] = [], yesterday: [ChatThread] = [], week: [ChatThread] = [], earlier: [ChatThread] = []
        for t in threads {
            if cal.isDateInToday(t.updatedAt) { today.append(t) }
            else if cal.isDateInYesterday(t.updatedAt) { yesterday.append(t) }
            else if t.updatedAt >= weekAgo { week.append(t) }
            else { earlier.append(t) }
        }
        return [("Today", today), ("Yesterday", yesterday), ("This Week", week), ("Earlier", earlier)]
            .compactMap { $0.1.isEmpty ? nil : ChatSection(title: $0.0, items: $0.1) }
    }

    private var filteredThreads: [ChatThread] {
        let q = chatFilter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return store.threads }
        return store.threads.filter { thread in
            if thread.title.lowercased().contains(q) { return true }
            if let scoped = thread.scopedRecordingTitle?.lowercased(), scoped.contains(q) { return true }
            return thread.messages.contains { $0.content.lowercased().contains(q) }
        }
    }

    var body: some View {
        HSplitView {
            // Collapsible Left Chats Rail (symmetric 224pt default width; center workspace gets priority)
            if store.showChatHistory {
                chatHistorySidebar
                    .frame(minWidth: 204, idealWidth: 224, maxWidth: 280, maxHeight: .infinity)
                    .layoutPriority(0)
            }

            // Center / Main Stage
            VStack(spacing: 0) {
                topBar
                Divider().opacity(0.6)

                if let rec = store.selected {
                    NativeRecordingDetailView(recording: rec) {
                        withAnimation(.easeOut(duration: 0.16)) {
                            store.selected = nil
                            searchFocused = true
                        }
                    }
                    .transition(.opacity)
                } else if store.messages.isEmpty {
                    emptyChatHero
                        .transition(.opacity)
                } else {
                    VStack(spacing: 0) {
                        chatStage
                        composerBar
                            .padding(.top, 4)
                            .padding(.bottom, 16)
                    }
                    .transition(.opacity)
                }
            }
            .frame(minWidth: 540, idealWidth: 732, maxWidth: .infinity, maxHeight: .infinity)
            .layoutPriority(1)
            .background(Color(nsColor: .windowBackgroundColor))
            .background {
                Button("") {
                    withAnimation(.easeOut(duration: 0.15)) {
                        store.clearChat()
                        searchFocused = true
                    }
                }
                .keyboardShortcut("n", modifiers: .option)
                .hidden()
            }

            // Right Resizable Recordings Sidebar (symmetric 224pt default width with Left Chats Panel)
            sidebar
                .frame(minWidth: 204, idealWidth: 224, maxWidth: 280, maxHeight: .infinity)
                .layoutPriority(0)
        }
        .ignoresSafeArea(.container, edges: .top)
        .onAppear {
            searchFocused = true
            installDeleteKeyMonitor()
        }
        .onDisappear {
            removeDeleteKeyMonitor()
        }
        .onChange(of: store.focusComposerTrigger) { _, _ in
            if store.selected == nil {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                    searchFocused = true
                }
            }
        }
        .sheet(isPresented: $showPhilosophy) {
            MacDataSovereigntySheet()
        }
    }

    private func installDeleteKeyMonitor() {
        removeDeleteKeyMonitor()
        deleteKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let code = event.keyCode
            guard code == 51 || code == 117 else { return event } // Backspace or Forward Delete
            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            guard mods.isEmpty || mods == .command else { return event }
            guard !showPhilosophy, !showDatePicker, !showTagFilter else {
                return event
            }
            guard let win = event.window,
                  win === NativeSearchWindowController.shared.currentWindow,
                  win.attachedSheet == nil else {
                return event
            }
            if let responder = win.firstResponder,
               (responder is NSTextView || responder is NSTextField) {
                return event
            }
            if let rec = store.selected {
                RecallDeleteConfirmation.confirm(.recording(title: rec.title), in: win) {
                    store.deleteRecording(rec)
                }
                return nil
            }
            if let tid = store.activeThreadID,
               let thread = store.threads.first(where: { $0.id == tid }) {
                RecallDeleteConfirmation.confirm(.chat(title: thread.title), in: win) {
                    store.deleteThread(thread)
                }
                return nil
            }
            return event
        }
    }

    private func removeDeleteKeyMonitor() {
        if let monitor = deleteKeyMonitor {
            NSEvent.removeMonitor(monitor)
            deleteKeyMonitor = nil
        }
    }

    private var catHomeButton: some View {
        Button {
            withAnimation(.easeOut(duration: 0.16)) {
                store.selected = nil
                store.clearChat()
                searchFocused = true
            }
        } label: {
            CatMarkView(size: 22)
                .foregroundStyle(.primary)
                .frame(width: 28, height: 28)
                .background(
                    hoverHome ? Color.primary.opacity(0.08) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                )
                .scaleEffect(hoverHome ? 1.05 : 1.0)
                .animation(.easeOut(duration: 0.14), value: hoverHome)
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            hoverHome = hovering
        }
        .help("Imagine Recall Home (New Ask)")
    }

    // MARK: Left Chat History Sidebar

    private var chatHistorySidebar: some View {
        let threads = filteredThreads
        return VStack(spacing: 0) {
            HStack(spacing: 7) {
                Spacer().frame(width: 68)
                Text("Chats")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text("\(threads.count)")
                    .font(.caption.weight(.medium).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Color.primary.opacity(0.07), in: Capsule())
                Spacer()
                SidebarHeaderActionButton(systemImage: "square.and.pencil", help: "New Chat (⌥N)") {
                    withAnimation(.easeOut(duration: 0.15)) {
                        store.clearChat()
                        searchFocused = true
                    }
                }
            }
            .padding(.trailing, 14)
            .padding(.top, 11)
            .padding(.bottom, 10)
            .frame(height: 48)

            Divider().opacity(0.6)

            // Chats search field matching the Recordings sidebar search field
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .frame(width: 18, height: 20)

                TextField("Search chats…", text: $chatFilter)
                    .textFieldStyle(.plain)
                    .font(.callout)

                if !chatFilter.isEmpty {
                    Button {
                        chatFilter = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 10)

            Divider().opacity(0.6)

            let sections = groupedChatSections
            if sections.isEmpty {
                let isFiltered = !chatFilter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                VStack(spacing: 6) {
                    Text(isFiltered ? "No matching chats" : "No past chats")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text(isFiltered ? "Try a different keyword." : "Your conversations will appear here.")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                    if isFiltered {
                        Button("Clear Search") {
                            chatFilter = ""
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .padding(.top, 4)
                    }
                }
                .padding(.top, 44)
                .padding(.horizontal, 16)
                Spacer()
            } else {
                List(selection: Binding(
                    get: { store.activeThreadID },
                    set: { newID in
                        if let id = newID, let t = store.threads.first(where: { $0.id == id }) {
                            store.selectThread(t)
                        }
                    }
                )) {
                    ForEach(sections) { section in
                        Section(section.title) {
                            ForEach(section.items) { thread in
                                SidebarChatRow(thread: thread)
                                    .tag(thread.id)
                                    .listRowInsets(EdgeInsets(top: 3, leading: 10, bottom: 3, trailing: 10))
                                    .contextMenu {
                                        Button("Delete Chat", role: .destructive) {
                                            RecallDeleteConfirmation.confirm(.chat(title: thread.title)) {
                                                store.deleteThread(thread)
                                            }
                                        }
                                    }
                            }
                        }
                    }
                }
                .listStyle(.sidebar)
                .scrollContentBackground(.hidden)
                .contentMargins(.top, 6, for: .scrollContent)
            }
        }
        .background(.ultraThinMaterial)
    }

    // MARK: Top Titlebar Strip (clears macOS traffic lights cleanly)

    private var topBar: some View {
        HStack(spacing: 10) {
            if !store.showChatHistory {
                Spacer().frame(width: 70)
            }

            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    store.showChatHistory.toggle()
                }
            } label: {
                Image(systemName: "sidebar.left")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(store.showChatHistory ? Color.imagineAccent : Color.secondary)
                    .frame(width: 26, height: 26)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)
            .help(store.showChatHistory ? "Hide Chat History" : "Show Chat History")
            .padding(.leading, store.showChatHistory ? 12 : 0)

            catHomeButton

            // Custom animated segmented timeframe control
            HStack(spacing: 2) {
                ForEach(NativeSearchStore.Timeframe.allCases) { tf in
                    let active = store.timeframe == tf
                    Button {
                        withAnimation(.spring(response: 0.24, dampingFraction: 0.82)) {
                            store.timeframe = tf
                            store.applyFilter()
                        }
                    } label: {
                        Text(tf.rawValue)
                            .font(.subheadline.weight(active ? .semibold : .regular))
                            .foregroundStyle(active ? Color.white : Color.secondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background {
                                if active {
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(Color.imagineAccent)
                                        .matchedGeometryEffect(id: "tf-pill", in: tfNamespace)
                                }
                            }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(2.5)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            Button {
                showDatePicker.toggle()
            } label: {
                Image(systemName: "calendar")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(showDatePicker ? Color.imagineAccent : Color.secondary)
                    .frame(width: 26, height: 26)
                    .background(
                        showDatePicker ? Color.imagineAccent.opacity(0.14) : Color.primary.opacity(0.06),
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                    )
            }
            .buttonStyle(.plain)
            .help("Jump to Date")
            .popover(isPresented: $showDatePicker, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Jump to Date")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                    DatePicker(
                        "Jump to Date",
                        selection: $pickedDate,
                        in: ...Date.now,
                        displayedComponents: .date
                    )
                    .datePickerStyle(.graphical)
                    .labelsHidden()
                    .onChange(of: pickedDate) { _, newDate in
                        showDatePicker = false
                        store.jumpToDate(newDate)
                    }
                }
                .padding(12)
            }

            Spacer()

            Button {
                showPhilosophy = true
            } label: {
                HStack(spacing: 6) {
                    Circle()
                        .fill(Color.green.opacity(0.85))
                        .frame(width: 6, height: 6)
                    Text("On-Device")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(hoverOnDevice ? .primary : .secondary)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Color.primary.opacity(hoverOnDevice ? 0.09 : 0.045), in: Capsule())
            }
            .buttonStyle(.plain)
            .onHover { hoverOnDevice = $0 }
            .help("Our Data Sovereignty Philosophy")

            if let rec = store.selected {
                WorkspaceDeleteButton(help: "Delete Recording") {
                    RecallDeleteConfirmation.confirm(.recording(title: rec.title)) {
                        withAnimation(.easeOut(duration: 0.15)) {
                            store.deleteRecording(rec)
                            searchFocused = true
                        }
                    }
                }
            } else if !store.messages.isEmpty || store.activeThreadID != nil {
                WorkspaceDeleteButton(help: "Delete Chat") {
                    if let tid = store.activeThreadID,
                       let thread = store.threads.first(where: { $0.id == tid }) {
                        RecallDeleteConfirmation.confirm(.chat(title: thread.title)) {
                            withAnimation(.easeOut(duration: 0.15)) {
                                store.deleteThread(thread)
                            }
                        }
                    } else {
                        RecallDeleteConfirmation.confirm(.chat(title: "this chat")) {
                            withAnimation(.easeOut(duration: 0.15)) {
                                store.clearChat()
                            }
                        }
                    }
                }
            }
        }
        .padding(.trailing, 16)
        .padding(.top, 11)
        .padding(.bottom, 10)
        .frame(height: 48)
    }

    // MARK: Claude / ChatGPT-Style Floating Composer

    private var composerBar: some View {
        let canSend = !store.isLoading && !store.isAsking && !store.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return VStack(spacing: 8) {
            HStack(alignment: .bottom, spacing: 10) {
                if store.isLoading {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Loading recordings index…")
                            .font(.system(size: 14))
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .padding(.vertical, 5)
                } else {
                    let placeholder = store.activeScopedRecordingTitle != nil
                        ? "Ask a follow-up about \(store.activeScopedRecordingTitle!)…"
                        : "Ask anything about your recordings…"
                    TextField(placeholder, text: $store.query, axis: .vertical)
                        .lineLimit(1...5)
                        .textFieldStyle(.plain)
                        .font(.system(size: 14.5))
                        .focused($searchFocused)
                        .onSubmit { store.submitQuery() }
                        .onKeyPress(.return, phases: .down) { press in
                            if press.modifiers.contains(.shift) {
                                return .ignored
                            }
                            if canSend {
                                store.submitQuery()
                            }
                            return .handled
                        }
                        .padding(.vertical, 4)
                }

                if store.isAsking {
                    Button {
                        store.stopAsking()
                    } label: {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(Color(nsColor: .windowBackgroundColor))
                            .frame(width: 30, height: 30)
                            .background(Color.primary, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.cancelAction)
                    .help("Stop generating (Esc)")
                } else {
                    Button {
                        store.submitQuery()
                    } label: {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(canSend ? Color.white : Color.secondary)
                            .frame(width: 30, height: 30)
                            .background(canSend ? Color.imagineAccent : Color.primary.opacity(0.08), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSend)
                    .animation(.easeInOut(duration: 0.14), value: canSend)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
                    .overlay(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .strokeBorder(
                                searchFocused ? Color.imagineAccent.opacity(0.55) : Color.primary.opacity(0.11),
                                lineWidth: searchFocused ? 1.25 : 1
                            )
                    )
                    .shadow(color: .black.opacity(0.12), radius: 14, y: 4)
            )
            .frame(maxWidth: 720)
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity)
    }

    // MARK: Chat Stage

    private var chatStage: some View {
        VStack(spacing: 0) {
            if let scopedTitle = store.activeScopedRecordingTitle {
                HStack(spacing: 8) {
                    Image(systemName: "waveform")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.imagineAccent)
                    Text("Scoped to recording:")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    Button {
                        store.openScopedRecording()
                    } label: {
                        Text(scopedTitle)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.imagineAccent)
                            .lineLimit(1)
                    }
                    .buttonStyle(.plain)
                    .help("Open this recording")
                    Spacer()
                    Button {
                        withAnimation(.easeOut(duration: 0.15)) {
                            store.clearChat()
                            searchFocused = true
                        }
                    } label: {
                        Text("Ask All")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.primary.opacity(0.06), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("Start a new chat across all recordings")
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 8)
                .background(Color.imagineAccent.opacity(0.08))
                Divider().opacity(0.5)
            }

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 24) {
                        ForEach(store.messages) { msg in
                            ChatBubbleView(
                                entry: msg,
                                sources: store.recordings(for: msg.sourceIDs),
                                onTapSource: { rec in store.selected = rec }
                            )
                                .id(msg.id)
                        }
                    }
                    .frame(maxWidth: 720, alignment: .leading)
                    .padding(.horizontal, 28)
                    .padding(.top, 24)
                    .padding(.bottom, 16)
                    .frame(maxWidth: .infinity)
                }
                .onChange(of: store.messages.last?.content) { _, _ in
                    if let last = store.messages.last {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }
        }
    }

    private var emptyChatHero: some View {
        VStack(spacing: 24) {
            Spacer()

            VStack(spacing: 12) {
                CatMarkView(size: 64)
                    .foregroundStyle(.primary)

                Text("What would you like to know?")
                    .font(.title.weight(.medium))
                Text("Private on-device search across \(store.recordings.count) \(store.recordings.count == 1 ? "recording" : "recordings").")
                    .font(.body)
                    .foregroundStyle(.secondary)
            }

            composerBar

            WordFlowLayout(horizontalSpacing: 8, verticalSpacing: 8) {
                ForEach(store.suggestedPrompts, id: \.label) { item in
                    SuggestedPromptPill(icon: item.icon, title: item.label) {
                        store.submitQuery(item.prompt)
                    }
                }
            }
            .frame(maxWidth: 680)
            .padding(.horizontal, 24)

            Spacer()
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Right Sidebar

    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("Recordings")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text("\(store.recordings.count)")
                    .font(.caption.weight(.medium).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Color.primary.opacity(0.07), in: Capsule())
                Spacer()
                SidebarHeaderActionButton(systemImage: "record.circle", help: "New Recording") {
                    RecorderStore.shared.openOverlayForNewRecording()
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 11)
            .padding(.bottom, 10)
            .frame(height: 48)

            Divider().opacity(0.6)

            // Recordings search field + trailing Tag Filter popover
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .frame(width: 18, height: 20)

                TextField("Search recordings…", text: $store.sidebarFilter)
                    .textFieldStyle(.plain)
                    .font(.callout)
                    .onChange(of: store.sidebarFilter) { _, _ in
                        store.applyFilter(debounced: true)
                    }

                if !store.sidebarFilter.isEmpty {
                    Button {
                        store.sidebarFilter = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    showTagFilter.toggle()
                } label: {
                    Image(systemName: "line.3.horizontal.decrease")
                        .font(.system(size: 11, weight: store.selectedTagFilter != nil ? .semibold : .regular))
                        .foregroundStyle(store.selectedTagFilter != nil ? Color.imagineAccent : Color.secondary)
                        .frame(width: 20, height: 20)
                        .background(
                            store.selectedTagFilter != nil ? Color.imagineAccent.opacity(0.14) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                        )
                }
                .buttonStyle(.plain)
                .help("Filter by Tag")
                .popover(isPresented: $showTagFilter, arrowEdge: .bottom) {
                    TagFilterPopover(store: store) {
                        showTagFilter = false
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, store.selectedTagFilter != nil ? 6 : 10)

            if let activeTag = store.selectedTagFilter {
                HStack(spacing: 5) {
                    Image(systemName: "tag.fill")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.imagineAccent)
                    Text(activeTag)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.imagineAccent)
                        .lineLimit(1)
                    Spacer()
                    Button {
                        store.selectedTagFilter = nil
                        store.applyFilter()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Clear Tag Filter")
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Color.imagineAccent.opacity(0.11), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
            }

            Divider().opacity(0.6)

            if store.sections.isEmpty {
                let isFiltered = !store.sidebarFilter.isEmpty || store.selectedTagFilter != nil || store.timeframe != .all
                VStack(spacing: 6) {
                    Text(isFiltered ? "No matching recordings" : "No recordings yet")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text(isFiltered ? "Try a different keyword, tag, or timeframe." : "Start a recording to see it here.")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                    if isFiltered {
                        let hasCriteriaFilter = store.selectedTagFilter != nil || store.timeframe != .all
                        Button(hasCriteriaFilter ? "Clear Filters" : "Clear Search") {
                            store.sidebarFilter = ""
                            store.selectedTagFilter = nil
                            store.timeframe = .all
                            store.applyFilter()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .padding(.top, 4)
                    }
                }
                .padding(.top, 44)
                .padding(.horizontal, 16)
                Spacer()
            } else {
            ScrollViewReader { proxy in
                List(selection: $store.selected) {
                    ForEach(store.sections) { section in
                        Section(section.title) {
                            ForEach(section.items) { rec in
                                SidebarRecordingRow(recording: rec)
                                    .id(rec.id)
                                    .tag(rec)
                                    .listRowInsets(EdgeInsets(top: 3, leading: 10, bottom: 3, trailing: 10))
                                    .contextMenu {
                                        if rec.hasAudio {
                                            Button {
                                                let recDir = rec.fileURL.deletingLastPathComponent()
                                                RecorderStore.shared.resumeRecording(
                                                    directory: recDir,
                                                    startedAt: rec.date,
                                                    hasVideo: rec.hasVideo
                                                )
                                            } label: {
                                                Label("Continue Recording", systemImage: "mic.badge.plus")
                                            }
                                        }
                                        Button {
                                            NSWorkspace.shared.activateFileViewerSelecting([rec.fileURL])
                                        } label: {
                                            Label("Reveal in Finder", systemImage: "folder")
                                        }
                                        Divider()
                                        Button(role: .destructive) {
                                            RecallDeleteConfirmation.confirm(.recording(title: rec.title)) {
                                                store.deleteRecording(rec)
                                            }
                                        } label: {
                                            Label("Delete Recording", systemImage: "trash")
                                        }
                                    }
                            }
                        }
                    }
                }
                .listStyle(.sidebar)
                .scrollContentBackground(.hidden)
                .contentMargins(.top, 6, for: .scrollContent)
                    .onChange(of: store.scrollToRecordingID) { _, newID in
                        guard let id = newID else { return }
                        withAnimation(.easeInOut(duration: 0.25)) {
                            proxy.scrollTo(id, anchor: .top)
                        }
                    }
                }
            }
        }
        .background(.ultraThinMaterial)
    }
}

// MARK: - Sidebar Rows (Mirrored Chats & Recordings Layout)

private struct SidebarChatRow: View {
    let thread: ChatThread

    private var previewText: String {
        let candidate = thread.messages.last(where: { $0.role == "assistant" && !$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })?.content
            ?? thread.messages.last?.content
            ?? ""
        let flat = candidate
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "#", with: "")
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return flat
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Text(thread.title)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                Spacer(minLength: 4)
                if thread.scopedRecordingTitle != nil {
                    Image(systemName: "waveform")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.imagineAccent)
                }
            }

            Text(thread.updatedAt.formatted(date: .abbreviated, time: .shortened))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(1)

            if !previewText.isEmpty && previewText != thread.title {
                Text(previewText)
                    .font(.footnote)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 4)
    }
}

private struct SidebarRecordingRow: View {
    let recording: SearchRecording

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Text(recording.title)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                Spacer(minLength: 4)
                if recording.hasVideo {
                    Image(systemName: "video.fill")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.imagineAccent)
                } else if recording.hasAudio {
                    Image(systemName: "waveform")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.imagineAccent)
                }
            }

            if recording.title != recording.dtStr || recording.insightsCount > 0 || (recording.tag?.isEmpty == false) {
                HStack(spacing: 6) {
                    if recording.title != recording.dtStr {
                        Text(recording.dtStr)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    if let tag = recording.tag, !tag.isEmpty {
                        Text(tag)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.imagineAccent)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.imagineAccent.opacity(0.12), in: Capsule())
                            .lineLimit(1)
                    }
                }
            }

            if !recording.preview.isEmpty && recording.preview != recording.title {
                Text(recording.preview)
                    .font(.footnote)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Chat Message Bubble

private struct CatMarkView: View {
    let size: CGFloat

    private static let cachedImage: NSImage? = {
        guard let url = Bundle.main.url(forResource: "CatMark", withExtension: "png"),
              let img = NSImage(contentsOf: url) else { return nil }
        img.isTemplate = true
        return img
    }()

    var body: some View {
        if let img = Self.cachedImage {
            Image(nsImage: img)
                .renderingMode(.template)
                .resizable()
                .interpolation(.none)
                .aspectRatio(contentMode: .fit)
                .frame(width: size, height: size)
        } else {
            Image(systemName: "sparkles")
                .font(.system(size: size * 0.65, weight: .medium))
                .frame(width: size, height: size)
        }
    }
}

private struct CatSpinnerView: View {
    @State private var spinning = false

    var body: some View {
        CatMarkView(size: 20)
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
    let entry: ChatEntry
    var sources: [SearchRecording] = []
    var onTapSource: ((SearchRecording) -> Void)? = nil
    @State private var copied = false

    var body: some View {
        if entry.role == "user" {
            HStack {
                Spacer(minLength: 90)
                Text(entry.content)
                    .font(.system(size: 14))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .fill(Color.primary.opacity(0.08))
                    )
            }
        } else {
            VStack(alignment: .leading, spacing: 10) {
                if entry.streaming && entry.content.isEmpty {
                    HStack(spacing: 8) {
                        CatSpinnerView()
                        Text("Searching recordings on-device…")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                } else if entry.streaming {
                    Text(entry.content)
                        .font(.system(size: 13.5))
                        .lineSpacing(5)
                        .textSelection(.enabled)
                } else {
                    MarkdownTextView(
                        markdown: entry.content,
                        sources: sources,
                        onTapSource: onTapSource
                    )
                }

                if entry.meta != nil || !entry.content.isEmpty {
                    HStack(spacing: 8) {
                        if let meta = entry.meta {
                            Text(meta)
                                .font(.system(size: 10.5).monospaced())
                                .foregroundStyle(.tertiary)
                        }
                        Spacer()
                        if !entry.content.isEmpty {
                            Button {
                                RichTextPasteboard.copyMarkdown(entry.content)
                                copied = true
                                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                            } label: {
                                Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(copied ? Color.imagineAccent : Color.secondary)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(Color.primary.opacity(0.05), in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.top, 2)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
                    )
                    .shadow(color: .black.opacity(0.04), radius: 6, y: 2)
            )
        }
    }
}

/// Renders multi-line Markdown cleanly with proper bullet indentation, inline recording links, and bold/code inline formatting.
private struct MarkdownTextView: View {
    let markdown: String
    var sources: [SearchRecording] = []
    var onTapSource: ((SearchRecording) -> Void)? = nil

    var body: some View {
        let lines = markdown.components(separatedBy: "\n")
        let sourceByID = Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0) })
        let mapped = InlineSourceMatcher.mapLines(
            markdown,
            candidates: sources.map { .init(id: $0.id, title: $0.title, date: $0.date, dateLabel: $0.dtStr) }
        )
        let unmatchedSources = mapped.unmatchedIDs.compactMap { sourceByID[$0] }

        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(lines.enumerated()), id: \.offset) { idx, rawLine in
                let line = rawLine.trimmingCharacters(in: .whitespaces)
                let lineSources = idx < mapped.lineMatches.count
                    ? mapped.lineMatches[idx].compactMap { sourceByID[$0] }
                    : []

                if line.isEmpty {
                    Spacer().frame(height: 2)
                } else if line.hasPrefix("- ") || line.hasPrefix("* ") {
                    let leadingSpaces = rawLine.prefix { $0 == " " || $0 == "\t" }.count
                    let isNested = leadingSpaces >= 2
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(isNested ? "◦" : "•")
                            .font(isNested ? .callout.weight(.medium) : .body.weight(.semibold))
                            .foregroundStyle(isNested ? Color.secondary : Color.imagineAccent)
                        VStack(alignment: .leading, spacing: 5) {
                            inlineMarkdown(String(line.dropFirst(2)))
                                .font(.body)
                                .lineSpacing(3)
                            if !lineSources.isEmpty { inlineSourcePills(lineSources) }
                        }
                    }
                    .padding(.leading, isNested ? 20 : 4)
                } else if line.hasPrefix("### ") {
                    VStack(alignment: .leading, spacing: 4) {
                        inlineMarkdown(String(line.dropFirst(4)))
                            .font(.headline)
                            .padding(.top, 4)
                        if !lineSources.isEmpty { inlineSourcePills(lineSources) }
                    }
                } else if line.hasPrefix("## ") {
                    VStack(alignment: .leading, spacing: 4) {
                        inlineMarkdown(String(line.dropFirst(3)))
                            .font(.title3.weight(.semibold))
                            .padding(.top, 6)
                        if !lineSources.isEmpty { inlineSourcePills(lineSources) }
                    }
                } else if line.hasPrefix("# ") {
                    VStack(alignment: .leading, spacing: 4) {
                        inlineMarkdown(String(line.dropFirst(2)))
                            .font(.title2.weight(.semibold))
                            .padding(.top, 2)
                        if !lineSources.isEmpty { inlineSourcePills(lineSources) }
                    }
                } else {
                    VStack(alignment: .leading, spacing: 5) {
                        inlineMarkdown(line)
                            .font(.body)
                            .lineSpacing(3)
                        if !lineSources.isEmpty { inlineSourcePills(lineSources) }
                    }
                }
            }

            // Only show a bottom source pill for single-source answers; multi-source answers
            // display only inline citations directly matched to supporting lines.
            if sources.count == 1, !unmatchedSources.isEmpty, onTapSource != nil {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(unmatchedSources) { src in
                            sourcePill(src)
                        }
                    }
                }
                .padding(.top, 4)
            }
        }
        .textSelection(.enabled)
    }

    @ViewBuilder
    private func inlineSourcePills(_ items: [SearchRecording]) -> some View {
        if onTapSource != nil {
            HStack(spacing: 6) {
                ForEach(items) { src in
                    sourcePill(src)
                }
            }
            .padding(.top, 1)
        }
    }

    private func sourcePill(_ src: SearchRecording) -> some View {
        Button { onTapSource?(src) } label: {
            HStack(spacing: 5) {
                Image(systemName: src.hasVideo ? "video.fill" : (src.hasAudio ? "waveform" : "doc.text"))
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.imagineAccent)
                Text(src.title)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Image(systemName: "chevron.right")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(Color.primary.opacity(0.05), in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.6)
            )
        }
        .buttonStyle(.plain)
    }

    private func inlineMarkdown(_ text: String) -> Text {
        if let attr = try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
            return Text(attr)
        }
        return Text(text)
    }
}

// MARK: - Recording Detail + Native Media Deck + Word-Level Click-to-Seek

struct NativeRecordingDetailView: View {
    let recording: SearchRecording
    let onBack: () -> Void

    @State private var player: AVPlayer?
    @State private var timeObserver: Any?
    @State private var isPlaying = false
    @State private var currentTime: Double = 0
    @State private var duration: Double = 0
    @State private var speedIdx: Int = 0
    @State private var wordFilter: String = ""
    @State private var recordingQuestion: String = ""
    @FocusState private var questionFocused: Bool
    @State private var segments: [StoredSegment] = []
    @State private var insights: [CallInsight] = []
    @State private var copied = false
    @State private var showTagPicker = false
    @State private var mediaSyncing = false
    @State private var loadTask: Task<Void, Never>?
    @State private var autoScrollPaused = false
    @State private var resumeScrollTask: Task<Void, Never>?
    @State private var keyMonitor: Any?
    @State private var seekGeneration: Int = 0
    @State private var showNotesView = false
    @State private var summaryText: String = ""
    @State private var userNotesText: String = ""
    @State private var showPromptEditor = false
    @State private var draftPrompt = MeetingSummaryGenerator.activePrompt
    @State private var isGeneratingSummary = false
    @State private var summaryCopied = false
    @State private var summaryTask: Task<Void, Never>?
    @State private var notesSaveTask: Task<Void, Never>?
    @State private var editingSpeakerIdx: Int? = nil
    @State private var isVideoCollapsed = false
    @State private var videoSegments: [VideoSegment] = []

    private let speeds: [Float] = [1.0, 1.25, 1.5, 2.0]

    var body: some View {
        VStack(spacing: 0) {
            // Sticky Header: Title + Metadata + Utilities, then Navigation & Actions Toolbar
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(recording.title)
                            .font(.title2.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .truncationMode(.tail)
                        if recording.title != recording.dtStr || duration > 0 {
                            HStack(spacing: 6) {
                                if recording.title != recording.dtStr {
                                    Text(recording.dtStr)
                                }
                                if recording.title != recording.dtStr && duration > 0 {
                                    Text("·")
                                        .foregroundStyle(.tertiary)
                                }
                                if duration > 0 {
                                    Text(fmtTs(duration))
                                        .monospacedDigit()
                                }
                            }
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    HStack(spacing: 6) {
                        let recDir = recording.fileURL.deletingLastPathComponent()
                        let shareSummaryText: String = {
                            let inMem = summaryText.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !inMem.isEmpty { return inMem }
                            return MeetingSummaryGenerator.readSummary(in: recDir, fallbackMarkdown: recording.text) ?? ""
                        }()
                        let hasTranscript = !recording.transcriptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        if recording.hasVideo || recording.hasAudio || !shareSummaryText.isEmpty || hasTranscript {
                            Menu {
                                if recording.hasVideo {
                                    ShareLink(item: recDir.appendingPathComponent("recording.mov")) {
                                        Label("Share Video", systemImage: "video")
                                    }
                                }
                                if recording.hasAudio {
                                    ShareLink(item: recDir.appendingPathComponent("recording.m4a")) {
                                        Label("Share Audio", systemImage: "waveform")
                                    }
                                }
                                if !shareSummaryText.isEmpty {
                                    ShareLink(
                                        item: ShareableSummary(title: recording.title, markdown: shareSummaryText),
                                        subject: Text(recording.title),
                                        preview: SharePreview("\(recording.title) — Summary")
                                    ) {
                                        Label("Share Summary", systemImage: "sparkles")
                                    }
                                }
                                if hasTranscript {
                                    ShareLink(item: recording.transcriptText) {
                                        Label("Share Transcript", systemImage: "doc.text")
                                    }
                                }
                            } label: {
                                Image(systemName: "square.and.arrow.up")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(.primary)
                                    .frame(width: 26, height: 26)
                                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            }
                            .menuStyle(.borderlessButton)
                            .fixedSize()
                            .help("Share")
                        }

                        UtilityIconButton(systemImage: "folder", help: "Reveal in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([recording.fileURL])
                        }
                    }
                    .fixedSize()
                }

                HStack(alignment: .center, spacing: 12) {
                    // Left-aligned navigation: Summary | Transcript (icons + visible text)
                    HStack(spacing: 2) {
                        Button {
                            withAnimation(.easeOut(duration: 0.16)) {
                                showNotesView = true
                            }
                            if summaryText.isEmpty && !isGeneratingSummary {
                                regenerateSummary(force: false)
                            }
                        } label: {
                            Label("Summary", systemImage: "sparkles")
                                .font(.subheadline.weight(showNotesView ? .semibold : .medium))
                                .lineLimit(1)
                                .foregroundStyle(showNotesView ? Color.white : Color.secondary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(
                                    showNotesView ? Color.imagineAccent : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                )
                        }
                        .buttonStyle(.plain)
                        .fixedSize()
                        .help("View AI Summary & Notes")

                        Button {
                            withAnimation(.easeOut(duration: 0.16)) {
                                showNotesView = false
                            }
                        } label: {
                            Label("Transcript", systemImage: "doc.text")
                                .font(.subheadline.weight(!showNotesView ? .semibold : .medium))
                                .lineLimit(1)
                                .foregroundStyle(!showNotesView ? Color.white : Color.secondary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(
                                    !showNotesView ? Color.imagineAccent : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                )
                        }
                        .buttonStyle(.plain)
                        .fixedSize()
                        .help("View Recording Transcript")
                    }
                    .padding(2.5)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                    Spacer(minLength: 16)

                    // Right-aligned actions: Add Tag (understated) + Continue Recording (primary prominence)
                    HStack(alignment: .center, spacing: 8) {
                        Button {
                            showTagPicker.toggle()
                        } label: {
                            let hasTag = (recording.tag?.isEmpty == false)
                            Label(recording.tag ?? "Add Tag", systemImage: hasTag ? "tag.fill" : "tag")
                                .font(.subheadline.weight(.medium))
                                .lineLimit(1)
                                .foregroundStyle(hasTag ? Color.imagineAccent : Color.secondary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5.5)
                                .background(
                                    hasTag ? Color.imagineAccent.opacity(0.10) : Color.primary.opacity(0.055),
                                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                                )
                        }
                        .buttonStyle(.plain)
                        .fixedSize()
                        .help(recording.tag != nil ? "Change or Remove Tag" : "Add Tag")
                        .popover(isPresented: $showTagPicker, arrowEdge: .bottom) {
                            TagPickerPopover(
                                store: NativeSearchStore.shared,
                                currentTag: recording.tag
                            ) { newTag in
                                NativeSearchStore.shared.setTag(newTag, for: recording)
                                showTagPicker = false
                            }
                        }

                        if recording.hasAudio {
                            let recDir = recording.fileURL.deletingLastPathComponent()
                            Button {
                                player?.pause()
                                isPlaying = false
                                RecorderStore.shared.resumeRecording(
                                    directory: recDir,
                                    startedAt: recording.date,
                                    hasVideo: recording.hasVideo
                                )
                            } label: {
                                Label("Continue Recording", systemImage: "mic.badge.plus")
                                    .font(.subheadline.weight(.semibold))
                                    .lineLimit(1)
                                    .foregroundStyle(Color.imagineAccent)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5.5)
                                    .background(Color.imagineAccent.opacity(0.13), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                                            .strokeBorder(Color.imagineAccent.opacity(0.28), lineWidth: 0.75)
                                    )
                            }
                            .buttonStyle(.plain)
                            .fixedSize()
                            .help("Continue adding to this recording")
                        }
                    }
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 20)
            .padding(.bottom, (player != nil || mediaSyncing) ? 14 : 16)

            // Native Media Stage (VideoPlayer OR sleek Audio Transport Deck)
            if mediaSyncing && player == nil {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Downloading media from iCloud…")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 14)
            }
            if let p = player {
                VStack(spacing: isVideoCollapsed ? 0 : 10) {
                    if recording.hasVideo && !isVideoCollapsed {
                        MacAVPlayerView(player: p)
                            .frame(height: 290)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
                            )
                            .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .top)))

                        if !videoSegments.isEmpty && (videoSegments.count > 1 || (videoSegments.first?.startOffset ?? 0) >= 1.0 || (duration > 0 && (videoSegments.last?.endOffset ?? duration) < duration - 1.0)) {
                            videoSegmentsStrip
                        }
                    }

                    // Unified Native Transport Deck
                    HStack(spacing: 10) {
                        Button(action: togglePlay) {
                            Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(width: 30, height: 30)
                                .background(Color.imagineAccent, in: Circle())
                        }
                        .buttonStyle(.plain)
                        .help(isPlaying ? "Pause (Space)" : "Play (Space)")

                        Button { seek(to: currentTime - 5) } label: {
                            Image(systemName: "gobackward.5")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Skip Back 5s (←)")

                        Button { seek(to: currentTime + 5) } label: {
                            Image(systemName: "goforward.5")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Skip Forward 5s (→)")

                        Text(fmtTs(currentTime))
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 38, alignment: .trailing)

                        Slider(
                            value: Binding(
                                get: { min(currentTime, max(duration, 1)) },
                                set: { seek(to: $0, autoplay: false) }
                            ),
                            in: 0...max(duration, 1)
                        )
                        .tint(.imagineAccent)

                        Text(fmtTs(duration))
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 38, alignment: .leading)

                        Button(action: cycleSpeed) {
                            Text(speeds[speedIdx] == 1.0 ? "1×" : "\(String(format: "%g", speeds[speedIdx]))×")
                                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3.5)
                                .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 5))
                        }
                        .buttonStyle(.plain)
                        .help("Playback Speed")

                        if !showNotesView {
                            // In-transcript word filter
                            HStack(spacing: 5) {
                                Image(systemName: "magnifyingglass")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.tertiary)
                                TextField("Find word…", text: $wordFilter)
                                    .textFieldStyle(.plain)
                                    .font(.system(size: 11.5))
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4.5)
                            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
                            .frame(minWidth: 96, idealWidth: 120, maxWidth: 145)
                        }

                        if recording.hasVideo {
                            Button {
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                                    isVideoCollapsed.toggle()
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "video.fill")
                                        .font(.system(size: 10.5, weight: .semibold))
                                    Image(systemName: isVideoCollapsed ? "chevron.down" : "chevron.up")
                                        .font(.system(size: 9.5, weight: .bold))
                                }
                                .foregroundStyle(isVideoCollapsed ? Color.white : Color.imagineAccent)
                                .padding(.horizontal, 8)
                                .frame(height: 24)
                                .background(
                                    isVideoCollapsed ? Color.imagineAccent : Color.imagineAccent.opacity(0.13),
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                )
                            }
                            .buttonStyle(.plain)
                            .fixedSize()
                            .help(isVideoCollapsed ? "Expand Screen Recording" : "Collapse Screen Recording")
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color(nsColor: .controlBackgroundColor))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                            )
                    )
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 16)
            }

            Divider().opacity(0.6)

            if showNotesView {
                notesSummaryPane
            } else {
            // Interactive Word-Level Transcript + Copy Transcript bar (mirrors Summary view bar)
            let activeKey = activeWordKey()
            let activeSeg = activeKey.flatMap { Int($0.split(separator: "-").first ?? "") }

            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    if !segments.isEmpty && player != nil {
                        HStack(spacing: 5) {
                            Image(systemName: "hand.tap")
                                .font(.system(size: 10.5))
                                .foregroundStyle(Color.imagineAccent)
                            Text("Click any word or timestamp to jump directly to that moment.")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }

                    Spacer(minLength: 8)

                    UtilityIconButton(
                        systemImage: copied ? "checkmark" : "doc.on.doc",
                        help: copied ? "Copied Transcript" : "Copy Transcript",
                        foreground: copied ? .green : .primary,
                        tint: copied ? .green : nil,
                        disabled: recording.transcriptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(recording.transcriptText, forType: .string)
                        copied = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                    }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 12)

                Divider().opacity(0.5)

                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            if !segments.isEmpty {

                            let filterQ = wordFilter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

                            ForEach(Array(segments.enumerated()), id: \.offset) { si, seg in
                                let isActiveRow = (si == activeSeg)
                                HStack(alignment: .top, spacing: 10) {
                                    Button {
                                        seek(to: seg.t)
                                    } label: {
                                        Text(seg.formattedTimestamp)
                                            .font(.system(size: 11, weight: .medium).monospacedDigit())
                                            .foregroundStyle(isActiveRow ? Color.white : Color.secondary)
                                            .frame(width: 44)
                                            .padding(.vertical, 2.5)
                                            .background(
                                                isActiveRow ? Color.imagineAccent : Color.primary.opacity(0.06),
                                                in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                                            )
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(player == nil)

                                    let speakerName = seg.displaySpeaker
                                    Button {
                                        editingSpeakerIdx = si
                                    } label: {
                                        Text(speakerName)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(SpeakerPalette.color(for: speakerName))
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                            .frame(minWidth: 58, maxWidth: 88, alignment: .leading)
                                            .padding(.top, 2.5)
                                    }
                                    .buttonStyle(.plain)
                                    .help("Click to rename or identify speaker")
                                    .popover(isPresented: Binding(
                                        get: { editingSpeakerIdx == si },
                                        set: { if !$0 && editingSpeakerIdx == si { editingSpeakerIdx = nil } }
                                    ), arrowEdge: .bottom) {
                                        let existing = Array(Set(segments.map(\.displaySpeaker))).sorted()
                                        SpeakerAttributionPopover(
                                            currentLabel: speakerName,
                                            existingLabels: existing,
                                            allowRenameAll: true,
                                            onApply: { newLabel, applyToAll in
                                                applySpeakerEdit(at: si, newLabel: newLabel, applyToAll: applyToAll)
                                            },
                                            onDismiss: { editingSpeakerIdx = nil }
                                        )
                                    }

                                    if !seg.words.isEmpty {
                                        WordFlowLayout(horizontalSpacing: 3, verticalSpacing: 4) {
                                            ForEach(Array(seg.words.enumerated()), id: \.offset) { wi, word in
                                                let key = "\(si)-\(wi)"
                                                let isNow = (key == activeKey)
                                                let isMatch = filterQ.count >= 2 && word.w.lowercased().contains(filterQ)
                                                WordTokenButton(
                                                    word: word.w,
                                                    isNow: isNow,
                                                    isMatch: isMatch,
                                                    interactive: player != nil
                                                ) {
                                                    seek(to: word.t)
                                                }
                                            }
                                        }
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    } else {
                                        Text(seg.text)
                                            .font(.body)
                                            .lineSpacing(3)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .contentShape(Rectangle())
                                            .onTapGesture {
                                                if player != nil {
                                                    seek(to: seg.t)
                                                }
                                            }
                                    }
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(
                                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                                        .fill(isActiveRow ? Color.imagineAccent.opacity(0.09) : Color.clear)
                                )
                                .id("seg-\(si)")
                            }
                        } else {
                            MarkdownTextView(markdown: recording.text)
                        }

                    if false && !insights.isEmpty {
                        Divider().padding(.vertical, 10)
                        HStack(spacing: 6) {
                            Image(systemName: "sparkles")
                                .font(.system(size: 11.5))
                                .foregroundStyle(Color.imagineAccent)
                            Text("LIVE CALL INSIGHTS (\(insights.count))")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.bottom, 2)

                        ForEach(insights) { ins in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 6) {
                                    RecallSourceBadge(source: ins.source)
                                    Text(ins.title)
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .lineLimit(1)
                                    Spacer()
                                    if let d = ins.dateLabel {
                                        Text(d)
                                            .font(.system(size: 11, weight: .medium))
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Text(ins.detail)
                                    .font(.system(size: 13))
                                    .foregroundStyle(.secondary)
                                    .lineSpacing(3.5)
                            }
                            .padding(12)
                            .background(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(Color(nsColor: .controlBackgroundColor))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .strokeBorder(Color.primary.opacity(0.085), lineWidth: 0.75)
                                    )
                            )
                        }
                    }
                }
                .frame(maxWidth: 740, alignment: .leading)
                .padding(.horizontal, 24)
                .padding(.vertical, 18)
                .frame(maxWidth: .infinity)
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
                        }
                    }
                }
                .onChange(of: activeSeg) { _, newSeg in
                    guard let s = newSeg, isPlaying, !autoScrollPaused else { return }
                    withAnimation(.easeInOut(duration: 0.25)) {
                        proxy.scrollTo("seg-\(s)", anchor: .center)
                    }
                }
                .onDisappear { resumeScrollTask?.cancel(); resumeScrollTask = nil }
                }
            }
            } // end if showNotesView else

            Divider().opacity(0.6)

            // Scoped Ask composer ("Ask anything about this recording…")
            let canAsk = !recordingQuestion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            HStack(alignment: .bottom, spacing: 10) {
                Image(systemName: "sparkles")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.imagineAccent)
                    .padding(.bottom, 7)

                TextField("Ask anything about this recording…", text: $recordingQuestion, axis: .vertical)
                    .lineLimit(1...4)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13.5))
                    .focused($questionFocused)
                    .onSubmit {
                        submitRecordingQuestion()
                    }
                    .onKeyPress(.return, phases: .down) { press in
                        if press.modifiers.contains(.shift) {
                            return .ignored
                        }
                        if canAsk {
                            submitRecordingQuestion()
                        }
                        return .handled
                    }
                    .padding(.vertical, 5)

                Button {
                    submitRecordingQuestion()
                } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 12.5, weight: .bold))
                        .foregroundStyle(canAsk ? Color.white : Color.secondary)
                        .frame(width: 28, height: 28)
                        .background(canAsk ? Color.imagineAccent : Color.primary.opacity(0.08), in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(!canAsk)
                .animation(.easeInOut(duration: 0.14), value: canAsk)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(
                                questionFocused ? Color.imagineAccent.opacity(0.55) : Color.primary.opacity(0.11),
                                lineWidth: questionFocused ? 1.25 : 1
                            )
                    )
                    .shadow(color: .black.opacity(0.08), radius: 10, y: 3)
            )
            .frame(maxWidth: 740)
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .onAppear {
            load()
            installPlaybackKeyMonitor()
        }
        .onChange(of: recording.id) { _, _ in
            showNotesView = false
            isVideoCollapsed = false
            summaryTask?.cancel()
            summaryText = ""
            isGeneratingSummary = false
            load()
            DispatchQueue.main.async {
                NSApp.keyWindow?.makeFirstResponder(nil)
            }
        }
        .onChange(of: recording.contentRevision) { _, _ in
            load()
        }
        .onDisappear {
            summaryTask?.cancel()
            notesSaveTask?.cancel()
            removePlaybackKeyMonitor()
            tearDownPlayer()
        }
    }

    private func applySpeakerEdit(at index: Int, newLabel: String, applyToAll: Bool) {
        let trimmed = newLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, segments.indices.contains(index) else { return }
        let oldLabel = segments[index].displaySpeaker
        let targetTime = segments[index].t

        if applyToAll {
            for i in segments.indices where segments[i].displaySpeaker.caseInsensitiveCompare(oldLabel) == .orderedSame {
                segments[i].speaker = trimmed
            }
        } else {
            segments[index].speaker = trimmed
        }

        let dir = recording.dirURL
        let records = segments.map { ($0.displaySpeaker, $0.t, $0.text, $0.words) }
        try? SessionFiles.saveUpdatedSpeakerLabels(records: records, in: dir)

        let audioSlice = SessionFiles.extractAudioSlice16k(in: dir, startSeconds: targetTime)
        SpeakerProfileStore.shared.recordCorrection(
            recordingDirectory: dir,
            originalLabel: oldLabel,
            correctedLabel: trimmed,
            audioSample16k: audioSlice
        )
        NativeSearchStore.shared.reload()
    }

    private func activeWordKey() -> String? {
        guard player != nil, currentTime > 0.05 else { return nil }
        var bestKey: String?
        var bestT = -1.0
        for (si, seg) in segments.enumerated() {
            if !seg.words.isEmpty {
                for (wi, w) in seg.words.enumerated() where w.t <= currentTime + 0.15 && w.t >= bestT {
                    bestT = w.t
                    bestKey = "\(si)-\(wi)"
                }
            } else if seg.t <= currentTime + 0.15 && seg.t >= bestT {
                bestT = seg.t
                bestKey = "\(si)-all"
            }
        }
        return bestKey
    }

    private func tearDownPlayer() {
        loadTask?.cancel()
        loadTask = nil
        mediaSyncing = false
        if let obs = timeObserver, let p = player {
            p.removeTimeObserver(obs)
        }
        timeObserver = nil
        player?.pause()
        player = nil
        isPlaying = false
    }

    private nonisolated static func hydrateMacUbiquitousFile(_ url: URL) async -> Bool {
        let path = url.path
        let stubPath = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).icloud").path
        return await Task.detached(priority: .userInitiated) { () -> Bool in
            let fm = FileManager.default
            var needsWait = false
            if fm.fileExists(atPath: stubPath) {
                try? fm.startDownloadingUbiquitousItem(at: URL(fileURLWithPath: stubPath))
                needsWait = true
            } else {
                var fresh = URL(fileURLWithPath: path)
                fresh.removeAllCachedResourceValues()
                if let status = try? fresh.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]).ubiquitousItemDownloadingStatus,
                   status == .notDownloaded {
                    try? fm.startDownloadingUbiquitousItem(at: fresh)
                    needsWait = true
                } else if !fm.fileExists(atPath: path) {
                    return false
                }
            }
            if !needsWait { return true }
            for _ in 0..<180 {
                if Task.isCancelled { return false }
                if !fm.fileExists(atPath: stubPath), fm.fileExists(atPath: path) {
                    var fresh = URL(fileURLWithPath: path)
                    fresh.removeAllCachedResourceValues()
                    let vals = try? fresh.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey, .fileSizeKey])
                    let status = vals?.ubiquitousItemDownloadingStatus
                    let size = vals?.fileSize ?? 0
                    if (status == nil || status == .current || status == .downloaded) && size > 0 {
                        return true
                    }
                }
                try? await Task.sleep(for: .milliseconds(300))
            }
            return false
        }.value
    }

    private func load() {
        tearDownPlayer()
        currentTime = 0
        duration = 0
        wordFilter = ""
        segments = []
        insights = []
        videoSegments = []

        let rec = recording
        let mediaURL: URL? = rec.hasVideo ? rec.videoURL : (rec.hasAudio ? rec.audioURL : nil)

        loadTask = Task {
            let manifestURL = rec.dirURL.appendingPathComponent("video_segments.json")
            _ = await Self.hydrateMacUbiquitousFile(manifestURL)
            guard !Task.isCancelled else { return }
            let loadedVideoSegs = SessionFiles.loadVideoSegments(in: rec.dirURL)
            let useSegmentedTimeline = !loadedVideoSegs.isEmpty && rec.hasAudio

            if useSegmentedTimeline {
                mediaSyncing = true
                let audioReady = await Self.hydrateMacUbiquitousFile(rec.audioURL)
                for seg in loadedVideoSegs {
                    _ = await Self.hydrateMacUbiquitousFile(rec.dirURL.appendingPathComponent(seg.file))
                }
                guard !Task.isCancelled else { return }
                mediaSyncing = false
                if audioReady,
                   let comp = await Self.buildSegmentedComposition(audioURL: rec.audioURL, segments: loadedVideoSegs, dirURL: rec.dirURL) {
                    guard !Task.isCancelled else { return }
                    let p = AVPlayer(playerItem: AVPlayerItem(asset: comp))
                    if let loadedDur = try? await comp.load(.duration) {
                        guard !Task.isCancelled else { return }
                        let d = CMTimeGetSeconds(loadedDur)
                        if d.isFinite && d > 0 { duration = d }
                    }
                    guard !Task.isCancelled else { return }
                    self.videoSegments = loadedVideoSegs
                    self.player = p
                    let obs = p.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.1, preferredTimescale: 600), queue: .main) { time in
                        let sec = CMTimeGetSeconds(time)
                        Task { @MainActor in
                            if sec.isFinite { currentTime = sec }
                            isPlaying = (p.timeControlStatus == .playing)
                            if let item = p.currentItem {
                                let d = CMTimeGetSeconds(item.duration)
                                if d.isFinite && d > 0 { duration = d }
                            }
                        }
                    }
                    self.timeObserver = obs
                }
            } else if let url = mediaURL {
                mediaSyncing = true
                let ready = await Self.hydrateMacUbiquitousFile(url)
                guard !Task.isCancelled else { return }
                mediaSyncing = false
                if ready {
                    let p: AVPlayer
                    let videoParts = rec.hasVideo ? SessionFiles.videoPartURLs(in: rec.dirURL) : []
                    if videoParts.count > 1 {
                        for part in videoParts.dropFirst() {
                            _ = await Self.hydrateMacUbiquitousFile(part)
                        }
                        if let comp = await Self.buildVideoComposition(parts: videoParts) {
                            p = AVPlayer(playerItem: AVPlayerItem(asset: comp))
                        } else {
                            p = AVPlayer(url: URL(fileURLWithPath: url.path))
                        }
                    } else {
                        p = AVPlayer(url: URL(fileURLWithPath: url.path))
                    }
                    guard !Task.isCancelled else { return }
                    if let asset = p.currentItem?.asset,
                       let loadedDur = try? await asset.load(.duration) {
                        guard !Task.isCancelled else { return }
                        let d = CMTimeGetSeconds(loadedDur)
                        if d.isFinite && d > 0 { duration = d }
                    }
                    guard !Task.isCancelled else { return }
                    self.player = p
                    let obs = p.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.1, preferredTimescale: 600), queue: .main) { time in
                        let sec = CMTimeGetSeconds(time)
                        Task { @MainActor in
                            if sec.isFinite { currentTime = sec }
                            isPlaying = (p.timeControlStatus == .playing)
                            if let item = p.currentItem {
                                let d = CMTimeGetSeconds(item.duration)
                                if d.isFinite && d > 0 { duration = d }
                            }
                        }
                    }
                    self.timeObserver = obs
                }
            }

            let jsonReady = await Self.hydrateMacUbiquitousFile(rec.transcriptJSONURL)
            guard !Task.isCancelled else { return }
            if jsonReady {
                let decodedSegs = await Task.detached(priority: .userInitiated) { () -> [StoredSegment] in
                    guard let d = try? Data(contentsOf: rec.transcriptJSONURL),
                          let decoded = try? JSONDecoder().decode([StoredSegment].self, from: d) else { return [] }
                    return decoded
                }.value
                guard !Task.isCancelled else { return }
                segments = decodedSegs
            }

            let insReady = await Self.hydrateMacUbiquitousFile(rec.insightsURL)
            guard !Task.isCancelled else { return }
            if insReady {
                let decodedIns = await Task.detached(priority: .userInitiated) { () -> [CallInsight] in
                    guard let d = try? Data(contentsOf: rec.insightsURL),
                          let decoded = try? JSONDecoder().decode([CallInsight].self, from: d) else { return [] }
                    return decoded
                }.value
                guard !Task.isCancelled else { return }
                insights = decodedIns
            }
        }
    }

    private func installPlaybackKeyMonitor() {
        removePlaybackKeyMonitor()
        // Clear any lingering sidebar/composer text focus so Space / Arrow keys work immediately on open.
        DispatchQueue.main.async {
            NSApp.keyWindow?.makeFirstResponder(nil)
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let code = event.keyCode
            guard code == 49 || code == 123 || code == 124 else { return event }
            if code == 49 && event.isARepeat { return event }
            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            guard mods.isEmpty else { return event }
            guard !showTagPicker, player != nil else { return event }
            guard let win = event.window,
                  win === NativeSearchWindowController.shared.currentWindow,
                  win.attachedSheet == nil else { return event }
            if let responder = win.firstResponder,
               (responder is NSTextView || responder is NSTextField) {
                return event
            }
            switch code {
            case 49: // Space: play/pause
                togglePlay()
            case 123: // Left arrow: back 5s
                seek(to: max(0, currentTime - 5), autoplay: isPlaying)
            case 124: // Right arrow: forward 5s
                let upper = duration > 0 ? duration : (currentTime + 5)
                seek(to: min(upper, currentTime + 5), autoplay: isPlaying)
            default:
                return event
            }
            return nil
        }
    }

    private func removePlaybackKeyMonitor() {
        if let m = keyMonitor {
            NSEvent.removeMonitor(m)
            keyMonitor = nil
        }
    }

    private var videoSegmentsStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(videoSegments) { seg in
                    let active = currentTime >= seg.startOffset - 0.15 && currentTime <= seg.endOffset + 0.15
                    Button {
                        seek(to: seg.startOffset, autoplay: true)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "video.fill")
                                .font(.system(size: 9.5))
                            Text("\(fmtTs(seg.startOffset))–\(fmtTs(seg.endOffset))")
                                .font(.system(size: 11, weight: .medium).monospacedDigit())
                        }
                        .foregroundStyle(active ? .white : .secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .background(
                            active ? Color.imagineAccent : Color.primary.opacity(0.06),
                            in: Capsule()
                        )
                    }
                    .buttonStyle(.plain)
                    .help("Jump to screen recording segment")
                }
            }
        }
    }

    private func togglePlay() {
        guard let p = player else { return }
        if p.timeControlStatus == .playing {
            p.pause()
            isPlaying = false
        } else {
            if duration > 0 && currentTime >= duration - 0.1 {
                currentTime = 0
                p.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
            }
            p.playImmediately(atRate: speeds[speedIdx])
            isPlaying = true
        }
        NSApp.keyWindow?.makeFirstResponder(nil)
    }

    private func cycleSpeed() {
        speedIdx = (speedIdx + 1) % speeds.count
        if let p = player, p.timeControlStatus == .playing {
            p.rate = speeds[speedIdx]
        }
    }

    /// Composes a continuous `recording.m4a` audio track with one or more time-stamped screen video
    /// segments placed at their exact `startOffset` positions via the shared `RecordingStorage` builder.
    private nonisolated static func buildSegmentedComposition(
        audioURL: URL,
        segments: [VideoSegment],
        dirURL: URL
    ) async -> AVMutableComposition? {
        let shared = segments.map { SharedVideoSegment(file: $0.file, startOffset: $0.startOffset, duration: $0.duration) }
        return await RecordingStorage.buildSegmentedComposition(audioURL: audioURL, segments: shared, dirURL: dirURL)
    }

    private nonisolated static func buildVideoComposition(parts: [URL]) async -> AVMutableComposition? {
        let comp = AVMutableComposition()
        guard let compVideo = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            return nil
        }
        let compAudio = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        var cursor = CMTime.zero
        for partURL in parts {
            let asset = AVURLAsset(url: partURL)
            guard let dur = try? await asset.load(.duration), dur.seconds > 0 else { continue }
            let range = CMTimeRange(start: .zero, duration: dur)
            if let vt = try? await asset.loadTracks(withMediaType: .video).first {
                try? compVideo.insertTimeRange(range, of: vt, at: cursor)
            }
            if let at = try? await asset.loadTracks(withMediaType: .audio).first {
                try? compAudio?.insertTimeRange(range, of: at, at: cursor)
            }
            cursor = CMTimeAdd(cursor, dur)
        }
        return cursor.seconds > 0 ? comp : nil
    }

    private func seek(to seconds: Double, autoplay: Bool = true) {
        guard let p = player else { return }
        autoScrollPaused = false
        resumeScrollTask?.cancel()
        resumeScrollTask = nil
        seekGeneration += 1
        let gen = seekGeneration
        let clamped = duration > 0 ? min(max(0, seconds), duration) : max(0, seconds)
        let shouldAutoplay = autoplay && !(duration > 0 && clamped >= duration - 0.05)
        currentTime = clamped
        if !shouldAutoplay {
            p.pause()
            isPlaying = false
        }
        let cm = CMTime(seconds: clamped, preferredTimescale: 600)
        p.seek(to: cm, toleranceBefore: .zero, toleranceAfter: .zero) { finished in
            guard finished, shouldAutoplay else { return }
            Task { @MainActor in
                guard self.player === p, self.seekGeneration == gen else { return }
                p.playImmediately(atRate: speeds[speedIdx])
                isPlaying = true
            }
        }
    }

    private var notesSummaryPane: some View {
        VStack(spacing: 0) {
            // Prompt + Regenerate + Copy Summary bar (single-line, never wraps)
            HStack(spacing: 8) {
                Button {
                    draftPrompt = MeetingSummaryGenerator.activePrompt
                    showPromptEditor = true
                } label: {
                    Label("Edit Summary Prompt", systemImage: "slider.horizontal.3")
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                        .foregroundStyle(MeetingSummaryGenerator.hasCustomPrompt ? Color.imagineAccent : Color.primary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(
                            MeetingSummaryGenerator.hasCustomPrompt
                                ? Color.imagineAccent.opacity(0.12)
                                : Color.primary.opacity(0.06),
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                        )
                }
                .buttonStyle(.plain)
                .fixedSize()
                .help("Customize the on-device summary system prompt")
                .popover(isPresented: $showPromptEditor, arrowEdge: .bottom) {
                    SummaryPromptEditorPopover(
                        initialPrompt: MeetingSummaryGenerator.activePrompt,
                        onCancel: { showPromptEditor = false },
                        onSave: { newPrompt, shouldRegenerate in
                            MeetingSummaryGenerator.saveCustomPrompt(newPrompt)
                            draftPrompt = MeetingSummaryGenerator.activePrompt
                            showPromptEditor = false
                            if shouldRegenerate {
                                regenerateSummary(force: true)
                            }
                        }
                    )
                }

                Spacer(minLength: 8)

                UtilityIconButton(
                    systemImage: "arrow.clockwise",
                    help: "Regenerate Summary",
                    disabled: isGeneratingSummary
                ) {
                    regenerateSummary(force: true)
                }

                UtilityIconButton(
                    systemImage: summaryCopied ? "checkmark" : "doc.on.doc",
                    help: summaryCopied ? "Copied Summary" : "Copy Summary",
                    foreground: summaryCopied ? .green : .primary,
                    tint: summaryCopied ? .green : nil,
                    disabled: summaryText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ) {
                    RichTextPasteboard.copyMarkdown(summaryText)
                    summaryCopied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { summaryCopied = false }
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 12)

            Divider().opacity(0.5)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if isGeneratingSummary {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Synthesizing crisp notes on-device…")
                                .font(.system(size: 12.5))
                                .foregroundStyle(.secondary)
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color(nsColor: .controlBackgroundColor))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                                )
                        )
                    } else if !summaryText.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(Array(summaryText.components(separatedBy: "\n").enumerated()), id: \.offset) { _, line in
                                let trimmed = line.trimmingCharacters(in: .whitespaces)
                                if trimmed.isEmpty {
                                    Spacer().frame(height: 4)
                                } else if trimmed.hasPrefix("### ") {
                                    Text(String(trimmed.dropFirst(4)))
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(.primary)
                                        .padding(.top, 4)
                                } else if trimmed.hasPrefix("## ") {
                                    Text(String(trimmed.dropFirst(3)))
                                        .font(.system(size: 13.5, weight: .semibold))
                                        .foregroundStyle(.primary)
                                        .padding(.top, 6)
                                } else if trimmed.hasPrefix("# ") {
                                    Text(String(trimmed.dropFirst(2)))
                                        .font(.system(size: 14.5, weight: .bold))
                                        .foregroundStyle(.primary)
                                        .padding(.top, 4)
                                } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("• ") || trimmed.hasPrefix("◦ ") {
                                    let isSub = line.hasPrefix("  ") || line.hasPrefix("\t")
                                    let bulletBody = MeetingSummaryGenerator.stripLeadingBulletMarkers(trimmed)
                                    HStack(alignment: .top, spacing: 7) {
                                        Text(isSub ? "◦" : "•")
                                            .font(.system(size: isSub ? 12 : 13, weight: .bold))
                                            .foregroundStyle(isSub ? AnyShapeStyle(.secondary) : AnyShapeStyle(.imagineAccent))
                                        Text(LocalizedStringKey(bulletBody))
                                            .font(.system(size: 13))
                                            .lineSpacing(3)
                                            .textSelection(.enabled)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                    .padding(.leading, isSub ? 16 : 0)
                                } else {
                                    Text(LocalizedStringKey(trimmed))
                                        .font(.system(size: 13))
                                        .lineSpacing(3.5)
                                        .textSelection(.enabled)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color(nsColor: .controlBackgroundColor))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                                )
                        )
                    } else {
                        let spokenWordCount = MeetingSummaryGenerator.extractSpokenBody(from: recording.transcriptText)
                            .components(separatedBy: CharacterSet.alphanumerics.inverted)
                            .filter { !$0.isEmpty }
                            .count
                        let notesWordCount = userNotesText
                            .components(separatedBy: CharacterSet.alphanumerics.inverted)
                            .filter { !$0.isEmpty }
                            .count
                        let emptyMessage = (spokenWordCount < 15 && notesWordCount < 6)
                            ? "Not enough spoken content in this recording to generate a summary."
                            : "No summary yet. Click Regenerate to synthesize notes on-device."
                        Text(emptyMessage)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .padding(.top, 12)
                    }

                    // Editable User Scratchpad ("My Notes")
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Label("My Scratchpad Notes", systemImage: "pencil.line")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("Blended into summary on Regenerate")
                                .font(.system(size: 11))
                                .foregroundStyle(.tertiary)
                        }
                        ZStack(alignment: .topLeading) {
                            TextEditor(text: Binding(
                                get: { userNotesText },
                                set: { newVal in
                                    userNotesText = newVal
                                    let dir = recording.dirURL
                                    notesSaveTask?.cancel()
                                    notesSaveTask = Task {
                                        try? await Task.sleep(for: .milliseconds(400))
                                        guard !Task.isCancelled else { return }
                                        MeetingSummaryGenerator.writeUserNotes(newVal, in: dir)
                                    }
                                }
                            ))
                            .font(.system(size: 12.5))
                            .scrollContentBackground(.hidden)
                            .frame(minHeight: 90)
                            .padding(8)

                            if userNotesText.isEmpty {
                                Text("Add key points, names, or follow-ups…")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.tertiary)
                                    .padding(.horizontal, 13)
                                    .padding(.vertical, 10)
                                    .allowsHitTesting(false)
                            }
                        }
                        .background(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(Color.primary.opacity(0.035))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                                )
                        )
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
            }
        }
        .task(id: recording.id) {
            loadNotesAndSummary()
        }
    }

    private func loadNotesAndSummary() {
        summaryTask?.cancel()
        let dir = recording.dirURL
        userNotesText = MeetingSummaryGenerator.readUserNotes(in: dir)
        if let existing = MeetingSummaryGenerator.readSummary(in: dir, fallbackMarkdown: recording.transcriptText) {
            summaryText = existing
            isGeneratingSummary = false
        } else {
            summaryText = ""
            if showNotesView {
                regenerateSummary(force: false)
            }
        }
    }

    private func regenerateSummary(force: Bool) {
        summaryTask?.cancel()
        isGeneratingSummary = true
        let transcript = recording.transcriptText
        let notes = userNotesText
        let dir = recording.dirURL
        summaryTask = Task {
            let result = await MeetingSummaryGenerator.generateAndSave(
                transcript: transcript,
                userNotes: notes,
                in: dir,
                force: force
            )
            guard !Task.isCancelled else { return }
            await MainActor.run {
                if let result {
                    summaryText = result
                }
                isGeneratingSummary = false
            }
        }
    }

    private func submitRecordingQuestion() {
        let q = recordingQuestion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        recordingQuestion = ""
        tearDownPlayer()
        NativeSearchStore.shared.askAboutRecording(recording, query: q)
    }

    private func fmtTs(_ sec: Double) -> String {
        let s = max(0, Int(sec))
        return String(format: "%02d:%02d", s / 60, s % 60)
    }
}

// MARK: - Tag Filter & Searchable Tag Picker Popovers

private struct TagFilterPopover: View {
    let store: NativeSearchStore
    let onDismiss: () -> Void
    @State private var hoveredTag: String?

    var body: some View {
        let tags = store.availableTags
        VStack(alignment: .leading, spacing: 6) {
            Text("Filter by Tag")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .padding(.top, 2)

            Button {
                store.selectedTagFilter = nil
                store.applyFilter()
                onDismiss()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "tray.full")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .frame(width: 14)
                    Text("All Recordings")
                        .font(.system(size: 12.5, weight: store.selectedTagFilter == nil ? .semibold : .regular))
                    Spacer()
                    if store.selectedTagFilter == nil {
                        Image(systemName: "checkmark")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.imagineAccent)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(
                    store.selectedTagFilter == nil ? Color.imagineAccent.opacity(0.11) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
            }
            .buttonStyle(.plain)

            Divider().opacity(0.5)

            if tags.isEmpty {
                Text("No tags yet. Open any recording and click Add Tag.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 8)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(tags, id: \.name) { item in
                            let isSelected = store.selectedTagFilter?.caseInsensitiveCompare(item.name) == .orderedSame
                            let isHovered = hoveredTag == item.name
                            HStack(spacing: 4) {
                                Button {
                                    store.selectedTagFilter = item.name
                                    store.applyFilter()
                                    onDismiss()
                                } label: {
                                    HStack(spacing: 8) {
                                        Image(systemName: "tag.fill")
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(.imagineAccent)
                                            .frame(width: 14)
                                        Text(item.name)
                                            .font(.system(size: 12.5, weight: isSelected ? .semibold : .regular))
                                            .lineLimit(1)
                                        Spacer()
                                        Text("\(item.count)")
                                            .font(.system(size: 10.5).monospacedDigit())
                                            .foregroundStyle(.secondary)
                                        if isSelected {
                                            Image(systemName: "checkmark")
                                                .font(.system(size: 10.5, weight: .semibold))
                                                .foregroundStyle(.imagineAccent)
                                        }
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)

                                if isHovered {
                                    Button {
                                        store.deleteTagEverywhere(item.name)
                                    } label: {
                                        Image(systemName: "trash")
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(.red.opacity(0.85))
                                            .frame(width: 20, height: 20)
                                    }
                                    .buttonStyle(.plain)
                                    .help("Delete tag \"\(item.name)\" from all recordings")
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .background(
                                isSelected ? Color.imagineAccent.opacity(0.11) : (isHovered ? Color.primary.opacity(0.05) : Color.clear),
                                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                            )
                            .onHover { hoveredTag = $0 ? item.name : (hoveredTag == item.name ? nil : hoveredTag) }
                            .contextMenu {
                                Button(role: .destructive) {
                                    store.deleteTagEverywhere(item.name)
                                } label: {
                                    Label("Delete Tag Everywhere", systemImage: "trash")
                                }
                            }
                        }
                    }
                }
                .frame(maxHeight: 220)
            }
        }
        .padding(10)
        .frame(width: 220)
    }
}

private struct TagPickerPopover: View {
    let store: NativeSearchStore
    let currentTag: String?
    let onSelect: (String?) -> Void

    @State private var searchText: String = ""
    @State private var hoveredTag: String?
    @FocusState private var fieldFocused: Bool

    var body: some View {
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let allTags = store.availableTags
        let filtered = trimmed.isEmpty
            ? allTags
            : allTags.filter { $0.name.localizedCaseInsensitiveContains(trimmed) }
        let exactExists = allTags.contains { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                TextField("Search or create tag…", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .focused($fieldFocused)
                    .onSubmit {
                        if !trimmed.isEmpty {
                            onSelect(trimmed)
                        }
                    }
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7, style: .continuous))

            if !trimmed.isEmpty && !exactExists {
                Button {
                    onSelect(trimmed)
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "plus.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(.imagineAccent)
                        Text("Create \"\(trimmed)\"")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Spacer()
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(Color.imagineAccent.opacity(0.11), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
            }

            if !filtered.isEmpty {
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(filtered, id: \.name) { item in
                            let isCurrent = currentTag?.caseInsensitiveCompare(item.name) == .orderedSame
                            let isHovered = hoveredTag == item.name
                            HStack(spacing: 4) {
                                Button {
                                    onSelect(item.name)
                                } label: {
                                    HStack(spacing: 8) {
                                        Image(systemName: "tag.fill")
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(.imagineAccent)
                                            .frame(width: 14)
                                        Text(item.name)
                                            .font(.system(size: 12.5, weight: isCurrent ? .semibold : .regular))
                                            .lineLimit(1)
                                        Spacer()
                                        Text("\(item.count)")
                                            .font(.system(size: 10.5).monospacedDigit())
                                            .foregroundStyle(.secondary)
                                        if isCurrent {
                                            Image(systemName: "checkmark")
                                                .font(.system(size: 10.5, weight: .semibold))
                                                .foregroundStyle(.imagineAccent)
                                        }
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)

                                if isHovered {
                                    Button {
                                        store.deleteTagEverywhere(item.name)
                                    } label: {
                                        Image(systemName: "trash")
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(.red.opacity(0.85))
                                            .frame(width: 20, height: 20)
                                    }
                                    .buttonStyle(.plain)
                                    .help("Delete tag \"\(item.name)\" from all recordings")
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .background(
                                isCurrent ? Color.imagineAccent.opacity(0.11) : (isHovered ? Color.primary.opacity(0.05) : Color.clear),
                                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                            )
                            .onHover { hoveredTag = $0 ? item.name : (hoveredTag == item.name ? nil : hoveredTag) }
                            .contextMenu {
                                Button(role: .destructive) {
                                    store.deleteTagEverywhere(item.name)
                                } label: {
                                    Label("Delete Tag Everywhere", systemImage: "trash")
                                }
                            }
                        }
                    }
                }
                .frame(maxHeight: 190)
            } else if trimmed.isEmpty {
                Text("Type a word and press Return to create your first tag.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 6)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if currentTag != nil {
                Divider().opacity(0.5)
                Button(role: .destructive) {
                    onSelect(nil)
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "xmark.circle")
                            .font(.system(size: 11.5))
                        Text("Remove Tag")
                            .font(.system(size: 12, weight: .medium))
                        Spacer()
                    }
                    .foregroundStyle(.red)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(10)
        .frame(width: 235)
        .onAppear {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                fieldFocused = true
            }
        }
    }
}

// MARK: - Subtle Suggested Prompt Pill (Claude / ChatGPT Desktop Style)

private struct SuggestedPromptPill: View {
    let icon: String
    let title: String
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(hovered ? Color.imagineAccent : Color.secondary)
                Text(title)
                    .font(.callout)
                    .foregroundStyle(hovered ? Color.primary : Color.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(
                Capsule()
                    .fill(Color.primary.opacity(hovered ? 0.065 : 0.025))
            )
            .overlay(
                Capsule()
                    .strokeBorder(Color.primary.opacity(hovered ? 0.14 : 0.07), lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .animation(.easeOut(duration: 0.12), value: hovered)
    }
}

// MARK: - Pure AppKit AVPlayerView (avoids _AVKit_SwiftUI VideoPlayer metadata crash on macOS 27.2)

private struct MacAVPlayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let v = AVPlayerView()
        v.controlsStyle = .inline
        v.showsFullScreenToggleButton = true
        v.player = player
        return v
    }

    func updateNSView(_ nsView: AVPlayerView, context: Context) {
        if nsView.player !== player {
            nsView.player = player
        }
    }
}

// MARK: - Clickable Word Token + Flow Layout

private struct WordTokenButton: View {
    let word: String
    let isNow: Bool
    let isMatch: Bool
    let interactive: Bool
    let onTap: () -> Void
    @State private var hovered = false

    var body: some View {
        Text(word)
            .font(.body.weight(isNow ? .semibold : .regular))
            .foregroundStyle(isNow ? Color.white : Color.primary)
            .padding(.horizontal, 2.5)
            .padding(.vertical, 1)
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(
                        isNow
                            ? Color.imagineAccent
                            : (isMatch ? Color.blue.opacity(0.28) : (hovered && interactive ? Color.imagineAccent.opacity(0.22) : Color.clear))
                    )
            )
            .onTapGesture {
                if interactive { onTap() }
            }
            .onHover { h in
                hovered = h
            }
    }
}

private struct WordFlowLayout: Layout {
    var horizontalSpacing: CGFloat = 3
    var verticalSpacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxW = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowH: CGFloat = 0
        for sub in subviews {
            let sz = sub.sizeThatFits(.unspecified)
            if x + sz.width > maxW && x > 0 {
                x = 0
                y += rowH + verticalSpacing
                rowH = 0
            }
            x += sz.width + horizontalSpacing
            rowH = max(rowH, sz.height)
        }
        return CGSize(width: maxW.isFinite ? maxW : x, height: y + rowH)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowH: CGFloat = 0
        for sub in subviews {
            let sz = sub.sizeThatFits(.unspecified)
            if x + sz.width > bounds.maxX && x > bounds.minX {
                x = bounds.minX
                y += rowH + verticalSpacing
                rowH = 0
            }
            sub.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(sz))
            x += sz.width + horizontalSpacing
            rowH = max(rowH, sz.height)
        }
    }
}

// MARK: - Data Sovereignty Philosophy Sheet

struct MacDataSovereigntySheet: View {
    @Environment(\.dismiss) private var dismiss
    private let pillars = DataSovereigntyPillar.pillars(gpuLabel: "your Apple Silicon GPU")

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(Color.green)
                            .frame(width: 6, height: 6)
                        Text("ON-DEVICE BY DESIGN")
                            .font(.system(size: 10, weight: .semibold))
                            .tracking(0.8)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3)
                    .background(Color.green.opacity(0.12), in: Capsule())

                    Text("Own Your Data & Intelligence")
                        .font(.system(size: 20, weight: .semibold))

                    Text("Your voice, notes, and intelligence belong strictly to you, never locked behind a login or cloud.")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Divider().opacity(0.6)

                VStack(alignment: .leading, spacing: 11) {
                    ForEach(pillars, id: \.title) { p in
                        HStack(alignment: .top, spacing: 11) {
                            Image(systemName: p.icon)
                                .font(.system(size: 13.5, weight: .medium))
                                .foregroundStyle(p.color)
                                .frame(width: 28, height: 28)
                                .background(p.color.opacity(0.12), in: RoundedRectangle(cornerRadius: 7, style: .continuous))

                            VStack(alignment: .leading, spacing: 2) {
                                Text(p.title)
                                    .font(.system(size: 12.5, weight: .semibold))
                                Text(LocalizedStringKey(p.detail))
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(.secondary)
                                    .tint(.imagineAccent)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
            }
            .padding(22)

            Divider().opacity(0.6)

            HStack(spacing: 12) {
                if let url = URL(string: "https://github.com/anusheel/record") {
                    Link(destination: url) {
                        HStack(spacing: 5) {
                            Image(systemName: "arrow.up.right.square")
                                .font(.system(size: 12, weight: .medium))
                            Text("View Source on GitHub")
                                .font(.system(size: 12, weight: .medium))
                        }
                        .foregroundStyle(.imagineAccent)
                    }
                    .buttonStyle(.plain)
                }

                Spacer()

                Button("Done") {
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .controlSize(.regular)
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 12)
            .background(Color(nsColor: .windowBackgroundColor))
        }
        .frame(width: 470)
        .fixedSize(horizontal: false, vertical: true)
    }
}
