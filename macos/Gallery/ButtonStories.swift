// The catalog's Button, Icon button and Inline refusal stories (TP-1505), each drawn by the shared components under
// the id the catalog gives the story (`docs/design/catalog/stories.js`: its name, lower-cased, with dashes). Each story
// is a variation of its own (`button-primary-hover`); the Button adds three composed cells after its stories.
import SwiftUI
import SymphonyBarCore
import SymphonyBarUI

/// One catalog story: its component's id in the catalog's address, its own id, and the view.
struct ComponentStory {
    /// `button`, `icon-button`, `inline-refusal` (TP-1505), `badge`, `count-badge`, `status-dot` or `keyboard-hint`
    /// (TP-1506), `row` (TP-1507), `segmented-control`, `pop-up` or `menu-button` (TP-1508), or `text-field`,
    /// `search-field` or `text-area` (TP-1509), `table-header-and-row` (TP-1510), or `key-value-list` or
    /// `collapsible-card` (TP-1511), `hairline-divider` or `priority-mark` (TP-1485), or `searchable-pop-up`,
    /// `save-bar`, `list-card` or `progress-meter` (TP-1530), `reorderable-list` (TP-1531), `window-bar` or
    /// `breadcrumb` (TP-1496), or `control-bar` (TP-1497), or `sidebar` or `status-line` (TP-1498), or `toggle`,
    /// `number-field`, `time-field`, `settings-row`, `settings-group` or `section-list` (TP-1574), or `slot-card`,
    /// `slot-strip-line`, `checks-bar`, `token-line`, `slot-count` or `queue-row` (TP-1608), or `done-row` or
    /// `recently-done-head` (TP-1644).
    let component: String
    let id: String
    /// The catalog's component title, for the sheet.
    let title: String
    /// What the stage is drawn at, as designed; the sheet draws the view at the catalog's measured size.
    let width: CGFloat
    let height: CGFloat
    let draw: @MainActor () -> AnyView
    /// Where the sheet finds the story's reference when it is not the component's own story: its catalog address
    /// under `components/` and the element to measure.
    var reference: (address: String, selector: String)? = nil
}

/// Every component story the gallery draws, in its order: each is the variation `<component>-<id>`.
@MainActor
var allComponentStories: [ComponentStory] {
    componentStories + badgeStories + rowStories + menuStories + fieldStories + tableStories + foldStories + markStories
        + factoryStories + windowStories + sidebarStatusStories + controlBarStories + settingsStories + homeQueueStories
        + runConversationStories
}

/// The component stories' variation names, as `Gallery/component-variations.txt` lists them.
@MainActor
var componentVariationNames: [String] { allComponentStories.map { "\($0.component)-\($0.id)" } }

/// The catalog's glyph names as SF Symbols.
let catalogGlyphs = [
    "play": "play.fill", "stop": "stop.fill", "refresh": "arrow.clockwise", "pr": "arrow.triangle.pull", "plus": "plus",
    "undo": "arrow.uturn.backward", "inspector": "sidebar.right", "more": "ellipsis", "close": "xmark",
]

/// A button story: the face in a shown state, or the live button with its reason when it is disabled.
@MainActor
func buttonStory(
    _ label: String, kind: ButtonKind = .primary, size: DesignTokens.Control = .medium, glyph: String? = nil,
    state: DesignTokens.Interaction = .rest, reason: String? = nil
) -> AnyView {
    if let reason {
        return AnyView(Button(label) {}.directorButton(kind, size: size, glyph: glyph, disabledReason: reason))
    }
    return AnyView(ButtonFace(label: Text(label), kind: kind, size: size, glyph: glyph, state: state, reduceMotion: false))
}

/// Every kind in every state: a row a kind, a column a state.
@MainActor
func buttonKindsAndStates() -> AnyView {
    let kinds: [(ButtonKind, String)] = [
        (.primary, "Primary"), (.secondary, "Secondary"), (.destructive, "Destructive"), (.destructiveFilled, "Destructive, in a sheet"), (.quiet, "Quiet"),
    ]
    let states: [(DesignTokens.Interaction, String)] = [(.rest, "Rest"), (.hover, "Hover"), (.press, "Pressed"), (.focus, "Focused"), (.off, "Disabled")]
    return AnyView(
        Grid(alignment: .leading, horizontalSpacing: DesignTokens.Space.s4, verticalSpacing: DesignTokens.Space.s3) {
            GridRow {
                Text("")
                ForEach(states, id: \.1) { state in rowLabel(state.1) }
            }
            ForEach(Array(kinds.enumerated()), id: \.offset) { _, kind in
                GridRow {
                    rowLabel(kind.1)
                    ForEach(states, id: \.1) { state in
                        ButtonFace(label: Text("Approve and Merge"), kind: kind.0, size: .medium, state: state.0, reduceMotion: false).fixedSize()
                    }
                }
            }
        }
    )
}

/// What the grid of kinds and states does not show: a glyph beside the label, a disabled button saying why, and a
/// label too long for its place.
@MainActor
func buttonOtherCases() -> AnyView {
    AnyView(
        VStack(alignment: .leading, spacing: DesignTokens.Space.s4) {
            rowLabel("With a glyph")
            HStack(spacing: DesignTokens.Space.s3) {
                ButtonFace(label: Text("Run Again"), kind: .secondary, glyph: catalogGlyphs["refresh"], state: .rest, reduceMotion: false).fixedSize()
                ButtonFace(label: Text("Open Pull Request"), kind: .primary, glyph: catalogGlyphs["pr"], state: .rest, reduceMotion: false).fixedSize()
            }
            rowLabel("Disabled, saying why")
            HStack(alignment: .top, spacing: DesignTokens.Space.s5) {
                Button("Approve and Merge…") {}.directorButton(.primary, disabledReason: buttonReason)
                Button("Restart…") {}.directorButton(.secondary, disabledReason: "A run is still finishing. Wait for it, or stop it first.")
            }
            rowLabel("A label longer than its place (220 pt)")
            ButtonFace(
                label: Text("Approve the plan and merge every pull request it opened"), kind: .secondary, state: .rest, reduceMotion: false
            )
            .frame(width: 220, alignment: .leading)
        }
    )
}

/// Sizes side by side: each kind at the three sizes, then the icon button and the menu button.
@MainActor
func buttonSizesSideBySide() -> AnyView {
    let kinds: [(ButtonKind, String)] = [(.primary, "Primary"), (.secondary, "Secondary"), (.destructive, "Destructive"), (.quiet, "Quiet")]
    return AnyView(
        Grid(alignment: .leading, horizontalSpacing: DesignTokens.Space.s4, verticalSpacing: DesignTokens.Space.s3) {
            GridRow {
                Text("")
                ForEach(DesignTokens.Control.allCases, id: \.self) { size in
                    rowLabel("\(size.rawValue.capitalized) · \(Int(size.height)) pt")
                }
            }
            ForEach(Array(kinds.enumerated()), id: \.offset) { _, row in
                GridRow {
                    rowLabel(row.1)
                    ForEach(DesignTokens.Control.allCases, id: \.self) { size in
                        ButtonFace(label: Text("Approve"), kind: row.0, size: size, state: .rest, reduceMotion: false).fixedSize()
                    }
                }
            }
            GridRow {
                rowLabel("Icon button")
                ForEach(DesignTokens.Control.allCases, id: \.self) { size in
                    IconButtonFace("ellipsis", size: size, state: .rest, reduceMotion: false)
                }
            }
            GridRow {
                rowLabel("Menu button")
                ForEach(DesignTokens.Control.allCases, id: \.self) { size in
                    MenuControlFace(.menu(title: "Move to…", glyph: nil), size: size, reduceMotion: false).fixedSize()
                }
            }
        }
    )
}

/// A row or column name in the sizes grid, in the label style.
func rowLabel(_ text: String) -> some View {
    Text(text).textStyle(.label).foregroundStyle(DesignTokens.TextColor.secondary.color)
}

/// An icon button story: the face in a shown state, or the live icon button with its reason when it is disabled.
@MainActor
func iconButtonStory(size: DesignTokens.Control = .medium, state: DesignTokens.Interaction = .rest, on: Bool = false, reason: String? = nil) -> AnyView {
    let symbol = catalogGlyphs["inspector"]!
    if let reason {
        return AnyView(IconButton(symbol, help: "Show the details pane", size: size, disabledReason: reason) {})
    }
    return AnyView(IconButtonFace(symbol, size: size, on: on, state: state, reduceMotion: false))
}

let buttonReason = "Checks are still running on PR #812."

/// Every story of the three entries, in the catalog's order.
@MainActor
let componentStories: [ComponentStory] = {
    func button(_ id: String, width: CGFloat = 320, height: CGFloat = 40, _ draw: @escaping @MainActor () -> AnyView) -> ComponentStory {
        ComponentStory(component: "button", id: id, title: "Button", width: width, height: height, draw: draw)
    }
    func icon(_ id: String, height: CGFloat = 40, _ draw: @escaping @MainActor () -> AnyView) -> ComponentStory {
        ComponentStory(component: "icon-button", id: id, title: "Icon button", width: 240, height: height, draw: draw)
    }
    func refusal(_ id: String, _ draw: @escaping @MainActor () -> AnyView) -> ComponentStory {
        ComponentStory(component: "inline-refusal", id: id, title: "Inline refusal", width: 360, height: 64, draw: draw)
    }
    let restart = "A run is still finishing. Wait for it, or stop it first."
    return [
        // Each of the catalog's stories, in its order (TP-1511), then three composed cells: every kind in every state,
        // the sizes side by side (the catalog's last story), and the cases apart from those.
        button("primary") { buttonStory("Approve and Merge") },
        button("primary-hover") { buttonStory("Approve and Merge", state: .hover) },
        button("primary-pressed") { buttonStory("Approve and Merge", state: .press) },
        button("primary-focused") { buttonStory("Approve and Merge", state: .focus) },
        button("primary-disabled-with-reason", height: 64) { buttonStory("Approve and Merge…", reason: buttonReason) },
        button("secondary") { buttonStory("Open Checks", kind: .secondary) },
        button("secondary-hover") { buttonStory("Open Checks", kind: .secondary, state: .hover) },
        button("secondary-pressed") { buttonStory("Open Checks", kind: .secondary, state: .press) },
        button("secondary-disabled-with-reason", height: 64) { buttonStory("Restart…", kind: .secondary, reason: restart) },
        button("destructive") { buttonStory("Stop Run…", kind: .destructive) },
        button("destructive-hover") { buttonStory("Stop Run…", kind: .destructive, state: .hover) },
        button("destructive-in-a-sheet") { buttonStory("Stop Run", kind: .destructiveFilled) },
        button("quiet") { buttonStory("Show All", kind: .quiet) },
        button("quiet-hover") { buttonStory("Show All", kind: .quiet, state: .hover) },
        button("with-a-glyph") { buttonStory("Run Again", kind: .secondary, glyph: catalogGlyphs["refresh"]) },
        button("small") { buttonStory("Open", kind: .secondary, size: .small) },
        button("medium") { buttonStory("Open Checks", kind: .secondary, size: .medium) },
        button("large") { buttonStory("Send Decision…", size: .large) },
        button("kinds-and-states") { buttonKindsAndStates() },
        button("sizes-side-by-side") { buttonSizesSideBySide() },
        button("glyph-reason-and-long-label") { buttonOtherCases() },
        icon("default") { iconButtonStory() },
        icon("hover") { iconButtonStory(state: .hover) },
        icon("pressed") { iconButtonStory(state: .press) },
        icon("focused") { iconButtonStory(state: .focus) },
        icon("on") { iconButtonStory(on: true) },
        icon("small") { iconButtonStory(size: .small) },
        icon("large") { iconButtonStory(size: .large) },
        icon("disabled-with-reason", height: 64) { iconButtonStory(reason: "No ticket is selected.") },
        refusal("under-a-button") { buttonStory("Approve and Merge…", reason: buttonReason) },
        refusal("standalone") { AnyView(Refusal(reason: "Moves wait while a run is working.")) },
        refusal("with-a-way-to-fix-it") {
            AnyView(
                VStack(alignment: .leading, spacing: DesignTokens.Control.glyphGap) {
                    ButtonFace(label: Text("Restart…"), kind: .primary, state: .off, reduceMotion: false)
                    Refusal(reason: "A run is still finishing.", fix: "Stop it") {}
                }
            )
        },
    ]
}()

/// A story at its own size: the board gives it its cell.
@MainActor
func componentStorySnapshot(_ story: ComponentStory) -> some View {
    story.draw().fixedSize()
}

/// Cases of one thing as one cell: each on a line, its name on the left.
@MainActor
func casesTable(_ cases: [(String, AnyView)]) -> some View {
    Grid(alignment: .leading, horizontalSpacing: DesignTokens.Space.s5, verticalSpacing: DesignTokens.Space.s3) {
        ForEach(Array(cases.enumerated()), id: \.offset) { _, one in
            GridRow {
                rowLabel(one.0.replacingOccurrences(of: "-", with: " ").capitalizedFirst)
                one.1.fixedSize()
            }
        }
    }
}

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
