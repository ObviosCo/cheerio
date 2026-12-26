import AVFoundation
import CheerioKit
import SwiftData
import SwiftUI

/// Only the dedicated voice recorder writes here. Also clean up after a forced exit.
enum EnrollmentScratch {
    static let directory = URL.temporaryDirectory.appending(path: "CheerioVoiceTakes", directoryHint: .isDirectory)

    static func create() throws -> URL {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.complete])
        return directory.appending(path: UUID().uuidString + ".wav")
    }

    static func clean() throws {
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        for item in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey])
        where item.pathExtension == "wav" && UUID(uuidString: item.deletingPathExtension().lastPathComponent) != nil {
            if try item.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                try FileManager.default.removeItem(at: item)
            }
        }
    }
}

struct TeamVoicesView: View {
    @Environment(MeetingSyncController.self) private var sync
    @Environment(CaptureSession.self) private var capture
    @Environment(\.scenePhase) private var phase
    @Query private var references: [EnrolledSpeaker]
    @State private var name = ""
    @State private var recorder: AVAudioRecorder?
    @State private var player: AVAudioPlayer?
    @State private var take: URL?
    @State private var seconds = 0.0
    @State private var meter = 0.0
    @State private var warning: String?
    @State private var consent = false
    @State private var withdraw = false
    @State private var removal: EnrolledSpeaker?
    @State private var deletingRecording = false

    private var canSend: Bool { sync.idle && !sync.busy && !sync.needsSignIn }
    /// Kept after sharing, so that a later voice model can make a new voiceprint.
    private var ownRecording: EnrolledSpeaker? { references.first { $0.isMe && $0.hasSample && !$0.isTeamSample } }
    /// Once you share a name, your voice always carries it.
    private var sharedName: String? { sync.me.flatMap { $0.name.isEmpty ? nil : $0.name } }
    private var displayName: String { sharedName ?? name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        Form {
            Section {
                LabeledContent("Server", value: sync.serverHost)
                Text(
                    "Your team gets a voiceprint: numbers that let their devices recognize your voice. It can’t be played, and your recording never leaves this iPhone. If you stop sharing it, devices that are offline keep a copy until they refresh."
                )
                if !sync.status.isEmpty { Text(sync.status).foregroundStyle(.secondary) }
                if sync.busy { ProgressView() }
            }
            if sync.sharesPeople == true { SharedIdentitySection(ready: canSend) }
            Section("Your voice") {
                if sharedName == nil { TextField("Your display name", text: $name) }
                Text(
                    sync.sharesVoiceprints == false
                        ? "Sharing a voice needs a newer version of Cheerio Server. Ask whoever runs yours."
                        : "Record only your own voice. Aim for 30 seconds of clear speech."
                )
                .font(.footnote).foregroundStyle(.secondary)
                if let warning { Text(warning).foregroundStyle(.red) }
                if recorder != nil {
                    Text(elapsed(seconds)).monospacedDigit()
                    ProgressView(value: meter).accessibilityLabel("Microphone level")
                    Button("Stop recording", systemImage: "stop.fill") { stop() }
                } else {
                    Button(take == nil ? "Record a sample" : "Retake", systemImage: "mic") {
                        Task { await record() }
                    }.disabled(!canSend || sync.sharesVoiceprints != true)
                    if let take {
                        Button(
                            player == nil ? "Listen · \(elapsed(seconds))" : "Stop listening", systemImage: player == nil ? "play" : "stop"
                        ) {
                            if player != nil { releasePlayer() } else { play(take) }
                        }
                        Button("Discard", role: .destructive) { clean() }
                        Button("Share with team…") { consent = true }
                            .disabled(displayName.isEmpty || !canSend)
                    }
                    if sync.voices.contains(where: \.mine) {
                        Button("Stop sharing my voiceprint…", role: .destructive) { withdraw = true }.disabled(!canSend)
                    }
                    if ownRecording != nil {
                        Button("Delete my recording from this iPhone…", role: .destructive) { deletingRecording = true }
                            .disabled(!canSend)
                    }
                }
            }
            Section {
                Button("Refresh team voices", systemImage: "arrow.clockwise") { Task { await refresh() } }
                ForEach(sync.voices) { voice in
                    LabeledContent(voice.name) {
                        if let reference = references.first(where: { MeetingSyncController.uses(voice, $0) }) {
                            Button("Remove from iPhone") { removal = reference }
                        } else if !sync.canUse(voice, among: references) {
                            Text("You")
                        } else if voice.mine {
                            Button("Recognize me here") { Task { await sync.use(voice) } }
                        } else {
                            Button("Use here") { Task { await sync.use(voice) } }
                        }
                    }
                }
            } header: {
                Text("Team voices")
            } footer: {
                Text(
                    "Choose these voices under Who’s here before recording. Recognition supports up to four people including your selections. Refresh removes voices that are no longer shared."
                )
            }.disabled(!canSend)
            if sync.sharesPeople == true { SharedGuestsSection(ready: canSend) }
        }
        .navigationTitle("People")
        .onChange(of: phase) { _, new in if new != .active { clean() } }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.didBecomeInactiveNotification)) { _ in
            if recorder != nil || player != nil { clean() }
        }
        .onDisappear { clean() }
        .confirmationDialog(
            "Stop recognizing this voice here?",
            isPresented: Binding(
                get: { removal != nil }, set: { if !$0 { removal = nil } }
            ), titleVisibility: .visible, presenting: removal
        ) { reference in
            Button("Remove from iPhone", role: .destructive) {
                guard canSend, TeamSample.id(for: reference.audioPath) != nil else { return }
                do {
                    try AudioStorage.removeFile(atRelativePath: reference.audioPath)
                    capture.voiceSelection.remove(reference.name)
                    // Keep who this is, so earlier names and lines still match.
                    if reference.isMe || reference.isLinkedToServer {
                        reference.duration = 0
                    } else {
                        capture.context.delete(reference)
                    }
                    try capture.context.save()
                } catch { warning = "Couldn’t remove the reference. Try again." }
            }
        } message: { _ in
            Text("Past transcripts stay as they are, and your team keeps the voiceprint.")
        }
        .confirmationDialog("Delete your recording?", isPresented: $deletingRecording, titleVisibility: .visible) {
            Button("Delete recording", role: .destructive) { deleteRecording() }
        } message: {
            Text("This iPhone stops recognizing you. If you share a voiceprint, your team keeps it.")
        }
        .task {
            name = sync.account?.displayName ?? ""
            await refresh()
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
                if let recorder {
                    if recorder.isRecording {
                        seconds = recorder.currentTime
                        recorder.updateMeters()
                        meter = max(0, min(1, 1 + Double(recorder.averagePower(forChannel: 0)) / 60))
                    } else {
                        stop()
                    }
                }
                if let player, !player.isPlaying { releasePlayer() }
            }
        }
        .alert("Share your voiceprint?", isPresented: $consent) {
            Button("Cancel", role: .cancel) {}
            Button("Share") { share() }
        } message: {
            Text(
                "Your team on \(sync.serverHost) gets a voiceprint made from this recording, under the name \(displayName). It replaces any you shared before. The recording never leaves this iPhone."
            )
        }
        .confirmationDialog("Stop sharing your voiceprint?", isPresented: $withdraw, titleVisibility: .visible) {
            Button("Stop sharing", role: .destructive) { Task { await sync.withdraw() } }
        } message: {
            Text("This deletes it from the server. Teammates’ devices remove their copy the next time they refresh.")
        }
    }

    private func deleteRecording() {
        guard canSend, let ownRecording else { return }
        do {
            try AudioStorage.removeFile(atRelativePath: ownRecording.audioPath)
            capture.voiceSelection.remove(ownRecording.name)
            ownRecording.duration = 0
            try capture.context.save()
        } catch { warning = "Couldn’t delete the recording. Try again." }
    }

    private func refresh() async {
        await sync.refreshVoices()
        capture.voiceSelection.formIntersection(references.map(\.name))
    }

    private func record() async {
        guard canSend else { return }
        clean()
        warning = nil
        guard await MicrophoneCapture.permission() == .granted else {
            warning = "Allow microphone access in Settings."
            return
        }
        guard canSend, phase == .active, !Task.isCancelled else { return }
        do {
            let url = try EnrollmentScratch.create()
            take = url
            capture.state = .enrolling
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record)
            try session.setActive(true)
            let audio = try AVAudioRecorder(
                url: url,
                settings: [
                    AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000, AVNumberOfChannelsKey: 1,
                    AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
                ])
            audio.isMeteringEnabled = true
            guard audio.record(forDuration: 59) else { throw SyncError.voice }
            recorder = audio
        } catch {
            clean()
            warning = "Couldn’t start. Check the microphone and try again."
        }
    }

    private func stop() {
        recorder?.stop()
        recorder = nil
        if capture.state == .enrolling {
            capture.state = .idle
            deactivate()
        }
        if let take, let duration = try? AVAudioPlayer(contentsOf: take).duration, (5...60).contains(duration) {
            seconds = duration
        } else {
            clean()
            warning = "Record between 5 and 60 seconds."
        }
    }

    private func play(_ url: URL) {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback)
            try session.setActive(true)
            let audio = try AVAudioPlayer(contentsOf: url)
            guard audio.play() else { throw SyncError.voice }
            player = audio
        } catch {
            deactivate()
            warning = "Couldn’t play this sample."
        }
    }

    private func deactivate() { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }

    private func releasePlayer() {
        guard let player else { return }
        player.stop()
        self.player = nil
        deactivate()
    }

    private func clean() {
        releasePlayer()
        recorder?.stop()
        recorder = nil
        if capture.state == .enrolling {
            capture.state = .idle
            deactivate()
        }
        if let take {
            do { try FileManager.default.removeItem(at: take) } catch {
                warning = "Couldn’t remove the temporary sample. Cheerio will retry on launch."
            }
        }
        take = nil
        seconds = 0
        meter = 0
    }

    private func share() {
        guard canSend, let take, recorder == nil else { return }
        defer { clean() }
        do {
            let pcm = try TeamSample.encode(recording: take)
            let sender = displayName
            Task { await sync.share(name: sender, pcm: pcm) }
        } catch { warning = "Couldn’t prepare your sample. Record again." }
    }
}
