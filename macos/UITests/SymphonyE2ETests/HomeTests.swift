import XCTest

// Home in the Director's window, driven as a person drives it: hover, drag, click, scroll. Symphony.app's
// end-to-end suite (the manifest's `products[].e2e`), plain XCUITest: it needs no permission of the Mac,
// and a check XCUITest cannot make is made another way (how a drag looks while the button is held: the Gallery and
// HomeQueueComponentsTests; what each move sends: HomeQueueDragTests and HomeQueueEpicsTests).
//
// Each test is one story on a fresh launch of the app in QA mode, on a committed folder of API fixtures
// (Tests/Fixtures/director-app). The fixtures apply each move and start the app sends to the Home read that
// follows, as Symphony does, so the numbers and slots Home shows afterwards say what Symphony would have done.

final class HomeTests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    /// The queue: rows reorder, a refused move says why, a saved view holds the order still, a row takes a slot,
    /// and a title opens its ticket.
    func testTheQueueIsReorderedAndStartedByDragging() throws {
        let home = try launchHome("home-queue-drag")

        home.row("TP-1592").hover()
        XCTAssertTrue(home.wait(for: home.row("TP-1592"), "value == 'Drag handle'"), "under the pointer the row shows no drag handle")

        home.drag("TP-1605", above: "TP-1592")
        home.expectNumbers(["TP-1590": "1", "TP-1605": "2", "TP-1592": "3", "TP-1596": "4"])

        home.drag("TP-1596", above: "TP-1590")
        home.expectText("TP-1596 depends on TP-1590 and must stay below it.")
        home.expectNumbers(["TP-1590": "1", "TP-1605": "2", "TP-1592": "3", "TP-1596": "4"])

        // Under a saved view the rows keep their real numbers and none moves.
        home.app.buttons["In review"].click()
        XCTAssertTrue(home.row("TP-1596").waitForNonExistence(timeout: 10), "the saved view still shows TP-1596")
        home.drag("TP-1592", above: "TP-1590")
        home.expectNumbers(["TP-1590": "1", "TP-1592": "3"])
        home.app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'All tickets'")).firstMatch.click()
        home.expectNumbers(["TP-1590": "1", "TP-1605": "2", "TP-1592": "3", "TP-1596": "4"])

        // A row dropped on a slot starts there; the ticket that held the slot is the first in the queue.
        home.drag("TP-1605", onto: home.element("slot-card-1"))
        home.expectLabel(of: home.element("slot-card-1"), contains: "TP-1605")
        home.expectNumbers(["TP-1619": "1", "TP-1590": "2", "TP-1592": "3"])

        // Far down, past the queue's first page, the slots stand in a strip at the top and take a row as well.
        let farRow = try home.scrollToRow(numberedOver: 100)
        home.drag(farRow, onto: home.element("slot-line-2"))
        home.expectLabel(of: home.element("slot-line-2"), contains: farRow)
        home.scrollToTop()
        home.expectLabel(of: home.element("slot-card-2"), contains: farRow)
        home.expectNumbers(["TP-1594": "1", "TP-1619": "2"])

        home.expectPage(of: "TP-1590", opensFrom: home.row("TP-1590"))
        home.expectPage(of: "TP-1605", opensFrom: home.title(inCard: "slot-card-1"))
    }

    /// An epic in the queue: its row moves with its sub-tickets, they move among themselves and never above what
    /// they depend on, and the row folds.
    func testAnEpicInTheQueueMovesAndFoldsWithItsSubTickets() throws {
        let home = try launchHome("home-queue-epics")
        home.expectNumbers(["TP-1596": "3", "TP-975": "6", "TP-976": "6.1"])

        home.drag("TP-975", above: "TP-1596")
        home.expectNumbers(["TP-975": "3", "TP-976": "3.1", "TP-977": "3.2", "TP-978": "3.3", "TP-979": "3.4", "TP-1596": "4"])

        home.drag("TP-979", above: "TP-977")
        home.expectNumbers(["TP-976": "3.1", "TP-979": "3.2", "TP-977": "3.3", "TP-978": "3.4"])

        home.drag("TP-978", above: "TP-977")
        home.expectText("TP-978 depends on TP-977 and must stay below it.")
        home.expectNumbers(["TP-977": "3.3", "TP-978": "3.4"])

        // A click beside the title folds the epic, and unfolds it, and opens no page.
        home.clickNumber(of: "TP-975")
        XCTAssertTrue(home.row("TP-976").waitForNonExistence(timeout: 10), "the epic did not fold")
        home.clickNumber(of: "TP-975")
        XCTAssertTrue(home.row("TP-976").waitForExistence(timeout: 10), "the epic did not unfold")

        home.expectPage(of: "TP-979", opensFrom: home.row("TP-979"))
    }

    /// An epic in a slot: its card's lists open from its band, the sub-tickets to come reorder, and each title opens
    /// its own page.
    func testAnEpicInASlotListsItsSubTickets() throws {
        let home = try launchHome("home-queue-epic-slot")

        home.openUpcoming()
        home.expectNumbers(["TP-1623": "9", "TP-1624": "10", "TP-1607": "11"])

        home.drag("TP-1607", above: "TP-1623")
        home.expectNumbers(["TP-1607": "9", "TP-1623": "10", "TP-1624": "11"])

        home.drag("TP-1624", above: "TP-1623")
        home.expectText("TP-1624 depends on TP-1623 and must stay below it.")
        home.expectNumbers(["TP-1607": "9", "TP-1623": "10", "TP-1624": "11"])

        home.expectPage(of: "TP-1623", opensFrom: home.row("TP-1623"))
        home.expectPage(of: "TP-1597", opensFrom: home.element("epic-slot-band-1"))
        home.expectPage(of: "TP-1619", opensFrom: home.title(inCard: "slot-card-1"))

        home.element("epic-slot-done-count-1").click()
        home.expectPage(of: "TP-1622", opensFrom: home.element("done-row-TP-1622"))
    }

    /// Recently done: a done row's title opens its ticket.
    func testARecentlyDoneTicketOpens() throws {
        let home = try launchHome("home-queue")
        home.expectPage(of: "TP-1622", opensFrom: home.element("done-row-TP-1622"))
    }

    // MARK: - Launching

    /// The window's size when the app opens (DesignTokens.Layout), which macOS shrinks on a smaller screen.
    private static let windowSize = CGSize(width: 1440, height: 900)

    /// Launches the Symphony.app the scheme built on `fixture`, with a QA root of its own, and waits for Home.
    private func launchHome(_ fixture: String) throws -> Home {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("home-tests.\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // A config path, so the app opens no Settings at launch; with fixtures it never starts Symphony.
        let settings: [String: Any] = ["configPath": root.appendingPathComponent("symphony.yml").path, "startOnLaunch": false]
        try PropertyListSerialization.data(fromPropertyList: settings, format: .xml, options: 0)
            .write(to: root.appendingPathComponent("settings.plist"))

        let app = XCUIApplication(url: Built.macos.appendingPathComponent("build/Symphony.app"))
        app.launchEnvironment = [
            "SYMPHONY_BAR_QA_ROOT": root.path,
            "SYMPHONY_BAR_QA_API_FIXTURES": Built.macos.appendingPathComponent("Tests/Fixtures/director-app/\(fixture)").path,
            "SYMPHONY_BAR_QA_OPEN_VIEW": "overview",
        ]
        addTeardownBlock {
            app.terminate()
            try? FileManager.default.removeItem(at: root)
        }
        app.launch()

        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 40), "the app's window never showed")
        let size = window.frame.size
        XCTAssertTrue(
            size.width >= Self.windowSize.width && size.height >= Self.windowSize.height,
            "the screen is too small for these tests: Symphony's window is \(Int(size.width))x\(Int(size.height)), not "
                + "\(Int(Self.windowSize.width))x\(Int(Self.windowSize.height))"
        )
        let home = Home(app: app)
        XCTAssertTrue(home.row("TP-1590").waitForExistence(timeout: 30), "Home never showed the fixture's queue (no row TP-1590)")
        return home
    }
}

/// Home's page in a running app: its rows and slots by the names the app gives them, and what a person does there.
private struct Home {
    let app: XCUIApplication

    // MARK: Finding

    func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    func row(_ ticket: String) -> XCUIElement { element("queue-row-\(ticket)") }

    /// The ticket's title on a slot's card: the widest text there.
    func title(inCard identifier: String) -> XCUIElement {
        let texts = element(identifier).staticTexts.allElementsBoundByIndex
        return texts.max { $0.frame.width < $1.frame.width } ?? element(identifier)
    }

    /// Home's page, which scrolls.
    private var page: XCUIElement { app.scrollViews.firstMatch }

    // MARK: Doing

    /// Drags `ticket`'s row, by its middle, into the gap above `other`'s.
    func drag(_ ticket: String, above other: String) {
        bringIntoView(row(ticket), row(other))
        print("drag \(ticket) at y \(Int(row(ticket).frame.midY)) above \(other) at y \(Int(row(other).frame.minY)); page y \(Int(page.frame.minY))-\(Int(page.frame.maxY))")
        row(ticket).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).drop(at: row(other).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0)))
    }

    func drag(_ ticket: String, onto slot: XCUIElement) {
        XCTAssertTrue(slot.waitForExistence(timeout: 10), "\(slot) is not on Home")
        let middle = CGVector(dx: 0.5, dy: 0.5)
        row(ticket).coordinate(withNormalizedOffset: middle).drop(at: slot.coordinate(withNormalizedOffset: middle))
    }

    /// Clicks an epic's row in its number's cell, beside its title.
    func clickNumber(of ticket: String) {
        row(ticket).coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5)).withOffset(CGVector(dx: 18, dy: 0)).click()
    }

    /// Opens the sub-tickets to come under the first slot's epic, with the chevron at its band's left end.
    func openUpcoming() {
        let band = element("epic-slot-band-1")
        XCTAssertTrue(band.waitForExistence(timeout: 10), "slot 1 shows no epic band")
        band.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5)).withOffset(CGVector(dx: 8, dy: 0)).click()
        XCTAssertTrue(row("TP-1623").waitForExistence(timeout: 10), "the band's chevron opened no sub-tickets to come")
    }

    func scrollToTop() { page.scroll(byDeltaX: 0, deltaY: 100_000) }

    /// Scrolls down to a row numbered past `number` and names its ticket.
    func scrollToRow(numberedOver number: Int) throws -> String {
        let rows = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'queue-row-'"))
        for _ in 0..<12 {
            page.scroll(byDeltaX: 0, deltaY: -1000)
            let window = app.windows.firstMatch.frame
            // A row near the window's middle, clear of the strip above it and of the edges that scroll under a drag.
            let middle = rows.allElementsBoundByIndex.first { abs($0.frame.midY - window.midY) < 60 }
            if let middle, let shown = Int(Self.number(of: middle).replacingOccurrences(of: ",", with: "")), shown > number {
                return String(middle.identifier.dropFirst("queue-row-".count))
            }
        }
        throw stop("no row past number \(number) shows however far Home scrolls")
    }

    /// Scrolls until every one of `elements` is whole on the page and clear of the bands at its top and bottom edges
    /// where a drag scrolls the list (HomeQueueDrag.edge, 48 pt): a row cut by the page's edge is hittable in its shown
    /// part while its middle, where a drag takes it, lies off the page.
    private func bringIntoView(_ elements: XCUIElement...) {
        for element in elements { XCTAssertTrue(element.waitForExistence(timeout: 10), "\(element) is not on Home") }
        let clear = 56.0
        // The points the rows move for one unit of a scroll's delta, measured at each scroll.
        var pointsPerUnit = 1.0
        // A scroll that moves nothing is made once more: the page is at its end, or the scroll never reached it.
        var still = 0
        for _ in 0..<12 {
            let shown = page.frame
            let top = elements.map(\.frame.minY).min() ?? shown.minY
            let bottom = elements.map(\.frame.maxY).max() ?? shown.maxY
            // Negative moves the rows up; the middle of the room left once both bands are clear.
            let lowest = shown.minY + clear - top, highest = shown.maxY - clear - bottom
            guard lowest <= highest, !(lowest <= 0 && highest >= 0) else { break }
            let move = (lowest + highest) / 2
            page.scroll(byDeltaX: 0, deltaY: move / pointsPerUnit)
            let moved = (elements.map(\.frame.minY).min() ?? top) - top
            if abs(moved) > 4 { pointsPerUnit = moved / (move / pointsPerUnit) }
            still = abs(moved) <= 4 && abs(move) > 4 ? still + 1 : 0
            if still == 1 { print("a scroll by \(Int(move)) moved no row") }
            if still == 2 { break }
        }
        let shown = page.frame
        XCTAssertTrue(
            elements.allSatisfy { $0.isHittable && $0.frame.midY > shown.minY && $0.frame.midY < shown.maxY },
            "\(elements) are not all on Home's page; \(seen())"
        )
    }

    // MARK: Expecting

    func wait(for element: XCUIElement, _ format: String, _ arguments: CVarArg..., seconds: TimeInterval = 10) -> Bool {
        let predicate = NSPredicate(format: format, argumentArray: arguments)
        // The expectation looks once a second: what already holds is not waited for.
        if predicate.evaluate(with: element) { return true }
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)], timeout: seconds) == .completed
    }

    /// Each ticket's row shows its number.
    func expectNumbers(_ expected: [String: String], file: StaticString = #filePath, line: UInt = #line) {
        for (ticket, number) in expected.sorted(by: { $0.key < $1.key }) {
            let row = row(ticket)
            guard wait(for: row, "exists == true AND label BEGINSWITH %@", "Number \(number),") else {
                return XCTFail(
                    "\(ticket) is not number \(number) in the queue: \(row.exists ? row.label : "it has no row"); \(seen())", file: file, line: line
                )
            }
        }
    }

    func expectLabel(of element: XCUIElement, contains text: String, file: StaticString = #filePath, line: UInt = #line) {
        guard wait(for: element, "exists == true AND label CONTAINS %@", text) else {
            return XCTFail("\(element) reads \(element.exists ? element.label : "nothing"), without \(text)", file: file, line: line)
        }
    }

    /// Home says `text`, on its own or with more.
    func expectText(_ text: String, file: StaticString = #filePath, line: UInt = #line) {
        let said = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
        XCTAssertTrue(said.waitForExistence(timeout: 10), "Home does not say: \(text)", file: file, line: line)
    }

    /// A click on `title` opens `ticket`'s page in Home's place; then back to Home.
    func expectPage(of ticket: String, opensFrom title: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(title.waitForExistence(timeout: 10), "\(title) is not on Home", file: file, line: line)
        title.click()
        let crumb = app.descendants(matching: .any).matching(identifier: "breadcrumb").firstMatch.staticTexts.matching(NSPredicate(format: "value == %@", ticket))
        XCTAssertTrue(crumb.firstMatch.waitForExistence(timeout: 10), "the click did not open \(ticket)'s page", file: file, line: line)
        app.buttons["sidebar-home"].click()
        XCTAssertTrue(element("slot-card-1").waitForExistence(timeout: 10), "Home did not come back", file: file, line: line)
    }

    /// What Home shows when a check fails: the page's frame, each queue row's number and frame, and a screenshot kept with
    /// the result, so a failure says where the rows stood and not only that a number was wrong.
    func seen() -> String {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "home-when-it-failed"
        shot.lifetime = .keepAlways
        XCTContext.runActivity(named: "Home when the check failed") { $0.add(shot) }
        let rows = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'queue-row-'")).allElementsBoundByIndex
        let shown = rows.map { row in
            "\(row.identifier.dropFirst("queue-row-".count)) #\(Self.number(of: row)) y \(Int(row.frame.minY))-\(Int(row.frame.maxY))"
        }
        return "page y \(Int(page.frame.minY))-\(Int(page.frame.maxY)); rows: " + shown.joined(separator: ", ")
    }

    /// The number a row's label opens with: "Number 1,204, TP-1, …" is "1,204".
    private static func number(of row: XCUIElement) -> String {
        row.label.dropFirst("Number ".count).components(separatedBy: ", ").first ?? ""
    }
}

private extension XCUICoordinate {
    /// Presses here, drags to `target`, waits there as a person does, and lets go.
    func drop(at target: XCUICoordinate) {
        click(forDuration: 0.2, thenDragTo: target, withVelocity: .default, thenHoldForDuration: 0.5)
    }
}
