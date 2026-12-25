import SwiftUI
import SymphonyBarCore

/// A day of what something used, as large as the room it gets: its title, what it uses now, the day's highest, and the
/// line, which says the reading under the pointer. `UsageLine` is the one that fits in a table's cell.
struct UsageChart: View {
    let title: String
    let usage: RepoInfrastructure.ServiceRow.Usage
    /// What it is of, for VoiceOver and a still picture: "site CPU".
    let name: String
    var showsHighest = true
    var headHeight = DesignTokens.RepoInfrastructure.chartHeadHeight

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.s2) {
            HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Space.s2) {
                CellText(title, quiet: true)
                if let now = usage.nowText {
                    Text(now).textStyle(.heading).monospacedDigit().foregroundStyle(DesignTokens.TextColor.primary.color)
                }
                Spacer(minLength: 0)
                if showsHighest { CellText("Max \(usage.highestText)", quiet: true) }
            }
            .lineLimit(1)
            .frame(minHeight: headHeight)
            UsagePlot(usage: usage, name: name)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(name), \(usage.peakHelp)")
        .accessibilityValue(usage.nowText ?? "")
    }
}

private struct UsagePlot: View {
    let usage: RepoInfrastructure.ServiceRow.Usage
    let name: String
    @State private var pointer: Double?
    @Environment(\.repoInfrastructureStill) private var still

    var body: some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        GeometryReader { proxy in
            let size = proxy.size
            UsageDrawing(line: usage.line, stroke: tokens.chartStroke)
                .overlay(alignment: .bottom) { HairlineDivider() }
                .overlay(alignment: .topLeading) {
                    if let reading { mark(reading, in: size) }
                }
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    if case let .active(place) = phase, size.width > 0 { pointer = place.x / size.width } else { pointer = nil }
                }
        }
        .frame(minHeight: tokens.chartHeight)
    }

    private var reading: RepoInfrastructure.ServiceRow.Reading? {
        (still.hoveredChart?.name == name ? still.hoveredChart?.x : pointer).flatMap(usage.reading)
    }

    /// The reading under the pointer: a hairline, a dot on the line, and its words on the side that has room.
    private func mark(_ reading: RepoInfrastructure.ServiceRow.Reading, in size: CGSize) -> some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        let shape = RoundedRectangle(cornerRadius: tokens.tagRadius, style: .continuous)
        let x = reading.x * size.width
        let left = reading.x > 0.5
        return ZStack(alignment: .topLeading) {
            Rectangle().fill(DesignTokens.TextColor.secondary.color).frame(width: HairlineDivider.thickness, height: size.height).offset(x: x)
            Circle()
                .fill(DesignTokens.ColorToken.statusWorking.color)
                .frame(width: tokens.chartDot, height: tokens.chartDot)
                .offset(x: x - tokens.chartDot / 2, y: UsageDrawing.height(of: reading.y, in: size.height) - tokens.chartDot / 2)
            HStack(spacing: DesignTokens.Space.s2) {
                Text(reading.value).fontWeight(.semibold).foregroundStyle(DesignTokens.TextColor.primary.color)
                Text(reading.time).foregroundStyle(DesignTokens.TextColor.secondary.color)
            }
            .lineStyle(.secondary)
            .monospacedDigit()
            .fixedSize()
            .padding(.horizontal, tokens.tagPadding)
            .frame(height: tokens.tagHeight)
            .background(shape.fill(DesignTokens.Surface.raised.color))
            .edgeHighlight(shape)
            .elevation(.level2, in: shape)
            .frame(width: max(0, left ? x - DesignTokens.Space.s2 : size.width - x - DesignTokens.Space.s2), alignment: left ? .trailing : .leading)
            .offset(x: left ? 0 : x + DesignTokens.Space.s2)
        }
        .allowsHitTesting(false)
    }
}

/// A line over its area, from the left to the right and from the bottom to the top, each from 0 to 1.
struct UsageDrawing: View {
    let line: [(x: Double, y: Double)]
    let stroke: Double

    /// How far from the top a value stands.
    static func height(of y: Double, in height: Double) -> Double {
        let tokens = DesignTokens.RepoInfrastructure.self
        return height - tokens.lineBottom - y * (height - tokens.lineTop - tokens.lineBottom)
    }

    var body: some View {
        Canvas { context, size in
            let points = line.map { CGPoint(x: $0.x * size.width, y: Self.height(of: $0.y, in: size.height)) }
            guard let first = points.first, let last = points.last else { return }
            var path = Path()
            path.addLines(points)
            var area = path
            area.addLine(to: CGPoint(x: last.x, y: size.height))
            area.addLine(to: CGPoint(x: first.x, y: size.height))
            area.closeSubpath()
            context.fill(area, with: .color(DesignTokens.ColorToken.tintWorking.color))
            context.stroke(path, with: .color(DesignTokens.ColorToken.statusWorking.color), style: StrokeStyle(lineWidth: stroke, lineJoin: .round))
        }
    }
}
