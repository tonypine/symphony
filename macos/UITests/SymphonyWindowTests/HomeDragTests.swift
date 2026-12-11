import AppKit
import CoreGraphics
import XCTest

// Drags queue rows in the Director's Home with the mouse, as a person does (TP-1610).
//
// It launches the built Symphony.app (`SYMPHONY_QA_APP` when the runner has it, the bundle or a
// folder holding it; otherwise macos/build/Symphony.app, which the scheme builds) with
// `XCUIApplication(url:)` in QA mode on the committed fixture Tests/Fixtures/director-app/home-queue-drag:
// 2 slots, both taken (TP-1619 in slot 1, TP-1594 in slot 2), a queue of 1246 rows in pages of 100,
// two saved views, and a move of TP-1596 the engine refuses with its reason. The fixture applies each
// move and start the app sends to the Home read that follows, as Symphony does.
//
// The drags are real: the test posts mouse down, moves with the button held and mouse up through the
// window server's HID tap, so SwiftUI's DragGesture in Home takes them as it takes a person's. While
// the button is held the test reads the window (the accessibility tree and a screenshot), then it
// lets go and reads the result. Each test runs on a fresh launch with a fresh QA root, so no move of
// one reaches another.
//
// Epics and dependencies (TP-1645) run on home-queue-epics: the same two slots, and a queue whose
// sixth ticket, the epic TP-975, has six open sub-tickets (6.1 to 6.6, each waiting on another) and
// two done, then TP-1051 waiting on a release, the epic MOT-105 with three, and more after them.
//
// The epic slot card (TP-1646) runs on home-queue-epic-slot: slot 1 is held by the epic TP-1597 (7 of
// 16 done, TP-1619 in work) and its band opens the sub-tickets to come, numbered 9 to 16 (TP-1624
// waits on TP-1623, TP-1609 on TP-1607).
//
// A ticket's title is the way into its page (TP-1647). The clicks are real clicks of the mouse at a
// point inside the title, worked out from the element's frame (`titleX` in from a row's left edge).
//
// Screenshots (mid-drag and after the drop) go to `HOME_DRAG_TEST_SHOTS` when the runner has it,
// otherwise to a folder the test names and keeps.

final class HomeDragTests: XCTestCase {
    static let refusal = "TP-1596 depends on TP-1590 and must stay below it."
    static let dependencyRefusal = "TP-978 depends on TP-977 and must stay below it."
    static let slotRefusal = "TP-1624 depends on TP-1623 and must stay below it."

    private static let shots: URL = {
        let named = ProcessInfo.processInfo.environment["HOME_DRAG_TEST_SHOTS"].flatMap { $0.isEmpty ? nil : $0 }
        let folder = named.map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("home-drag-shots.\(UUID().uuidString.prefix(8))")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        print("screenshots: \(folder.path)")
        return folder
    }()

    override func setUpWithError() throws {
        continueAfterFailure = true
        try WindowDriver().requireAccessibility()
    }

    // MARK: - Queue rows

    /// hover: on hover the drag handle stands in the number's place and the row does not move
    /// (walkthrough step 6's drag part).
    func testHoverShowsTheHandleInTheNumbersPlaceAndNothingShifts() throws {
        try onHome(.drag, "hover") { home in
            let name = "hover: the handle takes the number's place and nothing shifts"
            guard let row = home.row("TP-1592") else { return fail(name, "row TP-1592 is not on screen") }
            guard row.value.isEmpty else { return fail(name, "at rest the row says \(row.value.debugDescription), not nothing") }
            home.screenshot("rest")
            let reply = home.hover(row)
            guard !reply.failed else { return fail(name, "hover failed: \(reply)") }
            let shown = home.wait { home.row("TP-1592").flatMap { $0.value == "Drag handle" ? $0 : nil } }
            home.screenshot("hover")
            guard let shown else {
                return fail(name, "under the pointer the row says \(String(describing: home.row("TP-1592")?.value)), not 'Drag handle'")
            }
            XCTAssertEqual(shown.frame, row.frame, "[\(name)]: the row moved")
            XCTAssertEqual(shown.number, row.number, "[\(name)]: the row's number changed")
        }
    }

    /// reorder: scrolled past the first page, a row dragged up four rows is left behind dimmed, an
    /// accent line marks the gap, and once dropped the ticket is there and the numbers follow (step 7).
    func testReorderARowDraggedUpInTheScrolledPagedQueueLandsWhereItIsDropped() throws {
        try onHome(.drag, "reorder") { home in
            let name = "reorder: a row dragged up in the scrolled, paged queue lands where it is dropped"
            guard home.scroll("0,4400") else { return fail(name, "the queue did not scroll") }
            guard let rows = home.wait(10, { home.visible().count >= 10 ? home.visible() : nil }) else {
                return fail(name, "fewer than 10 rows show once scrolled")
            }
            guard number(rows[0].number) > 100 else {
                return fail(name, "the queue is not past its first page: the first row on screen is number \(rows[0].number)")
            }
            let (picked, below, above, between) = (rows[8], rows[4], rows[3], Array(rows[4..<8]))
            print("  dragging \(picked.ticket) (#\(picked.number)) to the gap above \(below.ticket) (#\(below.number))")
            home.hover(picked)
            let start = home.grabPoint(picked)
            home.whileHeld(from: start, to: CGPoint(x: start.x, y: below.frame.y - 1)) {
                let left = home.wait(3) { home.dragged(picked.ticket) ? true : nil } ?? false
                let line = home.element("queue-drop-line")
                let shot = home.screenshot("mid-drag")
                if !left {
                    let row = home.row(picked.ticket)
                    fail(name, "mid-drag the row left behind says \(String(describing: row?.value)) / \(String(describing: row?.label)), not 'Dragged'")
                }
                guard let line, let frame = line.frame else { return fail(name, "mid-drag no drop line shows") }
                let middle = frame.y + frame.h / 2
                XCTAssertLessThanOrEqual(abs(middle - (below.frame.y - 1)), 3, "[\(name)]: the drop line is at y \(middle), not in the gap above \(below.ticket) at \(below.frame.y - 1)")
                if let shot {
                    XCTAssertNotEqual(home.accentNear(shot, x: frame.midX, y: middle), false, "[\(name)]: the drop line is not drawn in the accent")
                }
            }
            try home.expectMove(name, picked.ticket, before: below.ticket)

            var expected = [picked.ticket: below.number, above.ticket: above.number]
            for row in between { expected[row.ticket] = String(number(row.number) + 1) }
            let result = home.landed(expected)
            home.screenshot("after-drop")
            XCTAssertNotNil(result, "[\(name)]: after the drop the numbers are \(home.numbers())")
        }
    }

    /// strip: scrolled until the strip shows, a row dropped on its second line takes slot 2, leaves the
    /// queue, and the ticket that held slot 2 is number 1 (step 8).
    func testStripARowDroppedOnTheStripsSecondLineWhileScrolledTakesSlotTwo() throws {
        try onHome(.drag, "strip") { home in
            let name = "strip: a row dropped on the strip's second line while scrolled takes slot 2"
            guard home.scroll("0,1500") else { return fail(name, "the queue did not scroll") }
            guard home.wait(8, { home.element("slot-line-2") }) != nil else { return fail(name, "the strip never showed") }
            try slotDrop(home, name, onto: "slot-line-2", slot: 2, holder: "TP-1594", scrolled: true)
        }
    }

    /// card: at the top, a row dropped on the first slot card takes slot 1, and the ticket that held it
    /// is number 1 (step 9).
    func testCardARowDroppedOnTheFirstSlotCardTakesSlotOne() throws {
        try onHome(.drag, "card") { home in
            let name = "card: a row dropped on the first slot card takes slot 1"
            guard home.wait(8, { home.element("slot-card-1") }) != nil else { return fail(name, "the first slot card is not on screen") }
            try slotDrop(home, name, onto: "slot-card-1", slot: 1, holder: "TP-1619", scrolled: false)
        }
    }

    /// refused: TP-1596 dropped above TP-1590 is back at its place with its number, the other rows keep
    /// theirs, and Home shows the engine's reason (step 10).
    func testRefusedARefusedDropLeavesTheQueueAsItWasAndSaysWhy() throws {
        try onHome(.drag, "refused") { home in
            let name = "refused: a refused drop leaves the queue as it was and says why"
            let before = home.numbers()
            guard let picked = home.row("TP-1596"), let first = home.row("TP-1590") else {
                return fail(name, "TP-1596 or TP-1590 is not on screen")
            }
            home.hover(picked)
            let start = home.grabPoint(picked)
            home.whileHeld(from: start, to: CGPoint(x: start.x, y: first.frame.y - 1)) {
                XCTAssertNotNil(home.element("queue-drop-line"), "[\(name)]: mid-drag no drop line shows above TP-1590")
                home.screenshot("mid-drag")
            }
            try home.expectMove(name, "TP-1596")
            // The notice combines its text and its × into one element, so any role that holds the words counts.
            let said = home.wait(10) { home.find(Self.refusal).isEmpty ? nil : true }
            home.screenshot("after-drop")
            guard said != nil else { return fail(name, "Home does not show the engine's reason \(Self.refusal.debugDescription)") }
            XCTAssertNotNil(home.landed(before), "[\(name)]: the queue changed: \(before) became \(home.numbers())")
        }
    }

    /// filter: with a saved view picked no drag starts, no drop line or target shows and the rows keep
    /// their real numbers; with All tickets picked again the row drags (step 11).
    func testFilterUnderASavedViewNoRowDragsAndWithAllTicketsItDragsAgain() throws {
        try onHome(.drag, "filter") { home in
            let name = "filter: under a saved view no row drags; with All tickets it drags again"
            guard let review = home.find("In review", role: "AXButton").first(where: { $0.frame != nil }), let reviewPath = review.path else {
                return fail(name, "the 'In review' saved view is not on screen")
            }
            let reply = home.pointer("click", reviewPath, 1)
            guard !reply.failed else { return fail(name, "the click on 'In review' failed: \(reply)") }
            guard home.wait(8, { home.row("TP-1590") != nil && home.row("TP-1596") == nil ? true : nil }) != nil else {
                return fail(name, "the saved view did not apply: \(home.rows().map(\.ticket))")
            }
            let filtered = home.numbers()
            guard filtered["TP-1590"] == "1", filtered["TP-1592"] == "2" else {
                return fail(name, "the filtered rows do not keep their real numbers: \(filtered)")
            }
            guard let picked = home.row("TP-1592"), let first = home.row("TP-1590") else { return fail(name, "TP-1592 or TP-1590 is not on screen") }
            home.hover(picked)
            XCTAssertEqual(home.row("TP-1592")?.value ?? "", "", "[\(name)]: under a saved view the hovered row shows its handle")
            let start = home.grabPoint(picked)
            home.whileHeld(from: start, to: CGPoint(x: start.x, y: first.frame.y - 1)) {
                home.screenshot("mid-drag")
                XCTAssertNil(home.element("queue-drop-line"), "[\(name)]: a drop line shows under a saved view")
                XCTAssertFalse(home.dragged("TP-1592"), "[\(name)]: a drag started under a saved view")
                for slot in 1...2 {
                    let said = home.element("slot-card-\(slot)").map { [$0.value, $0.label, $0.title] } ?? []
                    XCTAssertFalse(said.contains { $0.contains("Drop target") }, "[\(name)]: slot card \(slot) shows as a drop target under a saved view")
                }
            }
            Thread.sleep(forTimeInterval: 1)
            XCTAssertTrue(home.requests("/api/v1/control/queue/move").isEmpty, "[\(name)]: a move was sent under a saved view")
            let after = home.numbers()
            XCTAssertTrue(after["TP-1590"] == "1" && after["TP-1592"] == "2", "[\(name)]: the filtered rows changed: \(after)")

            guard let all = home.find("All tickets", role: "AXButton").first(where: { $0.frame != nil }), let allPath = all.path else {
                return fail(name, "the 'All tickets' pill is not on screen")
            }
            home.pointer("click", allPath, 1)
            guard home.wait(8, { home.row("TP-1596") }) != nil else { return fail(name, "All tickets did not bring the whole queue back") }
            guard let again = home.row("TP-1605"), let target = home.row("TP-1592") else { return fail(name, "TP-1605 or TP-1592 is not on screen") }
            home.hover(again)
            XCTAssertNotNil(home.wait { home.row("TP-1605")?.value == "Drag handle" ? true : nil }, "[\(name)]: with All tickets picked the hovered row shows no handle")
            let grab = home.grabPoint(again)
            home.whileHeld(from: grab, to: CGPoint(x: grab.x, y: target.frame.y - 1)) {
                home.screenshot("mid-drag-all")
                if home.wait(3, { home.dragged("TP-1605") ? true : nil }) == nil {
                    let left = home.row("TP-1605")
                    fail(name, "with All tickets picked the row left behind says \(String(describing: left?.value)) / \(String(describing: left?.label)), not 'Dragged'")
                }
                XCTAssertNotNil(home.element("queue-drop-line"), "[\(name)]: with All tickets picked no drop line shows")
            }
        }
    }

    // MARK: - Epics and dependencies (TP-1645)

    /// epic: TP-975's row dragged above TP-1596 is left behind dimmed with its sub-rows, and lands with
    /// them: TP-975 is number 3 and its sub-tickets 3.1 to 3.6.
    func testEpicAnEpicsRowMovesWithItsSubTicketsAndTheNumbersFollow() throws {
        try onHome(.epics, "epic") { home in
            let name = "epic: an epic's row moves with its sub-tickets and the numbers follow"
            guard let shown = home.bring(["TP-1596", "TP-975", "TP-976"]) else {
                return fail(name, "TP-1596, TP-975 and TP-976 are not on screen together: \(home.numbers().keys.sorted())")
            }
            guard shown["TP-975"]?.number == "6", shown["TP-976"]?.number == "6.1" else {
                return fail(name, "the epic and its first sub-ticket are not 6 and 6.1: \(home.numbers())")
            }
            let (picked, below) = (shown["TP-975"]!, shown["TP-1596"]!)
            home.hover(picked)
            let start = home.grabPoint(picked)
            home.whileHeld(from: start, to: CGPoint(x: start.x, y: below.frame.y - 1)) {
                XCTAssertNotNil(home.wait(3) { home.dragged("TP-975") && home.dragged("TP-976") ? true : nil },
                                "[\(name)]: mid-drag the epic's row and its sub-rows are not left behind dimmed")
                XCTAssertNotNil(home.element("queue-drop-line"), "[\(name)]: mid-drag no drop line shows above TP-1596")
                home.screenshot("mid-drag")
            }
            try home.expectMove(name, "TP-975", before: "TP-1596")
            let expected = ["TP-975": "3", "TP-976": "3.1", "TP-977": "3.2", "TP-981": "3.6", "TP-1596": "4", "TP-1605": "5", "HUB-212": "6"]
            let result = home.landed(expected)
            home.screenshot("after-drop")
            XCTAssertNotNil(result, "[\(name)]: after the drop the numbers are \(home.numbers()), not \(expected)")
        }
    }

    /// sub-row: TP-979 (6.4) dragged above TP-977 (6.2) shows a drop line that starts at the sub-row's
    /// step and lands at 6.2; MOT-106 (8.1) dropped two rows below its epic's block stays inside it, the
    /// last of its epic's sub-tickets (8.3).
    func testSubRowASubRowMovesAmongItsEpicsSubTicketsAndNowhereElse() throws {
        try onHome(.epics, "sub-row") { home in
            let name = "sub-row: a sub-row moves among its epic's sub-tickets and nowhere else"
            guard let shown = home.bring(["TP-977", "TP-979"]) else {
                return fail(name, "TP-977 and TP-979 are not on screen together: \(home.numbers().keys.sorted())")
            }
            let (picked, below) = (shown["TP-979"]!, shown["TP-977"]!)
            if let line = home.dropOnRow(picked, above: below), let frame = line.frame {
                XCTAssertGreaterThanOrEqual(frame.x, picked.frame.x + 40, "[\(name)]: the drop line starts at x \(frame.x), not at the sub-row's step (the row starts at \(picked.frame.x))")
            } else {
                fail(name, "mid-drag no drop line shows above TP-977")
            }
            try home.expectMove(name, "TP-979", before: "TP-977")
            let inside = ["TP-976": "6.1", "TP-979": "6.2", "TP-977": "6.3", "TP-978": "6.4", "TP-980": "6.5"]
            guard home.landed(inside) != nil else { return fail(name, "after the drop the numbers are \(home.numbers()), not \(inside)") }

            guard let outside = home.bring(["MOT-106", "MOT-108", "HUB-213", "TP-1700"]) else {
                return fail(name, "MOT-105's sub-rows and the rows below it are not on screen together: \(home.numbers().keys.sorted())")
            }
            home.dropOnRow(outside["MOT-106"]!, above: outside["TP-1700"]!)
            let moves = home.wait { () -> [[String: Any]]? in
                let sent = home.requests("/api/v1/control/queue/move")
                return sent.count > 1 ? sent : nil
            }
            guard let last = moves?.last, last["issue_identifier"] as? String == "MOT-106", last["after"] as? String == "MOT-108" else {
                return fail(name, "the move sent was \(String(describing: moves)), not MOT-106 after MOT-108, the last of its epic's")
            }
            let expected = ["MOT-105": "8", "MOT-107": "8.1", "MOT-108": "8.2", "MOT-106": "8.3", "HUB-213": "9"]
            let result = home.landed(expected)
            home.screenshot("after-drop-outside")
            XCTAssertNotNil(result, "[\(name)]: after the drop outside its epic the numbers are \(home.numbers()), not \(expected)")
        }
    }

    /// dependency: TP-978 dropped above TP-977, which it depends on, is back at its place with its
    /// number, and Home shows the engine's reason.
    func testDependencyADropAboveATicketItDependsOnLeavesTheQueueAsItWasAndSaysWhy() throws {
        try onHome(.epics, "dependency") { home in
            let name = "dependency: a drop above a ticket it depends on leaves the queue as it was and says why"
            guard let shown = home.bring(["TP-977", "TP-978"]) else {
                return fail(name, "TP-977 and TP-978 are not on screen together: \(home.numbers().keys.sorted())")
            }
            let before = home.numbers()
            home.dropOnRow(shown["TP-978"]!, above: shown["TP-977"]!)
            try home.expectMove(name, "TP-978")
            let said = home.wait(10) { home.find(Self.dependencyRefusal).isEmpty ? nil : true }
            home.screenshot("after-drop")
            guard said != nil else { return fail(name, "Home does not show the engine's reason \(Self.dependencyRefusal.debugDescription)") }
            XCTAssertNotNil(home.landed(before), "[\(name)]: the queue changed: \(before) became \(home.numbers())")
        }
    }

    // MARK: - The epic slot card (TP-1646)

    /// slot-epic: TP-1607 (11) dragged above TP-1623 (9) in the card's list shows the drop line, is
    /// sent as a move before TP-1623, and lands at 9, the others following.
    func testSlotEpicASubTicketDraggedInAnEpicSlotCardsListLandsAmongItsEpics() throws {
        try onHome(.epicSlot, "slot-epic") { home in
            let name = "slot-epic: a sub-ticket dragged in an epic slot card's list lands among its epic's"
            guard let shown = openUpcoming(home, name) else { return }
            guard ["TP-1623", "TP-1624", "TP-1607"].map({ shown[$0]?.number }) == ["9", "10", "11"] else {
                return fail(name, "the rows to come are not numbered on from 7 done: \(home.numbers())")
            }
            home.hover(shown["TP-1607"]!)
            let start = home.grabPoint(shown["TP-1607"]!)
            home.whileHeld(from: start, to: CGPoint(x: start.x, y: shown["TP-1623"]!.frame.y - 1)) {
                XCTAssertNotNil(home.wait(3) { home.dragged("TP-1607") ? true : nil }, "[\(name)]: mid-drag TP-1607 is not left behind dimmed")
                XCTAssertNotNil(home.element("queue-drop-line"), "[\(name)]: mid-drag no drop line shows above TP-1623")
                home.screenshot("mid-drag")
            }
            try home.expectMove(name, "TP-1607", before: "TP-1623")
            let expected = ["TP-1607": "9", "TP-1623": "10", "TP-1624": "11", "TP-1609": "12"]
            let result = home.landed(expected)
            home.screenshot("after-drop")
            XCTAssertNotNil(result, "[\(name)]: after the drop the numbers are \(home.numbers()), not \(expected)")
        }
    }

    /// slot-epic-refused: TP-1624 (10) dropped above TP-1623, which it depends on, is back at its place
    /// with its number, and Home shows the engine's reason.
    func testSlotEpicRefusedADropAboveASubTicketItDependsOnLeavesTheListAsItWasAndSaysWhy() throws {
        try onHome(.epicSlot, "slot-epic-refused") { home in
            let name = "slot-epic-refused: a drop above a sub-ticket it depends on leaves the card's list as it was and says why"
            guard let shown = openUpcoming(home, name) else { return }
            let before = home.numbers()
            home.dropOnRow(shown["TP-1624"]!, above: shown["TP-1623"]!)
            try home.expectMove(name, "TP-1624")
            let said = home.wait(10) { home.find(Self.slotRefusal).isEmpty ? nil : true }
            home.screenshot("after-drop")
            guard said != nil else { return fail(name, "Home does not show the engine's reason \(Self.slotRefusal.debugDescription)") }
            XCTAssertNotNil(home.landed(before), "[\(name)]: the list changed: \(before) became \(home.numbers())")
        }
    }

    // MARK: - Titles open pages (TP-1647): the rest of a card or a row keeps its own behaviour

    /// title-card: the title on slot 1's card opens TP-1619's page (check c1).
    func testTitleCardTheTitleOnASlotCardOpensTheTicketsPage() throws {
        try onHome(.drag, "title-card") { home in
            let name = "title-card: the title on a slot card opens the ticket's page"
            guard let point = home.cardTitle() else { return fail(name, "slot 1's card is not on screen") }
            opens(home, name, point, "TP-1619", "slot 1's card")
        }
    }

    /// title-row: a queue row's title opens its page (c3).
    func testTitleRowAQueueRowsTitleOpensItsTicketsPage() throws {
        try onHome(.drag, "title-row") { home in
            let name = "title-row: a queue row's title opens its ticket's page"
            guard let row = home.wait(10, { home.row("TP-1592") }) else { return fail(name, "row TP-1592 is not on screen") }
            opens(home, name, home.titlePoint(row.frame), "TP-1592", "TP-1592's row")
        }
    }

    /// title-strip: a strip line's title opens its slot's ticket (c3).
    func testTitleStripAStripLinesTitleOpensItsSlotsTicket() throws {
        try onHome(.drag, "title-strip") { home in
            let name = "title-strip: a strip line's title opens its slot's ticket"
            guard home.scroll("0,1500") else { return fail(name, "the queue did not scroll") }
            guard let line = home.wait(10, { home.element("slot-line-2") }), let frame = line.frame else { return fail(name, "the strip never showed") }
            opens(home, name, home.titlePoint(frame), "TP-1594", "the strip's second line")
        }
    }

    /// title-drag: a drag that starts on a row's title moves the row and opens no page (c6).
    func testTitleDragARowDraggedFromItsTitleMovesAndOpensNoPage() throws {
        try onHome(.drag, "title-drag") { home in
            let name = "title-drag: a row dragged from its title moves and opens no page"
            // Past the rows the fixture refuses to move: there every row moves freely.
            guard home.scroll("0,1500") else { return fail(name, "the queue did not scroll") }
            guard let rows = home.wait(10, { home.visible().count >= 8 ? home.visible() : nil }) else {
                return fail(name, "fewer than 8 rows show")
            }
            // The gap is three rows below the strip: within the list's top edge (48 pt) the list scrolls under the drag.
            let (picked, below) = (rows[6], rows[3])
            var expected = [picked.ticket: below.number]
            for row in rows[3..<6] { expected[row.ticket] = String(number(row.number) + 1) }
            print("  dragging \(picked.ticket) (#\(picked.number)) from its title above \(below.ticket) (#\(below.number))")
            try dragFromTitle(home, name, picked, above: below, expected: expected)
        }
    }

    /// title-sub-row (epics): a sub-ticket row's title opens its page (c3).
    func testTitleSubRowASubTicketRowsTitleOpensItsPage() throws {
        try onHome(.epics, "title-sub-row") { home in
            let name = "title-sub-row: a sub-ticket row's title opens its page"
            guard let shown = home.bring(["TP-977"]) else { return fail(name, "TP-977 is not on screen: \(home.numbers().keys.sorted())") }
            opens(home, name, home.titlePoint(shown["TP-977"]!.frame), "TP-977", "TP-977's sub-row")
        }
    }

    /// title-epic-fold (epics): a click on TP-975's row beside its title closes and opens its
    /// sub-tickets and opens no page (c4).
    func testTitleEpicFoldAClickOnAnEpicsRowBesideItsTitleFoldsItAndOpensNoPage() throws {
        try onHome(.epics, "title-epic-fold") { home in
            let name = "title-epic-fold: a click on an epic's row beside its title folds it and opens no page"
            guard let shown = home.bring(["TP-975", "TP-976"]) else {
                return fail(name, "TP-975 and its sub-rows are not on screen: \(home.numbers().keys.sorted())")
            }
            let frame = shown["TP-975"]!.frame
            // In the number's cell, left of the chevron: the row, not its title.
            home.clickAt(frame.x + 18, frame.midY)
            guard home.wait(5, { home.row("TP-976") == nil ? true : nil }) != nil else {
                return fail(name, "a click on TP-975's row beside its title did not close its sub-tickets")
            }
            guard home.onHome() else { return fail(name, "a click on TP-975's row beside its title opened a page") }
            home.clickAt(frame.x + 18, frame.midY)
            guard home.wait(5, { home.row("TP-976") }) != nil else {
                return fail(name, "a second click beside the title did not open its sub-tickets again")
            }
            home.screenshot("folded-and-open")
            XCTAssertTrue(home.onHome(), "[\(name)]: a click on TP-975's row beside its title opened a page")
        }
    }

    /// title-queue-done (epics): TP-975's done count shows its done rows, and a done row's title opens
    /// its page (c3, c4).
    func testTitleQueueDoneADoneRowsTitleInAQueueEpicsBlockOpensItsPage() throws {
        try onHome(.epics, "title-queue-done") { home in
            let name = "title-queue-done: a done row's title in a queue epic's block opens its page"
            guard let shown = home.bring(["TP-975"]) else { return fail(name, "TP-975 is not on screen: \(home.numbers().keys.sorted())") }
            let frame = shown["TP-975"]!.frame
            // The done count stands just before the repo's cell at the row's end (8 pt in, 68 pt wide, 12 pt between).
            home.clickAt(frame.x + frame.w - 8 - 68 - 12 - 30, frame.midY)
            guard home.wait(5, { home.element("done-row-TP-982") }) != nil else {
                return fail(name, "TP-975's done count did not show its done rows (no done-row-TP-982)")
            }
            guard home.onHome() else { return fail(name, "the done count opened a page") }
            guard let done = home.onScreen("done-row-TP-982"), let doneFrame = done.frame else {
                return fail(name, "TP-982's done row is not on screen")
            }
            opens(home, name, home.titlePoint(doneFrame), "TP-982", "TP-982's done row")
        }
    }

    /// title-sub-drag (epics): a sub-row dragged from its title lands among its epic's (c6).
    func testTitleSubDragASubRowDraggedFromItsTitleLandsAmongItsEpicsAndOpensNoPage() throws {
        try onHome(.epics, "title-sub-drag") { home in
            let name = "title-sub-drag: a sub-row dragged from its title lands among its epic's and opens no page"
            guard let shown = home.bring(["TP-977", "TP-979"]) else {
                return fail(name, "TP-977 and TP-979 are not on screen together: \(home.numbers().keys.sorted())")
            }
            let expected = ["TP-976": "6.1", "TP-979": "6.2", "TP-977": "6.3", "TP-978": "6.4"]
            try dragFromTitle(home, name, shown["TP-979"]!, above: shown["TP-977"]!, expected: expected)
        }
    }

    /// title-band (epic slot): the epic's title in the band opens the epic; the band's chevron still
    /// opens its list (c2).
    func testTitleBandTheEpicsTitleInTheBandOpensTheEpicsPageAndTheChevronStillOpensItsList() throws {
        try onHome(.epicSlot, "title-band") { home in
            let name = "title-band: the epic's title in the band opens the epic's page; the chevron still opens its list"
            guard let band = home.wait(10, { home.element("epic-slot-band-1") }), let frame = band.frame else {
                return fail(name, "slot 1 shows no epic band")
            }
            // The chevron first: it opens the list to come and no page.
            guard openUpcoming(home, name) != nil else { return }
            guard home.onHome() else { return fail(name, "the band's chevron opened a page") }
            opens(home, name, home.titlePoint(frame), "TP-1597", "the band")
        }
    }

    /// title-slot-sub (epic slot): the card's title opens the sub-ticket in work (c3).
    func testTitleSlotSubTheTitleOfTheSubTicketInWorkOnAnEpicSlotCardOpensItsPage() throws {
        try onHome(.epicSlot, "title-slot-sub") { home in
            let name = "title-slot-sub: the title of the sub-ticket in work on an epic slot card opens its page"
            guard let point = home.cardTitle() else { return fail(name, "slot 1's card is not on screen") }
            opens(home, name, point, "TP-1619", "the card in work")
        }
    }

    /// title-upcoming (epic slot): a row to come's title opens its ticket (c3).
    func testTitleUpcomingARowToComesTitleUnderAnEpicSlotCardOpensItsPage() throws {
        try onHome(.epicSlot, "title-upcoming") { home in
            let name = "title-upcoming: a row to come's title under an epic slot card opens its page"
            guard let shown = openUpcoming(home, name) else { return }
            opens(home, name, home.titlePoint(shown["TP-1623"]!.frame), "TP-1623", "TP-1623's row")
        }
    }

    /// title-slot-done (epic slot): the done count opens the done list, and a done row's title opens
    /// its ticket (c2, c3).
    func testTitleSlotDoneTheDoneCountOpensTheDoneListAndADoneRowsTitleOpensItsPage() throws {
        try onHome(.epicSlot, "title-slot-done") { home in
            let name = "title-slot-done: the done count opens the done list, and a done row's title opens its page"
            guard let count = home.wait(10, { home.element("epic-slot-done-count-1") }), let path = count.path else {
                return fail(name, "slot 1's epic band has no done count")
            }
            let reply = home.pointer("click", path, 1)
            guard !reply.failed else { return fail(name, "the click on the done count failed: \(reply)") }
            // The most recent done row, next to the card: the list opens at its end.
            guard let done = home.wait(5, { home.element("done-row-TP-1622") }), let frame = done.frame else {
                return fail(name, "the done count did not open the done list (no done-row-TP-1622)")
            }
            guard home.onHome() else { return fail(name, "the done count opened a page") }
            opens(home, name, home.titlePoint(frame), "TP-1622", "TP-1622's done row")
        }
    }

    /// title-recent (home-queue, which holds Recently done): a done row's title in Recently done opens
    /// its page (c3).
    func testTitleRecentADoneRowsTitleInRecentlyDoneOpensItsPage() throws {
        try onHome(.recent, "title-recent", shown: "done-row-TP-1622") { home in
            let name = "title-recent: a done row's title in Recently done opens its page"
            guard let done = home.wait(10, { home.element("done-row-TP-1622") }), let frame = done.frame else {
                return fail(name, "Recently done shows no TP-1622")
            }
            opens(home, name, home.titlePoint(frame), "TP-1622", "TP-1622's done row")
        }
    }

    // MARK: - Steps the tests share

    /// Launches the app on `fixture`, waits for Home, runs `body` and closes the app.
    private func onHome(_ fixture: Home.Fixture, _ name: String, shown: String? = nil, _ body: (Home) throws -> Void) throws {
        let home = try Home(fixture: fixture, name: name, shots: Self.shots)
        defer { home.close() }
        try home.ready(shown: shown)
        do {
            try body(home)
        } catch is WindowTestStopped {
            // The failure is recorded; the app still closes.
        }
    }

    /// Drags the first row on screen onto `identifier` (a card or a strip line) and checks it took `slot`.
    private func slotDrop(_ home: Home, _ name: String, onto identifier: String, slot: Int, holder: String, scrolled: Bool) throws {
        guard let target = home.element(identifier), let frame = target.frame else { return fail(name, "\(identifier) is not on screen") }
        let rows = home.visible()
        guard !rows.isEmpty else { return fail(name, "no queue row is on screen") }
        let picked = scrolled ? rows[min(3, rows.count - 1)] : rows[0]
        print("  dragging \(picked.ticket) (#\(picked.number)) onto \(identifier)")
        home.hover(picked)
        let end = CGPoint(x: (frame.x + floor(frame.w / 3)).rounded(.down), y: (frame.y + floor(frame.h / 2)).rounded(.down))
        home.whileHeld(from: home.grabPoint(picked), to: end) {
            let over = home.element(identifier)
            let shot = home.screenshot("mid-drag")
            // A card and a strip line say it in their label (their value does not reach the tree mid-drag).
            func saidNow() -> [String] { home.element(identifier).map { [$0.value, $0.label, $0.title] } ?? [] }
            let said = home.wait(3) { saidNow().contains { $0.contains("Drop target") } ? saidNow() : nil } ?? saidNow()
            XCTAssertTrue(over != nil && said.contains { $0.contains("Drop target") }, "[\(name)]: mid-drag \(identifier) says \(said), not 'Drop target'")
            XCTAssertNil(home.element("queue-drop-line"), "[\(name)]: a drop line shows while the pointer is over a slot")
            if let shot {
                XCTAssertNotEqual(home.accentNear(shot, x: frame.x - 1, y: frame.midY), false, "[\(name)]: \(identifier) has no accent ring")
            }
        }
        let starts = home.wait { () -> [[String: Any]]? in
            let sent = home.requests("/api/v1/control/start")
            return sent.isEmpty ? nil : sent
        }
        guard let last = starts?.last, last["issue_identifier"] as? String == picked.ticket, (last["slot"] as? NSNumber)?.intValue == slot else {
            return fail(name, "the start sent was \(String(describing: starts)), not \(picked.ticket) on slot \(slot)")
        }
        let holds = home.wait { () -> Bool? in
            guard let held = home.element(identifier) else { return nil }
            return held.label.contains(picked.ticket) || held.title.contains(picked.ticket) ? true : nil
        }
        guard holds != nil else {
            let held = home.element(identifier)
            return fail(name, "after the drop \(identifier) reads \(String(describing: held.map { $0.label.isEmpty ? $0.title : $0.label }))")
        }
        guard home.row(picked.ticket) == nil else { return fail(name, "\(picked.ticket) is still in the queue") }
        home.screenshot("after-drop")
        if scrolled { home.scroll("top") }
        let first = home.wait { home.row(holder)?.number == "1" ? home.row(holder) : nil }
        if scrolled { home.screenshot("after-drop-top") }
        XCTAssertNotNil(first, "[\(name)]: \(holder), which held slot \(slot), is not number 1: \(String(describing: home.row(holder)))")
    }

    /// Clicks slot 1's epic band, which opens the sub-tickets to come below its card; their rows, or nil.
    private func openUpcoming(_ home: Home, _ name: String) -> [String: Row]? {
        guard let band = home.wait(10, { home.element("epic-slot-band-1") }), let frame = band.frame else {
            fail(name, "slot 1 shows no epic band")
            return nil
        }
        // On the band's chevron, at its left: the band's middle is the epic's title, which opens the epic's page (TP-1647).
        let reply = home.clickAt(frame.x + 8, frame.midY)
        guard !reply.failed else {
            fail(name, "the click on the band's chevron failed: \(reply)")
            return nil
        }
        let shown = home.wait(10) { () -> [String: Row]? in
            let now = Dictionary(home.rows().map { ($0.ticket, $0) }, uniquingKeysWith: { first, _ in first })
            return ["TP-1623", "TP-1624", "TP-1607"].allSatisfy { now[$0] != nil } ? now : nil
        }
        if shown == nil { fail(name, "the band opened no sub-tickets to come: \(home.numbers().keys.sorted())") }
        return shown
    }

    /// Clicks `point` (inside `what`'s title) and checks the page of `ticket` opened in Home's place.
    private func opens(_ home: Home, _ name: String, _ point: CGPoint, _ ticket: String, _ what: String) {
        let reply = home.clickAt(point.x, point.y)
        guard !reply.failed else { return fail(name, "the click on \(what)'s title failed: \(reply)") }
        let page = home.wait(10) { home.onPage(ticket) }
        home.screenshot("after-click")
        XCTAssertNotNil(page, "[\(name)]: a click on \(what)'s title did not open \(ticket)'s page (Home still shows: \(home.onHome()))")
    }

    /// Drags `picked` from its title to the gap above `below`; checks the move, the numbers and that no page opened.
    private func dragFromTitle(_ home: Home, _ name: String, _ picked: Row, above below: Row, expected: [String: String]) throws {
        let start = home.titlePoint(picked.frame)
        home.whileHeld(from: CGPoint(x: Int(start.x), y: Int(start.y)), to: CGPoint(x: Int(start.x), y: Int(below.frame.y - 1))) {
            XCTAssertNotNil(home.wait(3) { home.dragged(picked.ticket) ? true : nil }, "[\(name)]: mid-drag from its title \(picked.ticket) is not left behind dimmed")
            XCTAssertNotNil(home.element("queue-drop-line"), "[\(name)]: mid-drag from its title no drop line shows above \(below.ticket)")
            home.screenshot("mid-drag")
        }
        try home.expectMove(name, picked.ticket, before: below.ticket)
        let result = home.landed(expected)
        home.screenshot("after-drop")
        guard home.onHome() else { return fail(name, "a drag from the title opened a page") }
        XCTAssertNotNil(result, "[\(name)]: after the drop the numbers are \(home.numbers()), not \(expected)")
    }
}

/// Records a scenario's failure under its name.
private func fail(_ name: String, _ message: String, file: StaticString = #filePath, line: UInt = #line) {
    XCTFail("[\(name)]: \(message)", file: file, line: line)
}

/// A queue number read as a whole number: "1,204" is 1204, "6.1" is 61.
private func number(_ value: String) -> Int {
    Int(value.replacingOccurrences(of: ",", with: "").replacingOccurrences(of: ".", with: "")) ?? 0
}

/// A queue row in the tree.
struct Row: CustomStringConvertible {
    let ticket: String
    let number: String
    let value: String
    let label: String
    let frame: Frame

    var description: String { "\(ticket) #\(number) \(frame)" }
}

/// One launch of the app on a fixture, read and driven through the window driver and mouse events posted
/// from the test.
final class Home {
    enum Fixture: String {
        case drag = "home-queue-drag"
        case recent = "home-queue"
        case epics = "home-queue-epics"
        case epicSlot = "home-queue-epic-slot"
    }

    // The Mac's laptop viewport (WORKFLOW.md): 1440 × 900 pt.
    static let viewport = (w: 1440, h: 900)
    // How far in from a row's left edge (or a card's, a band's, a strip line's) a point stands inside the
    // title: past the number cell, the elbow of a sub-row, the state glyph and the identifier's column,
    // well before a long title ends.
    static let titleX = 240.0

    let name: String
    let root: URL
    let shots: URL
    let app: XCUIApplication
    let pid: pid_t
    private let driver = WindowDriver()

    init(fixture: Fixture, name: String, shots: URL) throws {
        self.name = name
        self.shots = shots
        let bundle = try Self.appBundle()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("home-drag-\(name).\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // A config path, so the app opens no Settings at launch; it never starts Symphony in QA mode with fixtures.
        let settings: [String: Any] = ["configPath": root.appendingPathComponent("symphony.yml").path, "startOnLaunch": false]
        try PropertyListSerialization.data(fromPropertyList: settings, format: .xml, options: 0)
            .write(to: root.appendingPathComponent("settings.plist"))
        let fixtures = Built.macos.appendingPathComponent("Tests/Fixtures/director-app/\(fixture.rawValue)")

        app = XCUIApplication(url: bundle)
        app.launchEnvironment = [
            "SYMPHONY_BAR_QA_ROOT": root.path,
            "SYMPHONY_BAR_QA_API_FIXTURES": fixtures.path,
            "SYMPHONY_BAR_QA_OPEN_VIEW": "overview",
            "SYMPHONY_BAR_QA_APPEARANCE": "light",
        ]
        app.launch()
        guard let identifier = Bundle(url: bundle)?.bundleIdentifier,
              let pid = waitForValue(20, { runningPid(identifier) })
        else {
            try? FileManager.default.removeItem(at: root)
            throw stop("[launch]: \(bundle.path) is not running")
        }
        self.pid = pid
    }

    /// The app under test: `SYMPHONY_QA_APP` (a bundle, a folder holding one, or an executable in one)
    /// when the runner has it, otherwise the Symphony.app the scheme built in macos/build.
    static func appBundle() throws -> URL {
        let named = ProcessInfo.processInfo.environment["SYMPHONY_QA_APP"]?.trimmingCharacters(in: .whitespaces) ?? ""
        var url = named.isEmpty ? Built.macos.appendingPathComponent("build/Symphony.app") : URL(fileURLWithPath: named)
        var isFolder: ObjCBool = false
        if url.pathExtension != "app", FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) {
            if isFolder.boolValue {
                let inside = (try? FileManager.default.contentsOfDirectory(atPath: url.path))?.sorted().first { $0.hasSuffix(".app") }
                if let inside { url = url.appendingPathComponent(inside) }
            } else {
                while url.pathComponents.count > 1, url.pathExtension != "app" { url = url.deletingLastPathComponent() }
            }
        }
        guard url.pathExtension == "app", FileManager.default.fileExists(atPath: url.appendingPathComponent("Contents/Info.plist").path) else {
            throw stop("[launch]: no app to test at \(url.path) (SYMPHONY_QA_APP is \(named.debugDescription))")
        }
        return url
    }

    func close() {
        app.terminate()
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: Reading the window

    func call(_ arguments: CustomStringConvertible...) -> Reply {
        driver.call(arguments.map(\.description), timeout: 90)
    }

    /// A driver pointer command, clearing a system dialog over the window once if one covers it.
    @discardableResult
    func pointer(_ command: String, _ arguments: CustomStringConvertible...) -> Reply {
        let line = [command, String(pid)] + arguments.map(\.description)
        var reply = driver.call(line, timeout: 90)
        if reply.errorCode == "covered" {
            clearSystemDialog(reply)
            reply = driver.call(line, timeout: 90)
        }
        return reply
    }

    /// The first value `condition` gives within `seconds`, asked every quarter second.
    func wait<T>(_ seconds: TimeInterval = 8, _ condition: () -> T?) -> T? {
        waitForValue(seconds, every: 0.25, condition)
    }

    /// The app's biggest window on screen: its id and frame.
    func window() -> (id: Int, frame: Frame)? {
        call("windows", pid).list("windows")
            .filter { ($0["onscreen"] as? Bool) == true && ($0["layer"] as? NSNumber)?.intValue == 0 }
            .compactMap { window -> (id: Int, frame: Frame)? in
                guard let id = (window["id"] as? NSNumber)?.intValue, let frame = Frame(window["frame"]) else { return nil }
                return (id, frame)
            }
            .max { $0.frame.w * $0.frame.h < $1.frame.w * $1.frame.h }
    }

    func find(_ needle: String, role: String = "") -> [Element] {
        call("ax-tree", pid, 60, 400, role, needle).matches
    }

    /// The element whose identifier is `identifier` exactly, nil when none is in the tree.
    func element(_ identifier: String) -> Element? {
        find(identifier).first { $0.identifier == identifier && $0.frame != nil }
    }

    /// The queue rows in the tree, top to bottom.
    func rows() -> [Row] {
        find("queue-row-").compactMap { match -> Row? in
            let label = match.label.isEmpty ? match.title : match.label
            guard match.identifier.hasPrefix("queue-row-"), let frame = match.frame,
                  let number = firstMatch(#"^Number ([^,]+),"#, label)?.first
            else { return nil }
            return Row(ticket: String(match.identifier.dropFirst("queue-row-".count)), number: number, value: match.value, label: label, frame: frame)
        }
        .sorted { $0.frame.y < $1.frame.y }
    }

    func row(_ ticket: String) -> Row? {
        rows().first { $0.ticket == ticket }
    }

    func numbers() -> [String: String] {
        Dictionary(rows().map { ($0.ticket, $0.number) }, uniquingKeysWith: { first, _ in first })
    }

    /// The numbers once every one of `expected` holds, or nil when they never do.
    func landed(_ expected: [String: String]) -> [String: String]? {
        wait {
            let now = numbers()
            return expected.allSatisfy { now[$0.key] == $0.value } ? now : nil
        }
    }

    /// Whether `ticket`'s row says it is the one left behind under a drag, in its value or at its label's end.
    func dragged(_ ticket: String) -> Bool {
        guard let row = row(ticket) else { return false }
        return row.value == "Dragged" || row.label.hasSuffix(", Dragged")
    }

    func ready(shown: String?) throws {
        guard wait(40, { window() }) != nil else { throw stop("[\(name)]: the app's window never showed") }
        let resized = call("ax-resize", pid, "", Self.viewport.w, Self.viewport.h)
        if let shown {
            guard wait(30, { element(shown) }) != nil else {
                throw stop("[\(name)]: Home never showed \(shown); \(seen(resized, looking: shown))")
            }
            return
        }
        guard wait(30, { row("TP-1590") }) != nil else {
            throw stop("[\(name)]: Home never showed the fixture's queue (no row TP-1590); \(seen(resized, looking: "queue-row-"))")
        }
    }

    /// What the driver saw when the page never showed: the resize's reply, the search's own reply
    /// (an error code or a cut-short walk says the driver, not the app, is at fault), the named
    /// elements the window holds and a screenshot.
    func seen(_ resized: Reply, looking needle: String) -> String {
        let permissions = call("permissions")
        let search = call("ax-tree", pid, 60, 400, "", needle)
        let named = call("ax-tree", pid, 60, 400, "", "-")
        let sample = named.matches.map(\.identifier).filter { !$0.isEmpty }.prefix(24)
        let shot = screenshot("never-ready")
        return [
            "permissions \(permissions)",
            "ax-resize \(resized)",
            "ax-tree \(needle.debugDescription): error \(search.errorCode ?? "none"), \(search.matches.count) matches, "
                + "truncated \(search.bool("truncated").map(String.init) ?? "?")",
            "named elements (\(named.matches.count), truncated \(named.bool("truncated").map(String.init) ?? "?")): \(sample.joined(separator: " "))",
            "screenshot \(shot?.path ?? "failed")",
        ].joined(separator: "; ")
    }

    /// Whether Home is the page shown: its first slot card or a queue row is in the tree.
    func onHome() -> Bool {
        element("slot-card-1") != nil || !rows().isEmpty
    }

    /// The element naming `ticket` exactly once Home has given way to a page (the breadcrumb's last part), or nil.
    func onPage(_ ticket: String) -> Element? {
        guard !onHome() else { return nil }
        return find(ticket).first { [$0.title, $0.label, $0.value].contains(ticket) }
    }

    /// The rows fully on screen, below the strip when it shows.
    func visible() -> [Row] {
        guard let frame = window()?.frame else { return [] }
        var top = frame.y + 60
        let strip = [element("slot-line-1"), element("slot-line-2")].compactMap { $0?.frame }
        if strip.count == 2 { top = strip.map { $0.y + $0.h }.max()! + 4 }
        let bottom = frame.y + frame.h - 4
        return rows().filter { $0.frame.y >= top && $0.frame.y + $0.frame.h <= bottom }
    }

    /// Scrolls down a step at a time until every one of `tickets` is fully on screen; their rows, or nil.
    func bring(_ tickets: [String], step: String = "0,250", tries: Int = 10) -> [String: Row]? {
        func shown() -> [String: Row] { Dictionary(visible().map { ($0.ticket, $0) }, uniquingKeysWith: { first, _ in first }) }
        for _ in 0..<tries {
            let now = shown()
            if tickets.allSatisfy({ now[$0] != nil }) { return now }
            scroll(step)
        }
        let now = shown()
        return tickets.allSatisfy { now[$0] != nil } ? now : nil
    }

    /// The element `identifier`, scrolled up into the window when it shows below its bottom edge; nil if it never is.
    func onScreen(_ identifier: String, tries: Int = 4) -> Element? {
        for _ in 0..<tries {
            guard let element = element(identifier), let frame = element.frame, let window = window()?.frame else { return nil }
            let below = frame.y + frame.h - (window.y + window.h - 4)
            if below <= 0 { return element }
            scroll("0,\(Int(below) + 120)")
        }
        return nil
    }

    /// A point inside the title on slot `slot`'s card: the header's line, below the card's top padding.
    func cardTitle(slot: Int = 1) -> CGPoint? {
        guard let card = wait(10, { element("slot-card-\(slot)") }), let frame = card.frame else { return nil }
        return titlePoint(frame, dy: 16 + 12)
    }

    /// A point inside the title of the row, card or line at `frame`: `titleX` in, mid-height or `dy` down.
    func titlePoint(_ frame: Frame, dy: Double? = nil) -> CGPoint {
        CGPoint(x: frame.x + Self.titleX, y: frame.y + (dy ?? frame.h / 2))
    }

    // MARK: Driving it

    @discardableResult
    func clickAt(_ x: Double, _ y: Double) -> Reply {
        let reply = pointer("click", "\(Int(x)),\(Int(y))", 1)
        print("  click \(Int(x)),\(Int(y)): \(reply)")
        Thread.sleep(forTimeInterval: 0.4)
        return reply
    }

    /// Scrolls at the window's middle, over the queue: the queue's own element is as tall as all its
    /// rows, so its middle is far off screen.
    @discardableResult
    func scroll(_ amount: String) -> Bool {
        guard let frame = window()?.frame else { return false }
        let point = "\(Int(frame.x + floor(frame.w / 2))),\(Int(frame.y + floor(frame.h * 2 / 3)))"
        let reply = pointer("scroll", point, amount, "pixel")
        print("  scroll \(amount): \(reply)")
        Thread.sleep(forTimeInterval: 1)
        return !reply.failed
    }

    /// Where the pointer takes a row: in its number's cell, mid-height.
    func grabPoint(_ row: Row) -> CGPoint {
        CGPoint(x: Int(row.frame.x + 18), y: Int(row.frame.y + floor(row.frame.h / 2)))
    }

    @discardableResult
    func hover(_ row: Row) -> Reply {
        let point = grabPoint(row)
        let reply = pointer("hover", "\(Int(point.x)),\(Int(point.y))")
        Thread.sleep(forTimeInterval: 0.4)
        return reply
    }

    /// Holds a drag from `start` to `end` through the HID tap, as a mouse does: the pointer moves to
    /// the start, the button goes down, the pointer moves to the end in small steps with the button
    /// held, and `body` reads the window mid-drag. The button goes up at the end after it.
    func whileHeld(from start: CGPoint, to end: CGPoint, _ body: () throws -> Void) rethrows {
        let source = CGEventSource(stateID: .hidSystemState)
        func post(_ type: CGEventType, _ point: CGPoint) {
            CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
            usleep(16_000)
        }
        post(.mouseMoved, start)
        usleep(200_000)
        post(.leftMouseDown, start)
        usleep(120_000)
        let steps = 30
        for step in 1...steps {
            let t = Double(step) / Double(steps)
            post(.leftMouseDragged, CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t))
        }
        // A last move at the end, so the view's last report is the end itself.
        post(.leftMouseDragged, end)
        Thread.sleep(forTimeInterval: 0.6)
        defer {
            post(.leftMouseUp, end)
            Thread.sleep(forTimeInterval: 0.6)
        }
        try body()
    }

    /// Drags `picked` to the gap above `below` and lets go; the drop line seen mid-drag.
    @discardableResult
    func dropOnRow(_ picked: Row, above below: Row) -> Element? {
        hover(picked)
        let start = grabPoint(picked)
        var line: Element?
        whileHeld(from: start, to: CGPoint(x: start.x, y: below.frame.y - 1)) {
            line = element("queue-drop-line")
            screenshot("mid-drag")
        }
        return line
    }

    // MARK: What it sent and drew

    /// The POSTs to `path` the fixtures logged, with their bodies.
    func requests(_ path: String) -> [[String: Any]] {
        guard let log = try? String(contentsOf: root.appendingPathComponent("api-requests.jsonl"), encoding: .utf8) else { return [] }
        return log.split(separator: "\n").compactMap { line -> [String: Any]? in
            guard let entry = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  entry["path"] as? String == path
            else { return nil }
            return entry["body"] as? [String: Any] ?? [:]
        }
    }

    /// Fails the test unless the last move the app sent moved `ticket` (before `before` when given).
    func expectMove(_ name: String, _ ticket: String, before: String? = nil) throws {
        let moves = wait { () -> [[String: Any]]? in
            let sent = requests("/api/v1/control/queue/move")
            return sent.isEmpty ? nil : sent
        }
        let last = moves?.last
        guard last?["issue_identifier"] as? String == ticket, before == nil || last?["before"] as? String == before else {
            throw stop("[\(name)]: the move sent was \(String(describing: moves)), not \(ticket)\(before.map { " before \($0)" } ?? "")")
        }
    }

    @discardableResult
    func screenshot(_ label: String) -> URL? {
        guard let window = window() else { return nil }
        let path = shots.appendingPathComponent("\(name)-\(label).png")
        try? FileManager.default.removeItem(at: path)
        let reply = call("screenshot", pid, window.id, path.path)
        if reply.failed {
            print("  screenshot \(label) failed: \(reply)")
            return nil
        }
        print("  screenshot \(label): \(path.path)")
        return path
    }

    /// Whether the screenshot holds the accent's colour within `radius` pt of the point (x, y) on
    /// screen; nil when the screenshot can't be read.
    func accentNear(_ shot: URL, x: Double, y: Double, radius: Double = 3) -> Bool? {
        guard let bitmap = (try? Data(contentsOf: shot)).flatMap(NSBitmapImageRep.init(data:)),
              bitmap.bitsPerSample == 8, bitmap.samplesPerPixel >= 3,
              let frame = window()?.frame
        else { return nil }
        let scale = Double(bitmap.pixelsWide) / frame.w
        let (px, py) = (Int((x - frame.x) * scale), Int((y - frame.y) * scale))
        let reach = Int(radius * scale) + 1
        let first = bitmap.bitmapFormat.contains(.alphaFirst) ? 1 : 0
        var samples = [Int](repeating: 0, count: bitmap.samplesPerPixel)
        for dy in -reach...reach {
            for dx in -reach...reach {
                let (cx, cy) = (px + dx, py + dy)
                guard cx >= 0, cy >= 0, cx < bitmap.pixelsWide, cy < bitmap.pixelsHigh else { continue }
                bitmap.getPixel(&samples, atX: cx, y: cy)
                if Self.accent(red: samples[first], green: samples[first + 1], blue: samples[first + 2]) { return true }
            }
        }
        return false
    }

    /// The accent (#5B4CF5 in light) and its glow: blue well over red and green.
    static func accent(red: Int, green: Int, blue: Int) -> Bool {
        blue >= 150 && blue - red >= 70 && blue - green >= 70
    }
}

/// The groups `pattern` captures at its first match in `text`; nil when it does not match.
private func firstMatch(_ pattern: String, _ text: String) -> [String]? {
    guard let expression = try? NSRegularExpression(pattern: pattern),
          let match = expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
    else { return nil }
    return (1..<match.numberOfRanges).map { index in
        Range(match.range(at: index), in: text).map { String(text[$0]) } ?? ""
    }
}
