import XCTest
@testable import SymphonyBarCore

/// Deploy on the Repos page's Infrastructure section: the plan before it, the deploy, and the section read again at
/// Symphony's notices, on the answers the fixture QA walks gives.
@MainActor
final class RepoDeployTests: XCTestCase {
    private static let fixture = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/director-app", isDirectory: true)

    private final class Symphony {
        var requests: [URLRequest] = []
        var answers: [String: (Int, String)] = [:]
        /// Runs before a request is answered.
        var before: (String) async -> Void = { _ in }
    }

    private let production = "env_01M8X6R"

    private func model(_ symphony: Symphony) -> RepoInfrastructureModel {
        RepoInfrastructureModel(
            api: InfrastructureAPI(
                endpoint: { InfrastructureEndpoint(base: APIFixtures.baseURL, token: "control") },
                transport: { request in
                    let path = request.url!.path
                    symphony.requests.append(request)
                    await symphony.before(path)
                    let name = (path as NSString).lastPathComponent
                    let answer = { (status: Int, body: Data) in
                        (body, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)! as URLResponse)
                    }
                    if let (status, body) = symphony.answers[name] { return answer(status, Data(body.utf8)) }
                    if name == "deploy" { return answer(200, Data("{}".utf8)) }
                    let file = String(path.drop { $0 == "/" }) + ".json"
                    let own = Self.fixture.appendingPathComponent("repos-infrastructure/\(file)")
                    let base = Self.fixture.appendingPathComponent("_base/\(file)")
                    return answer(200, try Data(contentsOf: FileManager.default.fileExists(atPath: own.path) ? own : base))
                }
            ),
            now: { ISO8601DateFormatter().date(from: "2026-12-03T06:15:00Z")! }, person: { "someone" }
        )
    }

    func testDeployShowsThePlanThenSendsThatCommitAndReadsTheSectionAgain() async throws {
        let symphony = Symphony()
        let model = model(symphony)
        await model.read()
        await model.openDeploy(production)

        let plan = try XCTUnwrap(model.deploySheet?.plan)
        XCTAssertEqual(model.deploySheet?.title, "Deploy production")
        XCTAssertEqual(plan.lines.map(\.label), ["Version", "API", "Site", "Worker", "Migration"])
        XCTAssertEqual(plan.lines[0].value, "Publish decrees from the API · b81e6f2")
        XCTAssertEqual(plan.lines[1].value, "51c8e07d93ab → d4a96f1370be")
        XCTAssertEqual(plan.lines[4].value, "node dist/migrate.js")
        let read = try XCTUnwrap(symphony.requests.last)
        XCTAssertEqual(read.httpMethod, "GET")
        XCTAssertNil(read.httpBody)
        XCTAssertEqual(read.value(forHTTPHeaderField: "Authorization"), "Bearer control")

        symphony.requests = []
        await model.confirmDeploy()
        XCTAssertNil(model.deploySheet)
        let sent = symphony.requests[0]
        XCTAssertEqual(sent.url?.path, "/api/v1/control/infrastructure/environments/env_01M8X6R/deploy")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(sent.httpBody)) as? [String: String])
        XCTAssertEqual(body, ["commit": plan.commit, "by": "someone"])
        XCTAssertEqual(symphony.requests.count, 4, "then the section's three reads")
    }

    func testWhatIsNewIsSaidAsNewAndWhatGoesAsRemoved() {
        let plan = InfrastructureDeployPlan(commit: "b81e6f24c09d", title: nil, changes: [
            InfrastructureChange(what: "postgres", from: nil, to: "started"), InfrastructureChange(what: "mailer", from: "aa", to: nil),
        ])
        XCTAssertEqual(plan.lines.map(\.label), ["Version", "Postgres", "Mailer"])
        XCTAssertEqual(plan.lines.map(\.value), ["b81e6f2", "new", "removed"])
    }

    func testARefusalSaysEachReasonAtThePlanAndAtTheDeploy() async {
        let symphony = Symphony()
        let model = model(symphony)
        await model.read()
        symphony.answers["plan"] = (422, #"{"error":{"code":"cannot_deploy","message":"No image for api.\nSymphony has no image pull credential."}}"#)
        await model.openDeploy(production)
        XCTAssertEqual(model.deploySheet?.phase, .refused(["No image for api.", "Symphony has no image pull credential."]))
        await model.confirmDeploy()
        XCTAssertFalse(symphony.requests.contains { $0.httpMethod == "POST" }, "a refused plan deploys nothing")

        symphony.answers["plan"] = (200, "{}")
        await model.openDeploy(production)
        XCTAssertEqual(model.deploySheet?.phase, .refused(["Symphony's plan couldn't be read."]))

        symphony.answers["plan"] = nil
        symphony.answers["deploy"] = (409, #"{"error":{"code":"deploy_running","message":"A deploy runs on br-se1-a."}}"#)
        await model.openDeploy(production)
        await model.confirmDeploy()
        XCTAssertEqual(model.deploySheet?.phase, .refused(["A deploy runs on br-se1-a."]))
        model.dismissDeploy()
        XCTAssertNil(model.deploySheet)
    }

    func testAPlanThatAnswersAfterItsSheetClosedOpensNothing() async {
        let symphony = Symphony()
        let model = model(symphony)
        await model.read()
        symphony.before = { path in if path.hasSuffix("plan") { await MainActor.run { model.dismissDeploy() } } }
        await model.openDeploy(production)
        XCTAssertNil(model.deploySheet)
    }

    func testTheSectionReadsAgainAtSymphonysNoticesWhileItShows() async {
        let symphony = Symphony()
        let model = model(symphony)
        let step = EventStreamNotice(repoKey: nil, issueId: "infrastructure", issueIdentifier: nil, eventId: "1", type: "infrastructure.deploy_step", at: nil)
        XCTAssertNil(model.noticed(step), "nothing reads before it shows")
        await model.appeared()
        XCTAssertEqual(symphony.requests.count, 3)
        await model.noticed(step)?.value
        XCTAssertEqual(symphony.requests.count, 6)
        symphony.before = { _ in
            guard symphony.requests.count == 7 else { return }
            await MainActor.run { XCTAssertNil(model.noticed(step), "a notice during a read starts no second one beside it") }
        }
        await model.noticed(step)?.value
        XCTAssertEqual(symphony.requests.count, 12, "it has it read once more")
        await model.channelChanged(.connected)?.value
        XCTAssertEqual(symphony.requests.count, 15)
        model.disappeared()
        XCTAssertNil(model.noticed(step))
    }

    func testALiveEnvironmentSaysWhatIsStillRefusedAfterItsDeploy() {
        let environment = { (status: String, cause: String?) in
            InfrastructureEnvironment(id: status, repositoryID: "shop", name: status, hostID: nil, currentRevisionID: nil, appliedRevisionID: nil, status: status, cause: cause)
        }
        let section = { (environments: [InfrastructureEnvironment]) in
            RepoInfrastructure(
                providers: InfrastructureProviders.decode(Data(#"{"providers": [], "domain_providers": []}"#.utf8))!, hosts: InfrastructureHosts.decode(Data(#"{"hosts": []}"#.utf8))!, environments: InfrastructureEnvironments(environments: environments), now: Date()
            )
        }
        XCTAssertNil(section([environment("live", nil)]).failure("shop"))
        let refused = section([environment("live", "The old address is not removed yet.")])
        XCTAssertEqual(refused.failure("shop")?.cause, "The old address is not removed yet.")
        XCTAssertEqual(section([environment("live", "x"), environment("failed", nil)]).failure("shop")?.cause, "The deploy failed.", "a failure first")
    }
}
