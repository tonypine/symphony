import SwiftUI
import SymphonyBarCore

// The catalog's List card (`components/list-card`, `.list-card`; TP-1530): one thing in the list beside its page,
// such as a provider in Factory › Providers.

/// What a List card says: its name, the one fact the Director compares across the list (none is drawn when empty),
/// and where it stands, a Status dot (live when something is working) and the short form of the page's Situation line.
public struct ListCardContent: Equatable {
    public var title: String
    public var fact: String?
    public var status: DesignTokens.Status
    public var statusLine: String
    public var live: Bool

    public init(title: String, fact: String? = nil, status: DesignTokens.Status, statusLine: String, live: Bool = false) {
        self.title = title
        self.fact = fact
        self.status = status
        self.statusLine = statusLine
        self.live = live
    }

    /// The fact drawn: none when it is empty.
    var shownFact: String? { fact.flatMap { $0.isEmpty ? nil : $0 } }

    /// What VoiceOver reads: "Anthropic, 62 % of the week, 3 working".
    public var spoken: String { [title, shownFact, statusLine].compactMap { $0 }.joined(separator: ", ") }
}

/// One state of a List card: the card surface at the first elevation; under the pointer it lifts a point onto the
/// second; selected it carries the accent edge and its tint ring, grey while the window is not focused
/// (`windowFocused`); keyboard focus draws the focus ring.
public struct ListCardFace: View {
    public var componentName = "list-card-face"

    let content: ListCardContent
    let state: DesignTokens.Interaction
    let windowFocused: Bool
    let reduceMotion: Bool
    let wraps: Bool

    /// `wraps`: the title and the status line wrap in place of being cut, and the card fills the height its grid row
    /// gives it (the Infrastructure section's host cards, whose line is long).
    public init(
        _ content: ListCardContent, state: DesignTokens.Interaction = .rest, windowFocused: Bool = true, reduceMotion: Bool, wraps: Bool = false
    ) {
        self.content = content
        self.state = state
        self.windowFocused = windowFocused
        self.reduceMotion = reduceMotion
        self.wraps = wraps
    }

    public var body: some View { componentBody.componentIdentifier(componentName) }

    @ViewBuilder private var componentBody: some View {
        let card = DesignTokens.ListCard.self
        let shape = RoundedRectangle(cornerRadius: card.radius, style: .continuous)
        let raised = state.hovered && !state.disabled
        VStack(alignment: .leading, spacing: card.gap) {
            HStack(alignment: .firstTextBaseline, spacing: card.topGap) {
                Text(content.title)
                    .textStyle(.rowTitle)
                    .monospacedDigit()
                    .foregroundStyle(DesignTokens.TextColor.primary.color)
                    .lineLimit(wraps ? nil : 1)
                    .fixedSize(horizontal: false, vertical: wraps)
                Spacer(minLength: 0)
                if let fact = content.shownFact {
                    Text(fact)
                        .textStyle(.secondary)
                        .monospacedDigit()
                        .foregroundStyle(DesignTokens.TextColor.secondary.color)
                        .lineLimit(1)
                        .fixedSize()
                }
            }
            HStack(spacing: card.dotGap) {
                StatusDot(content.status, diameter: card.dot, live: content.live)
                Text(content.statusLine)
                    .textStyle(.secondary)
                    .foregroundStyle(DesignTokens.TextColor.secondary.color)
                    .lineLimit(wraps ? nil : 1)
                    .fixedSize(horizontal: false, vertical: wraps)
            }
        }
        .padding(.vertical, card.verticalPadding)
        .padding(.horizontal, card.horizontalPadding)
        .frame(maxWidth: .infinity, maxHeight: wraps ? .infinity : nil, alignment: .topLeading)
        .background(DesignTokens.Surface.content.color, in: shape)
        .edgeHighlight(shape)
        .elevation(raised ? .level2 : .level1, in: shape)
        .overlay {
            if state.showsSelectionRing {
                shape.strokeBorder((windowFocused ? DesignTokens.ColorToken.accent : DesignTokens.Surface.strong).color, lineWidth: card.ringWidth)
                    .allowsHitTesting(false)
            }
        }
        .overlay {
            if state.showsSelectionRing, windowFocused {
                shape.inset(by: -card.tintWidth / 2).stroke(DesignTokens.ColorToken.accentTint.color, lineWidth: card.tintWidth)
                    .allowsHitTesting(false)
            }
        }
        .focusRing(state.showsFocusRing, shape)
        .offset(y: -DesignTokens.Motion.lift(hovered: raised, reduceMotion: reduceMotion))
        .animation(.motion(.lift, reduceMotion: reduceMotion), value: state)
        .animation(.motion(.lift, reduceMotion: reduceMotion), value: windowFocused)
    }
}

extension ListCardFace: NamedComponent {}

/// The catalog's List card: one thing in the list beside its page, its name, one fact and where it stands. A click
/// picks it (`action`); the list it sits in is a listbox whose arrows move the selection, and the page follows it.
/// VoiceOver reads its name, its fact and its status line, and whether it is selected.
public struct ListCard: View {
    public var componentName = "list-card"

    let content: ListCardContent
    let selected: Bool
    let wraps: Bool
    let action: () -> Void

    public init(_ content: ListCardContent, selected: Bool = false, wraps: Bool = false, action: @escaping () -> Void) {
        self.content = content
        self.selected = selected
        self.wraps = wraps
        self.action = action
    }

    public var body: some View { componentBody.componentIdentifier(componentName) }

    @ViewBuilder private var componentBody: some View {
        Button(action: action) { Text(content.title) }
            .buttonStyle(ListCardStyle(content: content, selected: selected, wraps: wraps))
            .focusEffectDisabled()
            .modifier(ReportsKeyboardFocus())
            .accessibilityLabel(content.spoken)
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

extension ListCard: NamedComponent {}

/// The live card: the pointer, keyboard focus, and whether its window is the key one.
private struct ListCardStyle: ButtonStyle {
    let content: ListCardContent
    let selected: Bool
    let wraps: Bool

    func makeBody(configuration _: Configuration) -> some View {
        Face(content: content, selected: selected, wraps: wraps)
    }

    private struct Face: View {
        let content: ListCardContent
        let selected: Bool
        let wraps: Bool
        @State private var hovered = false
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.buttonKeyboardFocus) private var keyboardFocus
        @Environment(\.appearsActive) private var appearsActive
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            ListCardFace(
                content,
                state: DesignTokens.Interaction(hovered: hovered, selected: selected, focused: keyboardFocus, disabled: !isEnabled),
                windowFocused: appearsActive, reduceMotion: reduceMotion, wraps: wraps
            )
            .contentShape(RoundedRectangle(cornerRadius: DesignTokens.ListCard.radius, style: .continuous))
            .onHover { hovered = $0 }
            .buttonPointer(enabled: isEnabled)
        }
    }
}

