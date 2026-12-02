import XCTest
@testable import SymphonyBarCore

final class APIFixturesTests: XCTestCase {
    private var root: URL!
    private var fixtures: APIFixtures!

    override func setUpWithError() throws {
        root = uniqueTemporaryDirectory("api-fixtures")
        let directory = root.appendingPathComponent("fixtures/api/v1", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(#"{"counts":{"running":2}}"#.utf8).write(to: directory.appendingPathComponent("state.json"))
        fixtures = APIFixtures(
            directory: root.appendingPathComponent("fixtures"),
            requestLog: root.appendingPathComponent("qa/api-requests.jsonl"),
            bundledBase: nil,
            appBuild: nil
        )
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func request(_ path: String, method: String = "GET", body: [String: String]? = nil) -> URLRequest {
        var request = URLRequest(url: APIFixtures.baseURL.appendingPathComponent(path))
        request.httpMethod = method
        request.httpBody = body.flatMap { try? JSONSerialization.data(withJSONObject: $0) }
        return request
    }

    /// The shipped fixtures QA points `SYMPHONY_BAR_QA_API_FIXTURES` at.
    static var shippedRunning: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/director-app/running", isDirectory: true)
    }

    func testAGetWithAQueryReadsItsOwnFileFirstElseThePathsFile() throws {
        let directory = root.appendingPathComponent("fixtures/api/v1")
        try Data(#"{"events":[]}"#.utf8).write(to: directory.appendingPathComponent("events.json"))
        try Data(#"{"events":[{"id":"e1"}]}"#.utf8).write(to: directory.appendingPathComponent("events.epic=TP-1381&limit=200&notable=true.json"))
        func get(_ path: String) -> String {
            let (data, response) = fixtures.answer(URLRequest(url: URL(string: path, relativeTo: APIFixtures.baseURL)!))
            XCTAssertEqual(response.statusCode, 200)
            return String(decoding: data, as: UTF8.self)
        }
        XCTAssertEqual(get("/api/v1/events?epic=TP-1381&limit=200&notable=true"), #"{"events":[{"id":"e1"}]}"#)
        XCTAssertEqual(get("/api/v1/events?limit=200&notable=false"), #"{"events":[]}"#)
        XCTAssertEqual(get("/api/v1/events"), #"{"events":[]}"#)
        // A query can't reach out of the directory.
        XCTAssertNil(fixtures.queryFixture(of: directory.appendingPathComponent("events.json"), query: "a=/../state"))
        XCTAssertNil(fixtures.queryFixture(of: directory.appendingPathComponent("events.json"), query: ""))
    }

    /// The Journal's fixture answers its notable read, its epic filter and its Everything with their own pages.
    func testTheJournalFixtureAnswersEachFilterWithItsOwnPage() throws {
        let journal = APIFixtures(
            directory: Self.shippedRunning.deletingLastPathComponent().appendingPathComponent("journal"),
            requestLog: root.appendingPathComponent("qa/api-requests.jsonl")
        )
        func count(_ query: JournalQuery) -> Int? {
            let (data, _) = journal.answer(URLRequest(url: URL(string: "/" + query.path(), relativeTo: APIFixtures.baseURL)!))
            return JournalPayload.decode(data)?.events.count
        }
        XCTAssertEqual(count(JournalQuery()), 16)
        XCTAssertEqual(count(JournalQuery(epic: "TP-1381")), 12)
        XCTAssertEqual(count(JournalQuery(everything: true)), 21)
        XCTAssertEqual(count(JournalQuery(epic: "TP-1381", everything: true)), 17)
    }

    func testGetReadsThePathsFile() {
        let (data, response) = fixtures.answer(request("api/v1/state"))
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), #"{"counts":{"running":2}}"#)
    }

    func testALateStateHoldsOnlyTheStateReadsInsideItsWindow() throws {
        let start = Date(timeIntervalSince1970: 1_000)
        let state = request("api/v1/state")
        XCTAssertNil(fixtures.lateState)
        XCTAssertEqual(fixtures.hold(state, now: start.addingTimeInterval(40), since: start), 0, "no late file, no hold")

        try Data(#"{"after": 30, "for": 60}"#.utf8)
            .write(to: root.appendingPathComponent("fixtures/api/v1/state.late.json"))
        XCTAssertEqual(fixtures.lateState, APIFixtures.LateState(after: 30, for: 60))
        XCTAssertEqual(fixtures.hold(state, now: start.addingTimeInterval(29), since: start), 0, "before the window")
        XCTAssertEqual(fixtures.hold(state, now: start.addingTimeInterval(30), since: start), 60)
        XCTAssertEqual(fixtures.hold(state, now: start.addingTimeInterval(75), since: start), 15, "held until the window ends")
        XCTAssertEqual(fixtures.hold(state, now: start.addingTimeInterval(90), since: start), 0, "it answers again")
        // The health read and every other read answer at once, and a move is never held.
        let inside = start.addingTimeInterval(40)
        XCTAssertEqual(fixtures.hold(request("api/v1/health"), now: inside, since: start), 0)
        XCTAssertEqual(fixtures.hold(request("api/v1/tickets"), now: inside, since: start), 0)
        XCTAssertEqual(fixtures.hold(request("api/v1/state", method: "POST"), now: inside, since: start), 0)
        // Held or not, the answer is the state file's.
        XCTAssertEqual(fixtures.answer(state).1.statusCode, 200)
    }

    func testTheTransportAnswersAReadOutsideALateWindowAtOnce() async throws {
        let (data, _) = try await fixtures.transport(request("api/v1/state"))
        XCTAssertEqual(String(decoding: data, as: UTF8.self), #"{"counts":{"running":2}}"#)
    }

    func testTheSymphonyLateFixtureIsTheTicketPageWithALateState() throws {
        let fixtures = Self.shippedRunning.deletingLastPathComponent()
        let late = APIFixtures(
            directory: fixtures.appendingPathComponent("symphony-late"), requestLog: root.appendingPathComponent("late.jsonl")
        )
        XCTAssertEqual(late.lateState, APIFixtures.LateState(after: 60, for: 60))
        let page = APIFixtures(
            directory: fixtures.appendingPathComponent("ticket-page"), requestLog: root.appendingPathComponent("page.jsonl")
        )
        XCTAssertNil(page.lateState)
        for path in ["api/v1/state", "api/v1/tickets", "api/v1/TP-1244"] {
            XCTAssertEqual(late.answer(request(path)).0, page.answer(request(path)).0, path)
        }
    }

    func testAViewsReadNeitherTheFixtureNorTheBaseHoldsIsAFixtureFaultNamingTheReadAndTheFixture() throws {
        let (data, response) = fixtures.answer(request("api/v1/inbox"))
        XCTAssertEqual(response.statusCode, 500)
        let message = try XCTUnwrap(((JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? [String: Any])?["message"] as? String)
        XCTAssertTrue(message.contains("/api/v1/inbox"), message)
        XCTAssertTrue(message.contains("fixtures"), message)
        let line = try XCTUnwrap(String(contentsOf: fixtures.readLog, encoding: .utf8).split(separator: "\n").last)
        let entry = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        XCTAssertEqual(entry["status"] as? Int, 500)
        XCTAssertEqual(entry["fault"] as? String, message)
    }

    func testAPagesOwnReadOfOneTicketAndTheReadsThatAreNoViewsStill404() {
        for path in [
            "api/v1/SHOP-999", "api/v1/repos/web-shop/tickets/SHOP-999/events", "api/v1/repos/web-shop/workflow", "api/v1/pull_requests/web-shop/9",
            "api/v1/issues/SHOP-999/transcript", "api/v1/artifacts/abc", "api/v1/drain", "api/v1/health", "api/v1/stream", "elsewhere",
        ] {
            let (data, response) = fixtures.answer(request(path))
            XCTAssertEqual(response.statusCode, 404, path)
            XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("not_found"), path)
        }
    }

    func testANestedViewsReadNeitherHoldsIsAFixtureFaultToo() throws {
        let (data, response) = fixtures.answer(request(AuditVerification.path))
        XCTAssertEqual(response.statusCode, 500)
        let message = ((try JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? [String: Any])?["message"] as? String
        XCTAssertTrue(message?.contains("/api/v1/audit/verify") == true, message ?? "no message")
        try writeBase(["api/v1/audit/verify.json": #"{"days":[]}"#])
        XCTAssertEqual(fixtures.answer(request(AuditVerification.path)).1.statusCode, 200)
    }

    func testTheBaseTheAppCarriesAnswersWhenNoBaseIsShippedWithTheFixture() throws {
        let carried = try writeBase(["api/v1/inbox.json": #"{"items":["carried"]}"#], at: root.appendingPathComponent("bundle/QAFixturesBase"))
        let app = APIFixtures(directory: fixtures.directory, requestLog: fixtures.requestLog, bundledBase: carried)
        XCTAssertEqual(String(decoding: app.answer(request("api/v1/inbox")).0, as: UTF8.self), #"{"items":["carried"]}"#)
        XCTAssertNil(app.base?.base, "the carried base has no base of its own")
        // A base shipped with the fixture, or beside it, answers before the one the app carries.
        try writeBase(["api/v1/inbox.json": #"{"items":["beside"]}"#])
        XCTAssertEqual(String(decoding: app.answer(request("api/v1/inbox")).0, as: UTF8.self), #"{"items":["beside"]}"#)
        // The app's own bundle is where the carried base is looked for by default.
        XCTAssertEqual(APIFixtures.bundledBaseDirectory?.lastPathComponent, APIFixtures.bundledBaseName)
    }

    /// A shared base beside the fixtures, with `files` by path under it.
    @discardableResult
    private func writeBase(_ files: [String: String], at base: URL? = nil) throws -> URL {
        let base = base ?? root.appendingPathComponent(APIFixtures.baseDirectoryName, isDirectory: true)
        for (path, contents) in files {
            let url = base.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(contents.utf8).write(to: url)
        }
        return base
    }

    func testAGetTheFixtureLacksIsAnsweredFromTheSharedBase() throws {
        try writeBase(["api/v1/inbox.json": #"{"items":[]}"#])
        let (data, response) = fixtures.answer(request("api/v1/inbox"))
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), #"{"items":[]}"#)
        // The copy the QA driver ships holds the base inside it, and that one answers first.
        try writeBase(["api/v1/inbox.json": #"{"items":["copy"]}"#], at: fixtures.directory.appendingPathComponent(APIFixtures.baseDirectoryName))
        XCTAssertEqual(String(decoding: fixtures.answer(request("api/v1/inbox")).0, as: UTF8.self), #"{"items":["copy"]}"#)
    }

    func testTheFixturesOwnFilesWinOverTheBase() throws {
        try writeBase(["api/v1/state.json": #"{"base":true}"#, "api/v1/events.json": #"{"base":true}"#])
        try Data(#"{"page":1}"#.utf8).write(to: root.appendingPathComponent("fixtures/api/v1/events.limit=1.json"))
        XCTAssertEqual(String(decoding: fixtures.answer(request("api/v1/state")).0, as: UTF8.self), #"{"counts":{"running":2}}"#)
        var filtered = URLComponents(url: APIFixtures.baseURL.appendingPathComponent("api/v1/events"), resolvingAgainstBaseURL: false)!
        filtered.query = "limit=1"
        XCTAssertEqual(String(decoding: fixtures.answer(URLRequest(url: filtered.url!)).0, as: UTF8.self), #"{"page":1}"#)
        XCTAssertEqual(String(decoding: fixtures.answer(request("api/v1/events")).0, as: UTF8.self), #"{"base":true}"#)
    }

    // SY-3 c2: a directory tells its story from its clock: each time it serves is as far from the launch as it was
    // from the story's `now`, its fraction kept; the base reads its own clock, and a directory without one serves its
    // times as written.
    func testTimesAreServedRelativeToTheLaunchFromEachDirectorysClock() throws {
        let api = root.appendingPathComponent("fixtures/api/v1")
        try Data(#"{"now":"2026-10-30T09:08:00Z"}"#.utf8).write(to: fixtures.directory.appendingPathComponent(APIFixtures.clockFileName))
        try Data(#"{"started_at":"2026-10-30T09:00:00Z","at":"2026-10-30T09:06:03.000000Z","day":"2026-10-30","n":1}"#.utf8)
            .write(to: api.appendingPathComponent("SHOP-410.json"))
        try writeBase([
            APIFixtures.clockFileName: #"{"now":"2026-11-01T12:00:00Z"}"#,
            "api/v1/inbox.json": #"{"since":"2026-11-01T11:00:00Z"}"#,
        ])
        let launch = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-02T15:30:00Z"))
        func get(_ path: String) -> String { String(decoding: fixtures.answer(request(path), launch: launch).0, as: UTF8.self) }

        XCTAssertEqual(get("api/v1/SHOP-410"), #"{"started_at":"2026-12-02T15:22:00Z","at":"2026-12-02T15:28:03.000000Z","day":"2026-10-30","n":1}"#)
        XCTAssertEqual(get("api/v1/inbox"), #"{"since":"2026-12-02T14:30:00Z"}"#)
        // A POST's answer from the directory is told from the same clock.
        try Data(#"{"event":{"at":"2026-10-30T09:08:00Z"}}"#.utf8).write(to: api.appendingPathComponent("note.json"))
        XCTAssertEqual(String(decoding: fixtures.answer(request("api/v1/note", method: "POST"), launch: launch).0, as: UTF8.self), #"{"event":{"at":"2026-12-02T15:30:00Z"}}"#)

        try FileManager.default.removeItem(at: fixtures.directory.appendingPathComponent(APIFixtures.clockFileName))
        XCTAssertNil(fixtures.storyNow)
        XCTAssertEqual(get("api/v1/SHOP-410"), #"{"started_at":"2026-10-30T09:00:00Z","at":"2026-10-30T09:06:03.000000Z","day":"2026-10-30","n":1}"#)
    }

    // SY-3 c3: the state read names the running app's build, never the one a fixture captured; without one it names none.
    func testTheStateCarriesTheRunningAppsOwnBuild() throws {
        let api = root.appendingPathComponent("fixtures/api/v1")
        try Data(#"{"build":{"sha":"9f54098","version":"0.0.1.412"},"counts":{"running":2}}"#.utf8).write(to: api.appendingPathComponent("state.json"))
        let app = APIFixtures(
            directory: fixtures.directory, requestLog: fixtures.requestLog, bundledBase: nil,
            appBuild: DiagnosticsPayload.Build(version: "0.0.1.900", sha: nil)
        )
        let served = app.answer(request("api/v1/state")).0
        XCTAssertEqual(try XCTUnwrap(DiagnosticsPayload.decode(served)).build, DiagnosticsPayload.Build(version: "0.0.1.900", sha: nil))
        let counts = (try JSONSerialization.jsonObject(with: served) as? [String: Any])?["counts"] as? [String: Int]
        XCTAssertEqual(counts?["running"], 2)
        // Another read keeps what it says.
        try Data(#"{"build":{"version":"0.0.1.412"}}"#.utf8).write(to: api.appendingPathComponent("inbox.json"))
        XCTAssertEqual(String(decoding: app.answer(request("api/v1/inbox")).0, as: UTF8.self), #"{"build":{"version":"0.0.1.412"}}"#)
        // An app that names no build serves none, rather than the captured one.
        XCTAssertNil(try XCTUnwrap(DiagnosticsPayload.decode(fixtures.answer(request("api/v1/state")).0)).build)
    }

    // SY-3 c4: a per-ticket read the fixture has no file for, the decisions read included, is answered from the base's
    // default for any ticket; the fixture's own file wins, and a page's own read of a ticket stays a 404.
    @MainActor
    func testAPerTicketReadTheFixtureLacksIsAnsweredFromTheBasesDefault() throws {
        try writeBase([
            "api/v1/tickets/\(APIFixtures.perTicketSegment)/decisions.json": #"{"decisions":[]}"#,
            "api/v1/tickets/\(APIFixtures.perTicketSegment)/labels.json": #"{"labels":[]}"#,
        ])
        let (data, response) = fixtures.answer(request(TicketDecisionsEditor.path("SHOP-410")))
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), #"{"decisions":[]}"#)
        XCTAssertEqual(String(decoding: fixtures.answer(request(TicketLabelsEditor.path("TP-9"))).0, as: UTF8.self), #"{"labels":[]}"#)

        let own = root.appendingPathComponent("fixtures/api/v1/tickets/SHOP-410")
        try FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)
        try Data(#"{"decisions":[{"id":"D1"}]}"#.utf8).write(to: own.appendingPathComponent("decisions.json"))
        XCTAssertEqual(String(decoding: fixtures.answer(request(TicketDecisionsEditor.path("SHOP-410"))).0, as: UTF8.self), #"{"decisions":[{"id":"D1"}]}"#)

        XCTAssertEqual(fixtures.answer(request(TicketPage.issuePath("SHOP-999"))).1.statusCode, 404)
        XCTAssertEqual(fixtures.answer(request(TicketPriorityEditor.path("SHOP-999"))).1.statusCode, 404)
        XCTAssertNil(fixtures.perTicketDefault(path: "/api/v1/state", query: nil, launch: Date()))
    }

    func testTheBaseItselfHasNoBase() throws {
        let base = try writeBase(["api/v1/inbox.json": "{}"])
        XCTAssertNotNil(fixtures.base)
        XCTAssertNil(APIFixtures(directory: base, requestLog: fixtures.requestLog).base)
    }

    func testTheBasesTicketsListHoldsTheTicketsTheFixtureHas() throws {
        let columns = #"[{"name":"identifier","type":"identifier"},{"name":"title","type":"string"},{"name":"repo","type":"string"},{"name":"phase","type":"string"}]"#
        try writeBase(["api/v1/tickets.json": #"{"columns":\#(columns),"count":0,"tickets":[]}"#])
        let directory = root.appendingPathComponent("fixtures/api/v1")
        try Data(#"{"counts":{},"running":[{"identifier":"SHOP-410","title":"Keep the run header visible","state":"QA"}]}"#.utf8)
            .write(to: directory.appendingPathComponent("state.json"))
        try Data(#"{"issue_id":"i-410","issue_identifier":"SHOP-410","repo_key":"web-shop","running":{"state":"In Progress"}}"#.utf8)
            .write(to: directory.appendingPathComponent("SHOP-410.json"))
        try Data(#"{"issue_identifier":"SHOP-411","ticket":{"title":"Own title","phase":"Todo"}}"#.utf8)
            .write(to: directory.appendingPathComponent("SHOP-411.json"))
        // An after-move file, a ticket file that isn't JSON and a read that is no ticket's add no row.
        try Data("{}".utf8).write(to: directory.appendingPathComponent("SHOP-410.after-decide.json"))
        try Data("not json".utf8).write(to: directory.appendingPathComponent("SHOP-412.json"))

        let (data, response) = fixtures.answer(request(TicketsPayload.path))
        XCTAssertEqual(response.statusCode, 200)
        let payload = try XCTUnwrap(TicketsPayload.decode(data))
        XCTAssertEqual(payload.rows.map(\.identifier), ["SHOP-410", "SHOP-411"])
        XCTAssertEqual(payload.count, 2)
        XCTAssertEqual(payload.rows.first?.issueID, "i-410")
        XCTAssertEqual(payload.rows.first?.values["title"], .text("Keep the run header visible"))
        XCTAssertEqual(payload.rows.first?.values["repo"], .text("web-shop"))
        XCTAssertEqual(payload.rows.first?.values["phase"], .text("In Progress"))
        XCTAssertEqual(payload.rows.last?.values["title"], .text("Own title"))
        XCTAssertEqual(payload.rows.last?.values["phase"], .text("Todo"))
        // A ticket the state doesn't track has no situation to read.
        XCTAssertNil(payload.rows.last?.situationKind)
        XCTAssertNil(payload.rows.last?.time("situation_since"))

        // A fixture that states its own Tickets list keeps it.
        try Data(#"{"columns":[],"tickets":[{"identifier":"OWN-1"}]}"#.utf8).write(to: directory.appendingPathComponent("tickets.json"))
        XCTAssertEqual(TicketsPayload.decode(fixtures.answer(request(TicketsPayload.path)).0)?.rows.map(\.identifier), ["OWN-1"])
    }

    func testABaseTicketsRowForAFixturesTicketSaysWhatTheStateSaysOfIt() throws {
        let columns = #"[{"name":"identifier","type":"identifier"},{"name":"situation","type":"situation"},"#
            + #"{"name":"situation_since","type":"time"},{"name":"url","type":"string"}]"#
        try writeBase(["api/v1/tickets.json": #"{"columns":\#(columns),"count":0,"tickets":[]}"#])
        let directory = root.appendingPathComponent("fixtures/api/v1")
        let state = #"{"generated_at":"2026-10-18T11:20:00Z","counts":{"running":0},"watching":[{"issue_id":"i-410","issue_identifier":"SHOP-410","#
            + #""state":"QA","title":"Keep the run header visible","seconds_since_last_run":540,"#
            + #""url":"https://linear.app/acme/issue/SHOP-410"}]}"#
        try Data(state.utf8).write(to: directory.appendingPathComponent("state.json"))
        try Data(#"{"issue_id":"i-410","issue_identifier":"SHOP-410","repo_key":"web-shop"}"#.utf8)
            .write(to: directory.appendingPathComponent("SHOP-410.json"))

        let payload = try XCTUnwrap(TicketsPayload.decode(fixtures.answer(request(TicketsPayload.path)).0))
        let row = try XCTUnwrap(payload.rows.first)
        let overview = try XCTUnwrap(OverviewState.decode(Data(state.utf8)))
        let tracked = try XCTUnwrap(TicketList(state: overview, now: Date()).row("SHOP-410"))
        XCTAssertEqual(row.situationKind, tracked.line.kind)
        XCTAssertNotEqual(row.situationKind, .unknown)
        XCTAssertEqual(row.time("situation_since"), ISO8601DateFormatter().date(from: "2026-10-18T11:11:00Z"))
        XCTAssertEqual(row.url, URL(string: "https://linear.app/acme/issue/SHOP-410"))
    }

    func testABaseTicketsAnswerThatIsNoObjectIsServedAsItIs() throws {
        try writeBase(["api/v1/tickets.json": "[]"])
        XCTAssertEqual(String(decoding: fixtures.answer(request(TicketsPayload.path)).0, as: UTF8.self), "[]")
    }

    @MainActor
    func testAViewsReadThroughTheFixturesNeverReadsAsASymphonyThatPredatesIt() async throws {
        let client = LiveAPIClient(fetch: LiveAPIClient.fetch(base: { APIFixtures.baseURL }, transport: fixtures.transport))
        guard case .failed = await client.get("api/v1/inbox") else { return XCTFail("a read the fixtures lack must be a failure") }
        try writeBase(["api/v1/inbox.json": #"{"items":[]}"#])
        let answered = await client.get("api/v1/inbox")
        XCTAssertEqual(answered, .loaded(Data(#"{"items":[]}"#.utf8)))
    }

    @MainActor
    func testALiveSymphonys404StillReadsAsASymphonyThatPredatesTheRead() async {
        let live: ControlAPI.Transport = { request in
            (Data(#"{"error":{"code":"not_found"}}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!)
        }
        let transport = APIFixtures.logging(live, requestLog: root.appendingPathComponent("qa/api-requests.jsonl"))
        let client = LiveAPIClient(fetch: LiveAPIClient.fetch(base: { URL(string: "http://127.0.0.1:4000")! }, transport: transport))
        let answered = await client.get("api/v1/inbox")
        XCTAssertEqual(answered, .unsupported)
    }

    func testGetAnswersAScreenshotsBytesWithItsImageType() throws {
        let artifacts = root.appendingPathComponent("fixtures/api/v1/artifacts", isDirectory: true)
        try FileManager.default.createDirectory(at: artifacts, withIntermediateDirectories: true)
        let png = try TicketEventsTests.png()
        try png.write(to: artifacts.appendingPathComponent("a1.png"))
        try Data([0xFF, 0xD8, 0xFF]).write(to: artifacts.appendingPathComponent("b2.jpg"))
        try Data(#"{"error":{"code":"artifact_expired"}}"#.utf8).write(to: artifacts.appendingPathComponent("c3.410.json"))
        try Data("1 test, 1 failure\n".utf8).write(to: artifacts.appendingPathComponent("f6.txt"))
        // A `.json` answers first, as for any other path.
        try Data(#"{"id":"d4"}"#.utf8).write(to: artifacts.appendingPathComponent("d4.json"))
        try png.write(to: artifacts.appendingPathComponent("d4.png"))

        let image = fixtures.answer(request("api/v1/artifacts/a1"))
        XCTAssertEqual(image.1.statusCode, 200)
        XCTAssertEqual(image.1.value(forHTTPHeaderField: "Content-Type"), "image/png")
        XCTAssertEqual(image.0, png)
        let jpeg = fixtures.answer(request("api/v1/artifacts/b2"))
        XCTAssertEqual(jpeg.1.statusCode, 200)
        XCTAssertEqual(jpeg.1.value(forHTTPHeaderField: "Content-Type"), "image/jpeg")
        let gone = fixtures.answer(request("api/v1/artifacts/c3"))
        XCTAssertEqual(gone.1.statusCode, 410)
        XCTAssertEqual(String(decoding: gone.0, as: UTF8.self), #"{"error":{"code":"artifact_expired"}}"#)
        XCTAssertEqual(fixtures.answer(request("api/v1/artifacts/d4")).1.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(fixtures.answer(request("api/v1/artifacts/e5")).1.statusCode, 404)
        let output = fixtures.answer(request("api/v1/artifacts/f6"))
        XCTAssertEqual(output.1.statusCode, 200)
        XCTAssertEqual(output.1.value(forHTTPHeaderField: "Content-Type"), "text/plain; charset=utf-8")
        XCTAssertEqual(String(decoding: output.0, as: UTF8.self), "1 test, 1 failure\n")
    }

    func testPostAnswersARefusalWith409WhenOnlyItsFileIsThere() throws {
        let control = root.appendingPathComponent("fixtures/api/v1/control", isDirectory: true)
        try FileManager.default.createDirectory(at: control, withIntermediateDirectories: true)
        let refusal = #"{"error":{"code":"move_not_allowed","message":"SHOP-1 can't block itself."}}"#
        try Data(refusal.utf8).write(to: control.appendingPathComponent("blocker.409.json"))

        let refused = fixtures.answer(request("api/v1/control/blocker", method: "POST", body: ["blocker": "SHOP-1"]))
        XCTAssertEqual(refused.1.statusCode, 409)
        XCTAssertEqual(String(decoding: refused.0, as: UTF8.self), refusal)
        XCTAssertEqual(fixtures.postCount("/api/v1/control/blocker"), 1)

        // A `.json` answer comes first.
        try Data(#"{"ok":true}"#.utf8).write(to: control.appendingPathComponent("blocker.json"))
        XCTAssertEqual(fixtures.answer(request("api/v1/control/blocker", method: "POST")).1.statusCode, 200)
    }

    /// A GET answers `<path>.after-<move>.json` once Symphony took a POST to that move, and its own file before; a
    /// refused POST changes nothing (TP-1450: a Question answered from the ticket page).
    func testAGetAnswersItsAfterFileOnceTheMoveItNamesWasTaken() throws {
        let directory = root.appendingPathComponent("fixtures/api/v1", isDirectory: true)
        let control = directory.appendingPathComponent("control", isDirectory: true)
        try FileManager.default.createDirectory(at: control, withIntermediateDirectories: true)
        try Data(#"{"counts":{"running":0}}"#.utf8).write(to: directory.appendingPathComponent("state.after-decide.json"))
        try Data(#"{"error":{"code":"move_not_allowed","message":"No."}}"#.utf8).write(to: control.appendingPathComponent("blocker.409.json"))
        func state() -> String { String(decoding: fixtures.answer(request("api/v1/state")).0, as: UTF8.self) }

        XCTAssertEqual(state(), #"{"counts":{"running":2}}"#)
        // Another move, and a refused one, leave it as it was.
        _ = fixtures.answer(request("api/v1/control/note", method: "POST"))
        _ = fixtures.answer(request("api/v1/control/blocker", method: "POST"))
        XCTAssertEqual(fixtures.postedMoves(), ["note"])
        XCTAssertEqual(state(), #"{"counts":{"running":2}}"#)

        XCTAssertEqual(fixtures.answer(request("api/v1/control/decide", method: "POST")).1.statusCode, 200)
        XCTAssertEqual(fixtures.postedMoves(), ["note", "decide"])
        XCTAssertEqual(state(), #"{"counts":{"running":0}}"#)
    }

    /// The same move made again reads `<path>.after-<move>.<n>.json` after the `n`th time, and a DELETE is a move logged
    /// with its method, its last path component naming it (TP-1457: a view saved, renamed, deleted).
    func testAMoveMadeAgainReadsItsNumberedAfterFileAndADeleteIsAMove() throws {
        let directory = root.appendingPathComponent("fixtures/api/v1", isDirectory: true)
        try Data(#"{"views":[1]}"#.utf8).write(to: directory.appendingPathComponent("views.after-view.1.json"))
        try Data(#"{"views":[2]}"#.utf8).write(to: directory.appendingPathComponent("views.after-view.json"))
        try Data(#"{"views":[]}"#.utf8).write(to: directory.appendingPathComponent("views.after-view-a1.json"))
        func views() -> String { String(decoding: fixtures.answer(request("api/v1/views")).0, as: UTF8.self) }

        // Before the move the fixture states no views and there is no base: a fixture fault.
        XCTAssertEqual(fixtures.answer(request("api/v1/views")).1.statusCode, 500)
        _ = fixtures.answer(request("api/v1/control/view", method: "POST"))
        XCTAssertEqual(views(), #"{"views":[1]}"#)
        // No `.2` file: the plain after file.
        _ = fixtures.answer(request("api/v1/control/view", method: "POST"))
        XCTAssertEqual(views(), #"{"views":[2]}"#)

        let (data, response) = fixtures.answer(request("api/v1/control/view/view-a1", method: "DELETE"))
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), #"{"ok":true}"#)
        XCTAssertEqual(fixtures.postedMoves(), ["view", "view", "view-a1"])
        XCTAssertEqual(views(), #"{"views":[]}"#)
        let log = try String(contentsOf: fixtures.requestLog, encoding: .utf8).split(separator: "\n")
        let entry = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(log[2].utf8)) as? [String: Any])
        XCTAssertEqual(entry["method"] as? String, "DELETE")
        XCTAssertEqual(entry["path"] as? String, "/api/v1/control/view/view-a1")
    }

    func testTheLiveChannelWithoutAFixtureIsUnavailable() async throws {
        // No `api/v1/stream.json`: a 404, so the window reads the ticket's feed after each state poll.
        let connect = EventStream.buffered(fixtures.transport)
        let response = try await connect(request(EventStream.path))
        XCTAssertEqual(response.statusCode, 404)
    }

    func testPathsCantLeaveTheDirectory() {
        XCTAssertNil(fixtures.file(forPath: "/api/../../secrets"))
        XCTAssertNil(fixtures.file(forPath: "/"))
        XCTAssertEqual(fixtures.answer(request("api/../../secrets")).1.statusCode, 404)
    }

    func testPostIsLoggedAndAnswered200() throws {
        let date = Date(timeIntervalSince1970: 1_791_000_000)
        let first = fixtures.answer(request("api/v1/control/pause", method: "POST", body: ["reason": "test"]), now: date)
        _ = fixtures.answer(request("api/v1/control/resume", method: "POST"), now: date)

        XCTAssertEqual(first.1.statusCode, 200)
        let lines = try String(contentsOf: fixtures.requestLog, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.count, 2)
        let entry = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: Any])
        XCTAssertEqual(entry["method"] as? String, "POST")
        XCTAssertEqual(entry["path"] as? String, "/api/v1/control/pause")
        XCTAssertEqual(entry["body"] as? [String: String], ["reason": "test"])
        XCTAssertEqual(entry["at"] as? String, "2026-10-03T04:00:00Z")
    }

    func testGetsAreLoggedToTheReadLogWithTheirTimePathQueryAndStatus() throws {
        let date = Date(timeIntervalSince1970: 1_791_000_000)
        _ = fixtures.answer(request("api/v1/state"), now: date)
        var health = request("api/v1/health")
        health.url = URL(string: "\(APIFixtures.baseURL.absoluteString)/api/v1/health?verbose=1")
        _ = fixtures.answer(health, now: date)
        _ = fixtures.answer(request("api/v1/control/pause", method: "POST"), now: date)

        XCTAssertEqual(fixtures.readLog, root.appendingPathComponent("qa/api-reads.jsonl"))
        let reads = try String(contentsOf: fixtures.readLog, encoding: .utf8).split(separator: "\n")
            .map { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]) }
        XCTAssertEqual(reads.count, 2)
        XCTAssertEqual(reads[0]["method"] as? String, "GET")
        XCTAssertEqual(reads[0]["path"] as? String, "/api/v1/state")
        XCTAssertEqual(reads[0]["status"] as? Int, 200)
        XCTAssertEqual(reads[0]["at"] as? String, "2026-10-03T04:00:00Z")
        XCTAssertNil(reads[0]["query"])
        XCTAssertEqual(reads[1]["path"] as? String, "/api/v1/health")
        XCTAssertEqual(reads[1]["query"] as? String, "verbose=1")
        XCTAssertEqual(reads[1]["status"] as? Int, 404)
        // The moves' log keeps only the move, so the after-fixtures and the sequences count moves alone.
        let moves = try String(contentsOf: fixtures.requestLog, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(moves.count, 1)
        XCTAssertEqual(fixtures.postedMoves(), ["pause"])
    }

    func testTheLiveTransportLogsAsTheFixturesDo() async throws {
        let date = Date(timeIntervalSince1970: 1_791_000_000)
        let log = root.appendingPathComponent("live/api-requests.jsonl")
        let network: ControlAPI.Transport = { request in
            if request.url?.path == "/api/v1/health" { throw URLError(.timedOut) }
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (Data("{}".utf8), response)
        }
        let transport = APIFixtures.logging(network, requestLog: log, now: { date })

        _ = try await transport(request("api/v1/state"))
        do {
            _ = try await transport(request("api/v1/health"))
            XCTFail("the read should fail")
        } catch {}
        let (_, answer) = try await transport(request("api/v1/control/pause", method: "POST", body: ["reason": "test"]))
        XCTAssertEqual((answer as? HTTPURLResponse)?.statusCode, 200)

        let reads = try String(contentsOf: APIFixtures.readLog(beside: log), encoding: .utf8).split(separator: "\n")
            .map { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]) }
        XCTAssertEqual(reads.map { $0["path"] as? String }, ["/api/v1/state", "/api/v1/health"])
        XCTAssertEqual(reads[0]["status"] as? Int, 200)
        // A read that got no answer has no status.
        XCTAssertNil(reads[1]["status"])
        let moves = try String(contentsOf: log, encoding: .utf8).split(separator: "\n")
            .map { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]) }
        XCTAssertEqual(moves.count, 1)
        XCTAssertEqual(moves[0]["path"] as? String, "/api/v1/control/pause")
        XCTAssertEqual(moves[0]["body"] as? [String: String], ["reason": "test"])
        XCTAssertEqual(moves[0]["at"] as? String, "2026-10-03T04:00:00Z")
    }

    func testControlActionsGoToTheFixtures() async throws {
        let result = await ControlAPI.send(
            .pause,
            stateRoot: root,
            fallback: APIFixtures.baseURL,
            token: APIFixtures.token,
            transport: fixtures.transport
        )
        XCTAssertEqual(result, .done)
        XCTAssertTrue(try String(contentsOf: fixtures.requestLog, encoding: .utf8).contains("/api/v1/control/pause"))
    }

    func testShippedRunningFixturesServeStateAndRepos() async {
        let shipped = APIFixtures(directory: Self.shippedRunning, requestLog: root.appendingPathComponent("log.jsonl"))
        let base = APIFixtures.baseURL
        let state = shipped.answer(URLRequest(url: SymphonyState.stateURL(base: base)))
        XCTAssertEqual(state.1.statusCode, 200)
        guard case .state = SymphonyState.poll(data: state.0, statusCode: 200) else {
            return XCTFail("the shipped state fixture doesn't read as a state")
        }
        let repos = await ReposAPI.fetch(stateRoot: root, fallback: base, transport: shipped.transport)
        guard case .repos = repos else { return XCTFail("the shipped repos fixture doesn't read as repos: \(repos)") }
    }

    func testTheInboxFixturesServeTheirInboxStateAndRepos() async {
        for name in ["inbox", "inbox-empty", "inbox-decision", "inbox-paused", "inbox-lane-yielded"] {
            let directory = Self.shippedRunning.deletingLastPathComponent().appendingPathComponent(name, isDirectory: true)
            let shipped = APIFixtures(directory: directory, requestLog: root.appendingPathComponent("api-requests.jsonl"))
            let inbox = shipped.answer(request(InboxPayload.path))
            XCTAssertEqual(inbox.1.statusCode, 200, name)
            XCTAssertNotNil(InboxPayload.decode(inbox.0), name)
            XCTAssertNotNil(OverviewState.decode(shipped.answer(request("api/v1/state")).0), name)
            let repos = await ReposAPI.fetch(stateRoot: root, fallback: APIFixtures.baseURL, transport: shipped.transport)
            guard case .repos = repos else { return XCTFail("\(name)'s repos fixture doesn't read as repos: \(repos)") }
        }
    }

    func testTheOverviewFixturesServeTheirStateAndLogTheOverviewsControls() async throws {
        for name in ["flowing", "attention", "paused", "idle"] {
            let directory = Self.shippedRunning.deletingLastPathComponent().appendingPathComponent(name, isDirectory: true)
            let shipped = APIFixtures(directory: directory, requestLog: root.appendingPathComponent("api-requests.jsonl"))
            let state = shipped.answer(URLRequest(url: SymphonyState.stateURL(base: APIFixtures.baseURL)))
            XCTAssertNotNil(OverviewState.decode(state.0), name)
            XCTAssertNotNil(DiagnosticsPayload.decode(state.0), name)
            let repos = await ReposAPI.fetch(stateRoot: root, fallback: APIFixtures.baseURL, transport: shipped.transport)
            guard case .repos = repos else { return XCTFail("\(name)'s repos fixture doesn't read as repos: \(repos)") }
        }

        // Stop Run and Resume Dispatch, as the Overview sends them.
        let shipped = APIFixtures(
            directory: Self.shippedRunning.deletingLastPathComponent().appendingPathComponent("attention", isDirectory: true),
            requestLog: root.appendingPathComponent("api-requests.jsonl")
        )
        for action in [ControlAction.stop("SHOP-305"), .resume] {
            let result = await ControlAPI.send(action, stateRoot: root, fallback: APIFixtures.baseURL, token: APIFixtures.token, transport: shipped.transport)
            XCTAssertEqual(result, .done)
        }
        let lines = try String(contentsOf: shipped.requestLog, encoding: .utf8).split(separator: "\n")
        let entries = try lines.map { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]) }
        XCTAssertEqual(entries.map { $0["path"] as? String }, ["/api/v1/control/stop", "/api/v1/control/resume"])
        XCTAssertEqual(entries[0]["body"] as? [String: String], ["issue_identifier": "SHOP-305"])
    }

    /// Every shipped fixture directory, so one added later is decoded too.
    static var shippedDirectories: [URL] {
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: shippedRunning.deletingLastPathComponent(),
            includingPropertiesForKeys: [.isDirectoryKey],
            options: .skipsHiddenFiles
        )) ?? []
        // `_base` is the shared base the fixtures fall back to, no fixture of its own.
        return entries.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true && !$0.lastPathComponent.hasPrefix("_") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    func testEveryShippedFixtureServesAStateAndReposTheAppReads() async {
        let directories = Self.shippedDirectories
        XCTAssertTrue(directories.contains { $0.lastPathComponent == "update-paused" })
        for directory in directories {
            let name = directory.lastPathComponent
            let shipped = APIFixtures(directory: directory, requestLog: root.appendingPathComponent("api-requests.jsonl"))
            let state = shipped.answer(URLRequest(url: SymphonyState.stateURL(base: APIFixtures.baseURL)))
            XCTAssertEqual(state.1.statusCode, 200, name)
            XCTAssertNotNil(OverviewState.decode(state.0), name)
            XCTAssertNotNil(DiagnosticsPayload.decode(state.0), name)
            let repos = await ReposAPI.fetch(stateRoot: root, fallback: APIFixtures.baseURL, transport: shipped.transport)
            guard case .repos = repos else { return XCTFail("\(name)'s repos fixture doesn't read as repos: \(repos)") }
        }
    }

    /// The fixture behind a walkthrough where Symphony reports the release pair's N+1 (`make -C macos release-pair`'s
    /// default build), so a launch on N hears of N+1 on its first poll and checks at once instead of on its timer.
    func testTheUpdateReportedFixtureReportsTheReleasePairsNextRelease() throws {
        let directory = Self.shippedRunning.deletingLastPathComponent().appendingPathComponent("update-reported", isDirectory: true)
        let shipped = APIFixtures(directory: directory, requestLog: root.appendingPathComponent("api-requests.jsonl"))
        let data = shipped.answer(URLRequest(url: SymphonyState.stateURL(base: APIFixtures.baseURL))).0
        guard case .state(let snapshot) = SymphonyState.poll(data: data, statusCode: 200) else {
            return XCTFail("the update-reported fixture doesn't read as a state")
        }
        XCTAssertEqual(
            snapshot.latestRelease,
            ReportedRelease(tag: "v0.0.1.90002", publishedAt: Date(timeIntervalSince1970: 1_792_137_600))
        )
    }

    /// The fixtures QA reads the status-bar menu's release build line in (TP-1307): a ticket held for an update whose
    /// build isn't published yet, queued (`update-build-queued`) or rerun after GitHub cancelled it (`update-build-rerun`).
    func testTheUpdateBuildFixturesSayWhatTheReleaseBuildIsAt() throws {
        let expected = [
            "update-build-queued": "Waiting for the v0.0.1.750 build with TP-1238's fix: queued on GitHub for 23 min",
            "update-build-rerun": "Waiting for the v0.0.1.750 build with TP-1238's fix: queued on GitHub for 4 min; "
                + "cancelled for lack of a machine, rerun 1 of 2",
        ]
        for (name, line) in expected {
            let directory = Self.shippedRunning.deletingLastPathComponent().appendingPathComponent(name, isDirectory: true)
            let shipped = APIFixtures(directory: directory, requestLog: root.appendingPathComponent("api-requests.jsonl"))
            let data = shipped.answer(URLRequest(url: SymphonyState.stateURL(base: APIFixtures.baseURL))).0
            guard case let .state(snapshot) = SymphonyState.poll(data: data, statusCode: 200) else {
                return XCTFail("the \(name) fixture doesn't read as a state")
            }
            XCTAssertEqual(snapshot.updateUnblocks, 1, name)
            XCTAssertEqual(StatusMenu.detailLines(.running(snapshot, external: false)).last, line, name)
        }
    }

    /// The fixture QA reads the newest merge's build line in with no ticket held (TP-1340): `update-build-latest` has
    /// nothing waiting for an update and the v0.0.1.785 build queued, and the menu still says what that build is at.
    func testTheLatestBuildFixtureShowsTheBuildLineWithNothingHeld() throws {
        let directory = Self.shippedRunning.deletingLastPathComponent()
            .appendingPathComponent("update-build-latest", isDirectory: true)
        let shipped = APIFixtures(directory: directory, requestLog: root.appendingPathComponent("api-requests.jsonl"))
        let data = shipped.answer(URLRequest(url: SymphonyState.stateURL(base: APIFixtures.baseURL))).0
        guard case let .state(snapshot) = SymphonyState.poll(data: data, statusCode: 200) else {
            return XCTFail("the update-build-latest fixture doesn't read as a state")
        }
        XCTAssertEqual(snapshot.updateUnblocks, 0)
        XCTAssertEqual(
            StatusMenu.detailLines(.running(snapshot, external: false)).last,
            "The v0.0.1.785 build: queued on GitHub for 12 min"
        )
    }

    /// The update fixtures QA launches with the update feed's `--fake-release 9.9.9 9999`: dispatch paused for an
    /// update to v9.9.9, with two runs finishing (`update-paused`) or none (`update-paused-idle`).
    func testTheUpdateFixturesReadAsDispatchPausedForAnUpdate() throws {
        let utc = TimeZone(identifier: "UTC")!
        for name in ["update-paused", "update-paused-idle"] {
            let directory = Self.shippedRunning.deletingLastPathComponent().appendingPathComponent(name, isDirectory: true)
            let shipped = APIFixtures(directory: directory, requestLog: root.appendingPathComponent("api-requests.jsonl"))
            let data = shipped.answer(URLRequest(url: SymphonyState.stateURL(base: APIFixtures.baseURL))).0
            let state = try XCTUnwrap(OverviewState.decode(data), name)
            XCTAssertEqual(state.snapshot.updatePauseVersion, "9.9.9", name)

            let control = DispatchControl(window: .connected, paused: true, state: state, now: Date(), timeZone: utc)
            XCTAssertEqual(control.word, "Paused · Updating to v9.9.9", name)
            XCTAssertEqual(control.accessibilityLabel, "Dispatch paused, updating to v9.9.9", name)
            XCTAssertEqual(control.pauseFacts.first, TicketList.Fact(label: "By", value: "an update to v9.9.9"), name)

            // Home says dispatch is paused, and offers no Resume while the update holds it.
            let board = HomeBoard(state: state, updating: true, now: Date(), timeZone: utc)
            XCTAssertNotNil(board.pauseSentence, name)
            XCTAssertFalse(board.showsResume, name)
        }
    }

    /// The header's lines QA reads in the update fixtures (TP-1251): one reason while idle, three while runs finish.
    func testTheUpdateFixturesGiveOneLinePerReasonOfThePause() throws {
        let utc = TimeZone(identifier: "UTC")!
        let expected = [
            "update-paused": ["Updating to v9.9.9", "Paused by you since 14:05: Deploy freeze", "Claude's 5-hour usage limit until 16:30"],
            "update-paused-idle": ["Updating to v9.9.9"],
        ]
        for (name, lines) in expected {
            let directory = Self.shippedRunning.deletingLastPathComponent().appendingPathComponent(name, isDirectory: true)
            let shipped = APIFixtures(directory: directory, requestLog: root.appendingPathComponent("api-requests.jsonl"))
            let data = shipped.answer(URLRequest(url: SymphonyState.stateURL(base: APIFixtures.baseURL))).0
            let state = try XCTUnwrap(OverviewState.decode(data), name)
            let now = Date(timeIntervalSince1970: 1_791_385_200) // 2026-10-07 15:00 UTC, the fixtures' day
            XCTAssertEqual(HomeBoard(state: state, now: now, timeZone: utc).pauseLines, lines, name)
            XCTAssertEqual(Array(StatusMenu.detailLines(.paused(state.snapshot, external: false), now: now, timeZone: utc).dropFirst()), lines, name)
        }
    }

    /// The fixture QA walks Factory › Providers with (TP-1534): Anthropic in use and available with runs on it, then
    /// paused once the Director pressed Pause, and available again after Resume; OpenRouter paused, OpenAI with no
    /// usage to read, OpenCode Go not in use.
    func testTheProvidersFixturePausesAndResumesAnthropic() async throws {
        let directory = Self.shippedRunning.deletingLastPathComponent().appendingPathComponent("providers", isDirectory: true)
        let shipped = APIFixtures(directory: directory, requestLog: root.appendingPathComponent("api-requests.jsonl"))
        func page() throws -> ProvidersPage {
            let data = shipped.answer(URLRequest(url: SymphonyState.stateURL(base: APIFixtures.baseURL))).0
            guard case let .state(snapshot) = SymphonyState.poll(data: data, statusCode: 200) else {
                XCTFail("the providers fixture doesn't read as a state")
                return ProvidersPage(providers: nil)
            }
            return ProvidersPage(providers: snapshot.providers)
        }
        let before = try page()
        XCTAssertEqual(before.sections.map(\.title), ["In use", "Not in use"])
        XCTAssertEqual(before.ordered.map(\.id), ["anthropic", "openrouter", "openai", "opencode-go"])
        let anthropic = try XCTUnwrap(before.detail("anthropic"))
        XCTAssertEqual(anthropic.state.word, "Available")
        XCTAssertEqual(anthropic.state.cause, "2 runs are working on it.")
        XCTAssertEqual(anthropic.usage.map(\.label), ["5 hours", "Week"])
        // Anthropic stops new runs at 90 % (TP-1535): "Stop new runs at" says so and each meter has its mark there.
        XCTAssertEqual(anthropic.reserve?.title, "90 %")
        XCTAssertEqual(anthropic.usage.map(\.stop), [90, 90])
        XCTAssertEqual(try XCTUnwrap(before.detail("openai")).usage, [])
        XCTAssertNil(try XCTUnwrap(before.detail("openai")).reserve)
        XCTAssertEqual(try XCTUnwrap(before.detail("openrouter")).state.word, "Paused")

        let pause = try XCTUnwrap(anthropic.action)
        let control = { (action: ControlAction) async in
            await ControlAPI.send(action, stateRoot: self.root, fallback: APIFixtures.baseURL, token: APIFixtures.token, transport: shipped.transport)
        }
        let paused = await control(pause)
        XCTAssertEqual(paused, .done)
        let after = try XCTUnwrap(try page().detail("anthropic"))
        XCTAssertEqual(after.state.word, "Paused")
        XCTAssertEqual(after.move, .resume)
        let resumed = await control(try XCTUnwrap(after.action))
        XCTAssertEqual(resumed, .done)
        XCTAssertEqual(try page().detail("anthropic")?.state.word, "Available")
    }

    /// The fixture QA walks Pause this repository with (TP-1238): `symphony` paused with the Director's reason, the
    /// others dispatching, its running ticket saying its repository is paused, and a checked setup so Setup shows its
    /// Repositories card.
    func testTheRepoPausedFixtureShowsOneRepositoryPaused() throws {
        let directory = Self.shippedRunning.deletingLastPathComponent().appendingPathComponent("repo-paused", isDirectory: true)
        let shipped = APIFixtures(directory: directory, requestLog: root.appendingPathComponent("api-requests.jsonl"))
        let data = shipped.answer(URLRequest(url: SymphonyState.stateURL(base: APIFixtures.baseURL))).0
        guard case let .state(snapshot) = SymphonyState.poll(data: data, statusCode: 200) else {
            return XCTFail("the repo-paused fixture doesn't read as a state")
        }
        XCTAssertEqual(RepoPauseControl.all(snapshot: snapshot).map(\.isPaused), [true, false, false])
        XCTAssertEqual(snapshot.repository("symphony")?.pause?.reasons, ["focusing on Symphony this week"])
        // Setup checks its setup, so its page shows, with the Repositories card.
        XCTAssertEqual(SetupPage(payload: snapshot.setup, now: Date()).mood, .healthy)

        let issue = shipped.answer(URLRequest(url: APIFixtures.baseURL.appendingPathComponent(TicketPage.issuePath("TP-237")))).0
        let page = TicketPage(identifier: "TP-237", sources: TicketPage.Sources(state: data, issue: issue))
        XCTAssertEqual(page.repositoryPausedNote, "The repository symphony is paused: Symphony doesn't dispatch its tickets.")
    }
}
