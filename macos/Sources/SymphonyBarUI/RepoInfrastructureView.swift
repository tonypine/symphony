import SwiftUI
import SymphonyBarCore

// The Repos page's Infrastructure section: the repository's environments in a table, and under it, of the one picked,
// what needs attention, a deploy or a removal under way, its versions, and what its services use. Add an Environment…
// and Edit… open the page that makes or edits one (`EnvironmentFormView`); the deploy and the removal are sheets
// (`InfrastructureSheets`). `RepoInfrastructure` (SymphonyBarCore) says what each row holds.

/// What the section asks of whoever holds it.
public struct RepoInfrastructureActions {
    /// Another section of the repository.
    public var selectSection: (RepoSection) -> Void = { _ in }
    public var pick: (_ environmentID: String) -> Void = { _ in }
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
    public var openRemoval: (_ environmentID: String) -> Void = { _ in }
    public var typeRemovalName: (String) -> Void = { _ in }
    public var confirmRemoval: () -> Void = {}
    public var dismissRemoval: () -> Void = {}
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
    /// The environment picked; the first when nil.
    public var pickedID: String?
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

    public init(
        repository: String, section: RepoInfrastructure?, readError: InfrastructureReadError? = nil, pickedID: String? = nil,
        detail: EnvironmentDetail? = nil, detailError: InfrastructureReadError? = nil, form: EnvironmentForm? = nil,
        deploySheet: InfrastructureDeploySheet? = nil, removalSheet: EnvironmentRemovalSheet? = nil, retrying: String? = nil,
        retryProblems: [String: [InfrastructureProblem]] = [:]
    ) {
        self.repository = repository
        self.section = section
        self.readError = readError
        self.pickedID = pickedID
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

    /// The same content, for the repository `key`.
    public func on(_ key: String) -> RepoInfrastructureContent {
        var content = self
        content.repository = key
        return content
    }

    var environment: InfrastructureEnvironment? {
        let own = section?.environments(of: repository) ?? []
        return own.first { $0.id == pickedID } ?? own.first
    }
}

/// What a still picture shows as if the pointer were there, or a menu open.
public struct RepoInfrastructureStill: Equatable {
    public enum OpenMenu: Equatable {
        case environment(String), memoryLimit(String), domain(String), version
    }

    public var openMenu: OpenMenu?
    /// The service whose switch says why it is off; the sheet's undo switch when empty.
    public var reasonTip: String?
    public var hoveredService: String?
    public var hoveredHost: String?
    /// A button under the pointer, by its title.
    public var hoveredButton: String?

    public init(
        openMenu: OpenMenu? = nil, reasonTip: String? = nil, hoveredService: String? = nil, hoveredHost: String? = nil, hoveredButton: String? = nil
    ) {
        self.openMenu = openMenu
        self.reasonTip = reasonTip
        self.hoveredService = hoveredService
        self.hoveredHost = hoveredHost
        self.hoveredButton = hoveredButton
    }
}

extension EnvironmentValues {
    @Entry public var repoInfrastructureStill = RepoInfrastructureStill()
}

// MARK: - The page

/// The section across the page: the repository's name over the section menu and the environments, or the page that makes
/// or edits one.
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
                        InfrastructureColumn(scrolls: scrolls) { blocks }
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

    @ViewBuilder private var blocks: some View {
        VStack(alignment: .leading, spacing: DesignTokens.RepoInfrastructure.pageGap) {
            if let section = content.section {
                let rows = section.rows(content.repository)
                if rows.isEmpty {
                    InfrastructureCard { InfrastructureQuietRow(text: RepoInfrastructure.noEnvironmentTitle) }
                } else if let environment = content.environment {
                    EnvironmentsBlock(rows: rows, pickedID: environment.id, actions: actions)
                    EnvironmentBlocks(section: section, environment: environment, content: content, actions: actions, fix: { fix($0, of: environment.id) })
                }
            } else if let error = content.readError {
                InfrastructureCard { InfrastructureProblemRow(message: Self.sentence(error)) }
            }
        }
    }

    /// Leaves for where a problem of a deploy is put right.
    private func fix(_ fix: InfrastructureProblem.Fix, of environmentID: String) {
        actions.dismissDeploy()
        switch fix {
        case .settings: actions.openSettings()
        case .environment: actions.openEditForm(environmentID)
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

// MARK: - The environments

struct EnvironmentsBlock: View {
    let rows: [RepoInfrastructure.EnvironmentRow]
    let pickedID: String
    let actions: RepoInfrastructureActions

    var body: some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        InfrastructureBlock(title: RepoInfrastructure.environmentsTitle) {
            ColumnsHeader(["Name", "Address", "Host", "Live version", ""], columns: tokens.environmentColumns)
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                if index > 0 { RowSeparator() }
                EnvironmentRowView(row: row, picked: row.id == pickedID, actions: actions)
            }
        }
    }
}

private struct EnvironmentRowView: View {
    let row: RepoInfrastructure.EnvironmentRow
    let picked: Bool
    let actions: RepoInfrastructureActions
    @State private var hovered = false

    var body: some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        ColumnsRow(columns: tokens.environmentColumns) {
            BareButton { actions.pick(row.id) } label: { DotName(status: row.status, name: row.name) }
            VStack(alignment: .leading, spacing: 0) {
                ForEach(row.hostnames, id: \.self) { hostname in
                    HStack(spacing: DesignTokens.Space.s2) {
                        Text(hostname)
                            .lineStyle(.mono)
                            .foregroundStyle(DesignTokens.TextColor.primary.color)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                        if row.opens, let url = URL(string: "https://\(hostname)") {
                            IconButton("arrow.up.right.square", help: "Open \(hostname)", size: .small) { actions.openURL(url) }
                        }
                    }
                }
            }
            Group {
                if let host = row.host { HostLabelView(host, setsLineHeight: false) } else { Color.clear }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            serving
            EnvironmentMenuButton(row: row, actions: actions)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .background {
            if picked {
                DesignTokens.ColorToken.accentTint.color
            } else if hovered {
                DesignTokens.StateSurface.hover.fill
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { actions.pick(row.id) }
        .onHover { hovered = $0 }
        .buttonPointer(enabled: !picked)
        .accessibilityElement(children: .contain)
        .qaName(QAElementNames.infrastructureEnvironment(row.name), selected: picked)
    }

    @ViewBuilder private var serving: some View {
        switch row.serving {
        case let .word(word): CellText(word, quiet: true)
        case let .version(hash, behind):
            HStack(spacing: DesignTokens.Space.s2) {
                Text(hash).lineStyle(.mono).foregroundStyle(DesignTokens.TextColor.primary.color).textSelection(.enabled)
                if let behind {
                    Text(RepoInfrastructure.standing(behind))
                        .lineStyle(.body)
                        .fontWeight(behind > 0 ? .semibold : nil)
                        .foregroundStyle(behind > 0 ? DesignTokens.Status.you.text : DesignTokens.TextColor.secondary.color)
                }
            }
            .lineLimit(1)
        }
    }
}

/// An environment's menu: Edit…, Move… while there is a host it can go to, and Remove….
private struct EnvironmentMenuButton: View {
    let row: RepoInfrastructure.EnvironmentRow
    let actions: RepoInfrastructureActions
    @Environment(\.repoInfrastructureStill) private var still
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let width = DesignTokens.RepoInfrastructure.environmentMenuWidth
        let label = "More for \(row.name)"
        let open = still.openMenu == .environment(row.name)
        MenuTrigger(
            content: .menu(title: label, glyph: nil), size: .small, quiet: true, alignment: .trailing, label: label, drawnOpen: open,
            face: { state, open in
                var state = state
                state.hovered = state.hovered || open
                return AnyView(IconButtonFace("ellipsis", size: .small, state: state, reduceMotion: reduceMotion))
            },
            menuMinWidth: width
        ) { (items, nil) }
        .help(label)
        .floating(open, .underTrailing) { MenuList(items: items, minWidth: width) }
    }

    private var items: [MenuItem] {
        let move = row.movable ? [MenuItem(InfrastructureMoveSheet.openTitle) { actions.openMove(row.id) }] : []
        return [MenuItem(RepoInfrastructure.editTitle, disabledReason: row.editReason) { actions.openEditForm(row.id) }] + move + [
            .separator,
            MenuItem(RepoInfrastructure.removeTitle, destructive: true, disabledReason: row.removeReason) { actions.openRemoval(row.id) },
        ]
    }
}

// MARK: - The environment picked

/// Everything under the table: of one environment.
private struct EnvironmentBlocks: View {
    let section: RepoInfrastructure
    let environment: InfrastructureEnvironment
    let content: RepoInfrastructureContent
    let actions: RepoInfrastructureActions
    let fix: (InfrastructureProblem.Fix) -> Void

    /// What stood in the way of the last Try Again, or of stopping the move.
    private var problems: [InfrastructureProblem] {
        let refused = environment.runningMove == nil ? nil : content.stopRefusal
        return (content.retryProblems[environment.id] ?? []) + (refused.map { [InfrastructureProblem($0)] } ?? [])
    }

    private var detail: EnvironmentDetail? { content.detail.flatMap { $0.environmentID == environment.id ? $0 : nil } }

    var body: some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        let attention = section.attention(environment)
        if !attention.isEmpty {
            InfrastructureBlock(title: RepoInfrastructure.attentionTitle) {
                ForEach(Array(attention.enumerated()), id: \.offset) { index, item in
                    if index > 0 { RowSeparator() }
                    InfrastructureProblemRow(
                        message: item.sentence, status: item.status,
                        button: item.removesOldCopy ? (InfrastructureOldCopySheet.openTitle, "remove-old-copy", { actions.askRemoveOldCopy(environment.id) }) : nil
                    )
                    if let output = item.output {
                        RowSeparator()
                        CommandOutput(output: output, leading: tokens.leadingPadding + tokens.stepMarkWidth + tokens.stepGap)
                    }
                }
            }
            .qaSection(QAElementNames.infrastructureAttention)
        }
        if let progress = section.progress(environment, detail: detail) {
            ProgressBlock(
                progress: progress, problems: problems, retrying: content.retrying == environment.id, retry: {
                    switch progress.retry {
                    case .deployAgain?: actions.retryDeploy(environment.id)
                    case .removeAgain?: actions.openRemoval(environment.id)
                    case .endUndo?: actions.endUndo(environment.id)
                    case .stopMove?: environment.runningMove.map { actions.stopMove($0.id) }
                    case nil: break
                    }
                }, fix: fix
            )
        }
        if environment.removal == nil {
            if let detail {
                VersionsBlock(
                    environment: environment, rows: section.versionRows(detail, of: environment), problem: detail.versionsProblem,
                    latest: section.latestOffer(environment), offReason: section.deployOffReason(environment), actions: actions
                )
                let services = section.serviceRows(detail, of: environment)
                if !services.isEmpty { ServicesBlock(title: "Services of \(environment.name)", rows: services) }
            } else if let error = content.detailError {
                InfrastructureBlock(title: "Versions on \(environment.name)") {
                    InfrastructureProblemRow(message: RepoInfrastructureView.sentence(error))
                }
            }
        }
    }
}

/// A deploy, a rollback, a move or a removal, step by step, or where it stopped with what its step printed.
private struct ProgressBlock: View {
    let progress: RepoInfrastructure.Progress
    let problems: [InfrastructureProblem]
    let retrying: Bool
    let retry: () -> Void
    let fix: (InfrastructureProblem.Fix) -> Void

    var body: some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        InfrastructureBlock(title: progress.title) {
            switch progress.retry {
            case .deployAgain?:
                InfrastructureButton(
                    RepoInfrastructure.tryAgainTitle, kind: .primary, size: .small, offReason: retrying ? RepoInfrastructure.deployingReason : progress.retryOffReason, action: retry
                )
                .qaPart("try-again")
            case .removeAgain?:
                InfrastructureButton(RepoInfrastructure.removeTitle, kind: .destructive, size: .small, offReason: progress.retryOffReason, action: retry)
                    .qaPart("remove-again")
            case .endUndo?:
                InfrastructureButton(RepoInfrastructure.endUndoTitle, kind: .secondary, size: .small, offReason: retrying ? RepoInfrastructure.deployingReason : nil, action: retry)
                    .qaPart("end-undo")
            case .stopMove?:
                InfrastructureButton(InfrastructureMove.stopTitle, size: .small, action: retry).qaPart("stop-move")
            case nil: EmptyView()
            }
        } content: {
            if !problems.isEmpty {
                InfrastructureProblemRows(problems: problems, fix: fix)
                RowSeparator()
            }
            if !progress.steps.isEmpty {
                VStack(spacing: 0) {
                    ForEach(Array(progress.steps.enumerated()), id: \.offset) { _, step in
                        InfrastructureStepRow(mark: Self.mark(step.state), title: step.title, time: step.state == .done ? step.seconds.map { "\($0) s" } : nil)
                    }
                }
                .padding(.vertical, tokens.stepsPadding)
            }
            if let cause = progress.cause {
                if !progress.steps.isEmpty { RowSeparator() }
                Text(cause)
                    .textStyle(.body)
                    .foregroundStyle(DesignTokens.TextColor.primary.color)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .padding(.vertical, DesignTokens.Space.s3)
                    .padding(.horizontal, tokens.leadingPadding)
            }
            if let output = progress.output {
                RowSeparator()
                CommandOutput(output: output)
            }
        }
        .qaSection(QAElementNames.infrastructureSteps)
    }

    private static func mark(_ state: InfrastructureEnvironment.Step.State) -> InfrastructureMark.Kind {
        switch state {
        case .done: .settled(true)
        case .failed: .settled(false)
        case .current: .now
        case .pending: .toCome
        }
    }
}

// MARK: - The versions

private struct VersionsBlock: View {
    let environment: InfrastructureEnvironment
    let rows: [RepoInfrastructure.VersionRow]
    let problem: String?
    let latest: (commit: String, primary: Bool)?
    /// Why none of its buttons can be pressed.
    let offReason: String?
    let actions: RepoInfrastructureActions

    var body: some View {
        let columns = DesignTokens.RepoInfrastructure.versionColumns
        InfrastructureBlock(title: "Versions on \(environment.name)") {
            if let latest {
                InfrastructureButton(RepoInfrastructure.deployLatestTitle, kind: latest.primary ? .primary : .secondary, size: .small, offReason: offReason) {
                    actions.openDeploy(environment.id, latest.commit)
                }
                .qaPart("deploy-latest")
            }
        } content: {
            ColumnsHeader(["Version", "Merged", "Migration", "", ""], columns: columns)
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                if index > 0 { RowSeparator() }
                ColumnsRow(columns: columns) {
                    VersionLine(hash: row.hash, title: row.title)
                    CellText(row.merged, quiet: true)
                    Text(row.migrations.first.map { row.migrations.count > 1 ? "\($0) +\(row.migrations.count - 1)" : $0 } ?? "")
                        .lineStyle(.mono)
                        .foregroundStyle(DesignTokens.TextColor.secondary.color)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(row.migrations.joined(separator: "\n"))
                    VersionStanding(standing: row.standing)
                    Group {
                        if let action = row.action {
                            InfrastructureButton(action == .deploy ? RepoInfrastructure.deployTitle : RepoInfrastructure.rollBackTitle, size: .small, offReason: offReason) {
                                actions.openDeploy(environment.id, row.commit)
                            }
                            .accessibilityLabel(action == .deploy ? "Deploy \(row.hash)…" : "Roll back to \(row.hash)…")
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .trailing)
                }
                .qaName(QAElementNames.infrastructureVersion(row.hash))
            }
            if let problem {
                RowSeparator()
                InfrastructureProblemRow(message: problem)
            }
        }
    }
}

private struct VersionStanding: View {
    let standing: RepoInfrastructure.VersionRow.Standing?

    var body: some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        switch standing {
        case let .state(status, word)?:
            HStack(spacing: tokens.stateGap) {
                StatusMark(status: status, size: tokens.stateGlyph)
                Text(word).lineStyle(.body).fontWeight(.semibold).foregroundStyle(status.text)
            }
            .lineLimit(1)
        case let .word(word)?: CellText(word)
        case let .quiet(word)?: CellText(word, quiet: true)
        case nil: Color.clear.frame(width: 0, height: 0)
        }
    }
}

/// A version in a line: its hash and its title, cut to what is left.
struct VersionLine: View {
    let hash: String
    let title: String
    var day: String?

    var body: some View {
        HStack(spacing: DesignTokens.Space.s2) {
            Text(hash)
                .lineStyle(.mono)
                .foregroundStyle(DesignTokens.TextColor.primary.color)
                .fixedSize()
                .textSelection(.enabled)
            Text(title)
                .lineStyle(.body)
                .foregroundStyle(DesignTokens.TextColor.primary.color)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(title)
            if let day {
                Spacer(minLength: 0)
                Text(day)
                    .lineStyle(.body)
                    .foregroundStyle(DesignTokens.TextColor.secondary.color)
                    .monospacedDigit()
                    .fixedSize()
                    .padding(.leading, DesignTokens.Space.s2)
            }
        }
    }
}

// MARK: - The services

private struct ServicesBlock: View {
    let title: String
    let rows: [RepoInfrastructure.ServiceRow]

    var body: some View {
        let columns = DesignTokens.RepoInfrastructure.serviceColumns
        InfrastructureBlock(title: title) {
            ColumnsHeader(["Service", "CPU, last 24 h", "Max CPU", "Memory, last 24 h", "Max memory", "Storage"], columns: columns)
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                if index > 0 { RowSeparator() }
                ColumnsRow(columns: columns) {
                    DotName(status: row.status, name: row.name).help(row.health ?? "").accessibilityValue(row.health ?? "health not known")
                    UsageCell(usage: row.cpu)
                    CellText(row.cpu?.highestText ?? "")
                    UsageCell(usage: row.memory)
                    CellText(row.memory?.highestText ?? "")
                    CellText(row.storage ?? "")
                }
                .qaName(QAElementNames.infrastructureService(row.name))
            }
        }
    }
}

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
    /// From the left to the right and from the bottom to the top, each from 0 to 1.
    let line: [(x: Double, y: Double)]

    var body: some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        Canvas { context, size in
            let height = size.height - tokens.lineTop - tokens.lineBottom
            let points = line.map { CGPoint(x: $0.x * size.width, y: size.height - tokens.lineBottom - $0.y * height) }
            guard let first = points.first, let last = points.last else { return }
            var stroke = Path()
            stroke.addLines(points)
            var area = stroke
            area.addLine(to: CGPoint(x: last.x, y: size.height))
            area.addLine(to: CGPoint(x: first.x, y: size.height))
            area.closeSubpath()
            context.fill(area, with: .color(DesignTokens.ColorToken.tintWorking.color))
            context.stroke(stroke, with: .color(DesignTokens.ColorToken.statusWorking.color), style: StrokeStyle(lineWidth: tokens.lineStroke, lineJoin: .round))
        }
        .frame(width: tokens.lineWidth, height: tokens.lineHeight)
        .contentShape(Rectangle())
    }
}
