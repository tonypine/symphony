import AppKit
import SwiftUI
import SymphonyBarCore
import XCTest
@testable import SymphonyBarUI

/// SY-46, the Director's decision of 16 December: there is one page padding, `--space-8` from the page column's
/// leading edge. The window bar's sidebar toggle glyph starts there on every page and at every width, and never follows a
/// page's centred column; everything left-aligned on a page starts there too, a bar or a menu by its wrapper (the
/// Journal control bar's panel, Settings' section list's current row). Measured in window space, in the window's shape:
/// an unshown window, the sidebar beside the page column, Home in its scroll view under the Inbox's inspector. The bar's
/// empty room still drags the window, whatever the appearance settings.
@MainActor
final class WindowBarAlignmentTests: XCTestCase {
    /// Home's column as Home lays it out: in the page's wrapper, at most 1480 pt, centred.
    private struct HomeColumn: View {
        var body: some View {
            VStack(alignment: .leading, spacing: 0) {
                Rectangle().fill(Color.black).frame(height: 20)
            }
            .pageInset()
            .padding(.top, DesignTokens.HomeQueue.pageTop)
            .frame(maxWidth: DesignTokens.Layout.homeMaxWidth, alignment: .topLeading)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
    }

    /// The page beside the sidebar, in the window's shape.
    private enum ShapePage { case home, journal, settings }

    /// Settings' sections, its inner menu.
    private enum Section: CaseIterable { case symphony, notifications, updates }

    /// The window as `SymphonyWindowView` lays it out: the sidebar flush with the leading edge, beside it the page
    /// column (the window bar over the page) over the status line, from the window's top edge. Home's column is in a
    /// scroll view under the Inbox's drawer, as Home draws it; the Journal's control bar sits above its list; Settings'
    /// section list sits in the page's wrapper beside its form. The sidebar draws nothing, so the first ink in the bar's
    /// band is the toggle's glyph, the bar's first control.
    private struct WindowShape: View {
        let page: ShapePage
        let sidebarShown: Bool

        var body: some View {
            HStack(spacing: 0) {
                Color.clear.frame(width: sidebarShown ? DesignTokens.Layout.sidebarWidth : DesignTokens.Layout.collapsedSidebarWidth)
                VStack(spacing: 0) {
                    WindowBarPage {
                        WindowBar(
                            WindowBarControls(
                                sidebarShown: sidebarShown, breadcrumb: WindowBreadcrumb(place: .view(.overview), shownFrom: .overview)
                            ),
                            actions: WindowBarActions(), findText: .constant("")
                        ) { EmptyView() }
                    } page: {
                        switch page {
                        case .home:
                            // Home sits under the Inbox's drawer, an inspector: AppKit hosts it in a split view.
                            ScrollView { HomeColumn() }
                                .inspector(isPresented: .constant(false)) { Color.clear }
                        case .journal:
                            VStack(spacing: 0) {
                                ControlBar("Journal controls") { Text("All repos") }
                                ScrollView { Color.clear.frame(height: 400) }
                            }
                        case .settings:
                            HStack(alignment: .top, spacing: 0) {
                                SectionList(
                                    Section.allCases.map { SidebarEntry(id: $0, title: "\($0)", symbol: "gearshape") },
                                    current: .symphony, windowActive: true
                                ) { _ in }
                                .pageInset(.leading)
                                Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)
                            }
                        }
                    }
                    Color.clear.frame(height: DesignTokens.StatusLine.height)
                }
            }
            .ignoresSafeArea(.container, edges: .top)
            .environment(\.offscreenSnapshot, true)
        }
    }

    /// The window `width` pt wide drawn by AppKit.
    private func windowImage(_ page: ShapePage, sidebarShown: Bool, width: CGFloat) throws -> (NSBitmapImageRep, CGFloat) {
        let host = NSHostingView(rootView: WindowShape(page: page, sidebarShown: sidebarShown))
        host.frame = NSRect(x: 0, y: 0, width: width, height: 400)
        // In a window, never shown: the inspector's split view resolves geometry across its hosting views only there.
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: true)
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil }
        for _ in 0..<3 {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        return (rep, CGFloat(rep.pixelsWide) / width)
    }

    /// The first column, from the window's left edge, with ink at least `alpha` opaque in the rows `rows` (points from
    /// the top).
    private func firstInk(_ rep: NSBitmapImageRep, scale: CGFloat, rows: ClosedRange<CGFloat>, alpha: CGFloat = 0.3) -> CGFloat? {
        for x in 0..<rep.pixelsWide {
            for y in Int(rows.lowerBound * scale)...Int(rows.upperBound * scale) {
                if let color = rep.colorAt(x: x, y: y), color.alphaComponent > alpha { return CGFloat(x) / scale }
            }
        }
        return nil
    }

    private static let narrowWindow = CGFloat(DesignTokens.Layout.minWindowWidth)
    /// Wider than Home's column beside the sidebar, so Home centres it.
    private static let wideWindow: CGFloat = 2560
    private static let barHeight = CGFloat(DesignTokens.WindowBar.height)
    private static let sidebar = CGFloat(DesignTokens.Layout.sidebarWidth)
    /// Where the page's one padding is in the window, with the sidebar open.
    private static let padding = sidebar + CGFloat(DesignTokens.Page.inset)

    /// The toggle's glyph and the page's first ink in `rows` (window space), with the sidebar open.
    private func measure(
        _ page: ShapePage, width: CGFloat, rows: ClosedRange<CGFloat>, alpha: CGFloat = 0.3, file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> (glyph: CGFloat, content: CGFloat) {
        let (rep, scale) = try windowImage(page, sidebarShown: true, width: width)
        let glyph = try XCTUnwrap(firstInk(rep, scale: scale, rows: 8...(Self.barHeight - 8)), "no toggle drawn", file: file, line: line)
        let content = try XCTUnwrap(firstInk(rep, scale: scale, rows: rows, alpha: alpha), "no page content drawn", file: file, line: line)
        return (glyph, content)
    }

    func testTheTogglesGlyphStartsAtThePagesPaddingNarrowAndWide() throws {
        for width in [Self.narrowWindow, Self.wideWindow] {
            let top = Self.barHeight + CGFloat(DesignTokens.HomeQueue.pageTop)
            let (glyph, _) = try measure(.home, width: width, rows: (top + 4)...(top + 16))
            XCTAssertEqual(glyph, Self.padding, accuracy: 1.5, "the glyph starts 32 pt into the page column at \(width) pt")
        }
    }

    func testAtTheMinimumWindowHomesHeadingsStartAtTheGlyph() throws {
        let top = Self.barHeight + CGFloat(DesignTokens.HomeQueue.pageTop)
        let (glyph, content) = try measure(.home, width: Self.narrowWindow, rows: (top + 4)...(top + 16))
        XCTAssertEqual(content, Self.padding, accuracy: 1, "Home's sections start at the page's padding")
        XCTAssertEqual(glyph, content, accuracy: 1.5, "the toggle's glyph starts where Home's sections do")
    }

    func testInAWindowWiderThanHomesColumnTheToggleStaysAtThePaddingAndHomesHeadingsStartRightOfIt() throws {
        let column = Self.wideWindow - Self.sidebar
        XCTAssertGreaterThan(column, CGFloat(DesignTokens.Layout.homeMaxWidth))
        let top = Self.barHeight + CGFloat(DesignTokens.HomeQueue.pageTop)
        let (glyph, content) = try measure(.home, width: Self.wideWindow, rows: (top + 4)...(top + 16))
        let centred = Self.sidebar + (column - CGFloat(DesignTokens.Layout.homeMaxWidth)) / 2 + CGFloat(DesignTokens.Page.inset)
        XCTAssertEqual(content, centred, accuracy: 1, "Home's column is centred, its sections at the padding inside it")
        XCTAssertEqual(glyph, Self.padding, accuracy: 1.5, "the bar never follows the centred column")
        XCTAssertGreaterThan(content - glyph, 100, "Home's headings start well right of the toggle")
    }

    func testOnTheJournalTheControlBarsPanelStartsAtTheGlyphNarrowAndWide() throws {
        for width in [Self.narrowWindow, Self.wideWindow] {
            let top = Self.barHeight + CGFloat(DesignTokens.ControlBar.pageGap)
            let (glyph, panel) = try measure(.journal, width: width, rows: (top + 8)...(top + 16))
            XCTAssertEqual(panel, Self.padding, accuracy: 1, "the panel's outer edge is at the page's padding at \(width) pt")
            XCTAssertEqual(glyph, panel, accuracy: 1.5, "the toggle's glyph starts at the panel's outer edge, not its first control")
        }
    }

    func testOnSettingsTheSectionListsCurrentRowStartsAtTheGlyph() throws {
        let top = Self.barHeight + CGFloat(DesignTokens.SectionList.inset)
        // The current row's tint is faint: any paint at all marks where its background starts, left of its glyph.
        let (glyph, row) = try measure(.settings, width: Self.narrowWindow, rows: (top + 4)...(top + 20), alpha: 0.01)
        XCTAssertEqual(row, Self.padding, accuracy: 1, "the current row's background starts at the page's padding")
        XCTAssertEqual(glyph, row, accuracy: 1.5, "the toggle's glyph starts where the section list's rows do")
    }

    func testWithTheSidebarFoldedTheTogglesGlyphClearsTheWindowsButtons() throws {
        for page in [ShapePage.home, .journal, .settings] {
            for width in [Self.narrowWindow, Self.wideWindow] {
                let (rep, scale) = try windowImage(page, sidebarShown: false, width: width)
                let glyph = try XCTUnwrap(firstInk(rep, scale: scale, rows: 8...36), "no toggle drawn")
                let button = glyph - CGFloat(WindowBarGlyph.toggleInset)
                XCTAssertGreaterThanOrEqual(button, CGFloat(DesignTokens.WindowBar.windowButtonsEnd), "\(page) at \(width) pt")
            }
        }
    }

    // MARK: - The bar drags the window

    private func dragViews(in view: NSView) -> [NSView] {
        (view is WindowDragArea.DragView ? [view] : []) + view.subviews.flatMap(dragViews)
    }

    func testTheBarsEmptyRoomDragsTheWindowBehindItsControls() {
        // The drag room is the bar's own, not its background's: before SY-46 it was drawn only inside the glass, and
        // not at all under Reduce Transparency, which drew the glass solid. Now nothing of it reads that setting.
        let host = NSHostingView(rootView: WindowBar(
            WindowBarControls(breadcrumb: WindowBreadcrumb(place: .view(.overview), shownFrom: .overview)),
            actions: WindowBarActions(), findText: .constant("")
        ) { EmptyView() })
        host.frame = CGRect(x: 0, y: 0, width: 1208, height: DesignTokens.WindowBar.height)
        host.layoutSubtreeIfNeeded()
        let drags = dragViews(in: host)
        XCTAssertEqual(drags.count, 1)
        guard let drag = drags.first else { return }
        let frame = drag.convert(drag.bounds, to: host)
        // The bar's background, under its controls (a hit test needs a window, which a test opens none of): the whole
        // bar is a title bar.
        XCTAssertEqual(frame.width, 1208, accuracy: 0.5)
        XCTAssertEqual(frame.height, CGFloat(DesignTokens.WindowBar.height), accuracy: 0.5)
    }
}
