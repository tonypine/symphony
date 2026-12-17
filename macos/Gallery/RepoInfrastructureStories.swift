import SwiftUI
import SymphonyBarCore
import SymphonyBarUI

// The Repos page's Infrastructure section (SY-9), from the fixtures QA walks and the app draws: `repos-infrastructure`
// (mayor-profile with production on br-se1-a and staging on windows-vm, both live; docs-site and billing-api with no
// environment), `repos-infrastructure-provisioning` (production mid-deploy) and `repos-infrastructure-failed`
// (production's deploy failed). Each story is one state of the prototype's section
// (`docs/design/prototypes/repos-infrastructure`, Page = Repos, Section = Infrastructure): none, provider, host,
// environment, provisioning, live, failed, and the Save sheet of a revision that loses data.

/// The fixtures' clock: Thursday 3 December 2026, 06:15 UTC.
private let repoInfrastructureNow = ISO8601DateFormatter().date(from: "2026-12-03T06:15:00Z")!

/// The fixture `name`'s Repos page: its state and repos as Symphony serves them, its `symphony.yml` as the app reads it.
@MainActor
func galleryRepoInfrastructurePage(_ name: String) -> ReposPage {
    let fixture = here.appendingPathComponent("../Tests/Fixtures/director-app/\(name)").standardizedFileURL
    let api = fixture.appendingPathComponent("api/v1")
    let stateData = try! Data(contentsOf: api.appendingPathComponent("state.json"))
    guard case let .state(snapshot) = SymphonyState.poll(data: stateData, statusCode: 200) else {
        fatalError("the \(name) fixture doesn't read as a state")
    }
    let window = ReposList.window(
        status: .running(snapshot, external: false),
        poll: ReposAPI.poll(data: try! Data(contentsOf: api.appendingPathComponent("repos.json")), statusCode: 200),
        config: ReposConfig.read(path: fixture.appendingPathComponent("config/symphony.yml").path), now: repoInfrastructureNow,
        isDirectory: { _ in true }, cloneRemoval: { _ in .blocked("") }
    )
    return ReposPage(window: window, queued: ReposPage.queuedCounts(OverviewState.decode(stateData)?.slotWaiting ?? []))
}

/// `repos-infrastructure` before its first deploy: production alone, saved.
let savedInfrastructureFixture = "repos-infrastructure saved"

/// `repos-infrastructure` live, with the app put up by hand that its host can't remove.
let refusedInfrastructureFixture = "repos-infrastructure refused"

/// The fixture `name`'s three infrastructure reads, at the fixtures' clock.
@MainActor
func galleryRepoInfrastructure(_ name: String) -> RepoInfrastructure {
    guard name != savedInfrastructureFixture else {
        let live = galleryRepoInfrastructure("repos-infrastructure")
        var production = live.environments.environments[0]
        (production.status, production.appliedRevisionID, production.live, production.deploy) = ("draft", nil, nil, nil)
        production.revision?.number = 1
        production.health = [:]
        return RepoInfrastructure(providers: live.providers, hosts: live.hosts, environments: InfrastructureEnvironments(environments: [production]), now: repoInfrastructureNow)
    }
    if name == refusedInfrastructureFixture {
        let live = galleryRepoInfrastructure("repos-infrastructure")
        var environments = live.environments
        environments.environments[0].cause = "shop-by-hand: docker stop: site did not end within 30 seconds."
        return RepoInfrastructure(providers: live.providers, hosts: live.hosts, environments: environments, now: repoInfrastructureNow)
    }
    let api = here.appendingPathComponent("../Tests/Fixtures/director-app/\(name)/api/v1/infrastructure").standardizedFileURL
    let read = { (file: String) in try! Data(contentsOf: api.appendingPathComponent("\(file).json")) }
    guard let providers = InfrastructureProviders.decode(read("providers")), let hosts = InfrastructureHosts.decode(read("hosts")),
        let environments = InfrastructureEnvironments.decode(read("environments"))
    else { fatalError("the \(name) fixture doesn't read as the infrastructure reads") }
    return RepoInfrastructure(providers: providers, hosts: hosts, environments: environments, now: repoInfrastructureNow)
}

/// The walk on docs-site at `step`, on Magalu's br-se1-a, or a new host there.
@MainActor
func galleryInfrastructureFlow(_ step: InfrastructureStep, newHost: Bool = false) -> InfrastructureFlow {
    var draft = InfrastructureDraft(repositoryID: "docs-site", name: "production", accountID: "pac_01M8X6A", domainAccountID: "dpa_01M8X6E")
    draft.host = newHost ? .new(region: "br-se1", sizeID: "cloud-bs1.small") : .existing("hst_01M8X6G")
    if step == .environment { draft.domainName = "docs.mayor.com.br" }
    return InfrastructureFlow(repository: "docs-site", step: step, draft: draft)
}

/// The page on `repo`'s Infrastructure section in a window `window` pt wide, beside the sidebar, drawn unscrolled.
@MainActor
func repoInfrastructureScreen(
    _ fixture: String, repo: String, flow: InfrastructureFlow? = nil, window: CGFloat
) -> some View {
    ReposPageView(
        page: galleryRepoInfrastructurePage([savedInfrastructureFixture, refusedInfrastructureFixture].contains(fixture) ? "repos-infrastructure" : fixture), selection: repo, section: .infrastructure, actions: .none, scrolls: false,
        infrastructure: RepoInfrastructureContent(repository: repo, section: galleryRepoInfrastructure(fixture), flow: flow)
    )
        .inPageContainer()
    .environment(\.offscreenSnapshot, true)
    .frame(width: window - DesignTokens.Layout.sidebarWidth, alignment: .top)
    .fixedSize(horizontal: false, vertical: true)
    .background(DesignTokens.Surface.window.color)
}

/// The section's states, by name: none, provider, host (an existing one, and a new one), environment, provisioning,
/// live and failed.
@MainActor
let repoInfrastructureStates: [(name: String, fixture: String, repo: String, flow: InfrastructureFlow?)] = [
    ("repos-infrastructure-none", "repos-infrastructure", "docs-site", nil),
    ("repos-infrastructure-provider", "repos-infrastructure", "docs-site", galleryInfrastructureFlow(.provider)),
    ("repos-infrastructure-host", "repos-infrastructure", "docs-site", galleryInfrastructureFlow(.host)),
    ("repos-infrastructure-host-new", "repos-infrastructure", "docs-site", galleryInfrastructureFlow(.host, newHost: true)),
    ("repos-infrastructure-environment", "repos-infrastructure", "docs-site", galleryInfrastructureFlow(.environment)),
    ("repos-infrastructure-saved", savedInfrastructureFixture, "mayor-profile", nil),
    ("repos-infrastructure-refused", refusedInfrastructureFixture, "mayor-profile", nil),
    ("repos-infrastructure-provisioning", "repos-infrastructure-provisioning", "mayor-profile", nil),
    ("repos-infrastructure-live", "repos-infrastructure", "mayor-profile", nil),
    ("repos-infrastructure-failed", "repos-infrastructure-failed", "mayor-profile", nil),
]

/// The Save sheet of production losing Redis and half of Postgres's disk.
@MainActor
func repoInfrastructureDataLossSheet() -> some View {
    InfrastructureDataLossSheet(
        loss: InfrastructureDataLoss(
            environment: "production", lines: ["Postgres's disk shrinks from 20 GB to 10 GB.", "Redis and its data are removed."]
        ),
        confirm: {}, cancel: {}
    )
    .background(DesignTokens.Surface.window.color)
}

/// The deploy's sheet of production, in each of its states, with the plan the fixture QA walks answers.
@MainActor
func repoInfrastructureDeploySheets() -> [(name: String, sheet: InfrastructureDeploySheet)] {
    let digest = InfrastructureChange.init(what:from:to:)
    let commit = "b81e6f24c09d7a3355e6f7a8b9c0d1e2f3a4b5c6"
    let update = InfrastructureDeployPlan(commit: commit, title: "Publish decrees from the API", changes: [
        digest("api", "51c8e07d93ab", "d4a96f1370be"), digest("site", "0c7be21f5a84", "7e35b9d8c162"),
        digest("worker", "aa10f4c36e57", "18fd62b7e093"), digest("migration", nil, "node dist/migrate.js"),
    ])
    let first = InfrastructureDeployPlan(commit: commit, title: update.title, changes: [
        digest("api", nil, "d4a96f1370be"), digest("site", nil, "7e35b9d8c162"), digest("worker", nil, "18fd62b7e093"),
        digest("postgres", nil, "started"), digest("redis", nil, "started"), digest("migration", nil, "node dist/migrate.js"),
        digest("address", nil, "mayor.com.br"),
    ])
    let phases: [(String, InfrastructureDeploySheet.Phase)] = [
        ("reading", .reading), ("first", .ready(first)), ("update", .ready(update)), ("starting", .starting(update)),
        ("refused", .refused(["ghcr.io/tonypine/mayor-profile-api has no image for b81e6f2.", "Symphony has no image pull credential."])),
    ]
    return phases.map { ("repos-infrastructure-deploy-\($0.0)", InfrastructureDeploySheet(environmentID: "env_01M8X6R", name: "production", phase: $0.1)) }
}
