import XCTest
@testable import SymphonyBarCore

/// The section's questions to Symphony and what it does with the answers, on the fixture QA walks.
@MainActor
final class RepoInfrastructureModelTests: XCTestCase {
    private static let fixture = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/director-app", isDirectory: true)

    private final class Symphony {
        var requests: [URLRequest] = []
        /// An answer by the last part of its path, in place of the fixture's.
        var answers: [String: (Int, Data)] = [:]
        var fails: [String: URLError.Code] = [:]
        /// Runs before a request is answered.
        var before: (URLRequest) async -> Void = { _ in }
        /// The waits asked for, and whether they end.
        var waits: [Duration] = []

        func sent(_ name: String) -> [URLRequest] { requests.filter { $0.url!.lastPathComponent == name } }

        func body(_ name: String) -> [String: Any]? {
            sent(name).last?.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        }
    }

    private let production = "env_01M8X6R"
    private let preview = "env_01M8X6T"

    private func model(_ symphony: Symphony, fixture: String = "repos-infrastructure", copy: @escaping (String) -> Void = { _ in }) -> RepoInfrastructureModel {
        RepoInfrastructureModel(
            api: InfrastructureAPI(
                endpoint: { InfrastructureEndpoint(base: APIFixtures.baseURL, token: "control") },
                transport: { request in
                    let path = request.url!.path
                    symphony.requests.append(request)
                    await symphony.before(request)
                    let name = (path as NSString).lastPathComponent
                    let answer = { (status: Int, body: Data) in
                        (body, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)! as URLResponse)
                    }
                    if let code = symphony.fails[name] { throw URLError(code) }
                    if let (status, body) = symphony.answers[name] { return answer(status, body) }
                    if name == "deploy" || name == "remove" || name == "variables" { return answer(200, Data("{}".utf8)) }
                    let file = String(path.drop { $0 == "/" })
                    let query = request.url!.query.map { ".\($0)" } ?? ""
                    let candidates = ["\(fixture)/\(file)\(query)", "\(fixture)/\(file)", "_base/\(file)"]
                        .map { Self.fixture.appendingPathComponent("\($0).json") }
                    let found = candidates.first { FileManager.default.fileExists(atPath: $0.path) }
                    return answer(200, try Data(contentsOf: XCTUnwrap(found, path)))
                }
            ),
            now: { ISO8601DateFormatter().date(from: "2026-12-17T23:24:00Z")! }, person: { "someone" }, copy: copy, sleep: { symphony.waits.append($0) }
        )
    }

    private func shown(_ symphony: Symphony, fixture: String = "repos-infrastructure", copy: @escaping (String) -> Void = { _ in }) async -> RepoInfrastructureModel {
        let model = model(symphony, fixture: fixture, copy: copy)
        await model.show(repository: "shop")
        await model.read()
        await model.openEnvironment(production)
        return model
    }

    private func refusal(_ message: String) -> (Int, Data) {
        (409, Data(#"{"error":{"code":"infrastructure_refused","message":"\#(message)"}}"#.utf8))
    }

    // MARK: Reads

    func testACardOpensItsEnvironmentAndAnotherRepositoryClosesIt() async {
        let symphony = Symphony()
        let model = model(symphony, fixture: "repos-infrastructure-provisioning")
        await model.show(repository: "shop")
        await model.read()
        XCTAssertNil(model.environment, "the cards show first")
        XCTAssertNil(model.detail)
        XCTAssertEqual(symphony.sent(production).count, 1, "its page is read before anyone opens it")
        await model.openEnvironment(production)
        XCTAssertEqual(model.detail?.environmentID, production)
        model.show(tab: .metrics)
        await model.openEnvironment(preview)
        XCTAssertEqual(model.detail?.environmentID, preview)
        XCTAssertEqual(model.tab, .releases, "each opens on what it needs first")
        model.closeEnvironment()
        XCTAssertNil(model.environment)
        XCTAssertNil(model.detail)
        await model.openEnvironment(preview)
        await model.show(repository: "docs-site")
        await model.show(repository: "shop")
        XCTAssertNil(model.environment)
    }

    func testAPageOpensOnWhatWasReadAndReadsAgain() async {
        let symphony = Symphony()
        let model = model(symphony)
        await model.show(repository: "shop")
        await model.read()
        var shown: [String?] = []
        symphony.before = { [weak model] request in
            if request.url!.lastPathComponent.hasPrefix("env_") { shown.append(model?.detail?.environmentID) }
        }
        await model.openEnvironment(production)
        model.closeEnvironment()
        await model.openEnvironment(production)
        XCTAssertEqual(shown, [production, production], "its rows show while they are read again")
    }

    func testAFailedBuildIsRunAgainAndARefusalStaysWithItsVersion() async throws {
        let symphony = Symphony()
        let model = await shown(symphony)
        symphony.answers["rerun"] = (200, Data(#"{"ok":true}"#.utf8))
        let reads = symphony.sent(production).count
        await model.rerunVersion("8d7e96c")
        XCTAssertEqual(symphony.sent("rerun").last?.url?.path, "/api/v1/control/infrastructure/environments/\(production)/versions/8d7e96c/rerun")
        XCTAssertEqual(symphony.sent("rerun").last?.httpMethod, "POST")
        XCTAssertEqual(symphony.body("rerun")?["by"] as? String, "someone")
        XCTAssertEqual(symphony.sent(production).count, reads + 1, "the row reads as building at once")
        XCTAssertTrue(model.rerunProblems.isEmpty)
        let refused = refusal("GitHub refused: This workflow run cannot be retried")
        symphony.answers["rerun"] = refused
        symphony.before = { [weak model] request in
            guard request.url!.lastPathComponent == "rerun" else { return }
            XCTAssertEqual(model?.rerunning, "8d7e96c")
            await model?.rerunVersion("785e85d")
        }
        await model.rerunVersion("8d7e96c")
        XCTAssertEqual(symphony.sent("rerun").count, 2, "one is asked at a time")
        XCTAssertNil(model.rerunning)
        XCTAssertTrue(try XCTUnwrap(model.rerunProblems["8d7e96c"]).contains("GitHub refused: This workflow run cannot be retried"))
    }

    func testAnEnvironmentThatWasRemovedCloses() async throws {
        let symphony = Symphony()
        let model = await shown(symphony)
        symphony.answers["environments"] = (200, try RepoInfrastructureTests.data("environments/none"))
        await model.read()
        XCTAssertNil(model.environment)
        XCTAssertNil(model.detail)
        await model.openEnvironment(production)
        XCTAssertNil(model.environment)
    }

    func testAFailedReadSaysWhyAndShowsNoEarlierOne() async {
        let symphony = Symphony()
        let model = await shown(symphony)
        XCTAssertNotNil(model.section)
        symphony.fails["environments"] = .cannotConnectToHost
        await model.read()
        XCTAssertNil(model.section)
        XCTAssertEqual(model.readError, .unreachable)
        symphony.fails = [production: .timedOut]
        await model.read()
        XCTAssertNotNil(model.section)
        XCTAssertNil(model.detail)
        XCTAssertEqual(model.detailError, .unreachable)
    }

    func testTheSectionReadsAgainAtSymphonysNoticesWhileItShows() async {
        let symphony = Symphony()
        let model = model(symphony)
        let step = EventStreamNotice(repoKey: nil, issueId: "infrastructure", issueIdentifier: nil, eventId: "1", type: "infrastructure.deploy_step", at: nil)
        await model.show(repository: "shop")
        XCTAssertNil(model.noticed(step), "nothing reads before it shows")
        await model.appeared()
        XCTAssertEqual(symphony.requests.map(\.url!.lastPathComponent).sorted(), [production, "environments", "hosts"])
        await model.openEnvironment(production)
        await model.noticed(step)?.value
        XCTAssertEqual(symphony.sent("environments").count, 2)
        XCTAssertEqual(symphony.sent(production).count, 3, "the one that is open is read with it")
        await model.channelChanged(.connected)?.value
        XCTAssertEqual(symphony.sent("environments").count, 3)
        model.disappeared()
        XCTAssertNil(model.noticed(step))
    }

    // MARK: Deploy

    func testDeploySendsThePlanThatWasReadAndClosesItsSheet() async throws {
        let symphony = Symphony()
        let model = await shown(symphony)
        let latest = try XCTUnwrap(model.environment?.latestCommit)
        await model.openDeploy(production, commit: latest)
        let sheet = try XCTUnwrap(model.deploySheet)
        XCTAssertEqual(sheet.title, "Deploy to production")
        XCTAssertEqual(sheet.live?.version?.hash, "8cfc666")
        XCTAssertEqual(sheet.database?.files, ["0004_reviews.sql"])
        XCTAssertEqual(sheet.plan?.commits.map(\.hash), ["c749c2d", "785e85d", "8d7e96c"])
        XCTAssertEqual(sheet.choices.map { EnvironmentVersion.shortHash($0.commit) }, ["c749c2d", "785e85d", "f5dd43f", "708e03c"])
        await model.confirmDeploy()
        XCTAssertNil(model.deploySheet)
        let body = try XCTUnwrap(symphony.body("deploy"))
        XCTAssertEqual(body["commit"] as? String, latest)
        XCTAssertEqual(body["by"] as? String, "someone")
        XCTAssertEqual(body["revision_id"] as? String, sheet.plan?.revisionID)
        XCTAssertEqual(body["live_id"] as? String, sheet.plan?.live?.id)
    }

    func testAnotherVersionOnTheSheetIsReadAgainAndCanBeARollback() async throws {
        let symphony = Symphony()
        let model = await shown(symphony)
        await model.openDeploy(production, commit: try XCTUnwrap(model.environment?.latestCommit))
        let back = try XCTUnwrap(model.deploySheet?.choices.last)
        await model.chooseVersion(back.commit)
        let sheet = try XCTUnwrap(model.deploySheet)
        XCTAssertEqual([sheet.title, sheet.versionLabel, sheet.commitsTitle, sheet.confirmTitle], ["Roll back production", "Back to", "Taken off the site", "Roll Back"])
        XCTAssertEqual(sheet.database?.verb, "Keeps")
        XCTAssertTrue(sheet.asksUndo)
        XCTAssertEqual(sheet.plan?.undo?.available, false)
        await model.chooseUndo(true)
        XCTAssertEqual(model.deploySheet?.undoMigrations, false, "what can't be undone stays off")
    }

    func testUndoingMigrationsIsReadBeforeItIsConfirmed() async throws {
        let symphony = Symphony()
        symphony.answers["plan"] = (200, try RepoInfrastructureTests.data("plan/roll-back-undo"))
        let model = await shown(symphony)
        let commit = try XCTUnwrap(model.detail?.versions.last?.commit)
        await model.openDeploy(production, commit: commit)
        await model.chooseUndo(true)
        XCTAssertEqual(symphony.sent("plan").last?.url?.query?.contains("undo_migrations=true"), true)
        XCTAssertEqual(model.deploySheet?.database?.verb, "Undoes")
        await model.confirmDeploy()
        XCTAssertEqual(symphony.body("deploy")?["undo_migrations"] as? Bool, true)
    }

    func testARefusalSaysEachReasonWithWhereItIsPutRight() async throws {
        let symphony = Symphony()
        symphony.answers["plan"] = (409, try RepoInfrastructureTests.data("plan/refused"))
        let model = await shown(symphony)
        await model.openDeploy(production, commit: "c749c2d")
        guard case let .refused(problems) = model.deploySheet?.phase else { return XCTFail("not refused") }
        XCTAssertEqual(problems.map(\.fix), [.environment, .settings])
        symphony.answers = [:]
        await model.plan()
        XCTAssertNotNil(model.deploySheet?.plan, "Check Again")
        symphony.answers["deploy"] = refusal("The environment changed: read its plan again.")
        await model.confirmDeploy()
        guard case let .refused(again) = model.deploySheet?.phase else { return XCTFail("not refused") }
        XCTAssertEqual(again.map(\.message), ["The environment changed: read its plan again."])
    }

    func testADeployWithNoAnswerIsNotSaidRefusedAndTheOneThatStartedClosesItsSheet() async throws {
        let symphony = Symphony()
        symphony.fails["deploy"] = .networkConnectionLost
        let model = await shown(symphony)
        await model.openDeploy(production, commit: try XCTUnwrap(model.environment?.latestCommit))
        await model.confirmDeploy()
        guard case .unanswered = model.deploySheet?.phase else { return XCTFail("not unanswered") }
        let environments = try RepoInfrastructureTests.data("environments/behind")
        symphony.answers["environments"] = (200, Data(String(decoding: environments, as: UTF8.self).replacingOccurrences(of: "dep_01M8X7B", with: "dep_next").utf8))
        await model.read()
        XCTAssertNil(model.deploySheet)
    }

    func testAPlanThatAnswersAfterItsSheetClosedOpensNothing() async {
        let symphony = Symphony()
        let model = await shown(symphony)
        symphony.before = { [weak model] request in
            if request.url!.lastPathComponent == "plan" { await model?.dismissDeploy() }
        }
        await model.openDeploy(production, commit: "c749c2d")
        XCTAssertNil(model.deploySheet)
    }

    func testTryAgainSendsTheSameDeployAndSaysWhatStoodInItsWay() async throws {
        let symphony = Symphony()
        let model = await shown(symphony, fixture: "repos-infrastructure-failed")
        symphony.answers["deploy"] = refusal("ghcr.io refused the pull credential (401).")
        await model.retryDeploy(preview)
        XCTAssertEqual(symphony.body("deploy")?["commit"] as? String, model.section?.environment(preview)?.deploy?.commit)
        XCTAssertEqual(model.retryProblems[preview]?.map(\.message), ["ghcr.io refused the pull credential (401)."])
        symphony.answers = [:]
        await model.retryDeploy(preview)
        XCTAssertNil(model.retryProblems[preview])
        XCTAssertNil(model.retrying)
        await model.retryDeploy(production)
        XCTAssertEqual(symphony.sent("deploy").count, 2, "only a deploy that failed is tried again")
    }

    // MARK: Variables

    private let secret = "SETUP_SECRET"

    func testASecretNobodySetIsWrittenSavedAndForgottenByTheApp() async throws {
        let symphony = Symphony()
        var copied: [String] = []
        let model = await shown(symphony, fixture: "repos-infrastructure-variables", copy: { copied.append($0) })
        XCTAssertEqual(model.tab, .variables, "what it needs first")
        model.writeVariable(secret, "too short")
        await model.saveVariable(secret)
        XCTAssertTrue(symphony.sent("variables").isEmpty)
        model.generateVariable(secret)
        let draft = try XCTUnwrap(model.variableDrafts[secret])
        XCTAssertEqual([draft.saved], copied)
        symphony.fails["variables"] = .cannotConnectToHost
        await model.saveVariable(secret)
        XCTAssertEqual(model.variableDrafts[secret]?.value, draft.value, "a value Symphony did not take stays")
        XCTAssertNotNil(model.variableDrafts[secret]?.problem)
        symphony.fails = [:]
        await model.saveVariable(secret)
        XCTAssertNil(model.variableDrafts[secret])
        XCTAssertEqual(symphony.body("variables") as? [String: String], ["name": secret, "value": draft.value])
        XCTAssertEqual(symphony.sent("variables").last?.url?.path, "/api/v1/control/infrastructure/environments/\(production)/variables")
        model.generateVariable(secret)
        model.disappeared()
        XCTAssertEqual(model.variableDrafts, [:], "a value nobody saved is not kept behind another page")
        XCTAssertEqual(model.environment?.id, production)
        model.writeVariable(secret, "typed and left")
        model.closeEnvironment()
        XCTAssertTrue(model.variableDrafts.isEmpty)
    }

    func testReplaceSaysWhyItWasNotTakenAndClosesOnceItWas() async throws {
        let symphony = Symphony()
        let model = await shown(symphony)
        model.openVariableSheet("NOT_ONE")
        XCTAssertNil(model.variableSheet)
        model.openVariableSheet(secret)
        XCTAssertEqual(model.variableSheet?.title, "Replace SETUP_SECRET")
        XCTAssertEqual(model.variableSheet?.confirmTitle, "Save and Restart api")
        model.writeReplacement("short")
        await model.saveReplacement()
        XCTAssertTrue(symphony.sent("variables").isEmpty)
        model.generateReplacement()
        symphony.answers["variables"] = refusal("A deploy is running.")
        symphony.before = { [weak model] request in
            // Escape while it is on its way.
            if request.url!.lastPathComponent == "variables" { await model?.dismissVariableSheet() }
        }
        await model.saveReplacement()
        XCTAssertEqual(model.variableSheet?.draft.problem, "A deploy is running.")
        XCTAssertEqual(model.variableSheet?.draft.saving, false)
        symphony.answers = [:]
        await model.saveReplacement()
        XCTAssertNil(model.variableSheet)
        model.openVariableSheet(secret)
        model.dismissVariableSheet()
        XCTAssertNil(model.variableSheet)
    }

    // MARK: Remove

    func testAnEnvironmentIsRemovedOnlyOnceItsNameIsTyped() async throws {
        let symphony = Symphony()
        let model = await shown(symphony)
        model.openRemoval(production)
        let sheet = try XCTUnwrap(model.removalSheet)
        XCTAssertEqual(sheet.title, "Remove production?")
        XCTAssertEqual(sheet.dataLine, "The data of postgres and redis")
        XCTAssertEqual(sheet.hostnames, ["shop.example.com"])
        XCTAssertEqual(sheet.hostName, "apps")
        XCTAssertEqual(sheet.freedMB, 3482)
        model.typeRemovalName("produc")
        await model.confirmRemoval()
        XCTAssertTrue(symphony.sent("remove").isEmpty)
        model.typeRemovalName("production")
        symphony.answers["remove"] = refusal("A deploy is running.")
        await model.confirmRemoval()
        XCTAssertEqual(model.removalSheet?.problem, "A deploy is running.")
        XCTAssertEqual(model.removalSheet?.removing, false)
        symphony.answers = [:]
        await model.confirmRemoval()
        XCTAssertNil(model.removalSheet)
        XCTAssertEqual(symphony.body("remove")?["name"] as? String, "production")
    }

    // MARK: The page that makes or edits one

    func testTheFormIsCheckedOnceThePersonStops() async throws {
        let symphony = Symphony()
        let model = await shown(symphony)
        await model.openNewForm(in: "shop")
        await model.settleCheck()
        XCTAssertEqual(symphony.sent("check").count, 1, "what it starts with is checked at once")
        XCTAssertTrue(symphony.waits.isEmpty)
        for name in ["s", "st", "staging"] { model.changeForm { $0.write(name: name) } }
        await model.settleCheck()
        XCTAssertEqual(symphony.sent("check").count, 2)
        XCTAssertEqual(symphony.waits.last, RepoInfrastructureModel.checkDelay)
        XCTAssertEqual(symphony.body("check")?["name"] as? String, "staging")
        XCTAssertEqual(model.form?.canSave, true)
    }

    func testALateAnswerAboutAnEarlierDraftChangesNothing() async throws {
        let symphony = Symphony()
        let model = await shown(symphony)
        await model.openNewForm(in: "shop")
        await model.settleCheck()
        // The first question is still out when the draft changes: its answer, "taken", comes after.
        let taken = try RepoInfrastructureTests.data("check/name-taken")
        var asked = 0
        symphony.before = { [weak model] request in
            guard request.url!.lastPathComponent == "check" else { return }
            asked += 1
            if asked == 1 {
                await MainActor.run { model?.changeForm { $0.write(name: "free") } }
                await model?.settleCheck()
                symphony.answers["check"] = (200, taken)
            }
        }
        model.changeForm { $0.write(name: "production") }
        for _ in 0 ..< 200 where asked < 2 { await Task.yield() }
        await model.settleCheck()
        for _ in 0 ..< 200 { await Task.yield() }
        XCTAssertEqual(asked, 2)
        XCTAssertEqual(model.form?.name, "free")
        XCTAssertNil(model.form?.nameProblem)
        XCTAssertEqual(model.form?.canSave, true)
    }

    func testACheckWithNoAnswerIsSaidAndAskedAgain() async {
        let symphony = Symphony()
        symphony.fails["check"] = .cannotConnectToHost
        let model = await shown(symphony)
        await model.openNewForm(in: "shop")
        await model.settleCheck()
        XCTAssertNotNil(model.form?.checkProblem)
        XCTAssertEqual(model.form?.canSave, false)
        symphony.fails = [:]
        await model.askAgain()
        await model.settleCheck()
        XCTAssertNil(model.form?.checkProblem)
        XCTAssertEqual(model.form?.canSave, true)
    }

    func testAPageWithNothingToStartWithSaysWhyAndIsAskedAgain() async {
        let symphony = Symphony()
        symphony.answers["setup"] = refusal("The repository does not say what its services are.")
        let model = await shown(symphony)
        await model.openNewForm(in: "shop")
        XCTAssertEqual(model.form?.setupProblem, "The repository does not say what its services are.")
        symphony.answers = [:]
        await model.askAgain()
        XCTAssertNotNil(model.form?.setup)
        XCTAssertNil(model.form?.setupProblem)
    }

    func testCreateSendsTheDraftAndOpensTheEnvironment() async throws {
        let symphony = Symphony()
        let model = await shown(symphony)
        await model.openNewForm(in: "shop")
        await model.settleCheck()
        // Symphony lists it from then on.
        let created = try RepoInfrastructureTests.data("environments/created")
        symphony.before = { request in
            if request.httpMethod != "POST", request.url!.lastPathComponent == "environments" { symphony.answers["environments"] = (200, created) }
        }
        await model.saveForm()
        XCTAssertNil(model.form)
        let saved = try XCTUnwrap(symphony.requests.last { $0.httpMethod == "POST" && $0.url!.lastPathComponent == "environments" })
        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(saved.httpBody)) as? [String: Any])
        XCTAssertEqual(body["name"] as? String, "preview")
        XCTAssertEqual(body["host_id"] as? String, "hst_01M8X6G")
        XCTAssertEqual((body["services"] as? [String: [String: Int]])?["postgres"], ["memory_mb": 1024])
        XCTAssertEqual((body["addresses"] as? [String: [String: String]])?["site"], ["subdomain": "preview", "domain": "example.com", "account_id": "dpa_01M8X6E"])
        XCTAssertEqual(model.environment?.name, "preview")
        XCTAssertEqual(model.detail?.environmentID, preview)
    }

    func testARefusedSaveStaysOnThePage() async {
        let symphony = Symphony()
        let model = await shown(symphony)
        await model.openNewForm(in: "shop")
        await model.settleCheck()
        symphony.answers["environments"] = refusal("An environment named preview was made meanwhile.")
        await model.saveForm()
        XCTAssertEqual(model.form?.saveProblem, "An environment named preview was made meanwhile.")
        XCTAssertEqual(model.form?.saving, false)
        model.changeForm { $0.write(name: "other") }
        XCTAssertNil(model.form?.saveProblem)
        model.closeForm()
        XCTAssertNil(model.form)
    }

    func testEditAsksForTheEnvironmentsOwn() async {
        let symphony = Symphony()
        let model = await shown(symphony)
        await model.openEditForm(production)
        XCTAssertEqual(model.form?.title, "Edit production")
        XCTAssertEqual(model.form?.setup?.nameFixed, true)
        await model.show(repository: "docs-site")
        XCTAssertNil(model.form, "another repository's page closes it")
    }

    func testFileStorageIsEditedFromItsAppliedLimitAndIsAmongTheDataARemovalTakes() async throws {
        let symphony = Symphony()
        symphony.answers["environments"] = (200, try RepoInfrastructureTests.data("environments/file-storage"))
        symphony.answers[production] = (200, try RepoInfrastructureTests.data("environment/file-storage"))
        symphony.answers["setup"] = (200, try RepoInfrastructureTests.data("setup/file-storage"))
        let model = await shown(symphony)
        await model.openEditForm(production)
        XCTAssertEqual(model.form?.storageLimitStepsMB(of: "file-storage").first, 5120)
        model.openRemoval(production)
        XCTAssertEqual(model.removalSheet?.dataLine, "The data of postgres and file-storage")
    }
}
