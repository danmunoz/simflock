import XCTest

final class SampleAppUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testTappingAddRaisesTheCount() {
        let app = XCUIApplication()
        app.launch()
        let count = app.staticTexts["count"]
        XCTAssertTrue(count.waitForExistence(timeout: 30))
        XCTAssertEqual(count.label, "Count: 0")
        app.buttons["add"].tap()
        app.buttons["add"].tap()
        XCTAssertEqual(count.label, "Count: 2")
    }
}
