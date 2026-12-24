import XCTest
@testable import SymphonyBarCore

/// A VM's Shell and Watch windows' sessions (R8): what they send Symphony, the frames they read, and how they end.
@MainActor
final class VmSessionTests: XCTestCase {
    /// Symphony's session API as the window speaks to it: the writes it took, and the reads it streams, one per call.
    private final class Symphony: @unchecked Sendable {
        var writes: [(path: String, body: [String: Any])] = []
        var openAnswer: (Int, String) = (200, #"{"session_id":"vms_1","host_id":"hst_1","name":"linux-1"}"#)
        var inputAnswer: (Int, String) = (200, #"{"ok":true}"#)
        /// The bodies of the output reads to come, each a status and its lines; after the last, every read is a 404.
        var reads: [(Int, [String])] = []
        var readAfter: [String] = []
        /// While set, each read stays open after its lines, as a live session's does.
        var holding = false

        func transport(_ request: URLRequest) async throws -> (Data, URLResponse) {
            let path = request.url!.path
            let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
            writes.append((path, body))
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer token")
            let (status, text) = path.hasSuffix("/sessions") ? openAnswer : inputAnswer
            return (Data(text.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }

        func connect(_ request: URLRequest) async throws -> EventStream.Response {
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer token")
            readAfter.append(URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!.first!.value!)
            let (status, lines) = reads.isEmpty ? (404, []) : reads.removeFirst()
            let body = AsyncThrowingStream<Data, Error> { continuation in
                // Lines cut across chunks, as a stream gives them.
                let text = Data(lines.joined(separator: "\n").utf8 + (lines.isEmpty ? [] : [0x0A]))
                let half = text.count / 2
                continuation.yield(text.prefix(half))
                continuation.yield(text.dropFirst(half))
                Task {
                    while self.holding { await Task.yield() }
                    continuation.finish()
                }
            }
            return EventStream.Response(statusCode: status, body: body)
        }

        var api: VmSessionAPI {
            VmSessionAPI(
                api: InfrastructureAPI(endpoint: { InfrastructureEndpoint(base: URL(string: "http://127.0.0.1:4000")!, token: "token") }, transport: transport),
                connect: connect
            )
        }
    }

    private func line(_ object: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }

    private func until(_ check: @escaping () -> Bool) async {
        for _ in 0..<500 where !check() { await Task.yield() }
        XCTAssertTrue(check())
    }

    func testAShellOpensSizedAsTheTerminalShowsWhatThePrintsSendsWhatIsTypedAndEndsWithItsStatus() async {
        let symphony = Symphony()
        symphony.reads = [(200, [line(["number": 1, "output": Data("hello\r\n".utf8).base64EncodedString()]), "{}", line(["ended": ["exit_status": 3, "cause": NSNull()]])])]
        let model = VmSessionModel(api: symphony.api, vm: HostLabel("linux-1"), kind: .shell, person: "tony", retryDelay: .zero)
        var printed = Data()
        model.output = { printed.append($0) }
        await model.open(cols: 120, rows: 30)
        XCTAssertEqual(model.state, .open)
        let opened = symphony.writes[0]
        XCTAssertEqual(opened.path, "/api/v1/control/infrastructure/sessions")
        XCTAssertEqual(opened.body["kind"] as? String, "shell")
        XCTAssertEqual(opened.body["cols"] as? Int, 120)
        XCTAssertEqual(opened.body["rows"] as? Int, 30)
        XCTAssertEqual(opened.body["person"] as? String, "tony")
        XCTAssertNil(opened.body["run_id"])

        model.type(Data("ls\r".utf8))
        model.resize(cols: 100, rows: 40)
        await until { symphony.writes.count == 3 }
        XCTAssertEqual(symphony.writes[1].path, "/api/v1/control/infrastructure/sessions/vms_1/input")
        XCTAssertEqual(symphony.writes[1].body["input"] as? String, Data("ls\r".utf8).base64EncodedString())
        XCTAssertEqual(symphony.writes[2].body["size"] as? [String: Int], ["cols": 100, "rows": 40])

        await until { model.state != .open }
        XCTAssertEqual(model.state, .ended("The shell ended with status 3."))
        XCTAssertEqual(String(decoding: printed, as: UTF8.self), "hello\r\n")
        // Ended, nothing more is sent, and closing sends no end.
        model.type(Data("x".utf8))
        await model.close()
        XCTAssertEqual(symphony.writes.count, 3)
    }

    func testARefusalIsSymphonysSentenceAndAReadThatDropsIsTakenUpAfterItsLastFrame() async {
        let symphony = Symphony()
        symphony.openAnswer = (422, #"{"error":{"code":"operator_session_refused","message":"linux-1's agent is not connected to Symphony."}}"#)
        let refused = VmSessionModel(api: symphony.api, vm: HostLabel("linux-1"), kind: .shell, person: "tony")
        await refused.open(cols: 80, rows: 24)
        XCTAssertEqual(refused.state, .refused("linux-1's agent is not connected to Symphony."))

        symphony.openAnswer = (200, "not json")
        await refused.open(cols: 80, rows: 24)
        XCTAssertEqual(refused.state, .refused("Couldn't open the shell: Symphony's answer couldn't be read"))

        symphony.openAnswer = (200, #"{"session_id":"vms_1"}"#)
        symphony.reads = [(200, [line(["number": 4, "output": Data("a".utf8).base64EncodedString()])]), (200, [line(["number": 5, "output": "bm90IGJhc2U2NA"])])]
        let model = VmSessionModel(api: symphony.api, vm: HostLabel("linux-1"), kind: .shell, person: "tony", retryDelay: .zero)
        await model.open(cols: 80, rows: 24)
        await until { model.state != .open }
        XCTAssertEqual(symphony.readAfter, ["0", "4", "4"])
        XCTAssertEqual(model.state, .ended("Symphony no longer has this session: it ended, or Symphony restarted."))
    }

    func testAFrameReadAgainAfterAReconnectIsShownOnce() async {
        let symphony = Symphony()
        let output = { (number: Int, text: String) in self.line(["number": number, "output": Data(text.utf8).base64EncodedString()]) }
        symphony.reads = [
            (200, [output(1, "a"), output(2, "b")]),
            (200, [output(2, "b"), output(3, "c"), line(["ended": ["exit_status": 0, "cause": NSNull()]])]),
        ]
        let model = VmSessionModel(api: symphony.api, vm: HostLabel("linux-1"), kind: .shell, person: "tony", retryDelay: .zero)
        var printed = Data()
        model.output = { printed.append($0) }
        await model.open(cols: 80, rows: 24)
        await until { model.state != .open }
        XCTAssertEqual(symphony.readAfter, ["0", "2"])
        XCTAssertEqual(String(decoding: printed, as: UTF8.self), "abc")
    }

    func testAReadThatKeepsDroppingIsTheConnectionLost() async {
        let symphony = Symphony()
        symphony.reads = Array(repeating: (200, []), count: VmSessionModel.rereads + 1)
        let model = VmSessionModel(api: symphony.api, vm: HostLabel("linux-1"), kind: .shell, person: "tony", retryDelay: .zero)
        await model.open(cols: 80, rows: 24)
        await until { model.state != .open }
        XCTAssertEqual(model.state, .ended(VmSessionModel.lostText))

        symphony.reads = [(503, [])]
        let busy = VmSessionModel(api: symphony.api, vm: HostLabel("linux-1"), kind: .shell, person: "tony", retryDelay: .zero)
        await busy.open(cols: 80, rows: 24)
        await until { busy.state != .open }
        XCTAssertEqual(busy.state, .ended("Symphony answered the session's read with HTTP 503."))
    }

    func testAWatchShowsTheNewestPictureAndTheDesktopsStateAndSendsThePersonsHandsOnlyWhileTheyHoldIt() async {
        let symphony = Symphony()
        let jpeg = Data([0xFF, 0xD8, 0xFF])
        symphony.reads = [(200, [
            line(["number": 1, "picture": jpeg.base64EncodedString()]),
            line(["number": 2, "desktop": ["run_waiting": true, "controlled": true]]),
        ]), (200, [line(["number": 3, "desktop": ["controlled": false, "refusal": "this VM has no input helper"]])])]
        let model = VmSessionModel(api: symphony.api, vm: HostLabel("mac-1"), hostID: "hst_mac", kind: .watch, person: "tony", runID: "SY-61-qa-1", retryDelay: .zero)
        model.send(.typed("x"))
        symphony.holding = true
        await model.open(cols: 1, rows: 1)
        XCTAssertEqual(symphony.writes[0].body["run_id"] as? String, "SY-61-qa-1")
        XCTAssertEqual(symphony.writes[0].body["vm"] as? String, "hst_mac", "Symphony is asked for the VM by its id")
        await until { model.desktop.controlled }
        XCTAssertEqual(model.picture, jpeg)
        XCTAssertTrue(model.desktop.runWaiting)

        model.send(.pointer(.down, x: 1.4, y: 0.5, rightButton: true, clicks: 2))
        // Held, all of the desktop shows: the person's pointer is placed on it.
        model.show(.app)
        model.takeControl()
        model.releaseControl()
        await until { symphony.writes.count == 4 }
        let event = symphony.writes[1].body["event"] as? [String: Any]
        XCTAssertEqual(event?["type"] as? String, "down")
        XCTAssertEqual(event?["x"] as? Double, 1)
        XCTAssertEqual(event?["button"] as? String, "right")
        XCTAssertEqual(event?["clicks"] as? Int, 2)
        XCTAssertEqual(model.view, .desktop)
        XCTAssertEqual(symphony.writes[2].body["control"] as? String, "take")
        XCTAssertEqual(symphony.writes[2].body["confirmed"] as? Bool, true)
        XCTAssertEqual(symphony.writes[3].body["control"] as? String, "release")

        symphony.holding = false
        await until { model.desktop.refusal != nil }
        XCTAssertEqual(model.desktop, VmDesktopState(runWaiting: false, controlled: false, refusal: "this VM has no input helper"))
        model.send(.typed("after"))
        await until { model.state != .open }
        XCTAssertEqual(symphony.writes.count, 4, "an event while the person does not hold the desktop goes nowhere")
    }

    func testControlTakenOnTheAppsWindowShowsTheWholeDesktopAndAWindowClosedWhileOpeningEndsWhatOpened() async {
        let symphony = Symphony()
        symphony.reads = [(200, ["{}"])]
        symphony.holding = true
        let model = VmSessionModel(api: symphony.api, vm: HostLabel("mac-1"), kind: .watch, person: "tony", retryDelay: .zero)
        await model.open(cols: 1, rows: 1)
        model.show(.app)
        model.takeControl()
        await until { symphony.writes.count == 4 }
        XCTAssertEqual(symphony.writes.dropFirst().map { $0.body["view"] as? String ?? $0.body["control"] as? String }, ["app", "desktop", "take"])
        XCTAssertEqual(model.view, .desktop)
        symphony.holding = false
        await model.close()

        let closing = VmSessionModel(api: symphony.api, vm: HostLabel("mac-1"), kind: .watch, person: "tony", retryDelay: .zero)
        let opening = Task { await closing.open(cols: 1, rows: 1) }
        await closing.close()
        await opening.value
        XCTAssertEqual(closing.state, .ended(VmSessionModel.closedText))
        XCTAssertEqual(symphony.writes.last?.path, "/api/v1/control/infrastructure/sessions/vms_1/end", "what opened after the window closed is ended")
        XCTAssertEqual(symphony.readAfter.count, 1, "and never followed")
    }

    func testAWriteTheVMDoesNotTakeIsShownUntilTheNextGoesAndClosingEndsTheSession() async {
        let symphony = Symphony()
        symphony.reads = [(200, ["{}"])]
        symphony.holding = true
        symphony.inputAnswer = (409, #"{"error":{"code":"ended","message":"The session has ended."}}"#)
        let model = VmSessionModel(api: symphony.api, vm: HostLabel("mac-1"), kind: .watch, person: "tony", retryDelay: .milliseconds(200))
        await model.open(cols: 1, rows: 1)
        model.show(.desktop)
        await until { model.failure != nil }
        XCTAssertEqual(model.failure, "The session has ended.")
        symphony.inputAnswer = (200, #"{"ok":true}"#)
        model.show(.app)
        await until { model.failure == nil }
        await model.close()
        XCTAssertEqual(model.state, .ended(VmSessionModel.closedText))
        XCTAssertEqual(symphony.writes.last?.path, "/api/v1/control/infrastructure/sessions/vms_1/end")
    }

    /// The desktop frames as the VM's agent writes them (`test/fixtures/vm_session/desktop_frames.json`, read by the
    /// agent's and Symphony's tests too): a notice shows as a refusal does, without the control the frame says.
    func testTheAgentsDesktopFramesShowTheirNoteAndWhoHoldsTheDesktop() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("test/fixtures/vm_session/desktop_frames.json")
        let contract = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
        for each in contract {
            let desktop = try XCTUnwrap(each["desktop"] as? [String: Any])
            let line = try JSONSerialization.data(withJSONObject: ["number": 1, "desktop": desktop])
            guard case let .desktop(_, state) = VmSessionFrame.decode(line) else { return XCTFail("\(each["what"] ?? "")") }
            XCTAssertEqual(state.controlled, desktop["controlled"] as? Bool)
            XCTAssertEqual(state.note, (desktop["refusal"] ?? desktop["notice"]) as? String, "\(each["what"] ?? "")")
        }
    }

    func testFramesAndEventsReadAndWriteAsTheSessionCarriesThem() {
        XCTAssertNil(VmSessionFrame.decode(Data("not json".utf8)))
        XCTAssertNil(VmSessionFrame.decode(Data(#"{"number":9}"#.utf8)), "a numbered frame of no kind it knows")
        XCTAssertEqual(VmSessionFrame.decode(Data("{}".utf8)), .alive)
        XCTAssertEqual(VmSessionFrame.decode(Data(#"{"ended":{"exit_status":255,"cause":"lost"}}"#.utf8)), .ended(VmSessionEnding(exitStatus: 255, cause: "lost")))

        XCTAssertEqual(VmDesktopEvent.scroll(dx: 1, dy: -2).fields as? [String: AnyHashable], ["type": "scroll", "dx": 1.0, "dy": -2.0])
        XCTAssertEqual(VmDesktopEvent.key(code: 36, down: false, modifiers: ["command"]).fields as? [String: AnyHashable], [
            "type": "key", "key_code": 36, "down": false, "modifiers": ["command"],
        ])
        XCTAssertEqual(VmDesktopEvent.key(code: 36, down: true, modifiers: []).fields["modifiers"] as? [String], nil)
        XCTAssertEqual(VmDesktopEvent.typed("é").fields as? [String: AnyHashable], ["type": "text", "text": "é"])
        XCTAssertEqual(VmDesktopEvent.pointer(.move, x: -1, y: 0.25).fields as? [String: AnyHashable], ["type": "move", "x": 0.0, "y": 0.25])
        XCTAssertEqual(VmWatchView.allCases.map(\.title), ["Desktop", "App Window"])

        XCTAssertEqual(VmSessionModel.endedText(VmSessionEnding(exitStatus: 0, cause: nil), kind: .shell), "The shell ended.")
        XCTAssertEqual(VmSessionModel.endedText(VmSessionEnding(exitStatus: 255, cause: "The VM's agent declined the session: x"), kind: .shell), "The VM's agent declined the session: x")
        XCTAssertEqual(VmSessionModel.endedText(VmSessionEnding(exitStatus: 0, cause: nil), kind: .watch), VmSessionModel.closedText)
        XCTAssertEqual(VmSessionModel.endedText(VmSessionEnding(exitStatus: 0, cause: "The person closed the session."), kind: .watch), "The person closed the session.")

        let noon = ISO8601DateFormatter().date(from: "2026-12-17T12:00:05Z")!
        XCTAssertTrue(VmSessionModel.screenshotName(vm: "mac-1", at: noon).hasPrefix("mac-1 2026-12-17 at "))
        XCTAssertEqual(InfrastructureControl.openSession(vm: "mac-1", kind: .watch, cols: 1, rows: 1, person: "tony", runID: nil).failurePrefix, "Couldn't watch the VM")
        XCTAssertEqual(InfrastructureControl.endSession(sessionID: "vms_1").failurePrefix, "Couldn't close the session")
        XCTAssertEqual(InfrastructureControl.sessionInput(sessionID: "vms_1", input: .takeControl).failurePrefix, "Couldn't send it to the VM")
    }

    func testAWindowWithNoSymphonyToReadFromIsLost() async {
        do {
            _ = try await VmSessionAPI.none.frames("vms_1", after: 0)
            XCTFail("a read with no Symphony")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .cannotConnectToHost)
        }
    }

    func testAStillWindowShowsWhatItIsGivenAndOpensNothing() async {
        let model = VmSessionModel.showing(
            vm: HostLabel("mac-1"), kind: .watch, state: .open, picture: Data([1]), desktop: VmDesktopState(runWaiting: true, controlled: true), view: .app
        )
        XCTAssertEqual(model.state, .open)
        XCTAssertEqual(model.picture, Data([1]))
        XCTAssertTrue(model.desktop.runWaiting)
        XCTAssertEqual(model.view, .app)
        let refused = VmSessionModel(api: .none, vm: HostLabel("mac-1"), kind: .watch, person: "tony")
        await refused.open(cols: 1, rows: 1)
        XCTAssertEqual(refused.state, .refused("Couldn't watch the VM: Symphony isn't answering"))

        let pictures = RunPictureModel.showing(vm: HostLabel("linux-1"), runID: "run-qa", picture: nil, notice: "none yet")
        XCTAssertEqual(pictures.notice, "none yet")
        XCTAssertNil(pictures.picture)
    }

    // MARK: - A Linux VM's Watch

    func testALinuxWatchShowsTheRunsNewestPictureReadingItsBytesOnlyWhenItChanged() async {
        var answers: [String: (Int, Data)] = ["/api/v1/infrastructure/runs/run-qa/picture": (200, Data(#"{"picture":null}"#.utf8))]
        var asked: [String] = []
        let api = InfrastructureAPI(endpoint: { InfrastructureEndpoint(base: URL(string: "http://127.0.0.1:4000")!, token: nil) }) { request in
            asked.append(request.url!.path)
            let (status, body) = answers[request.url!.path] ?? (500, Data())
            return (body, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
        let model = RunPictureModel(api: api, vm: HostLabel("linux-1"), runID: "run-qa", every: .milliseconds(5))
        await model.read()
        XCTAssertEqual(model.notice, RunPictureModel.noPictureText)
        XCTAssertNil(model.picture)

        answers["/api/v1/infrastructure/runs/run-qa/picture"] = (200, Data(#"{"picture":{"artifact_id":"art_1","captured_at":"2026-12-17T12:00:00Z"}}"#.utf8))
        await model.read()
        XCTAssertEqual(model.notice, RunPictureModel.unreadText, "its bytes could not be read")
        answers["/api/v1/artifacts/art_1"] = (200, Data([0xFF, 0xD8]))
        await model.read()
        await model.read()
        XCTAssertEqual(model.picture, Data([0xFF, 0xD8]))
        XCTAssertNotNil(model.capturedAt)
        XCTAssertNil(model.notice)
        XCTAssertEqual(asked.filter { $0 == "/api/v1/artifacts/art_1" }.count, 2, "the picture shown is not read again")

        // Once shown, a read that fails or finds none leaves the picture.
        answers["/api/v1/infrastructure/runs/run-qa/picture"] = (500, Data())
        await model.read()
        answers["/api/v1/infrastructure/runs/run-qa/picture"] = (200, Data(#"{"picture":null}"#.utf8))
        await model.read()
        XCTAssertEqual(model.picture, Data([0xFF, 0xD8]))
        XCTAssertNil(model.notice)

        let fresh = RunPictureModel(api: api, vm: HostLabel("linux-1"), runID: "run-gone", every: .milliseconds(5))
        fresh.start()
        fresh.start()
        await until { fresh.notice == RunPictureModel.unreadText }
        fresh.stop()
    }
}
