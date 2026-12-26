import XCTest
@testable import SymphonyBarCore

/// What the Repos page's Infrastructure section says of Symphony's answers: the environments, what needs attention, a
/// deploy or a removal under way, the versions and the services. The answers are `Tests/Fixtures/repo-infrastructure`,
/// which a server test holds to what Symphony sends.
final class RepoInfrastructureTests: XCTestCase {
    private static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/repo-infrastructure", isDirectory: true)

    static func data(_ path: String) throws -> Data { try Data(contentsOf: fixtures.appendingPathComponent("\(path).json")) }

    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private let now = ISO8601DateFormatter().date(from: "2026-12-17T23:24:00Z")!

    private func section(_ name: String) throws -> RepoInfrastructure {
        RepoInfrastructure(
            environments: try XCTUnwrap(InfrastructureEnvironments.decode(Self.data("environments/\(name)"))),
            hosts: try XCTUnwrap(InfrastructureHosts.decode(Self.data(name == "host-silent" ? "hosts-silent" : "hosts"))), now: now, calendar: calendar
        )
    }

    private func detail(_ name: String) throws -> EnvironmentDetail { try XCTUnwrap(EnvironmentDetail.decode(Self.data("environment/\(name)"))) }

    private func environment(_ name: String, _ environment: String) throws -> (RepoInfrastructure, InfrastructureEnvironment) {
        let section = try section(name)
        return (section, try XCTUnwrap(section.environments(of: "shop").first { $0.name == environment }))
    }

    func testEveryFixtureReads() throws {
        let read: [(String, (Data) -> Bool)] = [
            ("environments", { InfrastructureEnvironments.decode($0) != nil }), ("environment", { EnvironmentDetail.decode($0) != nil }),
            ("setup", { EnvironmentSetup.decode($0) != nil }), ("check", { EnvironmentCheck.decode($0) != nil }),
            ("plan", { InfrastructureDeployPlan.decode($0) != nil || InfrastructureDeployRefusal.problems($0) != nil }),
        ]
        for (folder, decodes) in read {
            let files = try FileManager.default.contentsOfDirectory(at: Self.fixtures.appendingPathComponent(folder), includingPropertiesForKeys: nil)
            XCTAssertFalse(files.isEmpty, folder)
            for file in files { XCTAssertTrue(decodes(try Data(contentsOf: file)), "\(folder)/\(file.lastPathComponent)") }
        }
    }

    func testInfrastructureIsTheSectionMenusLastEntryAfterReview() {
        XCTAssertEqual(RepoSection.allCases.suffix(2), [.review, .infrastructure])
    }

    // MARK: The environments

    func testEachEnvironmentSaysItsAddressItsHostAndHowFarItsVersionIsBehind() throws {
        let rows = try section("behind").cards("shop")
        XCTAssertEqual(rows.map(\.name), ["production", "preview"])
        XCTAssertEqual(rows.map(\.hostnames), [["shop.example.com"], ["preview.example.com"]])
        XCTAssertEqual(rows.map(\.host), [HostLabel("apps", system: .linux), HostLabel("sites", system: .linux)])
        XCTAssertEqual(rows.map(\.serving), [.version(hash: "8cfc666", behind: 3), .version(hash: "c749c2d", behind: 0)])
        XCTAssertEqual(rows.map(\.status), [.done, .done])
        XCTAssertTrue(rows.allSatisfy { $0.opens && $0.editReason == nil && $0.removeReason == nil })
        XCTAssertTrue(try section("behind").cards("docs-site").isEmpty)
        XCTAssertEqual([0, 1, 3].map(RepoInfrastructure.standing), ["Latest", "1 version behind", "3 versions behind"])
    }

    func testAnEnvironmentThatNeverRanHasNoAddressToOpenAndOffersTheLatestVersion() throws {
        let (section, preview) = try environment("created", "preview")
        let row = try XCTUnwrap(section.cards("shop").last)
        XCTAssertEqual(row.hostnames, ["preview.example.com"])
        XCTAssertFalse(row.opens)
        XCTAssertEqual(row.serving, .word("Not deployed"))
        XCTAssertEqual(row.status, .idle)
        XCTAssertNil(section.progress(preview, detail: nil))
        XCTAssertTrue(section.attention(preview).isEmpty)
        XCTAssertEqual(section.latestOffer(preview, detail: try detail("created"))?.primary, true)
        XCTAssertTrue(section.serviceRows(try detail("created").services, of: preview).isEmpty)
    }

    func testEachOfAnEnvironmentsAddressesShows() throws {
        XCTAssertEqual(try section("two-addresses").cards("shop").first?.hostnames, ["shop.example.com", "admin.example.com"])
    }

    // MARK: A deploy, a rollback, a removal

    func testARunningDeployShowsItsStepsAndStopsTheOtherActions() throws {
        let (section, preview) = try environment("deploying", "preview")
        let detail = try detail("deploying")
        let progress = try XCTUnwrap(section.progress(preview, detail: detail))
        XCTAssertEqual(progress.title, "Deploying c749c2d")
        XCTAssertEqual(progress.steps.map(\.state), [.done, .done, .current, .pending, .pending, .pending, .pending])
        XCTAssertNil(progress.retry)
        let row = try XCTUnwrap(section.cards("shop").last)
        XCTAssertEqual(row.status, .working)
        XCTAssertEqual(row.serving, .word("Deploying"))
        XCTAssertEqual(row.removeReason, "A deploy is running")
        XCTAssertNil(section.latestOffer(preview, detail: detail))
        XCTAssertEqual(section.versionRows(detail, of: preview).first?.standing, .state(.working, "Deploying"))
        XCTAssertTrue(section.versionRows(detail, of: preview).allSatisfy { $0.action == nil })
    }

    func testAFailedDeploySaysItsStepItsCauseAndWhatItPrintedAndIsTriedAgain() throws {
        let (section, preview) = try environment("step-fails", "preview")
        let progress = try XCTUnwrap(section.progress(preview, detail: try detail("step-fails")))
        XCTAssertEqual(progress.title, "Could not deploy c749c2d")
        XCTAssertEqual(progress.steps.first { $0.state == .failed }?.title, "Start site, api and worker")
        XCTAssertEqual(progress.retry, .deployAgain)
        XCTAssertEqual(progress.cause, "worker did not start.")
        XCTAssertEqual(progress.output, "worker  Error: REDIS_URL_FILE is not readable\nworker  exited with code 1")
        XCTAssertNil(section.latestOffer(preview, detail: try detail("step-fails")), "Try Again deploys the latest")
        XCTAssertTrue(section.attention(preview).isEmpty, "it is said once")
    }

    func testARollbackIsSaidAsOne() throws {
        let (section, production) = try environment("rolling-back", "production")
        XCTAssertEqual(section.progress(production, detail: try detail("rolling-back"))?.title, "Rolling back to 8cfc666")
    }

    func testAVersionThatRanWithoutAnImageSwitchedOnSinceNamesIt() throws {
        let (section, production) = try environment("rolling-back", "production")
        var detail = try detail("rolling-back")
        let place = try XCTUnwrap(detail.versions.firstIndex { $0.state == nil && $0.ran })
        detail.versions[place].status = .notPublished
        detail.versions[place].unpublished = ["admin"]
        XCTAssertEqual(section.versionRows(detail, of: production)[place].standing, .quiet("No image of admin"))
        detail.versions[place].unpublished = ["admin", "jobs"]
        XCTAssertEqual(section.versionRows(detail, of: production)[place].standing, .quiet("No image of admin and jobs"))
    }

    func testAnUndoItsHostIsLateWithIsSaidAndCanBeEnded() throws {
        let (section, rolling) = try environment("rolling-back", "production")
        var production = rolling
        let detail = try detail("rolling-back")
        XCTAssertNil(section.progress(production, detail: detail)?.retry)
        production.undoLate = true
        production.cause = "apps has not undone the migrations."
        let progress = try XCTUnwrap(section.progress(production, detail: detail))
        XCTAssertEqual(progress.retry, .endUndo)
        XCTAssertEqual(progress.cause, "apps has not undone the migrations.")
        XCTAssertEqual(RepoInfrastructure.endUndoTitle, "End as Not Undone")
    }

    func testARemovalShowsItsStepsAndOneThatFailedIsRemovedAgain() throws {
        var (section, preview) = try environment("removing", "preview")
        XCTAssertEqual(section.progress(preview, detail: nil)?.title, "Removing preview")
        XCTAssertNil(section.progress(preview, detail: nil)?.retry)
        var row = try XCTUnwrap(section.cards("shop").last)
        XCTAssertEqual([row.editReason, row.removeReason], ["It is being removed", "It is being removed"])
        XCTAssertFalse(row.opens)

        (section, preview) = try environment("remove-failed", "preview")
        let progress = try XCTUnwrap(section.progress(preview, detail: nil))
        XCTAssertEqual(progress.title, "Could not remove preview")
        XCTAssertEqual(progress.retry, .removeAgain)
        XCTAssertNotNil(progress.cause)
        row = try XCTUnwrap(section.cards("shop").last)
        XCTAssertEqual(row.status, .problem)
        XCTAssertNil(row.removeReason)
    }

    // MARK: What needs attention

    func testWhatIsNotRightOnALiveEnvironmentIsSaidWhole() throws {
        let said: [(String, String, DesignTokens.Status, DesignTokens.Status)] = [
            ("host-silent", "apps has not answered since 14:02 UTC", .you, .you),
            ("unanswered", "shop.example.com does not answer from outside: HTTP 502.", .problem, .problem),
            ("unhealthy", "api is unhealthy", .problem, .problem),
            ("undo-failed", "0004_reviews.sql was not undone: its script ended with status 1.", .problem, .done),
        ]
        for (name, sentence, status, dot) in said {
            let (section, production) = try environment(name, "production")
            XCTAssertEqual(section.attention(production).map(\.sentence), [sentence], name)
            XCTAssertEqual(section.attention(production).first?.status, status, name)
            XCTAssertEqual(section.cards("shop").first?.status, dot, name)
        }
        let (failed, kept) = try environment("not-taken-over", "production")
        XCTAssertEqual(failed.attention(kept).map(\.sentence), ["The site put up by hand was not taken over", "postgres does not answer on apps."])
        let (section, undone) = try environment("undo-failed", "production")
        XCTAssertNotNil(section.attention(undone).first?.output, "what the undo printed")
        let (waiting, preview) = try environment("changes-waiting", "preview")
        XCTAssertEqual(waiting.attention(preview).map(\.sentence), ["Saved changes are not deployed"])
        XCTAssertEqual(waiting.latestOffer(preview, detail: try detail("changes-waiting"))?.commit, preview.deployableCommit, "the live version is deployed again with them")
    }

    func testNothingIsDeployedOnOrRemovedFromAHostThatDoesNotAnswer() throws {
        let (section, production) = try environment("host-silent", "production")
        let reason = "apps has not answered since 14:02 UTC"
        XCTAssertEqual(section.deployOffReason(production), reason)
        let row = try XCTUnwrap(section.cards("shop").first)
        XCTAssertEqual([row.editReason, row.removeReason], [nil, reason])
        let versions = section.versionRows(try detail("host-silent"), of: production)
        XCTAssertEqual(versions.compactMap(\.standing).filter { $0 == .quiet("Live at 14:02") }.count, 1)
        XCTAssertFalse(versions.contains { $0.standing == .state(.done, "Live") })

        for (name, title) in [("step-fails", "Could not deploy c749c2d"), ("remove-failed", "Could not remove preview")] {
            var (section, preview) = try environment(name, "preview")
            XCTAssertNil(section.progress(preview, detail: nil)?.retryOffReason)
            preview.hostSilent = true
            let progress = try XCTUnwrap(section.progress(preview, detail: nil))
            XCTAssertEqual(progress.title, title)
            XCTAssertEqual(progress.retryOffReason.map { $0.hasPrefix("sites has not answered") }, true, name)
        }
        var (created, preview) = try environment("created", "preview")
        preview.hostSilent = true
        XCTAssertEqual(created.attention(preview).count, 1, "said of one not deployed yet too")
        created = RepoInfrastructure(environments: InfrastructureEnvironments(environments: [preview]), hosts: created.hosts, now: created.now)
        XCTAssertNil(created.cards("shop").first?.removeReason, "it has nothing on its host")
    }

    func testATimeIsSaidWithItsDayWhenItWasNotToday() throws {
        let section = try section("behind")
        let date = { (text: String) in try XCTUnwrap(ISO8601DateFormatter().date(from: text)) }
        XCTAssertEqual(section.unansweredSentence(since: try date("2026-12-17T14:02:00Z")), "Symphony has not answered since 14:02")
        XCTAssertEqual(section.unansweredSentence(since: try date("2026-12-16T14:02:00Z")), "Symphony has not answered since 14:02 yesterday")
        XCTAssertEqual(section.unansweredSentence(since: try date("2026-12-10T14:02:00Z")), "Symphony has not answered since 14:02 on Dec 10")
        let unread = InfrastructureDeployPlan.Unread(error: "GitHub did not answer", fetchedAt: try date("2026-12-17T20:20:00Z"))
        XCTAssertEqual(section.unreadSentence(unread), "The newest commit was last read at 20:20: GitHub did not answer")
        XCTAssertEqual(
            section.unreadSentence(.init(error: "GitHub did not answer", fetchedAt: nil)), "The newest commit couldn't be read: GitHub did not answer"
        )
    }

    func testASiteAPersonPutUpIsTakenOverAndHasNoVersion() throws {
        XCTAssertEqual(try section("taking-over").cards("shop").first?.serving, .word("Taking over"))
        XCTAssertEqual(try section("by-hand").cards("shop").first?.serving, .word("Put up by hand"))
        XCTAssertEqual(try section("by-hand").cards("shop").first?.opens, true)
    }

    // MARK: The cards and the variables

    func testACardSaysWhatItsServicesUseTogetherAndWhatIsMissing() throws {
        let cards = try section("variable-missing").cards("shop")
        let production = try XCTUnwrap(cards.first)
        XCTAssertEqual(production.missingVariables, 1)
        XCTAssertEqual(production.flag, .init(status: .you, text: "1 variable missing"))
        XCTAssertEqual(production.services.map(\.name), ["site", "api", "worker", "postgres", "redis"])
        XCTAssertEqual(production.cpu?.nowText, "5%")
        XCTAssertEqual(production.memory?.nowText, "189 MB of 2.9 GB")
        XCTAssertNil(cards.last?.flag)
        XCTAssertEqual(EnvironmentTab.first(of: try XCTUnwrap(section("variable-missing").environments(of: "shop").first)), .variables)
        let deploying = try XCTUnwrap(section("deploying").cards("shop").last)
        XCTAssertEqual(deploying.flag, .init(status: .working, text: "Deploying c749c2d"))
        XCTAssertNil(deploying.cpu)
        XCTAssertNil(deploying.memory)
        let flags = ["removing": "Removing", "remove-failed": "Not removed", "step-fails": "Deploy failed", "changes-waiting": "Saved changes are not deployed"]
        for (name, text) in flags { XCTAssertEqual(try section(name).cards("shop").last?.flag?.text, text, name) }
        let first = ["taking-over": "Taking over", "not-taken-over": "Not taken over", "unhealthy": "api is unhealthy", "host-silent": "apps has not answered since 14:02 UTC"]
        for (name, text) in first { XCTAssertEqual(try section(name).cards("shop").first?.flag?.text, text, name) }
    }

    func testAReadingUnderThePointerIsTheNearestOne() throws {
        let (section, production) = try environment("behind", "production")
        let usage = try XCTUnwrap(section.serviceRows(try detail("behind").services, of: production).first?.cpu)
        XCTAssertEqual(usage.reading(at: 1), usage.readings.last)
        XCTAssertEqual(usage.reading(at: -1), usage.readings.first)
        XCTAssertEqual(usage.readings.map(\.value).contains("14%"), true)
    }

    func testVariablesSayWhoSetsThemAndASecretIsNeverShown() throws {
        let (section, _) = try environment("behind", "production")
        let set = section.setVariableRows(try detail("behind"))
        XCTAssertEqual(set.map(\.id), ["MAIL_API_KEY", "SETUP_SECRET"])
        XCTAssertEqual(set.map(\.set), ["Dec 9", "Dec 9"])
        XCTAssertNil(section.setVariableRows(try detail("variable-missing")).last?.set)
        let given = RepoInfrastructure.givenVariableRows(try detail("behind"))
        XCTAssertEqual(given.map(\.from), ["Address", "Address", "Manifest", "postgres", "redis"])
        XCTAssertEqual(given.map(\.services), ["api", "api", "site", "api, worker", "api, worker"])
        XCTAssertEqual(given[1].value, .shown("https://shop.example.com"))
        XCTAssertEqual(given[3].value, .secret)
        var detail = try detail("behind")
        detail.variables.given = [.init(name: "PUBLIC_ORIGIN", services: ["api"], from: "address")]
        XCTAssertEqual(RepoInfrastructure.givenVariableRows(detail).first?.value, RepoInfrastructure.GivenVariableRow.Value.none)
    }

    func testAValueIsSavedOnceItIsLongEnough() {
        var draft = EnvironmentVariableDraft()
        XCTAssertEqual(draft.offReason(minLength: 1), "No value")
        draft.write("fifteen letters\n")
        XCTAssertEqual(draft.offReason(minLength: 16), "At least 16 characters", "a line break at the end does not count")
        XCTAssertNil(draft.offReason(minLength: 1))
        draft.saving = true
        XCTAssertEqual(draft.offReason(minLength: 1), "Saving…")
        let generated = EnvironmentVariableDraft.generate(minLength: 16)
        XCTAssertNil(generated.offReason(minLength: 32))
        XCTAssertTrue(generated.generated)
        XCTAssertNotEqual(generated, .generate(minLength: 16))
        XCTAssertEqual(EnvironmentVariableDraft.generate(minLength: 64).value.count, 64)
        var typed = generated
        typed.write(generated.value + "x")
        XCTAssertFalse(typed.generated)
        XCTAssertEqual(EnvironmentVariableSheet(environmentID: "e", variable: .init(name: "KEY", services: ["api"])).confirmTitle, "Save")
    }

    func testARefusedDeploySendsToTheVariables() throws {
        let problems = try XCTUnwrap(InfrastructureDeployRefusal.problems(Self.data("plan/variable-missing")))
        XCTAssertEqual(problems.map(\.fix), [.variables])
        XCTAssertEqual(problems.first?.message, "SETUP_SECRET is not set.")
    }

    // MARK: The versions

    func testEachVersionSaysItsDayItsMigrationAndWhereItStands() throws {
        let (section, production) = try environment("behind", "production")
        let rows = section.versionRows(try detail("behind"), of: production)
        XCTAssertEqual(rows.map(\.hash), ["c749c2d", "785e85d", "8d7e96c", "8cfc666", "f5dd43f", "708e03c"])
        XCTAssertEqual(rows.map(\.merged), ["Today", "Yesterday", "Yesterday", "Yesterday", "Dec 10", "Dec 9"])
        XCTAssertEqual(rows[1].migrations, ["0004_reviews.sql"])
        XCTAssertEqual(rows.map(\.standing), [.word("Ready"), .word("Ready"), .failed("checks"), .state(.done, "Live"), .quiet("Ran before"), .quiet("Ran before")])
        XCTAssertEqual(rows.map(\.action), [nil, .deploy, nil, nil, .rollBack, .rollBack])
        XCTAssertEqual(section.latestOffer(production, detail: try detail("behind"))?.primary, true)
        XCTAssertEqual(section.day(ISO8601DateFormatter().date(from: "2025-12-10T10:00:00Z")), "Dec 10, 2025")
        XCTAssertEqual(try detail("images-unread").versionsProblem, "The images could not be read: ghcr.io refused the pull credential (401).")
    }

    func testAVersionThatIsNotBuiltSaysWhatStoppedItAndSinceWhen() throws {
        let (section, production) = try environment("builds", "production")
        let rows = section.versionRows(try detail("builds"), of: production)
        XCTAssertEqual(rows.map(\.standing), [
            .state(.working, "Building"), .failed("checks"), .failed("checks"), .state(.problem, "2 checks failed"),
            .word("Ready"), .quiet("ci cancelled"), .word("Ready"), .quiet("No build"), .reading, .state(.done, "Live"), .quiet("Ran before"),
            .quiet("ci published no image"),
        ])
        XCTAssertEqual(rows.prefix(6).map(\.since), ["for 12 min", "2 h 12 min ago", "3 h 34 min ago", "7 h 15 min ago", nil, "1 day ago"])
        XCTAssertEqual(rows[0].explanation, "ci started at \(section.moment(date("2026-12-17T23:12:00Z")))")
        XCTAssertEqual(rows[3].explanation, "Images / build and publish (linux/arm64) and end-to-end failed at \(section.moment(date("2026-12-17T16:09:00Z")))")
        XCTAssertEqual(rows[5].explanation, "ci was cancelled at \(section.moment(date("2026-12-16T22:12:00Z")))")
        XCTAssertEqual(rows[11].since, "8 days ago")
        XCTAssertEqual(rows[11].explanation, "ci passed at \(section.moment(date("2026-12-09T21:04:00Z"))) and published no image")
        XCTAssertEqual([rows[3], rows[4], rows[8]].map(\.spoken), [rows[3].explanation, "Ready", "Reading"])
        XCTAssertEqual(rows[1].url?.absoluteString, "https://github.com/acme/shop/actions/runs/20261202/job/3")
        XCTAssertEqual(rows.map(\.reruns), [false, true, true, true, false, true, false, false, false, false, false, false])
        XCTAssertEqual(rows.map(\.refusal), [nil, nil, "GitHub refused: Must have admin rights to Repository. (HTTP 403)."] + Array(repeating: nil, count: 9))
        let refused = section.versionRows(try detail("builds"), of: production, rerunProblems: [rows[1].commit: "Symphony isn't answering."])
        XCTAssertEqual(refused[1].refusal, "Symphony isn't answering.")
    }

    func testABuildThatJustEndedOrWhoseRunIsBarelyKnownIsStillSaid() throws {
        let (section, production) = try environment("builds", "production")
        var detail = try detail("builds")
        detail.versions = Array(detail.versions.prefix(5))
        detail.versions[0].build = .init()
        detail.versions[1].build = .init(workflow: "ci", finishedAt: section.now)
        detail.versions[2].build = nil
        (detail.versions[3].status, detail.versions[3].build) = (.buildCancelled, nil)
        detail.versions[4].status = .nothingToDeploy
        var rows = section.versionRows(detail, of: production)
        XCTAssertEqual(rows.map(\.standing), [
            .state(.working, "Building"), .failed("ci"), .failed("Build"), .quiet("Build cancelled"), .quiet("Nothing to deploy"),
        ])
        XCTAssertEqual(rows.prefix(3).map(\.spoken), ["Building", rows[1].explanation, "Build failed"])
        XCTAssertEqual(rows.map(\.since), [nil, "just now", nil, nil, nil])
        detail.versions[0].status = .deployFailed
        detail.versions[1].status = .unknown
        detail.versions[2].status = .rollingBack
        rows = section.versionRows(detail, of: production)
        XCTAssertEqual(rows.prefix(3).map(\.standing), [.state(.problem, "Deploy failed"), .quiet("Not known"), .state(.working, "Rolling back")])
    }

    func testDeployLatestIsForTheNewestVersionThatCanBeDeployed() throws {
        let (section, production) = try environment("builds", "production")
        let detail = try detail("builds")
        XCTAssertNil(section.latestOffer(production, detail: nil), "no version is known until they are read")
        let offer = try XCTUnwrap(section.latestOffer(production, detail: detail))
        XCTAssertNotEqual(offer.commit, production.latestCommit, "the newest one is still being built")
        XCTAssertEqual(RepoInfrastructure.deployLatestTitle(offer.commit), "Deploy Latest c749c2d…")
        let rows = section.versionRows(detail, of: production)
        XCTAssertEqual(rows.filter { $0.action == .deploy }.map(\.hash), ["785e85d"], "the one it is for has its button over the list")
        var none = production
        none.deployableCommit = nil
        XCTAssertNil(section.latestOffer(none, detail: detail))
    }

    private func date(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }

    // MARK: The services

    func testEachServiceSaysWhatItUsesNowAndAtMost() throws {
        let (section, production) = try environment("behind", "production")
        let rows = section.serviceRows(try detail("behind").services, of: production)
        XCTAssertEqual(rows.map(\.name), ["site", "api", "worker", "postgres", "redis"])
        XCTAssertEqual(rows.map { $0.cpu?.nowText }, ["2%", "1%", "1%", "1%", "0%"])
        XCTAssertEqual(rows.map { $0.cpu?.highestText }, ["14%", "9%", "8%", "6%", "1%"])
        XCTAssertEqual(rows.map { $0.memory?.nowText }, ["53 of 512 MB", "28 of 512 MB", "37 of 512 MB", "55 of 1 GB", "16 of 384 MB"])
        XCTAssertEqual(rows.map { $0.memory?.highestText }, ["88 MB", "44 MB", "61 MB", "62 MB", "17 MB"])
        XCTAssertEqual(rows.map(\.storage), [nil, nil, nil, "48 MB stored", "9 MB stored"])
        XCTAssertEqual(rows.map(\.status), Array(repeating: .done, count: 5))
        XCTAssertEqual(rows[0].cpu?.peakHelp.hasPrefix("Highest 14%, at "), true)
        XCTAssertEqual(rows[0].cpu?.top, 16, "a light day doesn't fill the line")
    }

    func testFileStorageSaysWhatItStoresOfItsLimit() throws {
        let (section, production) = try environment("file-storage", "production")
        let services = try detail("file-storage").services
        let fileStorage = try XCTUnwrap(services.last)
        XCTAssertEqual(fileStorage.kind, .fileStorage)
        XCTAssertEqual(fileStorage.storageLimitMB, 5120)
        XCTAssertEqual(section.serviceRows(services, of: production).map(\.storage), [nil, nil, "48 MB stored", "1.2 GB of 5 GB"])
        XCTAssertEqual(MemoryText.stored(300, of: 5120), "300 MB of 5 GB")
        XCTAssertEqual(MemoryText.stored(102_300, of: 102_400), "99.9 GB of 100 GB")
    }

    func testDataIsWhatADatabaseACacheAndFileStorageKeep() {
        XCTAssertEqual(["web", "worker", "service", "database", "cache", "file_storage"].filter { EnvironmentServiceKind($0).keepsData }, ["database", "cache", "file_storage"])
        XCTAssertEqual(EnvironmentServiceKind("queue"), .service, "a kind Symphony names later")
        XCTAssertEqual(EnvironmentServiceKind(nil), .service)
    }

    /// Only a live version has applied a limit.
    func testAStorageLimitIsAppliedOnceItsVersionIsLive() throws {
        var (_, production) = try environment("file-storage", "production")
        XCTAssertEqual(production.appliedStorageLimitsMB, ["file-storage": 5120])
        production.live = nil
        XCTAssertEqual(production.appliedStorageLimitsMB, [:])
        XCTAssertEqual(try environment("one", "production").1.appliedStorageLimitsMB, [:])
    }

    func testALineRunsOverTheDayUpToItsTop() throws {
        let day = Date(timeIntervalSince1970: 1_800_000_000)
        let usage = ServiceUsage(
            now: 5, highest: 10, highestAt: nil,
            points: [.init(at: day.addingTimeInterval(-24 * 3600), value: 0), .init(at: day.addingTimeInterval(-12 * 3600), value: 10), .init(at: day, value: 5)]
        )
        let line = usage.line(upTo: day, top: 20)
        XCTAssertEqual(line.map(\.x), [0, 0.5, 1])
        XCTAssertEqual(line.map(\.y), [0, 0.5, 0.25])
        // Six hours later it has moved to the left, and its right end is empty.
        XCTAssertEqual(usage.line(upTo: day.addingTimeInterval(6 * 3600), top: 20).map(\.x), [0.25, 0.75])
    }

    func testALineSinceItsFirstReadingIsAsWideAsItsLifeAndNeverWiderThanTheDay() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let young = ServiceUsage(
            now: 5, highest: 10, highestAt: nil,
            points: [.init(at: now.addingTimeInterval(-600), value: 0), .init(at: now.addingTimeInterval(-300), value: 10), .init(at: now, value: 5)]
        )
        XCTAssertEqual(young.line(upTo: now, top: 20, sinceFirst: true).map(\.x), [0, 0.5, 1], "ten minutes fill the drawing")
        XCTAssertEqual(young.line(upTo: now, top: 20).map(\.x).first ?? 0, 1 - 600.0 / 86400, accuracy: 0.0001, "over the day they are its last sliver")
        let one = ServiceUsage(now: 5, highest: 5, highestAt: nil, points: [.init(at: now, value: 5)])
        XCTAssertEqual(one.line(upTo: now, top: 20, sinceFirst: true).map(\.x), [1], "one reading is at the end")
        let old = ServiceUsage(
            now: 5, highest: 5, highestAt: nil, points: [.init(at: now.addingTimeInterval(-48 * 3600), value: 1), .init(at: now.addingTimeInterval(-12 * 3600), value: 5)]
        )
        XCTAssertEqual(old.line(upTo: now, top: 20, sinceFirst: true).map(\.x), [0.5], "a reading older than the day is left out")
    }

    func testAServiceWhoseHostToldNothingIsNotSaidWell() throws {
        let (section, production) = try environment("host-silent", "production")
        XCTAssertEqual(section.serviceRows(try detail("host-silent").services, of: production).map(\.status), Array(repeating: .idle, count: 5))
        // A value a Symphony still sends as current is not said as one either.
        for name in ["host-silent", "behind"] {
            let rows = section.serviceRows(try detail(name).services, of: production)
            XCTAssertTrue(rows.allSatisfy { $0.cpu?.nowText == nil && $0.memory?.nowText == nil }, name)
            XCTAssertEqual(rows.first?.memory?.highestText, "88 MB", "the day's highest stays")
        }
        let line = try XCTUnwrap(section.serviceRows(try detail("host-silent").services, of: production).first?.cpu?.line)
        XCTAssertEqual(try XCTUnwrap(line.last?.x), 1 - (9 + 22.0 / 60) / 24, accuracy: 0.001, "the line ends at 14:02")
        let silent = section.serviceRows(try detail("no-usage").services, of: production)
        XCTAssertTrue(silent.allSatisfy { $0.cpu == nil && $0.memory == nil && $0.storage == nil })
    }
}
