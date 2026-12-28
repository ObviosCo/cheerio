import Foundation
import Testing

@testable import CheerioKit

@Suite struct CallEndDetectorTests {
    private static let inCall = CallAudioActivity(isUsingMicrophone: true, isPlayingAudio: true)
    private static let outputOnly = CallAudioActivity(isUsingMicrophone: false, isPlayingAudio: true)
    private static let silent = CallAudioActivity(isUsingMicrophone: false, isPlayingAudio: false)

    private let start = Date(timeIntervalSinceReferenceDate: 0)

    private func at(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

    /// Observes every two seconds across `range`, the way the app does.
    private func run(
        _ detector: inout CallEndDetector, _ activity: CallAudioActivity, _ range: ClosedRange<Int>,
        heardOthers: TimeInterval? = nil
    ) {
        for second in stride(from: range.lowerBound, through: range.upperBound, by: 2) {
            detector.observe(activity, lastHeardOthers: heardOthers.map(at), at: at(TimeInterval(second)))
        }
    }

    private func detectorInCall() -> CallEndDetector {
        var detector = CallEndDetector()
        run(&detector, Self.inCall, 0...60)
        #expect(detector.phase == .inCall)
        return detector
    }

    @Test func leavingACallStartsTheCountdownThenEnds() {
        var detector = detectorInCall()
        run(&detector, Self.silent, 62...70)
        #expect(detector.phase == .inCall)
        run(&detector, Self.silent, 72...72)
        #expect(detector.deadline == at(132))
        run(&detector, Self.silent, 74...130)
        #expect(detector.deadline == at(132))
        run(&detector, Self.silent, 132...132)
        #expect(detector.phase == .ended)
    }

    @Test func aRecordingWithNoCallNeverEnds() {
        var detector = CallEndDetector()
        run(&detector, Self.silent, 0...3_600)
        #expect(detector.phase == .waitingForCall)
        run(&detector, Self.outputOnly, 3_602...7_200)
        #expect(detector.phase == .waitingForCall)
    }

    @Test func briefDictationIsNotACall() {
        var detector = CallEndDetector()
        run(&detector, Self.inCall, 0...20)
        run(&detector, Self.silent, 22...24)
        run(&detector, Self.inCall, 26...50)
        run(&detector, Self.silent, 52...600)
        #expect(detector.phase == .waitingForCall)
    }

    @Test func aShortGapInTheMicrophoneIsIgnored() {
        var detector = detectorInCall()
        run(&detector, Self.silent, 62...68)
        run(&detector, Self.inCall, 70...72)
        run(&detector, Self.silent, 74...82)
        #expect(detector.phase == .inCall)
    }

    @Test func mutedWhileOthersTalkIsStillACall() {
        var detector = detectorInCall()
        for second in stride(from: 62, through: 1_800, by: 2) {
            // Someone speaks once a minute.
            let heard = at(TimeInterval(second / 60 * 60))
            detector.observe(Self.outputOnly, lastHeardOthers: heard, at: at(TimeInterval(second)))
        }
        #expect(detector.phase == .inCall)
    }

    @Test func outputLeftRunningEndsOnceNobodyHasSpokenForAWhile() {
        var detector = detectorInCall()
        run(&detector, Self.outputOnly, 62...278, heardOthers: 100)
        #expect(detector.phase == .inCall)
        run(&detector, Self.outputOnly, 280...280, heardOthers: 100)
        #expect(detector.deadline == at(340))
    }

    @Test func speechFromBeforeTheMicrophoneWasReleasedDoesNotShortenTheWait() {
        var detector = detectorInCall()
        run(&detector, Self.outputOnly, 300...478, heardOthers: 10)
        #expect(detector.phase == .inCall)
        run(&detector, Self.outputOnly, 480...480, heardOthers: 10)
        #expect(detector.deadline != nil)
    }

    @Test func rejoiningCancelsTheCountdown() {
        var detector = detectorInCall()
        run(&detector, Self.silent, 62...100)
        #expect(detector.deadline != nil)
        run(&detector, Self.inCall, 102...102)
        #expect(detector.phase == .inCall)
        // The next departure gets its full settling time again.
        run(&detector, Self.silent, 104...112)
        #expect(detector.phase == .inCall)
        run(&detector, Self.silent, 114...114)
        #expect(detector.deadline == at(174))
    }

    @Test func speechAfterALongSilenceCancelsTheCountdown() {
        var detector = detectorInCall()
        run(&detector, Self.outputOnly, 62...242)
        #expect(detector.deadline == at(302))
        run(&detector, Self.outputOnly, 244...260, heardOthers: 242)
        #expect(detector.deadline == at(302))
        run(&detector, Self.outputOnly, 262...262, heardOthers: 261)
        #expect(detector.phase == .inCall)
        run(&detector, Self.outputOnly, 264...440, heardOthers: 261)
        #expect(detector.phase == .inCall)
        run(&detector, Self.outputOnly, 442...442, heardOthers: 261)
        #expect(detector.deadline == at(502))
    }

    @Test func aVideoPlayedAfterHangingUpDoesNotCancelTheCountdown() {
        var detector = detectorInCall()
        run(&detector, Self.silent, 62...72)
        run(&detector, Self.outputOnly, 74...130, heardOthers: 74)
        #expect(detector.deadline == at(132))
        run(&detector, Self.outputOnly, 132...132, heardOthers: 131)
        #expect(detector.phase == .ended)
    }

    @Test func keepRecordingLastsUntilAnotherCallEnds() {
        var detector = detectorInCall()
        run(&detector, Self.silent, 62...80)
        detector.keepRecording()
        run(&detector, Self.silent, 82...3_600)
        #expect(detector.phase == .waitingForCall)

        run(&detector, Self.inCall, 3_602...3_640)
        run(&detector, Self.silent, 3_642...3_652)
        #expect(detector.deadline != nil)
    }
}

@Suite struct CallAppsTests {
    @Test(arguments: [
        "com.google.Chrome.helper", "com.google.Chrome.canary.helper", "com.apple.WebKit.GPU", "company.thebrowser.Browser.helper",
        "us.zoom.xos", "com.microsoft.teams2", "com.tinyspeck.slackmacgap.helper", "com.hnc.discord",
    ])
    func callAppsAndTheirHelpersCount(bundleID: String) {
        #expect(CallApps.contains(bundleID: bundleID))
    }

    @Test(arguments: ["", "co.obvios.cheerio.mac", "com.apple.VoiceMemos", "com.apple.CoreSpeech", "com.spotify.client", "com.granola.app"])
    func otherMicrophoneUsersDoNot(bundleID: String) {
        #expect(!CallApps.contains(bundleID: bundleID))
    }
}

@Suite struct CallEndSettingsTests {
    @Test func stopsUnlessTurnedOff() throws {
        let name = "CallEndSettingsTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }

        #expect(CallEndSettings.stopsRecording(in: defaults))
        defaults.set(false, forKey: CallEndSettings.stopsRecordingKey)
        #expect(!CallEndSettings.stopsRecording(in: defaults))
        defaults.set(true, forKey: CallEndSettings.stopsRecordingKey)
        #expect(CallEndSettings.stopsRecording(in: defaults))
    }
}
