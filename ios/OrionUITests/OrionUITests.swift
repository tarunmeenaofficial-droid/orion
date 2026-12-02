import XCTest

/// Smoke test on the iPhone simulator (GitHub Actions): the app launches without crashing and the
/// first screens open. Screenshots are kept as test attachments and uploaded by the workflow.
final class OrionUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    func testLaunchAndFirstScreens() {
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15), "app did not start")
        snap("1-launch")

        let pair = app.buttons["Pair PC"]
        if pair.waitForExistence(timeout: 5) {
            pair.tap()
            sleep(2)
            snap("2-pairing")
            let manual = app.buttons["Enter code manually"]
            if manual.waitForExistence(timeout: 4) {
                manual.tap()
                sleep(1)
                snap("3-manual-code")
            }
        }
        XCTAssertEqual(app.state, .runningForeground, "the app stopped running (crash?)")
    }

    func testRelaunchIsStable() {
        let app = XCUIApplication()
        for _ in 0..<3 {
            app.launch()
            XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15))
            sleep(1)
            app.terminate()
        }
    }

    private func snap(_ name: String) {
        let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        a.name = name
        a.lifetime = .keepAlways
        add(a)
    }
}
