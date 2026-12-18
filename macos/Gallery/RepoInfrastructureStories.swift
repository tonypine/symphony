import SwiftUI
import SymphonyBarCore
import SymphonyBarUI

// The Repos page's Infrastructure section (SY-9), from the fixtures QA walks and the app draws: `repos-infrastructure`
// (mayor-profile with production on a PC's own VM, linux-vm, and staging on br-se1-a, both live; docs-site and
// billing-api with no environment), `repos-infrastructure-provisioning` (production mid-deploy) and
// `repos-infrastructure-failed` (production's deploy failed); the live version serves through both. Each story is one state of the prototype's section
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

/// `repos-infrastructure` live with the site a person put up by hand, as Symphony took it over: no commit is known.
let byHandInfrastructureFixture = "repos-infrastructure by hand"

/// `repos-infrastructure` with production's API unhealthy, and with a domain saved that is not deployed.
let unhealthyInfrastructureFixture = "repos-infrastructure unhealthy"

/// `repos-infrastructure` with production's host not heard.
let silentInfrastructureFixture = "repos-infrastructure silent"

/// `repos-infrastructure` with production's address answering an error, put back on its version a while ago, and with a
/// switch that waits for what Cloudflare may still do.
let unansweredInfrastructureFixture = "repos-infrastructure unanswered"
let correctedInfrastructureFixture = "repos-infrastructure corrected"
let lateInfrastructureFixture = "repos-infrastructure late"

/// `repos-infrastructure` while a site put up by hand is taken over, and when it was not.
let takingOverInfrastructureFixture = "repos-infrastructure taking over"
let notTakenOverInfrastructureFixture = "repos-infrastructure not taken over"

/// `repos-infrastructure` while production moves to another host, down for maintenance, when the move failed, and when it left
/// the old copy of the data.
let movingInfrastructureFixture = "repos-infrastructure moving"
let notMovedInfrastructureFixture = "repos-infrastructure not moved"
let movedInfrastructureFixture = "repos-infrastructure moved"

/// The steps of the move to sites-1 with `current` under way: those before it done.
private func moveSteps(current: Int, failed: Bool = false) -> [InfrastructureEnvironment.Step] {
    let titles = [
        "Get sites-1 ready", "Stop the site and show a maintenance page", "Copy the data from linux-vm", "Check the copy and start the site on sites-1", "Send visitors to sites-1",
        "Check that the site answers", "Allow changes again",
    ]
    return titles.enumerated().map { position, title in
        let state: InfrastructureEnvironment.Step.State = position < current ? .done : position > current ? .pending : failed ? .failed : .current
        return .init(title: title, state: state, seconds: position < current ? [48, 31, 22, 35, 4, 6, 2][position] : failed && position == current ? 22 : nil)
    }
}

private let infrastructureVariants = [
    movingInfrastructureFixture, notMovedInfrastructureFixture, movedInfrastructureFixture,
    savedInfrastructureFixture, refusedInfrastructureFixture, byHandInfrastructureFixture, unhealthyInfrastructureFixture,
    silentInfrastructureFixture, takingOverInfrastructureFixture, notTakenOverInfrastructureFixture,
    unansweredInfrastructureFixture, correctedInfrastructureFixture, lateInfrastructureFixture,
]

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
        environments.environments[0].cause = "The old copy of the site could not be removed: Docker could not stop it: tried to kill container, but did not receive an exit event. Symphony tries again by itself."
        return RepoInfrastructure(providers: live.providers, hosts: live.hosts, environments: environments, now: repoInfrastructureNow)
    }
    if name == lateInfrastructureFixture {
        let deploying = galleryRepoInfrastructure("repos-infrastructure-provisioning")
        var environments = deploying.environments
        var steps = environments.environments[0].steps.map { InfrastructureEnvironment.Step(title: $0.title, state: .done, seconds: $0.seconds ?? 6) }
        let last = steps.removeLast()
        steps.append(.init(title: "\(last.title). Cloudflare gave no answer to a change of the address, and may still make it: the version before stays up until 14:50 UTC", state: .current))
        environments.environments[0].steps = steps
        return RepoInfrastructure(providers: deploying.providers, hosts: deploying.hosts, environments: environments, now: repoInfrastructureNow)
    }
    if [unansweredInfrastructureFixture, correctedInfrastructureFixture].contains(name) {
        let live = galleryRepoInfrastructure("repos-infrastructure")
        var environments = live.environments
        let putBack = "At 14:32 UTC the tunnel sent mayor.com.br to http://site-old:3000, which is not what Symphony set: Symphony put it back."
        environments.environments[0].addressUnanswered = name == unansweredInfrastructureFixture
        environments.environments[0].cause = name == unansweredInfrastructureFixture ? "mayor.com.br answers 502 from outside." : putBack
        return RepoInfrastructure(providers: live.providers, hosts: live.hosts, environments: environments, now: repoInfrastructureNow)
    }
    if [unhealthyInfrastructureFixture, silentInfrastructureFixture, takingOverInfrastructureFixture, notTakenOverInfrastructureFixture].contains(name) {
        let live = galleryRepoInfrastructure("repos-infrastructure")
        var production = live.environments.environments[0]
        var hosts = live.hosts
        switch name {
        case unhealthyInfrastructureFixture:
            production.health["api"] = "unhealthy"
            production.revision?.domain?.name = "new.mayor.com.br"
            production.appliedRevisionID = "enr_01M8X6Q"
        case silentInfrastructureFixture:
            production.hostSilent = true
            if let host = hosts.hosts.firstIndex(where: { $0.id == production.hostID }) {
                hosts.hosts[host].lastReportedAt = repoInfrastructureNow.addingTimeInterval(-40 * 60)
            }
        default:
            (production.live, production.deploy, production.appliedRevisionID, production.health) = (nil, nil, nil, [:])
            (production.status, production.adoption) = name == takingOverInfrastructureFixture ? ("applying", .running) : ("failed", .failed)
            if production.adoption == .failed { production.cause = "The host is not connected." }
        }
        return RepoInfrastructure(providers: live.providers, hosts: hosts, environments: InfrastructureEnvironments(environments: [production]), now: repoInfrastructureNow)
    }
    if [movingInfrastructureFixture, notMovedInfrastructureFixture, movedInfrastructureFixture].contains(name) {
        let live = galleryRepoInfrastructure("repos-infrastructure")
        var (environments, hosts) = (live.environments, live.hosts)
        var sites = hosts.hosts.first { $0.id == environments.environments[0].hostID }!
        (sites.id, sites.name) = ("hst_sites", "sites-1")
        hosts.hosts.append(sites)
        var move = InfrastructureMove(id: "mov_1", state: .running, from: "linux-vm", to: "sites-1")
        switch name {
        case movingInfrastructureFixture:
            (move.steps, move.canStop, move.saving) = (moveSteps(current: 2), true, false)
            // While the site is down for maintenance its host keeps every service of it stopped and says them paused;
            // only its data runs, for the copy.
            for service in ["site", "api", "worker"] { environments.environments[0].health[service] = "paused" }
            environments.environments[0].status = "applying"
        case notMovedInfrastructureFixture:
            (move.state, move.steps, move.deployID) = (.failed, moveSteps(current: 2, failed: true), environments.environments[0].deploy?.id)
            move.finishedAt = repoInfrastructureNow.addingTimeInterval(-120)
            environments.environments[0].status = "failed"
            environments.environments[0].cause = "The data could not be copied: postgres: no space left on device."
        default:
            (move.state, move.oldCopy) = (.done, .kept)
            environments.environments[0].hostID = "hst_sites"
        }
        environments.environments[0].steps = move.steps
        environments.environments[0].move = move
        return RepoInfrastructure(providers: live.providers, hosts: hosts, environments: environments, now: repoInfrastructureNow)
    }
    if name == byHandInfrastructureFixture {
        let live = galleryRepoInfrastructure("repos-infrastructure")
        var production = live.environments.environments[0]
        (production.live, production.deploy) = (InfrastructureDeploy(id: "dep_01M8X7A", commit: "", state: "live", address: "mayor.com.br", services: ["api", "site", "worker", "postgres", "redis"]), nil)
        return RepoInfrastructure(providers: live.providers, hosts: live.hosts, environments: InfrastructureEnvironments(environments: [production]), now: repoInfrastructureNow)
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
    if step == .environment { draft.domainName = "docs.tp.dev.br" }
    return InfrastructureFlow(repository: "docs-site", step: step, draft: draft)
}

/// The page on `repo`'s Infrastructure section in a window `window` pt wide, beside the sidebar, drawn unscrolled.
@MainActor
func repoInfrastructureScreen(
    _ fixture: String, repo: String, flow: InfrastructureFlow? = nil, window: CGFloat
) -> some View {
    ReposPageView(
        page: galleryRepoInfrastructurePage(infrastructureVariants.contains(fixture) ? "repos-infrastructure" : fixture), selection: repo, section: .infrastructure, actions: .none, scrolls: false,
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
    ("repos-infrastructure-by-hand", byHandInfrastructureFixture, "mayor-profile", nil),
    ("repos-infrastructure-unhealthy", unhealthyInfrastructureFixture, "mayor-profile", nil),
    ("repos-infrastructure-silent", silentInfrastructureFixture, "mayor-profile", nil),
    ("repos-infrastructure-unanswered", unansweredInfrastructureFixture, "mayor-profile", nil),
    ("repos-infrastructure-corrected", correctedInfrastructureFixture, "mayor-profile", nil),
    ("repos-infrastructure-late", lateInfrastructureFixture, "mayor-profile", nil),
    ("repos-infrastructure-taking-over", takingOverInfrastructureFixture, "mayor-profile", nil),
    ("repos-infrastructure-not-taken-over", notTakenOverInfrastructureFixture, "mayor-profile", nil),
    ("repos-infrastructure-moving", movingInfrastructureFixture, "mayor-profile", nil),
    ("repos-infrastructure-not-moved", notMovedInfrastructureFixture, "mayor-profile", nil),
    ("repos-infrastructure-moved", movedInfrastructureFixture, "mayor-profile", nil),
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

/// The move's sheet of production, in each of its states, and the sheet that removes the old copy.
@MainActor
func repoInfrastructureMoveSheets() -> [(name: String, view: AnyView)] {
    let plan = InfrastructureMovePlan(
        from: "linux-1", to: "sites-1",
        steps: [
            "Get sites-1 ready", "Stop the site and show a maintenance page", "Copy the data from linux-1", "Check the copy and start the site on sites-1", "Send visitors to sites-1",
            "Check that the site answers", "Allow changes again",
        ],
        savingOffSeconds: 96, data: [.init(service: "postgres", bytes: 50_331_648), .init(service: "redis", bytes: 1_200_000)], digest: "d"
    )
    let phases: [(String, InfrastructureMoveSheet.Phase)] = [
        ("reading", .reading), ("ready", .ready(plan)), ("starting", .starting(plan)), ("unanswered", .unanswered),
        ("refused", .refused(["sites-1 is offline: turn it on, or check its connection."])),
    ]
    let targets = [InfrastructureMoveSheet.Target(id: "hst_sites", name: "sites-1"), .init(id: "hst_2", name: "linux-2")]
    return phases.map { name, phase in
        ("repos-infrastructure-move-\(name)", AnyView(InfrastructureMoveSheetView(
            sheet: InfrastructureMoveSheet(environmentID: "env_01M8X6R", name: "production", targets: targets, targetID: "hst_sites", phase: phase), confirm: {}, cancel: {}
        )))
    } + [("repos-infrastructure-old-copy", AnyView(InfrastructureOldCopySheetView(
        sheet: InfrastructureOldCopySheet(moveID: "mov_1", site: "mayor-profile production", host: "linux-1"), confirm: {}, cancel: {}
    )))]
}

/// The deploy's sheet of production, in each of its states, with the plan the fixture QA walks answers.
@MainActor
func repoInfrastructureDeploySheets() -> [(name: String, sheet: InfrastructureDeploySheet)] {
    let change = InfrastructureChange.init(what:from:to:)
    let commit = "b81e6f24c09d7a3355e6f7a8b9c0d1e2f3a4b5c6"
    let update = InfrastructureDeployPlan(
        commit: commit, title: "Publish decrees from the API", changes: ["api", "site", "worker"].map { change($0, "51c8e07d93ab", "d4a96f1370be") },
        live: .init(commit: "3f9c1d7ab2e84560c1d2e3f4a5b6c7d8e9f0a1b2", title: "Show the mayor's agenda by week", memoryMB: 1024),
        commits: [
            "Sort decrees by their date of publication", "Keep the agenda's week when a filter changes",
            "Show a decree's number in the search", "Say when a decree was last changed",
        ], commitCount: 11, migrations: ["0007_decrees.sql"], memoryMB: 1024
    )
    let first = InfrastructureDeployPlan(
        commit: commit, title: update.title,
        changes: ["api", "site", "worker", "postgres", "redis", "address"].map { change($0, nil, $0 == "address" ? "mayor.com.br" : "new") },
        migrations: ["0001_init.sql", "0002_news.sql", "0003_agenda.sql", "0007_decrees.sql"], memoryMB: 1024
    )
    let adopted = InfrastructureDeployPlan(
        commit: commit, title: update.title, changes: update.changes + [change("migration", nil, "node dist/migrate.js")],
        live: .init(commit: nil, title: nil, memoryMB: 768), commits: nil, memoryMB: 1024
    )
    var unread = update
    unread.unread = .init(error: "Could not read from remote repository", fetchedAt: repoInfrastructureNow.addingTimeInterval(-3 * 3600))
    var unknown = update
    (unknown.commits, unknown.commitCount, unknown.migrations) = (nil, 0, nil)
    unknown.changes.append(change("migration", nil, "node dist/migrate.js"))
    let phases: [(String, InfrastructureDeploySheet.Phase)] = [
        ("reading", .reading), ("first", .ready(first)), ("by-hand", .ready(adopted)), ("update", .ready(update)), ("starting", .starting(update)),
        ("unanswered", .unanswered(update)), ("unread", .ready(unread)), ("unknown", .ready(unknown)),
        ("refused", .refused([
            InfrastructureProblem("The API's image is not published for b81e6f2 yet: wait for the repository's build."),
            InfrastructureProblem("Symphony has no image pull credential: add one in Settings.", fix: .settings),
            InfrastructureProblem("The API needs Redis, which is off: turn it on.", fix: .environment),
        ])),
    ]
    return phases.map { ("repos-infrastructure-deploy-\($0.0)", InfrastructureDeploySheet(environmentID: "env_01M8X6R", name: "production", phase: $0.1, readAt: repoInfrastructureNow)) }
}
