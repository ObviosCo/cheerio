import XCTest

/// Photographs the app's screens from inside `xcodebuild test`, for the PR previews
/// `.github/workflows/screenshots.yml` posts.
///
/// This is the CI half of the screenshot harness. `Scripts/screenshots/capture.sh` is
/// the local half, and the two share everything that matters: the same seeded demo
/// store (`Scripts/screenshots/seed-store.sh`) and the same `ScreenshotMode` launch
/// arguments in the app target. Only the shutter differs — the script shoots windows
/// with `screencapture -l`, which needs Screen Recording granted to whoever invoked
/// it, and a GitHub runner has nobody to grant it. A UI test's own screenshot API
/// isn't reaching into another process's window the way `screencapture` is, so it
/// isn't gated the same way, which is the whole reason this target exists.
///
/// Two app configurations run in this one bundle:
///
/// - the **seeded** one, launched against the demo store the workflow seeded before
///   the test run — the library and Settings shots need meetings on screen;
/// - the **fresh** one, launched against an empty scratch home with the walkthrough's
///   completed flag explicitly off, which is what a genuine first run looks like.
///
/// Test methods don't depend on each other or on their order: the walkthrough's
/// completed flag is passed as a launch argument every time (the *argument* domain,
/// which is read-only and dies with the process) rather than left to whatever
/// `cfprefsd` is holding, because preferences resolve by uid and so ignore the
/// scratch home entirely.
@MainActor
final class ScreenshotCaptureTests: XCTestCase {
    /// Where the workflow seeded the demo store, as a home directory — i.e. the
    /// parent of `Library/Application Support/co.obvios.cheerio.mac`.
    ///
    /// `Scripts/screenshots/seed-store.sh` writes here by default and the workflow
    /// also passes it as `TEST_RUNNER_CHEERIO_SCREENSHOT_HOME` (xcodebuild forwards
    /// `TEST_RUNNER_`-prefixed variables to the test runner with the prefix
    /// stripped). The constant is the fallback so the two halves can't drift apart
    /// silently if that forwarding ever stops working.
    private static let defaultSeededHome = "/tmp/cheerio-screenshots-home"

    /// A second seeded store, written with `--skip-enrollment` — meetings exist but
    /// nobody is enrolled, which is what `testLibraryEmptyStateNoEnrollment` needs
    /// to show issue #125's prompt still confronting someone who has recorded
    /// without enrolling. Kept as a whole separate store rather than a flag toggled
    /// on the main one: the enrolled-roster shots (Settings → Participants, named
    /// speakers in the transcript) depend on that one actually having a roster.
    private static let defaultNoEnrollmentHome = "/tmp/cheerio-screenshots-home-no-enrollment"

    /// How long to wait for a window to appear. Generous because the first launch of
    /// the run pays for the model container opening on a cold runner.
    private static let windowTimeout: TimeInterval = 60

    /// Time to let a window finish arriving after it exists.
    ///
    /// `ScreenshotMode.applyAtLaunch` deliberately waits ~700ms before resizing (macOS
    /// restores the remembered frame after the first render) and another ~400ms before
    /// bringing a secondary window to the front, so a screenshot taken the instant a
    /// window exists catches the app mid-move. There's nothing observable to wait on
    /// for either, hence a sleep on this side too.
    private static let settle: TimeInterval = 3

    /// Launch arguments every shot passes: no update checks, no first-run walkthrough,
    /// a fixed window size so two runs are diffable by eye, and fixed values for the
    /// two things the empty-state dashboard would otherwise read off the clock.
    ///
    /// Those last two are #184's determinism fix, which this harness wants for its own
    /// reasons: `meetingsThisWeek` counts seeded meetings inside the current calendar
    /// week, and the tip rotates on `systemUptime`, so two captures of the same screen
    /// differed in a digit and a sentence for no reason a reviewer could act on. The
    /// numbers are what the demo store computes on a day its three newest meetings
    /// share a week.
    private static let libraryArguments = [
        "-SUEnableAutomaticChecks", "NO",
        "-SUAutomaticallyUpdate", "NO",
        "-onboardingHasCompleted", "YES",
        // Fit the runner's 1024 × 768 display. Retina release imagery uses
        // the separate local capture script at its original size.
        "-screenshotWindowSize", "980x680",
        "-screenshotActivityStats", "3,62,8",
        "-screenshotDashboardTip", "0",
    ]

    private var app: XCUIApplication?

    override func setUp() {
        continueAfterFailure = false
    }

    override func tearDown() async throws {
        await MainActor.run {
            app?.terminate()
            app = nil
        }
    }

    // MARK: - Library

    func testLibrary() throws {
        let app = try launchSeeded(Self.libraryArguments + ["-screenshotSelectMeeting", "1"])
        capture(soleWindow(of: app), named: "library")
    }

    func testLibraryTranscript() throws {
        let app = try launchSeeded(Self.libraryArguments)
        let window = soleWindow(of: app)
        // Start in the unselected library. The seeded title is unique there,
        // so opening the conversation also proves sidebar selection works.
        let title = "Call with Dana about the pilot"
        let row = window.descendants(matching: .any).matching(
            NSPredicate(format: "label == %@ OR value == %@ OR title == %@", title, title, title)
        ).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.click()
        let transcript = window.buttons["Show transcript"]
        XCTAssertTrue(transcript.waitForExistence(timeout: 5))
        transcript.click()
        let back = window.buttons["Back to notes"]
        XCTAssertTrue(back.waitForExistence(timeout: 5))
        Thread.sleep(forTimeInterval: 0.8)
        XCTAssertTrue(back.isHittable)
        capture(window, named: "library-transcript")
        assertAlignedTranscript(in: window)
        back.click()
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertTrue(transcript.isHittable)
    }

    func testInterruptedMeetingWithoutSpeech() throws {
        let app = try launchSeeded(Self.libraryArguments + ["-screenshotSelectMeeting", "8"])
        let window = soleWindow(of: app)
        assertVisible("Recording interrupted", in: window)
        assertVisible("No enhanced notes or transcript for this meeting.", in: window)
        XCTAssertFalse(window.buttons["Show transcript"].exists)
        capture(window, named: "library-interrupted")
    }

    func testInterruptedMeetingWithSpeech() throws {
        let app = try launchSeeded(Self.libraryArguments + ["-screenshotSelectMeeting", "9"])
        let window = soleWindow(of: app)
        assertVisible("Recording interrupted", in: window)
        assertVisible("No enhanced notes. You can read the transcript below.", in: window)
        window.buttons["Show transcript"].click()
        assertVisible("Did the new export work for both stores?", in: window)
        capture(window, named: "library-recovered-transcript")
    }

    private func assertVisible(_ phrase: String, in window: XCUIElement) {
        let element = window.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@ OR title CONTAINS %@", phrase, phrase, phrase)
        ).firstMatch
        XCTAssertTrue(element.wait(for: \.isHittable, toEqual: true, timeout: 5), "Missing “\(phrase)”")
    }

    /// The match comes near the end of the release meeting, below the
    /// first screen of dialogue. Opening a result still starts on notes.
    func testTranscriptSearch() throws {
        let app = try launchSeeded(Self.libraryArguments)
        let window = soleWindow(of: app)
        let field = window.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.click()
        field.typeText("symbolicated log")

        let title = "Wednesday sync — release planning"
        let row = window.descendants(matching: .any).matching(
            NSPredicate(format: "label == %@ OR value == %@ OR title == %@", title, title, title)
        ).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.click()
        let jump = window.buttons["Show first transcript match"]
        XCTAssertTrue(jump.wait(for: \.isHittable, toEqual: true, timeout: 5))
        jump.click()
        let phrase = "symbolicated log"
        let quote = window.staticTexts.matching(
            NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", phrase, phrase)
        ).firstMatch
        XCTAssertTrue(quote.wait(for: \.isHittable, toEqual: true, timeout: 5))
        let back = window.buttons["Back to notes"]
        XCTAssertTrue(back.wait(for: \.isHittable, toEqual: true, timeout: 5))
        capture(window, named: "library-transcript-search")
        back.click()
        XCTAssertTrue(jump.wait(for: \.isHittable, toEqual: true, timeout: 5))
        field.click()
        app.typeKey("a", modifierFlags: .command)
        app.typeKey(.delete, modifierFlags: [])
        XCTAssertTrue(window.buttons["Show transcript"].waitForExistence(timeout: 5))
    }

    /// The two names have different intrinsic widths. Check the rendered words,
    /// since a native macOS menu can discard layout inside its SwiftUI label.
    private func assertAlignedTranscript(in window: XCUIElement, stacked: Bool = false) {
        func line(startingWith prefix: String) -> XCUIElement {
            window.staticTexts.matching(
                NSPredicate(format: "label BEGINSWITH %@ OR value BEGINSWITH %@", prefix, prefix)
            ).firstMatch
        }
        let sam = line(startingWith: "How many of the four")
        let dana = line(startingWith: "Two, every day.")
        XCTAssertTrue(sam.waitForExistence(timeout: 5))
        XCTAssertTrue(dana.waitForExistence(timeout: 5))
        XCTAssertEqual(sam.frame.minX, dana.frame.minX, accuracy: 1)
        let speaker = window.descendants(matching: .any).matching(identifier: "transcript-speaker").firstMatch
        XCTAssertTrue(speaker.waitForExistence(timeout: 5))
        if stacked {
            XCTAssertLessThan(speaker.frame.midY, sam.frame.minY)
            XCTAssertLessThan(sam.frame.minX, speaker.frame.midX)
        } else {
            XCTAssertGreaterThan(sam.frame.minX, speaker.frame.maxX)
        }
    }

    /// The empty-state dashboard (#124): no `-screenshotSelectMeeting` argument, so
    /// nothing is selected and idle — the same state that used to render a bare
    /// "No meeting selected." A store with a full roster enrolled, so this is the
    /// dashboard *without* issue #125's voice-enrollment prompt on top of it; see
    /// `testLibraryEmptyStateNoEnrollment` for the other half.
    func testLibraryEmptyState() throws {
        let app = try launchSeeded(Self.libraryArguments)
        capture(soleWindow(of: app), named: "library-empty-state")
    }

    /// The same idle dashboard, against a store that has meetings but no enrolled
    /// voices — issue #125's prompt has to keep showing here, not just on a
    /// first-run library with nothing in it yet, since "recorded without
    /// enrolling" is exactly the person who needs it most.
    func testLibraryEmptyStateNoEnrollment() throws {
        let app = try launchNoEnrollment(Self.libraryArguments)
        capture(soleWindow(of: app), named: "library-empty-state-no-enrollment")
    }

    // MARK: - Library interactions and appearances

    func testSelectedNoteDark() throws {
        let app = try launchSeeded(Self.libraryArguments + ["-screenshotSelectMeeting", "1", "-screenshotAppearance", "dark"])
        capture(soleWindow(of: app), named: "library-dark")
    }

    func testCompactNoteHighContrast() throws {
        let compact = Self.libraryArguments.map { $0 == "980x680" ? "820x580" : $0 }
        let app = try launchSeeded(compact + ["-screenshotSelectMeeting", "2", "-screenshotAppearance", "contrast"])
        let window = soleWindow(of: app)
        capture(window, named: "library-compact-contrast")
        window.buttons["Show transcript"].click()
        let back = window.buttons["Back to notes"]
        XCTAssertTrue(back.waitForExistence(timeout: 5))
        XCTAssertTrue(back.wait(for: \.isHittable, toEqual: true, timeout: 5))
        capture(window, named: "library-transcript-compact-contrast")
        assertAlignedTranscript(in: window, stacked: true)
    }

    func testTranscriptDark() throws {
        // The design review has one name that fits a native menu and one
        // that wraps. The accessible control must carry the name in both.
        let app = try launchSeeded(Self.libraryArguments + ["-screenshotSelectMeeting", "5", "-screenshotAppearance", "dark"])
        let window = soleWindow(of: app)
        window.buttons["Show transcript"].click()
        let back = window.buttons["Back to notes"]
        XCTAssertTrue(back.wait(for: \.isHittable, toEqual: true, timeout: 5))
        capture(window, named: "library-transcript-dark")
        for speaker in ["Sam Whitfield", "Wren Halliday-Fernández"] {
            let label = "\(speaker), assigned automatically, not checked"
            let menu = window.descendants(matching: .any).matching(
                NSPredicate(
                    format: "identifier == %@ AND (label == %@ OR title == %@)", "transcript-speaker", label, label)
            ).firstMatch
            XCTAssertTrue(menu.waitForExistence(timeout: 5), "Missing transcript menu for \(speaker)")
        }
        back.click()
        XCTAssertTrue(window.buttons["Show transcript"].wait(for: \.isHittable, toEqual: true, timeout: 5))
    }

    func testRenameAndCancel() throws {
        let app = try launchSeeded(Self.libraryArguments + ["-screenshotSelectMeeting", "1"])
        let window = soleWindow(of: app)
        let rename = window.buttons["Rename meeting"]
        XCTAssertTrue(rename.waitForExistence(timeout: 5))
        rename.click()
        let cancel = app.buttons["Cancel"].firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        let field = app.textFields["Meeting name"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        capture(window, named: "rename-meeting")
        // No click on the field. The sheet should already have focus, and
        // cancelling this draft must leave the stored title unchanged.
        let original = try XCTUnwrap(field.value as? String)
        app.typeKey("a", modifierFlags: .command)
        app.typeKey(.delete, modifierFlags: [])
        XCTAssertFalse(app.buttons["Save"].firstMatch.isEnabled)
        app.typeText("Discard this draft")
        XCTAssertEqual(field.value as? String, "Discard this draft")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 5))
        rename.click()
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertEqual(field.value as? String, original)
        app.typeKey(.escape, modifierFlags: [])
    }

    func testEmptySearch() throws {
        let app = try launchSeeded(Self.libraryArguments)
        let window = soleWindow(of: app)
        let field = window.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.click()
        field.typeText("quasar")
        let empty = window.staticTexts.matching(
            NSPredicate(format: "value CONTAINS[c] %@ OR label CONTAINS[c] %@", "No meetings match", "No meetings match")
        ).firstMatch
        XCTAssertTrue(empty.waitForExistence(timeout: 5))
        capture(window, named: "search-empty")
        app.typeKey("a", modifierFlags: .command)
        app.typeKey(.delete, modifierFlags: [])
        XCTAssertTrue(empty.waitForNonExistence(timeout: 5))
        field.typeText("quasar")
        let clear = window.buttons["Clear search"].firstMatch
        XCTAssertTrue(clear.waitForExistence(timeout: 5))
        clear.click()
        XCTAssertTrue(empty.waitForNonExistence(timeout: 5))
    }

    func testRecordingDarkHighContrast() throws {
        let app = try launchSeeded(
            Self.libraryArguments + ["-screenshotRecordingPreview", "recording", "-screenshotAppearance", "contrastDark"])
        capture(soleWindow(of: app), named: "recording-contrast-dark")
    }

    // MARK: - Recording

    /// The live-recording pane, which this harness could never photograph before
    /// #164: it renders only while `CaptureSession` is actually capturing, and
    /// "Permissions and recordings" is explicit that nothing here starts one. What
    /// this shoots is `RecordingSurface` — `RecordingView`'s own content view —
    /// fed fixture values by `RecordingSurfacePreview`, with the session `.idle`.
    func testRecording() throws {
        let app = try launchSeeded(Self.libraryArguments + ["-screenshotRecordingPreview", "recording"])
        let window = soleWindow(of: app)
        capture(window, named: "recording")
        XCTAssertFalse(window.buttons["Start recording"].exists)
        XCTAssertTrue(window.buttons["Dismiss voice reminder"].exists)
        // RecordingIndicator combines its three signals into a single
        // accessible label, including a changing elapsed time.
        let status = window.descendants(matching: .any).matching(
            NSPredicate(
                format: "label BEGINSWITH %@ OR value BEGINSWITH %@ OR title BEGINSWITH %@", "Recording, ", "Recording, ", "Recording, ")
        ).firstMatch
        XCTAssertTrue(status.waitForExistence(timeout: 5))
        // No field click. Typing as the recording opens must go to notes
        // without replacing the meeting name or the existing scratchpad.
        app.typeText("fixture input")
        let editor = window.descendants(matching: .any).matching(
            NSPredicate(format: "value CONTAINS %@ AND value CONTAINS %@", "fixture input", "importer regression")
        ).firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
    }

    func testRecordingHolding() throws {
        let app = try launchSeeded(
            Self.libraryArguments + [
                "-screenshotRecordingPreview", "holding",
            ]
        )
        capture(soleWindow(of: app), named: "recording-holding")
    }

    // MARK: - Settings

    // Tab indices are the order of `SettingsView`'s TabView. SwiftUI keeps the
    // selection in this default, so passing it as a launch argument opens the tab
    // without a click — and the Settings window takes the selected tab's name as its
    // title, which is also how it's told apart from the library window behind it.

    func testSettingsGeneral() throws {
        try captureSettings(tab: 0, titled: "General", named: "settings-general")
    }

    func testSettingsPrivacy() throws {
        try captureSettings(tab: 1, titled: "Privacy", named: "settings-privacy")
    }

    func testSettingsParticipants() throws {
        try captureSettings(tab: 2, titled: "Participants", named: "settings-participants")
    }

    /// A dedicated capture rather than switching `settings-participants` itself
    /// into this state: that one is what the site publishes, and the empty
    /// "Add a voice" form is the more useful thing to show there.
    ///
    /// Nothing else reaches this: `VoiceEnrollmentRecorder`'s post-save
    /// acknowledgment (issue #128) only exists after 30 seconds of real audio
    /// and a write to the store, and "Permissions and recordings" above is
    /// explicit that this harness presses no button that starts one —
    /// `ScreenshotMode.showsVoiceEnrollmentConfirmation` is the only way in.
    func testSettingsParticipantsConfirmed() throws {
        try captureSettings(
            tab: 2,
            titled: "Participants",
            named: "settings-participants-confirmed",
            extraArguments: ["-screenshotVoiceEnrollmentConfirmed", "YES"]
        )
    }

    func testSettingsUpdates() throws {
        try captureSettings(tab: 4, titled: "Updates", named: "settings-updates")
    }

    func testSettingsSync() throws {
        try captureSettings(tab: 3, titled: "Sync", named: "settings-sync")
    }

    // MARK: - Onboarding

    /// The walkthrough as a first run actually reaches it: an empty home, and the
    /// completed flag off rather than absent (see the note on preferences above).
    ///
    /// The library window's `.defaultLaunchBehavior` is unconditionally `.automatic`
    /// (see #63 — conditioning it on the completed flag didn't reliably keep it from
    /// claiming launch on macOS 26 anyway), so it can legitimately open first here and
    /// hand off to the walkthrough itself rather than never appearing at all. That
    /// handoff is what's awaited below, rather than just "some window exists" — with
    /// both windows sharing this process for however briefly the handoff takes,
    /// racing a screenshot against it is exactly the flakiness #63 was about.
    func testOnboardingWelcome() throws {
        let app = launch(
            home: try freshHome(),
            arguments: [
                "-SUEnableAutomaticChecks", "NO",
                "-SUAutomaticallyUpdate", "NO",
                "-onboardingHasCompleted", "NO",
            ]
        )
        // Waits for the walkthrough's own content to exist, not for the library
        // window's absence — a fixed-length probe for the latter can't tell "the
        // library window isn't coming" from "the model container is still opening
        // and it just hasn't gotten there yet" (`windowTimeout`'s whole reason for
        // being generous). Treating the second as the first is the same race #63
        // was about, just moved into this test. "Get Started" is
        // `OnboardingWelcomeStepView`'s own button, so this can't pass on anything
        // else the app might show first.
        let getStarted = app.buttons["Get Started"]
        XCTAssertTrue(getStarted.waitForExistence(timeout: Self.windowTimeout), "The walkthrough never appeared.")
        // Only now ask whether the library window handed off — it's known to exist
        // eventually, if it exists at all, so there's no fixed-length guess left to
        // make, just confirmation that it isn't still mid-dismiss underneath.
        XCTAssertTrue(
            app.windows["Cheerio"].waitForNonExistence(timeout: Self.windowTimeout),
            "The library window opened but never handed off to the walkthrough."
        )
        // Matched positionally like the library, and for a stronger reason: the
        // walkthrough is `.hiddenTitleBar`, so matching it on "Welcome to Cheerio"
        // would rest on a title no title bar is drawing. With the handoff finished
        // it's also the only window left.
        capture(soleWindow(of: app), named: "onboarding-welcome")
    }

    /// Closing the walkthrough on a first run has to land in the library and stay
    /// there. The library window once kept its first-run content, so it closed itself
    /// and reopened the walkthrough every time.
    ///
    /// The one launch here that leaves the completed flag out of its arguments. The
    /// argument domain outranks what the app writes, so with the flag passed as "NO"
    /// the walkthrough could never finish. The saved flag is cleared instead, and put
    /// back afterward for anyone running this on a Mac that uses Cheerio.
    func testFirstRunEndsInLibrary() throws {
        let wasCompleted = Self.savedOnboardingCompleted()
        addTeardownBlock { Self.saveOnboardingCompleted(wasCompleted) }
        Self.saveOnboardingCompleted(false)

        let app = launch(
            home: try freshHome(),
            arguments: ["-SUEnableAutomaticChecks", "NO", "-SUAutomaticallyUpdate", "NO"]
        )
        let getStarted = app.buttons["Get Started"]
        XCTAssertTrue(getStarted.waitForExistence(timeout: Self.windowTimeout), "The walkthrough never appeared.")
        XCTAssertTrue(app.windows["Cheerio"].waitForNonExistence(timeout: Self.windowTimeout))
        // Clicking through one step also makes the walkthrough the key window,
        // which is what the close shortcut acts on.
        getStarted.click()
        let skip = app.buttons["Skip for now"]
        XCTAssertTrue(skip.waitForExistence(timeout: Self.windowTimeout))
        app.typeKey("w", modifierFlags: .command)

        let library = app.staticTexts["Your meeting notes"]
        XCTAssertTrue(library.waitForExistence(timeout: Self.windowTimeout), "The library never replaced the walkthrough.")
        // Long enough for a second handoff to show itself.
        Thread.sleep(forTimeInterval: Self.settle)
        XCTAssertTrue(library.exists, "The library closed again.")
        XCTAssertFalse(getStarted.exists || skip.exists, "The walkthrough came back.")
        XCTAssertEqual(app.windows.count, 1)
    }

    private nonisolated static let preferencesDomain = "co.obvios.cheerio.mac"
    private nonisolated static let onboardingCompletedKey = "onboardingHasCompleted"

    private nonisolated static func savedOnboardingCompleted() -> Bool {
        CFPreferencesGetAppBooleanValue(onboardingCompletedKey as CFString, preferencesDomain as CFString, nil)
    }

    private nonisolated static func saveOnboardingCompleted(_ completed: Bool) {
        let value: NSNumber? = completed ? NSNumber(value: true) : nil
        CFPreferencesSetAppValue(onboardingCompletedKey as CFString, value, preferencesDomain as CFString)
        CFPreferencesAppSynchronize(preferencesDomain as CFString)
    }

    /// Exercise the real navigation buttons without ever requesting access.
    func testOnboardingPermissions() throws {
        let window = try permissionWindow(showGuidance: false)
        assertVisible("Enable Microphone Access", in: window)
        capture(window, named: "onboarding-microphone")

        window.buttons["Skip for now"].click()
        assertVisible("Enable System Audio Access", in: window)
        capture(window, named: "onboarding-system-audio")

        window.buttons["Skip for now"].click()
        assertVisible("Optional. You can record without calendar access.", in: window)
        capture(window, named: "onboarding-calendar")

        window.buttons["Skip for now"].click()
        advancePastEnrollment(in: window)
        capture(window, named: "onboarding-finish")
        try closeWalkthrough()
    }

    func testOnboardingPermissionGuidance() throws {
        let window = try permissionWindow(showGuidance: true)
        assertVisible("Microphone access is off", in: window)
        assertVisible("To record, turn on Cheerio under Microphone.", in: window)
        capture(window, named: "onboarding-microphone-denied")

        window.buttons["Continue"].click()
        assertVisible("Cheerio can’t verify system audio access", in: window)
        assertVisible("Under Screen & System Audio Recording, check that Cheerio is on.", in: window)
        capture(window, named: "onboarding-system-audio-requested")

        window.buttons["Continue"].click()
        assertVisible("Calendar access is off", in: window)
        assertVisible("To use your calendar later, turn on Cheerio under Calendars.", in: window)
        capture(window, named: "onboarding-calendar-denied")

        window.buttons["Continue"].click()
        advancePastEnrollment(in: window)
        capture(window, named: "onboarding-finish-dark")
        try closeWalkthrough()
    }

    /// Reach the final screen in the same window. Stop before the button
    /// that would request microphone access or start a recording.
    private func advancePastEnrollment(in window: XCUIElement) {
        assertVisible("Put a name to your voice", in: window)
        window.buttons["Skip for now"].click()
        assertVisible("Recognize everyone, not just you", in: window)
        window.buttons["Continue"].click()
        assertVisible("Your first recording", in: window)
        let start = window.buttons["Start recording"]
        XCTAssertTrue(start.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertTrue(start.isEnabled)
    }

    /// Leave only the library to be restored when the test terminates the app.
    private func closeWalkthrough() throws {
        let app = try XCTUnwrap(self.app)
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(app.staticTexts["Your first recording"].waitForNonExistence(timeout: Self.windowTimeout))
        XCTAssertTrue(app.windows["Cheerio"].exists)
        XCTAssertTrue(app.windows.element(boundBy: 1).waitForNonExistence(timeout: Self.windowTimeout))
    }

    private func permissionWindow(showGuidance: Bool) throws -> XCUIElement {
        let app = launch(
            home: try freshHome(),
            arguments: Self.libraryArguments + [
                "-screenshotOnboardingStep", "1",
                "-screenshotPermissionGuidance", showGuidance ? "YES" : "NO",
                "-screenshotAppearance", showGuidance ? "dark" : "light",
            ]
        )
        // Keep the library open behind the walkthrough. Reopening the library
        // would run its launch hook again and bring the walkthrough back.
        let heading = "Hear your side of the conversation"
        XCTAssertTrue(app.staticTexts[heading].waitForExistence(timeout: Self.windowTimeout))
        Thread.sleep(forTimeInterval: Self.settle)
        XCTAssertTrue(app.windows["Cheerio"].exists)
        // Match by content, then keep the same window across step changes.
        return try XCTUnwrap(app.windows.allElementsBoundByIndex.first { $0.staticTexts[heading].exists })
    }

    // MARK: - Shots

    private func captureSettings(
        tab: Int,
        titled title: String,
        named name: String,
        extraArguments: [String] = []
    ) throws {
        let app = try launchSeeded(
            Self.libraryArguments + [
                "-screenshotOpenSettings", "YES",
                "-com_apple_SwiftUI_Settings_selectedTabIndex", String(tab),
            ] + extraArguments
        )
        let settings = window(of: app, titled: title)
        capture(settings, named: name)
        if title == "Sync" {
            XCTAssertTrue(settings.staticTexts["Record and take notes on this Mac without an account."].exists)
            let guide = settings.descendants(matching: .any)["server-setup-guide"]
            XCTAssertTrue(guide.waitForExistence(timeout: 5))
            XCTAssertTrue(guide.isHittable)
            let signIn = settings.buttons["Sign in"]
            XCTAssertTrue(signIn.waitForExistence(timeout: 5))
            XCTAssertFalse(signIn.isEnabled, "A blank server address must not start sign-in.")
            XCTAssertFalse(settings.buttons["Disconnect…"].exists)

            // Exercise the real Settings button and local address validation.
            // Preview mode keeps discovery, browser and Keychain access off.
            let field = settings.textFields.firstMatch
            XCTAssertTrue(field.waitForExistence(timeout: 5))
            field.click()
            field.typeText("http://server.example")
            XCTAssertTrue(signIn.isEnabled)
            signIn.click()
            let error = settings.staticTexts.matching(
                NSPredicate(
                    format: "value CONTAINS %@ OR label CONTAINS %@", "Enter the HTTPS address of your", "Enter the HTTPS address of your")
            ).firstMatch
            XCTAssertTrue(error.waitForExistence(timeout: 5))
            field.click()
            app.typeKey("a", modifierFlags: .command)
            app.typeKey(.delete, modifierFlags: [])
            XCTAssertFalse(signIn.isEnabled)
            field.typeText("https://server.example/cheerio/")
            XCTAssertTrue(error.waitForNonExistence(timeout: 5))
            XCTAssertTrue(signIn.isEnabled)
            XCTAssertFalse(settings.buttons["Disconnect…"].exists)
        }
    }

    /// Attaches the element's picture under a deterministic name.
    ///
    /// `.keepAlways` is what puts it in the `.xcresult` for a passing test — the
    /// default (`.deleteOnSuccess`) would leave the workflow with attachments only
    /// when something went wrong, which is the opposite of the point. The name is the
    /// filename the workflow publishes, via `suggestedHumanReadableName` in
    /// `xcresulttool`'s manifest.
    private func capture(_ element: XCUIElement, named name: String) {
        let attachment = XCTAttachment(screenshot: element.screenshot())
        attachment.name = "\(name).png"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    // MARK: - Launching

    /// Launches against the demo store the workflow seeded.
    private func launchSeeded(_ arguments: [String]) throws -> XCUIApplication {
        let home = ProcessInfo.processInfo.environment["CHEERIO_SCREENSHOT_HOME"] ?? Self.defaultSeededHome
        let store = URL(filePath: home).appending(path: "Library/Application Support/co.obvios.cheerio.mac")
        try XCTSkipUnless(
            FileManager.default.fileExists(atPath: store.path),
            """
            No seeded demo store at \(store.path).
            Run `Scripts/screenshots/seed-store.sh` first, or set CHEERIO_SCREENSHOT_HOME \
            (TEST_RUNNER_CHEERIO_SCREENSHOT_HOME for xcodebuild) to a home that has one. \
            These tests photograph a store full of invented meetings; they never open yours.
            """
        )
        return launch(home: URL(filePath: home), arguments: arguments)
    }

    /// Launches against the second seeded store — meetings, nobody enrolled. See
    /// `defaultNoEnrollmentHome`; `TEST_RUNNER_CHEERIO_SCREENSHOT_HOME_NO_ENROLLMENT`
    /// is this store's equivalent of `CHEERIO_SCREENSHOT_HOME` above.
    private func launchNoEnrollment(_ arguments: [String]) throws -> XCUIApplication {
        let home =
            ProcessInfo.processInfo.environment["CHEERIO_SCREENSHOT_HOME_NO_ENROLLMENT"]
            ?? Self.defaultNoEnrollmentHome
        let store = URL(filePath: home).appending(path: "Library/Application Support/co.obvios.cheerio.mac")
        try XCTSkipUnless(
            FileManager.default.fileExists(atPath: store.path),
            """
            No seeded demo store at \(store.path).
            Run `Scripts/screenshots/seed-store.sh --home \(home) --skip-enrollment` first, or set \
            CHEERIO_SCREENSHOT_HOME_NO_ENROLLMENT (TEST_RUNNER_CHEERIO_SCREENSHOT_HOME_NO_ENROLLMENT for \
            xcodebuild) to a home that has one. These tests photograph a store full of invented meetings; \
            they never open yours.
            """
        )
        return launch(home: URL(filePath: home), arguments: arguments)
    }

    /// An empty home, for the shots that have to look like a first run.
    private func freshHome() throws -> URL {
        let home = URL(filePath: NSTemporaryDirectory())
            .appending(path: "cheerio-screenshots-fresh-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        return home
    }

    /// `CFFIXED_USER_HOME` is what actually relocates `~/Library/Application Support`
    /// and the SwiftData store inside it: Foundation resolves the home directory
    /// through CoreFoundation, which reads that variable and ignores `HOME`. `HOME` is
    /// set as well, for anything that shells out.
    private func launch(home: URL, arguments: [String]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CFFIXED_USER_HOME"] = home.path
        app.launchEnvironment["HOME"] = home.path
        // The Keychain is shared even when the fixture home is isolated.
        // macOS can restore windows independently of the fixture home. Every
        // capture specifies its own starting window through the launch arguments.
        app.launchArguments =
            arguments + [
                "-screenshotDisableSync", "YES",
                "-ApplePersistenceIgnoreState", "YES",
                "-NSQuitAlwaysKeepsWindows", "NO",
            ]
        app.launch()
        self.app = app
        return app
    }

    // MARK: - Windows

    /// The app's one window, for the shots where it has exactly one.
    ///
    /// Matched positionally rather than by title, because neither of those windows has
    /// a title worth matching: the library's is the *selected meeting's* name, which
    /// moves with the demo data, and the walkthrough's title bar is hidden.
    private func soleWindow(of app: XCUIApplication) -> XCUIElement {
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: Self.windowTimeout), "The app never opened a window.")
        // A previous test can leave the pointer over a row or rename button.
        // Park it over empty title-bar space after the resize, then allow
        // enough time for AppKit to dismiss the previous native tooltip.
        Thread.sleep(forTimeInterval: Self.settle)
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.47, dy: 0.04)).hover()
        Thread.sleep(forTimeInterval: 0.8)
        return window
    }

    private func window(of app: XCUIApplication, titled title: String) -> XCUIElement {
        let window = app.windows[title]
        XCTAssertTrue(
            window.waitForExistence(timeout: Self.windowTimeout),
            "No window titled “\(title)” — the app opened \(app.windows.count) window(s)."
        )
        Thread.sleep(forTimeInterval: Self.settle)
        return window
    }
}
