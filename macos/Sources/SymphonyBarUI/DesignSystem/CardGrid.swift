import SwiftUI
import SymphonyBarCore

/// Cards in rows (`repeat(auto-fit, minmax(min, 1fr))`): as many columns as fit cells `minWidth` wide, the columns
/// sharing the width, and every cell of a row as tall as the row's tallest, so the bottom edges line up.
struct CardGrid: Layout {
    var minWidth: Double
    var spacing: Double

    /// How many columns for `cells` cells, and how wide each, in `width`.
    func columns(_ width: Double, cells: Int) -> (count: Int, width: Double) {
        let fitting = max(1, ((width + spacing) / (minWidth + spacing)).rounded(.down))
        let count = fitting < Double(cells) ? Int(fitting) : max(1, cells)
        return (count, max(0, (width - spacing * Double(count - 1)) / Double(count)))
    }

    private func rows(_ subviews: Subviews, width: Double) -> (columns: (count: Int, width: Double), heights: [Double]) {
        let columns = columns(width, cells: subviews.count)
        let heights = stride(from: 0, to: subviews.count, by: columns.count).map { start in
            subviews[start ..< min(start + columns.count, subviews.count)]
                .map { Double($0.sizeThatFits(ProposedViewSize(width: columns.width, height: nil)).height) }
                .max() ?? 0
        }
        return (columns, heights)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        let width = proposal.width.map(Double.init).flatMap { $0.isFinite ? $0 : nil } ?? (minWidth * 2 + spacing)
        let heights = rows(subviews, width: width).heights
        return CGSize(width: width, height: heights.reduce(0, +) + spacing * Double(max(0, heights.count - 1)))
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        let (columns, heights) = rows(subviews, width: Double(bounds.width))
        var y = Double(bounds.minY)
        for (row, height) in heights.enumerated() {
            for (column, index) in (row * columns.count ..< min((row + 1) * columns.count, subviews.count)).enumerated() {
                let x = Double(bounds.minX) + Double(column) * (columns.width + spacing)
                subviews[index].place(at: CGPoint(x: x, y: y), anchor: .topLeading, proposal: ProposedViewSize(width: columns.width, height: height))
            }
            y += height + spacing
        }
    }
}

/// Small things in a line against the trailing edge, in more lines when they don't fit one.
struct TrailingFlow: Layout {
    var spacing: Double

    private func lines(_ subviews: Subviews, width: Double) -> [[(index: Int, size: CGSize)]] {
        var lines: [[(index: Int, size: CGSize)]] = []
        var taken = 0.0
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            if lines.isEmpty || taken + spacing + size.width > width {
                lines.append([(index, size)])
                taken = size.width
            } else {
                lines[lines.count - 1].append((index, size))
                taken += spacing + size.width
            }
        }
        return lines
    }

    private func width(of line: [(index: Int, size: CGSize)]) -> Double {
        line.reduce(0) { $0 + $1.size.width } + spacing * Double(max(0, line.count - 1))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        let lines = lines(subviews, width: proposal.width ?? .infinity)
        let height = lines.reduce(0) { $0 + ($1.map(\.size.height).max() ?? 0) } + spacing * Double(max(0, lines.count - 1))
        return CGSize(width: lines.map(width(of:)).max() ?? 0, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        var y = bounds.minY
        for line in lines(subviews, width: bounds.width) {
            var x = bounds.maxX - width(of: line)
            for (index, size) in line {
                subviews[index].place(at: CGPoint(x: x, y: y), anchor: .topLeading, proposal: .unspecified)
                x += size.width + spacing
            }
            y += (line.map(\.size.height).max() ?? 0) + spacing
        }
    }
}

/// Windows' four panes, seen a little from the side: SF Symbols has none.
struct WindowsPanes: Shape {
    /// Each pane's corners in a 16 point square.
    private static let panes: [[CGPoint]] = [
        [CGPoint(x: 2, y: 3.6), CGPoint(x: 7.3, y: 2.9), CGPoint(x: 7.3, y: 7.6), CGPoint(x: 2, y: 7.6)],
        [CGPoint(x: 8, y: 2.8), CGPoint(x: 14, y: 2), CGPoint(x: 14, y: 7.6), CGPoint(x: 8, y: 7.6)],
        [CGPoint(x: 2, y: 8.3), CGPoint(x: 7.3, y: 8.3), CGPoint(x: 7.3, y: 13), CGPoint(x: 2, y: 12.3)],
        [CGPoint(x: 8, y: 8.3), CGPoint(x: 14, y: 8.3), CGPoint(x: 14, y: 14), CGPoint(x: 8, y: 13.2)],
    ]

    func path(in rect: CGRect) -> Path {
        let scale = min(rect.width, rect.height) / 16
        var path = Path()
        for pane in Self.panes {
            path.addLines(pane.map { CGPoint(x: rect.minX + $0.x * scale, y: rect.minY + $0.y * scale) })
            path.closeSubpath()
        }
        return path
    }
}
