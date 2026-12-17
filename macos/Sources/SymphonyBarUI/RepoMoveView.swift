import SwiftUI
import SymphonyBarCore

// Moving a site to another host: the sheet that says what it would do, and the one that removes the old copy of the data
// afterwards. `RepoMove.swift` (SymphonyBarCore) says what each holds.

/// Where the site goes, what goes with it and the steps, then Move or Cancel; or why it can't. Nothing changes before Move.
public struct InfrastructureMoveSheetView: View {
    let sheet: InfrastructureMoveSheet
    let choose: (String) -> Void
    let confirm: () -> Void
    let cancel: () -> Void
    let checkAgain: () -> Void

    public init(
        sheet: InfrastructureMoveSheet, choose: @escaping (String) -> Void = { _ in }, confirm: @escaping () -> Void, cancel: @escaping () -> Void,
        checkAgain: @escaping () -> Void = {}
    ) {
        self.sheet = sheet
        self.choose = choose
        self.confirm = confirm
        self.cancel = cancel
        self.checkAgain = checkAgain
    }

    public var body: some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        VStack(alignment: .leading, spacing: DesignTokens.Space.s5) {
            Text(sheet.title)
                .textStyle(.sentence)
                .foregroundStyle(DesignTokens.TextColor.primary.color)
                .accessibilityAddTraits(.isHeader)
            SettingsGroup {
                SettingsRow(InfrastructureMoveSheet.targetLabel) {
                    PopUp(
                        nil, selection: Binding(get: { sheet.targetID }, set: choose), choices: sheet.targets.map { PopUpChoice($0.id, $0.name) },
                        size: .small, accessibilityLabel: InfrastructureMoveSheet.targetLabel
                    )
                    .fixedSize()
                    .disabled(starting || unanswered)
                }
                ForEach(sheet.plan?.lines ?? []) { line in
                    SettingsRow(line.label, labelMinWidth: tokens.planLabelWidth) {
                        Text(line.value)
                            .textStyle(.body)
                            .foregroundStyle(DesignTokens.TextColor.secondary.color)
                            .lineLimit(1)
                            .help(line.value)
                    }
                }
                switch sheet.phase {
                case .reading:
                    SettingsLine {
                        HStack(spacing: DesignTokens.Space.s2) {
                            InfrastructureWorkingMark()
                            Text(InfrastructureMoveSheet.readingLine)
                                .textStyle(.body)
                                .foregroundStyle(DesignTokens.TextColor.secondary.color)
                        }
                    }
                case .unanswered:
                    SettingsLine { InfrastructureAttention(sentence: InfrastructureMoveSheet.unansweredSentence) }
                case let .refused(sentences):
                    ForEach(sentences, id: \.self) { sentence in
                        SettingsLine { InfrastructureProblemLine(sentence: sentence) }
                    }
                case .ready, .starting: EmptyView()
                }
            }
            if let plan = sheet.plan {
                SettingsGroup(InfrastructureMoveSheet.stepsTitle) {
                    ForEach(Array(plan.steps.enumerated()), id: \.offset) { position, step in
                        SettingsLine {
                            HStack(spacing: DesignTokens.Space.s2) {
                                Text("\(position + 1)")
                                    .monospacedDigit()
                                    .foregroundStyle(DesignTokens.TextColor.secondary.color)
                                    .frame(width: tokens.stepMark)
                                Text(step)
                                    .foregroundStyle(DesignTokens.TextColor.primary.color)
                                    .lineLimit(1)
                            }
                            .textStyle(.body)
                        }
                    }
                }
            }
            HStack(spacing: DesignTokens.Space.s3) {
                Spacer(minLength: 0)
                // Once Move is pressed there is nothing left to cancel.
                if !starting {
                    Button(refused || unanswered ? InfrastructureDeploySheet.closeTitle : InfrastructureDeploySheet.cancelTitle, action: cancel)
                        .directorButton(.secondary)
                        .keyboardShortcut(.cancelAction)
                        .fixedSize()
                }
                if refused {
                    Button(InfrastructureDeploySheet.checkAgainTitle, action: checkAgain)
                        .directorButton(.primary)
                        .keyboardShortcut(.defaultAction)
                        .fixedSize()
                        .qaPart("check-again")
                } else if sheet.plan != nil {
                    // Return never presses it: it stops the site's saving.
                    Button(sheet.confirmTitle, action: confirm)
                        .directorButton(.primary, disabledReason: starting ? InfrastructureMoveSheet.startingReason : nil)
                        .fixedSize()
                        .qaPart("confirm-move")
                }
            }
        }
        .padding(tokens.sheetPadding)
        .frame(width: tokens.planWidth)
        .interactiveDismissDisabled(starting)
        .qaSection(QAElementNames.infrastructureMove)
    }

    private var refused: Bool { if case .refused = sheet.phase { true } else { false } }
    private var unanswered: Bool { sheet.phase == .unanswered }
    private var starting: Bool { if case .starting = sheet.phase { true } else { false } }
}

/// What is in the way, behind the red mark.
struct InfrastructureProblemLine: View {
    let sentence: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Space.s2) {
            Image(systemName: DesignTokens.Status.problem.symbol)
                .foregroundStyle(DesignTokens.Status.problem.tint)
                .accessibilityHidden(true)
            Text(sentence)
                .textStyle(.body)
                .foregroundStyle(DesignTokens.TextColor.primary.color)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
    }
}

/// Removing the old copy of a moved site's data: what goes for good, then Remove or Cancel.
public struct InfrastructureOldCopySheetView: View {
    let sheet: InfrastructureOldCopySheet
    let confirm: () -> Void
    let cancel: () -> Void

    public init(sheet: InfrastructureOldCopySheet, confirm: @escaping () -> Void, cancel: @escaping () -> Void) {
        self.sheet = sheet
        self.confirm = confirm
        self.cancel = cancel
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.s5) {
            Text(sheet.title)
                .textStyle(.sentence)
                .foregroundStyle(DesignTokens.TextColor.primary.color)
                .accessibilityAddTraits(.isHeader)
            SettingsGroup {
                SettingsLine { InfrastructureProblemLine(sentence: sheet.line) }
                if let refusal = sheet.refusal {
                    SettingsLine { InfrastructureProblemLine(sentence: refusal) }
                }
            }
            HStack(spacing: DesignTokens.Space.s3) {
                Spacer(minLength: 0)
                Button(InfrastructureDeploySheet.cancelTitle, action: cancel)
                    .directorButton(.secondary)
                    .keyboardShortcut(.cancelAction)
                    .fixedSize()
                Button(InfrastructureOldCopySheet.confirmTitle, action: confirm)
                    .directorButton(.destructiveFilled)
                    .disabled(sheet.phase == .sending)
                    .fixedSize()
                    .qaPart("confirm-remove-old-copy")
            }
        }
        .padding(DesignTokens.RepoInfrastructure.sheetPadding)
        .frame(width: DesignTokens.RepoInfrastructure.sheetWidth)
        .interactiveDismissDisabled(sheet.phase == .sending)
        .qaSection(QAElementNames.infrastructureOldCopy)
    }
}
