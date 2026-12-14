import AppKit
import SwiftUI
import SymphonyBarCore
import XCTest
@testable import SymphonyBarUI

/// SY-46: the window bar sits above the page, transparent, and its sidebar toggle's glyph starts where the page's
/// content starts: Home's sections at the minimum window and in a window wider than Home's 1480 pt column, which
/// centres it. Its empty room still drags the window, whatever the appearance settings.
@MainActor
final class WindowBarAlignmentTests: XCTestCase {
    private static let height: CGFloat = 160

    /// Home's column as Home lays it out: its content edge named, its gutter, at most 1480 pt, centred.
    private struct HomeColumn: View {
        var body: some View {
            VStack(alignment: .leading, spacing: 0) {
                Rectangle().fill(Color.black).frame(height: 20)
            }
            .pageContentEdge()
            .padding(.horizontal, DesignTokens.HomeQueue.gutter)
            .padding(.top, DesignTokens.HomeQueue.pageTop)
            .frame(maxWidth: DesignTokens.Layout.homeMaxWidth, alignment: .topLeading)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
    }

    /// The page column `width` pt wide: the bar over Home's column, the toggle drawn alone (the rest of the bar left
    /// out, so the first ink in the bar's band is the toggle's glyph).
    private func page(width: CGFloat, sidebarShown: Bool = true) -> some View {
        WindowBarPage { edge in
            let bar = DesignTokens.WindowBar.self
            HStack(spacing: 0) {
                IconButton(bar.sidebarSymbol, help: "", size: bar.control) {}
                Spacer(minLength: 0)
            }
            .padding(
                .leading,
                bar.leading(sidebarShown: sidebarShown, contentEdge: edge, glyphInset: WindowBarGlyph.toggleInset)
            )
            .frame(height: bar.height)
        } page: {
            HomeColumn()
        }
        .frame(width: width, height: Self.height)
        .environment(\.offscreenSnapshot, true)
    }

    /// `view` drawn once what it measured on its first pass (the page's content edge) has reached the bar.
    private func settled(_ view: some View, scale: CGFloat) -> CGImage? {
        let renderer = ImageRenderer(content: view)
        renderer.scale = scale
        _ = renderer.cgImage
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        return renderer.cgImage
    }

    /// The first column, from the left, with ink in the rows `rows` (in points from the top) of `view` rendered.
    private func firstInk(_ view: some View, width: CGFloat, rows: ClosedRange<CGFloat>) throws -> CGFloat {
        let image = try XCTUnwrap(settled(view, scale: 2))
        let bitmap = NSBitmapImageRep(cgImage: image)
        let scale = CGFloat(bitmap.pixelsWide) / width
        for x in 0..<bitmap.pixelsWide {
            for y in Int(rows.lowerBound * scale)...Int(rows.upperBound * scale) {
                if let color = bitmap.colorAt(x: x, y: y), color.alphaComponent > 0.3 { return CGFloat(x) / scale }
            }
        }
        XCTFail("no ink in rows \(rows)")
        return .nan
    }

    private func assertToggleLinesUp(detailWidth: CGFloat, file: StaticString = #filePath, line: UInt = #line) throws {
        let view = page(width: detailWidth)
        let bar = CGFloat(DesignTokens.WindowBar.height)
        // The bar's band above its hairline, and a band inside the content's first row.
        let glyph = try firstInk(view, width: detailWidth, rows: 8...(bar - 8))
        let top = bar + CGFloat(DesignTokens.HomeQueue.pageTop)
        let content = try firstInk(view, width: detailWidth, rows: (top + 4)...(top + 16))
        let expected = max(
            CGFloat(DesignTokens.HomeQueue.gutter),
            (detailWidth - CGFloat(DesignTokens.Layout.homeMaxWidth)) / 2 + CGFloat(DesignTokens.HomeQueue.gutter)
        )
        XCTAssertEqual(content, expected, accuracy: 1, "Home's sections start at its gutter in its column", file: file, line: line)
        XCTAssertEqual(glyph, content, accuracy: 1.5, "the toggle's glyph starts where Home's sections do", file: file, line: line)
    }

    func testAtTheMinimumWindowTheTogglesGlyphStartsWhereHomesSectionsDo() throws {
        try assertToggleLinesUp(detailWidth: CGFloat(DesignTokens.Layout.minWindowWidth - DesignTokens.Layout.sidebarWidth))
    }

    func testInAWindowWiderThanHomesColumnTheToggleFollowsTheCentredColumn() throws {
        let width = CGFloat(2560 - DesignTokens.Layout.sidebarWidth)
        XCTAssertGreaterThan(width, CGFloat(DesignTokens.Layout.homeMaxWidth))
        try assertToggleLinesUp(detailWidth: width)
    }

    func testAPageThatNamesNoEdgeGetsThePagesSides() throws {
        let width: CGFloat = 1208
        let view = WindowBarPage { edge in
            Color.clear.frame(width: edge, height: 10).background(Color.black).frame(maxWidth: .infinity, alignment: .leading)
        } page: {
            Color.clear
        }
        .frame(width: width, height: Self.height)
        // The bar's band is black up to the edge it was given: its first clear column is the edge.
        let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(settled(view, scale: 1)))
        let clear = (0..<bitmap.pixelsWide).first { (bitmap.colorAt(x: $0, y: 22)?.alphaComponent ?? 0) < 0.5 }
        XCTAssertEqual(clear.map(Double.init), DesignTokens.WindowBar.defaultContentEdge)
    }

    // MARK: - Which edge the bar gets

    /// What the page column shows, changed while it is drawn.
    private final class Shown: ObservableObject {
        @Published var reporters: [(source: PageContentEdgeSource, inset: Double)]
        init(_ reporters: [(source: PageContentEdgeSource, inset: Double)]) { self.reporters = reporters }
    }

    /// A page column whose bar is black up to the edge it was given, over a page of `shown`'s reporters, one under the
    /// other, each starting `inset` pt from the column's leading edge.
    private struct Reporters: View {
        @ObservedObject var shown: Shown

        var body: some View {
            WindowBarPage { edge in
                Color.clear.frame(width: edge, height: 10).background(Color.black).frame(maxWidth: .infinity, alignment: .leading)
            } page: {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(shown.reporters.indices, id: \.self) { index in
                        Color.clear.frame(height: 10)
                            .pageContentEdge(shown.reporters[index].source)
                            .padding(.leading, shown.reporters[index].inset)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .frame(width: 1208, height: WindowBarAlignmentTests.height)
        }
    }

    /// The edge the bar was given: the first clear column of its band.
    private func barEdge(_ renderer: ImageRenderer<some View>) throws -> Double {
        _ = renderer.cgImage
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        _ = renderer.cgImage
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
        let clear = (0..<bitmap.pixelsWide).first { (bitmap.colorAt(x: $0, y: 22)?.alphaComponent ?? 0) < 0.5 }
        return try XCTUnwrap(clear.map(Double.init))
    }

    private func renderer(_ shown: Shown) -> ImageRenderer<Reporters> {
        let renderer = ImageRenderer(content: Reporters(shown: shown))
        renderer.scale = 1
        return renderer
    }

    func testAPagesOwnEdgeWinsOverItsControlBarsWhicheverComesFirst() throws {
        XCTAssertEqual(try barEdge(renderer(Shown([(.controlBar, 24), (.page, 60)]))), 60)
        XCTAssertEqual(try barEdge(renderer(Shown([(.page, 60), (.controlBar, 24)]))), 60)
    }

    func testOfTwoEdgesFromTheSameSourceTheFirstWins() throws {
        XCTAssertEqual(try barEdge(renderer(Shown([(.page, 60), (.page, 20)]))), 60)
        XCTAssertEqual(try barEdge(renderer(Shown([(.controlBar, 20), (.controlBar, 60)]))), 20)
    }

    func testWhenOneOfTwoReportersGoesAwayTheBarKeepsTheOneStillShown() throws {
        let shown = Shown([(.controlBar, 24), (.page, 60)])
        let renderer = renderer(shown)
        XCTAssertEqual(try barEdge(renderer), 60)
        // The page's own reporter goes (a filter empties the list): the control bar's edge stays, not the default.
        shown.reporters = [(.controlBar, 24)]
        XCTAssertEqual(try barEdge(renderer), 24)
        // The other way round: the control bar goes and the page's edge stays.
        shown.reporters = [(.controlBar, 24), (.page, 60)]
        XCTAssertEqual(try barEdge(renderer), 60)
        shown.reporters = [(.page, 60)]
        XCTAssertEqual(try barEdge(renderer), 60)
        // Nothing names an edge any more: the pages' sides.
        shown.reporters = []
        XCTAssertEqual(try barEdge(renderer), DesignTokens.WindowBar.defaultContentEdge)
    }

    func testSwitchingPagesTheEdgeFollowsEachPageAndNeverFallsBackWhileOneNamesIt() throws {
        let home: [(source: PageContentEdgeSource, inset: Double)] = [(.page, 100)]
        let controlBarPage: [(source: PageContentEdgeSource, inset: Double)] = [(.controlBar, DesignTokens.ControlBar.pageInset)]
        let shown = Shown(home)
        let renderer = renderer(shown)
        XCTAssertEqual(try barEdge(renderer), 100)
        shown.reporters = controlBarPage
        XCTAssertEqual(try barEdge(renderer), DesignTokens.ControlBar.pageInset)
        shown.reporters = home
        XCTAssertEqual(try barEdge(renderer), 100)
        shown.reporters = controlBarPage
        XCTAssertEqual(try barEdge(renderer), DesignTokens.ControlBar.pageInset)
    }

    /// The Journal as it lays out: its control bar at the top, which names the page's one edge, and its reports under
    /// it (`--space-5` in), which name none; a filter that matches nothing takes the reports away.
    private struct JournalShape: View {
        @ObservedObject var shown: Shown

        var body: some View {
            WindowBarPage { edge in
                Color.clear.frame(width: edge, height: 10).background(Color.black).frame(maxWidth: .infinity, alignment: .leading)
            } page: {
                VStack(spacing: 0) {
                    ControlBar("Journal controls") { Text("Epic") }
                    if !shown.reporters.isEmpty {
                        Color.clear.frame(height: 200)
                            .padding(.horizontal, DesignTokens.Space.s5)
                            .frame(maxWidth: .infinity, alignment: .top)
                    }
                    Spacer(minLength: 0)
                }
            }
            .frame(width: 1208, height: 400)
            .environment(\.offscreenSnapshot, true)
        }
    }

    func testOnTheJournalTheToggleStartsWhereItsControlBarDoesWithOrWithoutReports() throws {
        let shown = Shown([(.page, 0)])
        let renderer = ImageRenderer(content: JournalShape(shown: shown))
        renderer.scale = 1
        XCTAssertEqual(try barEdge(renderer), DesignTokens.ControlBar.pageInset)
        shown.reporters = []
        XCTAssertEqual(try barEdge(renderer), DesignTokens.ControlBar.pageInset)
        shown.reporters = [(.page, 0)]
        XCTAssertEqual(try barEdge(renderer), DesignTokens.ControlBar.pageInset)
    }

    func testWithTheSidebarFoldedTheToggleStillClearsTheWindowsButtons() throws {
        let width = CGFloat(DesignTokens.Layout.minWindowWidth - DesignTokens.Layout.collapsedSidebarWidth)
        let glyph = try firstInk(page(width: width, sidebarShown: false), width: width, rows: 8...36)
        let buttonStart = glyph - CGFloat(WindowBarGlyph.toggleInset)
        XCTAssertGreaterThanOrEqual(
            CGFloat(DesignTokens.Layout.collapsedSidebarWidth) + buttonStart, CGFloat(DesignTokens.WindowBar.windowButtonsEnd)
        )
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
