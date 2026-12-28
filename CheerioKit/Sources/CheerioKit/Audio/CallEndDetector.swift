import Foundation

/// Whether the call apps on this Mac are using audio right now, at one moment.
public struct CallAudioActivity: Equatable, Sendable {
    /// A call app is reading from a microphone.
    public var isUsingMicrophone: Bool
    /// A call app has an audio output running, whether or not it's making a sound.
    public var isPlayingAudio: Bool

    public init(isUsingMicrophone: Bool, isPlayingAudio: Bool) {
        self.isUsingMicrophone = isUsingMicrophone
        self.isPlayingAudio = isPlayingAudio
    }
}

/// Decides when the call being recorded has ended, from which apps are using audio.
///
/// A call app holds the microphone for the length of a call and lets go when you
/// leave. Letting go isn't proof by itself, because some apps also do it when you
/// mute, so what the app's *output* is doing settles how long to wait:
///
/// - Output stopped too: the call is over once that has held for ``settleTime``.
/// - Output still running: you may be muted and listening, or the browser may be
///   playing something else. Over only after ``quietTime`` with nobody heard.
///
/// Even then it only starts a countdown. Stopping early loses part of a meeting,
/// which can't be recovered, while running on for a minute costs nothing.
///
/// A value type with explicit dates and no timer, like ``ProcessingHoldWindow``:
/// `CaptureSession` owns the clock and the Core Audio reads.
public struct CallEndDetector: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        /// No call seen yet. An in-person recording stays here and is never stopped.
        case waitingForCall
        case inCall
        /// The call looks over. Recording stops at `deadline` unless the call
        /// comes back or the user keeps recording.
        case ending(deadline: Date)
        /// The deadline passed without either. Terminal.
        case ended
    }

    /// How long an app has to hold the microphone to count as a call, so that a few
    /// words of browser dictation in a face-to-face meeting don't.
    public static let minimumCallDuration: TimeInterval = 30
    /// Rides out the gap when an app switches microphones or moves rooms.
    public static let settleTime: TimeInterval = 10
    public static let quietTime: TimeInterval = 3 * 60
    /// How long the user has to say "keep recording", or to rejoin a dropped call.
    public static let countdown: TimeInterval = 60

    public private(set) var phase: Phase = .waitingForCall
    private var microphoneInUseSince: Date?
    private var microphoneReleasedAt: Date?
    private var outputStoppedAt: Date?

    public init() {}

    public var deadline: Date? {
        if case .ending(let deadline) = phase { deadline } else { nil }
    }

    /// Call every couple of seconds while recording.
    ///
    /// - Parameter lastHeardOthers: when speech last arrived on the system-audio channel.
    public mutating func observe(_ activity: CallAudioActivity, lastHeardOthers: Date?, at now: Date) {
        switch phase {
        case .waitingForCall:
            guard activity.isUsingMicrophone else {
                microphoneInUseSince = nil
                return
            }
            let since = microphoneInUseSince ?? now
            microphoneInUseSince = since
            if now.timeIntervalSince(since) >= Self.minimumCallDuration { phase = .inCall }

        case .inCall:
            guard !activity.isUsingMicrophone else {
                microphoneReleasedAt = nil
                outputStoppedAt = nil
                return
            }
            let releasedAt = microphoneReleasedAt ?? now
            microphoneReleasedAt = releasedAt

            let isOver: Bool
            if activity.isPlayingAudio {
                outputStoppedAt = nil
                let quietSince = max(releasedAt, lastHeardOthers ?? releasedAt)
                isOver = now.timeIntervalSince(quietSince) >= Self.quietTime
            } else {
                let stoppedAt = outputStoppedAt ?? now
                outputStoppedAt = stoppedAt
                isOver = now.timeIntervalSince(stoppedAt) >= Self.settleTime
            }
            if isOver { phase = .ending(deadline: now.addingTimeInterval(Self.countdown)) }

        case .ending(let deadline):
            if activity.isUsingMicrophone {
                microphoneReleasedAt = nil
                outputStoppedAt = nil
                phase = .inCall
            } else if outputStoppedAt == nil, activity.isPlayingAudio, let lastHeardOthers,
                lastHeardOthers > deadline.addingTimeInterval(-Self.countdown)
            {
                // Quiet was the only evidence, and it's over: someone muted is still
                // listening. Not when the output had stopped, because then this is
                // more likely a video played after hanging up.
                phase = .inCall
            } else if now >= deadline {
                phase = .ended
            }

        case .ended:
            break
        }
    }

    /// The user wants to go on. Nothing stops this recording now unless another
    /// call starts and ends.
    public mutating func keepRecording() {
        self = CallEndDetector()
    }
}

/// Which apps count as call apps.
///
/// A list rather than "anything using the microphone", because dictation tools and
/// other recorders use it too, and would make a call look as if it never ended.
public enum CallApps {
    /// Matched as prefixes, because browsers and Electron apps do their audio in a
    /// helper process (`com.google.Chrome.helper`), as do beta builds.
    static let bundleIDPrefixes = [
        // Browsers, for Google Meet and every other call in a tab.
        "com.google.Chrome", "org.chromium.Chromium", "com.microsoft.edgemac", "com.brave.Browser",
        "company.thebrowser.", "com.vivaldi.Vivaldi", "com.operasoftware.Opera", "ai.perplexity.comet",
        "com.openai.atlas", "org.mozilla.", "app.zen-browser.zen",
        // Safari and its web apps do their audio in WebKit's shared process.
        "com.apple.Safari", "com.apple.WebKit.",
        // Call apps. FaceTime's audio runs in a system process.
        "us.zoom.", "com.microsoft.teams", "com.cisco.webex", "Cisco-Systems.Spark", "com.apple.FaceTime",
        "com.apple.avconferenced", "com.tinyspeck.slackmacgap", "com.hnc.Discord", "net.whatsapp.WhatsApp",
        "org.whispersystems.signal-desktop",
    ]

    public static func contains(bundleID: String) -> Bool {
        let bundleID = bundleID.lowercased()
        return bundleIDPrefixes.contains { bundleID.hasPrefix($0.lowercased()) }
    }
}

/// Whether a recording stops by itself when its call ends. On unless turned off.
public enum CallEndSettings {
    public static let stopsRecordingKey = "stopRecordingWhenCallEnds"

    /// `object(forKey:)`, because `bool(forKey:)` reads a switch nobody has touched
    /// as off. See ``NotificationSettings``.
    public static func stopsRecording(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: stopsRecordingKey) as? Bool ?? true
    }
}
