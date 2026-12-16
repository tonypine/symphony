import SwiftUI
import SymphonyBarCore

// The window's page container (SY-46, the Director's decision of 16 December): the window draws every page in it, and
// it alone owns the page's side padding, `DesignTokens.Page.inset` (`--page-inset`, `--space-8`) from the page column's
// edges, where the window bar's sidebar toggle glyph starts. No page, control bar, section or menu pads its own sides:
// everything left-aligned on a page starts at the container's padding, a bar or a menu by its wrapper (the Journal
// control bar's panel, Settings' section list's current row). What must run the column's whole width goes through the
// container's own ways out: a scroll view whose scroller stays at the column's edge while its content keeps the padding
// (`pageScrollContent()`), a drawer at the window's trailing edge (`pageInspector`), a region that runs edge to edge
// (`pageFullBleed()`). A page that centres a column at most so wide, as Home does, centres it inside the container.

/// The window's one page container: `content` at the page's padding from the column's leading and trailing edges.
public struct PageContainer<Content: View>: View {
    let content: Content

    public init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    public var body: some View {
        content
            .environment(\.pagePadding, .applied)
            .padding(.horizontal, DesignTokens.Page.inset)
    }
}

/// Where a view stands to the page container's padding.
enum PagePadding {
    /// Outside any page container: nothing of the container's applies.
    case none
    /// Inside the container's padding.
    case applied
    /// In a region of the container that runs out to the column's edges.
    case bled
}

extension EnvironmentValues {
    @Entry var pagePadding = PagePadding.none
}

/// A region that leaves the container's padding on `edges` for the column's edge; a scroll view's content keeps the
/// padding as its content margin. Nothing outside a page container.
private struct PageFullBleed: ViewModifier {
    var edges: Edge.Set = .horizontal
    var scrollContent = false
    @Environment(\.pagePadding) private var padding

    func body(content: Content) -> some View {
        content
            .contentMargins(edges, scrollContent && padding != .none ? DesignTokens.Page.inset : 0, for: .scrollContent)
            .environment(\.pagePadding, padding == .none ? .none : .bled)
            .padding(edges, padding == .applied ? -DesignTokens.Page.inset : 0)
    }
}

/// The page's content beside a drawer, at the container's padding, and the drawer at the column's trailing edge.
private struct PageInspector<Drawer: View>: ViewModifier {
    @Binding var isPresented: Bool
    let drawer: Drawer
    @Environment(\.pagePadding) private var padding

    func body(content: Content) -> some View {
        if padding == .none {
            content.inspector(isPresented: $isPresented) { drawer }
        } else {
            PageContainer { content }
                .inspector(isPresented: $isPresented) { drawer }
                .modifier(PageFullBleed())
        }
    }
}

extension View {
    /// Runs the view across the page column's whole width, out of the container's padding: a strip on glass, a hairline.
    /// What it holds is at the column's edges; content in it that must start at the page's padding goes back in a
    /// `PageContainer`.
    public func pageFullBleed() -> some View {
        modifier(PageFullBleed())
    }

    /// A scroll view across the page column's whole width (or out to the column's edge on `edges` only), its scroller at
    /// the column's edge, its content still at the page's padding: the padding is the scroll view's content margin.
    public func pageScrollContent(_ edges: Edge.Set = .horizontal) -> some View {
        modifier(PageFullBleed(edges: edges, scrollContent: true))
    }

    /// The view back in the page container, at the page's padding: the content of a region that runs the column's whole
    /// width.
    public func inPageContainer() -> some View {
        PageContainer { self }
    }

    /// The window's drawer (an inspector) beside the page: the drawer runs to the column's trailing edge, the page beside
    /// it keeps the page's padding.
    public func pageInspector<Drawer: View>(isPresented: Binding<Bool>, @ViewBuilder content: () -> Drawer) -> some View {
        modifier(PageInspector(isPresented: isPresented, drawer: content()))
    }
}
