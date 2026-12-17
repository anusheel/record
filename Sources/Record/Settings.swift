import AppKit
import Carbon.HIToolbox
import Foundation
import SwiftUI

extension Notification.Name {
    static let recordHotKeysChanged = Notification.Name("ai.imagine.record.hotKeysChanged")
    static let recordStorageFolderChanged = Notification.Name("ai.imagine.record.storageFolderChanged")
}

/// Persistent user settings for recordings folder, global shortcuts, model manifest URL, and insights mode.
enum AppSettings {
    static let recordingsFolderKey = "recordingsFolderPath"
    static let recordingsBookmarkKey = "recordingsFolderBookmark"
    static let manifestURLKey = "modelManifestURL"
    static let useMailInsightsKey = "useMailInsights"
    static let useNotesInsightsKey = "useNotesInsights"
    static let useCalendarInsightsKey = "useCalendarInsights"
    static let usePastRecordingsInsightsKey = "usePastRecordingsInsights"
    static let syncInsightsToiCloudKey = "syncInsightsToiCloud"
    static let shortcutModifierKey = "shortcutModifier"
    static let voiceKeyKey = "shortcutVoiceKey"
    static let screenKeyKey = "shortcutScreenKey"
    static let overlayKeyKey = "shortcutOverlayKey"
    static let searchKeyKey = "shortcutSearchKey"
    static let continueKeyKey = "shortcutContinueKey"
    static let skipDeleteConfirmationKey = "skipDeleteConfirmation"

    enum ModifierChoice: String, CaseIterable, Identifiable {
        case option = "option"
        case control = "control"
        case command = "command"

        var id: String { rawValue }
        var label: String {
            switch self {
            case .option: return "⌥ Option"
            case .control: return "⌃ Control"
            case .command: return "⌘ Command"
            }
        }
        var carbonMask: UInt32 {
            switch self {
            case .option: return UInt32(optionKey)
            case .control: return UInt32(controlKey)
            case .command: return UInt32(cmdKey)
            }
        }
        var swiftUIModifier: SwiftUI.EventModifiers {
            switch self {
            case .option: return .option
            case .control: return .control
            case .command: return .command
            }
        }
        var symbol: String {
            switch self {
            case .option: return "⌥"
            case .control: return "⌃"
            case .command: return "⌘"
            }
        }
    }

    static func shortcutDisplay(for key: String) -> String {
        "\(shortcutModifier.symbol)\(key)"
    }

    static let iCloudContainerID = "iCloud.iCloud.ai.imagine.record"

    static var defaultRecordingsFolder: URL {
        // When running signed with iCloud Drive entitlement (TestFlight / App Store),
        // store recordings in the shared iCloud Drive container so iPhone & Mac stay in sync with zero login.
        if let ubiquity = FileManager.default.url(forUbiquityContainerIdentifier: iCloudContainerID) {
            return ubiquity.appendingPathComponent("Documents/Recordings", isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Recordings/Record", isDirectory: true)
    }

    private static let bookmarkLock = NSLock()
    private nonisolated(unsafe) static var activeBookmarkedURL: URL?

    static var isSandboxed: Bool {
        ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil
    }

    static var hasCustomRecordingsFolder: Bool {
        UserDefaults.standard.data(forKey: recordingsBookmarkKey) != nil ||
        !(UserDefaults.standard.string(forKey: recordingsFolderKey) ?? "").isEmpty
    }

    static var recordingsFolder: URL {
        bookmarkLock.lock()
        if let bm = UserDefaults.standard.data(forKey: recordingsBookmarkKey) {
            var stale = false
            if let resolved = try? URL(resolvingBookmarkData: bm, options: .withSecurityScope, relativeTo: nil, bookmarkDataIsStale: &stale) {
                if activeBookmarkedURL != resolved {
                    activeBookmarkedURL?.stopAccessingSecurityScopedResource()
                    _ = resolved.startAccessingSecurityScopedResource()
                    activeBookmarkedURL = resolved
                }
                if stale, let fresh = try? resolved.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil) {
                    UserDefaults.standard.set(fresh, forKey: recordingsBookmarkKey)
                }
                bookmarkLock.unlock()
                return resolved
            }
        }
        bookmarkLock.unlock()
        if let saved = UserDefaults.standard.string(forKey: recordingsFolderKey), !saved.isEmpty {
            return URL(fileURLWithPath: (saved as NSString).expandingTildeInPath, isDirectory: true)
        }
        return defaultRecordingsFolder
    }

    static func setCustomRecordingsFolder(_ url: URL) {
        bookmarkLock.lock()
        UserDefaults.standard.set(url.path, forKey: recordingsFolderKey)
        if let bm = try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil) {
            UserDefaults.standard.set(bm, forKey: recordingsBookmarkKey)
        } else {
            // Never retain a stale bookmark pointing at a different previous folder.
            UserDefaults.standard.removeObject(forKey: recordingsBookmarkKey)
        }
        activeBookmarkedURL?.stopAccessingSecurityScopedResource()
        _ = url.startAccessingSecurityScopedResource()
        activeBookmarkedURL = url
        bookmarkLock.unlock()
        NotificationCenter.default.post(name: .recordStorageFolderChanged, object: nil)
    }

    static func resetCustomRecordingsFolder() {
        bookmarkLock.lock()
        UserDefaults.standard.removeObject(forKey: recordingsFolderKey)
        UserDefaults.standard.removeObject(forKey: recordingsBookmarkKey)
        activeBookmarkedURL?.stopAccessingSecurityScopedResource()
        activeBookmarkedURL = nil
        bookmarkLock.unlock()
        NotificationCenter.default.post(name: .recordStorageFolderChanged, object: nil)
    }

    static var manifestURLString: String {
        get {
            UserDefaults.standard.string(forKey: manifestURLKey)
                ?? ModelManager.defaultManifestURL.absoluteString
        }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                UserDefaults.standard.removeObject(forKey: manifestURLKey)
            } else {
                UserDefaults.standard.set(trimmed, forKey: manifestURLKey)
            }
        }
    }

    static var useMailInsights: Bool {
        get {
            #if APP_STORE_SANDBOX
            return false
            #else
            return (UserDefaults.standard.object(forKey: useMailInsightsKey) as? Bool) ?? true
            #endif
        }
        set { UserDefaults.standard.set(newValue, forKey: useMailInsightsKey) }
    }

    static var useNotesInsights: Bool {
        get {
            #if APP_STORE_SANDBOX
            return false
            #else
            return (UserDefaults.standard.object(forKey: useNotesInsightsKey) as? Bool) ?? true
            #endif
        }
        set { UserDefaults.standard.set(newValue, forKey: useNotesInsightsKey) }
    }

    static var useCalendarInsights: Bool {
        get { (UserDefaults.standard.object(forKey: useCalendarInsightsKey) as? Bool) ?? true }
        set { UserDefaults.standard.set(newValue, forKey: useCalendarInsightsKey) }
    }

    static var usePastRecordingsInsights: Bool {
        get { (UserDefaults.standard.object(forKey: usePastRecordingsInsightsKey) as? Bool) ?? true }
        set { UserDefaults.standard.set(newValue, forKey: usePastRecordingsInsightsKey) }
    }

    /// Strict opt-in: only export compact Mail/Notes/Calendar summaries to the user's private iCloud Drive container if enabled.
    static var syncInsightsToiCloud: Bool {
        get { UserDefaults.standard.bool(forKey: syncInsightsToiCloudKey) }
        set {
            LocalInsightsEngine.setSyncInsightsConsent(newValue, key: syncInsightsToiCloudKey)
        }
    }

    static var skipDeleteConfirmation: Bool {
        get { UserDefaults.standard.bool(forKey: skipDeleteConfirmationKey) }
        set { UserDefaults.standard.set(newValue, forKey: skipDeleteConfirmationKey) }
    }

    static var shortcutModifier: ModifierChoice {
        get {
            ModifierChoice(rawValue: UserDefaults.standard.string(forKey: shortcutModifierKey) ?? "option") ?? .option
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: shortcutModifierKey)
            NotificationCenter.default.post(name: .recordHotKeysChanged, object: nil)
        }
    }

    static var voiceKey: String {
        get { normalizeKey(UserDefaults.standard.string(forKey: voiceKeyKey), fallback: "R") }
        set {
            UserDefaults.standard.set(normalizeKey(newValue, fallback: "R"), forKey: voiceKeyKey)
            NotificationCenter.default.post(name: .recordHotKeysChanged, object: nil)
        }
    }

    static var screenKey: String {
        get { normalizeKey(UserDefaults.standard.string(forKey: screenKeyKey), fallback: "S") }
        set {
            UserDefaults.standard.set(normalizeKey(newValue, fallback: "S"), forKey: screenKeyKey)
            NotificationCenter.default.post(name: .recordHotKeysChanged, object: nil)
        }
    }

    static var overlayKey: String {
        get { normalizeKey(UserDefaults.standard.string(forKey: overlayKeyKey), fallback: "L") }
        set {
            UserDefaults.standard.set(normalizeKey(newValue, fallback: "L"), forKey: overlayKeyKey)
            NotificationCenter.default.post(name: .recordHotKeysChanged, object: nil)
        }
    }

    static var searchKey: String {
        get { normalizeKey(UserDefaults.standard.string(forKey: searchKeyKey), fallback: "K") }
        set {
            UserDefaults.standard.set(normalizeKey(newValue, fallback: "K"), forKey: searchKeyKey)
            NotificationCenter.default.post(name: .recordHotKeysChanged, object: nil)
        }
    }

    static var continueKey: String {
        get { normalizeKey(UserDefaults.standard.string(forKey: continueKeyKey), fallback: "C") }
        set {
            UserDefaults.standard.set(normalizeKey(newValue, fallback: "C"), forKey: continueKeyKey)
            NotificationCenter.default.post(name: .recordHotKeysChanged, object: nil)
        }
    }

    static let availableKeys = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ").map(String.init)

    private static func normalizeKey(_ raw: String?, fallback: String) -> String {
        let up = (raw ?? "").uppercased().trimmingCharacters(in: .whitespacesAndNewlines)
        return availableKeys.contains(up) ? up : fallback
    }

    static func carbonKeyCode(for letter: String) -> UInt32 {
        let map: [String: Int] = [
            "A": kVK_ANSI_A, "B": kVK_ANSI_B, "C": kVK_ANSI_C, "D": kVK_ANSI_D,
            "E": kVK_ANSI_E, "F": kVK_ANSI_F, "G": kVK_ANSI_G, "H": kVK_ANSI_H,
            "I": kVK_ANSI_I, "J": kVK_ANSI_J, "K": kVK_ANSI_K, "L": kVK_ANSI_L,
            "M": kVK_ANSI_M, "N": kVK_ANSI_N, "O": kVK_ANSI_O, "P": kVK_ANSI_P,
            "Q": kVK_ANSI_Q, "R": kVK_ANSI_R, "S": kVK_ANSI_S, "T": kVK_ANSI_T,
            "U": kVK_ANSI_U, "V": kVK_ANSI_V, "W": kVK_ANSI_W, "X": kVK_ANSI_X,
            "Y": kVK_ANSI_Y, "Z": kVK_ANSI_Z,
        ]
        return UInt32(map[letter.uppercased()] ?? kVK_ANSI_R)
    }

    static func keyEquivalent(for letter: String) -> KeyEquivalent {
        KeyEquivalent(letter.lowercased().first ?? "r")
    }
}

@MainActor
final class SettingsWindowController {
    static let shared = SettingsWindowController()
    private var window: NSWindow?

    func show(store: RecorderStore) {
        if let w = window {
            w.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 450),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        w.title = "Imagine Recall Settings"
        w.isReleasedWhenClosed = false
        w.center()
        w.contentView = NSHostingView(rootView: SettingsView(store: store))
        self.window = w
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

struct SettingsView: View {
    let store: RecorderStore
    @State private var folderPath: String = AppSettings.recordingsFolder.path
    @State private var modifier: AppSettings.ModifierChoice = AppSettings.shortcutModifier
    @State private var voiceKey: String = AppSettings.voiceKey
    @State private var screenKey: String = AppSettings.screenKey
    @State private var overlayKey: String = AppSettings.overlayKey
    @State private var searchKey: String = AppSettings.searchKey
    @State private var continueKey: String = AppSettings.continueKey
    @State private var manifestURL: String = AppSettings.manifestURLString
    @State private var useMailInsights: Bool = AppSettings.useMailInsights
    @State private var useNotesInsights: Bool = AppSettings.useNotesInsights
    @State private var useCalendarInsights: Bool = AppSettings.useCalendarInsights
    @State private var usePastRecordingsInsights: Bool = AppSettings.usePastRecordingsInsights
    @State private var syncInsightsToiCloud: Bool = AppSettings.syncInsightsToiCloud
    @State private var confirmBeforeDeleting: Bool = !AppSettings.skipDeleteConfirmation

    var body: some View {
        Form {
            Section("Storage") {
                HStack {
                    Text(folderPath)
                        .font(.caption.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button("Choose…") { chooseFolder() }
                        .disabled(store.isBusy)
                    Button("Reset") {
                        AppSettings.resetCustomRecordingsFolder()
                        folderPath = AppSettings.recordingsFolder.path
                        store.recentSessions = SessionFiles.recentSessions(limit: 10)
                    }
                    .disabled(store.isBusy)
                }
                Toggle("Confirm before deleting chats and recordings", isOn: $confirmBeforeDeleting)
                    .onChange(of: confirmBeforeDeleting) { _, v in
                        AppSettings.skipDeleteConfirmation = !v
                    }
            }

            Section("Global Shortcuts") {
                Picker("Modifier", selection: $modifier) {
                    ForEach(AppSettings.ModifierChoice.allCases) { m in
                        Text(m.label).tag(m)
                    }
                }
                .onChange(of: modifier) { _, v in AppSettings.shortcutModifier = v }

                HStack {
                    Picker("Voice", selection: $voiceKey) {
                        ForEach(AppSettings.availableKeys, id: \.self) { Text($0).tag($0) }
                    }
                    .onChange(of: voiceKey) { _, v in AppSettings.voiceKey = v }

                    Picker("Screen", selection: $screenKey) {
                        ForEach(AppSettings.availableKeys, id: \.self) { Text($0).tag($0) }
                    }
                    .onChange(of: screenKey) { _, v in AppSettings.screenKey = v }

                    Picker("Panel", selection: $overlayKey) {
                        ForEach(AppSettings.availableKeys, id: \.self) { Text($0).tag($0) }
                    }
                    .onChange(of: overlayKey) { _, v in AppSettings.overlayKey = v }

                    Picker("Search", selection: $searchKey) {
                        ForEach(AppSettings.availableKeys, id: \.self) { Text($0).tag($0) }
                    }
                    .onChange(of: searchKey) { _, v in AppSettings.searchKey = v }

                    Picker("Continue", selection: $continueKey) {
                        ForEach(AppSettings.availableKeys, id: \.self) { Text($0).tag($0) }
                    }
                    .onChange(of: continueKey) { _, v in AppSettings.continueKey = v }
                }
            }

            Section("Local AI & Model") {
                TextField("Model Manifest URL", text: $manifestURL)
                    .font(.caption.monospaced())
                    .onSubmit { saveManifest() }

                HStack {
                    Button("Check / Sync Model") {
                        saveManifest()
                        store.checkForModelUpdate()
                    }
                    Spacer()
                    if let status = store.modelDownloadStatus {
                        Text(status)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text(ModelManager.existingLocalFolder() != nil ? "Model cached locally" : "Not downloaded")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Speaker Recognition")
                            .font(.subheadline)
                        Text(SpeakerProfileStore.shared.hasNeuralDiarizationModel
                             ? "On-device neural model: \(SpeakerProfileStore.shared.neuralModelName ?? "Active")"
                             : "Channel-based · Drop CoreML model in Models folder for neural diarization")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if !SpeakerProfileStore.shared.profiles.isEmpty || SpeakerProfileStore.shared.correctionsCount > 0 {
                        Button("Reset Profiles") {
                            SpeakerProfileStore.shared.resetVoiceProfiles()
                        }
                        .controlSize(.small)
                    }
                }

                HStack {
                    Button("Open Recall App") { store.openRecordingsSearch() }
                    Spacer()
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 480, height: 450)
    }

    private func saveManifest() {
        AppSettings.manifestURLString = manifestURL
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = AppSettings.recordingsFolder
        if panel.runModal() == .OK, let url = panel.url {
            AppSettings.setCustomRecordingsFolder(url)
            folderPath = url.path
            store.recentSessions = SessionFiles.recentSessions(limit: 10)
        }
    }
}
