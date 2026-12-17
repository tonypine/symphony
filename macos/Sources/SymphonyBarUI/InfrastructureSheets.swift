import SwiftUI
import SymphonyBarCore

// The Infrastructure section's two sheets: the one that deploys a version or rolls back to one, with what it would do
// read before anything does it, and the one that takes an environment away.

/// A sheet's head, what it holds and its foot.
private struct InfrastructureSheet<Content: View, Buttons: View>: View {
    let title: String
    let width: Double
    @ViewBuilder let content: Content
    @ViewBuilder let buttons: Buttons

    var body: some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .textStyle(.sentence)
                .foregroundStyle(DesignTokens.TextColor.primary.color)
                .accessibilityAddTraits(.isHeader)
                .padding([.horizontal, .top], tokens.sheetPadding)
                .padding(.bottom, tokens.sheetHeadBottom)
            VStack(alignment: .leading, spacing: tokens.sheetGap) { content }
                .padding(.horizontal, tokens.sheetPadding)
                .padding(.bottom, tokens.sheetBottom)
            HairlineDivider()
            HStack(spacing: tokens.footGap) {
                Spacer(minLength: 0)
                buttons
            }
            .padding(.vertical, tokens.footPadding)
            .padding(.horizontal, tokens.sheetPadding)
            .background(DesignTokens.Surface.raised.color.opacity(tokens.footFill))
        }
        .frame(width: width)
        .background(DesignTokens.Surface.content.color)
    }
}

/// Rows on a sheet: the raised card with a hairline between them.
private struct SheetRows<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: DesignTokens.RepoInfrastructure.radius, style: .continuous)
        VStack(alignment: .leading, spacing: 0) { content }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(shape.fill(DesignTokens.Surface.raised.color))
            .overlay(shape.strokeBorder(DesignTokens.Surface.separator.color, lineWidth: HairlineDivider.thickness))
    }
}

/// A row of a sheet: its label, then its value.
private struct SheetRow<Value: View>: View {
    let label: String
    @ViewBuilder let value: Value

    init(_ label: String, @ViewBuilder value: () -> Value) {
        self.label = label
        self.value = value()
    }

    var body: some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        HStack(spacing: DesignTokens.Space.s3) {
            RowLabel(label).frame(width: tokens.sheetLabelWidth, alignment: .leading)
            value.frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, tokens.sheetRowPadding)
        .frame(minHeight: tokens.rowHeight)
    }
}

private struct SheetValue: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text).lineStyle(.body).foregroundStyle(DesignTokens.TextColor.primary.color).lineLimit(1).truncationMode(.tail)
    }
}

// MARK: - Deploy, roll back

/// What a deploy or a rollback would do, then its button; or why it can't be done. Nothing changes before the button.
public struct InfrastructureDeploySheetView: View {
    let sheet: InfrastructureDeploySheet
    /// What puts days in words.
    let section: RepoInfrastructure?
    let actions: RepoInfrastructureActions
    let fix: (InfrastructureProblem.Fix) -> Void
    @Environment(\.repoInfrastructureStill) private var still
    @Environment(\.offscreenSnapshot) private var offscreenSnapshot

    public init(
        sheet: InfrastructureDeploySheet, section: RepoInfrastructure?, actions: RepoInfrastructureActions,
        fix: @escaping (InfrastructureProblem.Fix) -> Void = { _ in }
    ) {
        self.sheet = sheet
        self.section = section
        self.actions = actions
        self.fix = fix
    }

    public var body: some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        InfrastructureSheet(title: sheet.title, width: tokens.deployWidth) {
            SheetRows {
                if let live = sheet.live {
                    SheetRow("Live now") {
                        if let version = live.version { line(version) } else { SheetValue("Put up by hand") }
                    }
                    RowSeparator()
                }
                SheetRow(sheet.versionLabel) { picker }
                if let database = sheet.database {
                    RowSeparator()
                    SheetRow(database.label) {
                        HStack(spacing: DesignTokens.Space.s2) {
                            SheetValue(database.verb)
                            if !database.files.isEmpty {
                                Text(database.files.joined(separator: " "))
                                    .lineStyle(.mono)
                                    .foregroundStyle(DesignTokens.TextColor.primary.color)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .help(database.files.joined(separator: "\n"))
                                    .textSelection(.enabled)
                            }
                        }
                    }
                }
                if sheet.asksUndo, let undo = sheet.plan?.undo {
                    RowSeparator()
                    HStack {
                        RowLabel(InfrastructureDeploySheet.undoTitle)
                        Spacer(minLength: 0)
                        DirectorSwitch(InfrastructureDeploySheet.undoTitle, isOn: Binding(get: { sheet.undoMigrations }, set: { actions.chooseUndo($0) }))
                            .reasonTip(undo.available ? nil : undo.reason ?? "They can't be undone", drawnShown: still.reasonTip == "")
                            .qaPart("undo-migrations")
                    }
                    .padding(.horizontal, tokens.sheetRowPadding)
                    .frame(minHeight: tokens.rowHeight)
                }
                if reading {
                    RowSeparator()
                    InfrastructureStepRow(mark: .now, title: "Reading the repository and the images", padding: tokens.sheetRowPadding).frame(minHeight: tokens.rowHeight)
                }
            }
            switch sheet.phase {
            case .reading: EmptyView()
            case let .refused(problems):
                SheetRows { InfrastructureProblemRows(problems: problems, padding: tokens.sheetRowPadding, fix: fix) }
            case .unanswered:
                SheetRows { InfrastructureProblemRow(message: words.unansweredSentence(since: sheet.askedAt), status: .you, padding: tokens.sheetRowPadding) }
            case let .ready(plan), let .starting(plan):
                if let unread = plan.unread {
                    SheetRows { InfrastructureProblemRow(message: words.unreadSentence(unread), status: .you, padding: tokens.sheetRowPadding) }
                }
                if plan.live != nil, !plan.commits.isEmpty { commits(plan.commits) }
            }
        } buttons: {
            if !starting {
                InfrastructureButton(refused || unanswered ? InfrastructureDeploySheet.closeTitle : InfrastructureDeploySheet.cancelTitle, action: actions.dismissDeploy)
                    .keyboardShortcut(.cancelAction)
            }
            if refused {
                InfrastructureButton(InfrastructureDeploySheet.checkAgainTitle, kind: .primary, action: actions.checkDeployAgain)
                    .keyboardShortcut(.defaultAction)
                    .qaPart("check-again")
            } else if !unanswered {
                // Return never presses it: one pressed again on Check Again would deploy a plan nobody read.
                InfrastructureButton(
                    sheet.confirmTitle, kind: .primary, offReason: starting ? "Starting…" : reading ? "Symphony is reading it" : nil, action: actions.confirmDeploy
                )
                .qaPart("confirm-deploy")
            }
        }
        .interactiveDismissDisabled(starting)
        .qaSection(QAElementNames.infrastructureDeploy)
    }

    /// The version, and the others it can be.
    private var picker: some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        let width = tokens.deployWidth - 2 * (tokens.sheetPadding + tokens.sheetRowPadding) - tokens.sheetLabelWidth - DesignTokens.Space.s3
        let open = still.openMenu == .version
        let items = sheet.choices.map { choice in
            var item = MenuItem(choice.title, checked: choice.commit == sheet.version.commit) { actions.chooseVersion(choice.commit) }
            item.code = EnvironmentVersion.shortHash(choice.commit)
            item.detail = day(choice.committedAt)
            return item
        }
        return MenuTrigger(
            content: .codedPopUp(code: sheet.version.hash, value: sheet.version.title ?? "", detail: day(sheet.version.committedAt)), size: .small,
            quiet: false, alignment: .leading, label: "Version", drawnOpen: open, role: .popUpButton,
            spokenValue: [sheet.version.hash, sheet.version.title].compactMap { $0 }.joined(separator: ", "), width: width, menuMinWidth: width
        ) { (items, items.firstIndex { $0.checked == true }) }
        .held(starting || unanswered)
        .floating(open, .underLeading) { MenuList(items: items, minWidth: width) }
        .qaPart("version")
    }

    @ViewBuilder private func commits(_ commits: [VersionSummary]) -> some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        let rows = VStack(spacing: 0) {
            ForEach(Array(commits.enumerated()), id: \.element.id) { index, commit in
                if index > 0 { RowSeparator() }
                line(commit).padding(.horizontal, tokens.sheetRowPadding).frame(minHeight: tokens.rowHeight)
            }
        }
        VStack(alignment: .leading, spacing: tokens.sheetSectionGap - tokens.titleTop) {
            Text(sheet.commitsTitle)
                .textStyle(.heading)
                .padding(.top, tokens.titleTop)
                .foregroundStyle(DesignTokens.TextColor.primary.color)
                .accessibilityAddTraits(.isHeader)
            SheetRows {
                if commits.count <= tokens.sheetVersions || offscreenSnapshot {
                    rows
                } else {
                    ScrollView { rows }.frame(height: Double(tokens.sheetVersions) * tokens.rowHeight)
                }
            }
        }
    }

    private func line(_ version: VersionSummary) -> some View {
        VersionLine(hash: version.hash, title: version.title ?? "", day: day(version.committedAt))
    }

    private func day(_ date: Date?) -> String { words.day(date) }

    /// The section has none while Symphony gives no answer, when the sheet still says so.
    private var words: RepoInfrastructure {
        section ?? RepoInfrastructure(environments: InfrastructureEnvironments(environments: []), hosts: InfrastructureHosts(hosts: []), now: sheet.askedAt)
    }

    private var reading: Bool { sheet.phase == .reading }
    private var refused: Bool { if case .refused = sheet.phase { true } else { false } }
    private var unanswered: Bool { if case .unanswered = sheet.phase { true } else { false } }
    private var starting: Bool { if case .starting = sheet.phase { true } else { false } }
}

// MARK: - Remove

/// What goes with an environment, and its name to type before it does.
public struct EnvironmentRemovalSheetView: View {
    let sheet: EnvironmentRemovalSheet
    let actions: RepoInfrastructureActions
    @FocusState private var typing: Bool

    public init(sheet: EnvironmentRemovalSheet, actions: RepoInfrastructureActions) {
        self.sheet = sheet
        self.actions = actions
    }

    public var body: some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        InfrastructureSheet(title: sheet.title, width: tokens.removalWidth) {
            if !rows.isEmpty {
                SheetRows {
                    ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                        if index > 0 { RowSeparator() }
                        SheetRow(row.label) {
                            if row.mono {
                                Text(row.value).lineStyle(.mono).foregroundStyle(DesignTokens.TextColor.primary.color).lineLimit(1).truncationMode(.middle)
                            } else {
                                SheetValue(row.value)
                            }
                        }
                    }
                }
            }
            DirectorTextField(
                sheet.fieldLabel, text: Binding(get: { sheet.typedName }, set: { actions.typeRemovalName($0) }),
                disabledReason: sheet.removing ? "Symphony is removing it" : nil, focused: $typing, drawsFootnote: false
            )
            .qaPart("confirm-name")
            if let problem = sheet.problem {
                SheetRows { InfrastructureProblemRow(message: problem, padding: tokens.sheetRowPadding) }
            }
        } buttons: {
            InfrastructureButton(InfrastructureDeploySheet.cancelTitle, action: actions.dismissRemoval).keyboardShortcut(.cancelAction)
            InfrastructureButton(
                EnvironmentRemovalSheet.confirmTitle, kind: .destructiveFilled, offReason: sheet.canRemove ? nil : sheet.fieldLabel,
                action: actions.confirmRemoval
            )
            .qaPart("confirm-removal")
        }
        .interactiveDismissDisabled(sheet.removing)
        .onAppear { typing = true }
        .qaSection(QAElementNames.infrastructureRemoval)
    }

    private var rows: [(label: String, value: String, mono: Bool)] {
        var rows: [(label: String, value: String, mono: Bool)] = []
        if let data = sheet.dataLine { rows.append(("Deleted for good", data, false)) }
        rows += sheet.hostnames.enumerated().map { ($0 == 0 ? "Stops answering" : "", $1, true) }
        if let host = sheet.hostName, let freed = sheet.freedMB { rows.append(("Freed on \(host)", MemoryText.gigabytes(freed), false)) }
        return rows
    }
}
