import CheerioKit
import SwiftData
import SwiftUI

struct SettingsView: View {
    var body: some View {
        TabView {
            GeneralSettingsView()
                .tabItem { Label("General", systemImage: "gearshape") }
            PrivacySettingsView()
                .tabItem { Label("Privacy", systemImage: "lock") }
            ParticipantsView()
                .tabItem { Label("Participants", systemImage: "person.2") }
            ServerSettingsView()
                .tabItem { Label("Sync", systemImage: "arrow.triangle.2.circlepath") }
            UpdateSettingsView()
                .tabItem { Label("Updates", systemImage: "arrow.down.circle") }
        }
    }
}

struct UpdateSettingsView: View {
    /// Both toggles read and write Sparkle's own user defaults through the updater.
    /// There is no `@AppStorage` here on purpose: a second copy of these switches would
    /// drift from the ones Sparkle actually consults.
    @Environment(AppUpdater.self) private var updater

    var body: some View {
        // `@Environment` has no projected value, so the bindings the toggles need come
        // from re-wrapping the same object with `@Bindable`. Still one source of truth.
        @Bindable var updater = updater

        Form {
            Section {
                Toggle("Automatically check for updates", isOn: $updater.checksAutomatically)
                Toggle("Automatically download and install them", isOn: $updater.downloadsAutomatically)
                    // Nothing to install if nothing ever looks.
                    .disabled(!updater.checksAutomatically)
                Text(
                    """
                    Cheerio uses the network for updates and optional server sync. It asks the \
                    release feed whether there is a newer version, and downloads it if you say so. \
                    Nothing is sent about you or your Mac.
                    """
                )
                .font(.caption)
                .foregroundStyle(Theme.Colors.textSecondary)
            } header: {
                Text("Updates")
            }

            Section {
                Button("Check for Updates Now") { updater.checkForUpdates() }
                Text(
                    "Recording, transcribing and summarizing never touch the network, and no update check starts while a recording is going."
                )
                .font(.caption)
                .foregroundStyle(Theme.Colors.textSecondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: Theme.Layout.settingsWidth)
    }
}

struct GeneralSettingsView: View {
    @Environment(\.openWindow) private var openWindow

    /// Both default on. `@AppStorage`'s default and `NotificationSettings`' fallback
    /// have to agree — see the comment on `NotificationSettings.isEnabled` for why
    /// neither side can use a plain `bool(forKey:)`.
    @AppStorage(NotificationSettings.suggestRecordingKey) private var suggestsRecording = true
    @AppStorage(NotificationSettings.notesReadyKey) private var announcesNotesReady = true

    @AppStorage(CallEndSettings.stopsRecordingKey) private var stopsWhenCallEnds = true

    /// Whether macOS is currently refusing to deliver anything, so the toggles can
    /// say why they appear to do nothing.
    @State private var systemDenied = false

    @AppStorage(ProcessingHoldDuration.defaultsKey) private var holdSeconds = ProcessingHoldDuration.default.rawValue

    private var holdDuration: ProcessingHoldDuration {
        ProcessingHoldDuration(rawValue: holdSeconds) ?? .default
    }

    var body: some View {
        Form {
            Section {
                Toggle("Stop recording when a call ends", isOn: $stopsWhenCallEnds)
                Text(
                    "Cheerio tells you when you leave a call, then stops a minute later unless you keep recording. In-person recordings run until you stop them."
                )
                .font(.caption)
                .foregroundStyle(Theme.Colors.textSecondary)
            } header: {
                Text("While recording")
            }

            Section {
                Picker("Review before processing", selection: $holdSeconds) {
                    ForEach(ProcessingHoldDuration.allCases) { option in
                        Text(option.label).tag(option.rawValue)
                    }
                }
                Text(holdExplanation)
                    .font(.caption)
                    .foregroundStyle(Theme.Colors.textSecondary)
            } header: {
                Text("After a recording stops")
            }

            Section {
                Toggle("Suggest recording when a calendar meeting starts", isOn: $suggestsRecording)
                Toggle("Notify when notes are ready", isOn: $announcesNotesReady)
                Text(
                    "Cheerio asks for permission before the first notification. Meeting suggestions also need calendar access."
                )
                .font(.caption)
                .foregroundStyle(Theme.Colors.textSecondary)
                if systemDenied {
                    // Stated once, where somebody has come looking, and nowhere else:
                    // no badge, no banner, nothing that follows the user around. The
                    // toggles stay live because they record what you want, which is
                    // still worth recording while the system says no.
                    Text("macOS is currently blocking notifications from Cheerio. Turn them on in System Settings › Notifications.")
                        .font(.caption)
                        .foregroundStyle(Theme.Colors.textSecondary)
                }
            } header: {
                Text("Notifications")
            }

            Section {
                Button("Show the Welcome Walkthrough Again") {
                    openWindow(id: OnboardingView.windowID)
                }
                Text(
                    "Walks through permissions and voice enrollment again. Nothing you've already set up gets reset or re-asked unless you want it to."
                )
                .font(.caption)
                .foregroundStyle(Theme.Colors.textSecondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: Theme.Layout.settingsWidth, height: 520)
        .task {
            // A read, never a request: opening Settings must not be a way to trigger
            // the permission prompt out of context.
            systemDenied = await NotificationService.shared.isDeniedBySystem()
        }
    }

    private var holdExplanation: String {
        switch holdDuration {
        case .off:
            "Processing starts as soon as you stop recording."
        default:
            "You have \(holdDuration.label.lowercased()) to edit notes or change the meeting kind. Edits restart the timer. Choose Process Now to skip the wait. Directives process immediately."
        }
    }
}

struct PrivacySettingsView: View {
    @Environment(\.modelContext) private var context
    /// For the purge calls' exclusion set only — a purge from here can land while
    /// a held meeting's pipeline (post-meeting processing, launch recovery) is
    /// mid-diarization on the very files it would delete.
    @Environment(CaptureSession.self) private var session
    @AppStorage(AudioRetention.defaultsKey) private var retentionDays = AudioRetention.default.rawValue

    private var retention: AudioRetention {
        AudioRetention(rawValue: retentionDays) ?? .default
    }

    var body: some View {
        Form {
            Section {
                Picker("Keep recorded audio", selection: $retentionDays) {
                    ForEach(AudioRetention.allCases) { option in
                        Text(option.label).tag(option.rawValue)
                    }
                }
                Text(explanation)
                    .font(.caption)
                    .foregroundStyle(Theme.Colors.textSecondary)
            } header: {
                Text("Privacy")
            }

            Section {
                Button("Delete audio now") {
                    // .none purges everything that has finished recording — except
                    // audio a hold or an in-flight pipeline still needs, which the
                    // purge's own plan check and this exclusion set carve out; the
                    // pipeline's concluding purge picks those up.
                    _ = try? AudioRetentionService.purge(
                        retention: .none, context: context,
                        excludingMeetingIDs: session.meetingIDsBeingProcessed)
                }
                Text("Transcripts and notes stay here. Optional server sync can also save a private copy of finished meetings.")
                    .font(.caption)
                    .foregroundStyle(Theme.Colors.textSecondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: Theme.Layout.settingsWidth)
        .onChange(of: retentionDays) {
            // Shrinking the window should take effect right away, not next launch.
            _ = try? AudioRetentionService.purge(
                retention: retention, context: context,
                excludingMeetingIDs: session.meetingIDsBeingProcessed)
        }
    }

    private var explanation: String {
        switch retention {
        case .none:
            "Audio is deleted as soon as a meeting finishes transcribing."
        case .forever:
            "Audio is kept until you delete it yourself."
        case .day, .threeDays, .week, .month:
            "Audio is deleted \(retention.label) after a meeting ends."
        }
    }
}
