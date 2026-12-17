import AppKit
import XCTest
@testable import SymphonyBar
@testable import SymphonyBarCore

/// What a QA session's request does to the app's own window, which is made and never shown.
@MainActor
final class QAWindowPlacesTests: XCTestCase {
    private nonisolated static let root = FileManager.default.temporaryDirectory.appendingPathComponent("qa-places-\(UUID().uuidString)")

    private var controller: SymphonyWindowController!
    private var repos: ReposPageHost!
    private var settings: SettingsPage!

    override func setUp() async throws {
        continueAfterFailure = false
        // The app picks its stores once, from its environment: QA mode's, never the person's own.
        setenv(QAMode.environmentKey, Self.root.path, 1)
        let stores = AppStores.current
        unsetenv(QAMode.environmentKey)
        XCTAssertEqual(stores.qaMode?.root.path, Self.root.standardizedFileURL.path)
        _ = NSApplication.shared

        let secrets = SecretsReader(load: { SecretSettings() })
        controller = SymphonyWindowController(client: LiveAPIClient(fetch: { _ in .unreachable }))
        repos = ReposPageHost(secrets: secrets)
        settings = SettingsPage(secrets: secrets, updates: UpdatePoller())
        settings.address = SymphonyAddressModel(api: InfrastructureAPI(endpoint: { nil }, transport: { _ in throw URLError(.cannotConnectToHost) }))
        settings.infrastructure = InfrastructureSettings(
            api: InfrastructureAPI(endpoint: { nil }, transport: { _ in throw URLError(.cannotConnectToHost) }), copy: { _ in }
        )
        controller.reposPage = repos
        controller.settingsPage = settings
        controller.makeWindow()
    }

    override func tearDown() async throws {
        controller?.windowWillClose(Notification(name: NSWindow.willCloseNotification))
        try? FileManager.default.removeItem(at: Self.root)
    }

    private var model: SymphonyWindowModel { controller.model! }

    private func open(_ request: QAOpenRequest) async -> QAOpenAnswer? { await controller.qaPlaces?.opened(request) }

    func testAPlaceOpensAsAFirstLaunchOpensItWhateverTheSessionBeforeLeft() async throws {
        let left = model
        left.scope = .repo("web-shop")
        left.insightsSlice.period = .range(from: "2026-11-01", to: "2026-11-07")
        left.ticketSearch = "pay"
        left.ticketViewID = "mine"
        left.ticketSelection = "TP-1"
        left.inspectorShown = false
        left.sidebarCollapsed = true
        left.auditFilter.search = "token"
        left.learningsFilter.search = "flaky"
        left.shippedTab = .learnings
        left.ticketMessage.text = "half a message"
        left.homeQueue.toggleRecentlyDone()
        left.show(.audit)
        repos.model.selection = "web-shop"
        repos.model.section = .allCases.last!
        settings.section = .infrastructure
        settings.infrastructure?.selection = "acc-1"
        settings.address?.editSubdomain("typed")

        let answer = await open(.init(id: 1, page: "tickets"))
        XCTAssertEqual(answer, QAOpenAnswer(id: 1, shown: true))

        let fresh = SymphonyWindowModel(client: model.client, eventStream: model.eventStream, selection: .overview)
        XCTAssertFalse(model === left)
        XCTAssertEqual(model.selection, .tickets)
        XCTAssertEqual(model.scope, .all)
        XCTAssertEqual(model.insightsSlice, InsightsSlice())
        XCTAssertEqual(model.ticketSearch, "")
        XCTAssertNil(model.ticketViewID)
        XCTAssertNil(model.ticketSelection)
        XCTAssertEqual(model.inspectorShown, fresh.inspectorShown)
        XCTAssertEqual(model.sidebarCollapsed, fresh.sidebarCollapsed)
        XCTAssertEqual(model.auditFilter, Audit.Filter())
        XCTAssertEqual(model.learningsFilter, Learnings.Filter())
        XCTAssertEqual(model.shippedTab, .shipped)
        XCTAssertEqual(model.ticketMessage.text, "")
        XCTAssertEqual(model.homeQueue.recentlyDone.choices, RecentlyDoneChoices())
        XCTAssertNil(repos.model.selection)
        XCTAssertEqual(repos.model.section, .first)
        XCTAssertEqual(settings.section, .first)
        XCTAssertNil(settings.infrastructure?.selection)
        XCTAssertEqual(settings.address?.draft, SymphonyAddressDraft())
        // The window opened next, or the app started again, remembers none of it either.
        XCTAssertEqual(OverviewScope.load(from: AppStores.current.defaults), .all)
        XCTAssertEqual(InsightsSlice.load(from: AppStores.current.defaults), InsightsSlice())
    }

    func testTheSheetOpenBeforeClosesAndTheOneAskedForOpens() async throws {
        let first = await open(.init(id: 1, sheet: "pause"))
        XCTAssertEqual(first?.shown, true)
        XCTAssertTrue(model.pauseSheetShown)

        let second = await open(.init(id: 2, sheet: "add-repo"))
        XCTAssertEqual(second?.shown, true)
        XCTAssertFalse(model.pauseSheetShown)
        XCTAssertNotNil(repos.model.addRepo)

        let third = await open(.init(id: 3, page: "audit"))
        XCTAssertEqual(third?.shown, true)
        XCTAssertNil(repos.model.addRepo)
    }

    func testARequestItCannotShowSaysWhyWithinTheTimeItHasInAll() async throws {
        let refused = await open(.init(id: 1, page: "nowhere"))
        XCTAssertTrue(refused?.notFound?.hasPrefix("no page is named nowhere") == true, String(describing: refused))

        // Nothing answers the app: no initiative is ever read.
        let controller = controller!
        let places = QAWindowPlaces(model: model, window: NSWindow(), shownWithin: 0.2) { controller.startContentAnew() }
        defer { places.stop() }
        let started = Date()
        let unread = await places.opened(.init(id: 2, page: "initiatives", item: "TP-9"))
        XCTAssertEqual(unread?.notFound, "no initiative is TP-9: none was read")
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)

        let closed = QAWindowPlaces(model: model, window: NSWindow()) { nil }
        defer { closed.stop() }
        let answer = await closed.opened(.init(id: 3, page: "audit"))
        XCTAssertEqual(answer?.error, "the window closed")
    }

    func testAWindowOpenedAgainDoesNotTakeTheRequestBeforeIt() async throws {
        let file = try XCTUnwrap(AppStores.current.qaMode?.openRequestFile)
        let shown = file.path + ".shown"
        try Data(#"{"id": 1, "page": "audit"}"#.utf8).write(to: file, options: .atomic)
        for _ in 0 ..< 200 where !FileManager.default.fileExists(atPath: shown) { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(model.selection, .audit)

        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification))
        try FileManager.default.removeItem(atPath: shown)
        controller.makeWindow()
        model.show(.tickets)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(model.selection, .tickets)
        XCTAssertFalse(FileManager.default.fileExists(atPath: shown))
    }
}
