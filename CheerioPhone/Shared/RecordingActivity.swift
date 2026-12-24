import ActivityKit
import AppIntents
import Foundation

/// Only the opaque command token and clock cross the extension boundary.
struct RecordingActivity: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        enum Phase: String, Codable {
            case starting = "Starting"
            case recording = "Recording"
            case paused = "Paused"
            case interrupted = "Interrupted"
            case stalled = "Mic stopped"
            case stopped = "Stopped"
            case lowSpace = "Storage low"
            var running: Bool { self == .recording || self == .lowSpace }
            var symbol: String {
                switch self {
                case .recording: "circle.inset.filled"
                case .paused: "pause.fill"
                case .starting: "clock"
                case .stopped: "stop.fill"
                default: "exclamationmark.triangle.fill"
                }
            }
        }
        let phase: Phase
        let seconds: Int
        let anchor: Date
        let revision: Int
    }
    let token: String
    static let link = URL(string: "co.obvios.cheerio.ios:/recorder")!
}

struct RecorderCommand: LiveActivityIntent {
    static let title: LocalizedStringResource = "Control recording"
    static var isDiscoverable: Bool { false }
    static var authenticationPolicy: IntentAuthenticationPolicy { .requiresAuthentication }
    @Parameter(title: "Session") var token: String
    @Parameter(title: "Revision") var revision: Int
    @Parameter(title: "Finish") var finish: Bool

    init() {}
    init(token: String, revision: Int, finish: Bool) {
        self.token = token
        self.revision = revision
        self.finish = finish
    }

    @MainActor func perform() async throws -> some IntentResult {
        #if !WIDGET_EXTENSION
            await CaptureSession.current?.command(token: token, revision: revision, finish: finish)
        #endif
        return .result()
    }
}

struct OpenRecorder: AppIntent {
    static let title: LocalizedStringResource = "Open Cheerio recorder"
    static var supportedModes: IntentModes { .foreground }
    @MainActor func perform() async throws -> some IntentResult {
        #if !WIDGET_EXTENSION
            CaptureSession.current?.openRecorder()
        #endif
        return .result()
    }
}
