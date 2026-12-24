import Foundation

// Factory › Repos as a page of the Symphony window (SY-4), which was its own window: the repos as List cards on the
// left, and beside them the picked repo's title, its Situation line and Pause or Resume, a section menu (Source, Linear,
// Workflow, Review, Infrastructure) and the section's settings groups and rows. The facts and the actions are the old window's,
// regrouped; this file says what each card, line, group and row says, so it is tested without a window.

/// What opens the Symphony window on its Repos page: the sidebar's Factory › Repos, the menu bar's Repos…, Setup's
/// links (none of them on a repo), and Change Review… on a ticket's page, on its repo's Review sheet, where its manual
/// review is. Each opens the page, never a window of its own.
public struct ReposOpening: Equatable {
    /// The page the window shows.
    public let view = SymphonyView.repos
    /// The repo to select, nil to keep the one selected.
    public var selection: String?
    /// The sheet to open on it.
    public var sheet: EditRepo.Section?

    /// The page, on `key`'s Review sheet when a repo is given.
    public init(repo key: String? = nil) {
        selection = key
        sheet = key == nil ? nil : .review
    }
}

/// A section of a repo's page, in the section menu's order.
public enum RepoSection: String, CaseIterable, Identifiable, Hashable {
    case source, linear, workflow, review, infrastructure

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .source: "Source"
        case .linear: "Linear"
        case .workflow: "Workflow"
        case .review: "Review"
        case .infrastructure: "Infrastructure"
        }
    }

    /// The SF Symbol of its row in the section menu.
    public var symbol: String {
        switch self {
        case .source: "folder"
        case .linear: "arrow.triangle.branch"
        case .workflow: "doc.text"
        case .review: "checkmark.shield"
        case .infrastructure: "cloud"
        }
    }

    /// The Edit… sheet of its editable group, nil for Workflow, which `symphony.yml` doesn't hold, and Infrastructure,
    /// whose environments have a page of their own (`EnvironmentForm`).
    public var edit: EditRepo.Section? {
        switch self {
        case .source: .source
        case .linear: .routing
        case .workflow, .infrastructure: nil
        case .review: .review
        }
    }

    /// The section shown first.
    public static let first = RepoSection.source
}

/// Where a repo stands, as its page's Situation line and its card's status line say it.
public struct RepoSituation: Equatable {
    public var status: DesignTokens.Status
    /// "Flowing", "Paused by you", "Needs attention", "Not working" or "Not checked".
    public var word: String
    /// What it says after the word: the counts, since when it is paused, the first problem, or why nothing was checked.
    public var cause: String?
    /// Something works on it: the dot pulses.
    public var live: Bool

    public init(status: DesignTokens.Status, word: String, cause: String? = nil, live: Bool = false) {
        self.status = status
        self.word = word
        self.cause = cause
        self.live = live
    }

    /// What VoiceOver reads for the line: "Flowing, 2 working, 4 queued".
    public var spoken: String { [word, cause].compactMap { $0 }.joined(separator: ", ") }
}

/// One repo in the list: its name, the one fact compared across the list, and the short form of its Situation line.
public struct RepoCard: Equatable, Identifiable {
    public var id: String
    public var title: String
    public var fact: String?
    public var status: DesignTokens.Status
    public var statusLine: String
    public var live: Bool

    public init(id: String, title: String, fact: String?, status: DesignTokens.Status, statusLine: String, live: Bool) {
        self.id = id
        self.title = title
        self.fact = fact
        self.status = status
        self.statusLine = statusLine
        self.live = live
    }
}

/// A button on a row of a repo's section.
public struct RepoRowAction: Equatable {
    public enum Kind: Equatable {
        /// Shows the folder or the clone selected in Finder.
        case reveal(path: String)
        case openOnGitHub(URL)
        case copy(String)
        /// Opens `WORKFLOW.md` in the app that opens it.
        case preview(path: String)
        /// Asks, then deletes Symphony's clone of a managed repo.
        case removeClone
        case revealWorktree(path: String)
        /// Asks, then stops the agent on the issue.
        case stop(issueIdentifier: String)
        case startSymphony
        /// Opens the Disconnect sheet.
        case disconnect
    }

    public var kind: Kind
    public var title: String
    /// Why the button is off, nil while it is on.
    public var disabledReason: String?
    public var destructive: Bool
    /// The help while it is on.
    public var help: String?

    public init(_ kind: Kind, title: String, disabledReason: String? = nil, destructive: Bool = false, help: String? = nil) {
        self.kind = kind
        self.title = title
        self.disabledReason = disabledReason
        self.destructive = destructive
        self.help = help
    }
}

/// A row of a section's group: its label over its line, its value, and its buttons at the trailing end.
public struct RepoRow: Equatable, Identifiable {
    public var id: String { label }
    public var label: String
    /// The value beside the buttons; nil draws the buttons alone.
    public var value: String?
    /// The line under the label: a path, a reason, an error.
    public var detail: String?
    public var tone: RepoField.Tone
    /// A path, a branch or `owner/repo`: drawn in the monospaced face.
    public var mono: Bool
    public var actions: [RepoRowAction]

    public init(
        _ label: String, value: String? = nil, detail: String? = nil, tone: RepoField.Tone = .normal, mono: Bool = false,
        actions: [RepoRowAction] = []
    ) {
        self.label = label
        self.value = value
        self.detail = detail
        self.tone = tone
        self.mono = mono
        self.actions = actions
    }

    /// A field of the old window as a row.
    public init(_ field: RepoField) {
        self.init(field.label, value: field.value, detail: field.detail, tone: field.tone)
    }

    /// Why the row is off, when every button it has is off: drawn once, with its lock, as the line under the label (the
    /// design system's disabled-with-reason row), in place of the detail, and never again under the buttons. Nil while
    /// any button is on, or for a row with none.
    public var disabledReason: String? {
        guard !actions.isEmpty, actions.allSatisfy({ $0.disabledReason != nil }) else { return nil }
        return actions.compactMap(\.disabledReason).first
    }
}

/// A group of a section: its title with the section's Edit… when it is the editable one, its rows, and its footer.
public struct RepoGroup: Equatable, Identifiable {
    public var id: String { title }
    public var title: String
    /// The sheet its Edit… opens, nil for a group with nothing to edit.
    public var edit: EditRepo.Section?
    public var rows: [RepoRow]
    public var footer: String?

    public init(_ title: String, edit: EditRepo.Section? = nil, rows: [RepoRow], footer: String? = nil) {
        self.title = title
        self.edit = edit
        self.rows = rows
        self.footer = footer
    }
}

/// What the Repos page shows: the repos as the old window built them (`ReposList.window`), how many tickets wait for a
/// slot in each, and whether Start Symphony would start it now.
public struct ReposPage: Equatable {
    public var content: ReposWindow.Content
    /// Tickets waiting for a slot, by repo key.
    public var queued: [String: Int]
    public var canStart: Bool
    /// The Linear states every repo shares, shown in each repo's Linear section.
    public var issueStates: IssueStates?

    public init(window: ReposWindow = ReposWindow(), queued: [String: Int] = [:], canStart: Bool = false) {
        content = window.content
        issueStates = window.issueStates
        self.queued = queued
        self.canStart = canStart
    }

    public static let addRepoTitle = AddRepo.buttonTitle
    /// The title of the group that holds Disconnect….
    public static let connectionTitle = "Connection"
    public static let disconnectHelp = "Remove the repo from symphony.yml. No folder is deleted."
    public static let previewTitle = "Preview"
    /// The Linear section's row of the states every repo shares.
    public static let statesLabel = "States"
    public static let statesDetail = "Picked up → done. The same for every repo, set in symphony.yml."
    public static let stopTitle = "Stop"
    /// Why a Stop is off while one is on its way.
    public static let stoppingReason = "Stopping the run…"
    public static let flowingWord = "Flowing"
    public static let pausedWord = "Paused by you"
    public static let notCheckedWord = "Not checked"

    public var repos: [RepoDetail] {
        guard case let .repos(repos) = content else { return [] }
        return repos
    }

    /// Why there are no repos to list, nil while there are.
    public var empty: ReposEmptyState? {
        guard case let .empty(state) = content else { return nil }
        return state
    }

    public var cards: [RepoCard] {
        repos.map { Self.card($0, queued: queued[$0.key] ?? 0) }
    }

    /// The repo whose page shows: `key` while the list holds it, else the first.
    public func selected(_ key: String?) -> RepoDetail? {
        repos.first { $0.key == key } ?? repos.first
    }

    /// The repo `step` places after the one shown, for the arrow keys; nil past either end.
    public func key(after key: String?, step: Int) -> String? {
        let keys = repos.map(\.key)
        guard let shown = selected(key)?.key, let index = keys.firstIndex(of: shown) else { return nil }
        let next = index + step
        return keys.indices.contains(next) ? keys[next] : nil
    }

    /// Tickets queued for the repo `key`.
    public func queued(_ key: String) -> Int { queued[key] ?? 0 }

    /// The tickets waiting for a slot, counted by repo; a ticket of no repo counts for none.
    public static func queuedCounts(_ waiting: [OverviewState.Waiting]) -> [String: Int] {
        waiting.reduce(into: [:]) { counts, ticket in
            if let key = ticket.repoKey { counts[key, default: 0] += 1 }
        }
    }

    // MARK: The card and the Situation line

    /// The card: the repo's key, how many agents work on it (else how many tickets wait), and its status line.
    public static func card(_ repo: RepoDetail, queued: Int) -> RepoCard {
        let situation = situation(repo, queued: queued)
        return RepoCard(
            id: repo.key, title: repo.key, fact: fact(working: repo.agentCount, queued: queued), status: situation.status,
            statusLine: statusLine(repo, situation: situation, queued: queued), live: situation.live
        )
    }

    /// "2 working", else "4 queued", else none.
    static func fact(working: Int, queued: Int) -> String? {
        if working > 0 { return "\(working) working" }
        if queued > 0 { return "\(queued) queued" }
        return nil
    }

    /// Where the repo stands: what needs attention first, then a pause, then whether anything was checked, else it
    /// flows with its counts.
    public static func situation(_ repo: RepoDetail, queued: Int) -> RepoSituation {
        let health = repo.health
        switch health.status {
        case .needsAttention, .notWorking:
            let first = health.problems.first { $0.severity != .info }?.title
            return RepoSituation(status: health.status.status, word: health.status.help, cause: first ?? health.summary)
        case .notChecked, .healthy:
            if let pause = repo.pause, case let .paused(reasons, _) = pause.state {
                let since = pause.since
                let cause = [since, reasons.isEmpty ? nil : reasons.joined(separator: "; ")].compactMap { $0 }.joined(separator: ": ")
                return RepoSituation(status: .idle, word: pausedWord, cause: cause.isEmpty ? nil : cause)
            }
            if health.status == .notChecked {
                return RepoSituation(status: .idle, word: notCheckedWord, cause: health.notCheckedReason)
            }
            let working = repo.agentCount
            let counts = [working > 0 ? "\(working) working" : nil, queued > 0 ? "\(queued) queued" : nil].compactMap { $0 }
            return RepoSituation(
                status: .done, word: flowingWord, cause: counts.isEmpty ? nil : counts.joined(separator: ", "), live: working > 0
            )
        }
    }

    /// The card's line: "Flowing · 2 working", "Paused by you · since 13:05", the first problem, "Not checked".
    static func statusLine(_ repo: RepoDetail, situation: RepoSituation, queued: Int) -> String {
        switch situation.word {
        case flowingWord:
            return fact(working: repo.agentCount, queued: queued).map { "\(flowingWord) · \($0)" } ?? flowingWord
        case pausedWord:
            return repo.pause?.since.map { "\(pausedWord) · \($0)" } ?? pausedWord
        case notCheckedWord:
            return notCheckedWord
        default:
            return situation.cause ?? situation.word
        }
    }

    // MARK: The sections

    /// The groups `section` shows for `repo`.
    public func groups(_ repo: RepoDetail, section: RepoSection) -> [RepoGroup] {
        switch section {
        case .source: Self.sourceGroups(repo)
        case .linear: [Self.linearGroup(repo, states: issueStates)]
        case .workflow: Self.workflowGroups(repo, canStart: canStart)
        case .review: [Self.reviewGroup(repo)]
        // Its environments come from the infrastructure reads, not the repo (`RepoInfrastructure`).
        case .infrastructure: []
        }
    }

    /// Kind, repository, the folder or the clone with Reveal in Finder, base branch; then Remove Clone… for a managed
    /// repo's clone; then Disconnect….
    static func sourceGroups(_ repo: RepoDetail) -> [RepoGroup] {
        let source = repo.source
        var rows = [RepoRow("Kind", value: source.kindTitle)]
        if let github = repo.github {
            rows.append(RepoRow(
                "Repository", value: github, mono: true,
                actions: repo.gitHubURL.map { [RepoRowAction(.openOnGitHub($0), title: ReposList.openOnGitHubTitle)] } ?? []
            ))
        }
        if let path = source.path, let shown = source.shownPath {
            rows.append(RepoRow(
                source.pathLabel, value: shown, mono: true, actions: [RepoRowAction(.reveal(path: path), title: ReposList.revealTitle)]
            ))
        } else if source.notCloned {
            rows.append(RepoRow("Clone", value: ReposList.notClonedLine))
        }
        rows.append(RepoRow("Base branch", value: source.baseBranch, mono: source.baseBranch != ReposList.defaultBranchLine))
        if let internetAccess = InternetAccess.sourceRow(repo.internetAccess) { rows.append(internetAccess) }
        if let downloads = BrowserDownloads.sourceRow(repo.browserDownloads) { rows.append(downloads) }
        var groups = [RepoGroup(EditRepo.Section.source.rawValue, edit: .source, rows: rows)]
        if let jobs = githubJobsGroup(repo) { groups.append(jobs) }
        if let removal = repo.actions.cloneRemoval, !source.notCloned {
            let blocked: String? = if case let .blocked(reason) = removal { reason } else { nil }
            let help = removal.path.map { "Delete Symphony's clone at \(($0 as NSString).abbreviatingWithTildeInPath)." }
            groups.append(RepoGroup("Clone", rows: [RepoRow(
                // The row says why its button is off, as its line: the button doesn't say it a second time.
                ManagedClones.buttonTitle.replacingOccurrences(of: "…", with: ""),
                actions: [RepoRowAction(.removeClone, title: ManagedClones.buttonTitle, disabledReason: blocked, destructive: true, help: help)]
            )]))
        }
        groups.append(RepoGroup(connectionTitle, rows: [RepoRow(
            DisconnectRepo.buttonTitle.replacingOccurrences(of: "…", with: ""), detail: disconnectHelp,
            actions: [RepoRowAction(
                .disconnect, title: DisconnectRepo.buttonTitle, disabledReason: repo.actions.disconnectProblem, destructive: true,
                help: disconnectHelp
            )]
        )]))
        return groups
    }

    public static let githubJobsTitle = "GitHub jobs"
    public static let copyTitle = "Copy"

    /// The label a workflow's job asks for a VM with, by system; or why the repo's jobs run on none, with the GitHub page that changes it.
    static func githubJobsGroup(_ repo: RepoDetail) -> RepoGroup? {
        guard let jobs = repo.githubJobs else { return nil }
        if let refused = jobs.refused {
            let settings = repo.gitHubURL.map { RepoRowAction(.openOnGitHub($0.appendingPathComponent("settings/actions")), title: ReposList.openOnGitHubTitle) }
            return RepoGroup(githubJobsTitle, rows: [RepoRow("Off", detail: refused, tone: .problem, actions: settings.map { [$0] } ?? [])])
        }
        return RepoGroup(githubJobsTitle, rows: jobs.labels.map { label in
            RepoRow(
                label.hasSuffix("macos") ? "macOS label" : "Linux label", value: label, mono: true,
                actions: [RepoRowAction(.copy(label), title: copyTitle, help: "Copy \(label)")]
            )
        })
    }

    /// The route's team, projects, labels and assignee, then the states every repo shares, under the sentence that says
    /// which issues go to the repo.
    static func linearGroup(_ repo: RepoDetail, states: IssueStates?) -> RepoGroup {
        let routing = repo.routing
        let byLabel = Dictionary(routing.fields.map { ($0.label, $0) }, uniquingKeysWith: { first, _ in first })
        let order = ["Team", "Project", "Projects", "Label", "Labels", "Assignee"]
        var rows = order.compactMap { byLabel[$0].map(RepoRow.init) }
        if let states {
            rows.append(RepoRow(statesLabel, value: states.line, detail: statesDetail))
        }
        let footer = [routing.sentence, routing.defaultLine].compactMap { $0 }.joined(separator: " ")
        return RepoGroup(EditRepo.Section.routing.rawValue, edit: .routing, rows: rows, footer: footer)
    }

    /// WORKFLOW.md with Preview and its last fetch, then the running agents with Stop; or, while only `symphony.yml` is
    /// read, the line that says why, with Start Symphony.
    static func workflowGroups(_ repo: RepoDetail, canStart: Bool) -> [RepoGroup] {
        switch repo.live {
        case let .folded(line, showsStart):
            let start = showsStart
                ? [RepoRowAction(.startSymphony, title: StatusMenu.startTitle, disabledReason: canStart ? nil : "Symphony can't start now.")]
                : []
            return [RepoGroup("WORKFLOW.md and activity", rows: [RepoRow("Live status", detail: line, actions: start)])]
        case let .status(workflow, lastFetch, agents, agentsProblem):
            var file = RepoRow(workflow)
            file.label = "WORKFLOW.md"
            if let path = repo.workflowPath {
                file.actions = [RepoRowAction(
                    .preview(path: path), title: previewTitle,
                    disabledReason: workflow.value == "Missing" ? "Symphony found no WORKFLOW.md to preview." : nil,
                    help: "Open \((path as NSString).abbreviatingWithTildeInPath)."
                )]
            }
            var lastRead = RepoRow(lastFetch)
            lastRead.label = "Last read"
            var activity: [RepoRow]
            if let agentsProblem {
                activity = [RepoRow("Agents", detail: agentsProblem, tone: .problem)]
            } else if agents.isEmpty {
                activity = [RepoRow("Agents", value: ReposList.noAgentsLine)]
            } else {
                activity = agents.map { agent in
                    var actions: [RepoRowAction] = []
                    if let path = agent.worktreePath {
                        actions.append(RepoRowAction(.revealWorktree(path: path), title: ReposList.revealWorktreeTitle))
                    }
                    actions.append(RepoRowAction(
                        .stop(issueIdentifier: agent.issueIdentifier), title: stopTitle,
                        help: "Stop the agent on \(agent.issueIdentifier)."
                    ))
                    return RepoRow(
                        agent.title, value: agent.activity,
                        detail: agent.worktreePath.map { ($0 as NSString).abbreviatingWithTildeInPath }, actions: actions
                    )
                }
            }
            return [RepoGroup("WORKFLOW.md", rows: [file, lastRead]), RepoGroup("Activity", rows: activity)]
        }
    }

    /// Manual review and the review settings `symphony.yml` holds for the repo.
    static func reviewGroup(_ repo: RepoDetail) -> RepoGroup {
        let rows = repo.manualReview.map { [RepoRow($0)] } ?? [RepoRow("Manual review", value: "Not in symphony.yml")]
        return RepoGroup(EditRepo.Section.review.rawValue, edit: .review, rows: rows)
    }
}

extension RepoPauseControl {
    /// Why Pause or Resume is off while it is on its way.
    public static let sendingReason = "Waiting for Symphony's answer…"

    /// "since 13:05", or "since Dec 1, 13:05"; nil while it isn't paused or Symphony doesn't say since when.
    public var since: String? {
        guard case let .paused(_, since?) = state else { return nil }
        return "since " + StatusMenu.clockTime(since, now: now, timeZone: timeZone, dateFormat: "MMM d, HH:mm")
    }
}
