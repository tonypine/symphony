import Foundation
import XCTest
@testable import SymphonyBarCore
@testable import SymphonyBarUI

/// A ticket no run works on never looks worked on: its Home slot card and its ticket page's Lifecycle say its
/// situation (paused, waiting on you, waiting, working), never "Now" in the working colour from its phase alone.
@MainActor
final class PausedTicketStatusTests: XCTestCase {
    private let reference = ISO8601DateFormatter().date(from: "2026-10-07T14:20:00Z")!

    private static let repositoryPause = Situation(
        kind: .paused, word: "Paused",
        cause: "The repository is paused by you since 01:22: Mac host runs die at runner start until the CA trust store fix is live.",
        next: "Starts when you resume the repository."
    )

    private func slotTicket(_ situation: Situation?, stageState: String = "current", working: Bool = false) -> HomeRead.SlotTicket {
        HomeRead.SlotTicket(
            identifier: "SY-17", phase: "In Progress", situation: situation, working: working,
            waitsOnYou: situation?.kind == .you, currentStage: "coding",
            stages: [
                HomeRead.Stage(id: "coding", name: "Coding", state: stageState),
                HomeRead.Stage(id: "code_review", name: "Code Review", state: "not_yet"),
            ]
        )
    }

    private func lifecycle(_ state: TicketLifecycle.StageState) -> TicketLifecycle {
        TicketLifecycle(
            current: "coding",
            stages: [
                TicketLifecycle.Stage(id: "coding", name: "Coding", state: state, visits: 1, timeMs: 3_600_000),
                TicketLifecycle.Stage(id: "code_review", name: "Code Review", state: .notYet),
                TicketLifecycle.Stage(id: "qa", name: "QA", state: .notYet),
                TicketLifecycle.Stage(id: "merging", name: "Merging", state: .notYet),
                TicketLifecycle.Stage(id: "done", name: "Done", state: .notYet),
            ],
            tokens: TicketLifecycle.Tokens(total: 0)
        )
    }

    // MARK: - The Home slot card

    func testAPausedTicketsCardReadsPausedNeverWorking() {
        // A Symphony from before the fix still served the stage as current: the situation alone says paused.
        for stageState in ["current", "paused"] {
            let card = HomeQueueCards.card(slotTicket(Self.repositoryPause, stageState: stageState), reference: reference)
            XCTAssertEqual(card.status, .idle, "the dot and the pill in the paused colour")
            XCTAssertEqual(card.stages[0].state, .paused)
            XCTAssertEqual(card.stages[0].line, "Paused")
            XCTAssertEqual(card.stages[0].status, .idle)
            XCTAssertEqual(card.stages[0].symbol, "pause.circle")
            XCTAssertEqual(card.pillSymbol, "pause.circle", "the pill's glyph is a pause, not the working one")
            XCTAssertEqual(card.word, "Paused")
            XCTAssertEqual(card.sentence, Self.repositoryPause.cause)
        }
    }

    func testEachSituationSaysTheCardsStageAndStatus() {
        let you = HomeQueueCards.card(slotTicket(Situation(kind: .you, cause: "Which way?")), reference: reference)
        XCTAssertEqual(you.status, .you)
        XCTAssertEqual(you.stages[0].line, "Waiting on you")
        XCTAssertEqual(you.stages[0].state, .current)

        let working = HomeQueueCards.card(slotTicket(Situation(kind: .working, word: "Coding", cause: ""), working: true), reference: reference)
        XCTAssertEqual(working.status, .working)
        XCTAssertEqual(working.stages[0].line, "Now")
        XCTAssertEqual(working.stages[0].status, .working)
        XCTAssertEqual(working.stages[0].symbol, DesignTokens.Status.working.symbol)

        let blocked = HomeQueueCards.card(slotTicket(Situation(kind: .blocked, word: "Blocked by SY-3", cause: "")), reference: reference)
        XCTAssertEqual(blocked.status, .idle)
        XCTAssertEqual(blocked.stages[0].line, "Blocked")
        XCTAssertEqual(blocked.stages[0].symbol, DesignTokens.SituationKind.blocked.symbol)
        XCTAssertEqual(blocked.pillSymbol, DesignTokens.SituationKind.blocked.symbol)
    }

    func testWithNoSituationACardWorksOnlyWhileARunWorksOnIt() {
        XCTAssertEqual(HomeQueueCards.status(slotTicket(nil, working: true)), .working)
        XCTAssertEqual(HomeQueueCards.status(slotTicket(nil, working: false)), .idle)
        let held = HomeQueueCards.card(slotTicket(nil, stageState: "paused"), reference: reference)
        XCTAssertEqual(held.stages[0].state, .paused)
        XCTAssertEqual(held.stages[0].line, "Paused")
    }

    // MARK: - The ticket page's Lifecycle

    func testAPausedTicketsLifecycleIsStillAndSaysWhereItStopped() {
        for state in [TicketLifecycle.StageState.current, .paused] {
            let model = LifecycleModel.build(lifecycle(state), situation: Self.repositoryPause)
            XCTAssertFalse(model.live, "no working dot")
            XCTAssertEqual(model.stages[0].state, .paused)
            XCTAssertEqual(model.stages[0].status, .idle)
            XCTAssertEqual(model.stages[0].symbol, "pause.circle")
            XCTAssertTrue(model.stages[0].line.hasPrefix("Paused · "), model.stages[0].line)
            XCTAssertFalse(model.stages[0].line.contains("so far"), model.stages[0].line)
        }
    }

    func testTheLifecycleSaysEachSituation() {
        let working = LifecycleModel.build(lifecycle(.current), situation: Situation(kind: .working, cause: ""))
        XCTAssertTrue(working.live)
        XCTAssertEqual(working.stages[0].state, .current)
        XCTAssertEqual(working.stages[0].status, .working)
        XCTAssertTrue(working.stages[0].line.hasPrefix("Now · "), working.stages[0].line)

        let you = LifecycleModel.build(lifecycle(.current), situation: Situation(kind: .you, cause: "Which way?"))
        XCTAssertFalse(you.live)
        XCTAssertEqual(you.stages[0].status, .you)
        XCTAssertEqual(you.stages[0].word, "Waiting on you")
        XCTAssertEqual(you.stages[0].symbol, DesignTokens.SituationKind.you.symbol)

        let idle = LifecycleModel.build(lifecycle(.current), situation: Situation(kind: .slot, cause: "Every slot is in use."))
        XCTAssertFalse(idle.live)
        XCTAssertEqual(idle.stages[0].status, .idle)
        XCTAssertTrue(idle.stages[0].line.hasPrefix("Waiting · "), idle.stages[0].line)
        XCTAssertEqual(idle.stages[0].symbol, DesignTokens.SituationKind.slot.symbol)

        // Without a situation, the read's state says it, as before.
        let bare = LifecycleModel.build(lifecycle(.current))
        XCTAssertTrue(bare.live)
        XCTAssertTrue(bare.stages[0].line.hasPrefix("Now · "), bare.stages[0].line)
        XCTAssertEqual(LifecycleModel.build(lifecycle(.paused)).stages[0].line.hasPrefix("Paused · "), true)
    }

    func testTheCurrentStageOfEveryKind() {
        let working = LifecycleModel.currentStage(.ci)
        XCTAssertEqual(working, .init(state: .current, word: "Now", status: .working, symbol: DesignTokens.Status.working.symbol))
        XCTAssertEqual(LifecycleModel.currentStage(.provider).state, .paused)
        XCTAssertEqual(LifecycleModel.currentStage(.retrying).word, "Retrying")
        XCTAssertEqual(LifecycleModel.currentStage(.retrying).status, .problem)
        XCTAssertEqual(LifecycleModel.currentStage(.subTickets).word, "Waiting")
        // A pause that holds the ticket says Paused, whatever else it waits on.
        XCTAssertEqual(LifecycleModel.currentStage(.you, paused: true).word, "Paused")
        XCTAssertEqual(LifecycleModel.currentStage(.working, paused: true).state, .paused)
        for kind in DesignTokens.SituationKind.allCases where ![.working, .ci, .build].contains(kind) {
            let stage = LifecycleModel.currentStage(kind)
            XCTAssertNotEqual(stage.word, "Now", "\(kind) never says Now")
            XCTAssertNotEqual(stage.status, .working, "\(kind) is never in the working colour")
        }
    }

    // MARK: - The fixture

    func testThePausedHomeFixtureReadsItsFirstSlotPaused() throws {
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/director-app/home-queue-paused/api/v1")
        let fixture = try XCTUnwrap(HomeQueueFixture(try Data(contentsOf: directory.appendingPathComponent(HomeQueueFixture.fileName))))
        let read = try XCTUnwrap(HomeRead.decode(fixture.answer(query: "offset=0&limit=100", views: nil, slotCount: nil)))
        let card = HomeQueueCards.card(try XCTUnwrap(read.slots[0].ticket), reference: reference)
        XCTAssertEqual(card.status, .idle)
        XCTAssertEqual(card.stages[0].line, "Paused")
        XCTAssertEqual(card.pillSymbol, "pause.circle")
    }
}
