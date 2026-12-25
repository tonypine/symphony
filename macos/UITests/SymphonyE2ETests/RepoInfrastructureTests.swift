import XCTest

// A repository's Infrastructure page in the Director's window, driven as a person drives it: an environment is made,
// its secret is set, its deploy is looked at and left, and it is about to be removed. The fixture (director-app/repos-infrastructure)
// answers the reads after the environment is made with it in the list, as Symphony does. How a hover, a focus and an
// open menu look in a live window is kept as pictures with the result; the words and the rules are unit tests.

final class RepoInfrastructureTests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    /// An environment from its first letter to the moment before it is removed.
    func testAnEnvironmentIsMadeLookedAtAndAboutToBeRemoved() throws {
        let page = InfrastructurePage(app: try launchSymphony("repos-infrastructure", page: "repos"))
        try page.open("repo-card-shop")
        try page.open("section-infrastructure")
        try page.button("Add an Environment…").click()

        // The name: the field takes the keyboard, and what is typed becomes the subdomain too.
        let name = try page.field("Name")
        name.click()
        page.keepPicture("the name's field has the keyboard")
        name.typeKey("a", modifierFlags: .command)
        name.typeText("preview")
        XCTAssertEqual(name.value as? String, "preview")
        XCTAssertEqual(try page.field("Subdomain of site").value as? String, "preview")

        // The pointer on a service lights those it goes with; on a switch that is off, it says why.
        try page.named("infrastructure-service-api").hover()
        page.keepPicture("the pointer is on a service")
        let apiSwitch = try page.found("label == 'api' AND identifier == 'director-switch'", "api's switch")
        XCTAssertFalse(apiSwitch.isEnabled, "api is needed by site, and its switch is on offer")
        apiSwitch.hover()
        let reason = try page.named("reason-tip")
        XCTAssertTrue(page.says("site depends on it", reason), "the bubble reads \(reason.label) \(String(describing: reason.value))")
        page.keepPicture("the pointer is on a switch that can't be moved")

        let host = try page.named("infrastructure-host-card-apps")
        page.scroll(to: host)
        host.hover()
        page.keepPicture("the pointer is on a host")

        let create = try page.button("Create Environment")
        XCTAssertTrue(page.wait(for: create, "isEnabled == true"), "Symphony checked the draft, and it can't be made")
        create.click()

        // Its page opens on what it needs first: the secret nobody has set. Saved, it is asked for no more.
        let secret = try page.named("infrastructure-variable-setup-secret")
        XCTAssertFalse(try page.button("Save SETUP_SECRET").isEnabled, "Save is on with no value")
        try page.button("Generate SETUP_SECRET").click()
        page.keepPicture("a generated secret")
        XCTAssertTrue(page.wait(for: try page.button("Save SETUP_SECRET"), "isEnabled == true"), "Save stays off with a generated secret")
        try page.button("Save SETUP_SECRET").click()
        _ = try page.found("label == 'Replace SETUP_SECRET…'", "the secret, set")
        XCTAssertTrue(secret.exists)

        // Back leads to the environments, and a card to its page, on the releases now.
        try page.crumb("Infrastructure").click()
        try page.open("infrastructure-environment-preview")
        try page.button("Deploy Latest c749c2d…").click()
        XCTAssertTrue(page.wait(for: try page.button("Deploy"), "isEnabled == true"), "the plan never came")
        page.keepPicture("the deploy's sheet")
        try page.found("label == 'Version' AND elementType == \(XCUIElement.ElementType.popUpButton.rawValue)", "the version's pop-up").click()
        let older = try page.found("label BEGINSWITH '785e85d, Buyers can leave a review of a product'", "an older version in the menu")
        page.keepPicture("the menu of versions")
        page.app.typeKey(.escape, modifierFlags: [])
        // A click while the menu is still closing is swallowed by it, and Cancel would never reach the sheet.
        let closed = waitForValue(10, every: 0.1) { older.exists && older.isHittable ? nil : true } ?? false
        XCTAssertTrue(closed, "Escape left the menu of versions open")
        try page.button("Cancel").click()
        XCTAssertTrue(page.app.sheets.firstMatch.isGone(within: 10), "Cancel left the deploy's sheet open")

        // Remove comes on once the name is whole.
        try page.found("label == 'More for preview'", "preview's menu").click()
        try page.found("label == 'Remove…' AND elementType == \(XCUIElement.ElementType.menuItem.rawValue)", "Remove… in preview's menu").click()
        let confirm = try page.field("Type preview to confirm")
        let remove = try page.button("Remove")
        XCTAssertFalse(remove.isEnabled, "Remove is on before the name is typed")
        page.keepPicture("the removal's sheet")
        confirm.click()
        confirm.typeText("previe")
        XCTAssertFalse(remove.isEnabled, "Remove is on with part of the name")
        confirm.typeText("w")
        XCTAssertTrue(page.wait(for: remove, "isEnabled == true"), "Remove stays off with the whole name")
        page.keepPicture("Remove is on")
        try page.button("Cancel").click()
    }
}

/// The page in a running app: its parts by the names and the words the app gives them.
private struct InfrastructurePage {
    let app: XCUIApplication

    // MARK: Finding

    /// The first element `format` holds for; stops the test, saying `what` is missing, when none shows.
    @discardableResult
    func found(_ format: String, _ what: String, file: StaticString = #filePath, line: UInt = #line) throws -> XCUIElement {
        let element = app.descendants(matching: .any).matching(NSPredicate(format: format)).firstMatch
        guard element.exists(within: 15) else {
            keepPicture("when it was not there")
            throw stop("the page does not show \(what)", file: file, line: line)
        }
        return element
    }

    func named(_ identifier: String, file: StaticString = #filePath, line: UInt = #line) throws -> XCUIElement {
        try found("identifier == '\(identifier)'", identifier, file: file, line: line)
    }

    func button(_ title: String, file: StaticString = #filePath, line: UInt = #line) throws -> XCUIElement {
        try found("label == '\(title)' AND elementType == \(XCUIElement.ElementType.button.rawValue)", "the button \(title)", file: file, line: line)
    }

    func field(_ label: String, file: StaticString = #filePath, line: UInt = #line) throws -> XCUIElement {
        try found("label == '\(label)' AND elementType == \(XCUIElement.ElementType.textField.rawValue)", "the field \(label)", file: file, line: line)
    }

    /// A link of the window bar's breadcrumb.
    func crumb(_ title: String, file: StaticString = #filePath, line: UInt = #line) throws -> XCUIElement {
        let link = try named("breadcrumb", file: file, line: line).descendants(matching: .any).matching(NSPredicate(format: "label == %@", title)).firstMatch
        guard link.exists(within: 15) else { throw stop("the breadcrumb does not show \(title)", file: file, line: line) }
        return link
    }

    // MARK: Doing

    func open(_ identifier: String, file: StaticString = #filePath, line: UInt = #line) throws {
        try named(identifier, file: file, line: line).click()
    }

    /// Scrolls the form until the middle of `element` is in the window.
    func scroll(to element: XCUIElement) {
        let window = app.windows.firstMatch.frame
        let form = app.scrollViews.containing(.any, identifier: element.identifier).firstMatch
        for _ in 0..<8 where element.frame.midY > window.maxY - 80 { form.scroll(byDeltaX: 0, deltaY: -200) }
    }

    /// Keeps the window as it is now with the result.
    func keepPicture(_ name: String) {
        let picture = XCTAttachment(screenshot: app.screenshot())
        picture.name = name
        picture.lifetime = .keepAlways
        XCTContext.runActivity(named: name) { $0.add(picture) }
    }

    // MARK: Expecting

    func wait(for element: XCUIElement, _ format: String) -> Bool {
        waitForValue(10) { NSPredicate(format: format).evaluate(with: element) ? true : nil } ?? false
    }

    /// A text's words are its label or its value.
    func says(_ words: String, _ element: XCUIElement) -> Bool { element.label == words || element.value as? String == words }
}
