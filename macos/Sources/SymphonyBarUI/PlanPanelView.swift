import SwiftUI
import SymphonyBarCore

// The plan on top of a groomed ticket's page, in the Brief panel's place and drawn with its parts (`BriefPanel.swift`):
// the zone title "Plan" with how far the checks are, then a panel in the reading style with the plan's summary and one
// line per check and, once it was traced, what the trace found. Unfolded it shows, under hairlines, the plan as the runs read it and what was asked, and "Show less".

public struct PlanPanel: View {
    let model: PlanPanelModel
    @Binding var open: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// `open` is the fold, the page's to keep while it is open.
    public init(model: PlanPanelModel, open: Binding<Bool>) {
        self.model = model
        _open = open
    }

    public var body: some View {
        let unfolded = open && model.folds
        TitledPanel(ZoneTitle(model.title, note: model.note), label: model.line, spacing: DesignTokens.Space.s3) {
            if let summary = model.summary {
                ReadingText(summary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !model.checks.isEmpty {
                VStack(alignment: .leading, spacing: DesignTokens.Space.s2) {
                    ForEach(model.checks) { check in
                        PlanCheckRow(check: check)
                    }
                }
            }
            if let trace = model.trace {
                PlanTracePart(trace: trace)
            }
            if model.folds {
                FoldBody(expanded: unfolded) {
                    VStack(alignment: .leading, spacing: DesignTokens.Space.s3) {
                        if let text = model.text {
                            BriefPart(title: nil, text: text, secondary: false).foldRow(0)
                        }
                        if let asked = model.asked {
                            BriefPart(title: BriefPanelModel.askedTitle, text: asked, secondary: true).foldRow(1)
                        }
                    }
                }
                StoryFold(PlanPanelModel.foldTitle(open: unfolded), open: unfolded, leading: -DesignTokens.Space.s2) {
                    withAnimation(FoldMotion.opening(reduceMotion: reduceMotion)) { open.toggle() }
                }
            }
        }
    }
}

/// The plan's trace: how many major gaps each round found, the path's segments, then the gaps still open.
struct PlanTracePart: View {
    let trace: PlanTraceModel

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.s3) {
            HairlineDivider()
            VStack(alignment: .leading, spacing: DesignTokens.Space.s2) {
                BriefPartTitle(PlanTraceModel.title, note: trace.rounds)
                lines(trace.segments)
            }
            if !trace.gaps.isEmpty {
                VStack(alignment: .leading, spacing: DesignTokens.Space.s2) {
                    BriefPartTitle(PlanTraceModel.gapsTitle)
                    lines(trace.gaps)
                }
            }
        }
    }

    private func lines(_ lines: [PlanTraceModel.Line]) -> some View {
        ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
            PlanRow(
                symbol: line.symbol, symbolColor: line.mark == .majorGap ? .statusProblem : .textTertiary, text: line.text,
                note: line.note, value: line.word, help: line.help, label: line.accessibilityLabel
            )
        }
    }
}

/// One check on one line: its state's mark, its statement and at the trailing end how it is proved. A waived check
/// says why after its statement.
struct PlanCheckRow: View {
    let check: PlanPanelModel.Check

    var body: some View {
        PlanRow(
            symbol: check.symbol, symbolColor: check.state == .proved ? .statusDone : .textTertiary, text: check.statement,
            textColor: check.state == .waived ? DesignTokens.TextColor.secondary : DesignTokens.TextColor.primary,
            note: check.reason, value: check.proof, help: check.help, label: check.accessibilityLabel
        )
    }
}

/// One line of the Plan panel: a mark, the text, cut with an ellipsis where the line ends, a note after it in the
/// secondary style, and a value at the trailing end. The whole text, and what `help` adds, are under the pointer.
struct PlanRow: View {
    let symbol: String
    let symbolColor: DesignTokens.ColorToken
    let text: String
    var textColor: DesignTokens.ColorToken = DesignTokens.TextColor.primary
    var note: String?
    var value: String?
    var help: String?
    let label: String

    var body: some View {
        HStack(alignment: .center, spacing: DesignTokens.Row.itemGap) {
            RowLeadMark(lead: .glyph(symbol, symbolColor), glyphSize: DesignTokens.StoryRow.markGlyph)
                .frame(width: DesignTokens.StoryRow.markSize, height: DesignTokens.StoryRow.markSize)
            Text(text)
                .textStyle(.body)
                .lineLimit(1)
                .truncationMode(.tail)
                .foregroundStyle(textColor.color)
                .frame(maxWidth: note == nil ? .infinity : nil, alignment: .leading)
                .layoutPriority(1)
            if let note {
                Text(note)
                    .textStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .foregroundStyle(DesignTokens.TextColor.secondary.color)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let value {
                RowValue(value)
            }
        }
        .help([text, help].compactMap { $0 }.joined(separator: "\n"))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
    }
}
