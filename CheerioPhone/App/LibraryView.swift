import AVFoundation
import CheerioKit
import SwiftData
import SwiftUI

struct ReturnToRecording: View {
    @Environment(CaptureSession.self) private var capture

    var body: some View {
        Button {
            capture.openRecorder()
        } label: {
            HStack {
                Label(capture.state == .saving ? "Saving" : capture.phase.rawValue, systemImage: capture.phase.symbol)
                Spacer()
                Text(elapsed(capture.timeline.seconds)).monospacedDigit()
                Image(systemName: "chevron.up")
            }
        }.buttonStyle(PhoneButton())
            .accessibilityHint("Return to the current recording")
    }
}

struct LibraryView: View {
    @Environment(CaptureSession.self) private var capture
    @Environment(MeetingSyncController.self) private var sync
    @Query(sort: \Meeting.startedAt, order: .reverse) private var meetings: [Meeting]
    @State private var search = ""
    @State private var remote = false
    @State private var settings = false

    var body: some View {
        NavigationStack {
            List {
                Picker("Library", selection: $remote) {
                    Text("On iPhone").tag(false)
                    Text("Server").tag(true)
                }.pickerStyle(.segmented).listRowSeparator(.hidden)
                if remote {
                    if sync.account != nil {
                        RemoteHistory(query: search)
                    } else {
                        ContentUnavailableView(
                            "Your private library", systemImage: "icloud",
                            description: Text("Sign in to browse meetings saved to Cheerio Server."))
                        Button("Connect Cheerio Server") { settings = true }
                    }
                } else {
                    let entries = meetings.filter { $0.endedAt != nil && (search.isEmpty || $0.matches(search)) }
                    if entries.isEmpty {
                        ContentUnavailableView(search.isEmpty ? "No meetings yet" : "No matches", systemImage: "waveform")
                    }
                    ForEach(entries) { meeting in
                        Button {
                            capture.page = .detail(meeting)
                        } label: {
                            HStack(spacing: 14) {
                                Image(systemName: meeting.audioDirectory == nil ? "doc.text" : "waveform")
                                    .font(.title3).foregroundStyle(Color.copper).frame(width: 46, height: 46)
                                    .background(Color.copper.opacity(0.1), in: .rect(cornerRadius: 14))
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(meeting.title).font(.headline).lineLimit(2)
                                    Text(meeting.startedAt.formatted(date: .abbreviated, time: .shortened))
                                        .font(.subheadline).foregroundStyle(.secondary)
                                    Text("\(elapsed(meeting.recordedDuration ?? 0)) · \(sync.indicator(meeting))")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right").font(.footnote).foregroundStyle(.tertiary)
                            }.padding(.vertical, 6)
                        }.buttonStyle(.plain)
                    }
                }
            }
            .listStyle(.plain)
            .navigationTitle("Meetings")
            .searchable(text: $search, prompt: "Search meetings")
            .onSubmit(of: .search) { if remote { Task { await sync.refresh(query: search) } } }
            .onChange(of: search) { _, query in if remote && query.isEmpty { Task { await sync.refresh() } } }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Settings", systemImage: "gearshape") { capture.page = .settings }
                }
            }
            .sheet(isPresented: $settings) { NavigationStack { ServerView() }.presentationDragIndicator(.visible) }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 8) {
                    if capture.active != nil {
                        ReturnToRecording()
                    } else {
                        Button("Record meeting", systemImage: "circle.inset.filled") {
                            if UserDefaults.standard.bool(forKey: "phoneSetup") { capture.start() } else { capture.openRecorder() }
                        }.buttonStyle(PhoneButton())
                        Text(sync.enabled ? "Tap after everyone agrees to recording and text sync." : "Tap only after everyone agrees.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }.padding().background(.regularMaterial)
            }
        }
    }
}

extension MeetingSyncController {
    func indicator(_ meeting: Meeting) -> String {
        if meeting.pendingProcessingPlan != nil { return "Processing pending" }
        guard let id = meeting.uuid else { return "On iPhone" }
        if ledger.conflicts.contains(id) { return "Conflict" }
        if ledger.deletedElsewhere[id] != nil { return "Deleted on another device" }
        if ledger.rejected.contains(id) { return "Upload failed" }
        if ledger.pending.contains(id) { return "Upload queued" }
        return ledger.versions[id] == nil ? "On iPhone" : "Server copy available"
    }
}

struct RemoteHistory: View {
    @Environment(MeetingSyncController.self) private var sync
    @Environment(CaptureSession.self) private var capture
    @Query private var meetings: [Meeting]
    let query: String

    var body: some View {
        Section {
            if sync.busy { ProgressView() }
            if !sync.status.isEmpty { Text(sync.status).foregroundStyle(.secondary).font(.subheadline) }
            Button("Refresh", systemImage: "arrow.clockwise") { Task { await sync.refresh(query: query) } }
                .disabled(!sync.idle || sync.busy)
            if let page = sync.page {
                if page.meetings.isEmpty { Text("No matching meetings on the server.") }
                ForEach(page.meetings, id: \.uuid) { row in
                    let existing = meetings.first { $0.uuid == row.uuid }
                    VStack(alignment: .leading, spacing: 6) {
                        Text(row.title).font(.headline)
                        Text(row.startedAt.formatted()).font(.caption).foregroundStyle(.secondary)
                        if let existing {
                            Button("On iPhone · Open local meeting") { capture.page = .detail(existing) }
                        }
                        Button(existing == nil ? "Download text" : "Save comparison copy", systemImage: "icloud.and.arrow.down") {
                            Task { await sync.download(row.uuid, asCopy: existing != nil) }
                        }.disabled(sync.busy || !sync.idle)
                    }.buttonStyle(.borderless).padding(.vertical, 6)
                }
                HStack {
                    Button("Previous") { Task { await sync.refresh(max(0, sync.offset - 30), query: query) } }.disabled(sync.offset == 0)
                    Spacer()
                    Button("Next") { Task { await sync.refresh(sync.offset + 30, query: query) } }
                        .disabled(sync.offset + page.meetings.count >= page.total)
                }.buttonStyle(.borderless).disabled(sync.busy || !sync.idle)
            }
        } footer: {
            Text("Audio stays on the device that recorded the meeting.")
        }
        .task { if sync.idle { await sync.refresh(query: query) } }
    }
}
