import SwiftUI
import SymphonyBarCore

// The variables of an environment: the secrets a person sets, each with its field until it is set, and those Symphony
// fills in; and the sheet that gives one that is set another value.

struct EnvironmentVariablesView: View {
    let section: RepoInfrastructure
    let detail: EnvironmentDetail
    let drafts: [String: EnvironmentVariableDraft]
    let actions: RepoInfrastructureActions

    var body: some View {
        let columns = DesignTokens.RepoInfrastructure.variableColumns
        let set = section.setVariableRows(detail)
        let given = RepoInfrastructure.givenVariableRows(detail)
        if set.isEmpty, given.isEmpty {
            InfrastructureCard { InfrastructureQuietRow(text: RepoInfrastructure.noVariablesTitle) }
        }
        if !set.isEmpty {
            InfrastructureBlock(title: RepoInfrastructure.setByPersonTitle) {
                ColumnsHeader(["Name", "Value", "Used by", "Set", ""], columns: columns)
                ForEach(Array(set.enumerated()), id: \.element.id) { index, row in
                    if index > 0 { RowSeparator() }
                    SetVariableRowView(row: row, draft: drafts[row.id] ?? EnvironmentVariableDraft(), actions: actions)
                }
            }
        }
        if !given.isEmpty {
            InfrastructureBlock(title: RepoInfrastructure.givenTitle) {
                ColumnsHeader(["Name", "Value", "Used by", "From", ""], columns: columns)
                ForEach(Array(given.enumerated()), id: \.offset) { index, row in
                    if index > 0 { RowSeparator() }
                    ColumnsRow(columns: columns) {
                        VariableName(name: row.name)
                        switch row.value {
                        case let .shown(value): MonoValue(text: value)
                        case .secret: HiddenValue()
                        case .none: CellText("No address", quiet: true)
                        }
                        CellText(row.services)
                        CellText(row.from, quiet: true)
                    }
                    .qaName(QAElementNames.infrastructureVariable(row.name))
                }
            }
        }
    }
}

/// A secret a person sets: its field while nobody has, then when it was, and Replace….
private struct SetVariableRowView: View {
    let row: RepoInfrastructure.SetVariableRow
    let draft: EnvironmentVariableDraft
    let actions: RepoInfrastructureActions

    var body: some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        let name = row.variable.name
        let missing = row.set == nil
        VStack(alignment: .leading, spacing: 0) {
            ColumnsLayout(columns: tokens.variableColumns, minHeight: missing ? tokens.fieldRowHeight : tokens.rowHeight) {
                VariableName(name: name)
                if missing {
                    SecretField(
                        name: name, draft: draft, maxWidth: tokens.secretFieldWidth, write: { actions.writeVariable(name, $0) },
                        generate: { actions.generateVariable(name) }, submit: { actions.saveVariable(name) }
                    )
                } else {
                    HiddenValue()
                }
                CellText(row.services)
                if let set = row.set { CellText(set, quiet: true) } else { StateWord(status: .you, word: "Missing") }
                Group {
                    if missing {
                        InfrastructureButton("Save", kind: .primary, size: .small, offReason: draft.offReason(minLength: row.variable.minLength)) { actions.saveVariable(name) }
                            .help(draft.offReason(minLength: row.variable.minLength) ?? "")
                            .accessibilityLabel("Save \(name)")
                            .qaPart("save")
                    } else if row.variable.restarting {
                        StateWord(status: .working, word: "Restarting")
                    } else {
                        InfrastructureButton(RepoInfrastructure.replaceTitle, size: .small) { actions.openVariableSheet(name) }
                            .accessibilityLabel("Replace \(name)…")
                            .qaPart("replace")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
            if missing, let problem = draft.problem {
                RowSeparator()
                InfrastructureProblemRow(message: problem)
            }
        }
        .accessibilityElement(children: .contain)
        .qaName(QAElementNames.infrastructureVariable(name))
    }
}

private struct VariableName: View {
    let name: String

    var body: some View {
        Text(name)
            .lineStyle(.mono)
            .foregroundStyle(DesignTokens.TextColor.primary.color)
            .lineLimit(1)
            .truncationMode(.middle)
            .help(name)
            .textSelection(.enabled)
    }
}

private struct MonoValue: View {
    let text: String

    var body: some View {
        Text(text)
            .lineStyle(.mono)
            .foregroundStyle(DesignTokens.TextColor.primary.color)
            .lineLimit(1)
            .truncationMode(.tail)
            .help(text)
            .textSelection(.enabled)
    }
}

/// A value nobody is shown.
private struct HiddenValue: View {
    var body: some View {
        Text(String(repeating: "•", count: 12))
            .lineStyle(.mono)
            .foregroundStyle(DesignTokens.TextColor.tertiary.color)
            .accessibilityLabel("Hidden")
    }
}

/// The field of a secret, with Generate beside it; a generated value shows, and is said copied.
private struct SecretField: View {
    let name: String
    let draft: EnvironmentVariableDraft
    var maxWidth: Double = .infinity
    var focused: FocusState<Bool>.Binding?
    let write: (String) -> Void
    let generate: () -> Void
    let submit: () -> Void

    var body: some View {
        HStack(spacing: DesignTokens.Space.s2) {
            DirectorTextField(
                nil, text: Binding(get: { draft.value }, set: write), size: .small, disabledReason: draft.saving ? "Saving…" : nil, focused: focused,
                mono: true, secure: !draft.generated, drawsFootnote: false, onSubmit: submit
            )
            .controlLabel(name)
            .frame(maxWidth: maxWidth)
            .qaPart("value")
            // Both hold their place, so the field keeps its width.
            ZStack {
                if draft.generated {
                    generateButton.hidden()
                    StateWord(status: .done, word: "Copied")
                } else {
                    generateButton
                }
            }
            .fixedSize()
        }
    }

    private var generateButton: some View {
        InfrastructureButton(RepoInfrastructure.generateTitle, size: .small, offReason: draft.saving ? "Saving…" : nil, action: generate)
            .accessibilityLabel("\(RepoInfrastructure.generateTitle) \(name)")
            .qaPart("generate")
    }
}

// MARK: - Replace

/// Another value for a variable that is set.
public struct EnvironmentVariableSheetView: View {
    let sheet: EnvironmentVariableSheet
    let actions: RepoInfrastructureActions
    @FocusState private var typing: Bool

    public init(sheet: EnvironmentVariableSheet, actions: RepoInfrastructureActions) {
        self.sheet = sheet
        self.actions = actions
    }

    public var body: some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        let offReason = sheet.draft.offReason(minLength: sheet.minLength)
        InfrastructureSheet(title: sheet.title, width: tokens.variableSheetWidth) {
            SheetRows {
                SecretField(
                    name: sheet.name, draft: sheet.draft, focused: $typing, write: actions.writeReplacement, generate: actions.generateReplacement,
                    submit: actions.saveReplacement
                )
                .padding(.horizontal, tokens.sheetRowPadding)
                .frame(minHeight: tokens.fieldRowHeight)
                if let problem = sheet.draft.problem {
                    RowSeparator()
                    InfrastructureProblemRow(message: problem, padding: tokens.sheetRowPadding)
                }
            }
        } buttons: {
            InfrastructureButton(InfrastructureDeploySheet.cancelTitle, offReason: sheet.draft.saving ? offReason : nil, action: actions.dismissVariableSheet)
                .keyboardShortcut(.cancelAction)
            InfrastructureButton(sheet.confirmTitle, kind: .primary, offReason: offReason, action: actions.saveReplacement)
                .help(offReason ?? "")
                .qaPart("save")
        }
        .interactiveDismissDisabled(sheet.draft.saving)
        .onAppear { typing = true }
        .qaSection(QAElementNames.infrastructureVariableSheet)
    }
}
