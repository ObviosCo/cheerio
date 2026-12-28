import CheerioKit
import SwiftData
import SwiftUI

struct ServerSettingsView: View {
    @Environment(MeetingSyncController.self) private var sync
    @Query(sort: \Meeting.startedAt, order: .reverse) private var meetings: [Meeting]
    @Query private var speakers: [EnrolledSpeaker]
    @State private var address = ""
    @State private var uploadOnConnect = true
    @State private var invalidAddress = false
    @State private var selected = Set<UUID>()
    @State private var showingRecording = false
    @State private var consent = false
    @State private var pcm: Data?
    @State private var name = ""
    @State private var unusableRecording = false
    @State private var confirmingUpload = false
    @State private var confirmingEarlier = false
    @State private var confirmingDisconnect = false
    @State private var confirmingWithdrawal = false
    @State private var section = SectionChoice.thisMac

    private enum SectionChoice: String, CaseIterable {
        case thisMac = "This Mac"
        case history = "Server history"
        case voices = "People"
    }

    private var ready: Bool { !sync.busy && sync.idle && !sync.needsSignIn }

    var body: some View {
        Form {
            Section {
                if let account = sync.account {
                    HStack {
                        VStack(alignment: .leading) {
                            Text(account.name.isEmpty ? account.subject : account.name).font(.headline)
                            Text(account.team).font(.caption)
                            Text(sync.server).textSelection(.enabled)
                        }
                        Spacer()
                        if sync.needsSignIn {
                            Button("Sign in again") { Task { await sync.renew() } }
                                .disabled(sync.busy || !sync.idle)
                        } else if section != .thisMac {
                            Button("Refresh") { refresh() }.disabled(!ready)
                        }
                        Button("Disconnect…") { confirmingDisconnect = true }
                            .disabled(sync.busy || !sync.idle)
                    }
                } else if sync.needsCleanup {
                    Button("Finish disconnecting") { sync.disconnect() }
                        .disabled(!ready)
                } else if sync.needsUnlock {
                    Button("Reconnect") { sync.restore() }
                        .disabled(!ready)
                    Button("Disconnect…") { confirmingDisconnect = true }
                        .disabled(!ready)
                } else {
                    VStack(alignment: .leading, spacing: Theme.Space.x3) {
                        Text("Connect to a Cheerio server").chText(.documentHeading)
                        Text("Record and take notes on this Mac without an account.")
                            .fixedSize(horizontal: false, vertical: true)
                        Text(
                            "A server keeps your meetings the same on all your devices. Ask your team for its HTTPS address, or leave this blank to stay local."
                        )
                        .fixedSize(horizontal: false, vertical: true)
                        Link(
                            "How to connect or run your own server",
                            destination: URL(string: "https://obviosco.github.io/cheerio/server.html#setup")!
                        )
                        .buttonStyle(.link)
                        .accessibilityIdentifier("server-setup-guide")
                        Toggle("Automatic sync", isOn: $uploadOnConnect)
                            .disabled(!ready)
                        Text(
                            uploadOnConnect
                                ? "After you sign in, new meetings, edits and deletions sync with this server and your other devices. That covers the title, times, names, transcript, notes, summary and action items. Meeting audio stays on this Mac."
                                : "Choose which meetings to upload or download after you sign in. Meeting audio stays on this Mac."
                        )
                        .foregroundStyle(Theme.Colors.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        HStack {
                            TextField("Server", text: $address, prompt: Text(verbatim: "https://server.example/cheerio/"))
                                .textFieldStyle(.roundedBorder)
                                .labelsHidden()
                                .accessibilityLabel("Server address")
                                .onChange(of: address) { invalidAddress = false }
                            Button("Sign in") {
                                guard (try? ServerConfiguration.api(for: address)) != nil else {
                                    invalidAddress = true
                                    return
                                }
                                Task { await sync.signIn(address: address, automaticSync: uploadOnConnect) }
                            }
                            .disabled(address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !ready)
                        }
                    }
                    .padding(.vertical, Theme.Space.x2)
                    VStack(alignment: .leading, spacing: Theme.Space.x1) {
                        Text("Upgrading from local commands?").font(.headline)
                        Text(
                            "Your library and saved callback settings stay on this Mac. Local commands no longer run. Remove the old cheerio-mcp entry in your assistant."
                        )
                        .foregroundStyle(Theme.Colors.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, Theme.Space.x2)
                }
                if sync.busy {
                    ProgressView().controlSize(.small)
                }
                if invalidAddress {
                    Text("Enter the HTTPS address of your server. Use the site root or its /cheerio/ path.")
                        .fixedSize(horizontal: false, vertical: true)
                } else if !sync.status.isEmpty {
                    Text(sync.status).textSelection(.enabled)
                }
                if !sync.idle {
                    Text("Sync pauses while you record or process a meeting.")
                }
            }
            if sync.account != nil {
                Picker("View", selection: $section) {
                    ForEach(SectionChoice.allCases, id: \.self) { item in Text(item.rawValue).tag(item) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .onChange(of: section) {
                    if ready { refresh() }
                }

                switch section {
                case .thisMac: uploads
                case .history: history
                case .voices: roster
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: sync.account == nil ? Theme.Layout.settingsWidth : 550, height: 520)
        .confirmationDialog("Upload \(selected.count) selected meeting(s) to \(sync.server)?", isPresented: $confirmingUpload) {
            Button("Upload selected") {
                let ids = Array(selected)
                selected.removeAll()
                Task { await sync.uploadSelected(ids) }
            }
        } message: {
            Text("Sends meeting text, names, notes and actions to this account. A failed manual upload must be selected again.")
        }
        .confirmationDialog("Disconnect this Mac?", isPresented: $confirmingDisconnect) {
            Button("Disconnect", role: .destructive) {
                pcm = nil
                consent = false
                selected.removeAll()
                section = .thisMac
                uploadOnConnect = true
                sync.disconnect()
            }
        } message: {
            Text(
                "Stops uploads and removes credentials and your team’s voiceprints. Meetings stay in place. Withdraw your own voiceprint first if you want to stop sharing it."
            )
        }
        .confirmationDialog("Stop sharing your voiceprint?", isPresented: $confirmingWithdrawal) {
            Button("Stop sharing it", role: .destructive) { Task { await sync.withdraw() } }
        } message: {
            Text("This deletes it from the server. Teammates’ devices remove their copy the next time they refresh.")
        }
        .alert("Record a new sample instead", isPresented: $unusableRecording) {
            Button("OK") {}
        } message: {
            Text("The saved recording is missing or shorter than 5 seconds.")
        }
        .sheet(isPresented: $showingRecording) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Record your own voice").font(.headline)
                Text("Speak alone for 5–60 seconds. You’ll confirm sharing next. The recording never leaves this Mac.")
                VoiceEnrollmentRecorder(
                    markAsMe: true,
                    onTeamTake: { recordedName, data in
                        pcm = data
                        name = recordedName
                        consent = false
                        showingRecording = false
                    })
                Button("Cancel") { showingRecording = false }.keyboardShortcut(.cancelAction)
            }
            .padding(20)
            .frame(width: 420)
        }
        .onDisappear {
            pcm = nil
            consent = false
        }
    }

    private func refresh() {
        switch section {
        case .history: Task { await sync.refresh() }
        case .voices: Task { await sync.refreshVoices() }
        case .thisMac: break
        }
    }

    @ViewBuilder private var uploads: some View {
        Section {
            Toggle(
                "Automatic sync",
                isOn: Binding(
                    get: { sync.enabled }, set: { sync.setEnabled($0) })
            )
            .disabled(sync.enabled ? sync.busy : !ready)
            Text(
                "Keeps your meetings the same on every device signed in to this account. New meetings, edits and deletions sync both ways. Meetings from before you connect or turn this on stay here until you upload them. Turning this off clears pending uploads. Meeting audio and directives stay on this Mac."
            )
            .font(.caption)
            if !sync.ledger.pending.isEmpty {
                Button("Retry pending uploads (\(sync.ledger.pending.count))") { Task { await sync.retry() } }
                    .disabled(!ready)
            }
            let earlier = meetings.filter { sync.isOnlyHere($0) }.compactMap(\.uuid)
            if sync.enabled, !earlier.isEmpty {
                Button("Upload earlier meetings (\(earlier.count))…") { confirmingEarlier = true }
                    .disabled(!ready)
                    .confirmationDialog("Upload earlier meetings (\(earlier.count)) to \(sync.server)?", isPresented: $confirmingEarlier) {
                        Button("Upload") { Task { await sync.uploadEarlier(earlier) } }
                    } message: {
                        Text(
                            "Sends the text of meetings that are only on this Mac, and from there to your other devices. Meeting audio stays on this Mac."
                        )
                    }
            }
        }
        Section("Assistant access") {
            Text(
                "Authorize this address separately in an MCP client to search and read your synced meetings. Cheerio no longer runs local commands or provides a local MCP helper."
            )
            Text(sync.assistantURL).textSelection(.enabled)
        }
        Section("Choose meetings to upload") {
            Button("Upload selected (\(selected.count))") {
                confirmingUpload = true
            }
            .disabled(!ready || selected.isEmpty)
            ForEach(meetings, id: \.persistentModelID) { meeting in
                if let id = meeting.uuid, meeting.isSyncEligible {
                    Toggle(
                        isOn: Binding(
                            get: { selected.contains(id) },
                            set: { chosen in
                                if chosen { selected.insert(id) } else { selected.remove(id) }
                            }
                        )
                    ) {
                        VStack(alignment: .leading) {
                            Text(meeting.title)
                            Text(meeting.startedAt.formatted()).font(.caption)
                            if sync.ledger.rejected.contains(id) {
                                Text("The server rejected this version. Edit the meeting before selecting it again.").font(.caption)
                            }
                            if sync.ledger.conflicts.contains(id) {
                                Text("Changed here and on the server · Open the meeting to choose a version.").font(.caption)
                            } else if sync.ledger.deletedElsewhere[id] != nil {
                                Text("Deleted on another device · Uploading it brings it back.").font(.caption)
                            } else if let version = sync.ledger.versions[id] {
                                Text("Last synced version \(version)").font(.caption)
                            }
                        }
                    }
                    .toggleStyle(.checkbox)
                    .disabled(!ready)
                }
            }
        }
    }

    @ViewBuilder private var history: some View {
        Section("Download to your library") {
            Text(
                "With automatic sync on, meetings arrive here by themselves unless you deleted them on this Mac. If a meeting changed here and on the server in the same place, open it to choose. Imported action items are follow-ups for you to review."
            )
            .font(.caption)
            if let page = sync.page {
                if page.meetings.isEmpty { Text("No meetings on this page.") }
                ForEach(page.meetings, id: \.uuid) { row in
                    let exists = meetings.contains { $0.uuid == row.uuid }
                    HStack {
                        VStack(alignment: .leading) {
                            Text(row.title)
                            Text("\(row.startedAt.formatted()) · Version \(row.version)").font(.caption)
                        }
                        Spacer()
                        Button(exists ? "Save separate copy" : "Download") {
                            Task { await sync.download(row.uuid, asCopy: exists) }
                        }
                        .disabled(!ready)
                    }
                }
                HStack {
                    Button("Previous") { Task { await sync.refresh(max(0, sync.offset - 30)) } }
                        .disabled(!ready || sync.offset == 0)
                    Spacer()
                    Text("\(page.total) meetings")
                    Spacer()
                    Button("Next") { Task { await sync.refresh(sync.offset + 30) } }
                        .disabled(!ready || sync.offset + page.meetings.count >= page.total)
                }
            } else {
                Text("Refresh to load your meetings.")
            }
        }
    }

    /// Offered only for a take from the voice recorder. Any other sample of you
    /// may hold somebody else's voice.
    private var ownRecording: EnrolledSpeaker? {
        speakers.first { $0.isMe && $0.hasSample && !$0.isTeamSample && $0.isDedicatedRecording == true }
    }

    /// Once you share a name, your voice always carries it.
    private var sampleName: String { sync.me.flatMap { $0.name.isEmpty ? nil : $0.name } ?? name }

    @ViewBuilder private var roster: some View {
        if sync.sharesPeople == true { SharedIdentitySection(ready: ready) }
        Section("My voice") {
            Text(
                "Your team gets your name and a voiceprint: numbers that recognize you, made from your recording. It can’t be played, and the recording never leaves this Mac. If you stop sharing it, devices that are offline keep a copy until they refresh."
            )
            let enrolled = sync.voices.contains(where: \.mine)
            if sync.sharesVoiceprints == false {
                Text("Sharing a voice needs a newer version of Cheerio Server. Ask whoever runs yours.")
            } else if let pcm {
                Text("\(sampleName) · \(pcm.count / 32_000)s")
                Toggle("This is my voice and I agree to share its voiceprint with my team.", isOn: $consent)
                    .toggleStyle(.checkbox)
                HStack {
                    Button(enrolled ? "Replace my voiceprint" : "Share my voiceprint") {
                        self.pcm = nil
                        consent = false
                        Task { await sync.share(name: name, pcm: pcm) }
                    }
                    .disabled(!ready || !consent)
                    Button("Discard") { self.pcm = nil }
                }
            } else {
                Button(enrolled ? "Record replacement…" : "Record my voice…") { showingRecording = true }
                    .disabled(!ready)
                if let ownRecording {
                    Button("Use the recording in Participants…") {
                        do {
                            pcm = try TeamSample.encode(
                                recording: AudioStorage.url(forRelativePath: ownRecording.audioPath), trimming: true)
                            name = ownRecording.name
                            consent = false
                        } catch { unusableRecording = true }
                    }
                    .disabled(!ready)
                }
            }
            if enrolled {
                Button("Stop sharing my voiceprint…", role: .destructive) { confirmingWithdrawal = true }
                    .disabled(!ready)
            }
        }
        Section("Teammates") {
            Text(
                "Choose who this Mac recognizes. Remove them under Participants. Refresh to remove voices that are no longer shared."
            )
            .font(.caption)
            ForEach(sync.voices.filter { sync.canUse($0, among: speakers) || inParticipants($0) }) { voice in
                HStack {
                    Text(voice.mine ? "\(voice.name) (you)" : voice.name)
                    Spacer()
                    if inParticipants(voice) {
                        Text("In Participants")
                    } else {
                        Button("Use on this Mac") { Task { await sync.use(voice) } }.disabled(!ready)
                    }
                }
            }
        }
        if sync.sharesPeople == true {
            SharedGuestsSection(ready: ready)
            LocalVoicesSection(ready: ready)
        }
    }

    private func inParticipants(_ voice: TeamVoice) -> Bool {
        speakers.contains { MeetingSyncController.uses(voice, $0) }
    }
}
