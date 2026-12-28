import ActivityKit
import CheerioKit
import SwiftData
import SwiftUI

struct PhoneSettings: View {
    @Environment(CaptureSession.self) private var capture
    @Environment(MeetingSyncController.self) private var sync
    @Environment(\.openURL) private var openURL
    @AppStorage(AudioRetention.defaultsKey) private var days = AudioRetention.default.rawValue

    var body: some View {
        NavigationStack {
            Form {
                Section("Recording") {
                    SpeechSetup()
                    LabeledContent("Live Activities", value: ActivityAuthorizationInfo().areActivitiesEnabled ? "Allowed" : "Off")
                    Button("iPhone settings", systemImage: "gear") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }
                }
                Section {
                    Picker("Keep meeting audio", selection: $days) {
                        ForEach(AudioRetention.allCases) { option in Text(option.label).tag(option.rawValue) }
                    }
                } footer: {
                    Text(
                        "Applies to existing recordings too. Expired audio is removed when Cheerio runs. Playback and transcription retries then become unavailable. Notes and transcripts stay on this iPhone."
                    )
                }
                Section {
                    NavigationLink {
                        ServerView()
                    } label: {
                        LabeledContent("Cheerio Server", value: sync.account == nil ? "Connect" : sync.serverHost)
                    }
                } footer: {
                    if sync.account == nil {
                        Text("Connect to keep the same meetings on all your devices.")
                    } else {
                        Text(sync.enabled ? "Automatic sync is on." : "Automatic sync is off.")
                    }
                }
                OwnRecordingSection()
                Section {
                    Link(destination: URL(string: "https://obviosco.github.io/cheerio/privacy.html")!) {
                        Label("Privacy policy", systemImage: "hand.raised")
                    }
                }
            }
            .navigationTitle("Settings")
            .safeAreaInset(edge: .bottom) {
                if capture.active != nil { ReturnToRecording().padding() }
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Meetings", systemImage: "chevron.left") { capture.page = .library } }
                ToolbarItem(placement: .topBarTrailing) { Button("Recorder", systemImage: "waveform") { capture.openRecorder() } }
            }
        }
    }
}

/// The recording kept after you share your voice, so that a later voice model can make a
/// new voiceprint. Deleting it never depends on the server.
private struct OwnRecordingSection: View {
    @Environment(CaptureSession.self) private var capture
    @Environment(MeetingSyncController.self) private var sync
    @Query(filter: #Predicate<EnrolledSpeaker> { $0.isMe }) private var mine: [EnrolledSpeaker]
    @State private var confirming = false
    @State private var warning: String?

    private var recording: EnrolledSpeaker? { mine.first { $0.hasSample && !$0.isTeamSample } }

    var body: some View {
        if let recording {
            Section {
                Button("Delete my voice recording…", role: .destructive) { confirming = true }
                    .disabled(!sync.idle || sync.busy)
                if let warning { Text(warning).foregroundStyle(.red) }
            } footer: {
                Text("This iPhone uses it to recognize you. It never leaves this iPhone.")
            }
            .confirmationDialog("Delete your recording?", isPresented: $confirming, titleVisibility: .visible) {
                Button("Delete recording", role: .destructive) { delete(recording) }
            } message: {
                Text("This iPhone stops recognizing you. If you share a voiceprint, your team keeps it.")
            }
        }
    }

    private func delete(_ recording: EnrolledSpeaker) {
        guard sync.idle, !sync.busy else { return }
        let duration = recording.duration
        do {
            // Save first, so that a failure never leaves you enrolled with a missing file.
            recording.duration = 0
            try capture.context.save()
            try AudioStorage.removeFile(atRelativePath: recording.audioPath)
            capture.voiceSelection.remove(recording.name)
            warning = nil
        } catch {
            // The recording is still here, so keep the button to try again.
            recording.duration = duration
            try? capture.context.save()
            warning = "Couldn’t delete the recording. Try again."
        }
    }
}

struct ServerView: View {
    @Environment(CaptureSession.self) private var capture
    @Environment(MeetingSyncController.self) private var sync
    @State private var address = ""
    @State private var syncOnConnect = true
    @State private var disconnect = false
    @State private var uploadingEarlier = false
    @Query(sort: \Meeting.startedAt, order: .reverse) private var meetings: [Meeting]
    private var trimmedAddress: String { address.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var automaticSync: Binding<Bool> {
        guard sync.account != nil else { return $syncOnConnect }
        return Binding(get: { sync.enabled }, set: { sync.setEnabled($0) })
    }

    var body: some View {
        Form {
            if !sync.idle { Text("Server actions are available after recording and processing finish.") }
            if sync.busy { ProgressView() }
            if let issue = sync.issue { Text(issue).font(.subheadline).foregroundStyle(.secondary) }
            Group {
                if let account = sync.account {
                    Section {
                        LabeledContent("Server", value: sync.serverHost).textSelection(.enabled)
                        if let name = account.displayName { LabeledContent("Signed in as", value: name) }
                        if sync.needsSignIn { Button("Sign in again") { Task { await sync.renew() } } }
                    }
                } else if sync.needsUnlock {
                    Button("Retry Keychain") { sync.restore() }
                } else if !sync.needsCleanup {
                    Section("Server address") {
                        TextField("https://your-server.example", text: $address)
                            .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    }
                }
                if !sync.needsUnlock && !sync.needsCleanup {
                    Section {
                        Toggle("Automatic sync", isOn: automaticSync)
                            .disabled(sync.needsSignIn && !sync.enabled)
                        if !sync.ledger.pending.isEmpty {
                            Button("Retry pending uploads (\(sync.ledger.pending.count))") { Task { await sync.retry() } }
                                .disabled(sync.needsSignIn)
                        }
                    } footer: {
                        if automaticSync.wrappedValue {
                            Text(
                                "Keeps your meetings the same on every device signed in to this account. New meetings, edits and deletions sync both ways. Audio stays on the device that recorded it."
                            )
                            if !sync.ledger.pending.isEmpty {
                                Text("Turning this off cancels pending uploads.")
                            }
                        } else {
                            Text("Upload individual meetings from their notes. Existing server copies stay in your library.")
                        }
                    }
                }
                if sync.account != nil && sync.enabled {
                    let earlier = meetings.filter { sync.isOnlyHere($0) }.compactMap(\.uuid)
                    if !earlier.isEmpty {
                        Section {
                            Button("Upload earlier meetings (\(earlier.count))") { uploadingEarlier = true }.disabled(sync.needsSignIn)
                        } footer: {
                            Text("Meetings that are only on this iPhone, such as those from before you connected.")
                        }
                        .confirmationDialog(
                            "Upload earlier meetings (\(earlier.count))?", isPresented: $uploadingEarlier, titleVisibility: .visible
                        ) {
                            Button("Upload") { Task { await sync.uploadEarlier(earlier) } }
                        } message: {
                            Text(
                                "Sends notes, names, transcripts and follow-ups to \(sync.serverHost), and from there to your other devices. Audio stays on this iPhone."
                            )
                        }
                    }
                }
                if sync.account != nil {
                    NavigationLink("People") { TeamVoicesView() }.disabled(sync.needsSignIn)
                }
                if sync.account == nil && !sync.needsUnlock && !sync.needsCleanup {
                    Button("Sign in with browser") {
                        Task { await sync.signIn(address: trimmedAddress, automaticSync: syncOnConnect) }
                    }.disabled(trimmedAddress.isEmpty)
                } else {
                    Button(sync.needsCleanup ? "Finish disconnecting" : "Disconnect", role: .destructive) { disconnect = true }
                }
            }.disabled(sync.busy || !sync.idle)
        }
        .navigationTitle("Cheerio Server")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Disconnect from Cheerio Server?", isPresented: $disconnect, titleVisibility: .visible) {
            Button("Disconnect", role: .destructive) {
                sync.disconnect()
                syncOnConnect = true
                capture.voiceSelection.removeAll()
            }
        } message: {
            Text(
                "Clears sign-in, pending uploads and your team’s voiceprints. Local meetings, server copies and the voiceprints you shared remain. Stop sharing yours before disconnecting if you don’t want your team to have it."
            )
        }
    }
}
