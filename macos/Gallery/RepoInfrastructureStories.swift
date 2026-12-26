import SwiftUI
import SymphonyBarCore
import SymphonyBarUI

// The Repos page's Infrastructure section, in the app's window: the repository's environments, the page that makes or
// edits one, and the sheets that deploy, roll back and remove one, each state from the JSON Symphony answers
// (`Tests/Fixtures/repo-infrastructure`, one folder for each of its reads). A picture draws the pointer, an open menu
// and a bubble where `RepoInfrastructureStill` puts them.

/// The fixtures' clock, and the calendar their days are said in.
private let infrastructureNow = ISO8601DateFormatter().date(from: "2026-12-17T23:24:00Z")!
private let infrastructureCalendar: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    return calendar
}()

/// What Symphony answers to one of the section's reads.
private func infrastructureAnswer<Answer>(_ path: String, _ decode: (Data) -> Answer?) -> Answer {
    let file = here.appendingPathComponent("../Tests/Fixtures/repo-infrastructure/\(path).json").standardizedFileURL
    guard let data = try? Data(contentsOf: file), let answer = decode(data) else { fatalError("the repo-infrastructure fixture \(path) doesn't read") }
    return answer
}

/// The Repos page of the shop, as the app reads it.
@MainActor
func galleryRepoInfrastructurePage() -> ReposPage {
    let fixture = here.appendingPathComponent("../Tests/Fixtures/director-app/repos-infrastructure").standardizedFileURL
    let api = fixture.appendingPathComponent("api/v1")
    let stateData = try! Data(contentsOf: api.appendingPathComponent("state.json"))
    guard case let .state(snapshot) = SymphonyState.poll(data: stateData, statusCode: 200) else {
        fatalError("the repos-infrastructure fixture doesn't read as a state")
    }
    let window = ReposList.window(
        status: .running(snapshot, external: false),
        poll: ReposAPI.poll(data: try! Data(contentsOf: api.appendingPathComponent("repos.json")), statusCode: 200),
        config: ReposConfig.read(path: fixture.appendingPathComponent("config/symphony.yml").path), now: infrastructureNow,
        isDirectory: { _ in true }, cloneRemoval: { _ in .blocked("") }
    )
    return ReposPage(window: window, queued: ReposPage.queuedCounts(OverviewState.decode(stateData)?.slotWaiting ?? []))
}

/// The section with the environments of `environments`, and the one whose page is `detail` open.
private func infrastructureContent(_ environments: String, detail: String? = nil, hosts: String = "hosts") -> RepoInfrastructureContent {
    let read = infrastructureAnswer("environments/\(environments)", InfrastructureEnvironments.decode)
    let page = infrastructureAnswer("environment/\(detail ?? environments)", EnvironmentDetail.decode)
    let section = RepoInfrastructure(
        environments: read, hosts: infrastructureAnswer(hosts, InfrastructureHosts.decode), now: infrastructureNow, calendar: infrastructureCalendar
    )
    return RepoInfrastructureContent(repository: "shop", section: section, openedID: page.environmentID, detail: page)
}

/// The cards of the environments of `environments`.
private func infrastructureCards(_ environments: String) -> RepoInfrastructureContent {
    var content = infrastructureContent(environments, detail: "behind")
    (content.openedID, content.detail) = (nil, nil)
    return content
}

/// The page that makes an environment, or edits production, as Symphony answers `check` about what `write` writes.
private func infrastructureForm(
    _ setup: String, check: String, edits: Bool = false, environments: String = "one", _ write: (inout EnvironmentForm) -> Void = { _ in }
) -> RepoInfrastructureContent {
    var content = infrastructureContent(environments)
    var form = EnvironmentForm(
        repositoryID: "shop", environmentID: edits ? "env_01M8X6R" : nil, environmentName: edits ? "production" : nil,
        appliedStorageLimitsMB: edits ? content.section?.environment("env_01M8X6R")?.appliedStorageLimitsMB ?? [:] : [:],
        setup: infrastructureAnswer("setup/\(setup)", EnvironmentSetup.decode)
    )
    write(&form)
    if let draft = form.draft { form.answered(infrastructureAnswer("check/\(check)", EnvironmentCheck.decode), about: draft) }
    content.form = form
    return content
}

/// The sheet with the plan of `plan`, over the section it was opened from.
private func infrastructureDeploy(
    _ environments: String, plan: String, undo: Bool = false, _ change: (inout InfrastructureDeploySheet) -> Void = { _ in }
) -> RepoInfrastructureContent {
    var content = infrastructureContent(environments)
    let read = infrastructureAnswer("plan/\(plan)", InfrastructureDeployPlan.decode)
    guard let detail = content.detail, let environment = content.section?.environments(of: "shop").first(where: { $0.id == detail.environmentID }) else { return content }
    var sheet = InfrastructureDeploySheet(
        environmentID: environment.id, name: environment.name, live: read.live,
        choices: detail.versions.filter { $0.action != nil || $0.commit == read.version.commit },
        version: read.version, undoMigrations: undo, phase: .ready(read), askedAt: infrastructureNow
    )
    change(&sheet)
    content.deploySheet = sheet
    return content
}

private func infrastructureRemoval(_ change: (inout EnvironmentRemovalSheet) -> Void = { _ in }) -> RepoInfrastructureContent {
    var content = infrastructureContent("behind", detail: "behind-preview")
    if let section = content.section, let preview = section.environments(of: "shop").last {
        var sheet = EnvironmentRemovalSheet(
            environmentID: preview.id, name: preview.name, dataServices: ["postgres", "redis"], hostnames: preview.hostnames, hostName: "sites",
            freedMB: preview.memoryMB
        )
        change(&sheet)
        content.removalSheet = sheet
    }
    return content
}

/// The steps of production's move to sites-2 with `current` under way: those before it done.
private func moveSteps(current: Int, failed: Bool = false) -> [InfrastructureEnvironment.Step] {
    let titles = [
        "Get sites-2 ready", "Stop the site and show a maintenance page", "Copy the data from apps", "Check the copy and start the site on sites-2", "Send visitors to sites-2",
        "Check that the site answers", "Allow changes again",
    ]
    return titles.enumerated().map { position, title in
        let state: InfrastructureEnvironment.Step.State = position < current ? .done : position > current ? .pending : failed ? .failed : .current
        return .init(title: title, state: state, seconds: position < current ? [48, 31, 22, 35, 4, 6, 2][position] : failed && position == current ? 22 : nil)
    }
}

/// Production beside another host it can move to, with `move` of it made by `change`.
private func infrastructureMove(_ change: (inout InfrastructureEnvironment, inout InfrastructureMove) -> Void = { _, _ in }, moves: Bool = true) -> RepoInfrastructureContent {
    var content = infrastructureContent("behind")
    guard let read = content.section, var environment = read.environments(of: "shop").first, var other = read.hosts.hosts.first(where: { $0.id == environment.hostID }) else { return content }
    var (environments, hosts) = (read.environments, read.hosts)
    (other.id, other.name) = ("hst_sites_2", "sites-2")
    hosts.hosts.append(other)
    if moves {
        var move = InfrastructureMove(id: "mov_1", state: .running, from: "apps", to: "sites-2")
        change(&environment, &move)
        environment.move = move
        if let place = environments.environments.firstIndex(where: { $0.id == environment.id }) { environments.environments[place] = environment }
    }
    content.section = RepoInfrastructure(environments: environments, hosts: hosts, now: infrastructureNow, calendar: infrastructureCalendar)
    return content
}

/// The move's sheet in `phase`, over the section it was opened from.
private func infrastructureMoveSheet(_ phase: (InfrastructureMovePlan) -> InfrastructureMoveSheet.Phase) -> RepoInfrastructureContent {
    let plan = InfrastructureMovePlan(
        from: "apps", to: "sites-2", steps: moveSteps(current: 0).map(\.title), savingOffSeconds: 96,
        data: [.init(service: "postgres", bytes: 50_331_648), .init(service: "redis", bytes: 1_200_000)], digest: "d"
    )
    let targets = [InfrastructureMoveSheet.Target(id: "hst_sites_2", label: HostLabel("sites-2", system: .linux))]
    return infrastructureMove(moves: false)
        .moving(InfrastructureMoveSheet(environmentID: "env_01M8X6R", name: "production", targets: targets, targetID: "hst_sites_2", phase: phase(plan)))
}

/// Production on a host whose name another host has too, and its move's sheet, whose targets share one.
@MainActor
private func infrastructureSharedNames(moving: Bool) -> RepoInfrastructureContent {
    var content = infrastructureMove(moves: false)
    guard let section = content.section, let environment = section.environments(of: "shop").first else { return content }
    var hosts = section.hosts
    for place in hosts.hosts.indices where [environment.hostID, "hst_sites_2"].contains(hosts.hosts[place].id) {
        hosts.hosts[place].name = "symphony-host"
        hosts.hosts[place].machineID = hosts.hosts[place].id == "hst_sites_2" ? "hst_mac" : "hst_pc"
    }
    hosts.hosts += [
        InfrastructureHost(id: "hst_pc", name: "tony-pc", accountID: "pac_owned", kind: "machine", system: .windows),
        InfrastructureHost(id: "hst_mac", name: "studio-mac", accountID: "pac_owned", kind: "machine", system: .macos),
    ]
    content.section = RepoInfrastructure(environments: section.environments, hosts: hosts, now: infrastructureNow, calendar: infrastructureCalendar)
    let targets = [
        InfrastructureMoveSheet.Target(id: "hst_a", label: HostLabel("sites", system: .linux, machine: "tony-pc")),
        InfrastructureMoveSheet.Target(id: "hst_b", label: HostLabel("sites", system: .linux, machine: "studio-mac")),
    ]
    return moving ? content.moving(InfrastructureMoveSheet(environmentID: environment.id, name: environment.name, targets: targets, targetID: "hst_a")) : content
}

struct RepoInfrastructureStory {
    let name: String
    let content: RepoInfrastructureContent
    var still = RepoInfrastructureStill()
    /// The height its window is drawn at: what the longest page takes, or the app's own when that shows all of it.
    var height = infrastructureWindowHeight

    init(
        _ name: String, _ content: RepoInfrastructureContent, still: RepoInfrastructureStill = RepoInfrastructureStill(), height: CGFloat = infrastructureWindowHeight
    ) {
        self.name = "repos-infrastructure-\(name)"
        self.content = content
        self.still = still
        self.height = height
    }
}

@MainActor
let repoInfrastructureStories: [RepoInfrastructureStory] = {
    let notEnoughRoom = { (form: inout EnvironmentForm) in
        form.choose(memoryMB: 2048, of: "postgres")
        form.choose(memoryMB: 1024, of: "api")
    }
    let newForm = infrastructureForm("new", check: "new")
    let fileStorageForm = infrastructureForm("file-storage", check: "file-storage", edits: true, environments: "file-storage")
    var unread = infrastructureContent("behind", detail: "behind")
    (unread.detail, unread.detailError) = (nil, .failed("The versions could not be read: the repository's clone is missing."))
    var unreachable = infrastructureContent("behind")
    (unreachable.section, unreachable.readError) = (nil, .unreachable)
    var retryRefused = infrastructureContent("step-fails")
    retryRefused.retryProblems = ["env_01M8X6T": [InfrastructureProblem("ghcr.io refused the pull credential (401).", fix: .settings)]]
    var setupFailed = newForm
    setupFailed.form = EnvironmentForm(repositoryID: "shop")
    setupFailed.form?.setupFailed("The repository does not say what its services are.")
    var checkFailed = newForm
    checkFailed.form?.choose(memoryMB: 1024, of: "api")
    checkFailed.form?.unanswered("Symphony isn't answering.")
    var saveRefused = newForm
    saveRefused.form?.saveRefused("An environment named preview was made meanwhile.")
    var none = infrastructureContent("one")
    none.section = RepoInfrastructure(
        environments: infrastructureAnswer("environments/none", InfrastructureEnvironments.decode), hosts: infrastructureAnswer("hosts", InfrastructureHosts.decode),
        now: infrastructureNow, calendar: infrastructureCalendar
    )
    // While the site is down for maintenance its host keeps every service of it stopped and says them paused; only its
    // data runs, for the copy.
    var moving = infrastructureMove { environment, move in
        (move.steps, move.canStop, move.saving) = (moveSteps(current: 2), true, false)
        for service in environment.live?.services ?? [] where !["postgres", "redis"].contains(service) { environment.health[service] = "paused" }
        environment.status = "applying"
    }
    if var detail = moving.detail {
        for place in detail.services.indices where !["postgres", "redis"].contains(detail.services[place].name) { detail.services[place].health = "paused" }
        moving.detail = detail
    }
    let moved = infrastructureMove { environment, move in
        (move.state, move.oldCopy) = (.done, .kept)
        environment.hostID = "hst_sites_2"
    }
    let secret = "SETUP_SECRET"
    let missing = infrastructureContent("variable-missing")
    let set = infrastructureContent("behind")
    let generated = EnvironmentVariableDraft(value: "q7RkW2mXv9TzB4nLc8HsY3dPf6JgA5eU", generated: true)
    var refused = generated
    refused.problem = "Symphony isn't answering."
    var restarting = set
    for place in restarting.detail?.variables.setByPerson.indices ?? 0..<0 where restarting.detail?.variables.setByPerson[place].name == secret {
        restarting.detail?.variables.setByPerson[place].restarting = true
    }
    var versionsUnread = infrastructureContent("builds")
    versionsUnread.detail = nil
    var versionsBeingRead = infrastructureContent("builds", detail: "versions-being-read")
    versionsBeingRead.section = versionsBeingRead.section.map { section in
        var environments = section.environments
        for place in environments.environments.indices { environments.environments[place].deployableCommit = nil }
        return RepoInfrastructure(environments: environments, hosts: section.hosts, now: section.now, calendar: section.calendar)
    }
    let replace = { (draft: EnvironmentVariableDraft) in
        EnvironmentVariableSheet(environmentID: "env_01M8X6R", variable: .init(name: secret, services: ["api"], minLength: 16, restarts: ["api"]), draft: draft)
    }
    return [
        // The environments, and the tabs of one.
        .init("environments", infrastructureCards("behind")),
        .init("environments-variable-missing", infrastructureCards("variable-missing")),
        .init("environments-deploying", infrastructureCards("deploying")),
        .init("environments-hover", infrastructureCards("behind"), still: .init(hoveredEnvironment: "production")),
        .init("environments-menu", infrastructureCards("behind"), still: .init(openMenu: .environment("production"))),
        .init("variables", set.on(.variables)),
        .init("variables-missing", missing.on(.variables)),
        .init("variables-too-short", missing.on(.variables, drafts: [secret: EnvironmentVariableDraft(value: "too short")])),
        .init("variables-generated", missing.on(.variables, drafts: [secret: generated])),
        .init("variables-refused", missing.on(.variables, drafts: [secret: refused])),
        .init("variables-restarting", restarting.on(.variables)),
        .init("variables-replace", set.on(.variables, variableSheet: replace(EnvironmentVariableDraft()))),
        .init("variables-replace-generated", set.on(.variables, variableSheet: replace(generated))),
        .init("variables-replace-refused", set.on(.variables, variableSheet: replace(refused))),
        .init("metrics", set.on(.metrics)),
        .init("metrics-hover", set.on(.metrics), still: .init(hoveredChart: .init("api memory", at: 0.68))),
        .init("metrics-file-storage", infrastructureContent("file-storage").on(.metrics), height: CGFloat(DesignTokens.Layout.minWindowHeight)),
        .init("metrics-not-deployed", infrastructureContent("created").on(.metrics)),
        .init("deploy-variable-missing", infrastructureDeploy("variable-missing", plan: "deploy-latest") {
            $0.phase = .refused([InfrastructureProblem("SETUP_SECRET is not set.", fix: .variables)])
        }),
        // What each version came to: published, building, failed with its check and time, refused another run.
        .init("versions-builds", infrastructureContent("builds"), height: CGFloat(DesignTokens.Layout.minWindowHeight)),
        .init("versions-build-asked-again", infrastructureContent("builds").rerunning("03d49927be1f4a0c8d3e5f60718293a4b5c6d7e8", problems: [:]), height: CGFloat(DesignTokens.Layout.minWindowHeight)),
        .init("versions-first-load", versionsUnread, height: CGFloat(DesignTokens.Layout.minWindowHeight)),
        .init("versions-being-read", versionsBeingRead, height: CGFloat(DesignTokens.Layout.minWindowHeight)),
        // The walk, in its order.
        .init("new-environment", newForm),
        .init("two-web-apps", infrastructureForm("two-web-apps", check: "two-web-apps")),
        .init("not-enough-room", infrastructureForm("new", check: "not-enough-room", notEnoughRoom)),
        .init("created", infrastructureContent("created")),
        .init("first-deploy", infrastructureDeploy("created", plan: "first-deploy")),
        .init("deploying", infrastructureContent("deploying")),
        .init("step-fails", infrastructureContent("step-fails")),
        .init("behind", infrastructureContent("behind")),
        .init("deploy-version", infrastructureDeploy("behind", plan: "deploy")),
        .init("roll-back", infrastructureDeploy("rolled-forward", plan: "roll-back")),
        .init("remove", infrastructureRemoval()),
        // What the pointer shows.
        .init("environment-menu", infrastructureContent("behind"), still: .init(openMenu: .environment("production"))),
        .init("memory-menu", newForm, still: .init(openMenu: .memoryLimit("api"))),
        .init("domain-menu", newForm, still: .init(openMenu: .domain("site"))),
        .init("version-menu", infrastructureDeploy("behind", plan: "deploy"), still: .init(openMenu: .version)),
        .init("switch-tooltip", newForm, still: .init(reasonTip: "api")),
        .init("undo-tooltip", infrastructureDeploy("rolled-forward", plan: "roll-back"), still: .init(reasonTip: "")),
        .init("kin-hover", newForm, still: .init(hoveredService: "api")),
        .init("host-hover", newForm, still: .init(hoveredHost: "apps")),
        .init("button-hover", newForm, still: .init(hoveredButton: "Create Environment")),
        // The page that makes or edits one.
        .init("name-taken", infrastructureForm("new", check: "name-taken") { $0.write(name: "production") }),
        .init("address-taken", infrastructureForm("new", check: "address-taken") { $0.write(subdomain: "shop", of: "site") }),
        .init("one-web-app-off", infrastructureForm("two-web-apps", check: "one-web-app-off") { $0.toggle(webApp: "admin") }),
        .init("data-of-one-web-app-off", infrastructureForm("data-of-one-web-app", check: "data-of-one-web-app") { $0.toggle(webApp: "admin") }),
        .init("edit", infrastructureForm("edit", check: "edit", edits: true)),
        .init("edit-file-storage", fileStorageForm, height: CGFloat(DesignTokens.Layout.minWindowHeight)),
        .init("size-limit-menu", fileStorageForm, still: .init(openMenu: .storageLimit("file-storage")), height: CGFloat(DesignTokens.Layout.minWindowHeight)),
        .init("no-host", infrastructureForm("new", check: "no-host")),
        .init("setup-failed", setupFailed),
        .init("check-unanswered", checkFailed),
        .init("save-refused", saveRefused),
        // The sheets.
        .init("roll-back-undo", infrastructureDeploy("rolled-forward", plan: "roll-back-undo", undo: true)),
        .init("deploy-reading", infrastructureDeploy("behind", plan: "deploy-latest") { $0.phase = .reading }),
        .init("deploy-starting", infrastructureDeploy("behind", plan: "deploy-latest") { if let plan = $0.plan { $0.phase = .starting(plan) } }),
        .init("deploy-unanswered", infrastructureDeploy("behind", plan: "deploy-latest") { if let plan = $0.plan { $0.phase = .unanswered(plan) } }),
        .init("deploy-unread", infrastructureDeploy("behind", plan: "unread")),
        .init("deploy-refused", infrastructureDeploy("behind", plan: "deploy-latest") {
            $0.phase = .refused([
                InfrastructureProblem("The environment needs 0.4 GB more than sites has.", fix: .environment),
                InfrastructureProblem("ghcr.io refused the pull credential (401).", fix: .settings),
            ])
        }),
        .init("remove-ready", infrastructureRemoval { $0.typedName = "preview" }),
        .init("remove-refused", infrastructureRemoval { ($0.typedName, $0.problem) = ("preview", "preview is being deployed.") }),
        // The section in its other states.
        .init("none", none),
        .init("rolling-back", infrastructureContent("rolling-back")),
        .init("removing", infrastructureContent("removing")),
        .init("remove-failed", infrastructureContent("remove-failed")),
        .init("try-again-refused", retryRefused),
        .init("changes-waiting", infrastructureContent("changes-waiting")),
        .init("host-silent", infrastructureContent("host-silent", hosts: "hosts-silent")),
        .init("unanswered", infrastructureContent("unanswered")),
        .init("unhealthy", infrastructureContent("unhealthy")),
        .init("undo-failed", infrastructureContent("undo-failed")),
        .init("undo-late", infrastructureContent("undo-late")),
        .init("taking-over", infrastructureContent("taking-over")),
        .init("not-taken-over", infrastructureContent("not-taken-over")),
        .init("by-hand", infrastructureContent("by-hand")),
        .init("two-addresses", infrastructureContent("two-addresses")),
        // A move to another host, and what it leaves.
        .init("move-menu", infrastructureMove(moves: false), still: .init(openMenu: .environment("production"))),
        .init("move-reading", infrastructureMoveSheet { _ in .reading }),
        .init("move-ready", infrastructureMoveSheet { .ready($0) }),
        .init("move-starting", infrastructureMoveSheet { .starting($0) }),
        .init("move-unanswered", infrastructureMoveSheet { _ in .unanswered }),
        .init("move-refused", infrastructureMoveSheet { _ in .refused(["sites-2 is offline: turn it on, or check its connection."]) }),
        .init("shared-names", infrastructureSharedNames(moving: false)),
        .init("move-shared-names", infrastructureSharedNames(moving: true)),
        .init("moving", moving),
        .init("move-not-stopped", moving.moving(nil, stopRefusal: "The site is on its new host already, and may have saved there. Move it back instead.")),
        .init("not-moved", infrastructureMove { environment, move in
            (move.state, move.steps, move.deployID) = (.failed, moveSteps(current: 2, failed: true), environment.deploy?.id)
            (environment.status, environment.cause) = ("failed", "The data could not be copied: postgres: no space left on device.")
        }),
        .init("moved", moved),
        .init("old-copy", moved.moving(nil, oldCopy: InfrastructureOldCopySheet(moveID: "mov_1", site: "shop production", host: "apps"))),
        .init("images-unread", infrastructureContent("behind", detail: "images-unread")),
        .init("no-usage", infrastructureContent("behind", detail: "no-usage")),
        .init("versions-unread", unread),
        .init("unreachable", unreachable),
    ]
}()

/// The height the window is drawn at: what the longest of its pages takes.
let infrastructureWindowHeight: CGFloat = 1500

/// `story` in the app's window, `window` pt wide, its sheet over it.
@MainActor
func repoInfrastructureWindow(_ story: RepoInfrastructureStory, window: CGFloat) -> some View {
    let content = story.content
    let place = RepoInfrastructurePlace(repository: content.repository, environmentName: content.section?.environment(content.openedID)?.name, formTitle: content.form?.title)
    let dispatch = DispatchControl(window: .connected, paused: false, state: nil, now: infrastructureNow)
    let line = HealthLine(
        window: .connected, dispatch: dispatch, build: DiagnosticsPayload.Build(version: "0.0.1.1308", sha: "2905ee5b0d1e2f34"), appVersion: "0.0.1.1308",
        lastUpdate: infrastructureNow, counts: HealthLine.Counts(inProgress: 3, queued: 12, needYou: 0), timeZone: infrastructureCalendar.timeZone
    )
    return HStack(spacing: 0) {
        Sidebar(sidebarStoryEntries(waiting: 0, problems: 0), current: .page(.repos)) { _ in }
        VStack(spacing: 0) {
            WindowBarPage {
                WindowBar(
                    WindowBarControls(canGoBack: true, breadcrumb: WindowBreadcrumb(place: .view(.repos), shownFrom: .repos, repoInfrastructure: place)),
                    actions: WindowBarActions(), findText: .constant("")
                ) { EmptyView() }
            } page: {
                PageContainer {
                    ReposPageView(
                        page: galleryRepoInfrastructurePage(), selection: content.repository, section: .infrastructure, actions: .none, scrolls: false,
                        infrastructure: content
                    )
                }
                // A page longer than the window is cut at its bottom, as it is before anyone scrolls it.
                .frame(minHeight: 0, maxHeight: .infinity, alignment: .top)
                .clipped()
            }
            StatusLine(line) { DispatchStatusControl(dispatch) {} }
        }
    }
    .frame(width: window, height: story.height)
    .windowBackdrop()
    .overlay { repoInfrastructureSheet(content) }
    .environment(\.offscreenSnapshot, true)
    .environment(\.repoInfrastructureStill, story.still)
}

/// The section's sheet, in the middle of the window it dims.
@MainActor @ViewBuilder
private func repoInfrastructureSheet(_ content: RepoInfrastructureContent) -> some View {
    let shape = RoundedRectangle(cornerRadius: DesignTokens.RepoInfrastructure.sheetRadius, style: .continuous)
    if content.deploySheet != nil || content.removalSheet != nil || content.moveSheet != nil || content.oldCopySheet != nil || content.variableSheet != nil {
        ZStack {
            DesignTokens.ColorToken.surfaceOverlay.color
            Group {
                if let sheet = content.deploySheet {
                    InfrastructureDeploySheetView(sheet: sheet, section: content.section, actions: .none)
                } else if let sheet = content.removalSheet {
                    EnvironmentRemovalSheetView(sheet: sheet, actions: .none)
                } else if let sheet = content.variableSheet {
                    EnvironmentVariableSheetView(sheet: sheet, actions: .none)
                } else if let sheet = content.moveSheet {
                    InfrastructureMoveSheetView(sheet: sheet, confirm: {}, cancel: {}).background(DesignTokens.Surface.window.color)
                } else if let sheet = content.oldCopySheet {
                    InfrastructureOldCopySheetView(sheet: sheet, confirm: {}, cancel: {}).background(DesignTokens.Surface.window.color)
                }
            }
            .clipShape(shape)
            .elevation(.level4, in: shape)
            .floatingLayer()
        }
    }
}
