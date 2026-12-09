import XCTest
@testable import SymphonyBarCore

/// Factory › Providers › Anthropic's Claude block: Symphony's Claude connection as `ClaudeConnectionModel` reads it, and
/// Connect, Finish and Disconnect through the control routes, against fake answers and the director-app fixtures.
@MainActor
final class ClaudeConnectionModelTests: XCTestCase {
    private static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/director-app", isDirectory: true)

    private static func data(_ fixture: String, _ name: String) throws -> Data {
        try Data(contentsOf: fixtures.appendingPathComponent("\(fixture)/api/v1/infrastructure/\(name).json"))
    }

    func testClaudeConnectionReadsWhenItExpiresAndNeverATokenAndAnOlderSymphonysAsNone() throws {
        func connection(_ json: String) -> ClaudeConnection? { ClaudeConnection.decode(Data(json.utf8)) }
        let utc = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let connected = try XCTUnwrap(connection(#"{"connected":true,"expired":false,"set_at":"2026-12-08T10:00:00Z","expires_at":"2027-12-08T10:00:00Z"}"#))
        XCTAssertEqual(ProvidersPage.claudeConnectionState(connected, timeZone: utc), "Connected · expires Dec 8, 2027")
        let expired = try XCTUnwrap(connection(#"{"connected":true,"expired":true,"expires_at":"2026-12-01T10:00:00Z"}"#))
        XCTAssertEqual(ProvidersPage.claudeConnectionState(expired, timeZone: utc), "Expired Dec 1, 2026")
        XCTAssertEqual(ProvidersPage.claudeConnectionState(ClaudeConnection(connected: true)), "Connected")
        XCTAssertEqual(ProvidersPage.claudeConnectionState(ClaudeConnection(connected: true, expired: true)), "Expired")
        XCTAssertEqual(ProvidersPage.claudeConnectionState(ClaudeConnection(connected: false)), "Not connected")
        XCTAssertEqual(connection(#"{"connected":false}"#), ClaudeConnection(connected: false))
        XCTAssertNil(connection(#"{}"#))

        // The fixtures hold a Claude not connected.
        let fixture = try Self.data("_base", "claude")
        XCTAssertEqual(ClaudeConnection.decode(fixture), ClaudeConnection(connected: false))
    }

    func testConnectClaudeOpensTheSignInPageFinishSendsTheCodeOnceAndDisconnectDeletesIt() async throws {
        var connected = false
        var opened: [URL] = []
        var sent: [(String, [String: String])] = []
        var refuseCode = true
        var refuseStart = false
        let model = ClaudeConnectionModel(
            api: InfrastructureAPI(
                endpoint: { InfrastructureEndpoint(base: APIFixtures.baseURL, token: "t") },
                transport: { request in
                    let path = request.url?.path ?? ""
                    let answer = { (status: Int, json: String) in
                        (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
                    }
                    XCTAssertTrue(path.contains("/claude"), path)
                    let connection = #"{"connected":\#(connected),"expired":false,"set_at":null,"expires_at":\#(connected ? #""2027-12-08T10:00:00Z""# : "null")}"#
                    guard request.httpMethod == "POST" else { return answer(200, connection) }
                    let body = try XCTUnwrap(JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: String])
                    sent.append((path, body))
                    if path.hasSuffix("/claude/login") {
                        if refuseStart { return answer(422, #"{"error":{"code":"claude_code_not_found","message":"Claude Code isn't installed."}}"#) }
                        return answer(200, #"{"login_id":"cl_1","url":"https://claude.ai/oauth/authorize?fake"}"#)
                    }
                    if path.hasSuffix("/code") {
                        if refuseCode {
                            refuseCode = false
                            return answer(422, #"{"error":{"code":"claude_login_failed","message":"That code wasn't accepted."}}"#)
                        }
                        connected = true
                        return answer(200, connection)
                    }
                    connected = false
                    return answer(200, #"{"connected":false,"expired":false,"set_at":null,"expires_at":null}"#)
                }
            ),
            open: { opened.append($0) }
        )
        await model.read()
        XCTAssertEqual(model.row, ClaudeAccountRow(connection: ClaudeConnection(connected: false)))

        // Connect opens the sign-in page and the row shows the code field; Finish is off until a code is typed.
        await model.connect()
        XCTAssertEqual(opened, [URL(string: "https://claude.ai/oauth/authorize?fake")!])
        let login = try XCTUnwrap(model.login)
        XCTAssertEqual(login.loginID, "cl_1")
        XCTAssertEqual(model.row?.finishWaitReason, "Enter the code the sign-in page showed")
        await model.finish()
        XCTAssertEqual(sent.count, 1)

        // A wrong code ends the login: the refusal shows under the row, and Connect starts again.
        model.editCode(" wrong-code ")
        XCTAssertNil(model.row?.finishWaitReason)
        await model.finish()
        XCTAssertEqual(sent.last?.0, "/" + InfrastructureControl.prefix + "claude/login/cl_1/code")
        XCTAssertEqual(sent.last?.1, ["code": "wrong-code"])
        XCTAssertNil(model.login)
        XCTAssertEqual(model.refusal, "That code wasn't accepted.")
        XCTAssertFalse(try XCTUnwrap(model.connection).connected)

        // Cancel leaves a login whose code was never sent: the block shows the connection again, nothing is sent.
        await model.connect()
        let beforeCancel = sent.count
        model.cancelLogin()
        XCTAssertNil(model.login)
        XCTAssertEqual(sent.count, beforeCancel)

        await model.connect()
        XCTAssertNil(model.refusal)
        model.editCode("good-code")
        await model.finish()
        XCTAssertNil(model.login)
        XCTAssertFalse(try XCTUnwrap(model.row).acting)
        XCTAssertNil(model.row?.actingReason)
        XCTAssertEqual(ClaudeAccountRow(connection: ClaudeConnection(connected: true), acting: true).actingReason, "Working")
        let connection = try XCTUnwrap(model.connection)
        XCTAssertTrue(connection.connected)
        XCTAssertEqual(connection.expiresAt, ISO8601DateFormatter().date(from: "2027-12-08T10:00:00Z"))
        // Nothing typed after a login ended changes anything.
        model.editCode("late")
        XCTAssertNil(model.login)

        await model.disconnect()
        XCTAssertEqual(sent.last?.0, "/" + InfrastructureControl.prefix + "claude/disconnect")
        XCTAssertFalse(try XCTUnwrap(model.connection).connected)

        // A refused start says why and opens nothing.
        refuseStart = true
        await model.connect()
        XCTAssertEqual(model.refusal, "Claude Code isn't installed.")
        XCTAssertNil(model.login)
        XCTAssertEqual(opened.count, 3)
    }

    func testClaudeControlsAndTheirFailureLines() {
        XCTAssertEqual(InfrastructureControl.startClaudeLogin.path, InfrastructureControl.prefix + "claude/login")
        XCTAssertEqual(InfrastructureControl.disconnectClaude.path, InfrastructureControl.prefix + "claude/disconnect")
        XCTAssertTrue(InfrastructureControl.startClaudeLogin.body.isEmpty)
        XCTAssertTrue(InfrastructureControl.disconnectClaude.body.isEmpty)
        XCTAssertEqual(InfrastructureControl.submitClaudeLoginCode(loginID: "cl_1", code: "c").body as? [String: String], ["code": "c"])
        XCTAssertEqual(InfrastructureControl.startClaudeLogin.failurePrefix, "Couldn't connect Claude")
        XCTAssertEqual(InfrastructureControl.submitClaudeLoginCode(loginID: "cl_1", code: "c").failurePrefix, "Couldn't finish connecting Claude")
        XCTAssertEqual(InfrastructureControl.disconnectClaude.failurePrefix, "Couldn't disconnect Claude")
        XCTAssertEqual(InfrastructureControl.disconnectClaude.method, "POST")
    }

    func testConnectAndFinishWaitLongerThanSymphonyWaitsForClaudeCode() async {
        // Symphony waits up to 30 s for the sign-in address and up to 120 s for the token.
        XCTAssertGreaterThan(InfrastructureControl.startClaudeLogin.timeout, 30)
        XCTAssertGreaterThan(InfrastructureControl.submitClaudeLoginCode(loginID: "cl_1", code: "c").timeout, 120)
        XCTAssertEqual(InfrastructureControl.disconnectClaude.timeout, InfrastructureAPI.timeout)

        var timeouts: [String: TimeInterval] = [:]
        let api = InfrastructureAPI(
            endpoint: { InfrastructureEndpoint(base: APIFixtures.baseURL, token: "t") },
            transport: { request in
                timeouts[request.url?.path ?? ""] = request.timeoutInterval
                return (Data("{}".utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        )
        _ = await api.send(.startClaudeLogin)
        _ = await api.send(.submitClaudeLoginCode(loginID: "cl_1", code: "c"))
        _ = await api.send(.disconnectClaude)
        XCTAssertEqual(timeouts["/" + InfrastructureControl.prefix + "claude/login"], 45)
        XCTAssertEqual(timeouts["/" + InfrastructureControl.prefix + "claude/login/cl_1/code"], 150)
        XCTAssertEqual(timeouts["/" + InfrastructureControl.prefix + "claude/disconnect"], InfrastructureAPI.timeout)
    }

    func testAStartAnswerThatIsNotALoginSaysSo() async {
        let model = ClaudeConnectionModel(
            api: InfrastructureAPI(
                endpoint: { InfrastructureEndpoint(base: APIFixtures.baseURL, token: "t") },
                transport: { request in (Data("{}".utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!) }
            )
        )
        await model.connect()
        XCTAssertNil(model.login)
        XCTAssertEqual(model.refusal, "Couldn't connect Claude: Symphony's answer couldn't be read")
        // The read of `{}` is no connection: no Claude block.
        await model.read()
        XCTAssertNil(model.row)
    }

    func testOnlyAnthropicsPageHasTheClaudeBlockAndOnceTheConnectionIsRead() throws {
        let providers: [StateSnapshot.Provider] = [
            .init(id: "openai", name: "OpenAI", inUse: true, harnesses: ["codex"]),
            .init(id: "anthropic", name: "Anthropic", harnesses: ["claude"]),
        ]
        let row = ClaudeAccountRow(connection: ClaudeConnection(connected: false))
        let page = ProvidersPage(providers: providers, claude: row)
        // Anthropic is listed while not in use, so its block is reachable before Claude is connected.
        XCTAssertEqual(page.sections.map(\.title), [ProvidersPage.inUseTitle, ProvidersPage.notInUseTitle])
        XCTAssertEqual(page.sections.last?.cards.map(\.id), ["anthropic"])
        XCTAssertEqual(page.detail("anthropic")?.claude, row)
        XCTAssertNil(page.detail("openai")?.claude)
        XCTAssertNil(ProvidersPage(providers: providers).detail("anthropic")?.claude)

        let refused = ProvidersPage.claudeRefusalState("Claude Code isn't installed.")
        XCTAssertEqual(refused.status, .problem)
        XCTAssertEqual(refused.word, ProvidersPage.claudeRefusedWord)
        XCTAssertEqual(refused.spoken, "Refused. Claude Code isn't installed.")
    }
}
