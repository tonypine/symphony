import XCTest

// Tests the QA driver's `scroll` command (`qa_scroll`) against a SwiftUI window (the fixture app's
// scroll pad, QaFixture/ScrollPad.swift): a `ScrollView` whose `LazyVStack` loads another page of
// rows when its last row appears (60 at a time, up to 180, as a list of older runs does) and a
// `List` of 200 rows. Rows off screen are not in the accessibility tree of the `ScrollView` (a
// `List` is a table that lists every row), so finding the last row of the `ScrollView` there, or
// in the scroll area's frame for the `List`, proves the view was scrolled to it.

final class QaScrollTests: XCTestCase {
    private let driver = QaDriver()
    private var fixture: FixtureApp!

    override func setUpWithError() throws {
        continueAfterFailure = true
        try driver.requireAccessibility()
        fixture = try FixtureApp(pad: "scroll")
        guard waitFor(30, every: 0.5, { windowShows() }) else {
            throw stop("[launch]: the fixture's window and its List never showed in the AX tree")
        }
    }

    override func tearDown() {
        fixture?.terminate()
        super.tearDown()
    }

    /// 1. An edge scroll on the `ScrollView` reaches its end, past the pages it loads there, and
    ///    its last row is on screen in the AX tree.
    func testAnEdgeScrollReachesTheEndOfAScrollViewPastThePagesItLoads() throws {
        try scrollToEnd(first: "Page row 1", last: "Page row 180", lazy: true)
    }

    /// 2. An edge scroll on the `List` reaches its last row.
    func testAnEdgeScrollReachesTheLastRowOfAList() throws {
        try scrollToEnd(first: "List row 1", last: "List row 200", lazy: false)
    }

    /// 3. An edge scroll at a point scrolls the `List` back to its first row.
    func testAnEdgeScrollAtAPointScrollsTheListBackToItsFirstRow() throws {
        let area = try listArea()
        let reply = driver("scroll", fixture.pid, "\(Int(area.midX)),\(Int(area.midY))", "top", "pixel")
        let top = find("List row 1")
        XCTAssertFalse(reply.failed, "[list to the top at a point]: \(reply)")
        XCTAssertEqual(reply.bool("at_edge"), true, "[list to the top at a point]: \(reply)")
        XCTAssertTrue(inside(top?.frame, area), "[list to the top at a point]: row 1 \(String(describing: top)) is not in \(area)")
    }

    /// 4. A delta scroll moves the `List` by about the points asked for, and a line delta moves it
    ///    down.
    func testADeltaScrollMovesTheListByAboutThePointsAskedForAndALineDeltaMovesItDown() throws {
        let area = try listArea()
        _ = driver("scroll", fixture.pid, "\(Int(area.midX)),\(Int(area.midY))", "top", "pixel")
        guard let top = find("List row 1"), let topPath = top.path else {
            throw stop("[pixel delta]: no List row 1 after scrolling to the top")
        }

        let before = find("List row 5")
        let pixel = driver("scroll", fixture.pid, topPath, "0,120", "pixel")
        let after = find("List row 5")
        XCTAssertFalse(pixel.failed, "[pixel delta]: \(pixel)")
        if let before = before?.frame, let after = after?.frame {
            let shifted = before.y - after.y
            XCTAssertTrue((90...150).contains(shifted), "[pixel delta]: row 5 moved \(shifted) points for a 120 point scroll")
        } else {
            XCTFail("[pixel delta]: row 5 before \(String(describing: before)), after \(String(describing: after))")
        }
        let moved = (pixel.object("moved")["y"] as? NSNumber)?.doubleValue
        XCTAssertTrue(moved.map { (90...150).contains($0) } ?? false, "[pixel delta]: the reply says the content moved \(String(describing: moved))")

        let line = driver("scroll", fixture.pid, after?.path ?? topPath, "0,3", "line")
        let lineMoved = (line.object("moved")["y"] as? NSNumber)?.doubleValue
        XCTAssertFalse(line.failed, "[line delta]: \(line)")
        XCTAssertGreaterThan(lineMoved ?? 0, 0, "[line delta]: a 3 line scroll down moved \(String(describing: lineMoved)): \(line)")
    }

    // MARK: - Helpers

    private func windowShows() -> Bool {
        let windows = driver("windows", fixture.pid).list("windows")
        let onscreen = windows.contains { ($0["onscreen"] as? Bool) == true && ($0["layer"] as? NSNumber)?.intValue == 0 }
        return onscreen && find("List row 1") != nil
    }

    /// The first static text whose value contains `text`.
    private func find(_ text: String) -> Element? {
        driver("ax-tree", fixture.pid, 40, 5, "AXStaticText", text).matches.first { element in
            (element.value.isEmpty ? element.title : element.value).contains(text)
        }
    }

    /// True when the frame's middle is inside the area's frame: the row is on screen.
    private func inside(_ frame: Frame?, _ area: Frame?) -> Bool {
        guard let frame, let area else { return false }
        return area.y <= frame.midY && frame.midY <= area.y + area.h
    }

    /// The List's scroll area, from an edge scroll to its end.
    private func listArea() throws -> Frame {
        guard let start = find("List row 1"), let path = start.path else {
            throw stop("no row \"List row 1\" in the AX tree")
        }
        let reply = driver("scroll", fixture.pid, path, "bottom", "pixel")
        guard let area = Frame(reply.object("scroll_area")["frame"]) else {
            throw stop("the edge scroll on the List gave no scroll area: \(reply)")
        }
        return area
    }

    private func scrollToEnd(first: String, last: String, lazy: Bool) throws {
        guard let start = find(first), let path = start.path else {
            throw stop("no row \(first.debugDescription) in the AX tree")
        }
        if lazy {
            XCTAssertNil(find(last), "\(last.debugDescription) is already in the AX tree before scrolling; the fixture shows too much")
        }
        let reply = driver("scroll", fixture.pid, path, "bottom", "pixel")
        guard !reply.failed else { throw stop("scroll failed: \(reply)") }
        XCTAssertEqual(reply.bool("at_edge"), true, "at_edge after \(String(describing: reply["rounds"])) rounds: \(String(describing: reply["note"]))")
        guard let row = find(last) else {
            throw stop("\(last.debugDescription) is not in the AX tree after scrolling to the bottom; visible: \(String(describing: reply["visible"]))")
        }
        let area = Frame(reply.object("scroll_area")["frame"])
        XCTAssertTrue(inside(row.frame, area), "\(last.debugDescription) at \(String(describing: row.frame)) is outside the scroll area \(String(describing: area))")
        let lastVisible = (reply.object("visible")["last"] as? [String: Any])?["text"] as? String ?? ""
        XCTAssertTrue(lastVisible.contains(last), "the reply's last visible row is \(lastVisible.debugDescription), not \(last.debugDescription)")
    }
}
