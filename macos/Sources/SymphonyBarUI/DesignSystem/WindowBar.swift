import AppKit
import SwiftUI
import SymphonyBarCore

// The catalog's window bar (`.win-bar`, `winToolbar` in `docs/design/catalog/stories.js`, TP-1496): the bar the
// Director draws at the top of the page column in place of the system toolbar.

/// What the window bar shows: the same controls on every page, only the breadcrumb and Work's switch following it.
public struct WindowBarControls: Equatable {
    public var sidebarShown: Bool
    public var canGoBack: Bool
    public var canGoForward: Bool
    public var breadcrumb: WindowBreadcrumb
    /// What needs the Director: the Inbox's count, none hidden.
    public var inboxCount: Int
    /// False while the count is Symphony's last answer rather than a current one (TP-1562): it shows in idle grey,
    /// as the sidebar's badges do.
    public var inboxCountCurrent: Bool
    /// The Inbox's drawer is open where the window is: its button shows on.
    public var inboxShown: Bool
    /// The hint Find a ticket shows while it is empty: ⌘F, or ⌥⌘F on a page whose own search ⌘F reaches (TP-1497).
    public var findShortcut: String
    /// Where the page under the bar starts its content, from the bar's leading edge (SY-46): the sidebar toggle's
    /// glyph starts there.
    public var contentEdge: Double

    public init(
        sidebarShown: Bool = true, canGoBack: Bool = false, canGoForward: Bool = false, breadcrumb: WindowBreadcrumb,
        inboxCount: Int = 0, inboxCountCurrent: Bool = true, inboxShown: Bool = false,
        findShortcut: String = WindowBarText.findShortcut, contentEdge: Double = DesignTokens.WindowBar.defaultContentEdge
    ) {
        self.contentEdge = contentEdge
        self.sidebarShown = sidebarShown
        self.canGoBack = canGoBack
        self.canGoForward = canGoForward
        self.breadcrumb = breadcrumb
        self.inboxCount = inboxCount
        self.inboxCountCurrent = inboxCountCurrent
        self.inboxShown = inboxShown
        self.findShortcut = findShortcut
    }
}

/// What the window bar's controls do.
public struct WindowBarActions {
    public var toggleSidebar: () -> Void
    public var goBack: () -> Void
    public var goForward: () -> Void
    /// A breadcrumb link: the place it names.
    public var go: (Crumb) -> Void
    /// Return in Find a ticket.
    public var find: () -> Void
    public var inbox: () -> Void
    public var refresh: () -> Void

    public init(
        toggleSidebar: @escaping () -> Void = {}, goBack: @escaping () -> Void = {}, goForward: @escaping () -> Void = {},
        go: @escaping (Crumb) -> Void = { _ in }, find: @escaping () -> Void = {}, inbox: @escaping () -> Void = {},
        refresh: @escaping () -> Void = {}
    ) {
        self.toggleSidebar = toggleSidebar
        self.goBack = goBack
        self.goForward = goForward
        self.go = go
        self.find = find
        self.inbox = inbox
        self.refresh = refresh
    }
}

/// The window's bar: 44 pt over the top of the page, transparent on the window's backdrop, with a hairline under it
/// where the page starts (SY-46); the sidebar toggle's glyph starts at the page's content edge. Left to
/// right: show or hide the sidebar; Back and Forward, off with nowhere to go; a hairline; the breadcrumb; Work's switch
/// when it is given; then at the right Find a ticket (the small search field, 232 pt), the Inbox with the count of what
/// needs the Director, and Refresh. The window drags by it, and a double-click on it does what one on a title bar does.
/// VoiceOver reads it as one group, "Toolbar", in that order, which is also the keyboard's.
public struct WindowBar<Switch: View, Results: View>: View {
    public var componentName = "window-bar"

    let controls: WindowBarControls
    let actions: WindowBarActions
    @Binding var findText: String
    var findFocus: FocusState<Bool>.Binding?
    var findRequest: Binding<Bool>?
    var findDrawnAs: DesignTokens.Field.State?
    var hoveredCrumb: Int?
    let workSwitch: Switch?
    let findResults: Results

    /// A bar with Work's `workSwitch` after the breadcrumb, when given, and `findResults` under Find a ticket.
    /// `findDrawnAs` and `hoveredCrumb` draw the field and a link in a state, for the gallery.
    public init(
        _ controls: WindowBarControls, actions: WindowBarActions, findText: Binding<String>, findFocus: FocusState<Bool>.Binding? = nil,
        findRequest: Binding<Bool>? = nil, findDrawnAs: DesignTokens.Field.State? = nil, hoveredCrumb: Int? = nil,
        workSwitch: Switch?, @ViewBuilder findResults: () -> Results
    ) {
        self.controls = controls
        self.actions = actions
        _findText = findText
        self.findFocus = findFocus
        self.findRequest = findRequest
        self.findDrawnAs = findDrawnAs
        self.hoveredCrumb = hoveredCrumb
        self.workSwitch = workSwitch
        self.findResults = findResults()
    }

    public var body: some View { componentBody.componentElement(named: componentName) }

    @ViewBuilder private var componentBody: some View {
        let bar = DesignTokens.WindowBar.self
        HStack(spacing: bar.gap) {
            IconButton(bar.sidebarSymbol, help: WindowBarText.sidebar(shown: controls.sidebarShown), size: bar.control, action: actions.toggleSidebar)
            HStack(spacing: bar.navGap) {
                IconButton(bar.backSymbol, help: WindowBarText.back, size: bar.control, action: actions.goBack)
                    .disabled(!controls.canGoBack)
                IconButton(bar.forwardSymbol, help: WindowBarText.forward, size: bar.control, action: actions.goForward)
                    .disabled(!controls.canGoForward)
            }
            HairlineDivider(.vertical, length: bar.separatorHeight)
                .padding(.horizontal, bar.separatorInset)
                .accessibilityHidden(true)
            Breadcrumb(controls.breadcrumb, hovered: hoveredCrumb, go: actions.go)
                .layoutPriority(1)
            if let workSwitch {
                workSwitch.padding(.leading, bar.switchLeading)
            }
            Spacer(minLength: 0)
            find
            inbox
            IconButton(bar.refreshSymbol, help: WindowBarText.refresh, size: bar.control, action: actions.refresh)
        }
        .padding(.leading, bar.leading(sidebarShown: controls.sidebarShown, contentEdge: controls.contentEdge, glyphInset: WindowBarGlyph.toggleInset))
        .padding(.trailing, bar.trailingPadding)
        .frame(maxWidth: .infinity)
        .frame(height: bar.height)
        // No background of its own: the window's backdrop shows through. Its empty room is a title bar, under every
        // appearance setting, Reduce Transparency included.
        .background { WindowBarDragRoom() }
        .overlay(alignment: .bottom) { HairlineDivider().accessibilityHidden(true) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(WindowBarText.toolbarLabel)
    }

    /// Find a ticket, with what it found under it.
    private var find: some View {
        let bar = DesignTokens.WindowBar.self
        return SearchField(
            WindowBarText.findPlaceholder, text: $findText, shortcut: controls.findShortcut, size: .small,
            focused: findFocus, focusRequest: findRequest, drawnAs: findDrawnAs, onSubmit: actions.find
        )
        .frame(width: bar.searchWidth)
        .overlay(alignment: .topLeading) {
            findResults
                .frame(width: bar.searchWidth, alignment: .leading)
                .offset(y: DesignTokens.Control.small.height + bar.findGap)
        }
    }

    /// The Inbox's icon button, on while its drawer is open, with its count over the corner: idle grey while it is
    /// Symphony's last answer.
    private var inbox: some View {
        let bar = DesignTokens.WindowBar.self
        return IconButton(
            bar.inboxSymbol, help: WindowBarText.inbox(needYou: controls.inboxCount), size: bar.control,
            isOn: Binding(get: { controls.inboxShown }, set: { _ in actions.inbox() })
        )
        .overlay(alignment: .topTrailing) {
            CountBadge(controls.inboxCount, role: controls.inboxCountCurrent ? .you : .idle)
                .offset(x: -bar.countTrailing, y: bar.countTop)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

extension WindowBar: NamedComponent {}

/// The window bar's sidebar toggle glyph (SY-46).
enum WindowBarGlyph {
    /// How far inside its button the sidebar toggle's glyph's ink starts: the button is as wide as it is tall and
    /// centres the symbol's image, drawn at the icon button's size and weight, whose ink starts past its side bearing.
    static let toggleInset: Double = {
        let control = DesignTokens.WindowBar.control
        let pointSize = control.iconGlyphSize * DesignTokens.TypeStyle.textScale
        let weight = NSFont.Weight(rawValue: CGFloat(DesignTokens.TypeStyle.label.systemWeight))
        guard let glyph = NSImage(systemSymbolName: DesignTokens.WindowBar.sidebarSymbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: CGFloat(pointSize), weight: weight))
        else { return max(0, (control.height - pointSize) / 2) }
        return max(0, (control.height - Double(glyph.size.width)) / 2 + inkStart(of: glyph))
    }()

    /// Where `image`'s ink starts from its leading edge, in points: its first column with paint, drawn at 4×.
    private static func inkStart(of image: NSImage) -> Double {
        let scale = 4
        let width = Int(image.size.width) * scale
        let height = Int(image.size.height) * scale
        guard width > 0, height > 0,
              let bitmap = NSBitmapImageRep(
                  bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                  isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
              ),
              let context = NSGraphicsContext(bitmapImageRep: bitmap)
        else { return 0 }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        image.draw(in: NSRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.restoreGraphicsState()
        for x in 0..<width where (0..<height).contains(where: { (bitmap.colorAt(x: x, y: $0)?.alphaComponent ?? 0) > 0.3 }) {
            return Double(x) / Double(scale)
        }
        return 0
    }
}

/// The window bar's empty room as a title bar (SY-46): the drag area behind its controls, whatever the appearance
/// settings. An offscreen render, which draws no AppKit view, leaves it out.
struct WindowBarDragRoom: View {
    @Environment(\.offscreenSnapshot) private var offscreenSnapshot

    var body: some View {
        if !offscreenSnapshot {
            WindowDragArea().accessibilityHidden(true)
        }
    }
}

/// The window's glass bars' material (`--material-glass` with `--material-blur`): the status line under the page
/// (TP-1498). Solid under Reduce Transparency and offscreen, which draws no material.
public struct BarGlass: View {
    let glass: DesignTokens.Glass
    @Environment(\.offscreenSnapshot) private var offscreenSnapshot
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    public init(_ glass: DesignTokens.Glass = .glass) {
        self.glass = glass
    }

    public var body: some View {
        if offscreenSnapshot || reduceTransparency {
            Rectangle().fill(glass.solid.color)
        } else {
            Rectangle().fill(glass.fill.color)
                .background(.ultraThinMaterial)
        }
    }
}

/// The page column under the window bar (SY-46): the bar is the column's first row and the page the rest, so the page
/// starts under the bar's hairline and nothing scrolls behind its controls. The bar is drawn in front of the page, so
/// what hangs under it (Find a ticket's results) stays over the page. The page names its content edge with
/// `pageContentEdge()`; the bar gets the edge the shown page names (see `PageContentEdgeKey` for which one when it names
/// several), from the column's leading edge, to start the sidebar toggle's glyph there, and gets the pages' `--space-8`
/// while the page names none. Both ends are measured in the window's space and the column's leading edge taken off: a
/// named coordinate space does not resolve across the hosting views AppKit puts a page in (Home's Inbox drawer is an
/// inspector, a split view), where it fell back to the window's space and counted the sidebar's width twice.
public struct WindowBarPage<Bar: View, Page: View>: View {
    let bar: (Double) -> Bar
    let page: Page
    @State private var reportedEdge: Double?
    @State private var columnStart: Double = 0

    public init(@ViewBuilder bar: @escaping (Double) -> Bar, @ViewBuilder page: () -> Page) {
        self.bar = bar
        self.page = page()
    }

    public var body: some View {
        VStack(spacing: 0) {
            bar(reportedEdge.map { $0 - columnStart } ?? DesignTokens.WindowBar.defaultContentEdge)
                .frame(height: DesignTokens.WindowBar.height)
                .zIndex(1)
            page
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                .onPreferenceChange(PageContentEdgeKey.self) { reportedEdge = $0?.edge }
        }
        .onGeometryChange(for: Double.self) { Double($0.frame(in: .global).minX) } action: { columnStart = $0 }
    }
}

/// Who names a page's content edge: the page itself, or a control bar at its top. The page's own edge wins.
public enum PageContentEdgeSource: Int, Comparable, Sendable {
    case controlBar
    case page

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// One content edge a shown view names, in the window's space.
struct PageContentEdge: Equatable {
    let source: PageContentEdgeSource
    let edge: Double
}

/// The page's content edge as the window bar reads it (SY-46). It is a preference, so a view that goes away takes its
/// edge with it and nothing has to clear it. When the shown views name several edges, the page's own edge wins over a
/// control bar's, and among edges from the same source the first in the page's order (from the top) wins; nil when no
/// shown view names one.
struct PageContentEdgeKey: PreferenceKey {
    static let defaultValue: PageContentEdge? = nil

    static func reduce(value: inout PageContentEdge?, nextValue: () -> PageContentEdge?) {
        guard let next = nextValue() else { return }
        if let current = value, current.source >= next.source { return }
        value = next
    }
}

/// Names the leading edge of the view it modifies, in the window's space, while it is shown.
private struct PageContentEdgeReporter: ViewModifier {
    let source: PageContentEdgeSource
    @State private var edge: Double?

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: Double.self) { Double($0.frame(in: .global).minX) } action: {
                edge = $0
            }
            .preference(key: PageContentEdgeKey.self, value: edge.map { PageContentEdge(source: source, edge: $0) })
    }
}

extension View {
    /// Names this view's leading edge as the page's content edge: the window bar's sidebar toggle starts its glyph
    /// there (SY-46). A control bar names it as `.controlBar`, which a page's own edge overrides.
    public func pageContentEdge(_ source: PageContentEdgeSource = .page) -> some View {
        modifier(PageContentEdgeReporter(source: source))
    }
}

extension WindowBar where Switch == EmptyView {
    /// A bar without Work's switch.
    public init(
        _ controls: WindowBarControls, actions: WindowBarActions, findText: Binding<String>, findFocus: FocusState<Bool>.Binding? = nil,
        findRequest: Binding<Bool>? = nil, findDrawnAs: DesignTokens.Field.State? = nil, hoveredCrumb: Int? = nil,
        @ViewBuilder findResults: () -> Results
    ) {
        self.init(
            controls, actions: actions, findText: findText, findFocus: findFocus, findRequest: findRequest, findDrawnAs: findDrawnAs,
            hoveredCrumb: hoveredCrumb, workSwitch: nil, findResults: findResults
        )
    }
}

/// The bar's empty room as a title bar: a press drags the window, a double-click does what the system's setting says
/// a double-click on a title bar does (zoom, minimize or nothing). The sidebar's top, where the window's buttons sit,
/// is one too (TP-1498).
struct WindowDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { DragView() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    final class DragView: NSView {
        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            guard let window else { return }
            guard event.clickCount == 2 else {
                window.performDrag(with: event)
                return
            }
            switch TitleBarDoubleClick.action(preference: UserDefaults.standard.string(forKey: TitleBarDoubleClick.preferenceKey)) {
            case .zoom: window.zoom(nil)
            case .minimize: window.miniaturize(nil)
            case .nothing: break
            }
        }
    }
}
