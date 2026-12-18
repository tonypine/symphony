import SwiftUI
import SymphonyBarCore

// A table of a few rows on a card: its header, and rows with a hairline between them, whose cells hold controls, lines
// and menus. `DataTable` is the list one: long, sorted, banded, one line of text a cell.

/// Cells side by side in the widths of `columns`, with the room a cell keeps at its sides, as tall as the tallest.
struct ColumnsLayout: Layout {
    let columns: [DesignTokens.RepoInfrastructure.Column]
    let minHeight: Double

    /// Each cell's leading edge and width, inside its padding.
    private func cells(in width: Double) -> [(x: Double, width: Double)] {
        let tokens = DesignTokens.RepoInfrastructure.self
        var x = 0.0
        return DesignTokens.RepoInfrastructure.Column.widths(columns, in: width).enumerated().map { index, column in
            let leading = index == 0 ? tokens.leadingPadding : tokens.cellPadding
            let trailing = index == columns.count - 1 ? tokens.trailingPadding : tokens.cellPadding
            defer { x += column }
            return (x + leading, max(0, column - leading - trailing))
        }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        let width = proposal.replacingUnspecifiedDimensions(by: CGSize(width: DesignTokens.RepoInfrastructure.pageMaxWidth, height: 0)).width
        let tallest = zip(subviews, cells(in: width)).map { $0.sizeThatFits(ProposedViewSize(width: $1.width, height: nil)).height }.max() ?? 0
        return CGSize(width: width, height: max(minHeight, tallest))
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        for (subview, cell) in zip(subviews, cells(in: bounds.width)) {
            subview.place(
                at: CGPoint(x: bounds.minX + cell.x, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(width: cell.width, height: nil)
            )
        }
    }
}

struct ColumnsRow<Cells: View>: View {
    let columns: [DesignTokens.RepoInfrastructure.Column]
    @ViewBuilder let cells: Cells

    var body: some View {
        ColumnsLayout(columns: columns, minHeight: DesignTokens.RepoInfrastructure.rowHeight) { cells }
    }
}

/// The hairline between two rows of a card: it takes no height, so each row keeps its own.
struct RowSeparator: View {
    var body: some View {
        HairlineDivider().padding(.bottom, -HairlineDivider.thickness).zIndex(1)
    }
}

struct ColumnsHeader: View {
    let titles: [String]
    let columns: [DesignTokens.RepoInfrastructure.Column]

    init(_ titles: [String], columns: [DesignTokens.RepoInfrastructure.Column]) {
        self.titles = titles
        self.columns = columns
    }

    var body: some View {
        ColumnsLayout(columns: columns, minHeight: DesignTokens.RepoInfrastructure.headerHeight) {
            ForEach(Array(titles.enumerated()), id: \.offset) { _, title in
                Text(title).lineStyle(.label).foregroundStyle(DesignTokens.TextColor.secondary.color).lineLimit(1)
            }
        }
        .overlay(alignment: .bottom) { HairlineDivider() }
        .accessibilityHidden(true)
    }
}

/// A cell's word: primary, or quiet.
struct CellText: View {
    let text: String
    var quiet = false

    init(_ text: String, quiet: Bool = false) {
        self.text = text
        self.quiet = quiet
    }

    var body: some View {
        Text(text)
            .lineStyle(.body)
            .monospacedDigit()
            .foregroundStyle((quiet ? DesignTokens.TextColor.secondary : DesignTokens.TextColor.primary).color)
            .lineLimit(1)
    }
}

/// What a row is of: its dot and its name.
struct DotName: View {
    let status: DesignTokens.Status
    let name: String

    var body: some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        HStack(spacing: tokens.dotGap) {
            StatusDot(status)
            Text(name)
                .font(DesignTokens.TypeStyle.font(size: DesignTokens.TypeStyle.body.size, weight: tokens.nameWeight))
                .foregroundStyle(DesignTokens.TextColor.primary.color)
                .lineLimit(1)
        }
    }
}

/// A step under way: a ring with a turning arc; still under Reduce Motion and in a picture.
struct SpinnerMark: View {
    @State private var turned = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.offscreenSnapshot) private var offscreenSnapshot

    var body: some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        let turns = !reduceMotion && !offscreenSnapshot
        Circle()
            .stroke(DesignTokens.ColorToken.tintWorking.color, lineWidth: tokens.spinnerStroke)
            .overlay {
                // The top quarter of the ring.
                Circle()
                    .trim(from: 0.625, to: 0.875)
                    .stroke(DesignTokens.ColorToken.statusWorking.color, lineWidth: tokens.spinnerStroke)
                    .rotationEffect(.degrees(turned ? 360 : 0))
            }
            .frame(width: tokens.spinner - tokens.spinnerStroke, height: tokens.spinner - tokens.spinnerStroke)
            .onAppear {
                guard turns else { return }
                withAnimation(.linear(duration: tokens.spinnerSeconds).repeatForever(autoreverses: false)) { turned = true }
            }
    }
}

extension View {
    /// Sets a text style on the one line of a row: its font and its tracking, without its line height, so the text's
    /// middle is the row's whatever styles stand beside it.
    func lineStyle(_ style: DesignTokens.TypeStyle) -> some View {
        font(style.font).tracking(CGFloat(style.tracking * style.scaledSize(by: DesignTokens.TypeStyle.textScale)))
    }
}
