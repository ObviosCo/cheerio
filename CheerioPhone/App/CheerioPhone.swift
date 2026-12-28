import AVFoundation
import AppIntents
import CheerioKit
import FoundationModels
import SwiftData
import SwiftUI

extension Color {
    static let copper = Color("Accent/Default")
}

struct CheerioShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: OpenRecorder(), phrases: ["Open the recorder in \(.applicationName)"],
            shortTitle: "Open recorder", systemImageName: "waveform")
    }
}

@MainActor private final class PhoneModel {
    let store: ModelContainer
    let capture: CaptureSession
    let sync: MeetingSyncController

    init() throws {
        let schema = Schema([Meeting.self, TranscriptSegment.self, EnrolledSpeaker.self])
        #if DEBUG && targetEnvironment(simulator)
            if CommandLine.arguments.contains("-previewMeetingSync") {
                let memory = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
                store = try ModelContainer(for: schema, configurations: [memory])
                capture = CaptureSession(context: store.mainContext)
                sync = MeetingSyncController(context: store.mainContext, capture: capture, preview: true)
                try loadSyncPreview()
                return
            }
        #endif
        let configuration = ModelConfiguration(schema: schema, url: try AudioStorage.storeURL(), cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: [configuration])
        store = container
        capture = CaptureSession(context: container.mainContext)
        sync = MeetingSyncController(context: container.mainContext, capture: capture)
    }

    #if DEBUG && targetEnvironment(simulator)
        private func loadSyncPreview() throws {
            let fixture = """
                {
                    "config": {
                        "issuer": "https://login.example", "authorizationEndpoint": "https://login.example/authorize",
                        "tokenEndpoint": "https://login.example/token", "resource": "https://work.example/cheerio/api",
                        "clientId": "preview", "scope": "preview"
                    },
                    "account": { "subject": "user-123", "team": "123456789012345678", "name": "Casey Lee" },
                    "sessionID": "\(UUID())", "access": "preview"
                }
                """
            sync.previewServer(try JSONDecoder().decode(ServerConnection.self, from: Data(fixture.utf8)))
            let meeting = Meeting(title: "Planning the spring launch")
            meeting.uuid = UUID()
            meeting.endedAt = meeting.startedAt.addingTimeInterval(754)
            meeting.enhancedNotes = """
                ## Summary
                The team agreed to open the beta in March and review feedback every Friday.

                ## Next steps
                - Prepare the onboarding guide
                - Schedule the first feedback session
                """
            store.mainContext.insert(meeting)
            capture.page = .detail(meeting)
        }
    #endif
}

@main struct CheerioPhone: App {
    @State private var model: PhoneModel?
    @State private var failed = false

    var body: some Scene {
        WindowGroup {
            Group {
                if let model {
                    PhoneRoot().environment(model.capture).environment(model.sync).modelContainer(model.store)
                } else if failed {
                    ContentUnavailableView {
                        Label("Library unavailable", systemImage: "lock")
                    } description: {
                        Text("Unlock your iPhone and check available storage. Your library hasn’t been replaced.")
                    } actions: {
                        Button("Try again") { load() }
                    }
                } else {
                    ProgressView().task { load() }
                }
            }
            .tint(.copper)
        }
    }

    private func load() {
        do { model = try PhoneModel() } catch { failed = true }
    }
}

struct PhoneRoot: View {
    @Environment(CaptureSession.self) private var capture
    @Environment(MeetingSyncController.self) private var sync
    @Environment(\.scenePhase) private var phase

    var body: some View {
        Group {
            switch capture.page {
            case .welcome: SetupView(step: .welcome)
            case .speech: SetupView(step: .speech)
            case .denied: SetupView(step: .denied)
            case .recorder:
                if let active = capture.active { RecorderView(meeting: active) } else { ReadyView() }
            case .library: LibraryView()
            case .detail(let entry): MeetingView(meeting: entry)
            case .settings: PhoneSettings()
            }
        }
        .task {
            #if DEBUG && targetEnvironment(simulator)
                // Never run on-disk recovery or audio cleanup with the in-memory fixture.
                if CommandLine.arguments.contains("-previewMeetingSync") { return }
            #endif
            capture.boot()
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                if phase == .active { capture.runNext() }
            }
        }
        .onChange(of: phase) { _, new in
            if new == .active {
                capture.foreground()
                sync.restore()
                Task { await sync.synchronize(everything: true) }
            } else {
                capture.save()
                capture.stopSpeech()
                // iOS allows a few seconds, which is enough for a small edit. The rest waits.
                Task { await sync.sendEdits() }
            }
        }
        .onOpenURL { url in if url == RecordingActivity.link { capture.openRecorder() } }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.didBecomeInactiveNotification)) { _ in
            guard capture.running else { return }
            Task { await capture.interrupt(.interrupted) }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)) { event in
            guard let raw = event.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                let reason = AVAudioSession.RouteChangeReason(rawValue: raw),
                [.oldDeviceUnavailable, .newDeviceAvailable, .noSuitableRouteForCategory].contains(reason)
            else { return }
            Task { await capture.interrupt(.disconnected) }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.mediaServicesWereResetNotification)) { _ in
            Task { await capture.interrupt(.stalled) }
        }
        .alert("Cheerio", isPresented: Binding(get: { capture.problem != nil }, set: { if !$0 { capture.problem = nil } })) {
            Button("OK") { capture.problem = nil }
        } message: {
            Text(capture.problem ?? "")
        }
    }
}

struct PhoneButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.headline).padding(.horizontal).padding(.vertical, 14)
            .frame(maxWidth: .infinity, minHeight: 52)
            .foregroundStyle(Color(uiColor: .systemBackground))
            .background(Color.copper, in: .capsule).opacity(configuration.isPressed ? 0.75 : 1)
    }
}

struct Brand: View {
    var body: some View {
        Image(systemName: "circle").font(.system(size: 47, weight: .bold))
            .foregroundStyle(
                .linearGradient(
                    colors: [Color(red: 1, green: 0.79, blue: 0.55), Color(red: 0.75, green: 0.37, blue: 0.17)],
                    startPoint: .topLeading, endPoint: .bottomTrailing)
            )
            .frame(width: 80, height: 80).background(Color(red: 0.07, green: 0.13, blue: 0.21), in: .rect(cornerRadius: 21))
            .accessibilityHidden(true)
    }
}

struct SetupView: View {
    enum Step { case welcome, speech, denied }
    let step: Step
    @Environment(CaptureSession.self) private var capture
    @Environment(\.openURL) private var openURL
    @State private var server = false

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                Brand().padding(.top, 44)
                switch step {
                case .welcome:
                    Text("Meet Cheerio").font(.largeTitle.bold())
                    Text("Put your phone on the table. Leave with the notes.").foregroundStyle(.secondary)
                    feature("mic", "Record the room", "Cheerio needs your microphone for in-person meetings. It doesn’t record calls.")
                    feature(
                        "person.2", "Ask everyone first",
                        "Explain recording, transcription and any sharing. Get everyone’s agreement each time.")
                    feature(
                        "iphone", "Keep audio on iPhone",
                        "Audio expires after three days by default. Connect a server to sync meeting text.")
                case .speech:
                    Text("Speech on iPhone").font(.largeTitle.bold())
                    Text("Prepare speech for offline transcription or record now and transcribe later.").foregroundStyle(.secondary)
                    SpeechSetup()
                    feature("text.bubble", "On-device notes", intelligenceMessage)
                    Button("Connect Cheerio Server") { server = true }
                case .denied:
                    Text("Microphone access is off").font(.title.bold())
                    Text("Allow access in Settings to record a meeting. You can still read your notes.")
                    Button("Browse meetings") { capture.page = .library }
                }
            }.multilineTextAlignment(.center).padding(.horizontal, 26)
        }
        .safeAreaInset(edge: .bottom) {
            Group {
                switch step {
                case .welcome: Button("Continue") { Task { await capture.requestPermission() } }
                case .speech:
                    Button("Continue to Cheerio") {
                        UserDefaults.standard.set(true, forKey: "phoneSetup")
                        capture.openRecorder()
                    }
                case .denied:
                    Button("Open Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }
                }
            }.buttonStyle(PhoneButton()).padding()
        }
        .sheet(isPresented: $server) { NavigationStack { ServerView() }.presentationDragIndicator(.visible) }
    }

    private var intelligenceMessage: String {
        switch SystemLanguageModel.default.availability {
        case .available: "Cheerio can suggest a summary and follow-ups after the meeting."
        case .unavailable(.deviceNotEligible):
            "This model of iPhone doesn’t support Apple Intelligence. Recording and manual notes remain available."
        default: "Apple Intelligence isn’t ready. You can record without it."
        }
    }

    private func feature(_ symbol: String, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: symbol).font(.title2).foregroundStyle(Color.copper).frame(width: 28)
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.headline)
                Text(detail).font(.subheadline).foregroundStyle(.secondary)
            }.multilineTextAlignment(.leading)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct SpeechSetup: View {
    @Environment(CaptureSession.self) private var capture
    var body: some View {
        if let language = capture.installed {
            Label(language.localizedString(forIdentifier: language.identifier) ?? language.identifier, systemImage: "checkmark.circle")
        } else if capture.preparingSpeech {
            ProgressView("Installing speech…")
        } else {
            Button("Install speech for offline use", systemImage: "arrow.down.circle") { Task { await capture.installSpeech() } }
                .disabled(capture.state != .idle)
        }
    }
}
