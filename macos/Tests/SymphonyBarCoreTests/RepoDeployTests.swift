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
        XCTAssertEqual(plan.lines.map(\.label), ["Live now", "New version", "Services", "Migrations"])
        XCTAssertEqual(plan.lines.map(\.value), [
            "Show the mayor's agenda by week · 3f9c1d7", "Publish decrees from the API · b81e6f2", "API, Site and Worker", "0007_decrees.sql",
        ])
        XCTAssertEqual(plan.commitLines, [
            "Sort decrees by their date of publication", "Keep the agenda's week when a filter changes", "Show a decree's number in the search",
        ], "the new version's own is said once")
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

    func testAPlanSaysOnlyWhatTheDeployChanges() {
        let change = InfrastructureChange.init(what:from:to:)
        let first = InfrastructureDeployPlan(
            commit: "b81e6f24c09d", title: nil, changes: [change("postgres", nil, "started"), change("migration", nil, "migrate"), change("address", nil, "a.br")], memoryMB: 1536
        )
        XCTAssertEqual(first.lines.map(\.label), ["Version", "Services", "Migrations", "Memory", "Address"])
        XCTAssertEqual(first.lines.map(\.value), ["b81e6f2", "Postgres", "those not run yet", "1.5 GB", "a.br"], "that they run is said where their files are not known")
        XCTAssertEqual(first.commitLines, [])

        let later = InfrastructureDeployPlan(
            commit: "b81e6f24c09d", title: "New", changes: [change("api", "aa", "bb"), change("mailer", "aa", nil), change("address", "a.br", "b.br")],
            from: .init(commit: nil, title: nil, memoryMB: 512), commits: ["one", "two"], commitCount: 9, migrations: ["1.sql", "2.sql", "3.sql"], memoryMB: 1024
        )
        XCTAssertEqual(later.lines.map(\.value), ["put up by hand", "New · b81e6f2", "API", "Mailer", "1.sql and 2 more", "512 MB → 1 GB", "a.br → b.br"])
        XCTAssertEqual(later.commitLines, ["two", "and 7 more"])

        // Only its settings change: one version is said.
        let same = InfrastructureDeployPlan(commit: "b81e6f24c09d", title: "New", changes: [], from: .init(commit: "b81e6f24c09d", title: "New", memoryMB: 512), migrations: [], memoryMB: 512)
        XCTAssertEqual(same.lines.map(\.label), ["Version", "Migrations"])
        XCTAssertEqual(same.lines.last?.value, "none new")
    }

    /// A site put up by hand, as Symphony answers it once it took it over: no commit, no title, no steps, its images
    /// named by tag.
    func testASiteTakenOverIsLiveWithNoVersionAndItsFirstDeploysPlanSaysSo() async throws {
        let adopted = #"{"id":"dep_1","kind":"adopted","commit":null,"title":null,"state":"live","steps":[],"cause":null,"output":null,"migration_output":null,"migration":null,"changes":[],"address":"shop.example.com","images":[{"service":"site","digest":"registry.example.com/shop/site:manual-1"}],"finished_at":"2026-12-03T05:15:00Z"}"#
        let environment = { (status: String, live: String, adoption: String, cause: String) in
            #"{"environments":[{"id":"env_01M8X6R","repository_id":"shop","name":"production","host_id":"hst_1","current_revision_id":"enr_1","applied_revision_id":"enr_1","status":"\#(status)","steps":null,"cause":\#(cause),"updated_at":"2026-12-03T05:15:00Z","current_revision":{"id":"enr_1","number":1,"services":{"site":{},"postgres":{}},"domain":{"name":"shop.example.com","proxied":true}},"health":{"site":"healthy","postgres":"healthy"},"live":\#(live),"deploy":null,"adoption":\#(adoption)}]}"#
        }
        let symphony = Symphony()
        let model = model(symphony)
        let read = { (body: String) async throws -> RepoInfrastructure in
            symphony.answers["environments"] = (200, body)
            await model.read()
            return try XCTUnwrap(model.section)
        }

        let live = try await read(environment("live", adopted, "null", "null"))
        XCTAssertEqual(live.situation("shop")?.word, "Live")
        XCTAssertNil(live.situation("shop")?.age, "it served before Symphony took it over")
        let row = try XCTUnwrap(live.rows("shop").first)
        XCTAssertEqual([row.state, row.versionedState, row.deployTitle], ["Live", "Live", "Deploy…"])
        XCTAssertEqual(row.status, .done)
        XCTAssertFalse(row.deployFirst)
        XCTAssertEqual(row.notes, [])
        let featured = try XCTUnwrap(live.featured("shop"))
        XCTAssertEqual(live.whereRows(featured).first, RepoInfrastructure.WhereRow(label: "Version", value: "put up by hand", detail: nil, mono: false, status: nil))
        XCTAssertEqual(live.health(featured).count, 2)

        symphony.answers["plan"] = (200, #"{"plan":{"commit":"b81e6f24c09d","title":"Publish decrees from the API","from":{"commit":null,"title":null,"memory_mb":3072},"commits":{"titles":[],"count":0},"migrations":null,"memory_mb":2432,"migration":"bin/migrate up","address":"shop.example.com","changes":[{"what":"api","from":"registry.example.com/shop/api:manual-1","to":"d4a96f1370be"},{"what":"site","from":"registry.example.com/shop/site:manual-1","to":"51c8e07d93ab"},{"what":"migration","from":null,"to":"bin/migrate up"}]}}"#)
        await model.openDeploy(production)
        let plan = try XCTUnwrap(model.deploySheet?.plan)
        XCTAssertEqual(plan.lines.map(\.label), ["Live now", "New version", "Services", "Migrations", "Memory"])
        XCTAssertEqual(plan.lines.map(\.value), ["put up by hand", "Publish decrees from the API · b81e6f2", "API and Site", "those not run yet", "3 GB → 2.4 GB"])
        XCTAssertEqual(plan.commitLines, [])

        // Being taken over, and refused: neither is a deploy.
        let going = try await read(environment("applying", "null", #""running""#, "null"))
        XCTAssertEqual(going.situation("shop")?.word, "Taking over")
        XCTAssertEqual(going.rows("shop").map(\.state), ["Taking over"])
        XCTAssertEqual(going.rows("shop").map(\.deployTitle), [nil])
        let refused = try await read(environment("failed", "null", #""failed""#, #""The host is not connected.""#))
        XCTAssertNil(refused.situation("shop"), "the site serves as it did")
        let left = try XCTUnwrap(refused.rows("shop").first)
        XCTAssertEqual([left.state, left.deployTitle], ["Not deployed yet", "Deploy…"])
        XCTAssertEqual(left.notes, [.failed(title: "The site put up by hand was not taken over", age: "1 h ago", steps: [], cause: "The host is not connected.", output: nil)])
    }

    func testARefusalSaysEachReasonWithWhereItIsPutRight() async {
        let symphony = Symphony()
        let model = model(symphony)
        await model.read()
        let refusal = #"{"error":{"code":"cannot_deploy","message":"x","problems":[{"message":"No image.","fix":null},{"message":"Add one in Settings.","fix":"settings"},{"message":"Turn it on.","fix":"environment"},{"message":"Later.","fix":"elsewhere"}]}}"#
        symphony.answers["plan"] = (422, refusal)
        await model.openDeploy(production)
        XCTAssertEqual(model.deploySheet?.phase, .refused([
            InfrastructureProblem("No image."), InfrastructureProblem("Add one in Settings.", fix: .settings),
            InfrastructureProblem("Turn it on.", fix: .environment), InfrastructureProblem("Later."),
        ]))
        XCTAssertEqual([InfrastructureProblem.Fix.settings.title, InfrastructureProblem.Fix.environment.title], ["Open Settings…", "Edit…"])
        await model.confirmDeploy()
        XCTAssertFalse(symphony.requests.contains { $0.httpMethod == "POST" }, "a refused plan deploys nothing")

        symphony.answers["plan"] = (200, "{}")
        await model.openDeploy(production)
        XCTAssertEqual(model.deploySheet?.phase, .refused([InfrastructureProblem("Symphony's plan couldn't be read.")]))

        symphony.answers["plan"] = nil
        symphony.answers["deploy"] = (409, #"{"error":{"code":"deploy_running","message":"A deploy runs on br-se1-a."}}"#)
        await model.openDeploy(production)
        await model.confirmDeploy()
        XCTAssertEqual(model.deploySheet?.phase, .refused([InfrastructureProblem("A deploy runs on br-se1-a.")]))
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
}
