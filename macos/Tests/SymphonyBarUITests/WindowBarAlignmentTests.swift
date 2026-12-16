import AppKit
import SwiftUI
import SymphonyBarCore
@testable import SymphonyBarUI
import XCTest
@testable import SymphonyBar

/// SY-46, the Director's decision of 16 December: there is one page padding, `--space-8` from the page column's
/// leading edge, and one page container that owns it. The window bar's sidebar toggle glyph starts there on every page
/// and at every width, and never follows a page's centred column; everything left-aligned on a page starts there too,
/// a bar or a menu by its wrapper (the Journal control bar's panel, Settings' section list's current row).
///
/// Each page is the app's own, drawn by the window's own content (the sidebar, the window bar over the page in the page
/// container, the status line: everything the window draws but its painted backdrop) and read from the QA fixtures the
/// app reads in QA mode, in an unshown window (Home's drawer is an inspector, whose split view resolves its geometry
/// only in a window). Measured in window space, from the drawing: the first ink right of the sidebar.
@MainActor
final class WindowBarAlignmentTests: XCTestCase {
    private static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/director-app")

    private static let narrowWindow = CGFloat(DesignTokens.Layout.minWindowWidth)
    /// Wider than Home's column beside the sidebar, so Home centres it.
    private static let wideWindow: CGFloat = 2560
    private static let windowHeight = CGFloat(DesignTokens.Layout.minWindowHeight)
    private static let barHeight = CGFloat(DesignTokens.WindowBar.height)
    private static let sidebar = CGFloat(DesignTokens.Layout.sidebarWidth)
    /// Where the page's one padding is in the window, with the sidebar open.
    private static let padding = sidebar + CGFloat(DesignTokens.Page.inset)

    // MARK: - The window, on the fixtures

    /// A page of the window: what the sidebar (or a link) opens, on the fixture that holds its story.
    private struct Page: CustomStringConvertible {
        let name: String
        var fixture = "_base"
        var view: SymphonyView = .overview
        var open: (SymphonyWindowModel) -> Void = { _ in }
        /// The faintest paint that counts: the section lists' current row is a faint tint, and it is what aligns.
        var alpha: CGFloat = 0.3

        var description: String { name }
    }

    /// Every page of the window (the Director's list, 16 December): Home, the Journal, Work's two tabs, Insights' tabs,
    /// Setup, Repos, Runs, Providers, Diagnostics, Settings, a ticket's page and a pull request's page.
    private static let pages: [Page] = [
        Page(name: "Home", fixture: "home-queue-done-week", view: .overview),
        Page(name: "Journal", fixture: "journal", view: .journal),
        Page(name: "Initiatives", fixture: "initiative-story", view: .initiatives),
        Page(name: "Tickets", fixture: "tickets", view: .tickets),
        Page(name: "Usage", fixture: "insights", view: .usage),
        Page(name: "Quality", fixture: "insights", view: .quality),
        Page(name: "Shipped", fixture: "insights", view: .shipped),
        Page(name: "Audit", fixture: "audit", view: .audit),
        Page(name: "Setup", view: .setup),
        Page(name: "Repos", view: .repos),
        // Runs edits the run profiles of a symphony.yml; the model lists stay unread, so nothing leaves the test.
        Page(name: "Runs", fixture: "repos-page", view: .runs, open: { model in
            model.configPath = { WindowBarAlignmentTests.fixtures.appendingPathComponent("repos-page/config/symphony.yml").path }
            model.runsPage.listsRequested = true
        }),
        Page(name: "Providers", fixture: "providers", view: .providers),
        Page(name: "Diagnostics", fixture: "running", view: .diagnostics),
        Page(name: "Settings", view: .settings, alpha: 0.01),
        Page(name: "Ticket page", fixture: "ticket-page", view: .overview, open: { $0.openTicket("TP-1244") }),
        Page(name: "Pull request page", fixture: "pull-request", view: .overview, open: {
            $0.openPullRequest(PullRequestPlace(repoKey: "symphony", number: 448), url: nil)
        }),
    ]

    /// The window's model on `fixture`, as the app builds it in QA mode, with Settings' form on stores of its own.
    private func model(_ page: Page, sidebarShown: Bool) throws -> SymphonyWindowModel {
        let directory = Self.fixtures.appendingPathComponent(page.fixture)
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.path), "no fixture \(page.fixture)")
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("window-bar-\(UUID().uuidString).jsonl")
        let fixtures = APIFixtures(
            directory: directory, requestLog: log, bundledBase: Self.fixtures.appendingPathComponent("_base"), appBuild: nil
        )
        let transport = fixtures.transport
        let base: () -> URL? = { APIFixtures.baseURL }
        let client = LiveAPIClient(
            fetch: LiveAPIClient.fetch(base: base, transport: transport),
            conditional: LiveAPIClient.conditionalFetch(base: base, transport: transport)
        )
        let model = SymphonyWindowModel(
            client: client, eventStream: EventStream(base: base, connect: EventStream.buffered(transport)), selection: page.view
        )
        let settings = SettingsPage(secrets: SecretsReader { SecretSettings() }, updates: UpdatePoller())
        settings.readForm = { secrets, changed in
            SettingsViewModel(
                store: SettingsStore(defaults: MemoryDefaults(), secrets: MemorySecrets()), secrets: secrets, loginItem: NoLoginItem(),
                onSecretsChanged: changed
            )
        }
        model.settingsPage = settings
        model.reposPage = ReposPageHost(secrets: SecretsReader { SecretSettings() })
        model.sidebarCollapsed = !sidebarShown
        model.state = .connected
        client.refresh()
        page.open(model)
        return model
    }

    /// The window `width` pt wide showing `page`, drawn by AppKit once what it reads has settled.
    private func windowImage(_ page: Page, sidebarShown: Bool = true, width: CGFloat) throws -> (NSBitmapImageRep, CGFloat) {
        let model = try model(page, sidebarShown: sidebarShown)
        let host = NSHostingView(rootView: SymphonyWindowContent(model: model, client: model.client).environment(\.offscreenSnapshot, true))
        host.frame = NSRect(x: 0, y: 0, width: width, height: Self.windowHeight)
        // In a window, never shown: the inspector's split view resolves geometry across its hosting views only there.
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: true)
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil }
        // The reads answer from files, a page's own reads after the state's: the page is measured once the window's top
        // (the bar and the band under it, where the page's left edge is) has held still for a few frames after the
        // reads had time to land, or after six seconds. The status line and live durations below may still move.
        let start = Date()
        var last: Data?
        var still = 0
        var image: (NSBitmapImageRep, CGFloat)?
        for _ in 0..<60 where still < 3 || Date().timeIntervalSince(start) < 1.5 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            host.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            let scale = CGFloat(rep.pixelsWide) / width
            let top = rep.bitmapData.map { Data(bytes: $0, count: rep.bytesPerRow * Int(Self.contentRows.upperBound * scale)) }
            still = top != nil && top == last ? still + 1 : 0
            last = top
            image = (rep, scale)
        }
        return try XCTUnwrap(image)
    }

    /// The page's band under the window bar, where its first left-aligned content is: a control bar's panel, a section
    /// list, a heading.
    private static let contentRows = (barHeight + 2)...(barHeight + 160)

    /// The first column from `from` (points from the window's left edge) with ink at least `alpha` opaque in the rows
    /// `rows` (points from the top).
    private func firstInk(_ rep: NSBitmapImageRep, scale: CGFloat, from: CGFloat = 0, rows: ClosedRange<CGFloat>, alpha: CGFloat = 0.3) -> CGFloat? {
        for x in Int(from * scale)..<rep.pixelsWide {
            for y in Int(rows.lowerBound * scale)...Int(rows.upperBound * scale) {
                if let color = rep.colorAt(x: x, y: y), color.alphaComponent > alpha { return CGFloat(x) / scale }
            }
        }
        return nil
    }

    /// The toggle's glyph: the bar's first control, the first ink in its band right of the sidebar.
    private func glyph(_ rep: NSBitmapImageRep, scale: CGFloat, sidebarShown: Bool = true) -> CGFloat? {
        firstInk(rep, scale: scale, from: sidebarShown ? Self.sidebar + 2 : 0, rows: 8...(Self.barHeight - 8))
    }

    // MARK: - Every page at the one padding

    func testAtTheMinimumWindowEveryPageStartsAtThePaddingWithTheTogglesGlyph() throws {
        for page in Self.pages {
            let (rep, scale) = try windowImage(page, width: Self.narrowWindow)
            let glyph = try XCTUnwrap(glyph(rep, scale: scale), "\(page): no toggle drawn")
            let content = try XCTUnwrap(
                firstInk(rep, scale: scale, from: Self.sidebar + 2, rows: Self.contentRows, alpha: page.alpha), "\(page): nothing drawn"
            )
            XCTAssertEqual(glyph, Self.padding, accuracy: 1.5, "\(page): the toggle's glyph starts 32 pt into the page column")
            XCTAssertEqual(content, Self.padding, accuracy: 1.5, "\(page): its left edge is at the page's padding")
        }
    }

    func testInAWindowWiderThanHomesColumnTheToggleStaysAtThePaddingAndHomesHeadingsStartRightOfIt() throws {
        let home = try XCTUnwrap(Self.pages.first { $0.view == .overview && $0.fixture == "home-queue-done-week" })
        let column = Self.wideWindow - Self.sidebar
        XCTAssertGreaterThan(column, CGFloat(DesignTokens.Layout.homeMaxWidth))
        let (rep, scale) = try windowImage(home, width: Self.wideWindow)
        let glyph = try XCTUnwrap(glyph(rep, scale: scale), "no toggle drawn")
        let headings = try XCTUnwrap(firstInk(rep, scale: scale, from: Self.sidebar + 2, rows: Self.contentRows), "Home drew nothing")
        let centred = Self.sidebar + (column - CGFloat(DesignTokens.Layout.homeMaxWidth)) / 2 + CGFloat(DesignTokens.Page.inset)
        // A host that shows scrollers always (a CI machine with no trackpad) gives the column up to half a scroller's width
        // more or less than one with overlay scrollers, so the centring is judged to that much.
        let scroller = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
        XCTAssertEqual(
            headings, centred, accuracy: 1.5 + scroller / 2 + 1, "Home's column is centred in the container, its sections at the padding inside it"
        )
        XCTAssertEqual(glyph, Self.padding, accuracy: 1.5, "the bar never follows the centred column")
        XCTAssertGreaterThan(headings - glyph, 100, "Home's headings start well right of the toggle")
    }

    func testOnAnyPageAWideWindowLeavesTheTogglesGlyphAtThePadding() throws {
        for page in Self.pages where ["Journal", "Settings", "Ticket page"].contains(page.name) {
            let (rep, scale) = try windowImage(page, width: Self.wideWindow)
            let glyph = try XCTUnwrap(glyph(rep, scale: scale), "\(page): no toggle drawn")
            XCTAssertEqual(glyph, Self.padding, accuracy: 1.5, "\(page)")
        }
    }

    func testWithTheSidebarFoldedTheTogglesGlyphClearsTheWindowsButtons() throws {
        for page in Self.pages where ["Home", "Journal", "Settings"].contains(page.name) {
            for width in [Self.narrowWindow, Self.wideWindow] {
                let (rep, scale) = try windowImage(page, sidebarShown: false, width: width)
                let glyph = try XCTUnwrap(glyph(rep, scale: scale, sidebarShown: false), "\(page): no toggle drawn")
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

// MARK: - Settings' stores, of the test's own

/// Settings' saved values, in memory: the test never reads the Mac's own.
private final class MemoryDefaults: KeyValueStore {
    var values: [String: Any] = [:]

    func object(forKey defaultName: String) -> Any? { values[defaultName] }
    func set(_ value: Any?, forKey defaultName: String) { values[defaultName] = value }
}

/// Settings' secrets, in memory: the test never reads the Keychain.
private final class MemorySecrets: SecretStore {
    var values: [String: String] = [:]

    func value(forAccount account: String) throws -> String? { values[account] }
    func setValue(_ value: String, forAccount account: String) throws { values[account] = value }
    func removeValue(forAccount account: String) throws { values[account] = nil }
    func accounts() throws -> [String] { values.keys.sorted() }
}

/// The app as a login item, never registered.
private final class NoLoginItem: LoginItemService {
    var status: LoginItemStatus { .notRegistered }
    func register() throws {}
    func unregister() throws {}
}
