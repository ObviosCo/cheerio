import ActivityKit
import CheerioKit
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
                        LabeledContent("Cheerio Server", value: sync.account?.name ?? "Connect")
                    }
                } footer: {
                    Text("Connect to browse private meeting history or share voice samples with your team. Meeting uploads are optional.")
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

struct ServerView: View {
    @Environment(CaptureSession.self) private var capture
    @Environment(MeetingSyncController.self) private var sync
    @State private var address = ""
    @State private var enable = false
    @State private var disconnect = false

    var body: some View {
        Form {
            if !sync.idle { Text("Server actions are available after recording and processing finish.") }
            if sync.busy { ProgressView() }
            if !sync.status.isEmpty { Text(sync.status).font(.subheadline).foregroundStyle(.secondary) }
            Group {
                if let account = sync.account {
                    Section("Signed in") {
                        Text(sync.server).textSelection(.enabled)
                        LabeledContent("Account", value: account.name)
                        LabeledContent("Team", value: account.team)
                        if sync.needsSignIn { Button("Sign in again") { Task { await sync.renew() } } }
                    }
                    Section {
                        Toggle(
                            "Upload new meetings",
                            isOn: Binding(
                                get: { sync.enabled },
                                set: { value in
                                    if value { enable = true } else { sync.setEnabled(false) }
                                })
                        ).disabled(sync.needsSignIn && !sync.enabled)
                        if !sync.ledger.pending.isEmpty {
                            Button("Retry \(sync.ledger.pending.count) pending") { Task { await sync.retry() } }
                        }
                    } footer: {
                        Text(
                            "You can always choose a single meeting to upload. Turning this off clears pending automatic uploads. Existing server copies stay where they are."
                        )
                    }
                } else if sync.needsUnlock {
                    Button("Retry Keychain") { sync.restore() }
                } else if !sync.needsCleanup {
                    Section {
                        TextField("https://your-server.example", text: $address)
                            .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                        Button("Sign in with browser") {
                            Task { await sync.signIn(address: address.trimmingCharacters(in: .whitespacesAndNewlines)) }
                        }
                        .disabled(address.isEmpty)
                    } footer: {
                        Text(
                            "Enter your organization’s HTTPS server. Signing in enables private history and team voices. You choose what to upload. Recording works offline."
                        )
                    }
                }
                if sync.account != nil || sync.needsUnlock || sync.needsCleanup {
                    Button(sync.needsCleanup ? "Finish disconnecting" : "Disconnect", role: .destructive) { disconnect = true }
                }
            }.disabled(sync.busy || !sync.idle)
            if sync.account != nil {
                NavigationLink("Team voices") { TeamVoicesView() }.disabled(sync.needsSignIn || capture.active != nil)
            }
        }
        .navigationTitle("Cheerio Server")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Upload future meetings?", isPresented: $enable, titleVisibility: .visible) {
            Button("Enable automatic uploads") { sync.setEnabled(true) }
        } message: {
            Text(
                "\(sync.server)\n\(sync.account?.name ?? "") · \(sync.account?.team ?? "")\nNew meetings will send notes, names, transcripts and follow-ups to your private server library. Offline sends queue for later. Meeting audio stays on iPhone. Get everyone’s consent first."
            )
        }
        .confirmationDialog("Disconnect from Cheerio Server?", isPresented: $disconnect, titleVisibility: .visible) {
            Button("Disconnect", role: .destructive) {
                sync.disconnect()
                capture.voiceSelection.removeAll()
            }
        } message: {
            Text(
                "Clears sign-in, pending uploads and downloaded team voices. Local meetings, server copies and voice samples you shared remain. Withdraw a shared voice before disconnecting to stop future downloads."
            )
        }
    }
}
