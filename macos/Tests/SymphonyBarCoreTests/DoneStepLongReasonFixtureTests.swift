@testable import SymphonyBarCore
import XCTest

/// The fixtures that show a finished step's long summary beside a failed step's long reason: the Gallery's run
/// (`Tests/Fixtures/timeline/done-step-long-reason.json`) and the Director's QA state for SY-97
/// (`Tests/Fixtures/director-app/done-step-long-reason`).
final class DoneStepLongReasonFixtureTests: XCTestCase {
    private static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures", isDirectory: true)

    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private func run(_ path: String, id: String) throws -> RunGroupModel {
        let data = try Data(contentsOf: Self.fixtures.appendingPathComponent(path))
        let history = try XCTUnwrap(TicketEventsPayload.decode(data), path)
        let reference = ISO8601DateFormatter().date(from: "2026-10-30T10:00:00Z")!
        return try XCTUnwrap(TimelineModel.build(history, reference: reference, calendar: utc).run(id), path)
    }

    private func assertDoneAndFailedSteps(_ run: RunGroupModel, file: StaticString = #filePath, line: UInt = #line) throws {
        let code = try XCTUnwrap(run.steps.first { $0.stepID == "code" }, file: file, line: line)
        XCTAssertEqual(code.state, .done, file: file, line: line)
        XCTAssertTrue(code.hasLongReason, "Write the code's summary is longer than the row", file: file, line: line)
        XCTAssertTrue(code.reasonDetail?.hasPrefix("Merged main 3db6bb7c") ?? false, file: file, line: line)
        XCTAssertTrue(code.canUnfold, file: file, line: line)
        let tests = try XCTUnwrap(run.steps.first { $0.stepID == "tests" }, file: file, line: line)
        XCTAssertEqual(tests.state, .failed, file: file, line: line)
        XCTAssertTrue(tests.hasLongReason, file: file, line: line)
    }

    func testTheGallerysRunHasADoneStepWithALongSummaryBesideAFailedOne() throws {
        try assertDoneAndFailedSteps(run("timeline/done-step-long-reason.json", id: "impl-1"))
    }

    func testTheDirectorsQAStateServesSY97WithTheSameTwoSteps() throws {
        try assertDoneAndFailedSteps(run("director-app/done-step-long-reason/api/v1/repos/symphony/tickets/SY-97/events.json", id: "run-impl-1"))
    }
}
