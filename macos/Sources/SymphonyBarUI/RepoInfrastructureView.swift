import SwiftUI
import SymphonyBarCore

// The Repos page's Infrastructure section: the repository's environments, each on a card (`EnvironmentCards`), and the
// page of the one that is open (`EnvironmentPage`). Add an Environment… and Edit… open the page that makes or edits one
// (`EnvironmentFormView`); the deploy, the removal and another value for a variable are sheets (`InfrastructureSheets`,
// `EnvironmentVariablesView`). `RepoInfrastructure` (SymphonyBarCore) says what each row holds.

/// What the section asks of whoever holds it.
public struct RepoInfrastructureActions {
    /// Another section of the repository.
    public var selectSection: (RepoSection) -> Void = { _ in }
    /// A card: the environment's page.
    public var openEnvironment: (_ environmentID: String) -> Void = { _ in }
    public var showTab: (EnvironmentTab) -> Void = { _ in }
    public var openNewForm: () -> Void = {}
    public var openEditForm: (_ environmentID: String) -> Void = { _ in }
    public var closeForm: () -> Void = {}
    public var changeForm: ((inout EnvironmentForm) -> Void) -> Void = { _ in }
    /// Asks Symphony again what it did not answer.
    public var askAgain: () -> Void = {}
    public var saveForm: () -> Void = {}
    /// Deploy…, Roll Back… and Deploy Latest…: the sheet on a version.
    public var openDeploy: (_ environmentID: String, _ commit: String) -> Void = { _, _ in }
    public var chooseVersion: (_ commit: String) -> Void = { _ in }
    public var chooseUndo: (Bool) -> Void = { _ in }
    public var confirmDeploy: () -> Void = {}
    public var checkDeployAgain: () -> Void = {}
    public var dismissDeploy: () -> Void = {}
    public var retryDeploy: (_ environmentID: String) -> Void = { _ in }
    public var endUndo: (_ environmentID: String) -> Void = { _ in }
    /// Try Again on a version whose build failed.
    public var rerunVersion: (_ commit: String) -> Void = { _ in }
    public var openRemoval: (_ environmentID: String) -> Void = { _ in }
    public var typeRemovalName: (String) -> Void = { _ in }
    public var confirmRemoval: () -> Void = {}
    public var dismissRemoval: () -> Void = {}
    /// The field of a variable nobody has set, Generate beside it, and Save.
    public var writeVariable: (_ name: String, _ value: String) -> Void = { _, _ in }
    public var generateVariable: (_ name: String) -> Void = { _ in }
    public var saveVariable: (_ name: String) -> Void = { _ in }
    /// Replace…: the sheet that gives a variable another value.
    public var openVariableSheet: (_ name: String) -> Void = { _ in }
    public var writeReplacement: (_ value: String) -> Void = { _ in }
    public var generateReplacement: () -> Void = {}
    public var saveReplacement: () -> Void = {}
    public var dismissVariableSheet: () -> Void = {}
    /// Move…: the move's sheet, on the first host it can go to.
    public var openMove: (_ environmentID: String) -> Void = { _ in }
    public var chooseMoveTarget: (_ hostID: String) -> Void = { _ in }
    public var readMove: () -> Void = {}
    public var confirmMove: () -> Void = {}
    public var dismissMove: () -> Void = {}
    public var stopMove: (_ moveID: String) -> Void = { _ in }
    /// Remove… on the old copy of an environment's data: asks first.
    public var askRemoveOldCopy: (_ environmentID: String) -> Void = { _ in }
    public var confirmRemoveOldCopy: () -> Void = {}
    public var dismissRemoveOldCopy: () -> Void = {}
    /// Settings › Infrastructure, where hosts and accounts are added.
    public var openSettings: () -> Void = {}
    /// An environment's address, in the browser.
    public var openURL: (URL) -> Void = { _ in }

    public init() {}

    /// Actions that do nothing, for a still picture.
    public static var none: RepoInfrastructureActions { RepoInfrastructureActions() }
}

/// What the section draws for one repository.
public struct RepoInfrastructureContent: Equatable {
    public var repository: String
    public var section: RepoInfrastructure?
    public var readError: InfrastructureReadError?
    /// The environment that is open; the cards when nil.
    public var openedID: String?
    public var tab = EnvironmentTab.releases
    public var variableDrafts: [String: EnvironmentVariableDraft] = [:]
    public var variableSheet: EnvironmentVariableSheet?
    public var detail: EnvironmentDetail?
    public var detailError: InfrastructureReadError?
    public var form: EnvironmentForm?
    public var deploySheet: InfrastructureDeploySheet?
    public var removalSheet: EnvironmentRemovalSheet?
    public var retrying: String?
    public var retryProblems: [String: [InfrastructureProblem]]
    public var moveSheet: InfrastructureMoveSheet?
    public var oldCopySheet: InfrastructureOldCopySheet?
    /// Why a move could not be stopped.
    public var stopRefusal: String?
    /// The version whose build is being asked for again, and why each could not be, by commit.
    public var rerunning: String?
    public var rerunProblems: [String: String] = [:]

    public init(
        repository: String, section: RepoInfrastructure?, readError: InfrastructureReadError? = nil, openedID: String? = nil,
        detail: EnvironmentDetail? = nil, detailError: InfrastructureReadError? = nil, form: EnvironmentForm? = nil,
        deploySheet: InfrastructureDeploySheet? = nil, removalSheet: EnvironmentRemovalSheet? = nil, retrying: String? = nil,
        retryProblems: [String: [InfrastructureProblem]] = [:]
    ) {
        self.repository = repository
        self.section = section
        self.readError = readError
        self.openedID = openedID
        self.detail = detail
        self.detailError = detailError
        self.form = form
        self.deploySheet = deploySheet
        self.removalSheet = removalSheet
        self.retrying = retrying
        self.retryProblems = retryProblems
    }

    /// The same content, with the sheets of a move and of the old copy it left, and why a move could not be stopped.
    public func moving(_ sheet: InfrastructureMoveSheet?, oldCopy: InfrastructureOldCopySheet? = nil, stopRefusal: String? = nil) -> RepoInfrastructureContent {
        var content = self
        (content.moveSheet, content.oldCopySheet, content.stopRefusal) = (sheet, oldCopy, stopRefusal)
        return content
    }

    /// The same content, with the version whose build is being asked for again, and why each could not be.
    public func rerunning(_ commit: String?, problems: [String: String]) -> RepoInfrastructureContent {
        var content = self
        (content.rerunning, content.rerunProblems) = (commit, problems)
        return content
    }

    /// The same content, on `tab` of the environment that is open, with the values being typed for its variables.
    public func on(
        _ tab: EnvironmentTab, drafts: [String: EnvironmentVariableDraft] = [:], variableSheet: EnvironmentVariableSheet? = nil
    ) -> RepoInfrastructureContent {
        var content = self
        (content.tab, content.variableDrafts, content.variableSheet) = (tab, drafts, variableSheet)
        return content
    }

    /// The same content, for the repository `key`.
    public func on(_ key: String) -> RepoInfrastructureContent {
        var content = self
        content.repository = key
        return content
    }

    var environment: InfrastructureEnvironment? {
        section?.environments(of: repository).first { $0.id == openedID }
    }
}

/// What a still picture shows as if the pointer were there, or a menu open.
public struct RepoInfrastructureStill: Equatable {
    public enum OpenMenu: Equatable {
        case environment(String), memoryLimit(String), storageLimit(String), domain(String), version
    }

    public var openMenu: OpenMenu?
    /// The service whose switch says why it is off; the sheet's undo switch when empty.
    public var reasonTip: String?
    public var hoveredService: String?
    public var hoveredHost: String?
    /// A button under the pointer, by its title.
    public var hoveredButton: String?
    /// An environment's card under the pointer, by its name.
    public var hoveredEnvironment: String?
    /// A chart under the pointer, by what it is of, and how far along it.
    public var hoveredChart: Chart?

    public struct Chart: Equatable {
        public let name: String
        public let x: Double

        public init(_ name: String, at x: Double) {
            self.name = name
            self.x = x
        }
    }

    public init(
        openMenu: OpenMenu? = nil, reasonTip: String? = nil, hoveredService: String? = nil, hoveredHost: String? = nil, hoveredButton: String? = nil,
        hoveredEnvironment: String? = nil, hoveredChart: Chart? = nil
    ) {
        self.openMenu = openMenu
        self.reasonTip = reasonTip
        self.hoveredService = hoveredService
        self.hoveredHost = hoveredHost
        self.hoveredButton = hoveredButton
        self.hoveredEnvironment = hoveredEnvironment
        self.hoveredChart = hoveredChart
    }
}

extension EnvironmentValues {
    @Entry public var repoInfrastructureStill = RepoInfrastructureStill()
}

// MARK: - The page

/// The section across the page: the repository's name over the section menu and the environments, the page of one, or
/// the page that makes or edits one.
public struct RepoInfrastructureView: View {
    let content: RepoInfrastructureContent
    let actions: RepoInfrastructureActions
    /// Snapshots draw it unscrolled, at its whole height: a picture renderer draws a scroll view empty.
    let scrolls: Bool

    public init(content: RepoInfrastructureContent, actions: RepoInfrastructureActions, scrolls: Bool = true) {
        self.content = content
        self.actions = actions
        self.scrolls = scrolls
    }

    public var body: some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        Group {
            if let form = content.form {
                EnvironmentFormView(form: form, actions: actions, scrolls: scrolls)
            } else if let section = content.section, let environment = content.environment {
                EnvironmentPage(section: section, environment: environment, content: content, actions: actions, scrolls: scrolls) { fix($0, of: environment.id) }
            } else {
                VStack(alignment: .leading, spacing: tokens.pageGap) {
                    InfrastructurePageHead(title: content.repository) {
                        InfrastructureButton(RepoInfrastructure.addTitle, glyph: "plus", action: actions.openNewForm)
                            .qaPart("add-environment")
                    }
                    HStack(alignment: .top, spacing: tokens.columnGap) {
                        SectionList(ReposPageView.sectionEntries, current: .infrastructure, select: actions.selectSection)
                            .padding(.top, -DesignTokens.SectionList.inset)
                            .frame(width: tokens.menuWidth, alignment: .topLeading)
                        InfrastructureColumn(scrolls: scrolls) { environments }
                    }
                }
            }
        }
        .frame(maxWidth: tokens.pageMaxWidth, maxHeight: scrolls ? .infinity : nil, alignment: .topLeading)
        .frame(maxWidth: .infinity)
        .floatingLayer()
        .qaSection(QAElementNames.repoInfrastructure)
        .sheet(item: Binding(get: { content.deploySheet }, set: { if $0 == nil { actions.dismissDeploy() } })) { sheet in
            InfrastructureDeploySheetView(sheet: sheet, section: content.section, actions: actions, fix: { fix($0, of: sheet.environmentID) })
                .floatingLayer()
                .pointerButtons()
        }
        .sheet(item: Binding(get: { content.variableSheet }, set: { if $0 == nil { actions.dismissVariableSheet() } })) { sheet in
            EnvironmentVariableSheetView(sheet: sheet, actions: actions)
                .pointerButtons()
        }
        .sheet(item: Binding(get: { content.removalSheet }, set: { if $0 == nil { actions.dismissRemoval() } })) { sheet in
            EnvironmentRemovalSheetView(sheet: sheet, actions: actions)
                .pointerButtons()
        }
        .sheet(item: Binding(get: { content.moveSheet }, set: { if $0 == nil { actions.dismissMove() } })) { sheet in
            InfrastructureMoveSheetView(
                sheet: sheet, choose: actions.chooseMoveTarget, confirm: actions.confirmMove, cancel: actions.dismissMove, checkAgain: actions.readMove
            )
            .pointerButtons()
        }
        .sheet(item: Binding(get: { content.oldCopySheet }, set: { if $0 == nil { actions.dismissRemoveOldCopy() } })) { sheet in
            InfrastructureOldCopySheetView(sheet: sheet, confirm: actions.confirmRemoveOldCopy, cancel: actions.dismissRemoveOldCopy)
                .pointerButtons()
        }
    }

    @ViewBuilder private var environments: some View {
        if let section = content.section {
            let cards = section.cards(content.repository)
            if cards.isEmpty {
                InfrastructureCard { InfrastructureQuietRow(text: RepoInfrastructure.noEnvironmentTitle) }
            } else {
                EnvironmentCards(cards: cards, actions: actions)
            }
        } else if let error = content.readError {
            InfrastructureCard { InfrastructureProblemRow(message: Self.sentence(error)) }
        }
    }

    /// Leaves for where a problem of a deploy is put right.
    private func fix(_ fix: InfrastructureProblem.Fix, of environmentID: String) {
        actions.dismissDeploy()
        switch fix {
        case .settings: actions.openSettings()
        case .environment: actions.openEditForm(environmentID)
        case .variables: actions.showTab(.variables)
        }
    }

    /// Why something can't be drawn.
    static func sentence(_ error: InfrastructureReadError) -> String {
        switch error {
        case .unsupported: EndpointPlaceholder.updateSymphony
        case .unreachable: "Symphony isn't answering."
        case let .failed(message): message
        }
    }
}

/// The page's title, with its buttons at the right.
struct InfrastructurePageHead<Buttons: View>: View {
    let title: String
    @ViewBuilder let buttons: Buttons

    var body: some View {
        HStack(spacing: DesignTokens.Space.s4) {
            Text(title)
                .textStyle(.title)
                .foregroundStyle(DesignTokens.TextColor.primary.color)
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            buttons
        }
        .frame(height: DesignTokens.RepoInfrastructure.headHeight)
    }
}

/// What is under the head, scrolling on its own.
struct InfrastructureColumn<Content: View>: View {
    let scrolls: Bool
    @ViewBuilder let content: Content

    var body: some View {
        let padded = content.padding(.bottom, DesignTokens.ReposPage.bottom).frame(maxWidth: .infinity, alignment: .topLeading)
        if scrolls {
            ScrollView { padded }
                .scrollClipDisabled()
                .clipShape(ColumnClip())
        } else {
            padded
        }
    }
}

/// A button of the section; a still picture draws the one named under the pointer.
struct InfrastructureButton: View {
    let title: String
    var kind: ButtonKind
    var size: DesignTokens.Control
    var glyph: String?
    var fillsWidth: Bool
    /// Why it is off, said beside it on the page.
    var offReason: String?
    let action: () -> Void
    @Environment(\.repoInfrastructureStill) private var still

    init(
        _ title: String, kind: ButtonKind = .secondary, size: DesignTokens.Control = .medium, glyph: String? = nil, fillsWidth: Bool = false,
        offReason: String? = nil, action: @escaping () -> Void
    ) {
        self.title = title
        self.kind = kind
        self.size = size
        self.glyph = glyph
        self.fillsWidth = fillsWidth
        self.offReason = offReason
        self.action = action
    }

    var body: some View {
        let label = Text(title).frame(maxWidth: fillsWidth ? .infinity : nil)
        if still.hoveredButton == title {
            ButtonFace(label: label, kind: kind, size: size, glyph: glyph, state: DesignTokens.Interaction(hovered: true), reduceMotion: true)
                .fixedSize(horizontal: !fillsWidth, vertical: true)
        } else {
            Button(action: action) { label }
                .directorButton(kind, size: size, glyph: glyph, disabledReason: offReason, drawsReason: false)
                .fixedSize(horizontal: !fillsWidth, vertical: true)
        }
    }
}

// MARK: - Blocks

/// A block's title over its card, with its button at the right.
struct InfrastructureBlock<Content: View, Trail: View>: View {
    let title: String
    @ViewBuilder let trail: Trail
    @ViewBuilder let content: Content

    var body: some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        VStack(alignment: .leading, spacing: tokens.titleGap) {
            HStack(spacing: DesignTokens.Space.s3) {
                Text(title)
                    .textStyle(.heading)
                    .foregroundStyle(DesignTokens.TextColor.primary.color)
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.leading, tokens.titleInset)
                Spacer(minLength: 0)
                // On the title's line, and no taller than it: the card stands as far under a title with a button.
                trail.padding(.trailing, DesignTokens.Space.s1).frame(height: 0)
            }
            .padding(.top, tokens.titleTop)
            .frame(height: tokens.titleHeight, alignment: .top)
            InfrastructureCard { content }
        }
    }
}

extension InfrastructureBlock where Trail == EmptyView {
    init(title: String, @ViewBuilder content: () -> Content) {
        self.init(title: title, trail: { EmptyView() }, content: content)
    }
}

/// A card that holds rows from edge to edge.
struct InfrastructureCard<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: DesignTokens.RepoInfrastructure.radius, style: .continuous)
        VStack(alignment: .leading, spacing: 0) { content }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(DesignTokens.Surface.content.color)
            .clipShape(shape)
            .edgeHighlight(shape)
            .elevation(.level1, in: shape)
    }
}

/// A word in a row of its own, quiet.
struct InfrastructureQuietRow: View {
    let text: String

    var body: some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        Text(text)
            .lineStyle(.body)
            .foregroundStyle(DesignTokens.TextColor.secondary.color)
            .padding(.horizontal, tokens.leadingPadding)
            .frame(maxWidth: .infinity, minHeight: tokens.rowHeight, alignment: .leading)
    }
}

/// Something that is not right, in a row: its mark, the sentence, and the button that puts it right.
struct InfrastructureProblemRow: View {
    let message: String
    var status: DesignTokens.Status = .problem
    var padding = DesignTokens.RepoInfrastructure.leadingPadding
    var button: (title: String, part: String, action: () -> Void)?

    var body: some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        HStack(alignment: .center, spacing: tokens.stepGap) {
            InfrastructureMark(.settled(false, status))
            Text(message)
                .textStyle(.body)
                .foregroundStyle(DesignTokens.TextColor.primary.color)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let button {
                InfrastructureButton(button.title, size: .small, action: button.action).qaPart(button.part)
            }
        }
        .padding(.horizontal, padding)
        .padding(.vertical, tokens.stepsPadding)
        .frame(minHeight: tokens.rowHeight)
        .accessibilityElement(children: .contain)
    }
}

/// What stands in the way of a deploy, each with where it is put right.
struct InfrastructureProblemRows: View {
    let problems: [InfrastructureProblem]
    var padding = DesignTokens.RepoInfrastructure.leadingPadding
    let fix: (InfrastructureProblem.Fix) -> Void

    var body: some View {
        ForEach(Array(problems.enumerated()), id: \.offset) { index, problem in
            if index > 0 { RowSeparator() }
            InfrastructureProblemRow(message: problem.message, padding: padding, button: problem.fix.map { place in
                (place.title, "fix-\(place.rawValue)", { fix(place) })
            })
        }
    }
}

/// A row's mark: a question or a step that is settled or not, the step now, or one to come.
struct InfrastructureMark: View {
    enum Kind: Equatable {
        case settled(Bool, DesignTokens.Status = .problem)
        case now, toCome
    }

    let kind: Kind

    init(_ kind: Kind) { self.kind = kind }

    var body: some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        Group {
            switch kind {
            case let .settled(settled, status):
                StatusMark(status: settled ? .done : status, size: tokens.stepGlyph)
            case .now:
                SpinnerMark()
            case .toCome:
                Circle().fill(DesignTokens.Surface.strong.color).frame(width: tokens.stepDot, height: tokens.stepDot)
            }
        }
        .frame(width: tokens.stepMarkWidth)
        .accessibilityHidden(true)
    }
}

/// A status' glyph, the check and the exclamation mark in white. A warning is the problem's triangle, in amber.
struct StatusMark: View {
    let status: DesignTokens.Status
    let size: Double

    var body: some View {
        let marked = [.done, .problem, .you].contains(status)
        Image(systemName: (status == .you ? .problem : status).symbol)
            .resizable()
            .scaledToFit()
            .symbolRenderingMode(marked ? .palette : .monochrome)
            .foregroundStyle(marked ? DesignTokens.ColorToken.textOnAccent.color : status.tint, status.tint)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// A step, or a question, on one line, with its time.
struct InfrastructureStepRow: View {
    let mark: InfrastructureMark.Kind
    let title: String
    var time: String?
    var padding = DesignTokens.RepoInfrastructure.leadingPadding

    var body: some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        HStack(spacing: tokens.stepGap) {
            InfrastructureMark(mark)
            Text(title)
                .lineStyle(.body)
                .fontWeight(mark == .now ? .semibold : nil)
                .foregroundStyle(color)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let time {
                Text(time)
                    .lineStyle(.secondary)
                    .foregroundStyle(DesignTokens.TextColor.secondary.color)
                    .monospacedDigit()
            }
        }
        .padding(.horizontal, padding)
        .frame(minHeight: tokens.stepHeight)
        .accessibilityElement(children: .combine)
        .accessibilityValue(spoken)
    }

    private var color: Color {
        switch mark {
        case .settled(false, _): DesignTokens.Status.problem.text
        case .toCome: DesignTokens.TextColor.tertiary.color
        default: DesignTokens.TextColor.primary.color
        }
    }

    private var spoken: String {
        switch mark {
        case .settled(true, _): "done"
        case .settled(false, _): "problem"
        case .now: "now"
        case .toCome: "to come"
        }
    }
}

/// What a command printed, its end first: what failed is said last. A long one scrolls.
struct CommandOutput: View {
    let output: String
    /// Where the line over it starts.
    var leading = DesignTokens.RepoInfrastructure.leadingPadding
    @Environment(\.offscreenSnapshot) private var offscreenSnapshot

    var body: some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        let text = Text(output)
            .font(DesignTokens.TypeStyle.monoFont(size: tokens.outputSize, weight: DesignTokens.TypeStyle.body.weight))
            .lineHeight(.exact(points: tokens.outputLineHeight))
            .foregroundStyle(DesignTokens.TextColor.secondary.color)
            .frame(maxWidth: .infinity, alignment: .leading)
        Group {
            if output.split(separator: "\n", omittingEmptySubsequences: false).count <= tokens.outputLines {
                text.fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            } else if offscreenSnapshot {
                text.lineLimit(tokens.outputLines).truncationMode(.head)
            } else {
                ScrollView { text.textSelection(.enabled) }
                    .defaultScrollAnchor(.bottom)
                    .frame(height: Double(tokens.outputLines) * tokens.outputLineHeight)
            }
        }
        .padding(.vertical, DesignTokens.Space.s3)
        .padding(.leading, leading)
        .padding(.trailing, tokens.leadingPadding)
        .qaPart("output")
    }
}

// MARK: - What something used

/// A day of a service, a host or a VM in a line, with its value now; empty while its host has told nothing.
struct UsageCell: View {
    let usage: RepoInfrastructure.ServiceRow.Usage?

    var body: some View {
        if let usage {
            HStack(spacing: DesignTokens.Space.s2) {
                UsageLine(line: usage.line).help(usage.peakHelp).accessibilityLabel(usage.peakHelp)
                CellText(usage.nowText ?? "")
            }
        } else {
            Color.clear.frame(width: 0, height: 0)
        }
    }
}

struct UsageLine: View {
    let line: [(x: Double, y: Double)]

    var body: some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        UsageDrawing(line: line, stroke: tokens.lineStroke)
            .frame(width: tokens.lineWidth, height: tokens.lineHeight)
            .contentShape(Rectangle())
    }
}
