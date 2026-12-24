import SwiftUI
import SymphonyBarCore

// A host's name with the icon of its system before it (`HostLabel`): the one way the app names a host.

/// The mark of a system: the apple, Windows' four panes or the penguin, in the secondary colour, as tall as text of
/// `textSize` beside it.
struct HostSystemIcon: View {
    let system: HostSystem
    let textSize: Double
    @Environment(\.rowOnAccent) private var onAccent

    init(_ system: HostSystem, textSize: Double = DesignTokens.TypeStyle.body.size) {
        self.system = system
        self.textSize = textSize
    }

    var body: some View {
        let side = textSize * DesignTokens.HostLabel.iconScale * DesignTokens.TypeStyle.textScale
        mark
            .frame(width: side, height: side)
            .foregroundStyle(Row<EmptyView>.secondaryColor(onAccent: onAccent))
            .accessibilityElement()
            .accessibilityAddTraits(.isImage)
            .accessibilityLabel(system.word)
    }

    @ViewBuilder private var mark: some View {
        switch system {
        case .macos: Image(systemName: "apple.logo").resizable().scaledToFit()
        case .windows: WindowsPanes().fill()
        case .linux: LinuxPenguin().fill(style: FillStyle(eoFill: true))
        }
    }
}

/// A host's system icon, its name, and its machine's in the secondary colour when another host has the same name.
/// With no room for both, a long name is cut before a short machine's: the machine's is what tells the two apart.
public struct HostLabelView: View {
    public var componentName = "host-label"

    let label: HostLabel
    let style: DesignTokens.TypeStyle
    /// False beside text set with `lineStyle`, which has no line height either: their middles are then level.
    let setsLineHeight: Bool
    @Environment(\.rowOnAccent) private var onAccent

    public init(_ label: HostLabel, style: DesignTokens.TypeStyle = .body, setsLineHeight: Bool = true) {
        self.label = label
        self.style = style
        self.setsLineHeight = setsLineHeight
    }

    /// The width the icon and its gap take before a name in `style`, for a column measured by its words.
    static func iconExtra(_ style: DesignTokens.TypeStyle) -> Double {
        style.size * DesignTokens.HostLabel.iconScale * DesignTokens.TypeStyle.textScale + DesignTokens.HostLabel.gap
    }

    public var body: some View { componentBody.componentElement(named: componentName) }

    @ViewBuilder private var componentBody: some View {
        // The icon is centred on the name's capitals.
        HStack(alignment: .capCenter, spacing: DesignTokens.HostLabel.gap) {
            if let system = label.system { HostSystemIcon(system, textSize: style.size) }
            styled(label.name)
                .foregroundStyle((onAccent ? DesignTokens.TextColor.onAccent : DesignTokens.TextColor.primary).color)
                .capCentered(style)
            if let machine = label.machine {
                styled(machine)
                    .fontWeight(.regular)
                    .foregroundStyle(Row<EmptyView>.secondaryColor(onAccent: onAccent))
                    .capCentered(style)
            }
        }
        .lineLimit(1)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func styled(_ text: String) -> some View {
        if setsLineHeight { Text(text).textStyle(style) } else { Text(text).lineStyle(style) }
    }
}

extension HostLabelView: NamedComponent {}

extension View {
    /// Marks the capitals of this text, in `style`, as what an icon beside it is centred on (`VerticalAlignment.capCenter`).
    func capCentered(_ style: DesignTokens.TypeStyle) -> some View {
        alignmentGuide(.capCenter) { $0[.firstTextBaseline] - style.nsFont.capHeight / 2 }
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
        // They fill the box as the apple and the penguin do.
        let scale = min(rect.width, rect.height) / 13
        var path = Path()
        for pane in Self.panes {
            path.addLines(pane.map { CGPoint(x: rect.midX + ($0.x - 8) * scale, y: rect.midY + ($0.y - 8) * scale) })
            path.closeSubpath()
        }
        return path
    }
}

/// Linux's penguin, sitting: SF Symbols has none. Its belly, its eyes and its beak are holes (`eoFill`).
struct LinuxPenguin: Shape {
    func path(in rect: CGRect) -> Path {
        let scale = min(rect.width, rect.height) / 16
        let origin = CGPoint(x: rect.midX - 8 * scale, y: rect.midY - 8 * scale)
        let point = { (x: Double, y: Double) in CGPoint(x: origin.x + x * scale, y: origin.y + y * scale) }
        let ellipse = { (x: Double, y: Double, width: Double, height: Double) in
            CGRect(origin: point(x - width / 2, y - height / 2), size: CGSize(width: width * scale, height: height * scale))
        }
        var path = Path()
        // The head and the body, down to between the feet and up the other side.
        path.move(to: point(8, 0.8))
        path.addCurve(to: point(11, 4.2), control1: point(10, 0.8), control2: point(11, 2.2))
        path.addCurve(to: point(12.8, 9), control1: point(11, 6), control2: point(12.3, 7))
        path.addCurve(to: point(14.6, 13.6), control1: point(13.2, 10.8), control2: point(14.8, 12.4))
        path.addCurve(to: point(9.8, 14.6), control1: point(14.3, 15.4), control2: point(11, 15.6))
        path.addLine(to: point(6.2, 14.6))
        path.addCurve(to: point(1.4, 13.6), control1: point(5, 15.6), control2: point(1.7, 15.4))
        path.addCurve(to: point(3.2, 9), control1: point(1.2, 12.4), control2: point(2.8, 10.8))
        path.addCurve(to: point(5, 4.2), control1: point(3.7, 7), control2: point(5, 6))
        path.addCurve(to: point(8, 0.8), control1: point(5, 2.2), control2: point(6, 0.8))
        path.closeSubpath()
        path.addEllipse(in: ellipse(8, 10.2, 5, 6.2))
        path.addEllipse(in: ellipse(6.9, 3.7, 1.1, 1.4))
        path.addEllipse(in: ellipse(9.1, 3.7, 1.1, 1.4))
        return path
    }
}
