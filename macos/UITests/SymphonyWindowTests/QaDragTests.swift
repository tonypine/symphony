import XCTest

// Tests the QA driver's `drag` command (`qa_drag`): a real mouse drag, as a person's hand makes it,
// against the fixture app's drag pad (QaFixture/DragPad.swift), a pad that counts the mouse events
// it gets (button down, drags with the button held, button up) and shows them, with how far the
// pointer went between the press and the last event, in a label.
//
// Before TP-1676 no QA tool dragged, and two QA passes of TP-1610 ended blocked on a drag step.

final class QaDragTests: XCTestCase {
    private let driver = QaDriver()
    private var fixture: FixtureApp!
    private var padPath = ""
    private var padFrame = Frame(x: 0, y: 0, w: 0, h: 0)

    override func setUpWithError() throws {
        continueAfterFailure = true
        try driver.requireAccessibility()
        fixture = try FixtureApp(pad: "drag")
        guard waitFor(30, { onscreen() && shown() == "Drag: none" }) else {
            throw stop("[launch]: the fixture's window and its label never showed: \(String(describing: shown()))")
        }
        guard let found = pad() else {
            throw stop("[pad]: the pad is not in the accessibility tree")
        }
        (padPath, padFrame) = found
    }

    override func tearDown() {
        fixture?.terminate()
        super.tearDown()
    }

    /// 1. A drag from the pad's element path to a point on it arrives as one button down, a run of
    ///    drags and one button up, and ends where it was aimed (`via: hid`).
    func testADragFromAnElementToAPointArrivesAsOneMouseDragEndingWhereItWasAimed() {
        let (cx, cy) = (Int(padFrame.midX), Int(padFrame.midY))
        checkDrag(from: padPath, to: "\(cx + 150),\(cy + 60)", dx: 150, dy: 60)
    }

    /// 2. A drag from a point to the pad's element path does the same, from that point to the pad's
    ///    centre.
    func testADragFromAPointToAnElementEndsAtTheElementsCentre() {
        let (cx, cy) = (Int(padFrame.midX), Int(padFrame.midY))
        checkDrag(from: "\(cx - 120),\(cy - 50)", to: padPath, dx: 120, dy: 50)
    }

    /// 3. A drag whose end is off the app's windows is refused (`not_on_screen`) and sends nothing.
    func testADragToAPointOffTheAppIsRefusedAndSendsNothing() {
        let before = shown()
        let reply = driver("drag", fixture.pid, padPath, "-30000,-30000", 150, 30)
        XCTAssertEqual(reply.errorCode, "not_on_screen", "expected not_on_screen, got \(reply)")
        XCTAssertEqual(shown(), before, "the pad changed")
    }

    // MARK: - Helpers

    private func onscreen() -> Bool {
        driver("windows", fixture.pid).list("windows").contains { window in
            (window["onscreen"] as? Bool) == true && (window["layer"] as? NSNumber)?.intValue == 0
                && (window["title"] as? String) == "qa-drag-fixture"
        }
    }

    /// The label's text: the mouse events the pad got.
    private func shown() -> String? {
        driver("ax-tree", fixture.pid, 40, 10, "AXStaticText", "Drag:").matches
            .map(\.text).first { $0.hasPrefix("Drag:") }
    }

    /// The pad's element path and frame.
    private func pad() -> (String, Frame)? {
        for role in ["AXGroup", ""] {
            for match in driver("ax-tree", fixture.pid, 40, 20, role, "Drag pad").matches
            where [match.label, match.title, match.value].contains("Drag pad") {
                if let path = match.path, let frame = match.frame { return (path, frame) }
            }
        }
        return nil
    }

    private func drag(from start: String, to end: String) -> Reply {
        var reply = driver("drag", fixture.pid, start, end, 150, 30)
        if reply.errorCode == "covered" {
            clearSystemDialog(reply)
            reply = driver("drag", fixture.pid, start, end, 150, 30)
        }
        print("  drag \(start) -> \(end): \(reply)")
        return reply
    }

    private func checkDrag(from start: String, to end: String, dx: Int, dy: Int) {
        let reply = drag(from: start, to: end)
        guard !reply.failed else { return XCTFail("drag failed: \(reply)") }
        guard reply.string("via") == "hid" else {
            return XCTFail("the drag did not go the mouse's way: via \(String(describing: reply["via"]))")
        }
        let arrived = waitFor {
            guard let counts = wholeMatch(#"Drag: down (\d+) moved (\d+) up (\d+) dx (-?\d+) dy (-?\d+)"#, shown() ?? "")?
                .compactMap(Int.init), counts.count == 5
            else { return false }
            let (down, moved, up, gotDx, gotDy) = (counts[0], counts[1], counts[2], counts[3], counts[4])
            return down == 1 && up == 1 && moved >= 30 && abs(gotDx - dx) <= 1 && abs(gotDy - dy) <= 1
        }
        XCTAssertTrue(arrived, "the pad reads \(String(describing: shown())); expected 1 down and up, at least 30 moves, dx \(dx) dy \(dy)")
    }
}
