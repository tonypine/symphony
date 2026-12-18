import SwiftUI
import SymphonyBarCore

// What is drawn over a page beside one of its controls, above whatever comes after it: the reason a control is off, in a
// bubble, and, in a still picture, an open menu (a live one is a panel of its own, `MenuPresenter`).

/// Where something floats beside its control.
public enum FloatingPlace: Equatable {
    /// Over it, their trailing edges in line.
    case overTrailing
    /// Under it, their leading or their trailing edges in line.
    case underLeading, underTrailing
}

struct FloatingItem {
    let anchor: Anchor<CGRect>
    let place: FloatingPlace
    let gap: Double
    let content: AnyView
}

private struct FloatingItemsKey: PreferenceKey {
    static let defaultValue: [FloatingItem] = []

    static func reduce(value: inout [FloatingItem], nextValue: () -> [FloatingItem]) { value += nextValue() }
}

extension View {
    /// Floats `content` beside this view while `shown`, in the nearest `floatingLayer()` around it.
    func floating<Content: View>(
        _ shown: Bool, _ place: FloatingPlace, gap: Double = DesignTokens.Menu.gap, @ViewBuilder content: () -> Content
    ) -> some View {
        let content = shown ? AnyView(content()) : nil
        return anchorPreference(key: FloatingItemsKey.self, value: .bounds) { anchor in
            content.map { [FloatingItem(anchor: anchor, place: place, gap: gap, content: $0)] } ?? []
        }
    }

    /// Draws what floats beside the controls inside, over them all.
    public func floatingLayer() -> some View {
        overlayPreferenceValue(FloatingItemsKey.self) { items in
            GeometryReader { geometry in
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    let control = geometry[item.anchor]
                    item.content
                        .fixedSize()
                        .alignmentGuide(.leading) { size in
                            item.place == .underLeading ? -control.minX : size.width - control.maxX
                        }
                        .alignmentGuide(.top) { size in
                            item.place == .overTrailing ? size.height + item.gap - control.minY : -(control.maxY + item.gap)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            }
        }
    }

    /// Turns the control off while `reason` is set, and says why in a bubble over it while the pointer or the keyboard
    /// is on it. `drawnShown` draws the bubble for a still picture.
    func reasonTip(_ reason: String?, drawnShown: Bool = false) -> some View {
        modifier(ReasonTip(reason: reason, drawnShown: drawnShown))
    }
}

private struct ReasonTip: ViewModifier {
    let reason: String?
    let drawnShown: Bool
    @State private var hovered = false
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        let tip = DesignTokens.ReasonTip.self
        content
            .disabled(reason != nil)
            .onHover { hovered = $0 }
            .notAllowedPointer(reason != nil)
            .focusable(reason != nil)
            .focusEffectDisabled()
            .focused($focused)
            .accessibilityHint(reason ?? "")
            .floating(reason != nil && (hovered || focused || drawnShown), .overTrailing, gap: tip.gap) {
                let shape = RoundedRectangle(cornerRadius: tip.radius, style: .continuous)
                Text(reason ?? "")
                    .textStyle(.secondary)
                    .foregroundStyle(DesignTokens.TextColor.primary.color)
                    .padding(.vertical, tip.vertical)
                    .padding(.horizontal, tip.horizontal)
                    .modifier(FloatingGlass(shape: shape, glass: tip.glass, elevation: tip.elevation))
                    .allowsHitTesting(false)
                    .accessibilityIdentifier(QAElementNames.reasonTip)
            }
    }
}

/// The glass of a menu or a bubble, opaque in a still picture as the menus are.
private struct FloatingGlass<S: Shape>: ViewModifier {
    let shape: S
    let glass: DesignTokens.Glass
    let elevation: DesignTokens.Elevation
    @Environment(\.offscreenSnapshot) private var offscreenSnapshot

    func body(content: Content) -> some View {
        content
            .background {
                if offscreenSnapshot {
                    shape.fill(glass.solid.color)
                } else {
                    Color.clear.glassBackground(glass, in: shape)
                }
            }
            .elevation(elevation, in: shape)
    }
}
