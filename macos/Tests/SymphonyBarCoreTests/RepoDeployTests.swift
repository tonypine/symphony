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
        var fails: [String: URLError.Code] = [:]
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
                    if let code = symphony.fails[name] { throw URLError(code) }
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
        ])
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
        XCTAssertEqual(body, ["commit": plan.commit, "by": "someone", "revision_id": "enr_01M8X6S", "live_id": "dep_01M8X7B"], "what the plan was read with goes along")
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
            live: .init(commit: nil, title: nil, memoryMB: 512), commits: ["one", "two"], commitCount: 9, migrations: ["1.sql", "2.sql", "3.sql"], memoryMB: 1024
        )
        XCTAssertEqual(later.lines.map(\.value), ["put up by hand", "New · b81e6f2", "API", "Mailer", "1.sql and 2 more", "512 MB → 1 GB", "a.br → b.br"])
        XCTAssertEqual(later.commitLines, ["one", "two", "and 7 more"])

        // Only its settings change: one version is said.
        let same = InfrastructureDeployPlan(commit: "b81e6f24c09d", title: "New", changes: [], live: .init(commit: "b81e6f24c09d", title: "New", memoryMB: 512), migrations: [], memoryMB: 512)
        XCTAssertEqual(same.lines.map(\.label), ["Version", "Migrations"])
        XCTAssertEqual(same.lines.last?.value, "none new")
    }

    /// A site put up by hand, as Symphony answers it once it took it over: no commit, no title, no steps, its images
    /// named by tag.
    func testASiteTakenOverIsLiveWithNoVersionAndItsFirstDeploysPlanSaysSo() async throws {
        let adopted = #"{"id":"dep_1","kind":"adopted","commit":null,"title":null,"state":"live","steps":[],"cause":null,"output":null,"migration_output":null,"migration":null,"changes":[],"address":"shop.example.com","services":["site","postgres"],"images":[{"service":"site","digest":"registry.example.com/shop/site:manual-1"}],"finished_at":"2026-12-03T05:15:00Z"}"#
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

        symphony.answers["plan"] = (200, #"{"plan":{"commit":"b81e6f24c09d","title":"Publish decrees from the API","live":{"id":"dep_1","commit":null,"title":null,"memory_mb":3072},"commits":null,"migrations":null,"memory_mb":2432,"migration":"bin/migrate up","address":"shop.example.com","changes":[{"what":"api","from":"registry.example.com/shop/api:manual-1","to":"d4a96f1370be"},{"what":"site","from":"registry.example.com/shop/site:manual-1","to":"51c8e07d93ab"},{"what":"migration","from":null,"to":"bin/migrate up"}]}}"#)
        await model.openDeploy(production)
        let plan = try XCTUnwrap(model.deploySheet?.plan)
        XCTAssertEqual(plan.lines.map(\.label), ["Live now", "New version", "Commits in between", "Services", "Migrations", "Memory"])
        XCTAssertEqual(plan.lines.map(\.value), ["put up by hand", "Publish decrees from the API · b81e6f2", "not known", "API and Site", "those not run yet", "3 GB → 2.4 GB"])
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
        XCTAssertFalse(left.deployFirst)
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

    /// The plan as Symphony's own code writes it (`SymphonyElixirWeb.DeploysApiTest`).
    func testAPlanOfSymphonysReadsWholeWithEveryCommitThatWouldBeDeployed() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let written = try String(contentsOf: root.appendingPathComponent("test/fixtures/api/infrastructure_deploy_plan.json"), encoding: .utf8)
        let plan = try XCTUnwrap(InfrastructureDeployPlan.decode(Data("{\"plan\":\(written)}".utf8)))
        XCTAssertEqual(plan.lines.map(\.value), ["Show the agenda by week · 1111111", "Publish decrees · 2222222", "API and Site", "0002_decrees.sql"])
        XCTAssertEqual(plan.commitLines, ["Sort decrees by date", "Show a decree's number"])
        XCTAssertEqual([plan.live?.id, plan.revisionID], ["dep_live", "enr_plan"])
        XCTAssertNil(plan.unread)
    }

    /// Symphony's clone no longer holds the live version: what is in between is not known, which is not "none".
    func testAPlanSaysThatTheCommitsInBetweenAreNotKnown() throws {
        let lines = { (live: String, commits: String) throws -> [InfrastructureDeployPlan.Line] in
            let body = #"{"plan":{"commit":"b81e6f2","title":"New","live":\#(live),"commits":\#(commits),"migrations":null,"changes":[]}}"#
            return try XCTUnwrap(InfrastructureDeployPlan.decode(Data(body.utf8))).lines
        }
        let live = #"{"id":"d","commit":"3f9c1d7","title":"Old","memory_mb":null}"#
        XCTAssertEqual(try lines(live, "null").first { $0.label == "Commits in between" }?.value, "not known")
        XCTAssertNil(try lines(live, #"{"titles":[],"count":0}"#).first { $0.label == "Commits in between" })
        XCTAssertNil(try lines("null", "null").first { $0.label == "Commits in between" }, "nothing is live to compare with")
    }

    func testAPlanSaysWhenItIsNotOfTheNewestCommit() throws {
        let body = { (at: String) in Data(#"{"plan":{"commit":"b81e6f2","title":"x","unread":{"error":"no route","fetched_at":\#(at)}}}"#.utf8) }
        let now = ISO8601DateFormatter().date(from: "2026-12-03T06:15:00Z")!
        let dated = try XCTUnwrap(InfrastructureDeployPlan.decode(body(#""2026-12-03T06:05:00+00:00""#)))
        XCTAssertEqual(dated.unread?.sentence(now: now), "The newest commit could not be read (no route): this is the newest Symphony has, from 10 min ago.")
        let undated = try XCTUnwrap(InfrastructureDeployPlan.decode(body("null")))
        XCTAssertEqual(undated.unread?.sentence(now: now), "The newest commit could not be read (no route): this is the newest Symphony has.")
    }

    /// Symphony may have started it: the sheet says it does not know until the environment's own line shows another deploy.
    func testADeployWithNoAnswerIsNotSaidRefusedAndItsEnvironmentSettlesIt() async throws {
        let symphony = Symphony()
        let model = model(symphony)
        await model.read()
        await model.openDeploy(production)
        let plan = try XCTUnwrap(model.deploySheet?.plan)
        symphony.fails["deploy"] = .timedOut
        await model.confirmDeploy()
        XCTAssertEqual(model.deploySheet?.phase, .unanswered(plan))
        await model.read()
        XCTAssertEqual(model.deploySheet?.phase, .unanswered(plan), "the last deploy is still the one of before")
        let path = Self.fixture.appendingPathComponent("repos-infrastructure-provisioning/api/v1/infrastructure/environments.json")
        symphony.answers["environments"] = (200, try String(contentsOf: path, encoding: .utf8))
        await model.read()
        XCTAssertNil(model.deploySheet)
        XCTAssertEqual(model.section?.rows("mayor-profile").first?.notes.count, 1, "its steps say it")

        // An error page of something in between is no answer either; a Symphony that isn't there never had it.
        symphony.answers["environments"] = nil
        await model.read()
        for (status, fails) in [(502, nil), (200, URLError.Code.cannotConnectToHost)] as [(Int, URLError.Code?)] {
            (symphony.fails["deploy"], symphony.answers["deploy"]) = (fails, status == 200 ? nil : (status, "<html>"))
            await model.openDeploy(production)
            await model.confirmDeploy()
            if fails == nil {
                XCTAssertEqual(model.deploySheet?.phase, .unanswered(plan))
            } else if case .refused = model.deploySheet?.phase {} else {
                XCTFail("\(String(describing: model.deploySheet?.phase))")
            }
        }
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
