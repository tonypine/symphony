import XCTest
@testable import SymphonyBarCore

/// The Conductor's steer of a running run (`conductor.steer`), from `Tests/Fixtures/timeline/conductor-steer.json`: one
/// entry inside the run's group, "Conductor steered" with the message whole, and no entry of its own on the timeline.
final class ConductorSteerTests: XCTestCase {
    private static let fixture = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/timeline/conductor-steer.json")

    private func model() throws -> TimelineModel {
        let history = try XCTUnwrap(TicketEventsPayload.decode(Data(contentsOf: Self.fixture)))
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        return TimelineModel.build(history, reference: Date(timeIntervalSince1970: 1_791_450_000), calendar: utc)
    }

    func testTheSteerIsAnEntryInsideItsRunsGroupAndNoneOfItsOwn() throws {
        let model = try model()
        let runs = model.items.compactMap(\.run)
        let run = try XCTUnwrap(runs.first { $0.id == "run-2" })
        // The run walks no steps: the steer stands in its conversation, once, a message of the Conductor's own.
        let steers = run.facts.compactMap { fact -> ConductorMessage? in
            if case let .conductor(message) = fact.kind { return message }
            return nil
        }
        XCTAssertEqual(steers.map(\.steer), ["The build fails the same way twice. Read its first error before you change the code again."])
        XCTAssertEqual(steers.first?.id, "s2")
        XCTAssertNotNil(steers.first?.at)
        XCTAssertEqual(steers.first?.watch?.action, "steered this run")
        XCTAssertTrue(run.conductorMessages.isEmpty)

        let entries = model.items.filter { if case .entry = $0 { return true } else { return false } }
        XCTAssertTrue(entries.isEmpty, "the steer folds into its run's group")
    }

    func testOnlyASteerWithTextIsOne() throws {
        func event(_ type: String, text: String) throws -> TicketEventsPayload.Event {
            let json: [String: Any] = [
                "id": "e1", "seq": 1, "at": "2026-10-08T09:20:00Z", "type": type, "run_id": "run-2",
                "payload": ["text": text], "artifacts": [], "children": [],
            ]
            return try JSONDecoder().decode(TicketEventsPayload.Event.self, from: JSONSerialization.data(withJSONObject: json))
        }
        XCTAssertNotNil(RunSteer(event: try event("conductor.steer", text: "Read the error.")))
        XCTAssertNil(RunSteer(event: try event("conductor.steer", text: "  ")))
        XCTAssertNil(RunSteer(event: try event("note", text: "Read the error.")))
    }

    /// The server records a steer a person's message caused with `trigger: "message"`; a trigger this build has no
    /// name for must not drop the event either.
    func testASteerIsReadWhateverItsTrigger() throws {
        for trigger in ["message", "step_failed_twice", "a_trigger_added_later"] {
            let json: [String: Any] = [
                "id": "s-\(trigger)", "seq": 1, "at": "2026-10-08T09:20:00Z", "type": "conductor.steer", "run_id": "run-2",
                "payload": ["text": "Keep the button word.", "when": "next_turn", "trigger": trigger, "delivered": ["how": "next_turn"]],
                "summary": ["title": "Conductor steered", "detail": "Keep the button word."], "artifacts": [], "children": [],
            ]
            let event = try JSONDecoder().decode(TicketEventsPayload.Event.self, from: JSONSerialization.data(withJSONObject: json))
            XCTAssertEqual(RunSteer(event: event)?.text, "Keep the button word.", trigger)

            let update = #"{"text":"Told the run.","watch":{"run_id":"run-2","trigger":"\#(trigger)","steered":true,"when":"next_turn","stopped":false}}"#
            let watch = try JSONDecoder().decode(TicketEventsPayload.Payload.self, from: Data(update.utf8)).watch
            XCTAssertEqual(watch?.trigger, trigger)
            XCTAssertEqual(watch?.steered, true)
        }
    }
}
