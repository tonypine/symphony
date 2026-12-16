import AppKit
import SwiftUI
import SymphonyBarCore
import XCTest
@testable import SymphonyBarUI

/// SY-46: the window's backdrop runs to the window's top edge under its transparent title bar. The window lays its
/// sidebar and page out from the top edge (`ignoresSafeArea(.container, edges: .top)`) and puts the backdrop behind
/// them; a backdrop that kept the title bar's safe area started about 31 pt down, and the window's own background
/// showed above it as a band behind the window buttons and the top of the window bar.
@MainActor
final class WindowBackdropSafeAreaTests: XCTestCase {
    /// The title bar's height over a full-size content view, as QA measured the band.
    private static let titleBar = 31.0

    /// The window's shape: a sidebar and a page laid out from the top edge, on one backdrop.
    private struct WindowShape: View {
        var body: some View {
            HStack(spacing: 0) {
                Color.clear.frame(width: 220)
                VStack(spacing: 0) { Color.clear }
            }
            .ignoresSafeArea(.container, edges: .top)
            .windowBackdrop()
        }
    }

    /// The share of opaque pixels in the band `rows` points high at the top, over the sidebar and the page.
    private func coverage(_ scheme: ColorScheme) throws -> (sidebar: Double, page: Double, below: Double) {
        let host = NSHostingView(rootView: WindowShape().environment(\.colorScheme, scheme))
        host.frame = NSRect(x: 0, y: 0, width: 800, height: 300)
        host.additionalSafeAreaInsets = NSEdgeInsets(top: Self.titleBar, left: 0, bottom: 0, right: 0)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(host.safeAreaInsets.top, Self.titleBar, "the test's title bar is in the view's safe area")
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let scale = Double(rep.pixelsHigh) / host.bounds.height
        func opaque(x: ClosedRange<Double>, y: ClosedRange<Double>) -> Double {
            var opaque = 0, all = 0
            for py in stride(from: Int(y.lowerBound * scale), to: Int(y.upperBound * scale), by: 2) {
                for px in stride(from: Int(x.lowerBound * scale), to: Int(x.upperBound * scale), by: 4) {
                    all += 1
                    if (rep.colorAt(x: px, y: py)?.alphaComponent ?? 0) > 0.99 { opaque += 1 }
                }
            }
            return Double(opaque) / Double(max(all, 1))
        }
        return (
            opaque(x: 0...220, y: 0...Self.titleBar),
            opaque(x: 220...800, y: 0...Self.titleBar),
            opaque(x: 0...800, y: 60...120)
        )
    }

    func testTheBackdropFillsTheTitleBarsBandOverTheSidebarAndThePageInDarkAndLight() throws {
        for scheme in [ColorScheme.dark, .light] {
            let band = try coverage(scheme)
            XCTAssertEqual(band.below, 1, "\(scheme): the backdrop is drawn under the title bar")
            XCTAssertEqual(band.sidebar, 1, "\(scheme): the backdrop runs behind the window buttons, to the top edge")
            XCTAssertEqual(band.page, 1, "\(scheme): the backdrop runs behind the window bar, to the top edge")
        }
    }
}
