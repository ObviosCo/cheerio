import XCTest

final class PhoneSmokeTests: XCTestCase {
    @MainActor
    private func capture(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = "\(name).png"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func checkAutomaticSync(_ app: XCUIApplication) {
        let toggle = app.switches["Automatic sync"].firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        XCTAssertEqual(toggle.value as? String, "1")
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertEqual(toggle.value as? String, "0")
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    @MainActor
    func testCanOptOutBeforeConnecting() {
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-phoneSetup", "YES"]
        app.launch()
        XCTAssertTrue(app.buttons["Library"].waitForExistence(timeout: 20))
        app.buttons["Library"].tap()
        app.segmentedControls.buttons["Server"].tap()
        app.buttons["Connect Cheerio Server"].tap()
        XCTAssertTrue(app.buttons["Sign in with browser"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Sign in with browser"].isEnabled)
        checkAutomaticSync(app)
    }

    @MainActor
    func testMeetingUploadAndServerSettings() {
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-phoneSetup", "YES", "-previewMeetingSync"]
        app.launch()
        let upload = app.buttons["Upload meeting"]
        XCTAssertTrue(upload.waitForExistence(timeout: 20))
        XCTAssertFalse(app.staticTexts["Server history refreshed."].exists)
        capture("phone-meeting")
        upload.tap()
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        XCTAssertTrue(alert.staticTexts["Upload this meeting?"].exists)
        XCTAssertTrue(alert.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "work.example")).firstMatch.exists)
        let ids = NSPredicate(format: "label CONTAINS %@ OR label CONTAINS %@", "123456789012345678", "/cheerio/")
        XCTAssertFalse(app.staticTexts.matching(ids).firstMatch.exists)
        capture("phone-upload")
        alert.buttons["Cancel"].tap()
        app.buttons["Meeting options"].tap()
        app.buttons["Server settings"].tap()
        XCTAssertTrue(
            app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Casey Lee")).firstMatch.waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts.matching(ids).firstMatch.exists)
        capture("phone-server")
        checkAutomaticSync(app)
    }

    @MainActor
    func testConsentAndLocalNavigationWithoutStartingMicrophone() throws {
        let app = XCUIApplication()
        let languages = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launchArguments = languages + ["-phoneSetup", "NO"]
        app.launch()
        XCTAssertTrue(app.staticTexts["Meet Cheerio"].waitForExistence(timeout: 20))
        XCTAssertTrue(app.staticTexts["Ask everyone first"].exists)
        XCTAssertTrue(app.buttons["Continue"].exists)
        XCTAssertFalse(app.buttons["Stop"].exists)
        app.terminate()

        app.launchArguments = languages + ["-phoneSetup", "YES"]
        app.launch()
        XCTAssertTrue(app.staticTexts["Ready to record"].waitForExistence(timeout: 20))
        XCTAssertTrue(app.buttons["Everyone agrees · Record"].exists)
        app.buttons["Library"].tap()
        XCTAssertTrue(app.navigationBars["Meetings"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Record meeting"].exists)
        app.segmentedControls.buttons["Server"].tap()
        XCTAssertTrue(app.buttons["Connect Cheerio Server"].waitForExistence(timeout: 5))
        app.segmentedControls.buttons["On iPhone"].tap()
        app.buttons["Settings"].tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.descendants(matching: .any)["Privacy policy"].firstMatch.exists)
        app.buttons["Recorder"].tap()
        XCTAssertTrue(app.staticTexts["Ready to record"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Stop"].exists)
    }
}
