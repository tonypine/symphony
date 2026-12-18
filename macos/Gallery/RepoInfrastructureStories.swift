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

/// The section with the environments of `environments`, on the one whose page is `detail`.
private func infrastructureContent(_ environments: String, detail: String? = nil, hosts: String = "hosts") -> RepoInfrastructureContent {
    let read = infrastructureAnswer("environments/\(environments)", InfrastructureEnvironments.decode)
    let page = infrastructureAnswer("environment/\(detail ?? environments)", EnvironmentDetail.decode)
    let section = RepoInfrastructure(
        environments: read, hosts: infrastructureAnswer(hosts, InfrastructureHosts.decode), now: infrastructureNow, calendar: infrastructureCalendar
    )
    return RepoInfrastructureContent(repository: "shop", section: section, pickedID: page.environmentID, detail: page)
}

/// The page that makes an environment, or edits production, as Symphony answers `check` about what `write` writes.
private func infrastructureForm(
    _ setup: String, check: String, edits: Bool = false, _ write: (inout EnvironmentForm) -> Void = { _ in }
) -> RepoInfrastructureContent {
    var form = EnvironmentForm(
        repositoryID: "shop", environmentID: edits ? "env_01M8X6R" : nil, environmentName: edits ? "production" : nil,
        setup: infrastructureAnswer("setup/\(setup)", EnvironmentSetup.decode)
    )
    write(&form)
    if let draft = form.draft { form.answered(infrastructureAnswer("check/\(check)", EnvironmentCheck.decode), about: draft) }
    var content = infrastructureContent("one")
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

struct RepoInfrastructureStory {
    let name: String
    let content: RepoInfrastructureContent
    var still = RepoInfrastructureStill()

    init(_ name: String, _ content: RepoInfrastructureContent, still: RepoInfrastructureStill = RepoInfrastructureStill()) {
        self.name = "repos-infrastructure-\(name)"
        self.content = content
        self.still = still
    }
}

@MainActor
let repoInfrastructureStories: [RepoInfrastructureStory] = {
    let notEnoughRoom = { (form: inout EnvironmentForm) in
        form.choose(memoryMB: 2048, of: "postgres")
        form.choose(memoryMB: 1024, of: "api")
    }
    let newForm = infrastructureForm("new", check: "new")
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
    return [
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
    let place = RepoInfrastructurePlace(repository: content.repository, formTitle: content.form?.title)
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
                .frame(maxHeight: .infinity, alignment: .top)
            }
            StatusLine(line) { DispatchStatusControl(dispatch) {} }
        }
    }
    .frame(width: window, height: infrastructureWindowHeight)
    .windowBackdrop()
    .overlay { repoInfrastructureSheet(content) }
    .environment(\.offscreenSnapshot, true)
    .environment(\.repoInfrastructureStill, story.still)
}

/// The section's sheet, in the middle of the window it dims.
@MainActor @ViewBuilder
private func repoInfrastructureSheet(_ content: RepoInfrastructureContent) -> some View {
    let shape = RoundedRectangle(cornerRadius: DesignTokens.RepoInfrastructure.sheetRadius, style: .continuous)
    if content.deploySheet != nil || content.removalSheet != nil {
        ZStack {
            DesignTokens.ColorToken.surfaceOverlay.color
            Group {
                if let sheet = content.deploySheet {
                    InfrastructureDeploySheetView(sheet: sheet, section: content.section, actions: .none)
                } else if let sheet = content.removalSheet {
                    EnvironmentRemovalSheetView(sheet: sheet, actions: .none)
                }
            }
            .clipShape(shape)
            .elevation(.level4, in: shape)
            .floatingLayer()
        }
    }
}
