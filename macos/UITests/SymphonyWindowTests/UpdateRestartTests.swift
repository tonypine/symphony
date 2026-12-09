import AppKit
import XCTest

// The UI half of the Update, Restart and rollback end-to-end test (macos/Tests/e2e/README.md). The
// harness, macos/Tests/e2e/update_restart_e2e.py, builds releases N and N+1, serves N+1 from a
// signed local feed, launches the app it installed in an isolated QA instance, and checks what only
// the machine shows: processes, the app folder, the logs and Symphony's state. Between those checks
// it runs one of these tests at a time, which drives the running app as a person does: it clicks
// the real status item and menu items, and reads and answers the real alerts through accessibility.
//
// Each test is one phase of a scenario. The harness names the running app (its bundle and process)
// and what the phase expects in a JSON file whose path it passes as SYMPHONY_E2E_PHASE (through
// xcodebuild's TEST_RUNNER_ prefix). Without it the tests skip, so the scheme's other runs (the
// manifest's HomeDragTests, QaAppearanceTests) never run them. They never launch an app: the app
// they drive is the harness's, with its own environment, and a test that finds it not running fails
// rather than open one with the Mac's.

final class UpdateRestartTests: XCTestCase {
    private var phase: Phase!
    private var app: StatusMenuApp!

    override func setUpWithError() throws {
        continueAfterFailure = false
        guard let path = ProcessInfo.processInfo.environment["SYMPHONY_E2E_PHASE"], !path.isEmpty else {
            throw XCTSkip("run by macos/Tests/e2e/update_restart_e2e.py, which names the app and the phase")
        }
        phase = try Phase(file: URL(fileURLWithPath: path))
        app = try StatusMenuApp(bundle: phase.app, pid: phase.pid)
    }

    // MARK: - Scenario 1: Update N -> N+1 while a run is active

    /// Start Symphony from the menu.
    func testStartSymphony() throws {
        try app.press("Start Symphony", within: 60)
    }

    /// Check for Updates… finds N+1; Update to vN+1, confirmed, waits for the active run.
    func testUpdateWaitsForTheActiveRun() throws {
        try app.press("Check for Updates…")
        let update = try phase.string("update_title")
        try app.press(update, within: 60)
        try app.answerAlert(button: "Update")
        // "Updating to vN+1: waiting for 1 agent run…" while the update drains.
        _ = try app.waitForLine("a line saying the update waits for 1 agent run", within: 120) {
            $0.title.lowercased().contains("waiting for 1 agent run")
        }
    }

    /// The relaunched N+1 shows "Updated to vN+1" once its health check has passed, and no alert.
    func testUpdatedLine() throws {
        let updated = try phase.string("updated_line")
        _ = try app.waitForLine("an enabled line starting '\(updated)'", within: 120) {
            $0.enabled && $0.title.hasPrefix(updated)
        }
        XCTAssertNil(app.openAlert(), "the updated app shows an alert: \(app.alertTexts())")
    }

    // MARK: - Between scenarios

    /// Quit Symphony, confirming when agent runs are active.
    func testQuit() throws {
        try app.press("Quit Symphony")
        if app.openAlert(within: 5) != nil {
            try app.answerAlert(button: "Quit")
        }
    }

    // MARK: - Scenario 2: N+1 fails its health check and is rolled back

    /// The restored N's "vN+1 was rolled back: …" line opens N+1's notes with the rollback steps above them, and its
    /// update check shows N+1 rolled back with Retry vN+1.
    func testRolledBackLineOpensTheNotes() throws {
        XCTAssertNil(app.openAlert(), "the restored app shows an alert: \(app.alertTexts())")
        let line = try phase.string("rolled_back_line")
        _ = try app.waitForLine("an enabled '\(line)'", within: 30) { $0.enabled && $0.title == line }
        try app.press(line)
        guard let notes = app.openAlert(within: 15) else { throw stop("'\(line)' opened no window") }
        let texts = app.alertTexts(notes)
        XCTAssertTrue(texts.contains(try phase.string("notes_title")), "the notes window's heading: \(texts)")
        XCTAssertTrue(texts.contains(try phase.string("notes_message")), "the notes window's message: \(texts)")
        // Compared as one line each, so a failure reads whole in the log. Accessibility hands over only a text view's
        // first 512 or so characters: the window shows the notes when what it hands over opens them.
        let shown = Self.oneLine(app.alertNotes(notes))
        let served = Self.oneLine(try phase.string("notes"))
        XCTAssertTrue(
            served.hasPrefix(shown) && shown.count >= min(served.count, 400),
            "the notes window shows \(shown.debugDescription), the feed serves \(served.debugDescription)"
        )
        notes.buttons["Close"].click()
        try checkPinned()
    }

    private static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    // MARK: - Scenario 3: N+1 can't start at all

    /// Retry vN+1, confirmed.
    func testRetry() throws {
        try app.press(try phase.string("retry_title"), within: 60)
        try app.answerAlert(button: "Update")
    }

    /// The restored N says why N+1 was rolled back, naming the update log, and shows it rolled back with Retry.
    func testRolledBackAfterAnUnlaunchableUpdate() throws {
        let start = try phase.string("rolled_back_prefix")
        let line = try app.waitForLine("an enabled line starting '\(start)'", within: 30) {
            $0.enabled && $0.title.hasPrefix(start)
        }
        XCTAssertTrue(line.title.hasSuffix("/logs/update.log"), "the rollback's reason doesn't name the update log: \(line.title)")
        try checkPinned()
    }

    /// The menu shows the pinned release and Retry for it.
    private func checkPinned() throws {
        let pinned = try phase.string("pinned_line")
        try app.waitForLine("'\(pinned)'", within: 60) { $0.title == pinned }
        let retry = try phase.string("retry_title")
        XCTAssertTrue(app.lastMenu.contains { $0.title == retry }, "the menu has no '\(retry)': \(app.lastMenu.map(\.title))")
    }
}

/// What the harness asks of one phase: the app to drive and the strings it expects.
struct Phase {
    let app: URL
    let pid: pid_t
    private let values: [String: Any]

    init(file: URL) throws {
        let data = try Data(contentsOf: file)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let app = object["app"] as? String, let pid = (object["pid"] as? NSNumber)?.int32Value
        else { throw stop("the phase file \(file.path) names no app and pid") }
        self.app = URL(fileURLWithPath: app).standardizedFileURL
        self.pid = pid
        values = object
    }

    func string(_ key: String) throws -> String {
        guard let value = values[key] as? String else { throw stop("the phase file has no '\(key)'") }
        return value
    }
}

/// A line of the status item's menu.
struct MenuLine: CustomStringConvertible {
    let title: String
    let enabled: Bool

    var description: String { enabled ? title : "\(title) (disabled)" }
}

/// The running app the harness launched, driven through its status item.
final class StatusMenuApp {
    let app: XCUIApplication
    /// The menu as the last look at it found it.
    private(set) var lastMenu: [MenuLine] = []

    /// Attaches to the app at `bundle` running as `pid`; fails when it isn't running, so no other copy is launched.
    init(bundle: URL, pid: pid_t) throws {
        guard let running = NSRunningApplication(processIdentifier: pid), !running.isTerminated,
              running.bundleURL?.standardizedFileURL.resolvingSymlinksInPath() == bundle.resolvingSymlinksInPath()
        else { throw stop("the app \(bundle.path) is not running as pid \(pid)") }
        app = XCUIApplication(url: bundle)
        app.activate()
    }

    private var statusItem: XCUIElement { app.statusItems.firstMatch }

    /// Opens the status item's menu and returns it.
    private func openMenu() throws -> XCUIElement {
        guard statusItem.waitForExistence(timeout: 10) else { throw stop("the app shows no status item") }
        statusItem.click()
        let menu = statusItem.menus.firstMatch
        if menu.waitForExistence(timeout: 3) { return menu }
        let anyMenu = app.menus.firstMatch
        guard anyMenu.waitForExistence(timeout: 2) else { throw stop("the status item opened no menu") }
        return anyMenu
    }

    private func closeMenu() {
        app.typeKey(.escape, modifierFlags: [])
    }

    /// The menu's visible lines, read in one look, then the menu closed.
    func readMenu() throws -> [MenuLine] {
        let menu = try openMenu()
        defer { closeMenu() }
        let lines = try menu.snapshot().children
            .filter { $0.elementType == .menuItem && !$0.title.isEmpty }
            .map { MenuLine(title: $0.title, enabled: $0.isEnabled) }
        lastMenu = lines
        return lines
    }

    /// The first line `matches` finds in the menu within `seconds`, looking every second.
    @discardableResult
    func waitForLine(_ description: String, within seconds: TimeInterval, _ matches: (MenuLine) -> Bool) throws -> MenuLine {
        let deadline = Date().addingTimeInterval(seconds)
        while true {
            if let line = try readMenu().first(where: matches) { return line }
            if Date() > deadline { throw stop("timed out after \(Int(seconds))s waiting for \(description); the menu: \(lastMenu)") }
            Thread.sleep(forTimeInterval: 1)
        }
    }

    /// Clicks the menu item titled `title` once it is enabled, as a person does.
    func press(_ title: String, within seconds: TimeInterval = 30) throws {
        let deadline = Date().addingTimeInterval(seconds)
        while true {
            let menu = try openMenu()
            let item = menu.menuItems.matching(NSPredicate(format: "title == %@", title)).firstMatch
            if item.exists, item.isEnabled {
                item.click()
                print("pressed '\(title)'")
                return
            }
            lastMenu = (try? menu.snapshot().children.filter { $0.elementType == .menuItem && !$0.title.isEmpty }
                .map { MenuLine(title: $0.title, enabled: $0.isEnabled) }) ?? []
            closeMenu()
            if Date() > deadline { throw stop("'\(title)' wasn't enabled within \(Int(seconds))s; the menu: \(lastMenu)") }
            Thread.sleep(forTimeInterval: 1)
        }
    }

    /// The alert the app shows, if one opens within `seconds`.
    func openAlert(within seconds: TimeInterval = 0) -> XCUIElement? {
        // An NSAlert run modally is a dialog window.
        waitForValue(seconds, every: 0.25) { app.dialogs.firstMatch.exists ? app.dialogs.firstMatch : nil }
    }

    /// Clicks `button` on the alert the app shows within 30 seconds.
    func answerAlert(button: String) throws {
        guard let alert = openAlert(within: 30) else { throw stop("no alert to answer with '\(button)'") }
        let target = alert.buttons[button]
        guard target.exists else { throw stop("the alert has no '\(button)': \(alertTexts(alert))") }
        print("answered '\(alertTexts(alert).first ?? "")' with '\(button)'")
        target.click()
    }

    /// The texts an alert shows: its heading, then its message.
    func alertTexts(_ alert: XCUIElement? = nil) -> [String] {
        guard let alert = alert ?? openAlert(), let snapshot = try? alert.snapshot() else { return [] }
        return Self.descendants(snapshot).filter { $0.elementType == .staticText }
            .compactMap { ($0.value as? String) ?? $0.label }.filter { !$0.isEmpty }
    }

    /// The text of the alert's text view: the release notes.
    func alertNotes(_ alert: XCUIElement) -> String {
        guard let snapshot = try? alert.snapshot() else { return "" }
        return Self.descendants(snapshot).first { $0.elementType == .textView }.flatMap { $0.value as? String } ?? ""
    }

    private static func descendants(_ snapshot: XCUIElementSnapshot) -> [XCUIElementSnapshot] {
        snapshot.children.flatMap { [$0] + descendants($0) }
    }
}
