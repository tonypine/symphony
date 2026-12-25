// The Component Gallery's stories: every shared component in each of its kinds, sizes and states, and the sections
// and pages built from them, each drawn from made-up inputs or a committed fixture. Nothing here is a picture: a
// story is a view, written once with the piece of UI it shows, and drawn when someone looks (GalleryApp.swift).
// `make gallery` compiles this folder with the app's views. Each `render(view, scheme, to: "<story>-<scheme>.png")`
// below names one story.
import AppKit
import ImageIO
import SwiftUI
import SymphonyBarCore
import SymphonyBarUI
import UniformTypeIdentifiers

let here = galleryFolder
// The fixture's clock, in UTC: its earlier call, at 05:48 that day, reads as today's.
NSTimeZone.default = TimeZone(identifier: "UTC")!
let now = ISO8601DateFormatter().date(from: "2026-10-07T14:20:00Z")!
let fixture = here.appendingPathComponent("../Tests/Fixtures/director-app/inbox-decision/api/v1/inbox.json").standardizedFileURL

guard let inbox = InboxPayload.decode(try Data(contentsOf: fixture)),
    let item = inbox.items.first(where: { $0.identifier == "TP-892" }),
    let action = item.review.action
else { fatalError("TP-892 is missing from \(fixture.path)") }

/// TP-892 with the write-in (N11) picked and an answer in it (D2c).
let picks = DecisionPicks(
    picks: [0: action.writeInIndex],
    writeIn: "Leave them to TP-891, and add a note on TP-891 so its run removes the mention too."
)

/// A mention in TP-892's question and story by its key (TP-999 is one Symphony can't see), as its chip finds it.
func mention(_ key: String) -> Mention {
    let text = key == "TP-999" ? "Ask TP-999 first." : [action.question, action.why].compactMap { $0 }.joined(separator: " ")
    guard let found = Mentions.find(in: text, references: item.references).first(where: { $0.key == key }) else {
        fatalError("\(key) is not mentioned in TP-892's text")
    }
    return found
}

/// TP-892 at `width`: the Inbox's narrow pane, or a 1200 pt window's.
@MainActor
func review(width: CGFloat, picks: DecisionPicks = DecisionPicks()) -> some View {
    review(item, width: width, picks: picks)
}

/// Another item of the fixture's review, by its ticket: the plan, the pull request, the clarify or the blocked one.
@MainActor
func review(_ identifier: String) -> some View {
    guard let other = inbox.items.first(where: { $0.identifier == identifier }) else { fatalError("\(identifier) is missing from \(fixture.path)") }
    return review(other, width: 640)
}

@MainActor
func review(_ item: InboxItem, width: CGFloat, picks: DecisionPicks = DecisionPicks()) -> some View {
    InboxReviewBody(item: item, picks: picks, perform: { _ in }, narrow: width < DesignTokens.Layout.narrowReviewWidth, now: now)
        .frame(width: width)
        .background(DesignTokens.Surface.content.color)
}

/// A chip's popover (N2, N3, or a mention Symphony can't see). `ImageRenderer` draws no glass, so it sits on the
/// window's surface.
@MainActor
func popover(_ key: String) -> some View {
    ReferencePopoverView(popover: ReferencePopover(mention(key)))
        .background(DesignTokens.Surface.window.color)
}

/// A peek page (N4) as the inspector shows it, 340 pt wide: TP-891 as Symphony tracks it (its endpoint answers), or a
/// pull request.
@MainActor
func peekPage(_ key: String) -> some View {
    let api = fixture.deletingLastPathComponent()
    let entry = PeekEntry(mention(key))
    let content: PeekContent = if case let .ticket(ticket) = entry.reference {
        .ticket(TicketPeek(
            ticket, references: item.references,
            sources: PeekSources(
                inbox: inbox.items,
                state: try? Data(contentsOf: api.appendingPathComponent("state.json")),
                issue: try? Data(contentsOf: api.appendingPathComponent("\(key).json"))
            ),
            now: ISO8601DateFormatter().date(from: "2026-10-07T14:20:00Z") ?? Date()
        ))
    } else {
        .other(ReferencePopover(key: key, kind: entry.kind, reference: entry.reference))
    }
    return PeekPage(entry: entry, content: content, scrolls: false)
        .frame(width: PeekPresentation.idealInspectorWidth)
}

/// The walkthrough's moment: option 3 picked, and the TP-891 peek beside the review, which keeps the pick.
@MainActor
func peekBesideReview() -> some View {
    HStack(alignment: .top, spacing: 0) {
        review(width: 660, picks: DecisionPicks(picks: [0: 2]))
        Divider()
        peekPage("TP-891")
    }
    .background(DesignTokens.Surface.window.color)
}

// The PR and CI watcher's fixture (TP-946): its tickets measured against its state's clock.
let watchAPI = here.appendingPathComponent("../Tests/Fixtures/director-app/pr-watch/api/v1").standardizedFileURL
let watchState = try Data(contentsOf: watchAPI.appendingPathComponent("state.json"))
let watchNow = ISO8601DateFormatter().date(from: "2026-10-16T12:04:12Z")!
guard let watchInbox = InboxPayload.decode(try Data(contentsOf: watchAPI.appendingPathComponent("inbox.json"))) else {
    fatalError("The PR and CI fixture's Inbox doesn't read")
}

/// S16: the protected-paths decision's review, with what the watcher found above its options.
@MainActor
func watcherDecision() -> some View {
    guard let item = watchInbox.items.first(where: { $0.identifier == "TP-703" }) else { fatalError("TP-703 is missing") }
    let evidence = WatcherEvidence(item: item, watch: WatchState.decode(watchState).watches[item.identifier])
    return InboxReviewBody(item: item, perform: { _ in }, now: watchNow, evidence: evidence)
        .frame(width: 640)
        .background(DesignTokens.Surface.content.color)
}

// Setup (TP-910): SU3–SU9 from the Setup QA fixture, at its clock.
let setupAPI = here.appendingPathComponent("../Tests/Fixtures/director-app/setup/api/v1").standardizedFileURL
let setupConfig = here.appendingPathComponent("../Tests/Fixtures/director-app/setup/config/symphony.yml").standardizedFileURL
let setupNow = ISO8601DateFormatter().date(from: "2026-10-19T12:00:30Z")!
let setupState = SetupPayload.decode(state: try Data(contentsOf: setupAPI.appendingPathComponent("state.json")))!

func setupProblem(_ id: String) -> SetupPayload.Problem {
    guard let problem = setupState.problems.first(where: { $0.id == id }) else { fatalError("\(id) is missing from the Setup fixture") }
    return problem
}

/// A Setup page beside the sidebar of a 1200 pt window.
@MainActor
func setupPage(_ payload: SetupPayload, expanded: Set<String> = []) -> some View {
    let width = DesignTokens.Layout.windowWidth - DesignTokens.Layout.sidebarWidth
    return SetupPageBody(page: SetupPage(payload: payload, now: setupNow, timeZone: TimeZone(identifier: "UTC")!), expanded: expanded)
        .inPageContainer()
        .frame(width: width)
        .background(DesignTokens.Surface.window.color)
}

/// SU4: a hold drift row with its Details open, one line per ticket with its own Re-sync, and a key's Details.
let setupDrift = SetupPayload.Problem(
    id: "hold_drift:web-shop", severity: .warning, category: "labels",
    title: "2 tickets in web-shop have hold labels that don't match their holds",
    consequence: "A ticket's label says it is paused when it isn't, or a paused ticket doesn't show it, and Symphony couldn't put it right on its own. "
        + "Re-sync sets the label from the hold Symphony keeps.",
    repos: ["web-shop"], tickets: [.init(identifier: "TP-412"), .init(identifier: "TP-415")],
    details: [
        .init(label: "TP-412", value: "Blocked label with no hold, since 2026-10-19 09:12 UTC"),
        .init(label: "TP-415", value: "Needs Decision hold with no label, since 2026-10-19 10:40 UTC"),
    ],
    fix: .resyncHold(repo: "web-shop", tickets: ["TP-412", "TP-415"])
)

/// SU6: no Linear API key, so the secrets error and the Linear-side checks under Not checked.
let setupNoKey = SetupPayload(
    problems: [SetupPayload.Problem(
        id: "secrets:LINEAR_API_KEY", severity: .error, category: "secrets",
        title: "Symphony can't read Linear: no ticket is picked up",
        consequence: "Without a Linear API key Symphony reads no tickets, so nothing runs, and Setup can't check the Linear teams, states and labels.",
        details: [.init(label: "Key", value: "issues.linear.api_key"), .init(label: "Variable", value: "LINEAR_API_KEY")],
        fix: .open(.settings, url: nil)
    )],
    notChecked: [
        ("routing", "Routing of each repository's tickets"), ("teams", "Each repository's Linear team"),
        ("labels", "Symphony's labels in each Linear team"), ("hold_drift", "Hold labels that don't match their holds"),
    ].map { SetupPayload.NotChecked(id: $0.0, title: $0.1, reason: "No Linear API key is set, so Symphony can't read Linear. Add one in Settings.") },
    checkedAt: setupState.checkedAt
)

/// SU7–SU9: a fix's sheet on the window's surface.
@MainActor
func setupSheet(_ sheet: SetupFixSheet) -> some View {
    SetupFixSheetView(sheet: sheet, cancel: {}, confirm: {})
        .background(DesignTokens.Surface.window.color)
}

@MainActor
func setupConfigSheet() -> some View {
    let text = (try? String(contentsOf: setupConfig, encoding: .utf8)) ?? ""
    let edited = Result { try SetupConfigEdit.apply(path: "auto_review.enabled", action: .remove, value: .null, to: text) }
    return setupSheet(SetupFixSheet(problem: setupProblem("deprecated_key:auto_review.enabled"), text: text, edited: edited)!)
}

@MainActor
func setupLabelSheet(failed: Bool = false) -> some View {
    var sheet = SetupFixSheet(problem: setupProblem("labels:missing:TP:Needs Decision"))!
    if failed {
        sheet.fail("Linear refused to create the label \"Needs Decision\" in team TP: the Linear API key isn't allowed to (HTTP 403). "
            + "Ask an admin of the team to do it, or use a key that may.")
    }
    return setupSheet(sheet)
}

// Add Repo's Check setup step (TP-911, SU11) from its QA fixtures, and the first launch's Setup page (SU12).
func addRepoAnswer(_ fixture: String, _ file: String) -> SetupPayload {
    let url = here.appendingPathComponent("../Tests/Fixtures/director-app/\(fixture)/api/v1/setup/\(file)").standardizedFileURL
    guard let payload = SetupPayload.decode(try! Data(contentsOf: url)) else { fatalError("\(url.path) isn't a setup payload") }
    return payload.forRepo("widgets")
}

/// The Add Repo sheet on its last step: its title, the steps, the page and the footer, at the sheet's size.
@MainActor
func addRepoCheck(_ phase: AddRepoSetupCheck.Phase, fixMessage: String? = nil) -> some View {
    let check = AddRepoSetupCheck(
        key: "widgets", route: RepositoryRoute(team: "QA", projects: ["8e6f0c39-6a8b-4c1e-9d0e-1f2a3b4c5d6e"]), phase: phase
    )
    return VStack(alignment: .leading, spacing: 0) {
        VStack(alignment: .leading, spacing: 8) {
            Text(AddRepo.sheetTitle).font(.headline)
            AddRepoStepIndicator(steps: [.source, .linear, .review, .check], current: .check)
        }
        .padding([.top, .horizontal], 16)
        .padding(.bottom, 8)
        Divider()
        AddRepoCheckPage(check: check, fixMessage: fixMessage, now: setupNow)
            .frame(maxHeight: .infinity, alignment: .top)
        Divider()
        AddRepoCheckFooter(check: check, canStart: true)
    }
    .frame(width: AddRepoView.size.width, height: AddRepoView.size.height)
    .background(DesignTokens.Surface.window.color)
}

@MainActor
func firstLaunchSetup() -> some View {
    let width = DesignTokens.Layout.windowWidth - DesignTokens.Layout.sidebarWidth
    return SetupPageBody(page: SetupPage(payload: setupState, now: setupNow, timeZone: TimeZone(identifier: "UTC")!), welcome: SetupOnStart.welcome)
        .inPageContainer()
        .frame(width: width)
        .background(DesignTokens.Surface.window.color)
}

// GitHub updates (TP-953): S1, S7 with Details, S8, S10, S14 and the S12 and S11 sheets, from the card's QA fixtures.
let githubNow = ISO8601DateFormatter().date(from: "2026-10-19T12:00:00Z")!

func githubSection(_ name: String) -> GitHubUpdatesSection {
    let state = here.appendingPathComponent("../Tests/Fixtures/director-app/\(name)/api/v1/state.json").standardizedFileURL
    guard let section = GitHubUpdatesSection.decode(state: try! Data(contentsOf: state)) else { fatalError("\(name) has no GitHub updates") }
    return section
}

/// A healthy Setup page with the GitHub updates card for `section`, beside the sidebar of a 1200 pt window.
@MainActor
func githubUpdatesPage(_ section: GitHubUpdatesSection, expanded: Bool = false) -> some View {
    let width = DesignTokens.Layout.windowWidth - DesignTokens.Layout.sidebarWidth
    let utc = TimeZone(identifier: "UTC")!
    return SetupPageBody(
        page: SetupPage(payload: SetupPayload(checkedAt: githubNow), now: githubNow, timeZone: utc),
        githubUpdates: GitHubUpdatesCard(section: section, now: githubNow, timeZone: utc),
        githubExpanded: expanded
    )
        .inPageContainer()
    .frame(width: width)
    .background(DesignTokens.Surface.window.color)
}

/// A healthy Setup page with the Linear webhooks line for `health` (nil from an older Symphony), beside the sidebar of
/// a `window` pt wide window (TP-1212).
@MainActor
func linearWebhooksPage(_ health: LinearWebhookHealth?, window: CGFloat = 1440) -> some View {
    let utc = TimeZone(identifier: "UTC")!
    return SetupPageBody(
        page: SetupPage(payload: SetupPayload(checkedAt: githubNow), now: githubNow, timeZone: utc),
        githubUpdates: GitHubUpdatesCard(section: githubSection("github-updates"), now: githubNow, timeZone: utc),
        linearWebhooks: LinearWebhooksLine(health: health, now: githubNow)
    )
        .inPageContainer()
    .frame(width: window - DesignTokens.Layout.sidebarWidth)
    .background(DesignTokens.Surface.window.color)
}

/// The Linear webhooks line's states, by snapshot name.
let linearWebhookStates: [(String, LinearWebhookHealth?)] = [
    ("off", LinearWebhookHealth()),
    ("waiting", LinearWebhookHealth(enabled: true, secretConfigured: true)),
    ("arriving", LinearWebhookHealth(enabled: true, secretConfigured: true, total: 1_204, lastAt: githubNow.addingTimeInterval(-12))),
    ("refused", LinearWebhookHealth(
        enabled: true, secretConfigured: true, total: 3, rejected: 2, lastAt: githubNow.addingTimeInterval(-12),
        lastRejectedAt: githubNow.addingTimeInterval(-240), lastRejectedReason: "bad_signature"
    )),
    ("no-secret", LinearWebhookHealth(enabled: true)),
    ("not-available", nil),
]

/// A healthy Setup page with the Dispatch shadow line for `report` (nil from an older Symphony) under the Linear
/// webhooks line, beside the sidebar of a `window` pt wide window, its last differences open or closed (TP-1220).
@MainActor
func dispatchShadowPage(_ report: DispatchShadowReport?, expanded: Bool = false, window: CGFloat = 1440) -> some View {
    let utc = TimeZone(identifier: "UTC")!
    return SetupPageBody(
        page: SetupPage(payload: SetupPayload(checkedAt: githubNow), now: githubNow, timeZone: utc),
        githubUpdates: GitHubUpdatesCard(section: githubSection("github-updates"), now: githubNow, timeZone: utc),
        linearWebhooks: LinearWebhooksLine(health: linearWebhookStates[2].1, now: githubNow),
        dispatchShadow: DispatchShadowLine(report: report, now: githubNow),
        dispatchShadowExpanded: expanded
    )
        .inPageContainer()
    .frame(width: window - DesignTokens.Layout.sidebarWidth)
    .background(DesignTokens.Surface.window.color)
}

/// Ten differences, as many as Symphony keeps, newest first.
let dispatchShadowDifferences: [DispatchShadowReport.Difference] = (0..<10).map { index in
    let at = githubNow.addingTimeInterval(TimeInterval(-12 - index * 90))
    switch index % 3 {
    case 0: return .init(identifier: "TP-\(1221 + index)", side: .both, field: "priority", poll: "1", record: "2", at: at)
    case 1: return .init(identifier: "TP-\(1221 + index)", side: .record, field: "candidate", record: "Todo", at: at)
    default: return .init(identifier: "TP-\(1221 + index)", side: .poll, field: "candidate", poll: "In Progress", at: at)
    }
}

/// The Dispatch shadow line's states, by snapshot name, and whether the last differences are open.
let dispatchShadowStates: [(String, DispatchShadowReport?, Bool)] = [
    ("not-available", nil, false),
    ("poll-zero", DispatchShadowReport(cyclesCompared: 140, windowCycles: 20), false),
    ("poll-zero-open", DispatchShadowReport(cyclesCompared: 140, windowCycles: 20), true),
    ("poll-differences", DispatchShadowReport(
        cyclesCompared: 1_204, cyclesWithDifferences: 7, windowCycles: 20, windowDifferences: 12, recent: dispatchShadowDifferences
    ), false),
    ("poll-differences-open", DispatchShadowReport(
        cyclesCompared: 1_204, cyclesWithDifferences: 7, windowCycles: 20, windowDifferences: 12, recent: dispatchShadowDifferences
    ), true),
    ("record-open", DispatchShadowReport(
        source: .record, cyclesCompared: 3_410, cyclesWithDifferences: 7, windowCycles: 20, windowDifferences: 1,
        recent: Array(dispatchShadowDifferences.prefix(2))
    ), true),
]

/// A healthy Setup page with the Reconcile line for `report` (nil from an older Symphony) under the Dispatch shadow line,
/// beside the sidebar of a `window` pt wide window, its last drift open or closed (TP-1228).
@MainActor
func reconcilePage(_ report: ReconcileReport?, expanded: Bool = false, window: CGFloat = 1440) -> some View {
    let utc = TimeZone(identifier: "UTC")!
    return SetupPageBody(
        page: SetupPage(payload: SetupPayload(checkedAt: githubNow), now: githubNow, timeZone: utc),
        githubUpdates: GitHubUpdatesCard(section: githubSection("github-updates"), now: githubNow, timeZone: utc),
        linearWebhooks: LinearWebhooksLine(health: linearWebhookStates[2].1, now: githubNow),
        dispatchShadow: DispatchShadowLine(report: dispatchShadowStates[5].1, now: githubNow),
        reconcile: ReconcileLine(report: report, now: githubNow),
        reconcileExpanded: expanded
    )
        .inPageContainer()
    .frame(width: window - DesignTokens.Layout.sidebarWidth)
    .background(DesignTokens.Surface.window.color)
}

/// The repositories a running Symphony lists (TP-1238): web-shop paused this morning with the Director's reason, the
/// others dispatching.
let repositoryPauses: [RepoPauseControl] = [
    RepoPauseControl(
        key: "web-shop", state: .paused(reasons: ["focusing on Symphony this week"], since: githubNow.addingTimeInterval(-3_600)),
        now: githubNow, timeZone: TimeZone(identifier: "UTC")!
    ),
    RepoPauseControl(key: "api", state: .dispatching),
    RepoPauseControl(key: "symphony", state: .dispatching),
]

/// A healthy Setup page with its Repositories card, beside the sidebar of a `window` pt wide window (TP-1238).
@MainActor
func repositoriesPage(window: CGFloat = 1440) -> some View {
    let utc = TimeZone(identifier: "UTC")!
    return SetupPageBody(
        page: SetupPage(payload: SetupPayload(checkedAt: githubNow), now: githubNow, timeZone: utc),
        linearWebhooks: LinearWebhooksLine(health: linearWebhookStates[2].1, now: githubNow),
        repositories: repositoryPauses
    )
        .inPageContainer()
    .frame(width: window - DesignTokens.Layout.sidebarWidth)
    .background(DesignTokens.Surface.window.color)
}

/// Ten drifts, as many as Symphony keeps, newest first; every third move back failed.
let reconcileDrifts: [ReconcileReport.Drift] = (0..<10).map { index in
    let at = githubNow.addingTimeInterval(TimeInterval(-40 - index * 120))
    let phases = [("Code Review", "Done"), ("QA", "In Progress"), ("Merging", "Todo")][index % 3]
    return .init(
        identifier: "TP-\(1300 + index)", recordPhase: phases.0, linearPhase: phases.1,
        outcome: index % 3 == 2 ? .failed : .reverted, at: at
    )
}

/// The Reconcile line's states, by snapshot name, and whether the last drift is open.
let reconcileStates: [(String, ReconcileReport?, Bool)] = [
    ("not-available", nil, false),
    ("waiting", ReconcileReport(), false),
    ("clean-open", ReconcileReport(lastRunAt: githubNow.addingTimeInterval(-120), applied: 14), true),
    ("reverted", ReconcileReport(
        lastRunAt: githubNow.addingTimeInterval(-60), applied: 2, detected: 1, reverted: 1, recent: [reconcileDrifts[0]]
    ), false),
    ("reverted-open", ReconcileReport(
        lastRunAt: githubNow.addingTimeInterval(-60), applied: 2, detected: 1, reverted: 1, recent: [reconcileDrifts[0]]
    ), true),
    ("failing-open", ReconcileReport(
        lastRunAt: githubNow.addingTimeInterval(-30), applied: 1_204, reapplied: 3, unobservedFilled: 12,
        detected: 31, reverted: 28, revertFailed: 3, recent: reconcileDrifts
    ), true),
]

/// S10: no webhook secret on this Mac while instant updates are on.
func githubSecretFailing() -> GitHubUpdatesSection {
    var section = githubSection("github-updates")
    section.secret.present = false
    return section
}

/// S14: a symphony.yml from another Mac turns instant updates on, and this Mac never ran the setup.
func githubNeedsSetup() -> GitHubUpdatesSection {
    var section = githubSection("github-updates-off")
    section.mode = .needsSetup
    section.enabled = true
    for index in section.steps.indices where ["gh_ready", "port"].contains(section.steps[index].id) {
        section.steps[index].status = .done
    }
    return section
}

@MainActor
func githubSheet(_ action: GitHubUpdatesCard.Action) -> some View {
    GitHubUpdatesSheetView(sheet: GitHubUpdatesSheet(action, section: githubSection("github-updates"))!, cancel: {}, confirm: {})
        .background(DesignTokens.Surface.window.color)
}

// The guided setup (TP-954): S2, S3 with the permission missing, S4, S5 with one repo failed, S6, and Add Repo's S13,
// from the walkthrough's QA fixtures.
func githubAnswer(_ fixture: String, _ file: String) -> GitHubUpdatesSection {
    let url = here.appendingPathComponent("../Tests/Fixtures/director-app/\(fixture)/api/v1/setup/\(file)").standardizedFileURL
    guard let section = GitHubUpdatesSection.decode(try! Data(contentsOf: url)) else { fatalError("\(url.path) has no GitHub updates") }
    return section
}

@MainActor
func githubSetup(_ page: GitHubUpdatesSetup.Page, answer: String? = nil, change: (inout GitHubUpdatesSetup) -> Void = { _ in }) -> some View {
    var setup = GitHubUpdatesSetup(purpose: .turnOn, section: githubSection("github-updates-off"))
    if let answer { setup.accept(githubAnswer("github-updates-setup", answer)) }
    setup.show(page)
    change(&setup)
    return GitHubUpdatesSetupView(setup: setup).background(DesignTokens.Surface.window.color)
}

@MainActor
func addRepoInstantUpdates(steps: [AddRepoStep] = [.source, .linear, .review, .check, .instantUpdates]) -> some View {
    var step = AddRepoInstantUpdates(key: "widgets")
    step.accept(githubAnswer("github-updates-add-repo", "github_updates/test.json"))
    return VStack(alignment: .leading, spacing: 0) {
        VStack(alignment: .leading, spacing: 8) {
            Text(AddRepo.sheetTitle).font(.headline)
            AddRepoStepIndicator(steps: steps, current: .instantUpdates)
        }
        .padding([.top, .horizontal], 16)
        .padding(.bottom, 8)
        Divider()
        AddRepoInstantUpdatesPage(step: step)
            .frame(maxHeight: .infinity, alignment: .top)
        Divider()
        AddRepoInstantUpdatesFooter(step: step)
    }
    .frame(width: AddRepoView.size.width, height: AddRepoView.size.height)
    .background(DesignTokens.Surface.window.color)
}

/// Add Repo's step indicator on each page of the six steps a repo without a WORKFLOW.md has while instant updates are on,
/// as wide as the sheet's header: the steps done by their tick alone, so each line fits.
@MainActor
func addRepoSixSteps() -> some View {
    VStack(alignment: .leading, spacing: 0) {
        ForEach(AddRepoStep.allCases, id: \.self) { current in
            AddRepoStepIndicator(steps: AddRepoStep.allCases, current: current)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            Divider()
        }
    }
    .frame(width: AddRepoView.size.width)
    .background(DesignTokens.Surface.window.color)
}

// The pull request page (TP-961, D15): #448 from its QA fixture, and its states from variants of it.
let pullRequestAPI = here.appendingPathComponent("../Tests/Fixtures/director-app/pull-request/api/v1").standardizedFileURL
let pullRequestPlace = PullRequestPlace(repoKey: "symphony", number: 448)

/// #448 as the fixture serves it, with `change` applied to its JSON.
func pullRequest(_ change: (inout [String: Any]) -> Void = { _ in }) -> PullRequestPageResult {
    let data = try! Data(contentsOf: pullRequestAPI.appendingPathComponent("pull_requests/symphony/448.json"))
    var json = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
    change(&json)
    return PullRequestPageResult(.answered(try! JSONSerialization.data(withJSONObject: json), statusCode: 200))
}

/// The page in a `window` pt wide window beside the sidebar, under the window's bar.
@MainActor
func pullRequestPage(_ result: PullRequestPageResult?, window: CGFloat = DesignTokens.Layout.windowWidth) -> some View {
    let inbox = InboxPayload.decode(try! Data(contentsOf: pullRequestAPI.appendingPathComponent("inbox.json")))
    let references = (inbox?.items ?? []).reduce(into: [String: Reference]()) { $0.merge($1.references) { kept, _ in kept } }
    let screen = PullRequestScreen(
        pullRequestPlace, result: result, url: URL(string: "https://github.com/tonypine/symphony/pull/448"),
        references: references, now: now, timeZone: TimeZone(identifier: "UTC")!
    )
    let width = window - DesignTokens.Layout.sidebarWidth
    return VStack(alignment: .leading, spacing: 0) {
        // The window's bar says where the page is (TP-1496); the page's title and buttons are in its header, below.
        WindowBar(
            WindowBarControls(canGoBack: true, breadcrumb: WindowBreadcrumb(place: .pullRequest(pullRequestPlace), shownFrom: .tickets)),
            actions: WindowBarActions(), findText: .constant("")
        ) { EmptyView() }
        PullRequestPageBody(screen: screen, actions: PullRequestPageActions(), width: width)
            .inPageContainer()
            .frame(minHeight: 360)
    }
    .frame(width: width)
    .background(DesignTokens.Surface.window.color)
}

let mergedPullRequest = pullRequest {
    $0["state"] = "merged"
    $0["review_state"] = "merged"
    $0["merged_at"] = "2026-10-07T12:20:00Z"
    $0["review_history"] = ($0["review_history"] as? [Any] ?? []) + [
        ["at": "2026-10-07T11:00:00Z", "kind": "code_review", "verdict": "approve", "reason": "Only the new flow is left."],
        ["at": "2026-10-07T12:00:00Z", "kind": "qa", "verdict": "pass", "reason": "Every journey passed."],
    ]
    $0["health"] = ["checks": ["state": "passed", "passed": 9], "code_review": ["verdict": "approve", "round": 3], "qa": "pass"]
}
let closedPullRequest = pullRequest {
    $0["state"] = "closed"
    $0["review_state"] = "closed"
}
let unavailablePullRequest = pullRequest {
    $0["github"] = "unavailable"
    for key in ["state", "summary", "size", "url", "opened_at", "last_pushed_at"] { $0[key] = NSNull() }
    $0["areas"] = []
    $0["health"] = ["checks": NSNull(), "code_review": ["verdict": "request_changes", "round": 2], "qa": NSNull(), "overlaps": [["number": 446, "ticket": "TP-891"]]]
}
let untrackedPullRequest = pullRequest { $0["ticket"] = NSNull() }

// The ticket ledger's fixture (TP-1193, TP-1195): SHOP-410 with its events feed, and against an older Symphony without.
let ledgerAPI = here.appendingPathComponent("../Tests/Fixtures/director-app/ticket-ledger/api/v1").standardizedFileURL
let ledgerNow = ISO8601DateFormatter().date(from: "2026-10-18T11:20:00Z")!

// A run's steps (TP-1413): SHOP-410 with a step history, its failed tests' output listed and its build's gone.
let stepsAPI = here.appendingPathComponent("../Tests/Fixtures/director-app/ticket-steps/api/v1").standardizedFileURL

// The paused line (TP-1244): the `paused-ticket` fixture's tickets with one, two and three pause reasons.
let pausedAPI = here.appendingPathComponent("../Tests/Fixtures/director-app/paused-ticket/api/v1").standardizedFileURL
let inboxPausedAPI = here.appendingPathComponent("../Tests/Fixtures/director-app/inbox-paused/api/v1").standardizedFileURL

/// A blocked Inbox row's review reading its ticket's pause (TP-1253), in a window `window` pt wide: what is left
/// beside the sidebar and the list column, at the laptop viewport (1440) and the desktop one (2560).
@MainActor
func blockedReview(_ identifier: String, window: CGFloat) -> some View {
    guard let inbox = InboxPayload.decode(try! Data(contentsOf: inboxPausedAPI.appendingPathComponent("inbox.json")))?
        .withPauses(fromState: try? Data(contentsOf: inboxPausedAPI.appendingPathComponent("state.json"))),
        let item = inbox.items.first(where: { $0.identifier == identifier })
    else { fatalError("\(identifier) is missing from the paused Inbox fixture") }
    return review(item, width: window - DesignTokens.Layout.sidebarWidth - DesignTokens.Layout.listColumnWidth)
}

// Move to… (TP-1328): the `parked-backlog` fixture's SHOP-430, parked in Backlog by the dispatch loop.
let parkedAPI = here.appendingPathComponent("../Tests/Fixtures/director-app/parked-backlog/api/v1").standardizedFileURL

/// The sheet Move to… → In Progress opens on SHOP-430, with the walkthrough's note typed.
@MainActor
func moveSheet(error: String? = nil) -> some View {
    let sheet = MoveSheet(identifier: "SHOP-430", from: "Backlog", to: MachinePhase(name: "In Progress", dispatches: true))
    return MoveSheetView(sheet: sheet, working: false, error: error, note: "resume with the work", cancel: {}, confirm: { _ in })
        .background(DesignTokens.Surface.window.color)
}

// Cancel Ticket… (TP-1317): the `ticket-page` fixture's TP-1244, running in Rework with PR #741 open.

/// The sheet Cancel Ticket… opens on TP-1244, with the walkthrough's note typed.
@MainActor
func cancelTicketSheet(error: String? = nil) -> some View {
    let sheet = CancelTicketSheet(identifier: "TP-1244", from: "Rework", isRunning: true, hasOpenPullRequest: true)
    return CancelTicketSheetView(sheet: sheet, working: false, error: error, note: "superseded by the secrets redesign", keep: {}, confirm: { _ in })
        .background(DesignTokens.Surface.window.color)
}

// Start now (TP-1330): the `start-now` fixture's SHOP-320, a Todo ticket waiting while every slot is busy, and the
// `start-now-paused` fixture's, on a paused Symphony.
let startAPI = here.appendingPathComponent("../Tests/Fixtures/director-app/start-now/api/v1").standardizedFileURL
let startPausedAPI = here.appendingPathComponent("../Tests/Fixtures/director-app/start-now-paused/api/v1").standardizedFileURL

/// Start Now disabled for each reason Symphony refuses a start with, the reason under it (also its tooltip).
@MainActor
func startDisabledReasons() -> some View {
    let reasons = [
        "dispatch is paused by the operator: Deploy freeze",
        "the repository is paused by you since 2026-10-07 14:03 UTC: Release branch cut",
        "a Question is waiting for an answer",
        "a run is already working on the ticket",
        "the ticket is in Backlog; move it first",
        "the ticket is Done; only an open ticket can be started",
        "the ticket's plan waits on a person",
        "the ticket waits on its sub-tickets",
    ]
    return VStack(alignment: .leading, spacing: DesignTokens.Space.s3) {
        ForEach(reasons, id: \.self) { reason in
            let start = TicketStart(allowed: false, reason: reason)
            Button(TicketStart.title) {}
                .accessibilityLabel(start.accessibilityLabel("SHOP-320"))
                .directorButton(disabledReason: start.help("SHOP-320"))
        }
    }
    .padding(DesignTokens.Space.s5)
    .frame(width: 760, alignment: .leading)
    .background(DesignTokens.Surface.window.color)
}

// The shared styles (TP-1438): one state per snapshot, each on the content surface with room for the focus ring.

/// The states a style is drawn in, by the name its snapshot takes.
let interactionStates: [(String, DesignTokens.Interaction)] = [
    ("rest", .rest), ("hover", .hover), ("pressed", .press), ("selected", .selection), ("focused", .focus),
]

@MainActor
func styleStage(_ view: some View, width: CGFloat = 360) -> some View {
    view
        .padding(DesignTokens.Space.s5)
        .frame(width: width, alignment: .leading)
        .background(DesignTokens.Surface.content.color)
}

/// A ticket row as today's lists draw it, in the row's face.
@MainActor
func styledRow(_ state: DesignTokens.Interaction, reduceMotion: Bool = false) -> some View {
    styleStage(
        HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Space.s3) {
            DesignTokens.SituationKind.ci.glyph
            VStack(alignment: .leading, spacing: 2) {
                Text("SHOP-305 · Checkout total rounding").font(DesignTokens.TypeStyle.rowTitle.font)
                Text("Checks are running on PR #741.").font(DesignTokens.TypeStyle.secondary.font).foregroundStyle(.secondary)
            }
            Spacer(minLength: DesignTokens.Space.s2)
            Text("6 min").font(DesignTokens.TypeStyle.secondary.font).monospacedDigit().foregroundStyle(.secondary)
        }
        .modifier(RowFace(state: state, reduceMotion: reduceMotion))
    )
}

/// A clickable card, in the card's face; `reduceMotion` keeps a hovered card down and a pressed one at full size.
@MainActor
func styledCard(_ state: DesignTokens.Interaction, reduceMotion: Bool = false) -> some View {
    styleStage(
        Panel {
            Text("Answer in my own words").textStyle(.heading)
            Text("Tell the agent what to do instead.").font(DesignTokens.TypeStyle.secondary.font).foregroundStyle(.secondary)
        }
        .modifier(CardFace(state: state, reduceMotion: reduceMotion)),
        width: 400
    )
    .padding(DesignTokens.Space.s2)
    .background(DesignTokens.Surface.content.color)
}

// MARK: - Panel, zone title and chip (TP-1484)

/// A component on the window surface, as the catalog's canvas draws it.
@MainActor
func componentStage(_ view: some View, width: CGFloat) -> some View {
    view
        .padding(DesignTokens.Space.s6)
        .frame(width: width, alignment: .leading)
        .background(DesignTokens.Surface.window.color)
}

/// The catalog's panel under its zone title: a facts panel, a zone title with a note over its panel, and a card (a
/// titled panel with its hint as the note).
@MainActor
func panelStories() -> some View {
    componentStage(
        VStack(alignment: .leading, spacing: DesignTokens.Space.s6) {
            TitledPanel(title: "Pull request") {
                Text("PR #812 · checks passing").textStyle(.body)
                Text("9 files · +505 −52").textStyle(.secondary).foregroundStyle(DesignTokens.TextColor.secondary.color)
            }
            VStack(alignment: .leading, spacing: ZoneTitle.gap) {
                ZoneTitle("Timeline", note: "8 new since you looked at 16:50")
                Panel { Text("Implementation run 2 opened PR #812.").textStyle(.body) }
            }
            Card(title: "What happened") {
                Text("Code Review sent PR #812 back once: the timeline missed the run that was stopped. Run 2 added it, and the checks pass.")
                    .textStyle(.body)
                    .foregroundStyle(DesignTokens.TextColor.secondary.color)
                    .fixedSize(horizontal: false, vertical: true)
            }
        },
        width: 520
    )
}

/// The catalog's Chip stories (Status, Status working, Repo, Epic, Label), a plain chip, and a status chip of every
/// status.
let chipStories: [(id: String, text: String, kind: Chip.Kind)] = [
    ("status", "Waiting on you", .status(.you)),
    ("status-working", "Working", .status(.working)),
    ("repo", "symphony", .repo),
    ("epic", "Phase 3b · The Director redesigned", .epic),
    ("label", "qa:skip", .label(.idle)),
]

@MainActor
func chipVariants() -> some View {
    componentStage(
        VStack(alignment: .leading, spacing: DesignTokens.Space.s3) {
            HStack(spacing: DesignTokens.Space.s2) {
                ForEach(chipStories, id: \.id) { story in Chip(story.text, kind: story.kind) }
                Chip("design")
            }
            HStack(spacing: DesignTokens.Space.s2) {
                ForEach(DesignTokens.Status.allCases, id: \.self) { status in Chip(status.word, kind: .status(status)) }
            }
        },
        width: 820
    )
}

/// The ten situation kinds, each with its glyph in its status color and its word, in the order that picks one.
@MainActor
func situationKinds() -> some View {
    styleStage(
        VStack(alignment: .leading, spacing: DesignTokens.Space.s2) {
            ForEach(DesignTokens.SituationKind.allCases, id: \.self) { kind in
                Label {
                    Text(kind.word).font(DesignTokens.TypeStyle.rowTitle.font)
                } icon: {
                    kind.glyph
                }
            }
        }
    )
}

/// The Situation line (TP-1439): `test/fixtures/api/situations.json`, one ticket per kind, at the fixture's clock.
let situationSample: (now: Date, lines: [Situation]) = {
    let url = here.appendingPathComponent("../../test/fixtures/api/situations.json").standardizedFileURL
    guard let root = (try? JSONSerialization.jsonObject(with: Data(contentsOf: url))) as? [String: Any],
          let now = (root["now"] as? String).flatMap({ ISO8601DateFormatter().date(from: $0) }),
          let issues = root["issues"] as? [[String: Any]]
    else { fatalError("Could not read \(url.path)") }
    return (now, issues.compactMap { Situation.decode(object: $0["situation"]) })
}()

/// Every kind's line in one size, in the order of the design's table.
@MainActor
func situationLines(_ size: SituationLine.Size) -> some View {
    styleStage(
        VStack(alignment: .leading, spacing: size == .full ? DesignTokens.Space.s4 : DesignTokens.Space.s3) {
            ForEach(Array(situationSample.lines.enumerated()), id: \.offset) { _, situation in
                SituationLine(situation, reference: situationSample.now, size: size)
            }
        },
        width: size == .full ? 900 : 640
    )
}

/// A pause with two more reasons, and both sizes in a narrow column, where the cause wraps and the word stays whole.
@MainActor
func situationLineExtras() -> some View {
    var paused = situationSample.lines.first { $0.kind == .paused }!
    paused.andMore = 2
    return styleStage(
        VStack(alignment: .leading, spacing: DesignTokens.Space.s4) {
            SituationLine(paused, reference: situationSample.now, size: .full)
            SituationLine(paused, reference: situationSample.now, size: .compact)
            VStack(alignment: .leading, spacing: DesignTokens.Space.s3) {
                SituationLine(situationSample.lines[0], reference: situationSample.now, size: .full)
                SituationLine(situationSample.lines[0], reference: situationSample.now, size: .compact)
            }
            .frame(width: 420, alignment: .leading)
        },
        width: 900
    )
}

// The Situation line everywhere (TP-1441): each list that names a ticket, from the fixtures' states at their clock.
let situationsAPI = here.appendingPathComponent("../Tests/Fixtures/director-app").standardizedFileURL
let situationsNow = ISO8601DateFormatter().date(from: "2026-10-07T14:20:00Z")!

func situationsState(_ name: String) -> OverviewState {
    guard let state = OverviewState.decode(try! Data(contentsOf: situationsAPI.appendingPathComponent("\(name)/api/v1/state.json"))) else {
        fatalError("The \(name) fixture's state doesn't read")
    }
    return state
}

/// Tickets: the Situation column of each row, as the table draws it (a `Table` doesn't render offscreen), and the
/// inspector of SHOP-325 beside it.
@MainActor
func ticketsSituations() -> some View {
    let list = TicketList(state: situationsState("tickets"), now: situationsNow, timeZone: TimeZone(identifier: "UTC")!)
    return styleStage(
        HStack(alignment: .top, spacing: DesignTokens.Space.s5) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(list.rows.enumerated()), id: \.element.id) { index, row in
                    if index > 0 { Divider() }
                    let selected = row.identifier == "SHOP-301"
                    HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Space.s3) {
                        Text(row.identifier).font(DesignTokens.TypeStyle.mono.font).frame(width: 90, alignment: .leading)
                        Text(row.titleText).lineLimit(1).frame(width: 180, alignment: .leading)
                        SituationLine(row.line, reference: list.reference, size: .compact).lineLimit(1)
                    }
                    .padding(.vertical, DesignTokens.Space.s1)
                    // SHOP-301 drawn selected, as the table draws it: white text on the accent, the word included.
                    .foregroundStyle(selected ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                    .background(selected ? Color.accentColor : Color.clear)
                    .environment(\.backgroundProminence, selected ? .increased : .standard)
                }
            }
            .frame(width: 900)
            TicketDetailsPanel(
                details: TicketDetails(identifier: "SHOP-325", tracked: list.row("SHOP-325"), row: nil, reference: list.reference)!,
                reference: list.reference, actions: TicketsActions()
            )
            .frame(width: DesignTokens.Tickets.detailsWidth)
        },
        width: 1260
    )
}

/// Initiatives: BIL-200's sub-tickets, each with its line, the finished blockers struck through with their dates.
@MainActor
func initiativesSituations() -> some View {
    guard let payload = InitiativesPayload.decode(try! Data(contentsOf: situationsAPI.appendingPathComponent("inbox/api/v1/initiatives.json"))) else {
        fatalError("The inbox fixture's initiatives don't read")
    }
    let list = InitiativesList(initiatives: payload.initiatives, state: situationsState("inbox").snapshot)
    return VStack(alignment: .leading, spacing: DesignTokens.Space.s8) {
        ForEach(list.active) { initiative in
            InitiativeStoryView(
                initiative: initiative, story: InitiativeStory(initiative: initiative, reference: situationsNow), actions: InitiativeActions(),
                reference: situationsNow
            )
        }
    }
    .padding(DesignTokens.Space.s6)
    .frame(width: 960)
    .background(DesignTokens.Surface.window.color)
}

// Initiatives as designed (TP-1500): the `initiative-story` fixture, which holds the catalog's `EPICS` and
// `STORY_TITLES` (`docs/design/catalog/stories.js`), TP-1381 mid-chain, SHOP-280 with a ticket that needs a fix,
// BIL-300 with a canceled sub-ticket and SHOP-500 done, as the page draws them at the laptop's and the desktop's widths.
let storyAPI = here.appendingPathComponent("../Tests/Fixtures/director-app/initiative-story/api/v1").standardizedFileURL

/// Initiatives with `identifier` picked, in a window `window` pt wide less its sidebar: its story's fold `unfolded`,
/// the window in front or not (`windowActive`), a run's steps on the ticket being worked on.
@MainActor
func initiativeStory(_ identifier: String, window: CGFloat, unfolded: Bool = false, windowActive: Bool = true) -> some View {
    func read(_ name: String) -> Data { try! Data(contentsOf: storyAPI.appendingPathComponent(name)) }
    guard let payload = InitiativesPayload.decode(read("initiatives.json")), let state = OverviewState.decode(read("state.json")),
          let records = TicketsPayload.decode(read("tickets.json"))?.rows
    else { fatalError("The initiative-story fixture doesn't read") }
    let list = InitiativesList(initiatives: payload.initiatives, state: state.snapshot)
    guard let initiative = list.ordered.first(where: { $0.identifier == identifier }) else { fatalError("\(identifier) is missing") }
    var connected: [String: TicketConnected] = [:]
    for ticket in list.ordered.flatMap(\.subTickets) {
        if let data = try? Data(contentsOf: storyAPI.appendingPathComponent("\(ticket.identifier).json")) {
            connected[ticket.identifier] = TicketFactsRead.decode(data)?.connected
        }
    }
    let reference = state.generatedAt ?? Date()
    let story = { (initiative: Initiative) in
        InitiativeStory(initiative: initiative, records: records, connected: connected, order: state.order, reference: reference)
    }
    // The step bars on the ticket being worked on: the step it passed and the one it is on.
    let steps = [
        RunStep(id: "step-pull", stepID: "pull", title: "Pull", state: .done),
        RunStep(id: "step-code", stepID: "code", title: "Write the code", state: .current),
    ]
    let runs = Dictionary(uniqueKeysWithValues: story(initiative).currents.map {
        ($0.identifier, RunGroupModel(id: "run-\($0.identifier)", title: "Implementation run 1", state: .running, word: "Running", steps: steps))
    })
    return InitiativesBody(
        list: list, selection: .constant(initiative.id), story: story, runs: runs, actions: InitiativeActions(), reference: reference,
        width: Double(window - DesignTokens.Layout.sidebarWidth), unfolded: unfolded, windowActive: windowActive
    )
        .inPageContainer()
    .frame(width: window - DesignTokens.Layout.sidebarWidth, alignment: .topLeading)
    .background(DesignTokens.Surface.window.color)
}

/// The Inbox: TP-892's context card with its line and its connected tickets' lines.
@MainActor
func inboxContextSituations() -> some View {
    InboxReviewBody(item: item, perform: { _ in }, now: now, state: situationsState("inbox-decision").snapshot)
        .frame(width: 900)
        .background(DesignTokens.Surface.content.color)
}

/// The menu bar: each Waiting on you item as the status menu titles it, with its kind's symbol.
@MainActor
func menuWaitingSituations() -> some View {
    let tickets = situationsState("inbox-decision").snapshot.waitingOnYou + situationsState("inbox").snapshot.waitingOnYou
    return styleStage(
        VStack(alignment: .leading, spacing: DesignTokens.Space.s2) {
            Text(StatusMenu.waitingTitle).foregroundStyle(.secondary)
            ForEach(Array(tickets.enumerated()), id: \.offset) { _, ticket in
                Label(StatusMenu.waitingLine(ticket), systemImage: ticket.situation?.kind.symbol ?? ticket.kind.symbol)
            }
        },
        width: 640
    )
}

/// Home (TP-1609) from the `home-queue` fixture's generated queue, on the fixture's clock, in a window `window` wide less
/// its sidebar: Recently done (TP-1644) on `range`, open or `folded`, three slots (one working, one waiting on you, one
/// empty) and the queue's first rows; `view` picks a saved view above the queue. `fixture` names another fixture of the
/// same shape (`home-queue-done-week`: nothing done today). `fold` closes epics and shows their done rows (TP-1645).
@MainActor
func homeQueue(
    window: CGFloat, view: String? = nil, rows: Int = 14, fixture name: String = "home-queue", range: HomeRead.DoneRange = .today,
    folded: Bool = false, fold: HomeQueueFold = HomeQueueFold()
) -> some View {
    let width = window - DesignTokens.Layout.sidebarWidth
    let api = situationsAPI.appendingPathComponent("\(name)/api/v1")
    guard let fixture = HomeQueueFixture(try! Data(contentsOf: api.appendingPathComponent(HomeQueueFixture.fileName))) else {
        fatalError("The home-queue fixture doesn't read")
    }
    let viewsData = try? Data(contentsOf: api.appendingPathComponent("views.json"))
    let done = HomeRead.DonePage(range: range, limit: RecentlyDoneList.pageSize)
    let query = HomeRead.path(offset: 0, view: view, done: done).split(separator: "?").last.map(String.init)
    guard let read = HomeRead.decode(fixture.answer(query: query, views: viewsData, slotCount: nil)) else {
        fatalError("The home-queue fixture's Home read doesn't read")
    }
    let choices = GalleryChoices()
    RecentlyDoneChoices(range: range, open: !folded).save(to: choices)
    let model = HomeQueueModel(fetch: { _, _ in .unchanged }, send: { _ in .done }, view: view, choices: choices)
    model.load(read, fold: fold)
    let views = viewsData.flatMap { TicketView.views(fromViews: $0) } ?? []
    let shown = 0..<min(rows, model.pager.shownCount)
    return HomePageContent(
        model: model, views: views, notices: [], reference: situationsNow, actions: HomeActions(), range: shown,
        numberWidth: QueueRow.numberWidth(widest: model.pager.widestNumber(in: shown)),
        fractionWidth: QueueRow.fractionWidth(characters: model.pager.widestFraction(in: shown))
    )
        .inPageContainer()
    .environment(\.timeZone, TimeZone(identifier: "UTC")!)
    .frame(width: width, alignment: .topLeading)
    .background(DesignTokens.Surface.window.color)
}

/// The strip that stays on top once the cards scroll away, over the queue's first rows.
@MainActor
func homeQueueStrip(window: CGFloat) -> some View {
    let width = window - DesignTokens.Layout.sidebarWidth
    let api = situationsAPI.appendingPathComponent("home-queue/api/v1")
    let fixture = HomeQueueFixture(try! Data(contentsOf: api.appendingPathComponent(HomeQueueFixture.fileName)))!
    let read = HomeRead.decode(fixture.answer(query: "offset=0&limit=100", views: nil, slotCount: nil))!
    let model = HomeQueueModel(fetch: { _, _ in .unchanged }, send: { _ in .done })
    model.load(read)
    let range = 0..<12
    let numberWidth = QueueRow.numberWidth(widest: model.pager.widestNumber(in: range))
    return VStack(spacing: 0) {
        HomeStrip(cards: model.cards, reference: situationsNow, numberWidth: numberWidth)
        HomeQueueList(pager: model.pager, range: range, numberWidth: numberWidth)
            .inPageContainer()
            .frame(height: Double(range.count) * HomeQueuePager.pitch, alignment: .top)
            .clipped()
    }
    .frame(width: width, alignment: .topLeading)
    .background(DesignTokens.Surface.window.color)
}

/// Home on a Symphony that predates its read: the Empty state that asks for an update, never the old board.
@MainActor
func homeUnavailable(window: CGFloat) -> some View {
    EmptyState(title: EndpointPlaceholder.updateSymphony, symbol: EndpointPlaceholder.updateSymbol)
        .frame(width: window - DesignTokens.Layout.sidebarWidth, height: 600)
        .background(DesignTokens.Surface.window.color)
}

/// Home's top (TP-1454): the `home-questions` fixture's Inbox, two questions and a pause, read as the window reads it.
let homeQuestionsAPI = situationsAPI.appendingPathComponent("home-questions/api/v1")
let homeQuestionsInbox: InboxPayload = {
    guard let inbox = InboxPayload.decode(try! Data(contentsOf: homeQuestionsAPI.appendingPathComponent("inbox.json"))) else {
        fatalError("The home-questions fixture's Inbox doesn't read")
    }
    return inbox.withPauses(fromState: try? Data(contentsOf: homeQuestionsAPI.appendingPathComponent("state.json")))
}()

/// The Inbox's drawer beside Home: TP-892's review, at the drawer's ideal width.
@MainActor
func inboxDrawer() -> some View {
    guard let item = homeQuestionsInbox.items.first(where: { $0.identifier == "TP-892" }) else { fatalError("TP-892 is missing") }
    return VStack(spacing: 0) {
        InboxDrawerHeader(title: HomeInbox.drawerTitle, close: {})
        Divider()
        InboxReviewBody(item: item, perform: { _ in }, narrow: true, now: situationsNow, state: situationsState("home-questions").snapshot)
    }
    .frame(width: HomeInbox.drawerIdealWidth)
    .background(DesignTokens.Surface.content.color)
}

/// The Action rail (TP-1440): `test/fixtures/api/ticket_moves.json`, the `moves` of a few tickets, by name.
let actionRailSample: [String: TicketMoves] = {
    let url = here.appendingPathComponent("../../test/fixtures/api/ticket_moves.json").standardizedFileURL
    guard let root = (try? JSONSerialization.jsonObject(with: Data(contentsOf: url))) as? [String: Any],
          let tickets = root["tickets"] as? [[String: Any]]
    else { fatalError("Could not read \(url.path)") }
    var reads: [String: TicketMoves] = [:]
    for ticket in tickets {
        guard let name = ticket["name"] as? String,
              let data = try? JSONSerialization.data(withJSONObject: ticket),
              let moves = TicketMoves.of(issue: data)
        else { fatalError("Could not read a ticket of \(url.path)") }
        reads[name] = moves
    }
    return reads
}()

/// A rail with every move the read can allow, allowed.
let everyMoveAllowed = TicketMoves(Dictionary(uniqueKeysWithValues: TicketActionRail.Move.judged.map {
    ($0.rawValue, TicketMoveRead(allowed: true, states: $0 == .moveTo ? ["Todo", "Code Review", "Done"] : []))
}))

/// What the sample rails link to: a pull request, the ticket in Linear and its workspace.
let actionRailLinks = TicketActionRail.Links(
    pullRequest: URL(string: "https://github.com/acme/symphony/pull/741"),
    linear: URL(string: "https://linear.app/acme/issue/TP-1"),
    workspacePath: "/Users/director/symphony-workspaces/symphony/TP-1"
)

/// Each rail under a caption naming the ticket it is drawn for, at the laptop's header width (1180 pt) or the
/// desktop's (2200 pt).
@MainActor
func actionRails(_ rails: [(String, TicketMoves)], width: CGFloat, moreOpen: Bool = false) -> some View {
    styleStage(
        VStack(alignment: .leading, spacing: DesignTokens.Space.s5) {
            ForEach(Array(rails.enumerated()), id: \.offset) { _, rail in
                VStack(alignment: .leading, spacing: DesignTokens.Space.s2) {
                    Text(rail.0)
                        .font(DesignTokens.TypeStyle.secondary.font)
                        .foregroundStyle(.secondary)
                    ActionRail(
                        rail: TicketActionRail(
                            identifier: "TP-1", moves: rail.1, links: actionRailLinks, stopOnRail: TicketPageLayout.isDesktop(page: Double(width))
                        ),
                        perform: { _ in }, moreOpen: moreOpen
                    )
                }
            }
        },
        width: width
    )
}

/// Every move allowed.
@MainActor
func actionRailAllowed(width: CGFloat) -> some View {
    actionRails([("Every move allowed", everyMoveAllowed)], width: width)
}

/// Each refusal the read gives, its reason shown under its move, and More open on each.
@MainActor
func actionRailRefusals(width: CGFloat) -> some View {
    actionRails(
        [("A run is working", actionRailSample["working"]!), ("Waiting on you", actionRailSample["waiting_on_you"]!),
         ("Held for a person", actionRailSample["held"]!), ("Nothing running", actionRailSample["nothing_running"]!),
         ("Done", actionRailSample["done"]!)],
        width: width, moreOpen: true
    )
}

// MARK: - The Question block and the decision sheet (TP-1442)

/// TP-892's request with no option recommended, so nothing is picked to start with.
let unpickedAction: InboxReview.Action = {
    var open = action
    for index in open.options.indices { open.options[index].recommended = false }
    return open
}()

/// A second Question for the sheet: TP-892's options under another question.
let secondAction: InboxReview.Action = {
    var second = unpickedAction
    second.question = "Let TP-892 change the file that sets how agents work?"
    second.why = "The change needs one line in the file that sets how agents work. Agents may change it only when you say so."
    second.ifUnanswered = "TP-892 leaves the line out."
    return second
}()

/// TP-892's Question block at the laptop's column width, with its own Send under the cards.
@MainActor
func questionBlock(_ question: InboxReview.Action = action, picks: DecisionPicks = DecisionPicks(), width: CGFloat = 720) -> some View {
    QuestionBlock(action: question, picks: picks, narrow: width < DesignTokens.Layout.narrowReviewWidth, send: {})
        .padding(DesignTokens.Space.s5)
        .frame(width: width)
        .background(DesignTokens.Surface.window.color)
        .environment(\.mentionReferences, item.references)
}

/// TP-892's first option card in each of its states, and hovered and pressed again under Reduce Motion (no lift, no
/// settle).
@MainActor
func optionCardStates() -> some View {
    let card = OptionCard.cards(for: action, writeIn: true)[0]
    let states: [(String, DesignTokens.Interaction, Bool)] = [
        ("Rest", .rest, false), ("Hover", .hover, false), ("Pressed", .press, false), ("Selected", .selection, false),
        ("Focused", .focus, false), ("Hover, Reduce Motion", .hover, true), ("Pressed, Reduce Motion", .press, true),
    ]
    return VStack(alignment: .leading, spacing: DesignTokens.Space.s4) {
        ForEach(Array(states.enumerated()), id: \.offset) { _, entry in
            VStack(alignment: .leading, spacing: DesignTokens.Space.s1) {
                Text(entry.0).font(DesignTokens.TypeStyle.caption.font).foregroundStyle(.secondary)
                OptionCardFace(card: card, state: entry.1, showsKey: true, reduceMotion: entry.2)
            }
        }
    }
    .padding(DesignTokens.Space.s5)
    .frame(width: 640)
    .background(DesignTokens.Surface.window.color)
    .environment(\.mentionReferences, item.references)
}

/// The decision sheet over a dimmed laptop page, 520 pt on its right.
@MainActor
func decisionSheet(_ questions: [InboxReview.Action], picks: DecisionPicks = DecisionPicks()) -> some View {
    DesignTokens.Surface.content.color
        .frame(width: 1180, height: 900)
        .decisionSheet(isPresented: .constant(true)) {
            DecisionSheet(questions: questions, picks: picks, subtitle: "TP-892 · Remove the Final verification and Supervisor check flows",
                          pick: { _, _ in }, send: {}, close: {})
                .frame(height: 900)
        }
        .environment(\.mentionReferences, item.references)
}

// MARK: - The Run group and the Step list (TP-1443)

/// TP-1376's runs (`Tests/Fixtures/run-steps`): run 1 failed on its tests, run 2 is live on its tests step.
let runStepsFixtures = here.appendingPathComponent("../Tests/Fixtures/run-steps").standardizedFileURL
let runStepsReference = ISO8601DateFormatter().date(from: "2026-10-07T12:27:00Z")!

/// The fixture's step transcripts, kept as a read of each would keep them.
@MainActor
func runStepTranscripts() -> StepTranscripts {
    let transcripts = StepTranscripts { _ in .unreachable }
    for id in ["tr-code-1", "tr-tests-1", "tr-code-2"] {
        guard let data = try? Data(contentsOf: runStepsFixtures.appendingPathComponent("artifacts/\(id).ndjson")) else {
            fatalError("\(id) is missing from \(runStepsFixtures.path)")
        }
        transcripts.keep(TranscriptLine.lines(data), for: id)
    }
    return transcripts
}

/// Run 1 and run 2, the run now with the ticket read's step and lines.
let runStepGroups: [RunGroupModel] = {
    guard let events = try? Data(contentsOf: runStepsFixtures.appendingPathComponent("events.json")),
          let history = TicketEventsPayload.decode(events),
          let issue = try? Data(contentsOf: runStepsFixtures.appendingPathComponent("issue.json"))
    else { fatalError("The run steps fixture is missing from \(runStepsFixtures.path)") }
    return RunGroupModel.groups(history, runNow: RunNow.decode(issue: issue), liveTokens: 920_000, reference: runStepsReference)
}()

/// A run group in the laptop's main column.
@MainActor
func runGroup(_ run: RunGroupModel, unfolded: Bool? = nil) -> some View {
    RunGroup(run: run, transcripts: runStepTranscripts(), unfolded: unfolded)
        .padding(DesignTokens.Space.s5)
        .frame(width: 760)
        .background(DesignTokens.Surface.content.color)
        .environment(\.artifactImages, ticketPageImages())
}

/// A QA run that walks no steps, live: its newest lines under the run (the ticket read's `recent_lines` with no
/// `current_step`).
let liveSteplessRun: RunGroupModel = {
    var run = RunGroupModel(
        id: "qa-run-1", title: "QA run 1", state: .running, word: "Running", durationSeconds: 340, tokens: 1_200_000,
        model: "Claude Opus 5.5"
    )
    run.liveLines = [
        TranscriptLine(kind: .say, text: "Opening the ticket page on the fixture server to walk step 2.", at: "2026-10-07T12:21:40Z"),
        TranscriptLine(kind: .tool, text: "mcp__symphony__qa_open: TP-1244", at: "2026-10-07T12:21:44Z"),
        TranscriptLine(kind: .result, text: "Opened the ticket page at 1440×900.", at: "2026-10-07T12:21:52Z", durationMs: 8_100),
        TranscriptLine(kind: .say, text: "The run header shows its step bars; checking the timeline's newest line next.", at: "2026-10-07T12:22:05Z"),
    ]
    return run
}()

/// The fixture's screenshot, as a run's evidence carries it.
let runScreenshot = TicketScreenshot(
    id: "1a5944804739c3246135942da82f849565310c15e861390baa8bd75677fa48b0", label: "Ticket page at 1440×900",
    path: "api/v1/artifacts/1a5944804739c3246135942da82f849565310c15e861390baa8bd75677fa48b0", available: true
)

/// Run 2 with the screenshots it recorded: two in its code step, one on the run itself.
let runWithScreenshots: RunGroupModel = {
    var run = runStepGroups[0]
    run.steps[0].screenshots = [runScreenshot, runScreenshot]
    run.screenshots = [runScreenshot]
    return run
}()

// MARK: - The Timeline section (TP-1444)

/// Two days of a ticket with every class of entry (`Tests/Fixtures/timeline`): a move, a phase entered, a pause the
/// rules wrote as seven records, a question asked and answered, a person's action, a rule's, a verdict, a finding, a
/// note, a write recorded twice, run 1 that failed and the run now.
let timelineFixtures = here.appendingPathComponent("../Tests/Fixtures/timeline").standardizedFileURL
let timelineReference = ISO8601DateFormatter().date(from: "2026-10-08T10:27:00Z")!
let timelineCalendar: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    return calendar
}()

let timelineModel: TimelineModel = {
    guard let events = try? Data(contentsOf: timelineFixtures.appendingPathComponent("events.json")),
          let history = TicketEventsPayload.decode(events)
    else { fatalError("The timeline fixture is missing from \(timelineFixtures.path)") }
    return TimelineModel.build(history, reference: timelineReference, calendar: timelineCalendar)
}()

/// The timeline in a main column `width` wide: the laptop's (780 pt, the column's widest) or the desktop's (1040 pt,
/// where the column stops at 780 pt).
@MainActor
func timeline(
    width: CGFloat, selection: String? = nil, unfoldedRuns: Set<String>? = nil, model: TimelineModel = timelineModel,
    showAllEvents: Bool = false
) -> some View {
    TimelineSection(
        model: model, transcripts: StepTranscripts { _ in .unreachable }, calendar: timelineCalendar,
        selection: selection, unfoldedRuns: unfoldedRuns, showAllEvents: showAllEvents
    )
    .padding(DesignTokens.Space.s5)
    .frame(width: width, alignment: .leading)
    .background(DesignTokens.Surface.content.color)
}

/// Symphony's own wait notes between runs (`Tests/Fixtures/timeline/wait-notes.json`): the PR head sync waiting for
/// GitHub and the CI wait, beside a person's move and note. The waits fold behind "Show all events".
let timelineModelWaitNotes: TimelineModel = {
    guard let events = try? Data(contentsOf: timelineFixtures.appendingPathComponent("wait-notes.json")),
          let history = TicketEventsPayload.decode(events)
    else { fatalError("The wait notes fixture is missing from \(timelineFixtures.path)") }
    return TimelineModel.build(history, reference: timelineReference, calendar: timelineCalendar)
}()

/// The Conductor's turn after the first run handed off (`Tests/Fixtures/timeline/conductor.json`): its update for you,
/// its instructions to the next run and its own run.
let timelineModelConductor: TimelineModel = {
    guard let events = try? Data(contentsOf: timelineFixtures.appendingPathComponent("conductor.json")),
          let history = TicketEventsPayload.decode(events)
    else { fatalError("The Conductor's timeline fixture is missing from \(timelineFixtures.path)") }
    return TimelineModel.build(history, reference: timelineReference, calendar: timelineCalendar)
}()

/// A running rework run the Conductor steered (`Tests/Fixtures/timeline/conductor-steer.json`): its steer is one entry
/// inside the run's group.
let timelineModelConductorSteer: TimelineModel = {
    guard let events = try? Data(contentsOf: timelineFixtures.appendingPathComponent("conductor-steer.json")),
          let history = TicketEventsPayload.decode(events)
    else { fatalError("The Conductor's steer fixture is missing from \(timelineFixtures.path)") }
    return TimelineModel.build(history, reference: timelineReference, calendar: timelineCalendar)
}()

/// The Conductor speaking in its three shapes (`Tests/Fixtures/timeline/conductor-watch.json`): a message at a junction
/// between runs, a steer inside the rework run it steered (with a code block of added and removed lines), and a quiet
/// line inside the run for a watch that left it alone. A last watch of a run this page does not have falls back to the
/// timeline.
let timelineModelConductorWatch: TimelineModel = {
    guard let events = try? Data(contentsOf: timelineFixtures.appendingPathComponent("conductor-watch.json")),
          let history = TicketEventsPayload.decode(events)
    else { fatalError("The Conductor's watch fixture is missing from \(timelineFixtures.path)") }
    return TimelineModel.build(history, reference: timelineReference, calendar: timelineCalendar)
}()

/// The same page with the junction message alone: its name, the junction in words, bold, italic, code, a list, a link and
/// status tags, and a last paragraph that says what happens next.
let timelineModelConductorJunction: TimelineModel = {
    var model = timelineModelConductorWatch
    for day in model.days.indices { model.days[day].items = model.days[day].items.filter { $0.id == "entry-c4" } }
    model.days.removeAll { $0.items.isEmpty }
    return model
}()

/// The rework run with only what the Conductor sent it: the steer, whole, with its chip, or the quiet line.
func conductorRun(steered: Bool) -> RunGroupModel {
    var run = timelineModelConductorWatch.run("run-2")!
    func kept(_ message: ConductorMessage) -> Bool { message.actedOnRun == steered && message.id.hasPrefix("c") }
    run.conductorMessages = run.conductorMessages.filter { kept($0.message) }
    func keptFact(_ fact: RunFact) -> Bool { if case let .conductor(message) = fact.kind { kept(message) } else { true } }
    run.facts = run.facts.filter(keptFact)
    for index in run.steps.indices { run.steps[index].facts = run.steps[index].facts.filter(keptFact) }
    return run
}

/// The reading styles: `reading` at 16 pt, the body standard of the Briefing and the Conductor's messages, and
/// `readingCompact` at 14 pt, as it reads inside a run's group.
@MainActor
func typeStylesReading() -> some View {
    let sample = "The build failed twice on the same line, so I told the run where to look. Both failures are in the same assertion."
    return VStack(alignment: .leading, spacing: DesignTokens.Space.s4) {
        ForEach([DesignTokens.TypeStyle.reading, .readingCompact], id: \.self) { style in
            VStack(alignment: .leading, spacing: DesignTokens.Space.s1) {
                Text("\(style.cssName ?? style.rawValue): \(Int(style.size)) pt, line \(String(format: "%.2f", style.lineHeight / style.size)), tracking \(String(format: "%.2f", style.tracking * 100)) %")
                    .font(DesignTokens.TypeStyle.caption.font)
                    .foregroundStyle(DesignTokens.TextColor.tertiary.color)
                Text(sample)
                    .textStyle(style)
                    .foregroundStyle(DesignTokens.TextColor.primary.color)
                    .frame(width: 620, alignment: .leading)
            }
        }
    }
    .padding(DesignTokens.Space.s5)
    .background(DesignTokens.Surface.content.color)
}

/// The fixture's timeline with its finding resolved by a later run: the card says so, and no entry of its own does.
let timelineModelResolved: TimelineModel = {
    var model = timelineModel
    for day in model.days.indices {
        for index in model.days[day].items.indices {
            guard case var .entry(entry) = model.days[day].items[index], entry.finding != nil else { continue }
            entry.finding?.resolution = "Resolved in Implementation run 2"
            model.days[day].items[index] = .entry(entry)
        }
    }
    return model
}()

// MARK: - The Lifecycle section and the Phase path (TP-1445)

/// Three tickets (`Tests/Fixtures/lifecycle`): one mid-way, in Coding the third time after Code Review sent it back; one
/// Done; one in QA at 95 % of its cap.
let lifecycleFixtures = here.appendingPathComponent("../Tests/Fixtures/lifecycle").standardizedFileURL
let lifecycleReference = ISO8601DateFormatter().date(from: "2026-10-08T11:21:00Z")!
let lifecycleTickets = ["mid-way", "done", "near-cap"]

func lifecycleRead(_ name: String) -> TicketLifecycleRead {
    guard let data = try? Data(contentsOf: lifecycleFixtures.appendingPathComponent("\(name).json")),
          let read = TicketLifecycleRead.decode(data), read.lifecycle != nil, read.phasePath != nil
    else { fatalError("The lifecycle fixture \(name) is missing from \(lifecycleFixtures.path)") }
    return read
}

/// The Lifecycle section of `name` in a main column `width` wide: the laptop's (780 pt) or the desktop's (1040 pt).
@MainActor
func lifecycle(_ name: String, width: CGFloat) -> some View {
    let read = lifecycleRead(name)
    return LifecycleSection(model: LifecycleModel.build(read.lifecycle!, path: read.phasePath))
        .padding(DesignTokens.Space.s5)
        .frame(width: width + 2 * DesignTokens.Space.s5, alignment: .leading)
        .background(DesignTokens.Surface.window.color)
}

/// The three tickets' phase paths, in full and compact (a board row's preview, 340 pt), in a column `width` wide.
@MainActor
func phasePaths(width: CGFloat) -> some View {
    VStack(alignment: .leading, spacing: DesignTokens.Space.s5) {
        ForEach(lifecycleTickets, id: \.self) { name in
            let model = PhasePathModel.build(lifecycleRead(name).phasePath!, reference: lifecycleReference, calendar: timelineCalendar)
            VStack(alignment: .leading, spacing: DesignTokens.Space.s3) {
                Text(name).font(DesignTokens.TypeStyle.caption.font).foregroundStyle(.tertiary)
                PhasePath(model: model)
                PhasePath(model: model, compact: true).frame(width: 340, alignment: .leading)
            }
        }
    }
    .padding(DesignTokens.Space.s5)
    .frame(width: width, alignment: .leading)
    .background(DesignTokens.Surface.content.color)
}

// MARK: - The facts rail's Pull request and Connected panels (TP-1446)

/// Four tickets (`Tests/Fixtures/facts-rail`): a green PR and nothing connected; a red PR with three workflows; no PR
/// (so no Pull request panel), in an epic, with one blocker resolved yesterday and one open; a sub-ticket of an epic with sub-tickets of its own
/// (TP-1651), its Connected panel's Epic block above its Sub-tickets list.
let factsFixtures = here.appendingPathComponent("../Tests/Fixtures/facts-rail").standardizedFileURL
let factsReference = ISO8601DateFormatter().date(from: "2026-11-10T15:00:00Z")!
let factsTickets = ["green-pr", "red-pr", "blockers", "sub-tickets"]

/// The two panels of `name`'s facts rail, one under the other, `width` wide: the laptop's (340 pt) or the desktop's
/// (440 pt).
@MainActor
func factsRail(_ name: String, width: CGFloat) -> some View {
    guard let data = try? Data(contentsOf: factsFixtures.appendingPathComponent("\(name).json")),
          let read = TicketFactsRead.decode(data)
    else { fatalError("The facts rail fixture \(name) is missing from \(factsFixtures.path)") }
    return VStack(alignment: .leading, spacing: DesignTokens.Space.s5) {
        if let pullRequest = PullRequestPanelModel.build(read.pullRequest) {
            PullRequestPanel(model: pullRequest, open: { _ in })
        }
        ConnectedPanel(model: ConnectedPanelModel.build(read.connected), openTicket: { _ in }, openInitiatives: {})
    }
    .frame(width: width, alignment: .leading)
    .padding(DesignTokens.Space.s5)
    .background(DesignTokens.Surface.window.color)
}

// MARK: - The facts rail's Decisions panel and the brief (TP-1447, TP-1504)

/// The Decisions panel with two decisions, the newest first: one answered today, a ruling from three days before.
@MainActor
func factsDecisions(width: CGFloat) -> some View {
    let decisions = [
        TicketDecision(
            id: "D1", date: "2026-11-07", title: "Keep the facts rail at 340 pt on a laptop",
            question: "How wide is the facts rail on a laptop?", answer: "340 pt, as the catalog shows; the desktop keeps 440 pt."
        ),
        TicketDecision(id: "D2", date: "2026-11-10", answer: "Fold the brief to three lines by default."),
    ]
    return DecisionsPanel(model: DecisionsPanelModel.build(decisions, reference: factsReference, calendar: timelineCalendar))
        .frame(width: width, alignment: .leading)
        .padding(DesignTokens.Space.s5)
        .background(DesignTokens.Surface.window.color)
}

/// The brief's three forms: folded, unfolded with its walkthrough and what was asked, and "Asked for" before any run
/// wrote one (`Tests/Fixtures/facts-rail/details.json` and `details-unread.json`).
enum BriefStory: String, CaseIterable {
    case folded, unfolded, askedFor = "asked-for"
}

/// The main column's widths: a laptop's (780 pt) and a desktop's (1040 pt).
let briefWidths: [(String, CGFloat)] = [("laptop", 780), ("desktop", 1040)]

@MainActor
func briefPanel(_ story: BriefStory, width: CGFloat) -> some View {
    func read(_ file: String) -> TicketDetailsRead {
        guard let data = try? Data(contentsOf: factsFixtures.appendingPathComponent("\(file).json")), let read = TicketDetailsRead.decode(data) else {
            fatalError("The facts rail fixture \(file) is missing from \(factsFixtures.path)")
        }
        return read
    }
    let runs = (try? Data(contentsOf: factsFixtures.appendingPathComponent("details-events.json"))).flatMap(TicketEventsPayload.decode)?.runs ?? [:]
    guard let model = BriefPanelModel.build(
        read(story == .askedFor ? "details-unread" : "details"), runs: runs, reference: factsReference, calendar: timelineCalendar
    ) else { fatalError("The brief's fixture holds no brief and no description") }
    return BriefPanel(model: model, open: .constant(story == .unfolded))
        .frame(width: width, alignment: .leading)
        .padding(DesignTokens.Space.s5)
        .background(DesignTokens.Surface.content.color)
}

/// The plan in a groomed ticket's Brief place (`Tests/Fixtures/director-app/ticket-page`, TP-1247): as the page opens
/// it, with its summary and a check in each state; unfolded, with the plan for the runs and what was asked; a plan
/// that holds a summary alone; one check in each state: open, proved by a test, proved by QA, waived with its reason; and
/// a draft in its second round of tracing (TP-1248).
enum PlanStory: String, CaseIterable {
    case folded, unfolded, summaryOnly = "summary-only", checkStates = "check-states", drafted

    static let eachState = [
        TicketCheckRead(id: "c1", kind: "outcome", statement: "The button on the paused line reads Release", proof: "test"),
        TicketCheckRead(
            id: "c2", kind: "outcome", statement: "The paused line says who paused the ticket, after why and since when", proof: "test",
            state: .proved, provedBy: .init(by: "test", test: "PausedLineTests › says who paused it")
        ),
        TicketCheckRead(
            id: "c3", kind: "qa", statement: "On a paused ticket's page the line reads the reason, the time and who paused it", proof: "qa",
            state: .proved, provedBy: .init(by: "qa", details: "One line at 1366 pt: why, since when, who.")
        ),
        TicketCheckRead(
            id: "c4", kind: "evidence", statement: "A screenshot of the Tickets table's paused column", proof: "attached", state: .waived,
            waived: .init(reason: "The Tickets table's paused column is out of scope for this ticket")
        ),
    ]
}

@MainActor
func planPanel(_ story: PlanStory, width: CGFloat) -> some View {
    var read = ticketPageRead(story == .drafted ? "TP-1248" : "TP-1247").detailsRead
    if story == .summaryOnly {
        read?.trace = nil
        read?.checks = []
        read?.asks = []
        read?.plan?.text = ""
    }
    if story == .checkStates { read?.checks = PlanStory.eachState }
    guard let model = PlanPanelModel.build(read) else { fatalError("The ticket page's fixture holds no plan") }
    return PlanPanel(model: model, open: .constant(story == .unfolded))
        .frame(width: width, alignment: .leading)
        .padding(DesignTokens.Space.s5)
        .background(DesignTokens.Surface.content.color)
}

// MARK: - The ticket page at laptop width (TP-1448)

/// Three moments of one ticket (`Tests/Fixtures/director-app/ticket-page`): TP-1244 with a run working on its tests,
/// TP-1245 waiting on your answer, TP-1246 shipped, each read with its events feed, its decisions and the Inbox.
let ticketPageAPI = here.appendingPathComponent("../Tests/Fixtures/director-app/ticket-page/api/v1").standardizedFileURL
let ticketPageMoments = [("TP-1244", "running"), ("TP-1245", "waiting"), ("TP-1246", "shipped")]
let ticketPageInbox: InboxPayload = {
    guard let inbox = InboxPayload.decode(try! Data(contentsOf: ticketPageAPI.appendingPathComponent("inbox.json"))) else {
        fatalError("The ticket page fixture's Inbox doesn't read")
    }
    return inbox
}()

/// The fixture's screenshots kept as the window's reads would keep them: QA's finding on TP-1244 and TP-1245 shows its
/// thumbnail (TP-1487).
@MainActor
func ticketPageImages() -> ArtifactImages {
    let images = ArtifactImages { _ in .unreachable }
    let artifacts = ticketPageAPI.appendingPathComponent("artifacts")
    for file in (try? FileManager.default.contentsOfDirectory(at: artifacts, includingPropertiesForKeys: nil)) ?? [] where file.pathExtension == "png" {
        if let data = try? Data(contentsOf: file) { images.keep(data, for: file.deletingPathExtension().lastPathComponent) }
    }
    return images
}

/// `identifier`'s page as the window builds it from the fixture; with `state`, from the reads the fixture serves
/// after that move (`state.<state>.json`, `<identifier>.<state>.json`).
func ticketPageRead(_ identifier: String, state: String? = nil) -> TicketPage {
    func data(_ path: String) -> Data? { try? Data(contentsOf: ticketPageAPI.appendingPathComponent(path)) }
    let events = data("repos/symphony/tickets/\(identifier)/events.json").flatMap(TicketEventsPayload.decode)
    return TicketPage(
        identifier: identifier,
        sources: TicketPage.Sources(state: data(["state", state, "json"].compactMap { $0 }.joined(separator: ".")), issue: data([identifier, state, "json"].compactMap { $0 }.joined(separator: ".")), events: events, feedAbsence: .unread),
        timeZone: TimeZone(identifier: "UTC")!
    )
}

/// The marks (TP-1451): TP-1244's Timeline as its page draws it, last looked at at 09:30, with its title's count, the
/// line "Since you last looked, at 09:30" and the dot on the three entries newer than it (the run now says it is live).
@MainActor
func timelineSinceLooked() -> some View {
    let page = ticketPageRead("TP-1244")
    let model = TimelineModel.build(
        page.history ?? TicketEventsPayload(), runNow: page.runNow, reference: page.reference, calendar: timelineCalendar,
        lookedAt: page.marksRead?.lookedAt
    )
    return VStack(alignment: .leading, spacing: DesignTokens.Space.s2) {
        TimelineTitle(marks: page.marksRead)
        TimelineSection(model: model, transcripts: StepTranscripts { _ in .unreachable }, calendar: timelineCalendar)
    }
    .padding(DesignTokens.Space.s5)
    .frame(width: 780, alignment: .leading)
    .background(DesignTokens.Surface.content.color)
}

// MARK: - The run in place (TP-1452)

/// `identifier`'s Timeline as its page draws it, in the laptop's 780 pt column: the run now on top with its step and
/// newest lines, or, with no run, the line from the situation (`situation` stands in for the read's own).
@MainActor
func timelineInPlace(_ identifier: String, situation: Situation? = nil) -> some View {
    let page = ticketPageRead(identifier)
    return VStack(alignment: .leading, spacing: DesignTokens.Space.s2) {
        TimelineTitle(marks: nil)
        TimelineSection(
            model: page.timelineModel(calendar: timelineCalendar),
            idle: TimelineIdleLine(situation ?? page.situation, reference: page.reference),
            transcripts: StepTranscripts { _ in .unreachable }, calendar: timelineCalendar
        )
        .environment(\.readSession, ReadSessionAction(identifier) { _ in })
    }
    .padding(DesignTokens.Space.s5)
    .frame(width: 780, alignment: .leading)
    .background(DesignTokens.Surface.content.color)
}

/// The three no-run lines: TP-1245 waiting on you, the same ticket waiting for a slot, and TP-1246 shipped.
let noRunMoments: [(String, String, Situation?)] = [
    ("waiting-on-you", "TP-1245", nil),
    ("waiting-for-slot", "TP-1245", Situation(
        kind: .slot, cause: "Every slot is taken: 3 of 3 runs are working.", next: "It starts when one frees up.",
        since: ISO8601DateFormatter().date(from: "2026-10-08T10:20:00Z")
    )),
    ("shipped", "TP-1246", nil),
]

/// The session reader on run 1 of TP-1376 (`Tests/Fixtures/run-steps`): every step's lines, the tests step's failing
/// result expanded in place.
@MainActor
func sessionReader() -> some View {
    let transcripts = runStepTranscripts()
    let reader = SessionReader.build(identifier: "TP-1376", run: runStepGroups[0]) { transcripts.lines($0) }
    let failing = reader.lines.first { $0.line.failed && $0.expands } ?? reader.lines.first { $0.expands }
    return SessionReaderPage(reader: reader, expanded: Set([failing?.id].compactMap { $0 }))
        .frame(width: 820, alignment: .topLeading)
}

/// `identifier`'s decisions, as the facts rail's Decisions panel reads them.
@MainActor
func ticketPageDecisions(_ identifier: String) -> [TicketDecision] {
    let editor = TicketDecisionsEditor()
    editor.show(identifier)
    editor.apply(try? Data(contentsOf: ticketPageAPI.appendingPathComponent("tickets/\(identifier)/decisions.json")), for: identifier)
    return editor.decisions
}

/// The whole page of `identifier` in a 1440 × 900 window beside the sidebar: about 1180 pt of content, the rail at
/// 340 pt. The page scrolls as one, so it is drawn at its whole height, down to the rail's foot.
@MainActor
func ticketPageLaptop(_ identifier: String, width: CGFloat = TicketPageLayout.laptopPageWidth, brief: TicketPageBrief = .folded) -> some View {
    let page = brief.page(identifier)
    return TicketPageBody(
        page: page, questions: TicketPage.questions(of: identifier, in: ticketPageInbox.items), width: width,
        transcripts: StepTranscripts { _ in .unreachable }, message: TicketMessageComposer(identifier: identifier),
        decisions: brief.decisions(identifier), calendar: timelineCalendar, briefOpen: .constant(brief == .unfolded)
    )
        .inPageContainer()
    .environment(\.artifactImages, ticketPageImages())
    .frame(width: width, alignment: .topLeading)
    .frame(minHeight: TicketPageLayout.laptopWindowHeight, alignment: .top)
    .background(DesignTokens.Surface.content.color)
}

// MARK: - Writing to the ticket (TP-1503)

/// The box above the timeline and what it sends, on TP-1244's page with a run working, in the laptop's 780 pt column:
/// the box empty, with a two-line draft (its ⌘↩ hint and Send), a message sent and waiting for the next run (on top,
/// above the run now), and a message a run read.
enum TicketWriting: String, CaseIterable {
    case composeEmpty = "compose-empty", composeDraft = "compose-draft", messageUnread = "message-unread", messageRead = "message-read"
}

/// A message the Director wrote to TP-1244, as its events feed serves it; `read` names the run that read it.
func ticketPageMessage(read: Bool) -> TicketEventsPayload {
    let readBy = read ? #"{"run_id": "run-gallery", "run": "Implementation run 2", "at": "2026-10-08T09:51:00Z"}"# : "null"
    let json = """
        {"timeline": [{"kind": "event", "id": "gallery-message", "seq": 9999, "at": "\(read ? "2026-10-08T09:50:00Z" : "2026-10-08T10:25:00Z")",
         "type": "message.sent", "actor": {"kind": "person", "name": "Tony"},
         "summary": {"title": "You wrote", "detail": "Keep the button word Release."},
         "payload": {"text": "Keep the button word Release, not Unblock. The old word reads as if the ticket were stuck, and it never is."},
         "read": \(readBy)}]}
        """
    guard let payload = TicketEventsPayload.decode(Data(json.utf8)) else { fatalError("The gallery's message doesn't read") }
    return payload
}

/// Writing to a groomed ticket (TP-1247), in the laptop's 780 pt column: a message with the Conductor's reply under
/// it; a message the Conductor has not answered yet, on top; and the ticket once Done (the fixture after a move), which
/// keeps its box.
enum GroomedWriting: String, CaseIterable {
    case answered = "message-answered", waiting = "message-waits-for-conductor", finished = "groomed-finished"
}

@MainActor
func groomedTicketWriting(_ moment: GroomedWriting) -> some View {
    var page = ticketPageRead("TP-1247", state: moment == .finished ? "after-move" : nil)
    if moment == .waiting { page.history?.merge(ticketPageMessage(read: false)) }
    return VStack(alignment: .leading, spacing: DesignTokens.Space.s2) {
        TimelineTitle(marks: nil)
        if page.takesMessages {
            TimelineComposer(composer: TicketMessageComposer(identifier: page.identifier), drawnAs: .rest, send: {})
        }
        TimelineSection(
            model: page.timelineModel(calendar: timelineCalendar), idle: TimelineIdleLine(page.situation, reference: page.reference),
            transcripts: StepTranscripts { _ in .unreachable }, calendar: timelineCalendar
        )
        .environment(\.readSession, ReadSessionAction(page.identifier) { _ in })
    }
    .padding(DesignTokens.Space.s5)
    .frame(width: 780, alignment: .leading)
    .background(DesignTokens.Surface.content.color)
}

@MainActor
func ticketPageWriting(_ moment: TicketWriting) -> some View {
    var page = ticketPageRead("TP-1244")
    if moment == .messageUnread || moment == .messageRead { page.history?.merge(ticketPageMessage(read: moment == .messageRead)) }
    let draft = moment == .composeDraft ? "Use the catalog’s chip in the header, not a new one.\nKeep the times at 11 pt." : ""
    return VStack(alignment: .leading, spacing: DesignTokens.Space.s2) {
        TimelineTitle(marks: nil)
        TimelineComposer(
            composer: TicketMessageComposer(identifier: page.identifier, text: draft), drawnAs: moment == .composeDraft ? .focused : .rest,
            send: {}
        )
        TimelineSection(
            model: page.timelineModel(calendar: timelineCalendar), idle: TimelineIdleLine(page.situation, reference: page.reference),
            transcripts: StepTranscripts { _ in .unreachable }, calendar: timelineCalendar
        )
        .environment(\.readSession, ReadSessionAction(page.identifier) { _ in })
    }
    .padding(DesignTokens.Space.s5)
    .frame(width: 780, alignment: .leading)
    .background(DesignTokens.Surface.content.color)
}

/// TP-1245's answers on the ticket page (TP-1450): its second option picked, or its own-words card with words in it.
let ticketPagePicked = DecisionPicks(picks: [0: 1])
var ticketPageOwnWords: DecisionPicks {
    let action = TicketPage.questions(of: "TP-1245", in: ticketPageInbox.items)[0]
    return DecisionPicks(picks: [0: action.writeInIndex], writeIns: [0: "Use the secondary colour, and keep the times at 11 pt."])
}

/// TP-1245's page in the 1440 × 900 window with Answer pressed: the decision sheet over the dimmed page, the
/// recommended answer picked, or `picks`; Send on, or off with `sending` while the answer is on its way.
@MainActor
func ticketPageAnswering(picks: DecisionPicks = DecisionPicks(), sending: Bool = false, width: CGFloat = TicketPageLayout.laptopPageWidth) -> some View {
    let identifier = "TP-1245"
    let page = ticketPageRead(identifier)
    let questions = TicketPage.questions(of: identifier, in: ticketPageInbox.items)
    let answers = TicketPageAnswers(picks: picks, sending: sending)
    return TicketPageBody(
        page: page, questions: questions, width: width, transcripts: StepTranscripts { _ in .unreachable },
        message: TicketMessageComposer(identifier: identifier), decisions: ticketPageDecisions(identifier), sheetOpen: true,
        calendar: timelineCalendar
    )
        .inPageContainer()
    .environment(\.artifactImages, ticketPageImages())
    .frame(width: width, height: TicketPageLayout.laptopWindowHeight, alignment: .top)
    .clipped()
    .background(DesignTokens.Surface.content.color)
    .decisionSheet(isPresented: .constant(true)) {
        DecisionSheet(questions: questions, picks: answers.picks, subtitle: page.sheetSubtitle, pick: { _, _ in }, send: {}, close: {},
                      sendOff: answers.sendOff)
            .frame(height: TicketPageLayout.laptopWindowHeight)
    }
}

// MARK: - The ticket page at desktop width (TP-1449)

/// The whole page of `identifier` `width` wide in a window 1360 pt tall: at 2200 pt (a 1440p display) the desktop's
/// arrangement, with a waiting ticket's Questions as the column on the far right; at 1590 and 1610 pt the two sides of
/// the 1600 pt breakpoint. The page hasn't scrolled, and is drawn at its whole height.
@MainActor
func ticketPageWide(
    _ identifier: String, width: CGFloat = TicketPageLayout.desktopPageWidth, picks: DecisionPicks = DecisionPicks(), brief: TicketPageBrief = .folded
) -> some View {
    let page = brief.page(identifier)
    let height = TicketPageLayout.desktopPageHeight
    return TicketPageBody(
        page: page, questions: TicketPage.questions(of: identifier, in: ticketPageInbox.items), answers: TicketPageAnswers(picks: picks), width: width,
        transcripts: StepTranscripts { _ in .unreachable }, message: TicketMessageComposer(identifier: identifier),
        decisions: brief.decisions(identifier), scroll: TicketPageScroll(viewport: height), calendar: timelineCalendar,
        briefOpen: .constant(brief == .unfolded)
    )
        .inPageContainer()
    .environment(\.artifactImages, ticketPageImages())
    .frame(width: width, alignment: .topLeading)
    .frame(minHeight: height, alignment: .top)
    .background(DesignTokens.Surface.content.color)
}

/// `identifier`'s page as a window `window` wide draws it, beside the sidebar: under the breakpoint the laptop's
/// arrangement (with `answering`, Answer's sheet open over it), from it on the desktop's.
@MainActor
func ticketPage(
    _ identifier: String, window: CGFloat, picks: DecisionPicks = DecisionPicks(), answering: Bool = false, brief: TicketPageBrief = .folded
) -> AnyView {
    let width = window - DesignTokens.Layout.sidebarWidth
    if TicketPageLayout.isDesktop(page: width) { return AnyView(ticketPageWide(identifier, width: width, picks: picks, brief: brief)) }
    return answering ? AnyView(ticketPageAnswering(picks: picks, width: width)) : AnyView(ticketPageLaptop(identifier, width: width, brief: brief))
}

/// The brief on top of the page and the Decisions panel (TP-1504): as the fixture has them (the brief folded, a
/// decision), the brief unfolded, "Asked for" before any run wrote a brief, and a ticket with no decisions, which has no
/// Decisions panel.
enum TicketPageBrief: String, CaseIterable {
    case folded, unfolded, askedFor = "asked-for", noDecisions = "no-decisions"

    /// `identifier`'s page, its brief taken away for "Asked for".
    func page(_ identifier: String) -> TicketPage {
        var page = ticketPageRead(identifier)
        if self == .askedFor { page.detailsRead?.brief = nil }
        return page
    }

    @MainActor
    func decisions(_ identifier: String) -> [TicketDecision] {
        self == .noDecisions ? [] : ticketPageDecisions(identifier)
    }
}

// MARK: - Work › Tickets as the table with filters (TP-1456)

/// The `tickets` fixture's answer to `GET /api/v1/tickets`, and its state for the situations and the drawer.
let ticketsPayload: TicketsPayload = {
    guard let payload = TicketsPayload.decode(try! Data(contentsOf: situationsAPI.appendingPathComponent("tickets/api/v1/tickets.json"))) else {
        fatalError("The tickets fixture's tickets read doesn't read")
    }
    return payload
}()

/// Tickets in a window `window` wide less its sidebar and 800 pt tall: the bar over the table, with the details on
/// SHOP-301 when `drawer` is set. With chips, the rows are the ones the server lets through, as it would answer.
@MainActor
func ticketsTable(window: CGFloat, query: TicketsQuery = TicketsQuery(), drawer: Bool = false) -> some View {
    let state = situationsState("tickets")
    let list = TicketList(state: state, now: situationsNow, timeZone: TimeZone(identifier: "UTC")!)
    var payload = ticketsPayload
    payload.rows = payload.rows.filter { row in
        query.chips.allSatisfy { chip in
            switch chip.filter {
            case .epic: chip.values.contains(row.epic ?? "")
            case .situation: chip.values.contains(row.text("situation") ?? "")
            case .priority: chip.values.contains(row.number("priority").map(String.init) ?? "")
            case .repo: chip.values.contains(row.repoKey ?? "")
            case .phase: chip.values.contains(row.phase ?? "")
            case .label: !Set(chip.values).isDisjoint(with: row.labels)
            case .since: true
            }
        }
    }
    var values = TicketFilterValues()
    values.learn(ticketsPayload.rows)
    return TicketsView(
        payload: payload, rows: payload.rows, list: list, query: .constant(query), values: values, search: "", selection: .constant("SHOP-301"),
        detailsShown: .constant(drawer), reference: situationsNow, actions: TicketsActions(),
        viewsMenu: TicketViewsMenu(views: savedTicketViews, currentID: nil, query: query), situations: state.snapshot.situations
    )
        .inPageContainer()
    .frame(width: window - DesignTokens.Layout.sidebarWidth, height: 800, alignment: .top)
    .background(DesignTokens.Surface.window.color)
}

// Tickets as designed (TP-1501): the `tickets-designed` fixture, which holds the catalog's `TICKET_ROWS`
// (`docs/design/catalog/stories.js`), as the page draws it in a window `window` pt wide less its sidebar.
let designedTicketsAPI = situationsAPI.appendingPathComponent("tickets-designed/api/v1")
let designedTicketsNow = ISO8601DateFormatter().date(from: "2026-11-12T16:00:00Z")!

/// Tickets with `picked` picked and the details on or off; `filtered` sets the catalog's one filter, Epic is Phase 3b,
/// and the rows are the ones the server lets through.
@MainActor
func designedTickets(window: CGFloat, filtered: Bool = false, details: Bool = false, picked: String? = nil) -> some View {
    func read(_ name: String) -> Data { try! Data(contentsOf: designedTicketsAPI.appendingPathComponent(name)) }
    guard let state = OverviewState.decode(read("state.json")), var payload = TicketsPayload.decode(read("tickets.json")) else {
        fatalError("The tickets-designed fixture doesn't read")
    }
    var values = TicketFilterValues()
    values.learn(payload.rows)
    var query = TicketsQuery(sort: TicketSort(column: "situation_since", ascending: false))
    if filtered {
        query.toggle(.epic, "Phase 3b")
        payload.rows = payload.rows.filter { $0.epic == "Phase 3b" }
    }
    let list = TicketList(state: state, now: designedTicketsNow, timeZone: TimeZone(identifier: "UTC")!)
    let pullRequests = ["TP-1441": 812, "BIL-306": 806, "SHOP-305": 812, "SHOP-301": 790, "TP-1480": 975, "SHOP-298": 781]
    return TicketsView(
        payload: payload, rows: payload.rows, list: list, query: .constant(query), values: values, search: "", selection: .constant(picked),
        detailsShown: .constant(details), reference: designedTicketsNow, actions: TicketsActions(),
        viewsMenu: TicketViewsMenu(views: [], currentID: nil, query: query), controls: TicketsBarControls(page: controlBarPage),
        situations: state.snapshot.situations, pullRequests: pullRequests
    )
        .inPageContainer()
    .frame(width: window - DesignTokens.Layout.sidebarWidth, height: 800, alignment: .top)
    .background(DesignTokens.Surface.window.color)
}

// MARK: - Saved views on Tickets (TP-1457)

/// The `ticket-views` fixture's views once "Epic 6 needs me" was saved: three, by name.
let savedTicketViews: [TicketView] = {
    let file = situationsAPI.appendingPathComponent("ticket-views/api/v1/views.after-view.1.json")
    guard let views = TicketView.views(fromViews: try! Data(contentsOf: file)), views.count == 3 else {
        fatalError("The ticket-views fixture's views don't read")
    }
    return views
}()

/// The views menu open on "Epic 6 needs me" with a filter changed since it was saved: the dot on its face, Update
/// View on.
@MainActor
func ticketViewsMenuOpen() -> some View {
    var query = savedTicketViews[0].query
    query.toggle(.priority, "1")
    return TicketViewsMenuButton(menu: TicketViewsMenu(views: savedTicketViews, currentID: savedTicketViews[0].id, query: query), drawnOpen: true)
        .padding(DesignTokens.Space.s4)
        .frame(width: 300, height: 330, alignment: .topLeading)
        .background(DesignTokens.Surface.content.color)
}

/// Save View… with the name typed.
@MainActor
func ticketViewSaveSheet() -> some View {
    TicketViewNameSheetView(sheet: .save, name: "Epic 6 needs me", working: false, error: nil, cancel: {}, confirm: { _ in })
        .background(DesignTokens.Surface.window.color)
}

/// Every column of the catalog shown, sorted by Age, youngest first.
let everyColumnQuery = TicketsQuery(columns: TicketColumn.catalog.map(\.name), sort: TicketSort(column: "created_at"))

/// Three chips: SHOP-280's sub-tickets, waiting for CI or working, urgent or high.
let threeChipsQuery = TicketsQuery(chips: [
    TicketFilterChip(filter: .epic, values: ["SHOP-280"]),
    TicketFilterChip(filter: .situation, values: ["waiting_for_ci", "working"]),
    TicketFilterChip(filter: .priority, values: ["1", "2"]),
])

// The Journal (TP-1459): the `journal` fixture's night across every ticket, at its state's clock, as the page draws it
// in a window `window` pt wide less its sidebar, unscrolled.
let journalAPI = here.appendingPathComponent("../Tests/Fixtures/director-app/journal/api/v1").standardizedFileURL
let journalNow = ISO8601DateFormatter().date(from: "2026-11-12T03:30:00Z")!

/// The Journal under `query`, from the fixture's page that answers it (`file`).
@MainActor
func journalPage(_ file: String, query: JournalQuery = JournalQuery(), window: CGFloat) -> some View {
    guard let page = JournalPayload.decode(try! Data(contentsOf: journalAPI.appendingPathComponent("\(file).json"))),
          let initiatives = InitiativesPayload.decode(try! Data(contentsOf: journalAPI.appendingPathComponent("initiatives.json")))
    else { fatalError("The journal fixture's \(file) doesn't read") }
    var feed = JournalFeed()
    feed.takeNewest(page)
    var utc = Calendar(identifier: .gregorian)
    utc.timeZone = TimeZone(identifier: "UTC")!
    return JournalView(
        model: JournalModel.build(feed, reference: journalNow, calendar: utc), query: .constant(query),
        values: JournalFilterValues(repos: ["api", "docs", "symphony", "web-shop"], epics: initiatives.initiatives.map(\.identifier), query: query),
        scrolls: false, calendar: utc
    )
        .inPageContainer()
    .frame(width: window - DesignTokens.Layout.sidebarWidth, alignment: .top)
    .background(DesignTokens.Surface.content.color)
}

/// The Journal with its reports (TP-1462): the `journal` fixture's night, its two reports pinned at the end of their
/// periods, the newer one's citations resolved by the night's events and the older one's by the read of its period, and
/// the newer one's Question open from the fixture's Inbox; with `reportsOnly`, the reports alone.
@MainActor
func journalReportsPage(window: CGFloat, reportsOnly: Bool = false) -> some View {
    func read(_ file: String) -> Data { try! Data(contentsOf: journalAPI.appendingPathComponent("\(file).json")) }
    guard let page = JournalPayload.decode(read("events")),
          let reports = JournalReportsPayload.decode(read("reports")),
          let period = JournalPayload.decode(read("events.limit=200&notable=true&since=2026-11-11T15:00:00Z&until=2026-11-11T21:00:00Z")),
          let inbox = InboxPayload.decode(read("inbox")),
          let initiatives = InitiativesPayload.decode(read("initiatives"))
    else { fatalError("The journal fixture's reports don't read") }
    var feed = JournalFeed()
    feed.takeNewest(page)
    var utc = Calendar(identifier: .gregorian)
    utc.timeZone = TimeZone(identifier: "UTC")!
    var citations = JournalCitations(page.events)
    citations.take(period.events)
    let cards = reports.reports.compactMap { JournalReportCard.build($0, citations: citations, calendar: utc) }
    var questions: [String: JournalReportQuestion] = [:]
    for card in cards {
        guard let item = inbox.items.first(where: { $0.review.action?.questionID == card.questionID }), let action = item.review.action else { continue }
        questions[card.id] = JournalReportQuestion(itemID: item.id, action: action, picks: DecisionPicks(picks: [0: 0]))
    }
    let query = JournalQuery(reportsOnly: reportsOnly)
    return JournalView(
        model: JournalModel.build(feed, reports: cards, reportsOnly: reportsOnly, reference: journalNow, calendar: utc), query: .constant(query),
        values: JournalFilterValues(repos: ["api", "docs", "symphony", "web-shop"], epics: initiatives.initiatives.map(\.identifier), query: query),
        questions: questions, scrolls: false, calendar: utc
    )
        .inPageContainer()
    .frame(width: window - DesignTokens.Layout.sidebarWidth, alignment: .top)
    .background(DesignTokens.Surface.content.color)
}

// MARK: - Insights (TP-1463)

// Quality, Usage and Shipped under their shared control bar, from the `insights` fixture's week (Nov 6–12) by day, by
// 6 h and kept to epic TP-1381, on Symphony's day 2026-11-12.
let insightsAPI = here.appendingPathComponent("../Tests/Fixtures/director-app/insights/api/v1").standardizedFileURL
let insightsToday = "2026-11-12"
let insightsNow = ISO8601DateFormatter().date(from: "2026-11-12T03:30:00Z")!
let insightsQuery = "from=2026-11-06&to=2026-11-12&unit=%@&series=tokens,runs,verdicts,shipped"
let insightsSlices: [(name: String, slice: InsightsSlice, file: String)] = [
    ("daily", InsightsSlice(), "aggregate"),
    ("6h", InsightsSlice(unit: .sixHours), "aggregate." + String(format: insightsQuery, "6h")),
    ("epic", InsightsSlice(epic: "TP-1381"), "aggregate." + String(format: insightsQuery, "day&epic=TP-1381")),
]

func insightsRead(_ file: String) -> Data {
    try! Data(contentsOf: insightsAPI.appendingPathComponent("\(file).json"))
}

/// `page` (Quality, Usage or Shipped) under the control bar, as the window draws it beside the sidebar at `window`.
@MainActor
func insightsPage(_ page: SymphonyView, slice: InsightsSlice, file: String, window: CGFloat) -> some View {
    guard let aggregate = AggregatePayload.decode(insightsRead(file)), let state = OverviewState.decode(insightsRead("state")),
          let initiatives = InitiativesPayload.decode(insightsRead("initiatives")), let history = HistoryPayload.decode(insightsRead("history")),
          let runs = QualityRun.decode(insightsRead("runs")), let details = ShippedPayload.decode(insightsRead("shipped"))
    else { fatalError("The insights fixture's \(file) doesn't read") }
    let values = InsightsControlValues(repos: state.repos, epics: initiatives.initiatives.map(\.identifier), slice: slice)
    return VStack(spacing: 0) {
        InsightsControlBar(slice: .constant(slice), values: values, today: insightsToday, summary: Insights.summary(aggregate, slice: slice, scope: .all))
        switch page {
        case .usage:
            UsageCards(usage: Usage(aggregate: aggregate, slice: slice, snapshot: state.snapshot, today: insightsToday, now: insightsNow,
                                    timeZone: TimeZone(identifier: "UTC")!))
        case .quality:
            QualityCards(quality: Quality(aggregate: aggregate, slice: slice, review: .loaded(history.review ?? ReviewHistory(), runs: runs), today: insightsToday))
        default:
            ShippedCards(shipped: Shipped(aggregate: aggregate, slice: slice, details: details, today: insightsToday))
        }
    }
    .inPageContainer()
    .frame(width: window - DesignTokens.Layout.sidebarWidth, alignment: .top)
    .background(DesignTokens.Surface.content.color)
}

/// An Insights page whose Symphony predates the aggregate read (TP-1490), at the laptop's full page height: the control
/// bar stays at the top and "Update Symphony" sits centred below it.
@MainActor
func insightsUnavailablePage(window: CGFloat) -> some View {
    guard let state = OverviewState.decode(insightsRead("state")), let initiatives = InitiativesPayload.decode(insightsRead("initiatives"))
    else { fatalError("The insights fixture's state doesn't read") }
    let slice = insightsSlices[0].slice
    let values = InsightsControlValues(repos: state.repos, epics: initiatives.initiatives.map(\.identifier), slice: slice)
    return PinnedBarPage {
        InsightsControlBar(slice: .constant(slice), values: values, today: insightsToday, summary: nil)
            .inPageContainer()
    } content: {
        EmptyState(title: EndpointPlaceholder.updateSymphony, symbol: EndpointPlaceholder.updateSymbol)
    }
    .frame(width: window - DesignTokens.Layout.sidebarWidth, height: 800)
    .background(DesignTokens.Surface.content.color)
}

MainActor.assumeIsolated {
    for (scheme, suffix) in [(ColorScheme.light, "light"), (.dark, "dark")] {
        // The shared styles (TP-1438): the control sizes, each state of a row, a card and the buttons (a selected
        // button, its menu or sheet open, stays pressed without shrinking), the pressed
        // and lifted ones with Reduce Motion off and on, a disabled button with its reason, and the situation kinds.
        // A row's and a card's states, one cell each: a state on a line under its name.
        render(casesTable(interactionStates.map { ($0.0, AnyView(styledRow($0.1))) } + [("pressed, reduce motion", AnyView(styledRow(.press, reduceMotion: true)))]),
               scheme, to: "style-row-states-\(suffix).png")
        render(casesTable(interactionStates.map { ($0.0, AnyView(styledCard($0.1))) }
                + [("hover, reduce motion", AnyView(styledCard(.hover, reduceMotion: true))), ("pressed, reduce motion", AnyView(styledCard(.press, reduceMotion: true)))]),
               scheme, to: "style-card-states-\(suffix).png")
        render(situationKinds(), scheme, to: "style-situation-kinds-\(suffix).png")
        // The catalog's panel, zone title and chip (TP-1484).
        render(panelStories(), scheme, to: "component-panel-\(suffix).png")
        render(chipVariants(), scheme, to: "component-chip-\(suffix).png")
        // The catalog's component stories, each a variation of its own under the catalog's name for it (TP-1511): the
        // Button's, Icon button's and Inline refusal's (TP-1505), the Badge's, Count badge's, Status dot's and Keyboard
        // hint's (TP-1506), the Row's (TP-1507), the Segmented control's, Pop-up's and Menu button's (TP-1508), the Text
        // field's, Search field's and Text area's (TP-1509), the Table's with a thousand rows (TP-1510), and the
        // Key-value list's and Collapsible card's (TP-1511).
        for story in allComponentStories {
            render(componentStorySnapshot(story), scheme, to: "\(story.component)-\(story.id)-\(suffix).png")
        }
        render(homeTree(selected: .more("TP-1483")), scheme, to: "tree-home-\(suffix).png")
        render(homeTree(opened: ["TP-1481"], selected: .row("TP-1484")), scheme, to: "tree-home-chain-open-\(suffix).png")
        render(progressStrips(), scheme, to: "progress-strip-initiatives-\(suffix).png")
        // The Situation line (TP-1439): every kind in the full and the compact size, "and n more", narrow.
        render(situationLines(.full), scheme, to: "situation-line-full-\(suffix).png")
        render(situationLines(.compact), scheme, to: "situation-line-compact-\(suffix).png")
        render(situationLineExtras(), scheme, to: "situation-line-extras-\(suffix).png")
        // The Situation line everywhere (TP-1441): Tickets, Initiatives, the Inbox's context, the menu bar.
        render(ticketsSituations(), scheme, to: "situations-tickets-\(suffix).png")
        render(initiativesSituations(), scheme, to: "situations-initiatives-\(suffix).png")
        // Initiatives as designed (TP-1500): mid-chain folded and unfolded, the window behind another, a ticket that
        // needs a fix, a canceled sub-ticket and a done epic, at the laptop's and the desktop's widths.
        do {
            renderScreen(scheme, to: "initiative-story-mid-chain") { window in initiativeStory("TP-1381", window: window) }
            renderScreen(scheme, to: "initiative-story-every-sub-ticket") { window in
                initiativeStory("TP-1381", window: window, unfolded: true)
            }
            renderScreen(scheme, to: "initiative-story-window-behind") { window in
                initiativeStory("TP-1381", window: window, windowActive: false)
            }
            renderScreen(scheme, to: "initiative-story-needs-a-fix") { window in initiativeStory("SHOP-280", window: window) }
            renderScreen(scheme, to: "initiative-story-done") { window in initiativeStory("SHOP-500", window: window) }
            renderScreen(scheme, to: "initiative-story-canceled") { window in initiativeStory("BIL-300", window: window) }
        }
        render(inboxContextSituations(), scheme, to: "situations-inbox-context-\(suffix).png")
        render(menuWaitingSituations(), scheme, to: "situations-menu-waiting-\(suffix).png")
        // Home (TP-1609): the slots and the queue from the generated fixture, a saved view picked, the strip over the
        // queue, and Home on a Symphony without its read, at the laptop's and the desktop's widths.
        do {
            renderScreen(scheme, to: "home-queue") { window in homeQueue(window: window) }
            // The first slot's ticket held by its repository's pause: no run works on it, and nothing on its card says one does.
            renderScreen(scheme, to: "home-queue-paused") { window in homeQueue(window: window, fixture: "home-queue-paused") }
            renderScreen(scheme, to: "home-queue-filtered") { window in homeQueue(window: window, view: "view-hub") }
            renderScreen(scheme, to: "home-queue-strip") { window in homeQueueStrip(window: window) }
            // Recently done (TP-1644): on Week, folded, and on Today with nothing done today.
            renderScreen(scheme, to: "home-queue-recently-done-week") { window in homeQueue(window: window, range: .week) }
            renderScreen(scheme, to: "home-queue-recently-done-folded") { window in homeQueue(window: window, folded: true) }
            renderScreen(scheme, to: "home-queue-recently-done-today-empty") { window in
                homeQueue(window: window, fixture: "home-queue-done-week")
            }
            // Epics and dependencies (TP-1645): the epics fixture open, an epic's done rows shown with the other closed,
            // and a saved view that keeps the epic's row above its matching sub-rows.
            renderScreen(scheme, to: "home-queue-epics") { window in homeQueue(window: window, rows: 24, fixture: "home-queue-epics") }
            renderScreen(scheme, to: "home-queue-epics-done") { window in
                homeQueue(
                    window: window, rows: 24, fixture: "home-queue-epics", fold: HomeQueueFold(closed: ["MOT-105"], showingDone: ["TP-975"])
                )
            }
            renderScreen(scheme, to: "home-queue-epics-filtered") { window in
                homeQueue(window: window, view: "view-rework", fixture: "home-queue-epics")
            }
            // The epic slot card (TP-1646): slot 1 held by an epic, its lists closed.
            renderScreen(scheme, to: "home-queue-epic-slot") { window in homeQueue(window: window, rows: 24, fixture: "home-queue-epic-slot") }
            renderScreen(scheme, to: "home-unavailable") { window in homeUnavailable(window: window) }
        }
        render(inboxDrawer(), scheme, to: "inbox-drawer-\(suffix).png")
        // The Action rail (TP-1440): every move allowed, and each refusal with its reason and More open, at the
        // laptop's and the desktop's header widths.
        for (width, name) in [(CGFloat(1180), "laptop"), (2200, "desktop")] {
            render(actionRailAllowed(width: width), scheme, to: "action-rail-allowed-\(name)-\(suffix).png")
            render(actionRailRefusals(width: width), scheme, to: "action-rail-refusals-\(name)-\(suffix).png")
        }
        // The Question block and the decision sheet (TP-1442): the option card's states, the block with nothing picked,
        // an option picked, the own-words card blank and written, and the sheet with one Question, one of two answered
        // and both.
        render(optionCardStates(), scheme, to: "question-option-card-states-\(suffix).png")
        render(questionBlock(unpickedAction), scheme, to: "question-block-unpicked-\(suffix).png")
        render(questionBlock(), scheme, to: "question-block-picked-\(suffix).png")
        render(questionBlock(picks: DecisionPicks(picks: [0: action.writeInIndex])), scheme, to: "question-block-own-words-blank-\(suffix).png")
        render(questionBlock(picks: picks), scheme, to: "question-block-own-words-\(suffix).png")
        render(questionBlock(width: 420), scheme, to: "question-block-narrow-\(suffix).png")
        render(decisionSheet([unpickedAction]), scheme, to: "decision-sheet-one-question-\(suffix).png")
        render(decisionSheet([unpickedAction, secondAction], picks: DecisionPicks(picks: [0: 0])), scheme, to: "decision-sheet-one-of-two-\(suffix).png")
        render(decisionSheet([unpickedAction, secondAction], picks: DecisionPicks(picks: [0: 0, 1: 1])), scheme, to: "decision-sheet-both-answered-\(suffix).png")
        // The Run group and the Step list (TP-1443): an ended run folded, the same run unfolded on its failed step, and
        // the run now live on its current step.
        render(runGroup(runStepGroups[0]), scheme, to: "run-group-folded-\(suffix).png")
        render(runGroup(runStepGroups[0], unfolded: true), scheme, to: "run-group-failed-step-\(suffix).png")
        render(runGroup(runStepGroups[1]), scheme, to: "run-group-run-now-\(suffix).png")
        // A QA run that walks no steps, live with its newest lines under it; a run with the screenshots it recorded,
        // under its step and under the run.
        render(runGroup(liveSteplessRun), scheme, to: "run-group-no-steps-live-lines-\(suffix).png")
        render(runGroup(runWithScreenshots, unfolded: true), scheme, to: "run-group-screenshots-\(suffix).png")
        // The Timeline section (TP-1444): a day with every entry class at the laptop's and the desktop's column widths,
        // and an entry selected with the failed run unfolded.
        render(timeline(width: 780), scheme, to: "timeline-laptop-\(suffix).png")
        render(timeline(width: 1040), scheme, to: "timeline-desktop-\(suffix).png")
        render(timeline(width: 780, selection: "entry-b2", unfoldedRuns: ["run-2", "run-1"]), scheme, to: "timeline-selected-\(suffix).png")
        // The quieter timeline: the entries that restate the runs folded behind "Show all events", the same timeline
        // with all events shown, and a finding a later run resolved.
        render(timeline(width: 780), scheme, to: "timeline-events-folded-\(suffix).png")
        render(timeline(width: 780, showAllEvents: true), scheme, to: "timeline-all-events-\(suffix).png")
        render(timeline(width: 780, model: timelineModelResolved), scheme, to: "timeline-finding-resolved-\(suffix).png")
        // Symphony's own wait notes: folded, and listed with all events shown.
        render(timeline(width: 780, model: timelineModelWaitNotes), scheme, to: "timeline-wait-notes-folded-\(suffix).png")
        render(timeline(width: 780, model: timelineModelWaitNotes, showAllEvents: true), scheme, to: "timeline-wait-notes-all-events-\(suffix).png")
        // The Conductor (its update for you always shows; its instructions and its own run under Show all events).
        render(timeline(width: 780, model: timelineModelConductor), scheme, to: "timeline-conductor-update-\(suffix).png")
        render(timeline(width: 780, model: timelineModelConductor, showAllEvents: true), scheme, to: "timeline-conductor-all-events-\(suffix).png")
        // The Conductor steering a running run: "Conductor steered" with its message inside the run's group.
        render(timeline(width: 780, model: timelineModelConductorSteer), scheme, to: "timeline-conductor-steer-\(suffix).png")
        // The Conductor speaking: a message between runs, a steer inside the run it steered, a quiet line inside a run it
        // watched and left alone, and the three on one timeline.
        render(timeline(width: 780, model: timelineModelConductorJunction), scheme, to: "timeline-conductor-junction-message-\(suffix).png")
        render(runGroup(conductorRun(steered: true), unfolded: true), scheme, to: "run-group-conductor-steer-\(suffix).png")
        render(runGroup(conductorRun(steered: false), unfolded: true), scheme, to: "run-group-conductor-watch-\(suffix).png")
        render(timeline(width: 780, unfoldedRuns: ["run-2"], model: timelineModelConductorWatch), scheme, to: "timeline-conductor-voice-\(suffix).png")
        render(typeStylesReading(), scheme, to: "type-styles-reading-\(suffix).png")
        conductorBlockRenders(scheme, suffix: suffix)
        imageViewerRenders(scheme, suffix: suffix)
        thumbnailRowRenders(scheme, suffix: suffix)
        // The marks (TP-1451): the Timeline title's count, the line where you last looked and the dots above it.
        render(timelineSinceLooked(), scheme, to: "timeline-since-looked-\(suffix).png")
        // The run in place (TP-1452): the run now on top with its newest lines, the no-run line for three situations, and
        // the session reader with a line expanded.
        render(timelineInPlace("TP-1244"), scheme, to: "timeline-run-now-\(suffix).png")
        for (name, identifier, situation) in noRunMoments {
            render(timelineInPlace(identifier, situation: situation), scheme, to: "timeline-no-run-\(name)-\(suffix).png")
        }
        render(sessionReader(), scheme, to: "session-reader-\(suffix).png")
        // The Lifecycle section and the Phase path (TP-1445): a ticket mid-way, one Done and one at 95 % of its cap, at
        // the laptop's and the desktop's column widths; their phase paths in full and compact.
        for name in lifecycleTickets {
            render(lifecycle(name, width: LifecycleSection.laptopWidth), scheme, to: "lifecycle-\(name)-laptop-\(suffix).png")
            render(lifecycle(name, width: LifecycleSection.desktopWidth), scheme, to: "lifecycle-\(name)-desktop-\(suffix).png")
        }
        render(phasePaths(width: 780), scheme, to: "phase-path-laptop-\(suffix).png")
        render(phasePaths(width: 1040), scheme, to: "phase-path-desktop-\(suffix).png")
        // The facts rail's Pull request and Connected panels (TP-1446): a green PR, a red PR with three workflows and a
        // ticket with a resolved and an open blocker, at the laptop's and the desktop's rail widths.
        for name in factsTickets {
            render(factsRail(name, width: FactsRail.laptopWidth), scheme, to: "facts-rail-\(name)-laptop-\(suffix).png")
            render(factsRail(name, width: FactsRail.desktopWidth), scheme, to: "facts-rail-\(name)-desktop-\(suffix).png")
        }
        // The Decisions panel (TP-1504), at both rail widths; a ticket with none has no panel.
        render(factsDecisions(width: FactsRail.laptopWidth), scheme, to: "facts-rail-decisions-laptop-\(suffix).png")
        render(factsDecisions(width: FactsRail.desktopWidth), scheme, to: "facts-rail-decisions-desktop-\(suffix).png")
        // The brief (TP-1504): folded, unfolded and "Asked for", at the main column's laptop and desktop widths.
        for story in BriefStory.allCases {
            for (name, width) in briefWidths {
                render(briefPanel(story, width: width), scheme, to: "brief-panel-\(story.rawValue)-\(name)-\(suffix).png")
            }
        }
        // The plan in the brief's place on a groomed ticket: folded, unfolded, a plan of a summary alone and a draft.
        for story in PlanStory.allCases {
            for (name, width) in briefWidths {
                render(planPanel(story, width: width), scheme, to: "plan-panel-\(story.rawValue)-\(name)-\(suffix).png")
            }
        }
        // The ticket page at laptop width (TP-1448): a run working, waiting on you, shipped; and Answer's sheet open.
        // The ticket page (TP-1448, TP-1449): a run working, waiting on you, shipped. In a laptop's window the page is
        // one column beside the rail; from the 1600 pt breakpoint on, the desktop's arrangement.
        for (identifier, moment) in ticketPageMoments {
            renderScreen(scheme, to: "ticket-page-\(moment)") { ticketPage(identifier, window: $0) }
        }
        // The brief and the Decisions panel (TP-1504) on TP-1244's page: unfolded, "Asked for", and no decisions.
        for brief in TicketPageBrief.allCases where brief != .folded {
            renderScreen(scheme, to: "ticket-page-brief-\(brief.rawValue)") { ticketPage("TP-1244", window: $0, brief: brief) }
        }
        // A groomed ticket's page (TP-1247): the plan in the brief's place, folded and unfolded.
        renderScreen(scheme, to: "ticket-page-groomed") { ticketPage("TP-1247", window: $0) }
        renderScreen(scheme, to: "ticket-page-plan-unfolded") { ticketPage("TP-1247", window: $0, brief: .unfolded) }
        // A ticket whose plan is a draft still, traced once (TP-1248).
        renderScreen(scheme, to: "ticket-page-plan-drafted") { ticketPage("TP-1248", window: $0) }
        // Writing to a groomed ticket: the Conductor's reply under the message, and a message it has not answered yet.
        for moment in GroomedWriting.allCases {
            render(groomedTicketWriting(moment), scheme, to: "ticket-page-\(moment.rawValue)-\(suffix).png")
        }
        // Writing to the ticket (TP-1503): the box empty, with a draft, a message waiting for the next run, one a run read.
        for moment in TicketWriting.allCases {
            render(ticketPageWriting(moment), scheme, to: "ticket-page-\(moment.rawValue)-\(suffix).png")
        }
        // Answering from the page (TP-1450): another option picked, and the Director's own words. In a laptop's window
        // they are in Answer's sheet; in a desktop's, in the column on the far right.
        renderScreen(scheme, to: "ticket-page-answer-picked") { ticketPage("TP-1245", window: $0, picks: ticketPagePicked, answering: true) }
        renderScreen(scheme, to: "ticket-page-answer-own-words") { ticketPage("TP-1245", window: $0, picks: ticketPageOwnWords, answering: true) }
        // Answer's sheet, which only a laptop's window has: open, and while the answer is on its way, Send off.
        render(ticketPageAnswering(), scheme, to: "ticket-page-answer-sheet-laptop-\(suffix).png")
        render(ticketPageAnswering(sending: true), scheme, to: "ticket-page-answer-sending-laptop-\(suffix).png")
        // The waiting ticket on either side of the 1600 pt breakpoint.
        for width in [CGFloat(1590), 1610] {
            render(ticketPageWide("TP-1245", width: width), scheme, to: "ticket-page-waiting-\(Int(width))-\(suffix).png")
        }
        render(review(width: 640, picks: picks), scheme, to: "inbox-write-in-\(suffix).png")
        // Chips inside the question, story and options, wrapping with the text (TP-952).
        render(review(width: 1200), scheme, to: "decision-chips-wide-\(suffix).png")
        render(review(width: 420), scheme, to: "decision-chips-narrow-\(suffix).png")
        // Where this ticket sits (N9, N10), last in the review: two columns, and labels above values when narrow.
        render(review(width: 1200), scheme, to: "decision-context-\(suffix).png")
        render(review(width: 420), scheme, to: "decision-context-narrow-\(suffix).png")
        render(popover("TP-891"), scheme, to: "ticket-popover-\(suffix).png")
        render(popover("#448"), scheme, to: "pr-popover-\(suffix).png")
        render(popover("TP-999"), scheme, to: "missing-popover-\(suffix).png")
        // The peek (TP-956): a ticket Symphony tracks, a pull request, and the ticket beside the decision.
        render(peekPage("TP-891"), scheme, to: "peek-ticket-\(suffix).png")
        render(peekPage("#448"), scheme, to: "peek-pr-\(suffix).png")
        render(peekBesideReview(), scheme, to: "peek-beside-review-\(suffix).png")
        // The same chips in the other reviews (TP-988).
        for (identifier, name) in [("TP-895", "pr"), ("TP-896", "clarify"), ("TP-897", "blocked")] {
            render(review(identifier), scheme, to: "\(name)-chips-\(suffix).png")
        }
        // The PR and CI watcher (TP-946): S16.
        render(watcherDecision(), scheme, to: "watcher-decision-\(suffix).png")
        // Setup (TP-910): the page with problems, its Details, healthy, no Linear key, and the fix sheets.
        render(setupPage(setupState), scheme, to: "setup-problems-\(suffix).png")
        render(setupPage(SetupPayload(problems: setupState.problems + [setupDrift], checkedAt: setupState.checkedAt),
                         expanded: ["hold_drift:web-shop", "deprecated_key:auto_review.enabled"]), scheme, to: "setup-details-\(suffix).png")
        render(setupPage(SetupPayload(checkedAt: setupState.checkedAt?.addingTimeInterval(300))), scheme, to: "setup-healthy-\(suffix).png")
        render(setupPage(setupNoKey), scheme, to: "setup-no-linear-key-\(suffix).png")
        render(setupConfigSheet(), scheme, to: "setup-config-sheet-\(suffix).png")
        render(setupLabelSheet(), scheme, to: "setup-label-sheet-\(suffix).png")
        render(setupLabelSheet(failed: true), scheme, to: "setup-fix-failed-\(suffix).png")
        // Add Repo's Check setup (TP-911): an error with its fix, the fix made, a warning only, Symphony stopped; and
        // the first launch's Setup page.
        render(addRepoCheck(.checked(addRepoAnswer("add-repo-setup", "refresh.1.json"))), scheme, to: "add-repo-check-error-\(suffix).png")
        render(addRepoCheck(.checked(addRepoAnswer("add-repo-setup", "fixes.json")), fixMessage: "Created the label “Blocked” in team QA."),
               scheme, to: "add-repo-check-fixed-\(suffix).png")
        render(addRepoCheck(.checked(addRepoAnswer("add-repo-setup-warning", "refresh.1.json"))), scheme, to: "add-repo-check-warning-\(suffix).png")
        render(addRepoCheck(.onNextStart), scheme, to: "add-repo-check-stopped-\(suffix).png")
        render(firstLaunchSetup(), scheme, to: "setup-first-launch-\(suffix).png")
        // Tickets as designed (TP-1501), the catalog's stories: the default, filtered with the details on the first
        // row, and the details on the third (the desktop's), at the laptop's and the desktop's widths.
        do {
            renderScreen(scheme, to: "tickets-default") { window in designedTickets(window: window) }
            renderScreen(scheme, to: "tickets-filtered-with-the-details") { window in
                designedTickets(window: window, filtered: true, details: true, picked: "TP-1441")
            }
            renderScreen(scheme, to: "tickets-with-the-details") { window in designedTickets(window: window, details: true, picked: "SHOP-305") }
        }
        // Tickets as the table with filters (TP-1456): every column (the table scrolls sideways, the Ticket column
        // in place), and three chips set, at the laptop's and the desktop's widths.
        do {
            renderScreen(scheme, to: "tickets-table-every-column") { window in ticketsTable(window: window, query: everyColumnQuery) }
            renderScreen(scheme, to: "tickets-table-three-chips") { window in ticketsTable(window: window, query: threeChipsQuery) }
        }
        // The Journal (TP-1459): a night with every notable class, the Everything view and the epic filter, at the
        // laptop's and the desktop's widths.
        do {
            renderScreen(scheme, to: "journal-every-class") { window in journalPage("events", window: window) }
            renderScreen(scheme, to: "journal-everything") { window in journalPage("events.limit=200&notable=false", query: JournalQuery(everything: true), window: window) }
            renderScreen(scheme, to: "journal-epic") { window in journalPage("events.epic=TP-1381&limit=200&notable=true", query: JournalQuery(epic: "TP-1381"), window: window) }
            // Reports in the Journal (TP-1462): a report with its Question open and one without, among the events, and
            // the reports alone.
            renderScreen(scheme, to: "journal-reports") { window in journalReportsPage(window: window) }
            renderScreen(scheme, to: "journal-reports-only") { window in journalReportsPage(window: window, reportsOnly: true) }
        }
        // The Insights control bar (TP-1463): Quality, Usage and Shipped by day, by 6 h and with an epic set, at the
        // laptop's and the desktop's widths.
        do {
            for (sliceName, slice, file) in insightsSlices {
                for page in [SymphonyView.quality, .usage, .shipped] {
                    renderScreen(scheme, to: "insights-\(page.rawValue)-\(sliceName)") { window in insightsPage(page, slice: slice, file: file, window: window) }
                }
            }
        }
        renderScreen(scheme, to: "insights-unavailable") { insightsUnavailablePage(window: $0) }
        // Saved views (TP-1457): the menu with three views, and the save sheet.
        render(ticketViewsMenuOpen(), scheme, to: "ticket-views-menu-\(suffix).png")
        render(ticketViewSaveSheet(), scheme, to: "ticket-views-save-sheet-\(suffix).png")
        // GitHub updates (TP-953).
        render(githubUpdatesPage(githubSection("github-updates-off")), scheme, to: "github-updates-off-\(suffix).png")
        render(githubUpdatesPage(githubSection("github-updates"), expanded: true), scheme, to: "github-updates-on-\(suffix).png")
        render(githubUpdatesPage(githubSection("github-updates-degraded")), scheme, to: "github-updates-degraded-\(suffix).png")
        render(githubUpdatesPage(githubSecretFailing()), scheme, to: "github-updates-secret-\(suffix).png")
        render(githubUpdatesPage(githubNeedsSetup()), scheme, to: "github-updates-needs-setup-\(suffix).png")
        render(githubSheet(.turnOff), scheme, to: "github-updates-turn-off-sheet-\(suffix).png")
        render(githubSheet(.recreateSecret), scheme, to: "github-updates-recreate-secret-sheet-\(suffix).png")
        // The Linear webhooks line (TP-1212): every state at the laptop viewport, and deliveries arriving at the desktop's.
        for (name, health) in linearWebhookStates {
            renderScreen(scheme, to: "linear-webhooks-\(name)") { linearWebhooksPage(health, window: $0) }
        }
        // The Dispatch shadow line (TP-1220): every state at the laptop viewport, and the ten differences at the desktop's.
        for (name, report, expanded) in dispatchShadowStates {
            renderScreen(scheme, to: "dispatch-shadow-\(name)") { dispatchShadowPage(report, expanded: expanded, window: $0) }
        }
        // The Reconcile line (TP-1228): every state at the laptop viewport, and the ten drifts at the desktop's.
        for (name, report, expanded) in reconcileStates {
            renderScreen(scheme, to: "reconcile-\(name)") { reconcilePage(report, expanded: expanded, window: $0) }
        }
        // The guided setup and Add Repo's Instant updates (TP-954).
        render(githubSetup(.start), scheme, to: "github-setup-start-\(suffix).png")
        render(githubSetup(.gitHubCLI, answer: "github_updates/run_step.2.json"), scheme, to: "github-setup-permission-\(suffix).png")
        render(githubSetup(.secretAndPort, answer: "github_updates/run_step.4.json") { $0.secretSave = .saved }, scheme, to: "github-setup-secret-\(suffix).png")
        render(githubSetup(.repos, answer: "github_updates/run_step.7.json"), scheme, to: "github-setup-repos-\(suffix).png")
        render(githubSetup(.test, answer: "github_updates/test.json") { $0.secretSave = .saved; $0.leftOnPolling = ["docs"] }, scheme,
               to: "github-setup-test-\(suffix).png")
        render(addRepoInstantUpdates(), scheme, to: "add-repo-instant-updates-\(suffix).png")
        render(addRepoInstantUpdates(steps: AddRepoStep.allCases), scheme, to: "add-repo-instant-updates-six-steps-\(suffix).png")
        render(addRepoSixSteps(), scheme, to: "add-repo-six-steps-\(suffix).png")
        // The pull request page (TP-961): #448 at 1200 and 960 pt, then its states.
        renderScreen(scheme, to: "pr-page") { pullRequestPage(pullRequest(), window: $0) }
        render(pullRequestPage(pullRequest(), window: 960), scheme, to: "pr-page-960-\(suffix).png")
        renderScreen(scheme, to: "pr-page-loading") { pullRequestPage(nil, window: $0) }
        renderScreen(scheme, to: "pr-page-merged") { pullRequestPage(mergedPullRequest, window: $0) }
        renderScreen(scheme, to: "pr-page-closed") { pullRequestPage(closedPullRequest, window: $0) }
        renderScreen(scheme, to: "pr-page-github-unavailable") { pullRequestPage(unavailablePullRequest, window: $0) }
        renderScreen(scheme, to: "pr-page-untracked") { pullRequestPage(untrackedPullRequest, window: $0) }
        renderScreen(scheme, to: "pr-page-not-found") { pullRequestPage(.notFound, window: $0) }
        // Pause one repository (TP-1238): Setup's Repositories card. Factory › Repos (SY-4): a flowing repo on each
        // section, a paused one, one that needs attention, and the empty list.
        renderScreen(scheme, to: "repo-pause-setup") { repositoriesPage(window: $0) }
        for (name, page, selection, section) in reposStates {
            renderScreen(scheme, to: name) { reposScreen(page, selection: selection, section: section, window: $0) }
        }
        // Factory › Runs (TP-1538): what opens, a model list open, a change not saved, a fallback added and dragged,
        // saving, saved, refused, and one repository's own values.
        for (name, page, drawn) in runsStates {
            renderScreen(scheme, to: name) { runsScreen(page, drawn: drawn, window: $0) }
        }
        // Factory › Runs while Anthropic is paused, and Factory › Providers (TP-1534): available, paused, at its
        // limit, one with no usage to read and one not in use; and a provider's Key block (TP-1540).
        renderScreen(scheme, to: "runs-page-provider-paused") { runsScreen(runsWithProviderPaused(), window: $0) }
        // Settings › Conductor: off, on at two junctions, and refused by symphony check.
        for (name, settings, error) in conductorSettingsStates {
            render(conductorSettings(settings, error: error), scheme, to: "settings-conductor-\(name)-\(suffix).png")
        }
        // Settings › Symphony › Address: Tailscale up, Cloudflare picked, switching, a failed check, a webhook not
        // moved, the address down, a refused switch, no account; then the rows that point back to it.
        for (name, block) in addressStates {
            render(addressSettings(block), scheme, to: "settings-address-\(name)-\(suffix).png")
        }
        render(addressConsumers(), scheme, to: "settings-address-consumers-\(suffix).png")
        for (name, providers, selection, keys) in providersStates {
            renderScreen(scheme, to: name) { providersScreen(providers, selection: selection, keys: keys, window: $0) }
        }
        // Anthropic's Claude block: not connected, signing in, connected, expired and refused.
        for (name, claude) in providersClaudeStates {
            renderScreen(scheme, to: name) { providersScreen(galleryProviders(), claude: claude, window: $0) }
        }
        // Settings › Infrastructure (SY-8): a healthy account with a host reporting and one with no heartbeat, an
        // account whose check was refused, Owned, a domain account, a Remove refused, the empty pool; then the add
        // sheet, its check running and its refusal, the domain provider's sheet, and Add a machine….
        for (name, page, selection, notice) in infrastructureStates {
            let height = name == infrastructureMacVMsChanging ? infrastructureWindowHeight : nil
            renderScreen(scheme, to: name, height: height) { infrastructureScreen(page, selection: selection, notice: notice, window: $0) }
        }
        for (name, page, tab, filter, run) in infrastructureRunsStates {
            renderScreen(scheme, to: name) { infrastructureScreen(page, selection: "pac_owned", tab: tab, runFilter: filter, openRun: run, window: $0) }
        }
        // A VM's Shell and Watch windows (R8).
        if scheme == .light {
            for (name, view) in vmSessionStories() { render(view, scheme, to: "\(name)-\(suffix).png") }
        }
        // The Repos page's Infrastructure section, in the app's window.
        for story in repoInfrastructureStories {
            renderScreen(scheme, to: story.name, height: infrastructureWindowHeight) { repoInfrastructureWindow(story, window: $0) }
        }
        render(infrastructureAddSheet(.host, provider: "prv_locaweb"), scheme, to: "infrastructure-add-host-\(suffix).png")
        render(infrastructureAddSheet(.host, provider: "prv_locaweb", phase: .checking), scheme, to: "infrastructure-add-checking-\(suffix).png")
        render(
            infrastructureAddSheet(.host, provider: "prv_locaweb", phase: .refused("The provider has no API address.")), scheme,
            to: "infrastructure-add-refused-\(suffix).png"
        )
        render(infrastructureAddSheet(.domain, provider: "dpv_cloudflare"), scheme, to: "infrastructure-add-domain-\(suffix).png")
        render(
            InfrastructureEnrolmentSheetView(sheet: .minted(galleryEnrolment()), now: ISO8601DateFormatter().date(from: "2026-12-03T06:15:00Z")!, copy: {}, close: {})
                .background(DesignTokens.Surface.window.color),
            scheme, to: "infrastructure-add-machine-\(suffix).png"
        )
        render(infrastructureVMSettingsSheet(), scheme, to: "infrastructure-vm-settings-\(suffix).png")
        render(
            infrastructureVMSettingsSheet(refused: "The host VM is applying its settings; change them once it has."), scheme,
            to: "infrastructure-vm-settings-refused-\(suffix).png"
        )
        render(infrastructureNewVMSheet(name: ""), scheme, to: "infrastructure-new-vm-\(suffix).png")
        render(infrastructureNewVMSheet(name: "symphony-host"), scheme, to: "infrastructure-new-vm-name-taken-\(suffix).png")
        render(infrastructureWorkLimitsSheet(), scheme, to: "infrastructure-work-limits-\(suffix).png")
        render(infrastructureWorkLimitsSheet(atOnce: 6), scheme, to: "infrastructure-work-limits-memory-\(suffix).png")
        render(infrastructureWorkLimitsSheet(macOS: true), scheme, to: "infrastructure-work-limits-macos-\(suffix).png")
        render(infrastructureNewVMSheet(name: "mac-2", macOS: true), scheme, to: "infrastructure-new-vm-macos-\(suffix).png")
        render(infrastructureRenameSheet(), scheme, to: "infrastructure-rename-\(suffix).png")
        render(infrastructureRenameSheet("hst_01M8X7E", name: "tickets"), scheme, to: "infrastructure-rename-typed-\(suffix).png")
        render(
            infrastructureRenameSheet("hst_01M8X7E", name: "tony-pc", refused: "Another host is called tony-pc."), scheme,
            to: "infrastructure-rename-refused-\(suffix).png"
        )
        render(infrastructureMachineMore(), scheme, to: "infrastructure-machine-more-\(suffix).png")
        render(infrastructureMachineMore(fenceReady: false), scheme, to: "infrastructure-machine-more-installed-\(suffix).png")
        render(infrastructureVMMore(), scheme, to: "infrastructure-vm-more-\(suffix).png")
        render(infrastructureDeleteConfirmations(), scheme, to: "infrastructure-vm-delete-\(suffix).png")
        render(infrastructureTicketVMSheet(), scheme, to: "infrastructure-ticket-vms-\(suffix).png")
        render(
            infrastructureTicketVMSheet(
                memoryGB: 20,
                refused: "Two ticket VMs at once would take 40 GB of memory, and the Mac can give 28 GB: lower their memory, or run one at a time."
            ), scheme, to: "infrastructure-ticket-vms-refused-\(suffix).png"
        )
        render(infrastructureJobVMSheet(), scheme, to: "infrastructure-job-vm-\(suffix).png")
        render(infrastructureJobVMSheet(changed: true), scheme, to: "infrastructure-job-vm-changed-\(suffix).png")
        render(
            infrastructureJobVMSheet(changed: true, refused: "A job VM needs 4 GB of memory at least."), scheme,
            to: "infrastructure-job-vm-refused-\(suffix).png"
        )
        render(
            infrastructureWorkLimitsSheet(refused: "Can't keep more for GitHub jobs than it takes."), scheme,
            to: "infrastructure-work-limits-refused-\(suffix).png"
        )
        // Move to… (TP-1328): the move's sheet, also with a refusal.
        render(moveSheet(), scheme, to: "move-sheet-\(suffix).png")
        render(moveSheet(error: "Couldn't move SHOP-430 to In Progress: Symphony has no record of SHOP-430 yet, so it can't move it (HTTP 409)"),
               scheme, to: "move-sheet-refused-\(suffix).png")
        render(cancelTicketSheet(), scheme, to: "cancel-ticket-sheet-\(suffix).png")
        render(cancelTicketSheet(error: "Couldn't cancel TP-1244: TP-1244's team has no Canceled state, so it can't be cancelled (HTTP 409)"),
               scheme, to: "cancel-ticket-sheet-refused-\(suffix).png")
        // Start now (TP-1330): each disabled reason.
        render(startDisabledReasons(), scheme, to: "start-now-disabled-reasons-\(suffix).png")
        // A blocked Inbox row's pause (TP-1253): stopped by the Director, and two reasons, one releasable.
        for (identifier, name) in [("TP-897", "stopped"), ("TP-899", "two-reasons")] {
            renderScreen(scheme, to: "inbox-blocked-\(name)") { blockedReview(identifier, window: $0) }
        }
    }
}

MainActor.assumeIsolated { runGallery() }
