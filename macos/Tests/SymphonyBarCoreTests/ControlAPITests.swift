import XCTest
@testable import SymphonyBarCore

final class ControlAPITests: XCTestCase {
    private let base = URL(string: "http://127.0.0.1:4010")!

    private func json(_ request: URLRequest) throws -> [String: String] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: String])
    }

    /// TP-1611: force is gone from the engine, so no action the app sends calls `POST /api/v1/control/force`.
    func testNoActionCallsTheRemovedForceRoute() {
        let actions: [ControlAction] = [
            .pause, .resume, .handover, .stop("TP-1"),
            .restart("TP-1", reason: "r"), .backlog("TP-1", note: nil),
            .cancel("TP-1", note: nil), .move("TP-1", to: "Todo", note: nil), .start("TP-1", note: nil),
            .unblock("TP-1"), .undo("TP-1"), .label("TP-1", label: "expedite", title: "Expedite", on: true),
            .decision("TP-1", text: "t"),
        ]
        for action in actions {
            let path = ControlAPI.request(action, base: base, token: "secret").url?.path ?? ""
            XCTAssertFalse(path.hasSuffix("/control/force"), "\(action) calls \(path)")
        }
    }

    func testPauseRequest() throws {
        let request = ControlAPI.request(.pause, base: base, token: "secret")

        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.absoluteString, "http://127.0.0.1:4010/api/v1/control/pause")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer secret")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(try json(request), ["reason": "paused from menu bar"])
    }

    /// An update's pause names its reason's kind and the version as a field (TP-1251), with the line a Symphony that
    /// reads no kind makes the same `build` reason from.
    func testAnUpdatesPauseRequestCarriesABuildReasonAndItsVersion() throws {
        let request = ControlAPI.request(.pauseForUpdate(version: "0.0.1.700"), base: base, token: "secret")

        XCTAssertEqual(request.url?.absoluteString, "http://127.0.0.1:4010/api/v1/control/pause")
        XCTAssertEqual(try json(request), ["kind": "build", "version": "0.0.1.700", "reason": "updating to v0.0.1.700"])
    }

    func testResumeRequest() throws {
        let request = ControlAPI.request(.resume, base: base, token: "secret")

        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.absoluteString, "http://127.0.0.1:4010/api/v1/control/resume")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer secret")
        XCTAssertEqual(try json(request), [:])
    }

    /// After an update the app lifts only the `build` reason its update set, by kind and version (TP-1529): a pause
    /// someone else set while the update waited stays.
    func testAnUpdatesResumeLiftsOnlyItsBuildReason() throws {
        let action = ControlAction.resumeUpdate(version: "0.0.1.956")
        let request = ControlAPI.request(action, base: base, token: "secret")

        XCTAssertEqual(request.url?.absoluteString, "http://127.0.0.1:4010/api/v1/control/resume")
        XCTAssertEqual(try json(request), ["kind": "build", "version": "0.0.1.956"])
        XCTAssertEqual(action.failurePrefix, "Couldn't resume Symphony")
        XCTAssertNil(action.moveIdentifier)
        XCTAssertFalse(StatusMenu.isPause(action))
    }

    /// Try Now is Resume with the usage limit's condition (TP-1471).
    func testTryNowRequestNamesTheLimitsCondition() throws {
        let request = ControlAPI.request(.tryNow(condition: "usage_limit:anthropic:all"), base: base, token: "secret")

        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.absoluteString, "http://127.0.0.1:4010/api/v1/control/resume")
        XCTAssertEqual(try json(request), ["condition": "usage_limit:anthropic:all"])
        XCTAssertNil(ControlAction.tryNow(condition: "usage_limit:anthropic:all").moveIdentifier)
        XCTAssertEqual(
            ControlAPI.result(
                .tryNow(condition: "usage_limit:openai:all"),
                statusCode: 404,
                data: Data(#"{"error":{"code":"usage_limit_not_found","message":"No usage limit holds Symphony on usage_limit:openai:all"}}"#.utf8)
            ),
            .failed("Couldn't check the usage limit: No usage limit holds Symphony on usage_limit:openai:all (HTTP 404)")
        )
    }

    /// Lift Hold is Resume with a reserve hold's condition (TP-1604).
    func testLiftHoldRequestNamesTheHoldsCondition() throws {
        let action = ControlAction.liftHold(condition: "usage_limit:anthropic:all")
        let request = ControlAPI.request(action, base: base, token: "secret")

        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.absoluteString, "http://127.0.0.1:4010/api/v1/control/resume")
        XCTAssertEqual(try json(request), ["condition": "usage_limit:anthropic:all"])
        XCTAssertNil(action.moveIdentifier)
        XCTAssertEqual(action.failurePrefix, "Couldn't lift the hold")
    }

    /// A Resume that lifts nothing says why, instead of succeeding quietly (TP-1471).
    func testAResumeThatLiftsNothingSaysWhy() {
        let body = #"{"error":{"code":"nothing_to_resume","message":"Nothing to resume: no pause of yours or an update's holds Symphony."}}"#
        XCTAssertEqual(
            ControlAPI.result(.resume, statusCode: 409, data: Data(body.utf8)),
            .failed("Couldn't resume Symphony: Nothing to resume: no pause of yours or an update's holds Symphony. (HTTP 409)")
        )
    }

    func testResponses() {
        XCTAssertEqual(ControlAPI.result(.pause, statusCode: 200, data: Data("{}".utf8)), .done)
        XCTAssertEqual(
            ControlAPI.result(.pause, statusCode: 401, data: Data()),
            .failed("Couldn't pause Symphony: it rejected the control token (HTTP 401)")
        )
        XCTAssertEqual(
            ControlAPI.result(.resume, statusCode: 503, data: Data()),
            .failed("Couldn't resume Symphony: its orchestrator is unavailable (HTTP 503)")
        )
        XCTAssertEqual(
            ControlAPI.result(
                .resume,
                statusCode: 500,
                data: Data(#"{"error":{"code":"orchestrator_error","message":"Unexpected orchestrator error"}}"#.utf8)
            ),
            .failed("Couldn't resume Symphony: Unexpected orchestrator error (HTTP 500)")
        )
        XCTAssertEqual(ControlAPI.result(.pause, statusCode: 404, data: Data("<html>".utf8)), .failed("Couldn't pause Symphony: HTTP 404"))
    }

    // MARK: - send

    private var root: URL!

    override func setUpWithError() throws {
        root = uniqueTemporaryDirectory("control-api")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func response(_ statusCode: Int, for request: URLRequest) -> (Data, URLResponse) {
        (Data("{}".utf8), HTTPURLResponse(url: request.url!, statusCode: statusCode, httpVersion: nil, headerFields: nil)!)
    }

    func testSendUsesTheControlURLAndTokenFromTheStateRoot() async throws {
        try "http://127.0.0.1:4010\n".write(to: root.appendingPathComponent("control_url"), atomically: false, encoding: .utf8)
        try "0123abcd\n".write(to: root.appendingPathComponent("control_token"), atomically: false, encoding: .utf8)
        var sent: URLRequest?

        let result = await ControlAPI.send(.pause, stateRoot: root) { request in
            sent = request
            return self.response(200, for: request)
        }

        XCTAssertEqual(result, .done)
        XCTAssertEqual(sent?.url?.absoluteString, "http://127.0.0.1:4010/api/v1/control/pause")
        XCTAssertEqual(sent?.value(forHTTPHeaderField: "Authorization"), "Bearer 0123abcd")
    }

    /// During an update the app can be newer than the Symphony it talks to, which serves the message as a note.
    func testAMessageAnOlderSymphonyDoesNotServeGoesToItsNoteRoute() async throws {
        try "http://127.0.0.1:4010\n".write(to: root.appendingPathComponent("control_url"), atomically: false, encoding: .utf8)
        try "0123abcd\n".write(to: root.appendingPathComponent("control_token"), atomically: false, encoding: .utf8)
        let message = ControlAction.message(repoKey: "web-shop", identifier: "SHOP-410", text: "Keep the header.")
        var sent: [URLRequest] = []

        let result = await ControlAPI.send(message, stateRoot: root) { request in
            sent.append(request)
            return self.response(request.url?.lastPathComponent == "message" ? 404 : 200, for: request)
        }

        XCTAssertEqual(result, .done)
        XCTAssertEqual(sent.map { $0.url?.absoluteString }, [
            "http://127.0.0.1:4010/api/v1/control/message", "http://127.0.0.1:4010/api/v1/control/note",
        ])
        XCTAssertEqual(try json(sent[1]), ["repo_key": "web-shop", "issue_identifier": "SHOP-410", "text": "Keep the header."])
        XCTAssertEqual(sent[1].httpMethod, "POST")
        XCTAssertEqual(sent[1].value(forHTTPHeaderField: "Authorization"), "Bearer 0123abcd")

        // The note route's answer is the answer, once: a failure there fails the message.
        sent = []
        let missing = Data(#"{"error":{"code":"ticket_not_found","message":"No ticket SHOP-410 in web-shop"}}"#.utf8)
        let refused = await ControlAPI.send(message, stateRoot: root) { request in
            sent.append(request)
            return (missing, HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!)
        }
        XCTAssertEqual(refused, .failed("Couldn't send the message to SHOP-410: No ticket SHOP-410 in web-shop (HTTP 404)"))
        XCTAssertEqual(sent.count, 2)
        let unreachable = await ControlAPI.send(message, stateRoot: root) { request in
            if request.url?.lastPathComponent == "note" { throw URLError(.cannotConnectToHost) }
            return self.response(404, for: request)
        }
        XCTAssertEqual(unreachable, .failed("Couldn't send the message to SHOP-410: nothing answered at http://127.0.0.1:4010"))

        // No other action is sent twice.
        sent = []
        let stop = await ControlAPI.send(.stop("TP-7"), stateRoot: root) { request in
            sent.append(request)
            return self.response(404, for: request)
        }
        XCTAssertEqual(stop, .failed("Couldn't stop TP-7: HTTP 404"))
        XCTAssertEqual(sent.count, 1)
    }

    func testStopRequest() throws {
        let stop = ControlAPI.request(.stop("TP-7"), base: base, token: "secret")
        XCTAssertEqual(stop.httpMethod, "POST")
        XCTAssertEqual(stop.url?.absoluteString, "http://127.0.0.1:4010/api/v1/control/stop")
        XCTAssertEqual(stop.value(forHTTPHeaderField: "Authorization"), "Bearer secret")
        XCTAssertEqual(try json(stop), ["issue_identifier": "TP-7"])
    }

    func testStopResponses() {
        XCTAssertEqual(
            ControlAPI.result(.stop("TP-7"), statusCode: 200, data: Data(#"{"stopped":true,"issue_identifier":"TP-7"}"#.utf8)),
            .done
        )
        // Symphony answers 200 when no agent runs on the ticket, with `stopped: false`.
        XCTAssertEqual(
            ControlAPI.result(.stop("TP-7"), statusCode: 200, data: Data(#"{"stopped":false,"issue_id":"TP-7"}"#.utf8)),
            .failed("Couldn't stop TP-7: no agent runs on TP-7 anymore")
        )
        XCTAssertEqual(
            ControlAPI.result(.stop("TP-7"), statusCode: 200, data: Data("<html>".utf8)),
            .failed("Couldn't stop TP-7: no agent runs on TP-7 anymore")
        )
        XCTAssertEqual(
            ControlAPI.result(.stop("TP-7"), statusCode: 503, data: Data()),
            .failed("Couldn't stop TP-7: its orchestrator is unavailable (HTTP 503)")
        )
    }

    func testSendStopsARun() async throws {
        try "http://127.0.0.1:4010\n".write(to: root.appendingPathComponent("control_url"), atomically: false, encoding: .utf8)
        try "0123abcd\n".write(to: root.appendingPathComponent("control_token"), atomically: false, encoding: .utf8)
        var sent: URLRequest?

        let result = await ControlAPI.send(.stop("TP-7"), stateRoot: root) { request in
            sent = request
            return (
                Data(#"{"stopped":true}"#.utf8),
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            )
        }

        XCTAssertEqual(result, .done)
        XCTAssertEqual(sent?.url?.absoluteString, "http://127.0.0.1:4010/api/v1/control/stop")
        XCTAssertEqual(try json(XCTUnwrap(sent)), ["issue_identifier": "TP-7"])

        let unreachable = await ControlAPI.send(.stop("TP-7"), stateRoot: root) { _ in throw URLError(.cannotConnectToHost) }
        XCTAssertEqual(unreachable, .failed("Couldn't stop TP-7: nothing answered at http://127.0.0.1:4010"))
    }

    func testMessageRequest() throws {
        let note = ControlAPI.request(.message(repoKey: "web-shop", identifier: "SHOP-410", text: "Keep the header."), base: base, token: "secret")
        XCTAssertEqual(note.httpMethod, "POST")
        XCTAssertEqual(note.url?.absoluteString, "http://127.0.0.1:4010/api/v1/control/message")
        XCTAssertEqual(note.value(forHTTPHeaderField: "Authorization"), "Bearer secret")
        XCTAssertEqual(try json(note), ["repo_key": "web-shop", "issue_identifier": "SHOP-410", "text": "Keep the header."])
        XCTAssertNil(ControlAction.message(repoKey: "web-shop", identifier: "SHOP-410", text: "x").moveIdentifier)
    }

    /// Decide names the Question when the Inbox row carries its id (TP-1240), else the request comment, as a Symphony
    /// that predates the id takes it; never both.
    func testDecideNamesTheQuestionWhenTheRowHasOneElseTheRequestComment() throws {
        let picks = [ControlAction.DecisionPick(question: "Keep it?", answer: "Keep it open")]
        for (request, field, id) in [
            (ControlAction.AnsweredRequest(questionID: "q-892", commentID: "c-892"), "question_id", "q-892"),
            (ControlAction.AnsweredRequest(questionID: nil, commentID: "c-892"), "request_comment_id", "c-892"),
        ] {
            let answered = try XCTUnwrap(request)
            let decide = ControlAPI.request(.decide("TP-892", request: answered, picks: picks, move: "rework"), base: base, token: "secret")
            XCTAssertEqual(decide.url?.absoluteString, "http://127.0.0.1:4010/api/v1/control/decide")
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(decide.httpBody)) as? [String: Any])
            XCTAssertEqual(Set(body.keys), ["issue_identifier", field, "picks", "move"])
            XCTAssertEqual(body[field] as? String, id)
            XCTAssertEqual(body["picks"] as? [[String: String]], [["question": "Keep it?", "answer": "Keep it open"]])
        }
        XCTAssertNil(ControlAction.AnsweredRequest(questionID: nil, commentID: nil))
    }

    func testNoteResponses() {
        let note = ControlAction.message(repoKey: "web-shop", identifier: "SHOP-410", text: "Keep the header.")
        // Symphony answers the recorded event: the note was written.
        XCTAssertEqual(
            ControlAPI.result(note, statusCode: 200, data: Data(#"{"event":{"id":"ev-1","type":"note","actor":{"kind":"person","name":"the Director"}}}"#.utf8)),
            .done
        )
        // A refusal says why, in Symphony's words: the text stays in the field with it.
        XCTAssertEqual(
            ControlAPI.result(note, statusCode: 400, data: Data(#"{"error":{"code":"invalid_note","message":"A note holds at most 4,000 characters; this one has 4,001"}}"#.utf8)),
            .failed("Couldn't send the message to SHOP-410: A note holds at most 4,000 characters; this one has 4,001 (HTTP 400)")
        )
        XCTAssertEqual(
            ControlAPI.result(note, statusCode: 404, data: Data(#"{"error":{"code":"ticket_not_found","message":"No ticket SHOP-410 in web-shop"}}"#.utf8)),
            .failed("Couldn't send the message to SHOP-410: No ticket SHOP-410 in web-shop (HTTP 404)")
        )
        XCTAssertEqual(
            ControlAPI.result(note, statusCode: 401, data: Data()),
            .failed("Couldn't send the message to SHOP-410: it rejected the control token (HTTP 401)")
        )
    }

    func testRepositoryPauseRequests() throws {
        let pause = ControlAPI.request(
            .pauseRepository(key: "web-shop", reason: "  focusing on Symphony this week "), base: base, token: "secret"
        )
        XCTAssertEqual(pause.httpMethod, "POST")
        XCTAssertEqual(pause.url?.absoluteString, "http://127.0.0.1:4010/api/v1/control/repos/web-shop/pause")
        XCTAssertEqual(pause.value(forHTTPHeaderField: "Authorization"), "Bearer secret")
        XCTAssertEqual(try json(pause), ["reason": "focusing on Symphony this week"])
        // Without a reason Symphony gives the pause its own line.
        XCTAssertEqual(try json(ControlAPI.request(.pauseRepository(key: "web-shop", reason: " "), base: base, token: "secret")), [:])

        let resume = ControlAPI.request(.resumeRepository(key: "web-shop"), base: base, token: "secret")
        XCTAssertEqual(resume.url?.absoluteString, "http://127.0.0.1:4010/api/v1/control/repos/web-shop/resume")
        XCTAssertEqual(try json(resume), [:])
        XCTAssertNil(ControlAction.pauseRepository(key: "web-shop", reason: "").moveIdentifier)
        XCTAssertNil(ControlAction.resumeRepository(key: "web-shop").moveIdentifier)
    }

    func testRepositoryPauseResponses() {
        let answer = Data(#"{"repository":{"repo_key":"web-shop","paused":true,"pause":{"reasons":[]}}}"#.utf8)
        XCTAssertEqual(ControlAPI.result(.pauseRepository(key: "web-shop", reason: ""), statusCode: 200, data: answer), .done)
        XCTAssertEqual(ControlAPI.result(.resumeRepository(key: "web-shop"), statusCode: 200, data: answer), .done)
        XCTAssertEqual(
            ControlAPI.result(
                .pauseRepository(key: "gone", reason: ""), statusCode: 404,
                data: Data(#"{"error":{"code":"repository_not_found","message":"Symphony has no repository gone"}}"#.utf8)
            ),
            .failed("Couldn't pause gone: Symphony has no repository gone (HTTP 404)")
        )
        XCTAssertEqual(
            ControlAPI.result(.resumeRepository(key: "web-shop"), statusCode: 401, data: Data()),
            .failed("Couldn't resume web-shop: it rejected the control token (HTTP 401)")
        )
    }

    /// Pause and Resume of a provider (TP-1534) post to its own path, with no reason, and name it for a person when
    /// Symphony refuses.
    func testProviderPauseRequestsAndResponses() throws {
        let pause = ControlAPI.request(.pauseProvider("anthropic", name: "Anthropic"), base: base, token: "secret")
        XCTAssertEqual(pause.httpMethod, "POST")
        XCTAssertEqual(pause.url?.absoluteString, "http://127.0.0.1:4010/api/v1/control/providers/anthropic/pause")
        XCTAssertEqual(try json(pause), [:])
        let resume = ControlAPI.request(.resumeProvider("anthropic", name: "Anthropic"), base: base, token: "secret")
        XCTAssertEqual(resume.url?.absoluteString, "http://127.0.0.1:4010/api/v1/control/providers/anthropic/resume")
        XCTAssertEqual(try json(resume), [:])
        XCTAssertNil(ControlAction.pauseProvider("anthropic", name: "Anthropic").moveIdentifier)
        XCTAssertNil(ControlAction.resumeProvider("anthropic", name: "Anthropic").moveIdentifier)

        XCTAssertEqual(ControlAPI.result(.pauseProvider("anthropic", name: "Anthropic"), statusCode: 200, data: Data("{}".utf8)), .done)
        XCTAssertEqual(
            ControlAPI.result(
                .pauseProvider("gone", name: "gone"), statusCode: 404,
                data: Data(#"{"error":{"code":"provider_not_found","message":"Symphony has no provider gone"}}"#.utf8)
            ),
            .failed("Couldn't pause gone: Symphony has no provider gone (HTTP 404)")
        )
        XCTAssertEqual(
            ControlAPI.result(.resumeProvider("anthropic", name: "Anthropic"), statusCode: 401, data: Data()),
            .failed("Couldn't resume Anthropic: it rejected the control token (HTTP 401)")
        )
    }

    /// "Model endpoint" with no symphony.yml named posts the address, or an explicit null for Claude's own, to the
    /// provider's base_url path, and names what failed when Symphony refuses or is too old to know the route.
    func testProviderBaseURLRequestsAndResponses() throws {
        let set = ControlAPI.request(.providerBaseURL("anthropic", name: "Anthropic", url: "http://127.0.0.1:8099"), base: base, token: "secret")
        XCTAssertEqual(set.httpMethod, "POST")
        XCTAssertEqual(set.url?.absoluteString, "http://127.0.0.1:4010/api/v1/control/providers/anthropic/base_url")
        let setBody = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(set.httpBody)) as? [String: Any])
        XCTAssertEqual(setBody["base_url"] as? String, "http://127.0.0.1:8099")
        let none = ControlAPI.request(.providerBaseURL("anthropic", name: "Anthropic", url: nil), base: base, token: "secret")
        XCTAssertEqual(String(data: try XCTUnwrap(none.httpBody), encoding: .utf8), #"{"base_url":null}"#)
        XCTAssertNil(ControlAction.providerBaseURL("anthropic", name: "Anthropic", url: nil).moveIdentifier)

        let action = ControlAction.providerBaseURL("anthropic", name: "Anthropic", url: "http://127.0.0.1:8099")
        XCTAssertEqual(ControlAPI.result(action, statusCode: 200, data: Data(#"{"base_url":"http://127.0.0.1:8099"}"#.utf8)), .done)
        XCTAssertEqual(
            ControlAPI.result(action, statusCode: 422, data: Data(#"{"error":{"code":"invalid_request","message":"not an endpoint"}}"#.utf8)),
            .failed("Couldn't point Anthropic at http://127.0.0.1:8099: not an endpoint (HTTP 422)")
        )
        XCTAssertEqual(
            ControlAPI.result(.providerBaseURL("anthropic", name: "Anthropic", url: nil), statusCode: 404, data: Data("Not Found".utf8)),
            .failed(
                "Couldn't point Anthropic back at its own endpoint: this Symphony is older than the app and can't take an endpoint from it. Name its symphony.yml in Settings to change the endpoint there."
            )
        )
    }

    /// "Stop new runs at" with no symphony.yml named (TP-1719) posts the percent, or an explicit null for none, to the
    /// provider's reserve path, and names what failed when Symphony refuses or is too old to know the route.
    func testProviderReserveRequestsAndResponses() throws {
        let set = ControlAPI.request(.providerReserve("anthropic", name: "Anthropic", percent: 95), base: base, token: "secret")
        XCTAssertEqual(set.httpMethod, "POST")
        XCTAssertEqual(set.url?.absoluteString, "http://127.0.0.1:4010/api/v1/control/providers/anthropic/reserve")
        let setBody = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(set.httpBody)) as? [String: Any])
        XCTAssertEqual(setBody["percent"] as? Int, 95)
        let none = ControlAPI.request(.providerReserve("anthropic", name: "Anthropic", percent: nil), base: base, token: "secret")
        XCTAssertEqual(String(data: try XCTUnwrap(none.httpBody), encoding: .utf8), #"{"percent":null}"#)
        XCTAssertNil(ControlAction.providerReserve("anthropic", name: "Anthropic", percent: 95).moveIdentifier)

        let action = ControlAction.providerReserve("anthropic", name: "Anthropic", percent: 95)
        XCTAssertEqual(ControlAPI.result(action, statusCode: 200, data: Data(#"{"reserve":0.95}"#.utf8)), .done)
        XCTAssertEqual(
            ControlAPI.result(
                action, statusCode: 502,
                data: Data(#"{"error":{"code":"config_error","message":"Symphony couldn't change execution.providers.anthropic.reserve in symphony.yml"}}"#.utf8)
            ),
            .failed("Couldn't stop new runs on Anthropic at 95 %: Symphony couldn't change execution.providers.anthropic.reserve in symphony.yml (HTTP 502)")
        )
        XCTAssertEqual(
            ControlAPI.result(.providerReserve("anthropic", name: "Anthropic", percent: nil), statusCode: 404, data: Data("Not Found".utf8)),
            .failed(
                "Couldn't remove Anthropic's reserve: this Symphony is older than the app and can't take a reserve from it. Name its symphony.yml in Settings to change the reserve there."
            )
        )
    }

    func testSendFallsBackToTheDefaultURL() async throws {
        try "0123abcd".write(to: root.appendingPathComponent("control_token"), atomically: false, encoding: .utf8)
        var sent: URLRequest?

        let result = await ControlAPI.send(.resume, stateRoot: root) { request in
            sent = request
            return self.response(401, for: request)
        }

        XCTAssertEqual(sent?.url?.absoluteString, "http://127.0.0.1:4000/api/v1/control/resume")
        XCTAssertEqual(result, .failed("Couldn't resume Symphony: it rejected the control token (HTTP 401)"))
    }

    func testSendNeedsAControlToken() async {
        var called = false

        let result = await ControlAPI.send(.pause, stateRoot: root) { request in
            called = true
            return self.response(200, for: request)
        }

        XCTAssertFalse(called)
        guard case let .failed(message) = result else { return XCTFail("expected a failure, got \(result)") }
        XCTAssertTrue(message.hasPrefix("Couldn't pause Symphony: no control token in "), message)
        XCTAssertTrue(message.hasSuffix("/control_token"), message)
    }

    func testSendWithoutAFallbackNeedsTheControlURLFile() async throws {
        // QA mode: the token alone must not send the request to the default port.
        try "0123abcd".write(to: root.appendingPathComponent("control_token"), atomically: false, encoding: .utf8)
        var called = false

        let result = await ControlAPI.send(.pause, stateRoot: root, fallback: nil) { request in
            called = true
            return self.response(200, for: request)
        }

        XCTAssertFalse(called)
        guard case let .failed(message) = result else { return XCTFail("expected a failure, got \(result)") }
        XCTAssertTrue(message.hasPrefix("Couldn't pause Symphony: no control URL in "), message)
        XCTAssertTrue(message.hasSuffix("/control_url"), message)

        try "http://127.0.0.1:4010\n".write(to: root.appendingPathComponent("control_url"), atomically: false, encoding: .utf8)
        var sent: URLRequest?
        let sentResult = await ControlAPI.send(.pause, stateRoot: root, fallback: nil) { request in
            sent = request
            return self.response(200, for: request)
        }
        XCTAssertEqual(sentResult, .done)
        XCTAssertEqual(sent?.url?.absoluteString, "http://127.0.0.1:4010/api/v1/control/pause")
    }

    func testSendReportsAnUnreachableSymphony() async throws {
        try "0123abcd".write(to: root.appendingPathComponent("control_token"), atomically: false, encoding: .utf8)

        let result = await ControlAPI.send(.pause, stateRoot: root) { _ in throw URLError(.cannotConnectToHost) }

        XCTAssertEqual(result, .failed("Couldn't pause Symphony: nothing answered at http://127.0.0.1:4000"))
    }
}
