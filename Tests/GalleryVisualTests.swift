import XCTest

final class GalleryVisualTests: XCTestCase {
    @MainActor
    func testAuthorizeFixturePhotos() {
        continueAfterFailure = false

        let app = XCUIApplication()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let allow = springboard.buttons["Allow Full Access"].firstMatch

        app.launch()
        if allow.waitForExistence(timeout: 45) {
            allow.tap()
            XCTAssertTrue(allow.waitForNonExistence(timeout: 25))
        }
        XCTAssertTrue(app.staticTexts["图库"].firstMatch.waitForExistence(timeout: 25))
    }
}
