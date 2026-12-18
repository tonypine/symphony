import XCTest
@testable import SymphonyBarCore

/// Moving a site to another host from the Repos page's Infrastructure section: the plan, the move, its stop, and the old
/// copy of the data removed, on the fixture QA walks.
@MainActor
final class RepoMoveTests: XCTestCase {
    private static let fixture = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/director-app/repos-infrastructure/api/v1/infrastructure", isDirectory: true)

    private final class Symphony {
        var requests: [URLRequest] = []
        /// By method and the path's last part: "GET move".
        var answers: [String: (Int, String)] = [:]
        var fails: Set<String> = []
        /// Production's `move`, as JSON, and its status.
        var move = "null"
        var status = "live"
        var before: (String) async -> Void = { _ in }

        func sent(_ name: String) -> [String: String]? {
            requests.last { "\($0.httpMethod ?? "") \($0.url!.lastPathComponent)" == name }?.httpBody
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: String] }
        }
    }

    private let production = "env_01M8X6R"
    private static let plan = #"""
    {"move":{"from":"linux-vm","to":"br-se1-a","steps":["Get br-se1-a ready","Stop the site and show a maintenance page"],"saving_off_seconds":96,
     "data":[{"service":"postgres","bytes":50331648},{"service":"redis","bytes":null}],"blocked":[],"digest":"d1"}}
    """#

    private func model(_ symphony: Symphony) -> RepoInfrastructureModel {
        symphony.answers["GET move"] = symphony.answers["GET move"] ?? (200, Self.plan)
        return RepoInfrastructureModel(
            api: InfrastructureAPI(
                endpoint: { InfrastructureEndpoint(base: APIFixtures.baseURL, token: "control") },
                transport: { request in
                    let name = "\(request.httpMethod ?? "GET") \(request.url!.lastPathComponent)"
                    symphony.requests.append(request)
                    await symphony.before(name)
                    let answer = { (status: Int, body: Data) in
                        (body, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)! as URLResponse)
                    }
                    if symphony.fails.contains(name) { throw URLError(.timedOut) }
                    if let (status, body) = symphony.answers[name] { return answer(status, Data(body.utf8)) }
                    if request.httpMethod == "POST" { return answer(200, Data(#"{"ok":true}"#.utf8)) }
                    let body = try Data(contentsOf: Self.fixture.appendingPathComponent("\(request.url!.lastPathComponent).json"))
                    guard name == "GET environments", var list = try JSONSerialization.jsonObject(with: body) as? [String: Any],
                        var environments = list["environments"] as? [[String: Any]]
                    else { return answer(200, body) }
                    environments[0]["move"] = try JSONSerialization.jsonObject(with: Data(symphony.move.utf8), options: .fragmentsAllowed)
                    environments[0]["status"] = symphony.status
                    list["environments"] = environments
                    return answer(200, try JSONSerialization.data(withJSONObject: list))
                }
            ),
            now: { ISO8601DateFormatter().date(from: "2026-12-03T06:15:00Z")! }, person: { "someone" }
        )
    }

    private func row(_ model: RepoInfrastructureModel) throws -> RepoInfrastructure.EnvironmentRow {
        try XCTUnwrap(model.section?.rows("mayor-profile").first)
    }

    func testTheMoveIsReadThenConfirmedAsItWasRead() async throws {
        let symphony = Symphony()
        let model = model(symphony)
        await model.read()
        let environment = try XCTUnwrap(model.section?.environments(of: "mayor-profile").first)
        XCTAssertEqual(model.section?.moveTargets(environment).map(\.name), ["br-se1-a"], "every host but its own")
        XCTAssertEqual(model.section?.whereRows(environment).filter(\.movable).map(\.label), ["Host"])

        await model.openMove(production)
        XCTAssertEqual(model.moveSheet?.title, "Move production")
        XCTAssertEqual(model.moveSheet?.confirmTitle, "Move to br-se1-a")
        let plan = try XCTUnwrap(model.moveSheet?.plan)
        XCTAssertEqual(plan.lines.map(\.label), ["Data copied", "Down for maintenance", "Old copy"])
        XCTAssertEqual(plan.lines.map(\.value), ["Postgres 48 MB, Redis", "about 2 min", "kept on linux-vm until you remove it"])
        let read = try XCTUnwrap(symphony.requests.last?.url)
        XCTAssertEqual(read.path, "/api/v1/control/infrastructure/environments/env_01M8X6R/move")
        XCTAssertEqual(read.query, "host_id=hst_01M8X6G")

        await model.confirmMove()
        XCTAssertNil(model.moveSheet)
        XCTAssertEqual(symphony.sent("POST move"), ["host_id": "hst_01M8X6G", "confirmed": "d1", "by": "someone"])
    }

    func testWhatIsInTheWayIsSaidAndAnotherHostIsReadAgain() async throws {
        let symphony = Symphony()
        symphony.answers["GET move"] = (200, Self.plan.replacingOccurrences(of: #""blocked":[]"#, with: #""blocked":["br-se1-a is silent."]"#))
        let model = model(symphony)
        await model.read()
        await model.openMove(production)
        XCTAssertEqual(model.moveSheet?.phase, .refused(["br-se1-a is silent."]))
        await model.confirmMove()
        XCTAssertNil(symphony.sent("POST move"), "nothing read, nothing moved")

        symphony.answers["GET move"] = (200, "<html>")
        await model.chooseMoveTarget("hst_nothing")
        XCTAssertEqual(model.moveSheet?.targetID, "hst_01M8X6G", "only a host it offers")
        await model.chooseMoveTarget("hst_01M8X6G")
        XCTAssertEqual(model.moveSheet?.phase, .refused(["Symphony's plan couldn't be read."]))

        symphony.answers["GET move"] = (200, Self.plan)
        symphony.answers["POST move"] = (422, #"{"error":{"code":"cannot_move","message":"What is there changed since it was read: read it again."}}"#)
        await model.readMove()
        await model.confirmMove()
        XCTAssertEqual(model.moveSheet?.phase, .refused(["What is there changed since it was read: read it again."]))

        symphony.before = { name in if name == "GET move" { await MainActor.run { model.dismissMove() } } }
        await model.readMove()
        XCTAssertNil(model.moveSheet, "an answer after it closed opens nothing")
    }

    func testAMoveWithNoAnswerIsSettledByTheEnvironment() async throws {
        let symphony = Symphony()
        let model = model(symphony)
        await model.read()
        await model.openMove(production)
        symphony.fails = ["POST move"]
        await model.confirmMove()
        XCTAssertEqual(model.moveSheet?.phase, .unanswered)
        symphony.move = #"{"id":"mov_1","state":"running","from":"linux-vm","to":"br-se1-a","can_stop":true,"saving":true}"#
        symphony.status = "applying"
        await model.read()
        XCTAssertNil(model.moveSheet)
    }

    func testAMoveShowsItsStepsWhetherTheSiteSavesAndCanBeStopped() async throws {
        let symphony = Symphony()
        let model = model(symphony)
        symphony.status = "applying"
        let running = { (more: String) in
            #"{"id":"mov_1","state":"running","from":"linux-vm","to":"br-se1-a","steps":[{"title":"Stop the site and show a maintenance page","state":"current","seconds":null}],\#(more)}"#
        }
        symphony.move = running(#""can_stop":true,"saving":true"#)
        await model.read()
        XCTAssertEqual(try row(model).state, "Live · 2 min ago")
        XCTAssertNil(try row(model).deployTitle)
        XCTAssertEqual(try XCTUnwrap(model.section?.moveTargets(XCTUnwrap(model.section?.environments(of: "mayor-profile").first))), [])

        symphony.move = running(#""can_stop":true,"saving":false"#)
        await model.read()
        XCTAssertEqual(try row(model).state, "Down for maintenance")
        XCTAssertEqual(try row(model).status, .working)
        let situation = try XCTUnwrap(model.section?.situation("mayor-profile"))
        XCTAssertEqual(situation.word, "Down for maintenance")
        XCTAssertEqual(situation.status, .working, "a move under way asks nothing of a person")
        guard case let .moving(move)? = try row(model).notes.first else { return XCTFail("\(try row(model).notes)") }
        XCTAssertEqual(move.title, "Moving to br-se1-a")
        XCTAssertEqual(move.steps.map(\.state), [.current])

        // Every service of the site stops for as long as it is down for maintenance, which is no trouble of its own:
        // its host says them paused.
        let production = try XCTUnwrap(model.section?.environments(of: "mayor-profile").first)
        var paused = production
        paused.health = ["api": "paused", "worker": "paused", "site": "paused"]
        XCTAssertEqual(paused.unwell, [])
        let dots = try XCTUnwrap(model.section).health(paused)
        for service in ["site", "api", "worker"] {
            XCTAssertEqual(dots.first { $0.service.rawValue == service }?.status, .idle, service)
            XCTAssertEqual(dots.first { $0.service.rawValue == service }?.said, "paused on its host", service)
        }

        symphony.answers["POST stop"] = (422, #"{"error":{"code":"cannot_move","message":"The site is on its new host already."}}"#)
        await model.stopMove("mov_1")
        XCTAssertEqual(model.stopRefusal, "The site is on its new host already.")
        symphony.answers["POST stop"] = nil
        symphony.move = running(#""can_stop":false,"stopping":true,"saving":false"#)
        await model.stopMove("mov_1")
        XCTAssertNil(model.stopRefusal)
        XCTAssertEqual(symphony.sent("POST stop"), ["by": "someone"])
        guard case let .moving(stopping)? = try row(model).notes.first else { return XCTFail("\(try row(model).notes)") }
        XCTAssertEqual(stopping.title, "Stopping the move to br-se1-a")
    }

    func testAFailedMoveLeavesTheSiteLiveAndDeployable() async throws {
        let symphony = Symphony()
        let model = model(symphony)
        await model.read()
        let last = try XCTUnwrap(model.section?.environments(of: "mayor-profile").first?.deploy?.id)
        symphony.status = "failed"
        symphony.move = #"{"id":"mov_1","state":"failed","from":"linux-vm","to":"br-se1-a","deploy_id":"\#(last)","saving":true}"#
        await model.read()
        XCTAssertEqual(try row(model).deployTitle, "Deploy…")
        XCTAssertFalse(try row(model).deployFirst)
        guard case let .failed(title, _, _, _, _)? = try row(model).notes.first else { return XCTFail("\(try row(model).notes)") }
        XCTAssertEqual(title, "Not moved to br-se1-a")

        // A deploy that failed after it is what is told.
        symphony.move = symphony.move.replacingOccurrences(of: last, with: "dep_before")
        await model.read()
        XCTAssertEqual(try row(model).deployTitle, "Try Again…")
    }

    func testTheOldCopyIsRemovedOnlyOnceConfirmed() async throws {
        let symphony = Symphony()
        let model = model(symphony)
        let moved = { (copy: String) in #"{"id":"mov_1","state":"done","from":"linux-vm","to":"br-se1-a","saving":true,"old_copy":"\#(copy)"}"# }
        symphony.move = moved("kept")
        await model.read()
        XCTAssertEqual(try row(model).notes, [.oldCopy(sentence: "The old copy of the data is still on linux-vm.", removable: true)])

        model.askRemoveOldCopy(production)
        XCTAssertEqual(model.oldCopySheet?.title, "Remove the old copy on linux-vm?")
        model.dismissRemoveOldCopy()
        XCTAssertNil(model.oldCopySheet)
        XCTAssertNil(symphony.sent("POST remove_old_copy"))

        model.askRemoveOldCopy(production)
        symphony.answers["POST remove_old_copy"] = (422, #"{"error":{"message":"The host is silent."}}"#)
        await model.confirmRemoveOldCopy()
        XCTAssertEqual(model.oldCopySheet?.refusal, "The host is silent.")
        symphony.answers["POST remove_old_copy"] = nil
        symphony.move = moved("removing")
        await model.confirmRemoveOldCopy()
        XCTAssertNil(model.oldCopySheet)
        XCTAssertEqual(symphony.sent("POST remove_old_copy"), ["confirmed": "mayor-profile production", "by": "someone"])
        XCTAssertEqual(try row(model).notes, [.oldCopy(sentence: "Removing the old copy of the data from linux-vm.", removable: false)])
        model.askRemoveOldCopy(production)
        XCTAssertNil(model.oldCopySheet, "it goes already")

        symphony.move = moved("removed")
        await model.read()
        XCTAssertEqual(try row(model).notes, [])
    }

    func testSizesAndTimesAreRoundedForAPerson() {
        XCTAssertEqual([1, 50_331_648, 1_288_490_189].map(InfrastructureMovePlan.size), ["1 MB", "48 MB", "1.2 GB"])
        XCTAssertEqual([0, 60, 61].map(InfrastructureMovePlan.duration), ["1 min", "1 min", "2 min"])
    }

    func testASiteIsALineUnderItsHost() throws {
        let data = Data(#"""
        {"hosts":[{"id":"h","name":"sites-1","provider_account_id":"pac_owned","repositories":["shop"],
          "sites":[{"name":"shop production","memory_mb":2432,"data_bytes":50331648},{"name":"shop staging","memory_mb":1024,"data_bytes":null}]}]}
        """#.utf8)
        let providers = try XCTUnwrap(InfrastructureProviders.decode(Data(contentsOf: Self.fixture.appendingPathComponent("providers.json"))))
        let page = InfrastructurePage(providers: providers, hosts: try XCTUnwrap(InfrastructureHosts.decode(data)), now: Date())
        let host = try XCTUnwrap(page.detail("pac_owned")?.hosts.first)
        XCTAssertNil(host.repositories, "its sites say whose they are")
        XCTAssertEqual(host.sites.map(\.name), ["shop production", "shop staging"])
        XCTAssertEqual(host.sites.map(\.uses), ["2.4 GB of memory · 48 MB of data", "1 GB of memory"])
    }
}
