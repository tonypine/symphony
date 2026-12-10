import XCTest

final class HelloUITests: XCTestCase {
    func testGreets() {
        let app = XCUIApplication()
        app.launch()
        app.buttons["greet"].click()
        XCTAssertEqual(app.staticTexts["greeting"].value as? String ?? app.staticTexts["greeting"].label, "Hello, world!")
        let shot = app.windows.firstMatch.screenshot()
        XCTAssertGreaterThan(shot.pngRepresentation.count, 0)
    }
}
