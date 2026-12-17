@testable import SymphonyBarCore
import XCTest

/// The Conductor speaking, from `Tests/Fixtures/timeline/conductor-watch.json`: a message at a junction is an entry of
/// the timeline; what it said while it watched a run is drawn inside that run's group, after the last step that started
/// before it; a message about a run the page does not have falls back to the timeline.
final class ConductorMessageTests: XCTestCase {
    private static let fixture = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/timeline/conductor-watch.json")

    private let reference = ISO8601DateFormatter().date(from: "2026-10-08T10:00:00Z")!

    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private func model() throws -> TimelineModel {
        let history = try XCTUnwrap(TicketEventsPayload.decode(Data(contentsOf: Self.fixture)))
        return TimelineModel.build(history, reference: reference, calendar: utc)
    }

    private func event(_ payload: String, type: String = "conductor.update") throws -> TicketEventsPayload.Event {
        let json = #"{"id":"e1","seq":1,"at":"2026-10-08T09:20:00Z","type":"\#(type)","run_id":"run-c1","payload":\#(payload),"artifacts":[],"children":[]}"#
        return try JSONDecoder().decode(TicketEventsPayload.Event.self, from: Data(json.utf8))
    }

    // MARK: - The payload

    func testAPayloadWithoutAWatchIsAJunctionMessage() throws {
        let message = try XCTUnwrap(ConductorMessage(event: event(#"{"junction":"after_coding","text":" Built. "}"#), runTitle: "Conductor #2"))
        XCTAssertEqual(message.text, "Built.")
        XCTAssertEqual(message.junction, .afterCoding)
        XCTAssertEqual(message.junctionWords, "after coding")
        XCTAssertEqual(message.runTitle, "Conductor #2")
        XCTAssertNil(message.watch)
        XCTAssertFalse(message.actedOnRun)
        XCTAssertNil(message.watchedRunID)
    }

    func testEveryJunctionHasItsWords() {
        XCTAssertEqual(
            ConductorJunction.allCases.map(\.words),
            [
                "grooming", "after coding", "after QA failed", "after QA was blocked", "after rework", "after a failed run", "before merge", "answering your message",
                "after a sub-ticket ended", "at the final check", "after a message on a sub-ticket", "during a run",
            ]
        )
    }

    func testAnUnknownJunctionHasNoWords() throws {
        let message = try XCTUnwrap(ConductorMessage(event: event(#"{"junction":"somewhere_new","text":"Hello."}"#)))
        XCTAssertNil(message.junction)
        XCTAssertNil(message.junctionWords)
    }

    func testAWatchPayloadReadsWhatItHas() throws {
        let message = try XCTUnwrap(ConductorMessage(event: event(
            #"{"text":"Look at line 443.","watch":{"run_id":"run-2","trigger":"step_failed_twice","steered":true,"when":"next_turn","stopped":false}}"#
        )))
        XCTAssertEqual(message.watch, ConductorWatch(runID: "run-2", trigger: "step_failed_twice", steered: true, when: "next_turn", stopped: false))
        XCTAssertEqual(message.watchedRunID, "run-2")
        XCTAssertTrue(message.actedOnRun)
        XCTAssertEqual(message.watch?.action, "steered this run")
        XCTAssertEqual(message.watch?.timing, "at its next turn")
    }

    func testAWatchReadsEveryFieldAsOptional() throws {
        for (payload, expected) in [
            (#"{"text":"x","watch":{}}"#, ConductorWatch()),
            (#"{"text":"x","watch":{"run_id":7,"steered":"yes","when":3,"stopped":null,"trigger":[]}}"#, ConductorWatch()),
            (#"{"text":"x","watch":{"run_id":"r","stopped":true}}"#, ConductorWatch(runID: "r", stopped: true)),
            (#"{"text":"x","watch":{"run_id":"  "}}"#, ConductorWatch()),
        ] {
            XCTAssertEqual(try XCTUnwrap(ConductorMessage(event: event(payload))).watch, expected, payload)
        }
        // A watch that is not a map is no watch.
        XCTAssertNil(try XCTUnwrap(ConductorMessage(event: event(#"{"text":"x","watch":"run-2"}"#))).watch)
        XCTAssertNil(try XCTUnwrap(ConductorMessage(event: event(#"{"text":"x","watch":null}"#))).watch)
    }

    func testWhatTheConductorDidToTheRun() {
        XCTAssertEqual(ConductorWatch(stopped: true).action, "stopped this run")
        XCTAssertEqual(ConductorWatch(steered: true, stopped: true).action, "stopped this run")
        XCTAssertEqual(ConductorWatch(steered: true, when: "now").timing, "now")
        XCTAssertNil(ConductorWatch().action)
        XCTAssertNil(ConductorWatch(steered: true, when: "later").timing)
        XCTAssertNil(ConductorWatch(steered: true).timing)
        XCTAssertFalse(ConductorWatch(runID: "r").acted)
    }

    func testOnlyAnUpdateWithTextIsAMessage() throws {
        XCTAssertNil(ConductorMessage(event: try event(#"{"text":"  "}"#)))
        XCTAssertNil(ConductorMessage(event: try event(#"{"junction":"after_coding"}"#)))
        XCTAssertNil(ConductorMessage(event: try event(#"{"text":"Read."}"#, type: "conductor.steer")))
    }

    func testTheMessageForVoiceOverStartsWithTheConductorAndReadsThePlainWords() throws {
        let junction = try XCTUnwrap(ConductorMessage(event: event(#"{"junction":"after_qa_fail","text":"**QA found {problem}one problem{/}.**"}"#)))
        XCTAssertEqual(junction.accessibilityLabel(time: "17:44"), "Conductor, after QA failed, 17:44, QA found one problem.")
        let steered = try XCTUnwrap(ConductorMessage(event: event(#"{"text":"Look at `a.swift`.","watch":{"run_id":"r","steered":true,"when":"now"}}"#)))
        XCTAssertEqual(steered.accessibilityLabel(time: nil), "Conductor, steered this run, now, Look at a.swift.")
    }

    // MARK: - On the timeline

    func testAJunctionMessageIsAnEntryThatCarriesTheConductorsWords() throws {
        let entries = try model().items.compactMap { item -> TimelineEntry? in
            if case let .entry(entry) = item { return entry }
            return nil
        }
        let junction = try XCTUnwrap(entries.first { $0.id == "c4" })
        let message = try XCTUnwrap(junction.conductor)
        XCTAssertEqual(message.junction, .afterQAFail)
        XCTAssertEqual(message.runTitle, "Conductor #1", "the footer's words stay with the message, for its help")
        XCTAssertEqual(junction.kind, .update)
        XCTAssertFalse(junction.isMechanical)
        XCTAssertNil(try XCTUnwrap(entries.first { $0.id == "c5" }.map(\.conductor)).flatMap(\.junction))
    }

    func testAWatchOfARunOnThePageIsNoEntryOfTheTimeline() throws {
        let ids = try model().items.compactMap { item -> String? in
            if case let .entry(entry) = item { return entry.id }
            return nil
        }
        XCTAssertEqual(Set(ids), ["c4", "c5"], "c2 and c3 are inside run-2's group")
    }

    func testAWatchOfARunThePageDoesNotHaveFallsBackToTheTimeline() throws {
        let entry = try XCTUnwrap(model().items.compactMap { item -> TimelineEntry? in
            if case let .entry(entry) = item, entry.id == "c5" { return entry }
            return nil
        }.first)
        XCTAssertEqual(entry.conductor?.text, "Watching a run this page does not have.")
        XCTAssertEqual(entry.conductor?.watchedRunID, "run-gone")
    }

    // MARK: - Inside a run

    func testWhatItSaidWhileWatchingIsInsideTheRunAfterTheLastStepThatStartedBeforeIt() throws {
        let run = try XCTUnwrap(model().run("run-2"))
        XCTAssertEqual(run.steps.map(\.title), ["Read the open findings", "Write the code", "Build", "Write the code", "Build"])
        // Each spoke between two steps: c2 (09:02:45) and the steer r8 no message sent (09:02:50) after Build, the third
        // step; c3 (09:04:20) after the second Write the code (09:03:00 to 09:04:00).
        XCTAssertEqual(run.conductorMessages.map(\.id), ["c2", "r8", "c3"])
        XCTAssertEqual(run.conductorMessages.map(\.afterStep), [2, 2, 3])
        XCTAssertFalse(run.conductorMessages[0].message.actedOnRun)
        XCTAssertEqual(run.conductorMessages[1].message.steer, "Read the first build error before you change the code.")
        XCTAssertTrue(run.conductorMessages[2].message.actedOnRun)
        XCTAssertEqual(run.conductorMessages[2].message.watch?.timing, "at its next turn")
        XCTAssertEqual(run.conductorMessages[0].message.runTitle, "Conductor #1")
    }

    func testTheConductorsOwnRunHoldsNoMessagesOfItsOwn() throws {
        XCTAssertEqual(try XCTUnwrap(model().run("run-c1")).conductorMessages, [])
    }

    func testAStepsTimePlacesAMessage() {
        func at(_ time: String) -> Date { ISO8601DateFormatter().date(from: "2026-10-08T\(time)Z")! }
        let steps = [RunStep(id: "a", stepID: "a", title: "A", state: .done), RunStep(id: "b", stepID: "b", title: "B", state: .done)]
        let spans: [Int: RunGroupModel.StepSpan] = [
            0: .init(start: at("09:00:00"), end: at("09:01:00")), 1: .init(start: at("09:02:00"), end: nil),
        ]
        XCTAssertNil(RunGroupModel.afterStep(at("08:59:59"), steps: steps, spans: spans), "before the first step")
        XCTAssertEqual(RunGroupModel.afterStep(at("09:00:00"), steps: steps, spans: spans), 0)
        XCTAssertEqual(RunGroupModel.afterStep(at("09:01:30"), steps: steps, spans: spans), 0, "between two steps")
        XCTAssertEqual(RunGroupModel.afterStep(at("09:05:00"), steps: steps, spans: spans), 1)
        XCTAssertEqual(RunGroupModel.afterStep(nil, steps: steps, spans: spans), 1, "no time: last")
        XCTAssertEqual(RunGroupModel.afterStep(at("09:05:00"), steps: steps, spans: [:]), 1, "no step times: last")
        XCTAssertNil(RunGroupModel.afterStep(at("09:05:00"), steps: [], spans: [:]))
    }

    func testASteerFoldsIntoTheMessageThatSentItAndAnotherIsAMessageOfItsOwn() throws {
        let run = try XCTUnwrap(model().run("run-2"))
        let c3 = try XCTUnwrap(run.conductorMessages.first { $0.id == "c3" }?.message)
        XCTAssertNil(c3.steer, "r11 says what c3 says: c3 alone")
        XCTAssertEqual(run.conductorMessages.filter { $0.id == "r11" }, [], "the steer is not drawn a second time")
        XCTAssertTrue(try XCTUnwrap(run.conductorMessages.first { $0.id == "r8" }).message.actedOnRun)
    }

    func testASteerWithNoMessageBesideItStays() throws {
        let history = try XCTUnwrap(TicketEventsPayload.decode(Data(contentsOf: Self.fixture)))
        let run = try XCTUnwrap(history.runs["run-2"])
        let events = history.events.filter { $0.runID == "run-2" }
        let group = RunGroupModel.group(run, events: events, reference: reference)
        XCTAssertEqual(group.conductorMessages.map(\.id), ["r8", "r11"])
        XCTAssertEqual(group.conductorMessages.map { $0.message.steer != nil }, [true, true])
    }

    /// Tony saw the Conductor's card and its steer under a running "Write the code" step, though both came while it
    /// ran: what it says during a step stands inside that step, among the agent's lines, once.
    func testWhatTheConductorSaysDuringAStepStandsInsideItOnceInTimeOrder() throws {
        let history = try XCTUnwrap(TicketEventsPayload.decode(Data(contentsOf: Self.fixture)))
        let run = try XCTUnwrap(history.runs["run-2"])
        let steer = try JSONDecoder().decode(TicketEventsPayload.Event.self, from: JSONSerialization.data(withJSONObject: [
            "id": "mid", "seq": 99, "at": "2026-10-08T09:03:31Z", "type": "conductor.steer", "run_id": "run-2",
            "payload": ["text": "Run the failing test alone first.", "when": "next_turn", "trigger": "step_failed"],
            "artifacts": [], "children": [],
        ] as [String: Any]))
        let message = ConductorMessage(
            id: "m1", at: ISO8601DateFormatter().date(from: "2026-10-08T09:03:30Z"), text: "The tests fail the same way twice.",
            watch: ConductorWatch(runID: "run-2", steered: true, when: "next_turn")
        )
        let events = history.events.filter { $0.runID == "run-2" } + [steer]
        let group = RunGroupModel.group(run, events: events, reference: reference, conductorMessages: [message])

        let inside = group.steps[3].facts.compactMap { fact -> ConductorMessage? in
            if case let .conductor(message) = fact.kind { return message }
            return nil
        }
        XCTAssertEqual(inside.map(\.id), ["m1"], "the second Write the code ran 09:03:00 to 09:04:00")
        XCTAssertEqual(inside.first?.steer, "Run the failing test alone first.")
        XCTAssertEqual(inside.first?.gist, "Run the failing test alone first.")
        XCTAssertFalse(group.conductorMessages.contains { $0.id == "m1" || $0.id == "mid" }, "nothing trails after the steps")

        let entries = RunConversation.entries([
            TranscriptLine(kind: .say, text: "Running the tests.", at: "2026-10-08T09:03:10Z"),
            TranscriptLine(kind: .say, text: "Reading the failure.", at: "2026-10-08T09:03:50Z"),
        ], facts: group.steps[3].facts)
        XCTAssertEqual(entries.map(\.kind), [.note, .fact, .note], "between the agent's lines, at its time")
    }

    func testASteerFoldsOnlyIntoAMessageWrittenShortlyBeforeIt() {
        let message = ConductorMessage(id: "m", at: nil, text: "Hi.", watch: ConductorWatch(steered: true))
        XCTAssertEqual(RunGroupModel.steered([message], steers: []).map(\.id), ["m"])
        let late = RunSteer(id: "s", at: Date(timeIntervalSince1970: 1_000), text: "Go.")
        let early = ConductorMessage(id: "e", at: Date(timeIntervalSince1970: 1_000 - RunGroupModel.steerPairing - 1), text: "x", watch: ConductorWatch(steered: true))
        XCTAssertEqual(RunGroupModel.steered([early], steers: [late]).map(\.id), ["e", "s"], "too long after: its own")
    }
}
