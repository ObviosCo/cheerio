import AVFoundation
import CheerioKit
import SwiftData
import SwiftUI

/// Your name, as every teammate and every device of yours sees it.
struct SharedIdentitySection: View {
    @Environment(MeetingSyncController.self) private var sync
    @Query(filter: #Predicate<EnrolledSpeaker> { $0.isMe }) private var mine: [EnrolledSpeaker]
    let ready: Bool
    @State private var name = ""
    @State private var confirmingWithdrawal = false

    private var shared: SharedPerson? {
        guard let me = sync.me, !me.name.isEmpty else { return nil }
        return me
    }

    var body: some View {
        Section {
            if let shared, mine.first?.serverPersonID != shared.id {
                Text(question(shared))
                    .fixedSize(horizontal: false, vertical: true)
                Button("Yes, use “\(shared.name)”") { sync.useSharedIdentity() }
                    .disabled(!ready)
                if let local = mine.first, local.name != shared.name {
                    Button("Yes, and change the server to “\(local.name)”") {
                        Task { await sync.shareMe(name: local.name) }
                    }
                    .disabled(!ready)
                }
            } else {
                TextField("Your name", text: $name)
                Button(shared == nil ? "Share my name" : "Update my name") {
                    Task { await sync.shareMe(name: name) }
                }
                .disabled(!ready || SharedPeople.validName(name) == nil || SharedPeople.validName(name) == shared?.name)
            }
            if shared != nil {
                Button("Stop sharing me…", role: .destructive) { confirmingWithdrawal = true }
                    .disabled(!ready)
            }
        } header: {
            Text("You")
        } footer: {
            Text(
                "Your team sees this name, and your other devices offer to use it. Only you can change it. Sharing your voice is a separate choice."
            )
        }
        .onAppear(perform: fill)
        .onChange(of: sync.me) { fill() }
        .confirmationDialog("Stop sharing your name and voice?", isPresented: $confirmingWithdrawal, titleVisibility: .visible) {
            Button("Stop sharing", role: .destructive) { Task { await sync.withdrawMe() } }
        } message: {
            Text("Removes both from the server. Teammates’ devices remove your voice the next time they refresh.")
        }
    }

    private func question(_ shared: SharedPerson) -> String {
        let known = "Is this you? The server knows you as “\(shared.name)”."
        guard let local = mine.first else { return known }
        return known + " This device knows you as “\(local.name)”."
    }

    private func fill() {
        name = shared?.name ?? mine.first?.name ?? sync.account?.displayName ?? ""
    }
}

/// People who meet the team but have no account, such as clients.
struct SharedGuestsSection: View {
    @Environment(MeetingSyncController.self) private var sync
    let ready: Bool
    @State private var name = ""
    @State private var newName = ""
    @State private var renaming: SharedGuest?
    @State private var claiming: SharedGuest?
    @State private var removing: SharedGuest?

    private var canClaim: Bool { sync.me?.name.isEmpty == false }

    var body: some View {
        Section {
            ForEach(sync.guests.filter { $0.personId == nil }) { guest in
                HStack {
                    VStack(alignment: .leading) {
                        Text(guest.name)
                        Text(guest.voiceId == nil ? "Name only" : "Name and voice").font(.caption)
                    }
                    Spacer()
                    Menu {
                        Button("Rename…") {
                            newName = guest.name
                            renaming = guest
                        }
                        if canClaim { Button("This is me…") { claiming = guest } }
                        if guest.voiceId != nil {
                            Button("Remove voice", role: .destructive) { Task { await sync.removeVoice(of: guest) } }
                        }
                        Button("Remove…", role: .destructive) { removing = guest }
                    } label: {
                        Label("More for \(guest.name)", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
                    }
                    .fixedSize()
                    .disabled(!ready)
                }
            }
            HStack {
                TextField("Add someone by name", text: $name)
                Button("Add") {
                    let added = name
                    name = ""
                    Task { await sync.addGuest(added) }
                }
                .disabled(!ready || SharedPeople.validName(name) == nil)
            }
        } header: {
            Text("People without an account")
        } footer: {
            Text("Clients and other guests. Everyone on your team can see, change and remove them.")
        }
        .alert("Rename for your team", isPresented: presence(of: $renaming), presenting: renaming) { guest in
            TextField("Name", text: $newName)
            Button("Rename") { Task { await sync.rename(guest, to: newName) } }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Is this you?", isPresented: presence(of: $claiming), presenting: claiming) { guest in
            Button("This is me") { Task { await sync.claim(guest) } }
            Button("Cancel", role: .cancel) {}
        } message: { guest in
            Text("Your own shared name replaces “\(guest.name)” for your team. Any voiceprint someone shared for you is deleted.")
        }
        .alert("Remove from the server?", isPresented: presence(of: $removing), presenting: removing) { guest in
            Button("Remove", role: .destructive) { Task { await sync.remove(guest) } }
            Button("Cancel", role: .cancel) {}
        } message: { guest in
            Text("Your team loses \(guest.name)’s shared name and voice. Past transcripts keep the name.")
        }
    }

    private func presence(of guest: Binding<SharedGuest?>) -> Binding<Bool> {
        Binding(get: { guest.wrappedValue != nil }, set: { if !$0 { guest.wrappedValue = nil } })
    }
}

#if os(macOS)
    /// Voices saved on this Mac, and who they are on the server. A matching name
    /// is only ever a suggestion.
    struct LocalVoicesSection: View {
        @Environment(MeetingSyncController.self) private var sync
        @Query(sort: \EnrolledSpeaker.enrolledAt) private var speakers: [EnrolledSpeaker]
        let ready: Bool
        @State private var sharing: Share?

        fileprivate struct Share: Identifiable {
            let speaker: EnrolledSpeaker
            let guest: SharedGuest?
            var id: String { speaker.audioPath }
        }

        private enum Candidate: Identifiable {
            case person(SharedPerson)
            case guest(SharedGuest)

            var id: UUID {
                switch self {
                case .person(let person): person.id
                case .guest(let guest): guest.id
                }
            }

            var name: String {
                switch self {
                case .person(let person): person.name
                case .guest(let guest): guest.name
                }
            }
        }

        private var local: [EnrolledSpeaker] { speakers.filter { !$0.isMe && !$0.isTeamSample } }

        /// Two voices for one person would waste one of the four speaker slots.
        private var candidates: [Candidate] {
            let linked = Set(speakers.compactMap { $0.serverPersonID ?? $0.serverGuestID })
            return sync.people.filter { !$0.mine && !linked.contains($0.id) }.map(Candidate.person)
                + sync.guests.filter { $0.personId == nil && !linked.contains($0.id) }.map(Candidate.guest)
        }

        var body: some View {
            if !local.isEmpty {
                Section {
                    ForEach(local) { speaker in row(for: speaker) }
                } header: {
                    Text("Voices saved on this Mac")
                } footer: {
                    Text("Share someone’s name so teammates can recognize them too. Their voiceprint is sent only if you choose it.")
                }
                .sheet(item: $sharing) { ShareVoiceSheet(share: $0) }
            }
        }

        @ViewBuilder private func row(for speaker: EnrolledSpeaker) -> some View {
            let guest = sync.guests.first { $0.id == speaker.serverGuestID }
            let same = candidates.filter { $0.name.caseInsensitiveCompare(speaker.name) == .orderedSame }
            HStack {
                VStack(alignment: .leading) {
                    Text(speaker.name)
                    if speaker.isLinkedToServer {
                        Text("Follows the name on the server").font(.caption)
                    } else if same.count == 1 {
                        Text("Same name on the server. Is this them?").font(.caption)
                    }
                }
                Spacer()
                if speaker.isLinkedToServer {
                    if let guest, guest.voiceId == nil, sync.sharesVoiceprints == true {
                        Button("Share voice…") { sharing = Share(speaker: speaker, guest: guest) }
                    }
                    Button("Unmatch") { sync.unlink(speaker) }
                } else {
                    if same.count == 1, let match = same.first {
                        Button("Match") { link(speaker, to: match) }
                    } else if !candidates.isEmpty {
                        Menu("Match with") {
                            ForEach(candidates) { candidate in
                                Button(candidate.name) { link(speaker, to: candidate) }
                            }
                        }
                        .fixedSize()
                    }
                    Button("Share…") { sharing = Share(speaker: speaker, guest: nil) }
                }
            }
            .disabled(!ready)
        }

        private func link(_ speaker: EnrolledSpeaker, to candidate: Candidate) {
            switch candidate {
            case .person(let person): sync.link(speaker, person: person)
            case .guest(let guest): sync.link(speaker, guest: guest)
            }
        }
    }

    /// Stopping a player early never calls this.
    private final class PlaybackEnd: NSObject, AVAudioPlayerDelegate {
        private let finished: @MainActor @Sendable (Bool) -> Void

        init(_ finished: @escaping @MainActor @Sendable (Bool) -> Void) {
            self.finished = finished
        }

        func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
            Task { @MainActor [finished] in finished(flag) }
        }
    }

    /// Shares somebody else's name, and their voice only after the person sharing
    /// has heard exactly what the voiceprint is made from and confirmed that they agreed.
    private struct ShareVoiceSheet: View {
        @Environment(MeetingSyncController.self) private var sync
        @Environment(\.dismiss) private var dismiss
        let share: LocalVoicesSection.Share
        @State private var name = ""
        @State private var includeVoice = false
        @State private var agreed = false
        @State private var alone = false
        @State private var played = false
        @State private var pcm: Data?
        @State private var player: AVAudioPlayer?
        @State private var listener: PlaybackEnd?
        @State private var preview: URL?
        @State private var problem: String?

        private var canShare: Bool {
            SharedPeople.validName(name) != nil && sync.idle && !sync.busy
                && (!includeVoice || (pcm != nil && played && agreed && alone))
        }

        var body: some View {
            VStack(alignment: .leading, spacing: Theme.Space.x3) {
                Text(share.guest == nil ? "Share with your team" : "Share \(name)’s voice").font(.headline)
                if share.guest == nil {
                    TextField("Name", text: $name)
                    if sync.sharesVoiceprints == true {
                        Toggle("Also share their voice", isOn: $includeVoice)
                    } else {
                        Text("Sharing a voice needs a newer version of Cheerio Server.").chText(.caption)
                    }
                }
                if includeVoice {
                    Text(
                        "Your team gets a voiceprint: numbers that let Cheerio recognize this person in their meetings. It can’t be played, and the recording never leaves this Mac."
                    )
                    .fixedSize(horizontal: false, vertical: true)
                    Button(player == nil ? "Listen to all of it" : "Stop") { togglePlayback() }
                        .disabled(pcm == nil)
                    if let problem { StatusLabel(.attention, problem) }
                    Toggle("I listened, and nobody else is speaking.", isOn: $alone).disabled(!played)
                    Toggle("This person agreed to share their voiceprint with my team.", isOn: $agreed).disabled(!played)
                }
                HStack {
                    Spacer()
                    Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("Share", action: send).keyboardShortcut(.defaultAction).disabled(!canShare)
                }
            }
            .toggleStyle(.checkbox)
            .padding(20)
            .frame(width: 420)
            .onAppear {
                name = share.guest?.name ?? share.speaker.name
                includeVoice = share.guest != nil
            }
            .onChange(of: includeVoice, initial: true) { if includeVoice, pcm == nil { prepare() } }
            .onDisappear {
                player?.stop()
                if let preview { try? FileManager.default.removeItem(at: preview) }
            }
        }

        private func prepare() {
            do {
                let sample = try TeamSample.encode(
                    recording: AudioStorage.url(forRelativePath: share.speaker.audioPath), trimming: true)
                let file = URL.temporaryDirectory.appending(path: UUID().uuidString + ".caf")
                preview = file
                try TeamSample.save(sample, to: file)
                pcm = sample
            } catch {
                problem = "This recording can’t be used. It must be at least 5 seconds long."
            }
        }

        private func togglePlayback() {
            if let player {
                player.stop()
                self.player = nil
                return
            }
            guard let preview, let audio = try? AVAudioPlayer(contentsOf: preview) else {
                problem = "Couldn’t play this recording."
                return
            }
            // Only the whole recording counts. Someone else may speak near the end.
            let end = PlaybackEnd { completed in
                if completed { played = true }
                player = nil
            }
            audio.delegate = end
            listener = end
            guard audio.play() else {
                problem = "Couldn’t play this recording."
                return
            }
            player = audio
        }

        private func send() {
            let voice = includeVoice ? pcm : nil
            let name = name
            let share = share
            dismiss()
            Task {
                if let guest = share.guest {
                    if let voice { await sync.shareVoice(of: guest, pcm: voice) }
                } else {
                    await sync.addGuest(name, linking: share.speaker, pcm: voice)
                }
            }
        }
    }
#endif
