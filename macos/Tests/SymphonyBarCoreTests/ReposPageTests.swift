import XCTest
@testable import SymphonyBarCore

/// Factory › Repos as a page of the Symphony window (SY-4), from the `repos-page` fixture QA walks: web-shop flowing with
/// two agents and four tickets queued, docs-site paused by the Director, billing-api whose last fetch failed.
final class ReposPageTests: XCTestCase {
    private static let fixture = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/director-app/repos-page", isDirectory: true)
    /// The fixture's clock: 2 December 2026, 14:00 UTC.
    private let now = ISO8601DateFormatter().date(from: "2026-12-02T14:00:00Z")!

    private func stateData() throws -> Data {
        try Data(contentsOf: Self.fixture.appendingPathComponent("api/v1/state.json"))
    }

    private var config: ReposConfig {
        ReposConfig.read(path: Self.fixture.appendingPathComponent("config/symphony.yml").path)
    }

    /// The page as the window builds it while Symphony answers.
    private func page(canStart: Bool = false) throws -> ReposPage {
        try page(
            canStart: canStart, state: stateData(),
            repos: Data(contentsOf: Self.fixture.appendingPathComponent("api/v1/repos.json")), now: now
        )
    }

    /// The page built from these answers of the state and repos reads, at `now`.
    private func page(canStart: Bool = false, state data: Data, repos: Data, now: Date) throws -> ReposPage {
        guard case let .state(snapshot) = SymphonyState.poll(data: data, statusCode: 200) else {
            throw FixtureError.noState
        }
        let window = ReposList.window(
            status: .running(snapshot, external: false), poll: ReposAPI.poll(data: repos, statusCode: 200), config: config, now: now,
            isDirectory: { _ in true },
            cloneRemoval: { gitHub in gitHub == "acme/docs-site" ? .allowed(path: "/Clones/repos/acme/docs-site") : .blocked("An agent uses it.") }
        )
        let waiting = try XCTUnwrap(OverviewState.decode(data)).slotWaiting
        return ReposPage(window: window, queued: ReposPage.queuedCounts(waiting), canStart: canStart)
    }

    private enum FixtureError: Error { case noState }

    private func repo(_ page: ReposPage, _ key: String) throws -> RepoDetail {
        try XCTUnwrap(page.repos.first { $0.key == key })
    }

    // MARK: - c1, c2: the page and what opens it

    func testFactoryReposIsAPageOfTheWindow() {
        XCTAssertEqual(Destination.factory.pages, [.setup, .repos, .runs, .providers, .diagnostics, .settings])
        XCTAssertEqual(SidebarRows().item(for: .repos), .page(.repos))
        XCTAssertTrue(SidebarRows().items.contains(.page(.repos)))
        var memory = DestinationMemory()
        memory.remember(.repos)
        XCTAssertEqual(memory.page(for: .factory), .repos, "Factory opens on Repos once it was left there")
        XCTAssertEqual(SidebarRows().restoredView(saved: "repos"), .repos, "a window left on Repos opens on it again")
        XCTAssertEqual(SymphonyView.named("Repos"), .repos)
    }

    func testTheMenuBarSetupAndChangeReviewOpenThePageOnTheSameRepoAndSheet() {
        // The menu bar's Repos… and Setup's links: the page, on the repo selected last, with no sheet.
        XCTAssertEqual(ReposOpening().view, .repos)
        XCTAssertNil(ReposOpening().selection)
        XCTAssertNil(ReposOpening().sheet)
        XCTAssertEqual(ReposOpening(repo: nil), ReposOpening())
        // Change Review… on a ticket's page: the page on its repo's Review sheet, where its manual review is.
        let review = ReposOpening(repo: "web-shop")
        XCTAssertEqual(review.view, .repos)
        XCTAssertEqual(review.selection, "web-shop")
        XCTAssertEqual(review.sheet, .review)
        XCTAssertEqual(ReposList.menuTitle, "Repos…")
    }

    // MARK: - c4: the list

    func testEachRepoIsACardWithItsNameOneFactAndItsStatusLine() throws {
        let page = try page()
        XCTAssertEqual(page.cards.map(\.title), ["web-shop", "docs-site", "billing-api"], "one flat list, in config order")
        XCTAssertEqual(page.cards.map(\.id), ["web-shop", "docs-site", "billing-api"])

        let flowing = page.cards[0]
        XCTAssertEqual(flowing.fact, "2 working")
        XCTAssertEqual(flowing.status, .done)
        XCTAssertEqual(flowing.statusLine, "Flowing · 2 working")
        XCTAssertTrue(flowing.live, "an agent works on it: the dot pulses")

        let paused = page.cards[1]
        XCTAssertNil(paused.fact, "nothing works on it and nothing waits")
        XCTAssertEqual(paused.status, .idle)
        XCTAssertTrue(paused.statusLine.hasPrefix("Paused by you · since "), paused.statusLine)
        XCTAssertTrue(paused.statusLine.contains("Nov 29"), paused.statusLine)
        XCTAssertFalse(paused.live)

        let attention = page.cards[2]
        XCTAssertEqual(attention.fact, "2 queued", "no agent works on it: its queued tickets are the fact")
        XCTAssertEqual(attention.status, .problem)
        XCTAssertTrue(attention.statusLine.lowercased().contains("fetch"), attention.statusLine)
    }

    func testTheFixtureTellsItsStoryOnWhateverDayQALaunchesIt() throws {
        // QA reads the fixture through the app's transport, which serves its times from its clock's now as from the
        // launch: web-shop's agents are seconds old, so it flows, on any day.
        let launch = Date()
        let log = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent(APIFixtures.requestLogFileName)
        try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: log.deletingLastPathComponent()) }
        let fixtures = APIFixtures(directory: Self.fixture, requestLog: log, bundledBase: nil, appBuild: nil)
        XCTAssertNotNil(fixtures.storyNow, "the fixture has a clock")
        func read(_ path: String) -> Data {
            fixtures.answer(URLRequest(url: APIFixtures.baseURL.appendingPathComponent(path)), now: launch, launch: launch).0
        }
        let page = try page(state: read("api/v1/state"), repos: read("api/v1/repos"), now: launch)

        let flowing = try XCTUnwrap(page.cards.first { $0.id == "web-shop" })
        XCTAssertEqual(flowing.fact, "2 working")
        XCTAssertEqual(flowing.status, .done)
        XCTAssertEqual(flowing.statusLine, "Flowing · 2 working")
        XCTAssertEqual(try repo(page, "web-shop").health.status, .healthy, "no Needs attention box on the flowing repo")
        XCTAssertTrue(try repo(page, "web-shop").health.problems.isEmpty)

        let paused = try XCTUnwrap(page.cards.first { $0.id == "docs-site" })
        XCTAssertTrue(paused.statusLine.hasPrefix("Paused by you · since "), paused.statusLine)

        let attention = try XCTUnwrap(page.cards.first { $0.id == "billing-api" })
        XCTAssertEqual(attention.status, .problem)
        XCTAssertTrue(attention.statusLine.lowercased().contains("fetch"), attention.statusLine)
    }

    func testTheFactIsTheAgentsWorkingElseTheTicketsQueuedElseNone() {
        XCTAssertEqual(ReposPage.fact(working: 3, queued: 5), "3 working")
        XCTAssertEqual(ReposPage.fact(working: 0, queued: 5), "5 queued")
        XCTAssertNil(ReposPage.fact(working: 0, queued: 0))
    }

    func testAFlowingRepoWithNothingQueuedSaysFlowingAlone() throws {
        var web = try repo(page(), "web-shop")
        web.live = .status(workflow: RepoField("Status", "Valid"), lastFetch: RepoField("Last fetch", "1m ago"), agents: [], agentsProblem: nil)
        XCTAssertEqual(ReposPage.card(web, queued: 0).statusLine, "Flowing")
        XCTAssertNil(ReposPage.situation(web, queued: 0).cause)
        XCTAssertEqual(ReposPage.card(web, queued: 4).statusLine, "Flowing · 4 queued")
        XCTAssertEqual(ReposPage.situation(web, queued: 4).cause, "4 queued")
    }

    func testTheTicketsWaitingForASlotAreCountedByRepo() throws {
        let waiting = try XCTUnwrap(OverviewState.decode(stateData())).slotWaiting
        XCTAssertEqual(ReposPage.queuedCounts(waiting), ["web-shop": 4, "billing-api": 2])
        XCTAssertEqual(ReposPage.queuedCounts([.init(identifier: "X-1")]), [:], "a ticket of no repo counts for none")
        XCTAssertEqual(try page().queued("docs-site"), 0)
    }

    func testSelectingACardShowsThatRepoAndTheArrowsMoveThroughTheList() throws {
        let page = try page()
        XCTAssertEqual(page.selected("docs-site")?.key, "docs-site")
        XCTAssertEqual(page.selected(nil)?.key, "web-shop", "nothing selected yet shows the first")
        XCTAssertEqual(page.selected("gone")?.key, "web-shop", "a repo the list no longer holds shows the first")
        XCTAssertEqual(page.key(after: "web-shop", step: 1), "docs-site")
        XCTAssertEqual(page.key(after: "billing-api", step: -1), "docs-site")
        XCTAssertNil(page.key(after: "billing-api", step: 1))
        XCTAssertNil(page.key(after: "web-shop", step: -1))
        XCTAssertNil(ReposPage().key(after: nil, step: 1))
        XCTAssertEqual(ReposPage.addRepoTitle, "Add Repo…")
    }

    func testTheEmptyListSaysWhyAndHasNoCards() {
        let page = ReposPage(window: ReposWindow(chip: .running, content: .empty(.noRepos)))
        XCTAssertEqual(page.empty, .noRepos)
        XCTAssertTrue(page.cards.isEmpty)
        XCTAssertNil(page.selected(nil))
        XCTAssertNil(try self.page().empty)
    }

    // MARK: - c5: the head and the section menu

    func testTheSituationLineSaysWhereTheRepoStands() throws {
        let page = try page()
        let flowing = ReposPage.situation(try repo(page, "web-shop"), queued: 4)
        XCTAssertEqual(flowing, RepoSituation(status: .done, word: "Flowing", cause: "2 working, 4 queued", live: true))
        XCTAssertEqual(flowing.spoken, "Flowing, 2 working, 4 queued")

        let paused = ReposPage.situation(try repo(page, "docs-site"), queued: 0)
        XCTAssertEqual(paused.word, "Paused by you")
        XCTAssertEqual(paused.status, .idle)
        XCTAssertTrue(paused.cause?.hasSuffix(": docs freeze until the release") == true, paused.cause ?? "")
        XCTAssertEqual(try repo(page, "docs-site").pause?.buttonTitle, "Resume", "a paused repo offers Resume")
        XCTAssertEqual(try repo(page, "web-shop").pause?.buttonTitle, "Pause")

        let attention = ReposPage.situation(try repo(page, "billing-api"), queued: 2)
        XCTAssertEqual(attention.word, "Not working")
        XCTAssertEqual(attention.status, .problem)
        XCTAssertEqual(attention.cause, page.cards[2].statusLine, "the card's line is the Situation's cause")
        XCTAssertTrue(attention.cause?.lowercased().contains("fetch") == true, attention.cause ?? "")
        XCTAssertTrue(try repo(page, "billing-api").health.showsBox, "the Needs attention box opens its content")
        XCTAssertFalse(try repo(page, "web-shop").health.showsBox)
    }

    func testAWarningNeedsAttentionAndAPauseWithNoReasonOrTimeSaysPausedAlone() throws {
        var web = try repo(page(), "web-shop")
        web.health = RepoHealth(status: .needsAttention, problems: [.init(id: "w", severity: .warning, title: "WORKFLOW.md is missing")])
        let attention = ReposPage.situation(web, queued: 0)
        XCTAssertEqual(attention.word, "Needs attention")
        XCTAssertEqual(attention.status, .you)
        XCTAssertEqual(ReposPage.card(web, queued: 0).statusLine, "WORKFLOW.md is missing")

        web.health = RepoHealth(status: .healthy)
        web.pause = RepoPauseControl(key: "web-shop", state: .paused(reasons: [], since: nil))
        XCTAssertEqual(ReposPage.situation(web, queued: 0), RepoSituation(status: .idle, word: "Paused by you"))
        XCTAssertEqual(ReposPage.card(web, queued: 0).statusLine, "Paused by you")
        XCTAssertNil(RepoPauseControl(key: "web-shop", state: .dispatching).since)
    }

    func testARepoNotCheckedSaysWhy() throws {
        let window = ReposList.window(status: .stopped, poll: nil, config: config, now: now, isDirectory: { _ in false }) { _ in .blocked("") }
        let page = ReposPage(window: window)
        let web = try repo(page, "web-shop")
        XCTAssertEqual(ReposPage.situation(web, queued: 0), RepoSituation(status: .idle, word: "Not checked", cause: "Symphony is stopped"))
        XCTAssertEqual(page.cards.first?.statusLine, "Not checked")
    }

    func testTheSectionMenuIsSourceLinearWorkflowReviewThenInfrastructure() throws {
        // Infrastructure (SY-9) is last, after Review, and is edited in place on the page: no Edit sheet, no group.
        XCTAssertEqual(RepoSection.allCases.map(\.title), ["Source", "Linear", "Workflow", "Review", "Infrastructure"])
        XCTAssertEqual(RepoSection.first, .source)
        XCTAssertEqual(RepoSection.allCases.map(\.edit), [.source, .routing, nil, .review, nil])
        let page = try page()
        XCTAssertEqual(page.groups(try repo(page, "web-shop"), section: .infrastructure), [])
        for section in RepoSection.allCases {
            XCTAssertFalse(section.symbol.isEmpty)
            XCTAssertEqual(section.id, section.rawValue)
        }
    }

    // MARK: - c6: each section's facts and actions

    func testSourceHasKindRepositoryCloneWithRevealBaseBranchRemoveCloneAndDisconnect() throws {
        let page = try page()
        let web = page.groups(try repo(page, "web-shop"), section: .source)
        XCTAssertEqual(web.map(\.title), ["Source", "GitHub jobs", "Connection"], "a local folder has no clone to remove")
        XCTAssertEqual(web[0].edit, .source, "Source keeps its Edit…")
        XCTAssertEqual(web[0].rows.map(\.label), ["Kind", "Repository", "Folder", "Base branch"])
        XCTAssertEqual(web[0].rows.map(\.value), ["Local folder", "acme/web-shop", "/Projects/web-shop", "main"])
        XCTAssertEqual(web[0].rows[1].actions.map(\.kind), [.openOnGitHub(URL(string: "https://github.com/acme/web-shop")!)])
        XCTAssertEqual(web[0].rows[2].actions.map(\.kind), [.reveal(path: "/Projects/web-shop")])
        XCTAssertEqual(web[0].rows[2].actions.map(\.title), ["Reveal in Finder"])
        XCTAssertEqual(web[2].rows.first?.actions.map(\.kind), [.disconnect])
        XCTAssertEqual(web[2].rows.first?.actions.first?.title, "Disconnect…")
        XCTAssertEqual(web[2].rows.first?.actions.first?.destructive, true)

        let docs = page.groups(try repo(page, "docs-site"), section: .source)
        XCTAssertEqual(docs.map(\.title), ["Source", "Clone", "Connection"])
        XCTAssertEqual(docs[0].rows.map(\.label), ["Kind", "Repository", "Clone", "Base branch"])
        XCTAssertEqual(docs[0].rows[0].value, "Managed clone")
        let remove = try XCTUnwrap(docs[1].rows.first?.actions.first)
        XCTAssertEqual(remove.kind, .removeClone)
        XCTAssertEqual(remove.title, "Remove Clone…")
        XCTAssertNil(remove.disabledReason)
        XCTAssertEqual(remove.help, "Delete Symphony's clone at /Clones/repos/acme/docs-site.")
    }

    func testABlockedCloneSaysWhyAndANotClonedOneOffersNoRemoval() throws {
        var docs = try repo(page(), "docs-site")
        docs.actions.cloneRemoval = .blocked("An agent uses it.")
        let blocked = try XCTUnwrap(ReposPage.sourceGroups(docs).first { $0.title == "Clone" }?.rows.first)
        XCTAssertNil(blocked.detail, "the reason is the row's line: no detail beside it")
        XCTAssertEqual(blocked.disabledReason, "An agent uses it.", "the row says why its button is off, under its label")
        XCTAssertEqual(blocked.actions.first?.disabledReason, "An agent uses it.")
        XCTAssertNil(blocked.actions.first?.help)
        Self.assertEachReasonShowsOnce(ReposPage.sourceGroups(docs))

        docs.source = RepoDetail.Source(kind: .managed, notCloned: true, baseBranch: ReposList.defaultBranchLine, managedGitHub: "acme/docs-site")
        docs.github = nil
        let groups = ReposPage.sourceGroups(docs)
        XCTAssertEqual(groups.map(\.title), ["Source", "Connection"])
        XCTAssertEqual(groups[0].rows.map(\.label), ["Kind", "Clone", "Base branch"])
        XCTAssertEqual(groups[0].rows[1].value, ReposList.notClonedLine)
        XCTAssertFalse(groups[0].rows[2].mono, "origin's default branch is words, not a branch name")

        docs.source = RepoDetail.Source(kind: .local, baseBranch: "main")
        XCTAssertEqual(ReposPage.sourceGroups(docs)[0].rows.map(\.label), ["Kind", "Base branch"], "a folder Symphony doesn't know")
    }

    func testLinearHasTeamProjectLabelsAssigneeAndStatesUnderItsSentence() throws {
        let page = try page()
        let web = page.groups(try repo(page, "web-shop"), section: .linear)
        XCTAssertEqual(web.map(\.title), ["Linear routing"])
        XCTAssertEqual(web[0].edit, .routing)
        XCTAssertEqual(web[0].rows.map(\.label), ["Team", "Project", "Label", "States"])
        XCTAssertEqual(web[0].rows.map(\.value), ["SHOP", "Web Shop", "symphony", "Todo, In Progress, Rework, Merging → Done"])
        XCTAssertEqual(
            web[0].footer,
            "Issues in Web Shop of team SHOP with label symphony go to web-shop. It also takes the issues no other repo's route matches."
        )
        // All five: team, project, labels, assignee and the states every repo shares.
        let billing = page.groups(try repo(page, "billing-api"), section: .linear)[0]
        XCTAssertEqual(billing.rows.map(\.label), ["Team", "Project", "Label", "Assignee", "States"])
        XCTAssertEqual(billing.rows.map(\.value), ["BIL", "Billing", "backend", "me", "Todo, In Progress, Rework, Merging → Done"])
        let states = try XCTUnwrap(billing.rows.last)
        XCTAssertEqual(states.detail, "Picked up → done. The same for every repo, set in symphony.yml.")
        XCTAssertTrue(states.actions.isEmpty, "the states are read only")
        // The same states on every repo's page.
        let docs = page.groups(try repo(page, "docs-site"), section: .linear)[0]
        XCTAssertEqual(docs.rows.last?.value, "Todo, In Progress, Rework, Merging → Done")
    }

    func testWithoutAReadableSymphonyYMLLinearHasNoStatesRow() throws {
        let data = try stateData()
        guard case let .state(snapshot) = SymphonyState.poll(data: data, statusCode: 200) else { return XCTFail("no state") }
        let repos = try Data(contentsOf: Self.fixture.appendingPathComponent("api/v1/repos.json"))
        let window = ReposList.window(
            status: .running(snapshot, external: false), poll: ReposAPI.poll(data: repos, statusCode: 200),
            config: ReposConfig(path: "", repos: .noPath), now: now, isDirectory: { _ in true }
        ) { _ in .blocked("") }
        let page = ReposPage(window: window)
        XCTAssertNil(page.issueStates)
        XCTAssertFalse(page.groups(try repo(page, "web-shop"), section: .linear)[0].rows.map(\.label).contains("States"))
    }

    func testTheStatesAreReadFromIssuesStatesWithSymphonysDefaultsForAMissingKey() throws {
        XCTAssertEqual(try IssueStates.read(in: "repositories: []\n"), .defaults, "no issues: section")
        XCTAssertEqual(try IssueStates.read(in: "issues:\n  provider: linear\n"), .defaults, "no states:")
        XCTAssertEqual(
            try IssueStates.read(in: """
            # comment
            issues:
              provider: linear
              linear:
                api_key: $LINEAR_API_KEY
                scope:
                  team: ENG
              states:
                terminal:
                  - Done
                  - "Won't Do"
                code_review: Code Review
            repositories: []
            """),
            IssueStates(terminal: ["Done", "Won't Do"]),
            "a block list"
        )
        XCTAssertEqual(
            try IssueStates.read(in: "issues:\n  states:\n    terminal: [Done, Canceled]\n"),
            IssueStates(terminal: ["Done", "Canceled"])
        )
        XCTAssertEqual(IssueStates.defaults.line, "Todo, In Progress, Rework, Merging → Closed, Cancelled, Canceled, Duplicate, Done")
        XCTAssertThrowsError(try IssueStates.read(in: "issues: {states: {}}\n"), "a flow mapping")
        XCTAssertThrowsError(try IssueStates.read(in: "issues:\n  states: {terminal: [Done]}\n"), "an inline states:")
    }

    func testGitHubJobsHasEachSystemsLabelToCopyOrWhyTheRepoHasNone() throws {
        let page = try page()
        let web = try XCTUnwrap(page.groups(try repo(page, "web-shop"), section: .source).first { $0.title == "GitHub jobs" })
        XCTAssertEqual(web.rows.map(\.label), ["Linux label", "macOS label"])
        XCTAssertEqual(web.rows.map(\.value), ["symphony-linux", "symphony-macos"])
        XCTAssertEqual(web.rows[1].actions.map(\.kind), [.copy("symphony-macos")])

        let billing = try XCTUnwrap(page.groups(try repo(page, "billing-api"), section: .source).first { $0.title == "GitHub jobs" })
        XCTAssertEqual(billing.rows.map(\.label), ["Off"])
        XCTAssertTrue(billing.rows[0].detail?.hasPrefix("Set \"Require approval") == true)
        XCTAssertEqual(billing.rows[0].tone, .problem)
        let settings = try XCTUnwrap(URL(string: "https://github.com/acme/billing-api/settings/actions"))
        XCTAssertEqual(billing.rows[0].actions.map(\.kind), [.openOnGitHub(settings)])

        XCTAssertFalse(page.groups(try repo(page, "docs-site"), section: .source).contains { $0.title == "GitHub jobs" }, "no VM takes jobs")
    }

    func testWorkflowHasTheFileWithPreviewItsLastReadAndTheRunningAgentsWithStop() throws {
        let page = try page()
        let web = page.groups(try repo(page, "web-shop"), section: .workflow)
        XCTAssertEqual(web.map(\.title), ["WORKFLOW.md", "Activity"])
        XCTAssertNil(web[0].edit, "WORKFLOW.md isn't in symphony.yml: nothing to edit here")
        XCTAssertEqual(web[0].rows.map(\.label), ["WORKFLOW.md", "Last read"])
        XCTAssertEqual(web[0].rows[0].value, "Valid")
        XCTAssertEqual(web[0].rows[0].actions.map(\.kind), [.preview(path: "/Projects/web-shop/WORKFLOW.md")])
        XCTAssertEqual(web[0].rows[0].actions.first?.title, "Preview")
        XCTAssertNil(web[0].rows[0].actions.first?.disabledReason)
        XCTAssertNotNil(web[0].rows[1].value)
        XCTAssertEqual(web[1].rows.map(\.label), ["SHOP-410", "SHOP-412"])
        XCTAssertTrue(web[1].rows[0].value?.hasPrefix("Running for ") == true, web[1].rows[0].value ?? "")
        XCTAssertEqual(
            web[1].rows[0].actions.map(\.kind),
            [.revealWorktree(path: "/Projects/symphony-workspaces/web-shop/SHOP-410"), .stop(issueIdentifier: "SHOP-410")]
        )
        XCTAssertEqual(web[1].rows[0].actions.map(\.title), ["Reveal Worktree", "Stop"])

        let docs = page.groups(try repo(page, "docs-site"), section: .workflow)
        XCTAssertEqual(docs[1].rows.map(\.value), [ReposList.noAgentsLine])

        let billing = page.groups(try repo(page, "billing-api"), section: .workflow)
        XCTAssertEqual(billing[0].rows[1].tone, .problem, "the failed fetch shows in red")

    }

    func testAMissingWorkflowCantBePreviewedAndAnAgentListProblemSaysWhy() throws {
        var web = try repo(page(), "web-shop")
        web.live = .status(
            workflow: RepoField("Status", "Missing", tone: .problem), lastFetch: RepoField("Last fetch", "None yet"), agents: [],
            agentsProblem: "Symphony couldn't list its running agents: timeout"
        )
        let groups = ReposPage.workflowGroups(web, canStart: false)
        XCTAssertNotNil(groups[0].rows[0].actions.first?.disabledReason)
        XCTAssertEqual(groups[1].rows.map(\.detail), ["Symphony couldn't list its running agents: timeout"])
        XCTAssertEqual(groups[1].rows.first?.tone, .problem)
        // An agent on an SSH worker has no worktree on this Mac to reveal: Stop alone.
        web.live = .status(
            workflow: RepoField("Status", "Valid"), lastFetch: RepoField("Last fetch", "None yet"),
            agents: [.init(issueIdentifier: "TP-7", workerHost: "worker-1")], agentsProblem: nil
        )
        web.workflowPath = nil
        let worker = ReposPage.workflowGroups(web, canStart: false)
        XCTAssertTrue(worker[0].rows[0].actions.isEmpty, "Symphony didn't say where WORKFLOW.md is")
        XCTAssertEqual(worker[1].rows.first?.label, "TP-7 · on worker-1")
        XCTAssertEqual(worker[1].rows.first?.actions.map(\.kind), [.stop(issueIdentifier: "TP-7")])
    }

    func testSourceShowsInternetAccessOnlyWhileItIsOpen() throws {
        let fixture = try String(contentsOf: Self.fixture.appendingPathComponent("config/symphony.yml"), encoding: .utf8)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("symphony.yml")
        try fixture.replacingOccurrences(of: "  - key: docs-site\n", with: "  - key: docs-site\n    internet_access: open\n")
            .write(to: path, atomically: true, encoding: .utf8)
        let window = ReposList.window(
            status: .stopped, poll: nil, config: ReposConfig.read(path: path.path), now: now, isDirectory: { _ in false }
        ) { _ in .blocked("") }
        let page = ReposPage(window: window)

        let open = try repo(page, "docs-site")
        XCTAssertEqual(open.internetAccess, .open)
        let row = try XCTUnwrap(ReposPage.sourceGroups(open)[0].rows.last)
        XCTAssertEqual(row.label, "Internet access")
        XCTAssertEqual(row.value, "Open")
        XCTAssertFalse(ReposPage.sourceGroups(try repo(page, "web-shop"))[0].rows.map(\.label).contains("Internet access"))
    }

    func testWhileSymphonyIsStoppedWorkflowFoldsIntoOneLineWithStartSymphony() throws {
        let window = ReposList.window(status: .stopped, poll: nil, config: config, now: now, isDirectory: { _ in false }) { _ in .blocked("") }
        let web = try repo(ReposPage(window: window), "web-shop")
        let off = ReposPage(window: window, canStart: false).groups(web, section: .workflow)
        XCTAssertEqual(off.map(\.title), ["WORKFLOW.md and activity"])
        XCTAssertEqual(off[0].rows.first?.detail, ReposList.stoppedLine)
        XCTAssertEqual(off[0].rows.first?.actions.map(\.kind), [.startSymphony])
        XCTAssertNotNil(off[0].rows.first?.actions.first?.disabledReason)
        let on = ReposPage(window: window, canStart: true).groups(web, section: .workflow)
        XCTAssertNil(on[0].rows.first?.actions.first?.disabledReason)

        var starting = web
        starting.live = .folded(line: "Symphony is starting…", canStart: false)
        XCTAssertTrue(ReposPage.workflowGroups(starting, canStart: true)[0].rows[0].actions.isEmpty)
    }

    func testReviewHasManualReviewWithItsEdit() throws {
        let page = try page()
        let web = page.groups(try repo(page, "web-shop"), section: .review)
        XCTAssertEqual(web.map(\.title), ["Review"])
        XCTAssertEqual(web[0].edit, .review)
        XCTAssertEqual(web[0].rows.map(\.label), ["Manual review"])
        XCTAssertEqual(web[0].rows.first?.value, "On")
        XCTAssertEqual(page.groups(try repo(page, "billing-api"), section: .review)[0].rows.first?.value, "Off")

        var unknown = try repo(page, "web-shop")
        unknown.manualReview = nil
        XCTAssertEqual(ReposPage.reviewGroup(unknown).rows.first?.value, "Not in symphony.yml")
    }

    func testEditAndDisconnectSayWhyTheyAreOffWithoutSymphonyYML() throws {
        let data = try stateData()
        guard case let .state(snapshot) = SymphonyState.poll(data: data, statusCode: 200) else { return XCTFail("no state") }
        let repos = try Data(contentsOf: Self.fixture.appendingPathComponent("api/v1/repos.json"))
        let window = ReposList.window(
            status: .running(snapshot, external: false), poll: ReposAPI.poll(data: repos, statusCode: 200),
            config: ReposConfig(path: "", repos: .noPath), now: now, isDirectory: { _ in true }
        ) { _ in .blocked("") }
        let web = try repo(ReposPage(window: window), "web-shop")
        XCTAssertEqual(web.actions.editProblem, "Set the symphony.yml path in Settings first.")
        let disconnect = ReposPage.sourceGroups(web).last?.rows.first?.actions.first
        XCTAssertEqual(disconnect?.disabledReason, "Set the symphony.yml path in Settings first.")
        Self.assertEachReasonShowsOnce(ReposPage.sourceGroups(web))
    }

    /// A button that is off says why under itself, so no row says the same reason again as its line (SY-4 QA): in every
    /// section, with Remove Clone, Disconnect, Start Symphony and Preview off.
    func testAReasonAButtonIsOffForShowsOnce() throws {
        var docs = try repo(page(), "docs-site")
        docs.actions.cloneRemoval = .blocked("An agent uses it.")
        docs.actions.disconnectProblem = "Set the symphony.yml path in Settings first."
        docs.live = .status(
            workflow: RepoField("Status", "Missing", tone: .problem), lastFetch: RepoField("Last fetch", "None yet"), agents: [],
            agentsProblem: nil
        )
        docs.workflowPath = "/Clones/repos/acme/docs-site/WORKFLOW.md"
        let page = try page()
        let groups = RepoSection.allCases.flatMap { page.groups(docs, section: $0) }
        XCTAssertTrue(groups.flatMap(\.rows).flatMap(\.actions).contains { $0.disabledReason != nil })
        Self.assertEachReasonShowsOnce(groups)

        let window = ReposList.window(status: .stopped, poll: nil, config: config, now: now, isDirectory: { _ in false }) { _ in .blocked("") }
        let stopped = try repo(ReposPage(window: window), "web-shop")
        Self.assertEachReasonShowsOnce(ReposPage(window: window, canStart: false).groups(stopped, section: .workflow))
    }

    private static func assertEachReasonShowsOnce(_ groups: [RepoGroup], file: StaticString = #filePath, line: UInt = #line) {
        for row in groups.flatMap(\.rows) {
            for reason in row.actions.compactMap(\.disabledReason) {
                XCTAssertNotEqual(row.detail, reason, "\(row.label) says why its button is off twice", file: file, line: line)
            }
            // A row whose buttons are all off says why once, as its line under the label.
            if row.actions.allSatisfy({ $0.disabledReason != nil }), let first = row.actions.first {
                XCTAssertEqual(row.disabledReason, first.disabledReason, "\(row.label) says why on its line", file: file, line: line)
            }
        }
    }

    func testARowMadeFromAFieldKeepsItsValueDetailAndTone() {
        let row = RepoRow(RepoField("Last fetch", "Failed", detail: "boom", tone: .problem))
        XCTAssertEqual(row.id, "Last fetch")
        XCTAssertEqual(row.value, "Failed")
        XCTAssertEqual(row.detail, "boom")
        XCTAssertEqual(row.tone, .problem)
        XCTAssertFalse(row.mono)
        XCTAssertEqual(RepoGroup("Clone", rows: []).id, "Clone")
    }
}
