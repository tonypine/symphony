import AppKit
import SwiftUI
import SymphonyBarCore

// The catalog's Lifecycle section and Phase path component (`docs/design/director-ticket-page.md` §1 facts 7, 19 and
// 20): the five stages a ticket moves through, each with its state, visits and time, then one token bar against the
// ticket's cap split by the same stages (the Progress meter in its stacked form: `status.you` from 75 %,
// `status.problem` from 95 %); and the phases the ticket went through in order, with their counts and the times of
// their moves. The current stage's dot breathes while it works and the bar's segments resize on a spring; under
// Reduce Motion they are still.

// MARK: - The Lifecycle section

public struct LifecycleSection: View {
    let model: LifecycleModel

    /// The section's widest on a laptop's main column and on a desktop's (the catalog's Lifecycle). The page's main
    /// column already stops there when nothing waits on the person; beside the decisions it is fluid, and the card fills
    /// it like the timeline under it (`.ticket-page .zone-run`), so their right edges line up (TP-1485).
    public static let laptopWidth: CGFloat = 780
    public static let desktopWidth: CGFloat = 1040
    public static let title = "Lifecycle"

    public init(model: LifecycleModel) {
        self.model = model
    }

    public var body: some View {
        TitledPanel(title: Self.title) {
            // A ticket worked by its sub-tickets, with no stage of its own, says only its own tokens.
            if !model.tokensOnly {
                LifecycleHead(model: model)
                StageStrip(stages: model.stages)
            }
            TokenBarView(bar: model.tokens)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Where the ticket is, and how long agents worked on it in all.
private struct LifecycleHead: View {
    let model: LifecycleModel

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Space.s2) {
            StatusDot(model.live ? .working : .idle, live: model.live)
                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
            Text(model.whereLine)
                .font(DesignTokens.TypeStyle.rowTitle.font)
                .lineLimit(2)
            Spacer(minLength: DesignTokens.Space.s3)
            Text(model.summary)
                .font(DesignTokens.TypeStyle.secondary.font)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)
                .fixedSize()
        }
        .accessibilityElement(children: .combine)
    }
}

/// The five stages left to right, sharing the width equally: a bar, the name with its visits, the state and time.
/// A stage's name never breaks: when the column is too narrow for every name on one line (a desktop's main column just
/// past the breakpoint, beside the rail and the decisions), the stages stack as rows, each name with its line beside it.
/// The ticket page's Lifecycle draws it, and so does the Home queue's slot card, with stages whose line is their word
/// alone (TP-1608).
public struct StageStrip: View {
    /// How the stages share the width side by side.
    public enum Fit: Equatable {
        /// Equal cells, each as wide as the widest name: the ticket page's strip.
        case equal
        /// Each cell at least as wide as its own name and line, the rest shared: the Home queue's slot card, whose
        /// Status column is about half a card (TP-1608, page.css `.lsteps`: `minmax(min-content, 1fr)`).
        case content
    }

    public let stages: [LifecycleModel.Stage]
    public let fit: Fit

    public init(stages: [LifecycleModel.Stage], fit: Fit = .equal) {
        self.stages = stages
        self.fit = fit
    }

    /// The width the stages need side by side, every name and line whole.
    public var sideBySideWidth: CGFloat {
        switch fit {
        case .equal: LifecycleSection.stripWidth(titles: stages.map(\.title))
        case .content: LifecycleSection.contentStripWidth(stages: stages.map { ($0.title, $0.line) })
        }
    }

    /// A cell's least width side by side: none for equal cells, its own name and line for content cells.
    private func cellMinWidth(_ stage: LifecycleModel.Stage) -> CGFloat {
        fit == .content ? LifecycleSection.cellWidth(title: stage.title, line: stage.line) : 0
    }

    public var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: LifecycleSection.stageSpacing) {
                ForEach(Array(stages.enumerated()), id: \.element.id) { index, stage in
                    StageCell(stage: stage, corners: corners(index, stacked: false), stacked: false)
                        .frame(minWidth: cellMinWidth(stage), maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            }
            // Its ideal width is what its names need whole, so ViewThatFits takes it only when they fit.
            .frame(minWidth: 0, idealWidth: sideBySideWidth, maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .leading, spacing: LifecycleSection.stageSpacing) {
                ForEach(Array(stages.enumerated()), id: \.element.id) { index, stage in
                    StageCell(stage: stage, corners: corners(index, stacked: true), stacked: true)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Stages of the ticket")
    }

    private func corners(_ index: Int, stacked: Bool) -> RectangleCornerRadii {
        let outer = DesignTokens.Radius.row, inner = DesignTokens.Radius.mark
        let first = index == 0, last = index == stages.count - 1
        if stacked {
            return RectangleCornerRadii(
                topLeading: first ? outer : inner, bottomLeading: last ? outer : inner,
                bottomTrailing: last ? outer : inner, topTrailing: first ? outer : inner
            )
        }
        return RectangleCornerRadii(
            topLeading: first ? outer : inner, bottomLeading: first ? outer : inner,
            bottomTrailing: last ? outer : inner, topTrailing: last ? outer : inner
        )
    }
}

extension LifecycleSection {
    /// The gap between two stages.
    static let stageSpacing: CGFloat = 3
    /// A stage's name: 12 pt semibold.
    static let stageTitleSize: CGFloat = 12
    /// A stage's padding before and after its content.
    static let stageLeading: CGFloat = DesignTokens.Space.s2 + 2
    static let stageTrailing: CGFloat = DesignTokens.Space.s2
    /// The stage's symbol and the gap after it, before the name.
    static let stageSymbolWidth: CGFloat = 14
    static let stageSymbolGap: CGFloat = 5
    /// The stage name's font, as AppKit measures it.
    static let stageNameFont = NSFont.systemFont(ofSize: stageTitleSize, weight: .semibold)

    /// The width the stages need side by side with every name whole on one line: as many equal cells as `titles`,
    /// each as wide as the widest name with its symbol and padding.
    public static func stripWidth(titles: [String]) -> CGFloat {
        guard !titles.isEmpty else { return 0 }
        let widest = titles.map { ceil(($0 as NSString).size(withAttributes: [.font: stageNameFont]).width) }.max() ?? 0
        let cell = stageLeading + stageSymbolWidth + stageSymbolGap + widest + stageTrailing
        return cell * CGFloat(titles.count) + stageSpacing * CGFloat(titles.count - 1)
    }

    /// One cell's least width with its name (and symbol) and its line each whole on one line.
    public static func cellWidth(title: String, line: String) -> CGFloat {
        // The caption style at the weight an emphasized line takes, so its widest form fits.
        let caption = DesignTokens.TypeStyle.caption.nsFont
        let semibold = caption.fontDescriptor.addingAttributes([.traits: [NSFontDescriptor.TraitKey.weight: NSFont.Weight.semibold]])
        let lineFont = NSFont(descriptor: semibold, size: caption.pointSize) ?? caption
        let name = stageSymbolWidth + stageSymbolGap + ceil((title as NSString).size(withAttributes: [.font: stageNameFont]).width)
        let words = ceil((line as NSString).size(withAttributes: [.font: lineFont]).width)
        return stageLeading + max(name, words) + stageTrailing
    }

    /// The width cells as wide as their own name and line need side by side.
    public static func contentStripWidth(stages: [(title: String, line: String)]) -> CGFloat {
        guard !stages.isEmpty else { return 0 }
        return stages.map { cellWidth(title: $0.title, line: $0.line) }.reduce(0, +) + stageSpacing * CGFloat(stages.count - 1)
    }
}

private struct StageCell: View {
    let stage: LifecycleModel.Stage
    let corners: RectangleCornerRadii
    /// One row of a stacked strip: the name and the line side by side under the bar.
    let stacked: Bool

    /// The stage the ticket is in, worked in or held: its tile is tinted in its status colour, so a paused ticket shows
    /// where it stopped in the paused colour, never the working one.
    private var current: Bool { stage.state == .current || stage.state == .paused }
    /// Its line says it in its status colour, semibold: the stage it is in, or the one that sent it back.
    private var emphasized: Bool { current || stage.state == .sentBack }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.s1 + 2) {
            StageBar(state: stage.state, status: stage.status)
            if stacked {
                HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Space.s3) {
                    name
                    Spacer(minLength: 0)
                    line.multilineTextAlignment(.trailing)
                }
            } else {
                name
                line
            }
        }
        .padding(EdgeInsets(top: DesignTokens.Space.s2, leading: LifecycleSection.stageLeading, bottom: DesignTokens.Space.s2, trailing: LifecycleSection.stageTrailing))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            UnevenRoundedRectangle(cornerRadii: corners, style: .continuous)
                .fill(current ? stage.status.tint.opacity(0.12) : DesignTokens.Surface.raised.color.opacity(0.6))
        )
        .overlay(
            UnevenRoundedRectangle(cornerRadii: corners, style: .continuous)
                .strokeBorder(current ? stage.status.tint.opacity(0.3) : .clear)
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(stage.accessibilityLabel)
    }

    /// The symbol and the name with its visits, always on one line.
    private var name: some View {
        HStack(alignment: .firstTextBaseline, spacing: LifecycleSection.stageSymbolGap) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(stage.state == .notYet || stage.state == .skipped ? AnyShapeStyle(.tertiary) : AnyShapeStyle(stage.status.tint))
                .accessibilityHidden(true)
            Text(stage.title)
                .font(.system(size: LifecycleSection.stageTitleSize, weight: .semibold))
                .foregroundStyle(stage.state == .skipped ? AnyShapeStyle(.tertiary) : stage.state == .notYet ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                .lineLimit(1)
                .fixedSize()
        }
    }

    /// The state and time.
    private var line: some View {
        Text(stage.line)
            .font(DesignTokens.TypeStyle.caption.font)
            .fontWeight(emphasized ? .semibold : .regular)
            .foregroundStyle(emphasized ? AnyShapeStyle(stage.status.tint) : AnyShapeStyle(.secondary))
            .monospacedDigit()
            .fixedSize(horizontal: false, vertical: true)
    }

    private var symbol: String {
        if let symbol = stage.symbol { return symbol }
        return switch stage.state {
        case .current: "circle.dotted.circle"
        case .paused: "pause.circle"
        case .sentBack: "arrow.uturn.backward.circle.fill"
        case .passed: "checkmark.circle.fill"
        case .skipped: "chevron.right"
        case .notYet: "clock"
        }
    }
}

/// A stage's bar: full in the done colour once passed, full in its colour when it sent the ticket back, partly filled
/// while current, dashed in its colour while paused, a dashed outline when skipped, empty ahead.
private struct StageBar: View {
    let state: TicketLifecycle.StageState
    let status: DesignTokens.Status

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                if state == .skipped {
                    Capsule().strokeBorder(.tertiary, style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                } else {
                    Capsule().fill(DesignTokens.Surface.raised.color)
                }
                switch state {
                case .passed, .sentBack: Capsule().fill(status.tint)
                case .current: Capsule().fill(status.tint).frame(width: proxy.size.width * 0.55)
                case .paused:
                    Path { path in
                        path.move(to: CGPoint(x: 0, y: proxy.size.height / 2))
                        path.addLine(to: CGPoint(x: proxy.size.width, y: proxy.size.height / 2))
                    }
                    .stroke(status.tint, style: StrokeStyle(lineWidth: proxy.size.height, dash: [6, 3]))
                case .skipped, .notYet: EmptyView()
                }
            }
            .clipShape(Capsule())
        }
        .frame(height: 4)
        .accessibilityHidden(true)
    }
}

/// One bar for the ticket's tokens: the stages fill its cap from the left in their landing order, the rest stays
/// empty, a legend carries the numbers and a note says what the cap means now.
struct TokenBarView: View {
    let bar: LifecycleModel.TokenBar
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var levelTint: Color? {
        guard bar.cap != nil else { return nil }
        return switch bar.level {
        case .normal: nil
        case .near: DesignTokens.Status.you.tint
        case .atLimit: DesignTokens.Status.problem.tint
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.s2) {
            HStack(alignment: .firstTextBaseline) {
                Text(LifecycleModel.tokensTitle)
                    .font(DesignTokens.TypeStyle.secondary.font)
                    .foregroundStyle(.secondary)
                Spacer(minLength: DesignTokens.Space.s3)
                Text(bar.value)
                    .font(DesignTokens.TypeStyle.secondary.font)
                    .foregroundStyle(levelTint.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.primary))
                    .fontWeight(levelTint == nil ? .regular : .semibold)
                    .monospacedDigit()
                    .contentTransition(.numericText())
            }
            track
            legend
            if let note = bar.note {
                Text(note)
                    .font(DesignTokens.TypeStyle.secondary.font)
                    .foregroundStyle(levelTint.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.secondary))
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(bar.accessibilityLabel)
    }

    private var track: some View {
        GeometryReader { proxy in
            let filled = bar.segments.filter { $0.tokens > 0 }
            let scale = Double(max(bar.scale, 1))
            let gaps = CGFloat(max(filled.count - (bar.total < bar.scale ? 0 : 1), 0)) * 3
            let width = max(proxy.size.width - gaps, 0)
            HStack(spacing: 3) {
                ForEach(filled) { segment in
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(segment.color)
                        .frame(width: max(width * Double(segment.tokens) / scale, 3))
                }
                if bar.total < bar.scale || filled.isEmpty {
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(DesignTokens.Surface.raised.color)
                        .overlay(
                            RoundedRectangle(cornerRadius: 3, style: .continuous)
                                .strokeBorder(levelTint?.opacity(0.6) ?? DesignTokens.Surface.separator.color)
                        )
                }
            }
            .clipShape(Capsule())
            .animation(.motion(.fold, reduceMotion: reduceMotion), value: bar)
        }
        .frame(height: 12)
    }

    private var legend: some View {
        HStack(spacing: DesignTokens.Space.s4) {
            ForEach(bar.segments) { segment in
                HStack(spacing: 6) {
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(segment.color)
                        .frame(width: 8, height: 8)
                    Text(segment.name)
                        .foregroundStyle(.secondary)
                    Text(segment.value)
                        .foregroundStyle(.primary)
                        .monospacedDigit()
                }
                .font(DesignTokens.TypeStyle.secondary.font)
                .fixedSize()
            }
        }
    }
}

// MARK: - The Phase path

/// The phases a ticket went through, in the order it first entered each: its name with ×n when it entered more than
/// once, how long it spent there and when each move into it happened; the phase it is in now carries its status tint.
/// `compact` keeps the names and counts only, for a board row's preview.
public struct PhasePath: View {
    let model: PhasePathModel
    let compact: Bool

    public init(model: PhasePathModel, compact: Bool = false) {
        self.model = model
        self.compact = compact
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: compact ? DesignTokens.Space.s1 : DesignTokens.Space.s2) {
            FlowLayout(spacing: compact ? 4 : 6, lineSpacing: compact ? 4 : 6) {
                ForEach(Array(model.phases.enumerated()), id: \.element.id) { index, phase in
                    HStack(spacing: compact ? 4 : 6) {
                        if index > 0 {
                            Image(systemName: "chevron.right")
                                .font(.system(size: compact ? 8 : 9, weight: .semibold))
                                .foregroundStyle(.tertiary)
                                .accessibilityHidden(true)
                        }
                        PhaseChip(phase: phase, compact: compact)
                    }
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(model.accessibilityLabel)
            Text(model.summary)
                .font(compact ? DesignTokens.TypeStyle.caption.font : DesignTokens.TypeStyle.secondary.font)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
    }
}

private struct PhaseChip: View {
    let phase: PhasePathModel.Phase
    let compact: Bool

    private var current: Bool { phase.state == .current }

    private var cornerRadius: CGFloat { compact ? 6 : DesignTokens.Radius.row - 2 }
    private var nameFont: Font { .system(size: compact ? 11 : 12, weight: current ? .semibold : .medium) }
    private var nameStyle: AnyShapeStyle { current ? AnyShapeStyle(phase.status.tint) : AnyShapeStyle(.primary) }
    private var chipFill: Color { current ? phase.status.tint.opacity(0.14) : DesignTokens.Surface.raised.color }
    private var chipStroke: Color { current ? phase.status.tint.opacity(0.45) : .clear }
    private var horizontalPadding: CGFloat { compact ? 6 : DesignTokens.Space.s2 }
    private var verticalPadding: CGFloat { compact ? 2 : DesignTokens.Space.s1 + 1 }
    private var helpText: String { phase.entered.isEmpty ? "" : "Entered " + phase.entered.joined(separator: ", ") }

    private var titleRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: 3) {
            Text(phase.name)
                .font(nameFont)
                .foregroundStyle(nameStyle)
            if let count = phase.countLabel {
                Text(count)
                    .font(.system(size: compact ? 10 : 11, weight: .semibold))
                    .foregroundStyle(DesignTokens.Status.you.tint)
                    .monospacedDigit()
            }
        }
        .lineLimit(1)
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 1) {
            titleRow
            if !compact, let meta = meta {
                Text(meta)
                    .font(DesignTokens.TypeStyle.caption.font)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
            }
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return content
            .fixedSize()
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, verticalPadding)
            .background(shape.fill(chipFill))
            .overlay(shape.strokeBorder(chipStroke))
            .help(helpText)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(phase.accessibilityLabel)
    }

    /// "16:02 · 29 min": when it was last entered and how long it spent there in all.
    private var meta: String? {
        let parts = [phase.entered.last, phase.time].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// Lays its children out left to right, wrapping onto a new line when the next one doesn't fit.
struct FlowLayout: Layout {
    var spacing: CGFloat
    var lineSpacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width ?? .infinity, subviews: subviews)
        let width = rows.map(\.width).max() ?? 0
        let height = rows.map(\.height).reduce(0, +) + lineSpacing * CGFloat(max(rows.count - 1, 0))
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(width: bounds.width, subviews: subviews) {
            var x = bounds.minX
            for index in row.indices {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: y + (row.height - size.height) / 2), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + lineSpacing
        }
    }

    private struct Row {
        var indices: [Int] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var row = Row()
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            let next = row.indices.isEmpty ? size.width : row.width + spacing + size.width
            if !row.indices.isEmpty, next > width {
                rows.append(row)
                row = Row()
            }
            row.width = row.indices.isEmpty ? size.width : row.width + spacing + size.width
            row.height = max(row.height, size.height)
            row.indices.append(index)
        }
        if !row.indices.isEmpty { rows.append(row) }
        return rows
    }
}

/// The Lifecycle card draws again only when its model changed (TP-1480).
extension LifecycleSection: Equatable {
    nonisolated public static func == (lhs: LifecycleSection, rhs: LifecycleSection) -> Bool { lhs.model == rhs.model }
}

extension LifecycleModel.Segment {
    /// The segment's colour: its chart series, or the accent for the Conductor's.
    var color: Color { series?.color ?? DesignTokens.ColorToken.accent.color }
}
