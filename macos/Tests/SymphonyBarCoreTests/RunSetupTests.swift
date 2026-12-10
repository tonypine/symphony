import Foundation
@testable import SymphonyBarCore
import XCTest

/// A host run's setup (`run.setup_step`), from the fixture in `Tests/Fixtures/run-setup`: MA-7's run 1, which failed
/// pulling its image, and its run 2, setting up its sandbox mid pull.
final class RunSetupTests: XCTestCase {
    private static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/run-setup")

    private func fixture(_ name: String) throws -> Data {
        try Data(contentsOf: Self.fixtures.appendingPathComponent(name))
    }

    private let reference = ISO8601DateFormatter().date(from: "2026-12-09T10:01:00Z")!

    private func groups() throws -> [RunGroupModel] {
        let history = try XCTUnwrap(TicketEventsPayload.decode(fixture("events.json")))
        let runNow = try XCTUnwrap(RunNow.decode(issue: fixture("issue.json")))
        return RunGroupModel.groups(history, runNow: runNow, reference: reference)
    }

    func testARunThatSetsUpItsSandboxSaysSoAndTheStepItIsOnWithItsBytes() throws {
        let live = try XCTUnwrap(groups().last)
        XCTAssertEqual(live.title, "Code #2")
        XCTAssertEqual(live.word, "Setting up sandbox")
        XCTAssertEqual(live.meta, "Pull the run image · 1.2 of 3.4 GB")
        // Its steps are its setup's, each with its time; the one it is on is open, and no second row stands for it.
        XCTAssertEqual(live.steps.map(\.title), ["Get the pull credential", "Pull the run image"])
        XCTAssertEqual(live.steps.map(\.state), [.done, .current])
        XCTAssertEqual(live.steps[0].durationSeconds, 1)
        XCTAssertEqual(live.steps[1].durationSeconds, 59)
    }

    func testARunThatFailedInItsSetupShowsTheFailureOnItsStepAndNoModel() throws {
        let failed = try XCTUnwrap(groups().first)
        XCTAssertEqual(failed.title, "Code #1")
        XCTAssertEqual(failed.state, .failed)
        XCTAssertEqual(failed.steps.map(\.title), ["Download the runner", "Pull the run image"])
        XCTAssertEqual(failed.steps.map(\.state), [.done, .failed])
        XCTAssertEqual(failed.steps[0].reason, "Cached")
        XCTAssertEqual(failed.steps[1].reason, "no space left on device")
        XCTAssertEqual(failed.steps[1].durationSeconds, 150)
        XCTAssertNil(failed.model)
        XCTAssertFalse(failed.meta?.contains("None") ?? false)
        XCTAssertNil(failed.setupLine)
    }

    func testARunNowThatRunsKeepsItsOwnWordAndLine() {
        let runNow = RunNow(currentStep: nil, lines: [], runID: "run-2", phase: "running", setupStep: nil)
        XCTAssertFalse(runNow.isSettingUp)
    }

    func testAPullsBytesReadInTheUnitOfItsTotal() {
        XCTAssertEqual(RunNow.SetupStep(step: "Pull the run image").line, "Pull the run image")
        XCTAssertEqual(RunNow.SetupStep(step: "Pull", bytesDone: 1, bytesTotal: 0).line, "Pull")
        XCTAssertEqual(RunNow.SetupStep.bytes(120_000_000, of: 800_000_000), "120 of 800 MB")
        XCTAssertEqual(RunNow.SetupStep.bytes(5_000, of: 40_000), "5.0 of 40.0 KB")
    }

    func testEveryRunKindHasItsShortName() {
        let names = [
            "implementation": "Code", "rework": "Rework", "code_review": "Code review", "qa": "QA", "ci_fix": "CI fix",
            "review_feedback": "Feedback", "landing": "Landing", "epic_review": "Epic review", "conductor": "Conductor",
            "plan_revision": "Plan",
        ]
        for (kind, name) in names {
            XCTAssertEqual(TicketEventsPayload.runTitle(kind: kind, number: 3), "\(name) #3")
        }
        XCTAssertEqual(TicketEventsPayload.runTitle(kind: nil, number: nil), "Agent")
        XCTAssertEqual(TicketEventsPayload.runTitle(kind: "new_kind", number: 1), "New kind #1")
    }
}
