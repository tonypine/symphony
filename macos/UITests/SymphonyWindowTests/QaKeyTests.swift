import XCTest

// Tests the QA driver's `key` command (`qa_key`) on an app menu's shortcuts, and its `click`
// command (`qa_click`) on SwiftUI controls, against the fixture app's key pad
// (QaFixture/KeyPad.swift). The pad has the Director's menus: it starts as a status-bar app
// (accessory), opens its window and turns into a regular app, as the Director does, and its main
// menu holds Settings… (⌘,), View › Inbox (⌘1) and Back (⌘[), and Window › Close (⌘W). A label in
// the window shows the last View command.
//
// Before TP-1469 the driver posted every key to the app's PID, and AppKit's menu never saw a ⌘
// shortcut sent that way: each of 1 to 3 did nothing.
//
// The window also holds a SwiftUI pane, as the Director's pages are: a button, a list, a link
// inside text and a button that opens a popover, with a label naming the last thing clicked. Its
// clicks go as a mouse sends them (`via: hid`), with no AXPress fallback.
//
// Before TP-1474 the driver posted clicks to the app's PID: they never went through the window
// server, SwiftUI's controls ignored them, and the driver pressed the control through
// accessibility instead (`fallback: AXPress`), so no click path was proven. Before TP-1513 the
// driver looked for a click's effect only in the first 1500 nodes, so a click that folded a run
// deep in a long ticket page read as a no-op and the driver pressed the run again with AXPress.

final class QaKeyTests: XCTestCase {
    private let driver = QaDriver()
    private var fixture: FixtureApp!

    override func setUpWithError() throws {
        continueAfterFailure = true
        try driver.requireAccessibility()
        fixture = try FixtureApp(pad: "key")
        guard waitFor(30, { onscreen("qa-key-fixture") && shown() != nil }) else {
            throw stop("[launch]: the fixture's window and its label never showed")
        }
    }

    override func tearDown() {
        fixture?.terminate()
        super.tearDown()
    }

    /// 1. ⌘[ runs Back and ⌘1 runs Inbox.
    func testCommandBracketRunsBackAndCommandOneRunsInbox() {
        checkShortcut("[", runs: "Back")
        checkShortcut("1", runs: "Inbox")
    }

    /// 2. ⌘, opens the Settings window.
    func testCommandCommaOpensSettings() {
        let reply = press(",")
        XCTAssertFalse(reply.failed, "[⌘, opens Settings]: key failed: \(reply)")
        XCTAssertTrue(waitFor { onscreen("qa-key-settings") }, "[⌘, opens Settings]: no Settings window")
    }

    /// 3. ⌘W closes the Settings window, then the main window.
    func testCommandWClosesSettingsThenTheMainWindow() throws {
        _ = press(",")
        guard waitFor(5, { onscreen("qa-key-settings") }) else { throw stop("[⌘W closes Settings]: no Settings window to close") }

        let settings = press("w")
        XCTAssertFalse(settings.failed, "[⌘W closes Settings]: key failed: \(settings)")
        XCTAssertTrue(waitFor { !onscreen("qa-key-settings") }, "[⌘W closes Settings]: Settings is still on screen")

        let main = press("w")
        XCTAssertFalse(main.failed, "[⌘W closes the main window]: key failed: \(main)")
        XCTAssertTrue(waitFor { !onscreen("qa-key-fixture") }, "[⌘W closes the main window]: the main window is still on screen")
    }

    /// 4. A plain key still reaches the focused field as typed text, through the app's PID.
    func testAPlainKeyTypesTextIntoTheFocusedField() {
        let reply = driver("key", fixture.pid, "x", "")
        XCTAssertFalse(reply.failed, "[a plain key types text]: \(reply)")
        XCTAssertEqual(reply.string("via"), "pid", "[a plain key types text]: \(reply)")
        let typed = waitFor {
            driver("ax-tree", fixture.pid, 40, 5, "AXTextField", "").matches.contains { $0.value == "x" }
        }
        XCTAssertTrue(typed, "[a plain key types text]: the field holds no 'x'")
    }

    /// 5. A click on the button and on a list row each take effect.
    func testAClickPressesAButtonAndSelectsAListRow() throws {
        try requirePaneReady()
        checkClick(find("Count", roles: ["AXButton"]), reads: "Count", "a click presses a button")
        checkClick(find("Row Alpha", roles: ["AXStaticText", "AXCell", "AXRow"]), reads: "Row Alpha", "a click selects a row")
    }

    /// 6. A click on the popover's button opens it, and a click on a point outside it closes it.
    ///
    /// The point outside is the window's empty content under the pane (its bottom-left corner, far
    /// from the popover and every control). Not on the title bar: there the window server takes the
    /// mouse-down for a window drag, and on the QA VM's macOS the app never sees it, so the popover
    /// stayed open ('Clicked: Popover', 2026-11-13). A click in the content always reaches the
    /// app's event loop, which is what closes a transient popover.
    func testAClickOpensThePopoverAndAClickOutsideClosesIt() throws {
        try requirePaneReady()
        checkClick(find("Details", roles: ["AXButton"]), reads: "Popover", "a click opens the popover")
        let window = driver("windows", fixture.pid).list("windows").first { ($0["title"] as? String) == "qa-key-fixture" }
        guard let frame = Frame(window?["frame"]) else {
            throw stop("[a click outside closes the popover]: the main window is not in the window list")
        }
        checkClick("\(Int(frame.x + 20)),\(Int(frame.y + frame.h - 20))", reads: "Closed", "a click outside closes the popover")
    }

    /// 7. A click on a button past the 1500 nodes the driver's window-wide change check reads (a
    ///    second window holds 1800 lines before it) flips its title, and the driver sees it instead
    ///    of pressing it again with AXPress (TP-1513).
    func testAClickFoldsAControlDeepInALongPane() throws {
        try requirePaneReady()
        let name = "a click folds a control deep in a long pane"
        guard checkClick(find("Collapse deep", roles: ["AXButton"]), reads: nil, name) else { return }
        XCTAssertTrue(waitFor { find("Expand deep", roles: ["AXButton"]) != nil }, "[\(name)]: the button still reads 'Collapse deep'")
    }

    /// 8. A click on a link inside text opens it.
    func testAClickOpensALinkInText() throws {
        try requirePaneReady()
        checkClick(find("the report", roles: ["AXLink", "AXStaticText"]), reads: "Link report", "a click opens a link in text")
    }

    // MARK: - Helpers

    private func onscreen(_ title: String) -> Bool {
        driver("windows", fixture.pid).list("windows").contains { window in
            (window["onscreen"] as? Bool) == true && (window["layer"] as? NSNumber)?.intValue == 0
                && (window["title"] as? String) == title
        }
    }

    /// The label's text: what the last View command showed.
    private func shown() -> String? {
        driver("ax-tree", fixture.pid, 40, 5, "AXStaticText", "Shown:").matches
            .map { $0.value.isEmpty ? $0.title : $0.value }.first { $0.hasPrefix("Shown:") }
    }

    /// The SwiftUI pane's label: what the last click reached.
    private func clicked() -> String? {
        driver("ax-tree", fixture.pid, 60, 20, "AXStaticText", "Clicked:").matches
            .map(\.text).first { $0.hasPrefix("Clicked:") }
    }

    /// The path of the first element whose text is `needle`, in the order of `roles`.
    private func find(_ needle: String, roles: [String]) -> String? {
        for role in roles {
            for match in driver("ax-tree", fixture.pid, 60, 20, role, needle).matches
            where [match.value, match.title, match.label].contains(needle) && match.frame != nil {
                return match.path
            }
        }
        return nil
    }

    private func press(_ key: String, _ modifiers: String = "command") -> Reply {
        let reply = driver("key", fixture.pid, key, modifiers)
        print("  key \(key) (\(modifiers.isEmpty ? "plain" : modifiers)): \(reply)")
        return reply
    }

    private func checkShortcut(_ key: String, runs expected: String) {
        let name = "⌘\(key) runs \(expected)"
        let reply = press(key)
        guard !reply.failed else { return XCTFail("[\(name)]: key failed: \(reply)") }
        XCTAssertTrue(waitFor { shown() == "Shown: \(expected)" }, "[\(name)]: the label reads \(String(describing: shown()))")
    }

    private func requirePaneReady() throws {
        guard waitFor(10, { clicked() == "Clicked: nothing" }) else {
            throw stop("[click pane]: the pane's label reads \(String(describing: clicked()))")
        }
    }

    /// Clicks a path or an `x,y` point as a mouse does, with no AXPress fallback, and checks the
    /// label reads `Clicked: expected` (the caller checks the effect itself when `expected` is nil).
    /// Whether the click went as a mouse's.
    @discardableResult
    private func checkClick(_ target: String?, reads expected: String?, _ name: String) -> Bool {
        guard let target else {
            XCTFail("[\(name)]: the target is not in the accessibility tree")
            return false
        }
        var reply = driver("click", fixture.pid, target, 1)
        if reply.errorCode == "covered" {
            clearSystemDialog(reply)
            reply = driver("click", fixture.pid, target, 1)
        }
        print("  click \(target): \(reply)")
        guard !reply.failed else {
            XCTFail("[\(name)]: click failed: \(reply)")
            return false
        }
        guard reply.string("via") == "hid", reply["fallback"] == nil else {
            XCTFail("[\(name)]: the click was not a mouse's: via \(String(describing: reply["via"])), fallback \(String(describing: reply["fallback"]))")
            return false
        }
        if let expected {
            XCTAssertTrue(waitFor { clicked() == "Clicked: \(expected)" }, "[\(name)]: the label reads \(String(describing: clicked()))")
        }
        return true
    }
}
