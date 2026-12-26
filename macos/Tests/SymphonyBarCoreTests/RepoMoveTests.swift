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
    {"move":{"from":"apps","to":"sites","steps":["Get sites ready","Stop the site and show a maintenance page"],"saving_off_seconds":96,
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
            now: { ISO8601DateFormatter().date(from: "2026-12-17T23:24:00Z")! }, person: { "someone" }
        )
    }

    private func environment(_ model: RepoInfrastructureModel) throws -> InfrastructureEnvironment { try XCTUnwrap(model.section?.environment(production)) }

    private func progress(_ model: RepoInfrastructureModel) throws -> RepoInfrastructure.Progress? { try XCTUnwrap(model.section).progress(environment(model), detail: nil) }

    private func attention(_ model: RepoInfrastructureModel) throws -> [RepoInfrastructure.Attention] { try XCTUnwrap(model.section).attention(environment(model)) }

    private func row(_ model: RepoInfrastructureModel) throws -> RepoInfrastructure.EnvironmentCard {
        try XCTUnwrap(model.section?.cards("shop").first)
    }

    func testTheMoveIsReadThenConfirmedAsItWasRead() async throws {
        let symphony = Symphony()
        let model = model(symphony)
        await model.read()
        let environment = try XCTUnwrap(model.section?.environments(of: "shop").first)
        XCTAssertEqual(model.section?.moveTargets(environment).map(\.label), [HostLabel("sites", system: .linux)], "every host but its own")
        XCTAssertTrue(try row(model).movable)

        await model.openMove(production)
        XCTAssertEqual(model.moveSheet?.title, "Move production")
        XCTAssertEqual(model.moveSheet?.confirmTitle, "Move to sites")
        let plan = try XCTUnwrap(model.moveSheet?.plan)
        XCTAssertEqual(plan.lines.map(\.label), ["Data copied", "Down for maintenance", "Old copy"])
        XCTAssertEqual(plan.lines.map(\.value), ["Postgres 48 MB, Redis", "about 2 min", "kept on apps until you remove it"])
        let read = try XCTUnwrap(symphony.requests.last?.url)
        XCTAssertEqual(read.path, "/api/v1/control/infrastructure/environments/env_01M8X6R/move")
        XCTAssertEqual(read.query, "host_id=hst_01M8X6G")

        await model.confirmMove()
        XCTAssertNil(model.moveSheet)
        XCTAssertEqual(symphony.sent("POST move"), ["host_id": "hst_01M8X6G", "confirmed": "d1", "by": "someone"])
    }

    func testWhatIsInTheWayIsSaidAndAnotherHostIsReadAgain() async throws {
        let symphony = Symphony()
        symphony.answers["GET move"] = (200, Self.plan.replacingOccurrences(of: #""blocked":[]"#, with: #""blocked":["sites is silent."]"#))
        let model = model(symphony)
        await model.read()
        await model.openMove(production)
        XCTAssertEqual(model.moveSheet?.phase, .refused(["sites is silent."]))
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
        symphony.move = #"{"id":"mov_1","state":"running","from":"apps","to":"sites","can_stop":true,"saving":true}"#
        symphony.status = "applying"
        await model.read()
        XCTAssertNil(model.moveSheet)
    }

    func testAMoveShowsItsStepsWhetherTheSiteSavesAndCanBeStopped() async throws {
        let symphony = Symphony()
        let model = model(symphony)
        symphony.status = "applying"
        let running = { (more: String) in
            #"{"id":"mov_1","state":"running","from":"apps","to":"sites","steps":[{"title":"Stop the site and show a maintenance page","state":"current","seconds":null}],\#(more)}"#
        }
        symphony.move = running(#""can_stop":true,"saving":true"#)
        await model.read()
        XCTAssertEqual(try row(model).serving, .version(hash: "8cfc666", behind: 3), "it serves until it is stopped")
        XCTAssertFalse(try row(model).movable)
        XCTAssertEqual(try row(model).editReason, "It is moving")
        XCTAssertEqual(try row(model).removeReason, "It is moving")
        XCTAssertNil(try XCTUnwrap(model.section).latestOffer(environment(model), detail: EnvironmentDetail.decode(RepoInfrastructureTests.data("environment/one"))))

        symphony.move = running(#""can_stop":true,"saving":false"#)
        await model.read()
        XCTAssertEqual(try row(model).serving, .word("Down for maintenance"))
        XCTAssertEqual(try row(model).status, .working, "a move under way asks nothing of a person")
        XCTAssertEqual(try attention(model), [])
        XCTAssertEqual(try progress(model)?.title, "Moving to sites")
        XCTAssertEqual(try progress(model)?.steps.map(\.state), [.current])
        XCTAssertEqual(try progress(model)?.retry, .stopMove)

        // Every service of the site stops for as long as it is down for maintenance, which is no trouble of its own:
        // its host says them paused.
        var paused = try environment(model)
        paused.health = ["api": "paused", "worker": "paused", "site": "paused"]
        XCTAssertEqual(paused.unwell, [])
        var detail = try XCTUnwrap(EnvironmentDetail.decode(RepoInfrastructureTests.data("environment/one")))
        for place in detail.services.indices { detail.services[place].health = "paused" }
        XCTAssertEqual(Set(try XCTUnwrap(model.section).serviceRows(detail.services, of: paused).map(\.status)), [.idle])

        symphony.answers["POST stop"] = (422, #"{"error":{"code":"cannot_move","message":"The site is on its new host already."}}"#)
        await model.stopMove("mov_1")
        XCTAssertEqual(model.stopRefusal, "The site is on its new host already.")
        symphony.answers["POST stop"] = nil
        symphony.move = running(#""can_stop":false,"stopping":true,"saving":false"#)
        await model.stopMove("mov_1")
        XCTAssertNil(model.stopRefusal)
        XCTAssertEqual(symphony.sent("POST stop"), ["by": "someone"])
        XCTAssertEqual(try progress(model)?.title, "Stopping the move to sites")
        XCTAssertNil(try progress(model)?.retry, "it is stopped once")
    }

    func testAFailedMoveLeavesTheSiteLiveAndDeployable() async throws {
        let symphony = Symphony()
        let model = model(symphony)
        await model.read()
        let last = try XCTUnwrap(model.section?.environments(of: "shop").first?.deploy?.id)
        symphony.status = "failed"
        symphony.move = #"{"id":"mov_1","state":"failed","from":"apps","to":"sites","deploy_id":"\#(last)","saving":true}"#
        await model.read()
        XCTAssertEqual(try progress(model)?.title, "Not moved to sites")
        XCTAssertNil(try progress(model)?.retry, "the version that serves is not deployed again for it")
        XCTAssertTrue(try row(model).movable)
        var changed = try environment(model)
        changed.changesWaiting = true
        changed.deployableCommit = changed.deploy?.commit
        XCTAssertEqual(try XCTUnwrap(model.section).latestOffer(changed, detail: EnvironmentDetail.decode(RepoInfrastructureTests.data("environment/one")))?.primary, true, "what was saved can still be deployed")

        // A deploy that failed after it is what is told.
        symphony.move = symphony.move.replacingOccurrences(of: last, with: "dep_before")
        await model.read()
        XCTAssertEqual(try progress(model)?.title.hasPrefix("Could not deploy"), true)
    }

    func testTheOldCopyIsRemovedOnlyOnceConfirmed() async throws {
        let symphony = Symphony()
        let model = model(symphony)
        let moved = { (copy: String) in #"{"id":"mov_1","state":"done","from":"apps","to":"sites","saving":true,"old_copy":"\#(copy)"}"# }
        symphony.move = moved("kept")
        await model.read()
        XCTAssertEqual(try attention(model).map(\.sentence), ["The old copy of the data is still on apps"])

        model.askRemoveOldCopy(production)
        XCTAssertEqual(model.oldCopySheet?.title, "Remove the old copy on apps?")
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
        XCTAssertEqual(symphony.sent("POST remove_old_copy"), ["confirmed": "shop production", "by": "someone"])
        XCTAssertEqual(try attention(model), [.init(status: .working, sentence: "Removing the old copy of the data from apps")])
        model.askRemoveOldCopy(production)
        XCTAssertNil(model.oldCopySheet, "it goes already")

        symphony.move = moved("removed")
        await model.read()
        XCTAssertEqual(try attention(model), [])
    }

    func testSizesAndTimesAreRoundedForAPerson() {
        let plan = InfrastructureMovePlan(
            from: "apps", to: "sites", steps: [], savingOffSeconds: 60,
            data: [.init(service: "postgres", bytes: 50_331_648), .init(service: "file-storage", bytes: 1_288_490_189)], digest: "d"
        )
        XCTAssertEqual(plan.lines.first?.value, "Postgres 48 MB, File storage 1.2 GB")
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
