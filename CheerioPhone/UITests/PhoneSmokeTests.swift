import XCTest

final class PhoneSmokeTests: XCTestCase {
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
        app.buttons["Recorder"].tap()
        XCTAssertTrue(app.staticTexts["Ready to record"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Stop"].exists)
    }
}
