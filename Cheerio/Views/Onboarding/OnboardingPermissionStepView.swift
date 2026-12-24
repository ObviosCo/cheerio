import CheerioKit
import SwiftUI

/// One "explain, then request" screen — shared by all three permissions the
/// walkthrough asks for, so mic/system-audio/calendar stay one implementation
/// instead of three copies that drift. Explaining before requesting means the
/// system prompt lands as something the user was told to expect rather than a
/// surprise, and every branch below leaves the "Continue" button live — a denial
/// here is a fact to note, not a wall.
struct OnboardingPermissionStepView: View {
    enum Kind: CaseIterable, Equatable {
        case microphone
        case systemAudio
        case calendar

        var symbol: String {
            switch self {
            case .microphone: "mic.fill"
            case .systemAudio: "speaker.wave.2.fill"
            case .calendar: "calendar"
            }
        }

        var title: String {
            switch self {
            case .microphone: "Hear your side of the conversation"
            case .systemAudio: "Hear everyone else's side, too"
            case .calendar: "Match meetings to your calendar"
            }
        }

        var explanation: String {
            switch self {
            case .microphone:
                "Cheerio needs the microphone to start a recording. Your voice is transcribed on this Mac. Microphone audio stays here."
            case .systemAudio:
                "System audio lets Cheerio hear people on Zoom, Meet and Teams calls. macOS groups this permission with screen recording. Cheerio captures only audio."
            case .calendar:
                "Cheerio can use today’s calendar events to suggest when to record and name meetings for you."
            }
        }

        var isOptional: Bool { self == .calendar }

        var buttonLabel: String {
            switch self {
            case .microphone: "Enable Microphone Access"
            case .systemAudio: "Enable System Audio Access"
            case .calendar: "Enable Calendar Access"
            }
        }
    }

    enum Status: Equatable {
        case notRequested
        case requesting
        case granted
        case denied
        /// System audio has no status API — see `requestSystemAudio()`.
        case requested
    }

    let kind: Kind
    var onAdvance: () -> Void

    @State private var status: Status = .notRequested

    /// Only the presentation changes in a screenshot. A request for system
    /// audio cannot tell us whether the person granted or denied access.
    private var displayedStatus: Status {
        guard ScreenshotMode.showsPermissionGuidance else { return status }
        return kind == .systemAudio ? .requested : .denied
    }

    var body: some View {
        OnboardingScaffold(
            symbol: kind.symbol,
            title: kind.title,
            subtitle: kind.explanation
        ) {
            VStack(spacing: Theme.Space.x4) {
                if kind.isOptional, displayedStatus == .notRequested {
                    Label("Optional. You can record without calendar access.", systemImage: "info.circle")
                        .chText(.caption)
                }

                statusView
            }
        } footer: {
            OnboardingNavBar(primaryLabel: primaryLabel, onPrimary: onAdvance)
        }
    }

    @ViewBuilder private var statusView: some View {
        switch displayedStatus {
        case .notRequested, .requesting:
            // The state flips synchronously in the action, before the Task is
            // spawned: setting it inside `request()` left a window where a
            // double-click enqueued two requests (two EventKit prompts, or two
            // concurrent system-audio probe taps) before the button disabled.
            Button(kind.buttonLabel) {
                guard status != .requesting else { return }
                status = .requesting
                Task { await request() }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(status == .requesting)
        case .granted:
            StatusLabel(.success, "Access granted")
        case .denied, .requested:
            VStack(spacing: Theme.Space.x2) {
                switch kind {
                case .microphone: StatusLabel(.attention, "Microphone access is off")
                case .calendar: StatusLabel(.attention, "Calendar access is off")
                case .systemAudio: StatusLabel(.info, "Cheerio can’t verify system audio access")
                }
                VStack(spacing: Theme.Space.x1) {
                    Text("Open System Settings → Privacy & Security.")
                    switch kind {
                    case .microphone: Text("To record, turn on Cheerio under Microphone.")
                    case .calendar: Text("To use your calendar later, turn on Cheerio under Calendars.")
                    case .systemAudio: Text("Under Screen & System Audio Recording, check that Cheerio is on.")
                    }
                }
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 420)
            }
        }
    }

    private var primaryLabel: String {
        displayedStatus == .notRequested ? "Skip for now" : "Continue"
    }

    private func request() async {
        status = .requesting
        switch kind {
        case .microphone:
            let granted = await MicrophoneCapture.permission() == .granted
            status = granted ? .granted : .denied
        case .calendar:
            let granted = await CalendarService.shared.requestAccess()
            status = granted ? .granted : .denied
        case .systemAudio:
            await requestSystemAudio()
        }
    }

    /// There's no API to read system-audio TCC status directly: unlike the
    /// microphone, `AudioHardwareCreateProcessTap` reports `noErr` whether or not
    /// access was granted — a denial just means the tap silently delivers zeroes
    /// forever (see `SystemAudioTap` and ARCHITECTURE.md's App Sandbox gotcha,
    /// which is the same failure mode from a different cause). Claiming a
    /// granted/denied verdict here would be a guess dressed up as a fact.
    ///
    /// So instead of guessing, this runs the exact production code path — start a
    /// real tap, hold it open briefly, stop it — which is what actually triggers
    /// the one-time system prompt on a fresh install.
    ///
    /// It passes `logsSilenceVerdict: false`, though: the production path logs
    /// `SilenceWatch`'s verdict because minutes of silence during a real meeting
    /// really does mean a denied tap, but this probe only holds the tap open for
    /// ~1 second, purely to surface the TCC prompt. A quiet Mac — nobody talking,
    /// nothing playing — looks identical to a denied tap in that one second, so
    /// logging the verdict here would be a false "denied" alarm on a perfectly
    /// granted permission, not a diagnosis. See `SystemAudioTap.logsSilenceVerdict`.
    private func requestSystemAudio() async {
        let tap = SystemAudioTap(logsSilenceVerdict: false) { _ in }
        // Tap creation failing outright is rare and unrelated to TCC (see
        // `SystemAudioTap.TapError`) — `try?` means it's not worth dead-ending the
        // walkthrough over either way.
        //
        // `start()` can throw after partially creating the tap, the aggregate
        // device, or the IOProc (e.g. the aggregate is created but `AudioDeviceStart`
        // fails), so `stop()` runs unconditionally afterward rather than only on
        // success. That's safe because `stop()` guards every teardown step behind
        // the same "was this ever assigned" check `start()` uses when it assigns
        // the ID (`tapID`/`aggregateID` against `kAudioObjectUnknown`, `ioProcID`
        // against `nil`) — see `SystemAudioTap.stop()`. `CaptureSession` leans on
        // the same guarantee in `rollbackFailedStart()`, calling `systemTap?.stop()`
        // unconditionally after any failed `start()`.
        let started = (try? tap.start()) != nil
        if started {
            try? await Task.sleep(for: .seconds(1))
        }
        tap.stop()
        status = .requested
    }
}
