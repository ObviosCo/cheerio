import AVFoundation
import CheerioKit
import SwiftData
import SwiftUI

struct MeetingView: View {
    @Environment(CaptureSession.self) private var capture
    @Environment(MeetingSyncController.self) private var sync
    @Bindable var meeting: Meeting
    @State private var transcript = false
    @State private var delete = false
    @State private var edit = false
    @State private var speaker: TranscriptSegment?
    @State private var newName = ""
    @State private var upload = false
    @State private var transferMessage: String?
    @State private var server = false
    @State private var player: AVAudioPlayer?
    @State private var playhead = 0.0
    @State private var playing = false

    private var pending: Bool { meeting.pendingProcessingPlan != nil }
    private var markdown: String {
        let lines = meeting.visibleTranscript.map { "[\(elapsed($0.startTime))] \($0.displayLabel) — \($0.text)" }
        return (["# " + meeting.title, meeting.enhancedNotes ?? "", "## Your notes", meeting.roughNotes, "## Transcript"] + lines)
            .joined(separator: "\n\n")
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 15) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(meeting.title).font(.largeTitle.bold())
                        Text(
                            "\(meeting.startedAt.formatted(date: .abbreviated, time: .shortened)) · \(elapsed(meeting.recordedDuration ?? 0))"
                        )
                        .font(.subheadline).foregroundStyle(.secondary)
                        if sync.account != nil && !pending {
                            Text(transferMessage ?? sync.indicator(meeting))
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    if pending {
                        if capture.processing === meeting {
                            ProgressView(capture.progress)
                        } else {
                            Text("Processing will continue when Cheerio is open, the phone is cool and Low Power Mode is off.")
                                .font(.footnote)
                        }
                    } else if let issue = meeting.room?.issue {
                        Text(issue).font(.subheadline).foregroundStyle(.secondary)
                        if capture.installed == nil { SpeechSetup() }
                    }
                    if let id = meeting.uuid, sync.ledger.conflicts.contains(id) { MeetingConflictView(id: id, sync: sync) }
                    if let id = meeting.uuid, sync.ledger.deletedElsewhere[id] != nil {
                        MeetingDeletedElsewhereView(id: id, sync: sync) { delete = true }.disabled(pending)
                    }
                    Picker("Meeting", selection: $transcript) {
                        Text("Notes").tag(false)
                        Text("Transcript").tag(true)
                    }.pickerStyle(.segmented)
                    if transcript { transcriptView } else { notesView }
                }.padding(20)
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Meetings", systemImage: "chevron.left") { capture.page = .library }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if sync.account != nil && !sync.needsSignIn {
                        Button("Upload meeting", systemImage: "icloud.and.arrow.up") { upload = true }
                            .disabled(!meeting.isSyncEligible || sync.busy || !sync.idle)
                    } else {
                        Button("Cheerio Server", systemImage: "icloud") { server = true }
                    }
                    Menu {
                        Button("Edit title and notes", systemImage: "square.and.pencil") { edit = true }
                        ShareLink(item: markdown, subject: Text(meeting.title)) {
                            Label("Share Markdown", systemImage: "square.and.arrow.up")
                        }
                        if let id = meeting.uuid, sync.ledger.versions[id] != nil, !sync.ledger.conflicts.contains(id) {
                            Button("Check for server changes", systemImage: "icloud.and.arrow.down") {
                                Task {
                                    transferMessage = "Checking…"
                                    await sync.update(id)
                                    transferMessage = sync.status
                                }
                            }.disabled(sync.busy || !sync.idle || sync.needsSignIn)
                        }
                        if sync.account != nil {
                            Button("Server settings", systemImage: "gearshape") { server = true }
                        }
                        if meeting.room != nil && meeting.audioDirectory != nil {
                            Button("Retry transcription and notes", systemImage: "arrow.clockwise") { capture.retry(meeting) }
                                .disabled(pending || !sync.idle)
                        }
                        Button("Delete…", systemImage: "trash", role: .destructive) { delete = true }
                            .disabled(pending || sync.busy)
                    } label: {
                        Image(systemName: "ellipsis")
                    }.accessibilityLabel("Meeting options")
                }
            }
            .safeAreaInset(edge: .bottom) {
                if capture.active != nil { ReturnToRecording().padding() } else { playback }
            }
            .sheet(isPresented: $edit) { EditNote(meeting: meeting) }
            .holdsServerChanges(to: edit || speaker != nil ? meeting.uuid : nil)
            .showsMeeting(meeting.uuid) { capture.page = .library }
            .sheet(isPresented: $server, onDismiss: { transferMessage = nil }) {
                NavigationStack { ServerView() }.presentationDragIndicator(.visible)
            }
            .alert("Correct speaker", isPresented: Binding(get: { speaker != nil }, set: { if !$0 { speaker = nil } })) {
                TextField("Name", text: $newName)
                Button("This line") { rename(all: false) }
                Button("Every matching line") { rename(all: true) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Corrections are kept when you transcribe again.")
            }
            .alert("Upload this meeting?", isPresented: $upload) {
                Button("Cancel", role: .cancel) {}
                Button("Upload") {
                    guard let id = meeting.uuid else { return }
                    capture.save()
                    Task {
                        transferMessage = "Uploading…"
                        await sync.uploadSelected([id])
                        transferMessage = sync.issue
                    }
                }
            } message: {
                Text("Send notes, names, transcript and follow-ups to \(sync.serverHost). Audio stays on this iPhone.")
            }
            .confirmationDialog(
                sync.deletesEverywhere(meeting.uuid) ? "Delete this meeting everywhere?" : "Delete this meeting from iPhone?",
                isPresented: $delete, titleVisibility: .visible
            ) {
                Button(
                    sync.deletesEverywhere(meeting.uuid) ? "Delete from all devices" : "Delete local notes and audio", role: .destructive
                ) { remove() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(
                    sync.deletesEverywhere(meeting.uuid)
                        ? "Removes its text and any audio from this iPhone, \(sync.serverHost) and your other devices. This can’t be undone."
                        : "Any server copy will remain.")
            }
            .task(id: meeting.audioDirectory) {
                player?.stop()
                playing = false
                player = nil
                guard capture.active == nil else { return }
                if let file = MeetingAudioPlayback.channelFileURLs(for: meeting).first {
                    player = try? AVAudioPlayer(contentsOf: file)
                }
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                    if let player, playing {
                        playhead = player.currentTime
                        playing = player.isPlaying
                        if !playing { releasePlayback() }
                    }
                }
            }
            .onDisappear {
                releasePlayback()
                capture.save()
            }
        }
    }

    @ViewBuilder private var notesView: some View {
        ForEach(Array(MarkdownBlock.blocks(in: meeting.enhancedNotes ?? "").enumerated()), id: \.offset) { _, block in
            switch block {
            case .heading(_, let text): Text(text).font(.headline).accessibilityAddTraits(.isHeader)
            case .paragraph(let text): Text(text).textSelection(.enabled)
            case .listItem(let marker, let text):
                if let task = block.task {
                    let complete = meeting.room?.completedTasks.contains(task.text) == true
                    Button {
                        if var room = meeting.room {
                            if complete { room.completedTasks.remove(task.text) } else { room.completedTasks.insert(task.text) }
                            meeting.room = room
                            capture.save()
                        }
                    } label: {
                        Label(task.text, systemImage: complete ? "checkmark.circle.fill" : "circle")
                            .strikethrough(complete)
                    }.buttonStyle(.plain).disabled(meeting.room == nil || pending)
                } else {
                    Text("\(marker) \(text)")
                }
            }
        }
        HStack {
            Text("Your notes").font(.headline)
            Spacer()
            Button("Edit notes", systemImage: "square.and.pencil") { edit = true }.labelStyle(.iconOnly)
        }
        if meeting.roughNotes.isEmpty { Button("Add a note…") { edit = true } } else { Text(meeting.roughNotes).textSelection(.enabled) }
        if let room = meeting.room {
            let moments = room.points.filter { $0.event != .input }
            if !moments.isEmpty {
                Text("Recording timeline").font(.headline)
                ForEach(Array(moments.enumerated()), id: \.offset) { _, point in
                    Button {
                        seek(point.seconds)
                    } label: {
                        Label(
                            "\(elapsed(point.seconds)) · \(point.event == .mark ? "Marked moment" : point.event.rawValue.capitalized)",
                            systemImage: point.event == .mark ? "bookmark" : "pause.circle")
                    }.disabled(player == nil)
                }
            }
        }
    }

    @ViewBuilder private var transcriptView: some View {
        if meeting.visibleTranscript.isEmpty { Text("No transcript yet.").foregroundStyle(.secondary) }
        ForEach(meeting.visibleTranscript) { line in
            HStack {
                let uncertain =
                    !line.isSpeakerLabelManual && !line.isSpeakerLabelConfirmed
                    && (line.speakerLabel == nil || TranscriptSegment.isDiarizerGeneratedLabel(line.speakerLabel))
                Button {
                    newName = uncertain ? "" : line.displayLabel
                    speaker = line
                } label: {
                    Text(line.displayLabel + (uncertain ? " ?" : "")).font(.subheadline.weight(.semibold))
                    Image(systemName: "chevron.down").font(.caption)
                }.disabled(pending)
                Spacer()
                Button(elapsed(line.startTime)) { seek(line.startTime) }.monospacedDigit().disabled(player == nil)
            }
            Text(line.text).textSelection(.enabled)
        }
    }

    @ViewBuilder private var playback: some View {
        if let player {
            HStack {
                Button(playing ? "Pause" : "Play", systemImage: playing ? "pause.fill" : "play.fill") {
                    if playing {
                        releasePlayback()
                    } else {
                        seek(playhead)
                    }
                }.labelStyle(.iconOnly).frame(width: 44, height: 44)
                Text(elapsed(playhead))
                Slider(
                    value: Binding(
                        get: { playhead },
                        set: {
                            playhead = $0
                            player.currentTime = $0
                        }), in: 0...max(1, player.duration)
                )
                .accessibilityLabel("Playback position")
                Text(elapsed(player.duration))
            }.font(.caption.monospacedDigit()).padding(.horizontal).padding(.vertical, 8).background(.regularMaterial)
        } else {
            Text("Audio unavailable on this iPhone").font(.footnote).foregroundStyle(.secondary).padding()
        }
    }

    private func releasePlayback() {
        player?.pause()
        playing = false
        guard player != nil, capture.state == .idle else { return }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func seek(_ position: Double) {
        guard capture.active == nil, let player else { return }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .spokenAudio)
            try session.setActive(true)
            player.currentTime = position
            playing = player.play()
        } catch { capture.problem = "Audio playback unavailable." }
    }

    private func rename(all: Bool) {
        let label = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let speaker, !label.isEmpty else { return }
        if all, let summary = meeting.speakerSummaries.first(where: { $0.matches(speaker) }) {
            meeting.relabelSpeaker(summary, to: label)
        } else {
            speaker.assignSpeaker(label)
        }
        capture.save()
    }

    private func remove() {
        player?.stop()
        let id = meeting.uuid
        do {
            try capture.context.save()
            try MeetingDeletion.delete(meetingID: meeting.persistentModelID, container: capture.context.container)
            capture.page = .library
            sync.deleted(id)
        } catch { capture.problem = "Couldn’t delete this meeting." }
    }
}

private struct EditNote: View {
    let meeting: Meeting
    @State private var title = ""
    @State private var note = ""
    @Environment(\.dismiss) private var dismiss
    @Environment(CaptureSession.self) private var capture

    var body: some View {
        NavigationStack {
            Form {
                TextField("Title", text: $title)
                Section("Notes") { TextEditor(text: $note).frame(minHeight: 210) }
            }.navigationTitle("Edit meeting").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") {
                            meeting.rename(to: title)
                            meeting.roughNotes = note
                            capture.save()
                            dismiss()
                        }
                    }
                }
                .onAppear {
                    title = meeting.title
                    note = meeting.roughNotes
                }
        }
    }
}
