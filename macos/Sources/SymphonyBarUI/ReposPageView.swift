import SwiftUI
import SymphonyBarCore

// Factory › Repos (SY-4), a page of the Symphony window as `docs/design/prototypes/repos-infrastructure` shapes it: the
// repos as List cards in a column on the left with Add Repo… under them, and beside them the picked repo's name, its
// Situation line and Pause or Resume, a section menu (Source, Linear, Workflow, Review, Infrastructure) drawn with the section list
// Settings uses, and the section's settings groups and rows. The Needs attention box opens the content while the repo
// has a problem; the banner of the last change sits over the head. Every fact and action is the old Repos window's;
// `ReposPage` (SymphonyBarCore) says what each card, group and row holds.

/// What the page asks of whoever holds it.
public struct ReposPageActions {
    /// Picks the repo whose page shows, by key.
    public var select: (String) -> Void
    public var selectSection: (RepoSection) -> Void
    public var addRepo: () -> Void
    /// A group's Edit…: the repo's key and the sheet.
    public var edit: (String, EditRepo.Section) -> Void
    /// A row's button on the repo `key`.
    public var perform: (_ key: String, _ action: RepoRowAction.Kind) -> Void
    /// Sends Pause or Resume; true once Symphony took it.
    public var pause: (RepoPauseControl, ControlAction) async -> Bool
    /// A button of the Needs attention box.
    public var fix: (RepoHealth.Fix) -> Void
    public var dismissBanner: () -> Void
    /// The empty states' Open Settings…, Reveal in Finder (the unreadable `symphony.yml`'s path) and Try Again.
    public var openSettings: () -> Void
    public var revealConfig: (String) -> Void
    public var tryAgain: () -> Void
    /// The restart under way's Restart Now and Cancel Restart.
    public var restartNow: () -> Void
    public var cancelRestart: () -> Void

    public init(
        select: @escaping (String) -> Void = { _ in }, selectSection: @escaping (RepoSection) -> Void = { _ in },
        addRepo: @escaping () -> Void = {}, edit: @escaping (String, EditRepo.Section) -> Void = { _, _ in },
        perform: @escaping (String, RepoRowAction.Kind) -> Void = { _, _ in },
        pause: @escaping (RepoPauseControl, ControlAction) async -> Bool = { _, _ in false },
        fix: @escaping (RepoHealth.Fix) -> Void = { _ in }, dismissBanner: @escaping () -> Void = {},
        openSettings: @escaping () -> Void = {}, revealConfig: @escaping (String) -> Void = { _ in },
        tryAgain: @escaping () -> Void = {}, restartNow: @escaping () -> Void = {}, cancelRestart: @escaping () -> Void = {}
    ) {
        self.select = select
        self.selectSection = selectSection
        self.addRepo = addRepo
        self.edit = edit
        self.perform = perform
        self.pause = pause
        self.fix = fix
        self.dismissBanner = dismissBanner
        self.openSettings = openSettings
        self.revealConfig = revealConfig
        self.tryAgain = tryAgain
        self.restartNow = restartNow
        self.cancelRestart = cancelRestart
    }

    /// Actions that do nothing, for a still picture.
    public static var none: ReposPageActions { ReposPageActions() }
}

/// What the page draws beyond the repos: the banner of the last change, the restart under way, and the runs a Stop is
/// out for or failed on.
public struct ReposPageState: Equatable {
    public var banner: ReposBanner?
    public var restart: ReposRestartChip?
    public var stopping: Set<String>
    /// Why Stop failed, by issue identifier.
    public var stopFailures: [String: String]

    public init(
        banner: ReposBanner? = nil, restart: ReposRestartChip? = nil, stopping: Set<String> = [], stopFailures: [String: String] = [:]
    ) {
        self.banner = banner
        self.restart = restart
        self.stopping = stopping
        self.stopFailures = stopFailures
    }
}

/// The page: the list and the picked repo's page, each scrolling on its own.
public struct ReposPageView: View {
    let page: ReposPage
    let selection: String?
    let section: RepoSection
    let state: ReposPageState
    let actions: ReposPageActions
    /// Snapshots draw both columns unscrolled, at their whole height: a picture renderer draws a scroll view empty.
    let scrolls: Bool
    /// What the Infrastructure section draws, for the repo shown; nil draws nothing there.
    let infrastructure: RepoInfrastructureContent?
    let infrastructureActions: RepoInfrastructureActions

    public init(
        page: ReposPage, selection: String?, section: RepoSection = .first, state: ReposPageState = ReposPageState(),
        actions: ReposPageActions, scrolls: Bool = true, infrastructure: RepoInfrastructureContent? = nil,
        infrastructureActions: RepoInfrastructureActions = .none
    ) {
        self.page = page
        self.selection = selection
        self.section = section
        self.state = state
        self.actions = actions
        self.scrolls = scrolls
        self.infrastructure = infrastructure
        self.infrastructureActions = infrastructureActions
    }

    public var body: some View {
        // Infrastructure takes the page's whole width: its tables and its page for an environment need it.
        if section == .infrastructure, page.empty == nil, let repo = page.selected(selection), let infrastructure {
            VStack(alignment: .leading, spacing: DesignTokens.ReposPage.headGap) {
                if let banner = state.banner { ReposBannerView(banner: banner, dismiss: actions.dismissBanner) }
                RepoInfrastructureView(content: infrastructure.on(repo.key), actions: infrastructureActions, scrolls: scrolls)
            }
            .padding(.top, DesignTokens.ReposPage.top)
            .frame(maxWidth: .infinity, maxHeight: scrolls ? .infinity : nil, alignment: .top)
        } else {
            listAndRepo
        }
    }

    private var listAndRepo: some View {
        let tokens = DesignTokens.ReposPage.self
        return HStack(alignment: .top, spacing: tokens.columnGap) {
            column { list }
                .frame(width: tokens.listWidth)
            VStack(alignment: .leading, spacing: 0) {
                if let banner = state.banner {
                    ReposBannerView(banner: banner, dismiss: actions.dismissBanner)
                        .padding(.bottom, tokens.headGap)
                }
                if let empty = page.empty {
                    ReposEmptyView(state: empty, actions: actions)
                } else if let repo = page.selected(selection) {
                    RepoHeadView(repo: repo, situation: ReposPage.situation(repo, queued: page.queued(repo.key)), actions: actions)
                        .padding(.bottom, tokens.titleBottom)
                    HStack(alignment: .top, spacing: tokens.sectionGap) {
                        SectionList(Self.sectionEntries, current: section, select: actions.selectSection)
                        column {
                            RepoSectionView(repo: repo, groups: page.groups(repo, section: section), state: state, actions: actions)
                                .frame(maxWidth: tokens.contentMaxWidth, alignment: .leading)
                        }
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: scrolls ? .infinity : nil, alignment: .topLeading)
        }
        .padding(.top, tokens.top)
        .frame(maxWidth: .infinity, maxHeight: scrolls ? .infinity : nil, alignment: .topLeading)
    }

    /// The section menu's rows: each section with its glyph.
    static var sectionEntries: [SidebarEntry<RepoSection>] {
        RepoSection.allCases.map { SidebarEntry(id: $0, title: $0.title, symbol: $0.symbol) }
    }

    @ViewBuilder
    private func column<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        let padded = content().padding(.bottom, DesignTokens.ReposPage.bottom)
        if scrolls {
            ScrollView { padded.frame(maxWidth: .infinity, alignment: .topLeading) }
                .scrollClipDisabled()
                .clipShape(ColumnClip())
        } else {
            padded
        }
    }

    private var list: some View {
        let tokens = DesignTokens.ReposPage.self
        let picked = page.selected(selection)?.key
        return VStack(alignment: .leading, spacing: tokens.addTop) {
            VStack(alignment: .leading, spacing: tokens.cardGap) {
                ForEach(page.cards) { card in
                    ListCard(
                        ListCardContent(title: card.title, fact: card.fact, status: card.status, statusLine: card.statusLine, live: card.live),
                        selected: card.id == picked,
                        action: { actions.select(card.id) }
                    )
                    .qaName(QAElementNames.repoCard(card.id), selected: card.id == picked)
                }
            }
            .onMoveCommand { direction in
                let step = direction == .up ? -1 : direction == .down ? 1 : 0
                guard step != 0, let key = page.key(after: selection, step: step) else { return }
                actions.select(key)
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(SymphonyView.repos.title)
            Button(ReposPage.addRepoTitle, action: actions.addRepo)
                .directorButton(.secondary, size: tokens.rowControl, glyph: "plus")
                .keyboardShortcut("n", modifiers: .command)
                .fixedSize()
            if let restart = state.restart {
                ReposRestartView(chip: restart, actions: actions)
            }
        }
    }
}

/// A column's clip: the scrolled content never draws above the column's top, so it scrolls under the repo's head
/// (QA saw the Infrastructure tiles over Resume), while the cards' shadows and selection rings still draw past its
/// sides and its bottom. The top keeps the focus ring's width, inside the gap under the head.
struct ColumnClip: Shape {
    /// How far the clip reaches past the column's sides and bottom: a raised card's shadow.
    static let overhang = DesignTokens.Page.inset
    /// How far it reaches above the column's top: the focus ring and its offset, under the gap below the head.
    static let topOverhang = DesignTokens.FocusRing.width + DesignTokens.FocusRing.offset

    func path(in rect: CGRect) -> Path {
        Path(
            CGRect(
                x: rect.minX - Self.overhang, y: rect.minY - Self.topOverhang,
                width: rect.width + 2 * Self.overhang, height: rect.height + Self.topOverhang + Self.overhang
            )
        )
    }
}

/// The picked repo's head: its name and Default, Pause or Resume (with the reason field while it dispatches), and its
/// Situation line under them.
struct RepoHeadView: View {
    let repo: RepoDetail
    let situation: RepoSituation
    let actions: ReposPageActions

    var body: some View {
        let tokens = DesignTokens.ReposPage.self
        VStack(alignment: .leading, spacing: tokens.headGap) {
            HStack(alignment: .center, spacing: DesignTokens.Space.s3) {
                Text(repo.key)
                    .textStyle(.title)
                    .foregroundStyle(DesignTokens.TextColor.primary.color)
                    .lineLimit(1)
                    .textSelection(.enabled)
                    .accessibilityAddTraits(.isHeader)
                    .qaPart("name")
                if repo.isDefault {
                    Badge(status: .idle, word: ReposList.defaultBadge, glyph: false)
                        .help(ReposList.defaultHelp)
                }
                Spacer(minLength: DesignTokens.Space.s2)
                if let pause = repo.pause {
                    // One identity per repository: the typed reason and the in-flight state stay with the repository they
                    // were meant for, and reset when the selection changes.
                    RepoPauseView(control: pause, send: { await actions.pause(pause, $0) }, showsLine: false)
                        .id(pause.key)
                        .qaPart("move")
                }
            }
            .frame(minHeight: tokens.control.height)
            RepoSituationLine(situation: situation)
                .qaPart("situation")
        }
        .qaSection(QAElementNames.repoHead)
    }
}

/// The catalog's Situation line as a repo's head draws it: the status glyph and the word in the status's colour, then
/// the cause. VoiceOver reads it as one sentence.
struct RepoSituationLine: View {
    let situation: RepoSituation

    var body: some View {
        let glyph = DesignTokens.ProvidersPage.glyph
        HStack(alignment: .firstTextBaseline, spacing: DesignTokens.ProvidersPage.situationGap) {
            Image(systemName: situation.status.symbol)
                .resizable()
                .scaledToFit()
                .frame(width: glyph, height: glyph)
                .foregroundStyle(situation.status.tint)
                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + glyph / 4 }
            Text(situation.word)
                .fontWeight(.semibold)
                .foregroundStyle(situation.status.text)
                .fixedSize()
            if let cause = situation.cause {
                Text(cause)
                    .foregroundStyle(DesignTokens.TextColor.secondary.color)
                    .frame(maxWidth: DesignTokens.Measure.reading, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
        .textStyle(.body)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(situation.spoken)
    }
}

/// The chosen section: the Needs attention box while the repo has a problem, then its groups.
struct RepoSectionView: View {
    let repo: RepoDetail
    let groups: [RepoGroup]
    let state: ReposPageState
    let actions: ReposPageActions

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.SettingsRow.groupsGap) {
            if repo.health.showsBox {
                NeedsAttentionBox(health: repo.health, stopping: state.stopping, stopFailures: state.stopFailures, fix: actions.fix)
            }
            ForEach(groups) { group in
                RepoGroupView(repo: repo, group: group, state: state, actions: actions)
            }
        }
    }
}

/// A group: its title in small capitals with its Edit… at the end, then its rows on one card, then its footer.
struct RepoGroupView: View {
    let repo: RepoDetail
    let group: RepoGroup
    let state: ReposPageState
    let actions: ReposPageActions

    var body: some View {
        let tokens = DesignTokens.SettingsRow.self
        VStack(alignment: .leading, spacing: tokens.groupGap) {
            HStack(alignment: .center, spacing: DesignTokens.Space.s2) {
                Text(group.title.uppercased())
                    .tracking(CGFloat(tokens.titleTracking * DesignTokens.TypeStyle.caption.size))
                    .textStyle(.caption)
                    .foregroundStyle(DesignTokens.TextColor.secondary.color)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                if let edit = group.edit {
                    Button(EditRepo.buttonTitle) { actions.edit(repo.key, edit) }
                        .directorButton(.secondary, size: DesignTokens.ReposPage.rowControl, disabledReason: repo.actions.editProblem)
                        .help(repo.actions.editProblem ?? edit.help)
                        .accessibilityLabel("Edit \(edit.rawValue)…")
                        .fixedSize()
                }
            }
            .padding(.horizontal, tokens.horizontalPadding)
            SettingsGroup(footer: group.footer) {
                ForEach(group.rows) { row in
                    RepoRowView(row: row, state: state) { actions.perform(repo.key, $0) }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(group.title)
        .qaName(QAElementNames.settingsGroup(group.title))
    }
}

/// A row: its label over its line, then its value and its buttons. A Stop that failed says why on the row's line.
struct RepoRowView: View {
    let row: RepoRow
    let state: ReposPageState
    let perform: (RepoRowAction.Kind) -> Void

    /// Why the Stop of this row's run failed.
    private var stopFailure: String? {
        for action in row.actions {
            if case let .stop(identifier) = action.kind, let failure = state.stopFailures[identifier] { return failure }
        }
        return nil
    }

    var body: some View {
        let problem = row.tone == .problem
        SettingsRow(
            row.label, help: problem ? nil : row.detail, error: stopFailure ?? (problem ? row.detail : nil),
            disabledReason: row.disabledReason, labelMinWidth: Self.labelMinWidth
        ) {
            HStack(spacing: DesignTokens.Space.s2) {
                if let value = row.value {
                    Text(value)
                        .textStyle(row.mono ? .mono : .body)
                        .foregroundStyle(problem ? DesignTokens.Status.problem.text : DesignTokens.TextColor.secondary.color)
                        // A sentence ("Running for 12m · last activity 3m ago") wraps onto as many lines as it needs and
                        // never ends in an ellipsis; a path keeps one line, cut in its middle.
                        .lineLimit(row.mono ? 1 : nil)
                        .truncationMode(.middle)
                        .multilineTextAlignment(.trailing)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .help(value)
                        .qaPart("value")
                        .frame(maxWidth: Self.valueMaxWidth, alignment: .trailing)
                }
                ForEach(row.actions, id: \.title) { action in
                    button(action)
                }
            }
        }
    }

    /// The width the label keeps: the value and its buttons take theirs first, and the label wraps in what is left.
    static let labelMinWidth: Double = 160
    /// A value wider than this wraps (a sentence) or is cut in its middle (a path): the label keeps its room.
    static let valueMaxWidth: Double = 340

    @ViewBuilder
    private func button(_ action: RepoRowAction) -> some View {
        let stopping = if case let .stop(identifier) = action.kind { state.stopping.contains(identifier) } else { false }
        HStack(spacing: DesignTokens.Space.s1) {
            if stopping { ProgressView().controlSize(.small) }
            Button(action.title) { perform(action.kind) }
                .directorButton(
                    action.destructive ? .destructive : .secondary, size: DesignTokens.ReposPage.rowControl,
                    // A row whose every button is off says why on its line, and is off as a whole: its buttons
                    // draw no reason of their own.
                    disabledReason: stopping ? ReposPage.stoppingReason : (row.disabledReason == nil ? action.disabledReason : nil)
                )
                .help(action.disabledReason ?? action.help ?? action.title)
                .fixedSize()
        }
    }
}

/// The restart under way, under Add Repo…: what it does now, the runs it waits on, and Restart Now and Cancel Restart
/// while it can take them.
struct ReposRestartView: View {
    let chip: ReposRestartChip
    let actions: ReposPageActions

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.s2) {
            HStack(spacing: DesignTokens.Space.s2) {
                StatusDot(.you)
                Text(chip.title)
                    .textStyle(.rowTitle)
                    .foregroundStyle(DesignTokens.TextColor.primary.color)
            }
            if let line = chip.line {
                Text(line)
                    .textStyle(.secondary)
                    .foregroundStyle(DesignTokens.TextColor.secondary.color)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(chip.runs, id: \.self) { run in
                Text(run).textStyle(.secondary).textSelection(.enabled)
            }
            if chip.showsRestartNow || chip.showsCancel {
                HStack(spacing: DesignTokens.Space.s2) {
                    if chip.showsCancel {
                        Button(chip.cancelTitle, action: actions.cancelRestart)
                            .directorButton(.secondary, size: DesignTokens.ReposPage.rowControl)
                    }
                    if chip.showsRestartNow {
                        Button(chip.restartNowTitle, action: actions.restartNow)
                            .directorButton(
                                .primary, size: DesignTokens.ReposPage.rowControl,
                                disabledReason: chip.restartNowEnabled ? nil : ReposRestartChip.restartNowHelp
                            )
                    }
                }
            }
        }
        .padding(DesignTokens.Space.s3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DesignTokens.Surface.content.color, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.row, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(chip.title)
    }
}

/// What the last change did, over the repo's head, with a close button. The text wraps to at most `maxLines` lines.
public struct ReposBannerView: View {
    let banner: ReposBanner
    let dismiss: () -> Void
    public static let maxLines = 4

    public init(banner: ReposBanner, dismiss: @escaping () -> Void) {
        self.banner = banner
        self.dismiss = dismiss
    }

    public var body: some View {
        let isError = banner.style == .error
        let tint = isError ? DesignTokens.Status.problem : DesignTokens.Status.done
        HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Space.s2) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(tint.tint)
                .accessibilityLabel(isError ? "Error" : "Done")
            Text(banner.text)
                .textStyle(.body)
                .lineLimit(Self.maxLines)
                .truncationMode(.tail)
                .textSelection(.enabled)
                .help(banner.text)
                .frame(maxWidth: .infinity, alignment: .leading)
            IconButton("xmark", help: ReposBanner.dismissTitle, size: .small, action: dismiss)
        }
        .padding(.horizontal, DesignTokens.Space.s3)
        .padding(.vertical, DesignTokens.Space.s2)
        .background(tint.badgeFill, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.row, style: .continuous))
    }
}

/// The Needs attention box: one row per problem, errors first, each with its fixes; then the information lines.
public struct NeedsAttentionBox: View {
    let health: RepoHealth
    let stopping: Set<String>
    let stopFailures: [String: String]
    let fix: (RepoHealth.Fix) -> Void

    public init(health: RepoHealth, stopping: Set<String> = [], stopFailures: [String: String] = [:], fix: @escaping (RepoHealth.Fix) -> Void) {
        self.health = health
        self.stopping = stopping
        self.stopFailures = stopFailures
        self.fix = fix
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.s3) {
            Text(RepoHealth.boxTitle)
                .textStyle(.heading)
            ForEach(health.problems) { problem in
                row(problem)
            }
        }
        .padding(DesignTokens.Space.s3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: DesignTokens.Radius.row).fill(tint.opacity(0.12)))
        .overlay(RoundedRectangle(cornerRadius: DesignTokens.Radius.row).strokeBorder(tint.opacity(0.5)))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(RepoHealth.boxTitle)
    }

    private var tint: Color {
        health.status == .notWorking ? DesignTokens.Status.problem.tint : DesignTokens.Status.you.tint
    }

    private func row(_ problem: RepoHealth.Problem) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Space.s2) {
            Image(systemName: icon(problem.severity))
                .foregroundStyle(color(problem.severity))
                .accessibilityLabel(spoken(problem.severity))
            VStack(alignment: .leading, spacing: DesignTokens.Space.s1) {
                Text(problem.title)
                    .fontWeight(problem.severity == .info ? .regular : .semibold)
                    .foregroundStyle(problem.severity == .info ? DesignTokens.TextColor.secondary.color : DesignTokens.TextColor.primary.color)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail = problem.detail {
                    Text(detail)
                        .textStyle(.mono)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let note = problem.note {
                    Text(note)
                        .textStyle(.caption)
                        .foregroundStyle(DesignTokens.TextColor.secondary.color)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !problem.fixes.isEmpty {
                    HStack(spacing: DesignTokens.Space.s2) {
                        ForEach(problem.fixes, id: \.title) { fix in
                            Button(fix.title) { self.fix(fix) }
                                .directorButton(.secondary, size: .small, disabledReason: stopping(fix) ? ReposPage.stoppingReason : nil)
                                .fixedSize()
                        }
                        if problem.fixes.contains(where: stopping) {
                            ProgressView().controlSize(.small)
                        }
                    }
                }
                if let failure = stopFailure(problem) {
                    Text(failure)
                        .foregroundStyle(DesignTokens.Status.problem.text)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func stopping(_ fix: RepoHealth.Fix) -> Bool {
        guard case let .stopRun(identifier) = fix else { return false }
        return stopping.contains(identifier)
    }

    private func stopFailure(_ problem: RepoHealth.Problem) -> String? {
        for case let .stopRun(identifier) in problem.fixes {
            if let failure = stopFailures[identifier] { return failure }
        }
        return nil
    }

    private func icon(_ severity: RepoHealth.Severity) -> String {
        switch severity {
        case .error: "xmark.octagon.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .info: "info.circle"
        }
    }

    private func color(_ severity: RepoHealth.Severity) -> Color {
        switch severity {
        case .error: DesignTokens.Status.problem.tint
        case .warning: DesignTokens.Status.you.tint
        case .info: DesignTokens.TextColor.secondary.color
        }
    }

    private func spoken(_ severity: RepoHealth.Severity) -> String {
        switch severity {
        case .error: "Error"
        case .warning: "Warning"
        case .info: "Information"
        }
    }
}

/// No repos, no `symphony.yml` set, or one that can't be read, each with its way out.
public struct ReposEmptyView: View {
    let state: ReposEmptyState
    let actions: ReposPageActions

    public init(state: ReposEmptyState, actions: ReposPageActions) {
        self.state = state
        self.actions = actions
    }

    public var body: some View {
        VStack(spacing: DesignTokens.Space.s3) {
            Image(systemName: icon)
                .textStyle(.figure)
                .foregroundStyle(DesignTokens.TextColor.secondary.color)
                .accessibilityHidden(true)
            Text(state.title)
                .textStyle(.sentence)
                .multilineTextAlignment(.center)
            Text(state.message)
                .foregroundStyle(DesignTokens.TextColor.secondary.color)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            switch state {
            case .noRepos:
                Button(AddRepo.buttonTitle, action: actions.addRepo)
                    .directorButton(.primary)
            case .noConfig:
                Button(ReposList.openSettingsTitle, action: actions.openSettings)
                    .directorButton(.primary)
            case let .unreadable(path, message):
                Text(message)
                    .textStyle(.mono)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(DesignTokens.Space.s2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(DesignTokens.Surface.content.color, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.row))
                HStack(spacing: DesignTokens.Space.s2) {
                    Button(ReposList.revealTitle) { actions.revealConfig(path) }
                        .directorButton(.secondary)
                    Button(ReposList.tryAgainTitle, action: actions.tryAgain)
                        .directorButton(.primary)
                }
            }
        }
        .padding(DesignTokens.Space.s10)
        .frame(maxWidth: 480)
        .frame(maxWidth: .infinity)
    }

    private var icon: String {
        switch state {
        case .noRepos: SymphonyView.repos.symbol
        case .noConfig: "gearshape"
        case .unreadable: "exclamationmark.triangle"
        }
    }
}

/// One repository's dispatch: whether Symphony dispatches its tickets, or why and since when it is paused, with a
/// reason field and Pause, or Resume. The Repos page's head draws the controls alone (`showsLine: false`), its Situation
/// line saying the rest; Setup's Repositories card draws the line too. `send` sends the control and returns once
/// Symphony answered; the button waits on it, and the next poll shows the new state.
public struct RepoPauseView: View {
    let control: RepoPauseControl
    let send: (ControlAction) async -> Bool
    let showsLine: Bool
    @State private var reason = ""
    @State private var working = false
    @Environment(\.offscreenSnapshot) private var offscreenSnapshot

    /// The reason field's size. Offscreen, a stand-in of this size takes the field's place, so `ViewThatFits` picks
    /// the same layout as in the window.
    public static let reasonFieldWidth: CGFloat = 240
    public static let reasonFieldHeight = CGFloat(DesignTokens.Control.small.height)

    public init(control: RepoPauseControl, send: @escaping (ControlAction) async -> Bool, showsLine: Bool = true) {
        self.control = control
        self.send = send
        self.showsLine = showsLine
    }

    public var body: some View {
        if showsLine {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: DesignTokens.Space.s3) {
                    line
                    Spacer(minLength: DesignTokens.Space.s2)
                    controls
                }
                VStack(alignment: .leading, spacing: DesignTokens.Space.s2) {
                    line
                    HStack(spacing: DesignTokens.Space.s2) {
                        Spacer(minLength: 0)
                        controls
                    }
                }
            }
        } else {
            controls
        }
    }

    private var line: some View {
        HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Space.s2) {
            Image(systemName: control.isPaused ? "pause.circle.fill" : "play.circle")
                .foregroundStyle(control.isPaused ? DesignTokens.Status.you.tint : DesignTokens.Status.idle.tint)
                .accessibilityHidden(true)
            Text(control.line)
                .foregroundStyle(control.isPaused ? DesignTokens.TextColor.primary.color : DesignTokens.TextColor.secondary.color)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(control.accessibilityLabel)
    }

    private var fieldRadius: Double { DesignTokens.Control.small.radius }

    private var controls: some View {
        HStack(spacing: DesignTokens.Space.s2) {
            if !control.isPaused && offscreenSnapshot {
                // `ImageRenderer` can't draw the AppKit text field: it drew a placeholder sized by AppKit's own
                // measurement, which differed from one process to the next (TP-1691). Its prompt stands in.
                Text(RepoPauseControl.reasonPrompt)
                    .font(DesignTokens.TypeStyle.body.font)
                    .foregroundStyle(DesignTokens.TextColor.tertiary.color)
                    .lineLimit(1)
                    .padding(.horizontal, DesignTokens.Space.s2)
                    .frame(width: Self.reasonFieldWidth, height: Self.reasonFieldHeight, alignment: .leading)
                    .background(DesignTokens.Surface.content.color, in: RoundedRectangle(cornerRadius: fieldRadius))
                    .overlay(RoundedRectangle(cornerRadius: fieldRadius).strokeBorder(DesignTokens.Surface.separator.color))
                    .accessibilityHidden(true)
            } else if !control.isPaused {
                // No label: the prompt says what the field is for.
                TextField(RepoPauseControl.reasonPrompt, text: $reason, prompt: Text(RepoPauseControl.reasonPrompt))
                    .labelsHidden()
                    .qaCursor(.iBeam)
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.leading)
                    .frame(width: Self.reasonFieldWidth)
                    .disabled(working)
                    .help(RepoPauseControl.reasonHelp)
                    .accessibilityLabel("Reason to pause \(control.key)")
                    .onSubmit(perform)
            }
            if working {
                ProgressView().controlSize(.small)
            }
            if showsLine {
                // Setup's Repositories card keeps the button it had.
                Button(control.buttonTitle, action: perform)
                    .disabled(working)
                    .help(control.buttonHelp)
                    .accessibilityLabel(control.buttonAccessibilityLabel)
            } else {
                Button(control.buttonTitle, action: perform)
                    .directorButton(
                        control.isPaused ? .primary : .secondary, size: DesignTokens.ReposPage.control,
                        glyph: control.isPaused ? "play.fill" : "pause.fill",
                        disabledReason: working ? RepoPauseControl.sendingReason : nil
                    )
                    .help(control.buttonHelp)
                    .accessibilityLabel(control.buttonAccessibilityLabel)
            }
        }
        .fixedSize()
    }

    private func perform() {
        guard !working else { return }
        let action = control.action(reason: reason)
        working = true
        Task {
            if await send(action) { reason = "" }
            working = false
        }
    }
}
