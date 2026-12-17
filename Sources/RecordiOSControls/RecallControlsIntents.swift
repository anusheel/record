import AppIntents
import Foundation

// MARK: - Shared App Intents (Main App + Control Center / Lock Screen / Action Button)

public struct ToggleRecordingIntent: AppIntent {
    public static let title: LocalizedStringResource = "Start or Stop Recording"
    public static let description = IntentDescription(
        "Starts a new Imagine Recall recording, or stops the current recording if one is already running."
    )
    public static let openAppWhenRun: Bool = true

    public init() {}

    public func perform() async throws -> some IntentResult {
        #if !WIDGET_EXTENSION
        await MainActor.run {
            let store = IOSRecorderStore.shared
            store.selectedTab = 0
            store.toggleRecording()
        }
        #endif
        return .result()
    }
}

public struct StartRecordingIntent: AppIntent {
    public static let title: LocalizedStringResource = "Start Recording"
    public static let description = IntentDescription(
        "Opens Imagine Recall and immediately starts a new on-device audio recording."
    )
    public static let openAppWhenRun: Bool = true

    public init() {}

    public func perform() async throws -> some IntentResult {
        #if !WIDGET_EXTENSION
        await MainActor.run {
            let store = IOSRecorderStore.shared
            store.selectedTab = 0
            store.startNewRecording()
        }
        #endif
        return .result()
    }
}

public struct StopRecordingIntent: AppIntent {
    public static let title: LocalizedStringResource = "Stop Recording"
    public static let description = IntentDescription(
        "Stops the active Imagine Recall recording and saves the transcript."
    )
    public static let openAppWhenRun: Bool = true

    public init() {}

    public func perform() async throws -> some IntentResult {
        #if !WIDGET_EXTENSION
        await MainActor.run {
            let store = IOSRecorderStore.shared
            store.selectedTab = 0
            store.stopRecordingIfActive()
        }
        #endif
        return .result()
    }
}

public struct ContinueLastRecordingIntent: AppIntent {
    public static let title: LocalizedStringResource = "Continue Last Recording"
    public static let description = IntentDescription(
        "Opens Imagine Recall and appends audio to your most recent recording."
    )
    public static let openAppWhenRun: Bool = true

    public init() {}

    public func perform() async throws -> some IntentResult {
        #if !WIDGET_EXTENSION
        let needsLoad = await MainActor.run {
            let store = IOSRecorderStore.shared
            store.selectedTab = 0
            return store.recordings.isEmpty
        }
        if needsLoad {
            await IOSRecorderStore.shared.reloadLibrary(force: true)
        }
        await MainActor.run {
            IOSRecorderStore.shared.continueLastRecording()
        }
        #endif
        return .result()
    }
}

public struct OpenAskIntent: AppIntent {
    public static let title: LocalizedStringResource = "Ask Imagine Recall"
    public static let description = IntentDescription(
        "Opens Imagine Recall directly to on-device Ask search across your recordings."
    )
    public static let openAppWhenRun: Bool = true

    public init() {}

    public func perform() async throws -> some IntentResult {
        #if !WIDGET_EXTENSION
        await MainActor.run {
            let store = IOSRecorderStore.shared
            store.clearChat()
            store.selectedTab = 1
        }
        #endif
        return .result()
    }
}

public struct OpenRecordingsIntent: AppIntent {
    public static let title: LocalizedStringResource = "Open Recordings"
    public static let description = IntentDescription(
        "Opens your Imagine Recall recordings library."
    )
    public static let openAppWhenRun: Bool = true

    public init() {}

    public func perform() async throws -> some IntentResult {
        #if !WIDGET_EXTENSION
        await MainActor.run {
            IOSRecorderStore.shared.selectedTab = 2
        }
        #endif
        return .result()
    }
}

public struct OpenImagineRecallIntent: AppIntent {
    public static let title: LocalizedStringResource = "Open Imagine Recall"
    public static let description = IntentDescription(
        "Opens the Imagine Recall app."
    )
    public static let openAppWhenRun: Bool = true

    public init() {}

    public func perform() async throws -> some IntentResult {
        return .result()
    }
}

#if !WIDGET_EXTENSION
public struct ImagineRecallShortcuts: AppShortcutsProvider {
    public static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: StartRecordingIntent(),
            phrases: [
                "Start recording in \(.applicationName)",
                "Record with \(.applicationName)",
                "Start a \(.applicationName) recording"
            ],
            shortTitle: "Start Recording",
            systemImageName: "record.circle"
        )
        AppShortcut(
            intent: ToggleRecordingIntent(),
            phrases: [
                "Toggle recording in \(.applicationName)",
                "Start or stop \(.applicationName)"
            ],
            shortTitle: "Record / Stop",
            systemImageName: "mic.circle.fill"
        )
        AppShortcut(
            intent: StopRecordingIntent(),
            phrases: [
                "Stop recording in \(.applicationName)",
                "Finish \(.applicationName) recording"
            ],
            shortTitle: "Stop Recording",
            systemImageName: "stop.circle"
        )
        AppShortcut(
            intent: ContinueLastRecordingIntent(),
            phrases: [
                "Continue last recording in \(.applicationName)",
                "Resume recording in \(.applicationName)"
            ],
            shortTitle: "Continue Recording",
            systemImageName: "mic.badge.plus"
        )
        AppShortcut(
            intent: OpenAskIntent(),
            phrases: [
                "Ask \(.applicationName)",
                "Search recordings in \(.applicationName)"
            ],
            shortTitle: "Ask Recall",
            systemImageName: "sparkles"
        )
        AppShortcut(
            intent: OpenRecordingsIntent(),
            phrases: [
                "Open recordings in \(.applicationName)",
                "Show my \(.applicationName) recordings"
            ],
            shortTitle: "Recordings",
            systemImageName: "waveform"
        )
        AppShortcut(
            intent: OpenImagineRecallIntent(),
            phrases: [
                "Open \(.applicationName)"
            ],
            shortTitle: "Open Recall",
            systemImageName: "mic.fill"
        )
    }
}
#endif
