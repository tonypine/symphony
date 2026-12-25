@testable import SymphonyBarCore
import XCTest
@testable import SymphonyBarUI

/// MA-7's run 14 read as its run group (`Tests/Fixtures/run-blocks`): the rows of a long run and of the run working
/// again after its question, and a progress track that never outgrows its column.
final class RunBlockTests: XCTestCase {
    private static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/run-blocks")

    private func run(_ events: String, issue: String? = nil, reference: String) throws -> RunGroupModel {
        let history = try XCTUnwrap(TicketEventsPayload.decode(Data(contentsOf: Self.fixtures.appendingPathComponent(events))))
        let runNow = try issue.map { try XCTUnwrap(RunNow.decode(issue: Data(contentsOf: Self.fixtures.appendingPathComponent($0)))) }
        let date = try XCTUnwrap(ISO8601DateFormatter().date(from: reference))
        return try XCTUnwrap(RunGroupModel.groups(history, runNow: runNow, reference: date).last)
    }

    private func titles(_ items: [StepListItem]) -> [String] {
        items.map { item in
            switch item {
            case let .step(step): step.title
            case let .ranNothing(steps): StepListItem.ranNothingTitle(steps.count)
            }
        }
    }

    func testTheLongRunReadsAsOneLineAPass() throws {
        let run = try run("long.json", reference: "2026-12-09T21:50:00Z")
        XCTAssertEqual(titles(StepListItem.items(run.steps)), [
            "Write the code", "7 checks skipped: the manifest has no checks", "The plan's checks are proved",
            "Push refused: .github/workflows/ci.yml is protected", "Write the code (again)", "Write the code",
            "7 checks skipped: the manifest has no checks", "The plan's checks are proved",
            "Push refused: .github/workflows/ci.yml is protected", "Write the code (again)",
            "7 checks skipped: the manifest has no checks", "The plan's checks are proved", "Hand off: push and open the pull request",
        ])
        let refusal = try XCTUnwrap(run.steps.first(where: \.isPushRefusal))
        XCTAssertEqual(refusal.state, .failed)
        XCTAssertFalse(refusal.stopsTheRun, "a refused push stops nothing: the run goes on")
    }

    func testAFinishedRunsBadgeSaysItsOutcome() throws {
        XCTAssertEqual(try run("long.json", reference: "2026-12-09T21:50:00Z").word, "Handed off")
        XCTAssertEqual(TicketEventsPayload.exitState("ended normally").1, "done")
        XCTAssertEqual(TicketEventsPayload.exitState("handoff").0, .done)
        XCTAssertEqual(TicketEventsPayload.exitState("failed (exit 1)").0, .failed)
    }

    func testTheChecksAStepProvedAreOneGroupAtTheStepRowsPitch() throws {
        let run = try run("long.json", reference: "2026-12-09T21:50:00Z")
        let code = try XCTUnwrap(run.steps.first)
        let proved = RunConversation.entries([], facts: code.facts).compactMap { $0.fact.flatMap { RunFactGroup($0.kind) } }
            .filter { $0.content == .checks }
        XCTAssertEqual(proved.count, 1, "every check the step proved is one fold line")
        XCTAssertGreaterThan(proved[0].rows.flatMap(\.checkIDs).count, 1)

        let at = TicketPage.date("2026-12-09T21:40:00Z")
        let sideBySide = RunConversation.entries([], facts: [
            RunFact(id: "t", date: at, kind: .testResult(TicketTestResult(passed: 3, failed: 0))),
            RunFact(id: "p", date: at, kind: .provedChecks([TicketProvedCheck(checkID: "c1", proof: "a_test.exs")])),
        ])
        XCTAssertEqual(RunConversationView.spacing(sideBySide[0], sideBySide[1]), StepListMetrics.rowSpacing)
    }

    func testTheRunsTimeIsSaidOnceInItsHeader() throws {
        let run = try run("long.json", reference: "2026-12-09T21:50:00Z")
        XCTAssertEqual(run.meta, "Claude Opus 5.5 · 2.3M tokens")
        XCTAssertNotNil(run.durationSeconds)
    }

    func testTheRunWorkingAgainAfterItsQuestionReadsAsRunning() throws {
        let run = try run("resumed.json", issue: "resumed-issue.json", reference: "2026-12-09T21:44:47Z")
        XCTAssertEqual(run.state, .running)
        XCTAssertEqual(run.steps.last?.state, .current)
        XCTAssertEqual(run.steps.last?.title, "Write the code")
    }

    func testOneStepThatRanNothingKeepsItsOwnRow() {
        let ran = RunStep(id: "code", stepID: "code", title: "Write the code", state: .done)
        var empty = RunStep(id: "lint", stepID: "lint", title: "Format and lint", state: .skipped)
        empty.ranNothing = true
        XCTAssertEqual(StepListItem.items([ran, empty, ran]).map(\.id), ["code", "lint", "code"])
        XCTAssertEqual(StepListItem.ranNothingTitle(1), "1 check skipped: the manifest has no checks")
    }

    func testTheTrackNeverOutgrowsItsWidth() {
        for count in [0, 1, 5, 10, 11, 25, 37, 80, 400] {
            let track = StepBars.track(count: count)
            XCTAssertLessThanOrEqual(track.width, StepBars.maxWidth, "\(count) steps")
        }
        XCTAssertEqual(StepBars.track(count: 5), .init(barWidth: StepBars.fullBar, gap: StepBars.fullGap, perBar: 1, width: 82))
        XCTAssertEqual(StepBars.track(count: 20).perBar, 1, "20 steps narrow their bars")
        XCTAssertLessThan(StepBars.track(count: 20).barWidth, StepBars.fullBar)
        XCTAssertGreaterThan(StepBars.track(count: 37).perBar, 1, "MA-7's 37 steps merge")
        XCTAssertGreaterThan(StepBars.track(count: 80).perBar, 1, "80 steps merge")
    }

    func testAMergedBarShowsTheStepThatMattersMost() {
        let done = RunStep(id: "a", stepID: "a", title: "A", state: .done)
        let failed = RunStep(id: "b", stepID: "b", title: "B", state: .failed)
        let current = RunStep(id: "c", stepID: "c", title: "C", state: .current)
        XCTAssertEqual(StepBars.marks([done, failed, done, current], perBar: 2).map(\.id), ["b", "c"])
        XCTAssertEqual(StepBars.marks([done, failed], perBar: 1).map(\.id), ["a", "b"])
    }
}

/// The runner's session id and the session it sent whole are bookkeeping: no entry of the timeline says "Agent event · session".
final class RunBlockTimelineTests: XCTestCase {
    func testTheAgentsSessionEventIsNoEntry() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/run-blocks/long.json")
        let history = try XCTUnwrap(TicketEventsPayload.decode(Data(contentsOf: url)))
        XCTAssertTrue(history.events.contains { $0.type == "agent.event" && $0.payload.kind == "session" })
        let entries = TimelineModel.entries(history, reference: Date())
        XCTAssertFalse(entries.contains { $0.title.contains("Agent event") })
        let sent = try String(contentsOf: url, encoding: .utf8).replacingOccurrences(of: #""kind": "session""#, with: #""kind": "transcript""#)
        let withSessions = try XCTUnwrap(TicketEventsPayload.decode(Data(sent.utf8)))
        XCTAssertTrue(withSessions.events.contains { $0.type == "agent.event" && $0.payload.kind == "transcript" })
        XCTAssertEqual(TimelineModel.entries(withSessions, reference: Date()).map(\.id), entries.map(\.id))
        let refusals = Set(history.events.filter { $0.type == "git.push_failed" }.map(\.id))
        XCTAssertFalse(refusals.isEmpty)
        XCTAssertFalse(entries.contains { refusals.contains($0.id) }, "a refused push is a row of its run")
    }
}
