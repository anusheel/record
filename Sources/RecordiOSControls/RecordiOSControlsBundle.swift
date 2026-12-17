import AppIntents
import SwiftUI
import WidgetKit

// MARK: - iOS & iPadOS Control Center / Lock Screen / Action Button Controls

struct ToggleRecordingControl: ControlWidget {
    static let kind = "ai.imagine.record.control.toggle-recording"

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: Self.kind) {
            ControlWidgetButton(action: ToggleRecordingIntent()) {
                Label("Record / Stop", systemImage: "mic.circle.fill")
            }
        }
        .displayName("Record / Stop")
        .description("Start a new Imagine Recall recording, or stop the active recording.")
    }
}

struct StartRecordingControl: ControlWidget {
    static let kind = "ai.imagine.record.control.start-recording"

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: Self.kind) {
            ControlWidgetButton(action: StartRecordingIntent()) {
                Label("Start Recording", systemImage: "record.circle")
            }
        }
        .displayName("Start Recording")
        .description("Immediately start a new on-device recording in Imagine Recall.")
    }
}

struct OpenAskControl: ControlWidget {
    static let kind = "ai.imagine.record.control.ask"

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: Self.kind) {
            ControlWidgetButton(action: OpenAskIntent()) {
                Label("Ask Recall", systemImage: "sparkles")
            }
        }
        .displayName("Ask Imagine Recall")
        .description("Jump straight into on-device AI search across your recordings.")
    }
}

struct OpenRecordingsControl: ControlWidget {
    static let kind = "ai.imagine.record.control.recordings"

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: Self.kind) {
            ControlWidgetButton(action: OpenRecordingsIntent()) {
                Label("Recordings", systemImage: "waveform")
            }
        }
        .displayName("Open Recordings")
        .description("Open your Imagine Recall recordings library.")
    }
}

struct OpenImagineRecallControl: ControlWidget {
    static let kind = "ai.imagine.record.control.open-app"

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: Self.kind) {
            ControlWidgetButton(action: OpenImagineRecallIntent()) {
                Label("Imagine Recall", systemImage: "mic.fill")
            }
        }
        .displayName("Open Imagine Recall")
        .description("Open the Imagine Recall app.")
    }
}

@main
struct RecordiOSControlsBundle: WidgetBundle {
    var body: some Widget {
        ToggleRecordingControl()
        StartRecordingControl()
        OpenAskControl()
        OpenRecordingsControl()
        OpenImagineRecallControl()
    }
}
