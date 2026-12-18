import AppKit
import SwiftUI
import XCTest
@testable import SymphonyBarCore
@testable import SymphonyBarUI

/// The Repos page's Infrastructure section (SY-9), drawn: the live state's Services row keeps each service whole on
/// one line, from the laptop's narrow content to the desktop's wide one (QA found Work/er and Postgr/es broken).
@MainActor
final class RepoInfrastructureViewTests: XCTestCase {
    private static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/director-app", isDirectory: true)

    private static func data(_ name: String) throws -> Data {
        let own = fixtures.appendingPathComponent("repos-infrastructure/api/v1/infrastructure/\(name).json")
        let base = fixtures.appendingPathComponent("_base/api/v1/infrastructure/\(name).json")
        return try Data(contentsOf: FileManager.default.fileExists(atPath: own.path) ? own : base)
    }

    /// The section as the fixture QA walks draws it.
    private func section() throws -> RepoInfrastructure {
        RepoInfrastructure(
            providers: try XCTUnwrap(InfrastructureProviders.decode(Self.data("providers"))),
            hosts: try XCTUnwrap(InfrastructureHosts.decode(Self.data("hosts"))),
            environments: try XCTUnwrap(InfrastructureEnvironments.decode(Self.data("environments"))),
            now: ISO8601DateFormatter().date(from: "2026-12-03T06:15:00Z")!
        )
    }

    /// The section's content width, from a laptop's (the 1440 pt window beside the sidebar and the repositories) to
    /// the page's widest.
    private static let contentWidths = Array(stride(from: 480.0, through: DesignTokens.ReposPage.contentMaxWidth, by: 20.0))

    /// mayor-profile's production services, as the fixture QA walks reports them.
    private func health() throws -> [RepoInfrastructure.ServiceHealth] {
        let section = try section()
        let featured = try XCTUnwrap(section.featured("mayor-profile"))
        let health = section.health(featured)
        XCTAssertEqual(health.count, InfrastructureCatalogue.allCases.count)
        return health
    }

    private func fittingSize(_ view: some View) -> CGSize {
        let host = NSHostingView(rootView: view)
        host.layoutSubtreeIfNeeded()
        return host.fittingSize
    }

    func testEachServiceChipIsWholeOnOneLine() throws {
        let height = DesignTokens.RepoInfrastructure.serviceHeight
        for service in try health() {
            let named = fittingSize(InfrastructureServiceChip(service: service))
            let bare = fittingSize(InfrastructureServiceChip(service: service, named: false))
            XCTAssertEqual(Double(named.height), height, accuracy: 0.5, service.service.title)
            XCTAssertEqual(Double(bare.height), height, accuracy: 0.5, service.service.title)
            XCTAssertGreaterThan(named.width, bare.width, "\(service.service.title) draws its name")
        }
    }

    /// From a laptop's narrow content (the 1440 pt window beside the sidebar and the repositories) to a desktop's
    /// wide one, the Services row is one line of whole chips, never wider than the width it gets.
    func testTheServicesRowStaysOneLineAtTheLaptopAndDesktopWidths() throws {
        let health = try health()
        let rowTokens = DesignTokens.SettingsRow.self
        let oneLine = DesignTokens.RepoInfrastructure.serviceHeight + 2 * rowTokens.verticalPadding
        let named = fittingSize(HStack(spacing: DesignTokens.RepoInfrastructure.servicesGap) {
            ForEach(health) { InfrastructureServiceChip(service: $0) }
        }).width
        for width in stride(from: 360.0, through: 1200.0, by: 40.0) {
            let row = SettingsRow("Services", labelMinWidth: DesignTokens.RepoInfrastructure.servicesLabelWidth) {
                InfrastructureServicesLine(health: health)
            }
            let size = fittingSize(row.frame(width: width))
            XCTAssertLessThanOrEqual(Double(size.height), oneLine + 1, "one line at \(width) pt")
            XCTAssertLessThanOrEqual(Double(size.width), width + 0.5, "no wider than \(width) pt")
            let line = fittingSize(InfrastructureServicesLine(health: health).frame(width: width))
            XCTAssertEqual(Double(line.height), DesignTokens.RepoInfrastructure.serviceHeight, accuracy: 0.5, "whole chips at \(width) pt")
        }
        XCTAssertLessThan(Double(named), 600, "the names fit the laptop's content")
    }

    /// The Situation line after a Save (c13): who saved it and when are drawn whole, from a laptop's narrow content
    /// to a desktop's wide one; where the line is too narrow for the buttons beside it, they go under it.
    func testTheHeadLineAfterSaveKeepsWhoSavedItAndWhenAtTheLaptopAndDesktopWidths() {
        let saved = RepoInfrastructure.Situation(
            status: .you, word: "Revision 1 saved", cause: "production on br-se1-a · not applied yet", age: "by admin · 0 s ago",
            live: false
        )
        let whole = fittingSize(InfrastructureSituationLine(situation: saved).fixedSize())
        XCTAssertLessThan(Double(whole.width), 520, "the whole line fits the laptop's content")
        let control = DesignTokens.ReposPage.rowControl.height
        for width in stride(from: 360.0, through: 1200.0, by: 40.0) {
            let head = InfrastructureHeadLine(situation: saved, editable: nil, actions: .none)
            let size = fittingSize(head.frame(width: width))
            XCTAssertLessThanOrEqual(Double(size.width), width + 0.5, "no wider than \(width) pt")
            XCTAssertLessThanOrEqual(Double(size.height), 2 * control + DesignTokens.Space.s3 + 1, "at most two lines at \(width) pt")
            if width >= 520 {
                let line = fittingSize(InfrastructureSituationLine(situation: saved).frame(width: width))
                XCTAssertEqual(Double(line.height), Double(whole.height), accuracy: 0.5, "one line at \(width) pt")
            }
        }
        // Too narrow for all of it, the place is cut short and who and when stay whole.
        let narrow = fittingSize(InfrastructureSituationLine(situation: saved).frame(width: 300))
        XCTAssertEqual(Double(narrow.height), Double(whole.height), accuracy: 0.5)
        XCTAssertGreaterThan(Double(whole.width), 300 + 1)
    }

    /// An environment's line keeps its host, its revision and its state whole at a laptop's content width (QA saw
    /// windows-vm · o… and staging….com.br).
    func testAnEnvironmentLineKeepsItsCellsWholeAtTheLaptopWidth() {
        let row = RepoInfrastructure.EnvironmentRow(
            id: "env_staging", name: "staging", status: .done, live: true, domain: "staging.mayor.com.br", host: "windows-vm",
            state: "Live · 4 h ago", versionedState: "Live · 3f9c1d7 · 4 h ago", deployTitle: "Deploy…", deployFirst: false
        )
        let oneLine = fittingSize(InfrastructureEnvironmentLine(row: row, rows: [row]).frame(width: 1200))
        for width in stride(from: 520.0, through: 1200.0, by: 40.0) {
            let size = fittingSize(InfrastructureEnvironmentLine(row: row, rows: [row]).frame(width: width))
            XCTAssertEqual(Double(size.height), Double(oneLine.height), accuracy: 0.5, "one line at \(width) pt")
            XCTAssertLessThanOrEqual(Double(size.width), width + 0.5, "no wider than \(width) pt")
        }
    }

    /// At the smallest window a line keeps every domain whole, with the longest state a row reads: a site held by its
    /// move. Its line is as wide as the section's group: the window less the sidebar, the page's sides, the repos'
    /// list and the section menu.
    func testAnEnvironmentLineKeepsEveryDomainWholeAtTheSmallestWindow() {
        let page = DesignTokens.ReposPage.self
        let menu = fittingSize(SectionList(ReposPageView.sectionEntries, current: RepoSection.infrastructure, select: { _ in }).fixedSize())
        let width = DesignTokens.Layout.minWindowWidth - DesignTokens.Layout.sidebarWidth - 2 * DesignTokens.Page.inset - page.listWidth
            - page.columnGap - Double(menu.width) - page.sectionGap
        let held = RepoInfrastructure.EnvironmentRow(
            id: "env_production", name: "production", status: .working, live: true, domain: "mayor.com.br", host: "linux-vm",
            state: "Down for maintenance", versionedState: "Down for maintenance · 3f9c1d7", deployTitle: nil, deployFirst: false
        )
        let staging = RepoInfrastructure.EnvironmentRow(
            id: "env_staging", name: "staging", status: .done, live: true, domain: "staging.mayor.com.br", host: "br-se1-a",
            state: "Live · 4 h ago", versionedState: "Live · 3f9c1d7 · 4 h ago", deployTitle: "Deploy…", deployFirst: false
        )
        for row in [held, staging] {
            let line = InfrastructureEnvironmentLine(row: row, rows: [held, staging])
            let tightest = fittingSize(SettingsLine { line.cells(\.state, gap: DesignTokens.Space.s2) }.fixedSize())
            XCTAssertLessThanOrEqual(Double(tightest.width), width, "\(row.name)'s line whole in \(width) pt")
        }
    }

    /// Return pressed twice on Check Again must not deploy the plan that came in between.
    func testReturnChecksAgainAndNeverDeploys() throws {
        let plan = InfrastructureDeployPlan(commit: "b81e6f2", title: nil, changes: [])
        var pressed: [String] = []
        for phase in [InfrastructureDeploySheet.Phase.refused([InfrastructureProblem("No image.")]), .ready(plan)] {
            let sheet = InfrastructureDeploySheetView(
                sheet: InfrastructureDeploySheet(environmentID: "e", name: "production", phase: phase), confirm: { pressed.append("deploy") },
                cancel: {}, checkAgain: { pressed.append("check") }
            )
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: sheet)
            window.contentView?.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            let key = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: true, keyCode: 36
            ))
            _ = window.performKeyEquivalent(with: key)
            window.close()
        }
        XCTAssertEqual(pressed, ["check"])
    }

    /// Return pressed twice on Check Again must not move the site.
    func testReturnNeverMovesASiteNorRemovesItsOldCopy() throws {
        let plan = InfrastructureMovePlan(from: "a", to: "b", steps: ["Get b ready"], savingOffSeconds: 60, data: [], digest: "d")
        var pressed: [String] = []
        let sheet = { (phase: InfrastructureMoveSheet.Phase) in
            AnyView(InfrastructureMoveSheetView(
                sheet: InfrastructureMoveSheet(environmentID: "e", name: "production", targets: [.init(id: "b", name: "b")], targetID: "b", phase: phase),
                confirm: { pressed.append("move") }, cancel: {}, checkAgain: { pressed.append("check") }
            ))
        }
        let oldCopy = AnyView(InfrastructureOldCopySheetView(sheet: InfrastructureOldCopySheet(moveID: "m", site: "shop production", host: "a"), confirm: { pressed.append("remove") }, cancel: {}))
        for view in [sheet(.refused(["b is silent."])), sheet(.ready(plan)), oldCopy] {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: view)
            window.contentView?.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            let key = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: true, keyCode: 36
            ))
            _ = window.performKeyEquivalent(with: key)
            window.close()
        }
        XCTAssertEqual(pressed, ["check"])
    }

    /// The host step's cards sit two across at the page's widest, as the prototype's `minmax(290px, 1fr)` host grid
    /// does, never narrower than 290 pt (QA saw three 250 pt cards cutting their text).
    func testTheCardGridTakesThePrototypesColumns() {
        let cards = InfrastructureCardGrid(minWidth: DesignTokens.RepoInfrastructure.cardMinWidth)
        XCTAssertEqual(cards.columns(DesignTokens.ReposPage.contentMaxWidth).count, 2)
        XCTAssertEqual(cards.columns(480).count, 1)
        let tiles = InfrastructureCardGrid(minWidth: DesignTokens.RepoInfrastructure.tileMinWidth)
        XCTAssertEqual(tiles.columns(DesignTokens.ReposPage.contentMaxWidth).count, 3)
        for width in Self.contentWidths {
            XCTAssertGreaterThanOrEqual(cards.columns(width).width, DesignTokens.RepoInfrastructure.cardMinWidth, "\(width) pt")
            XCTAssertGreaterThanOrEqual(tiles.columns(width).width, DesignTokens.RepoInfrastructure.tileMinWidth, "\(width) pt")
        }
    }

    /// Every host card says its name, its size, what runs on it and the new host's dated price line in full at its
    /// column's width: a line longer than the column wraps onto a second one in place of being cut.
    func testEachHostCardShowsItsNameAndItsLineWholeAtItsColumnsWidth() throws {
        let section = try section()
        let accountID = "pac_01M8X6A"
        let newHost = try XCTUnwrap(section.newHost(accountID))
        var contents = section.hostCards(accountID).map { ListCardContent(title: $0.name, fact: $0.price, status: .done, statusLine: $0.line) }
        XCTAssertFalse(contents.isEmpty)
        XCTAssertTrue(contents.contains { $0.statusLine.contains("mayor-profile") }, "what runs on the host")
        contents.append(ListCardContent(title: newHost.title, fact: "from R$ 103", status: .idle, statusLine: newHost.line))
        let grid = InfrastructureCardGrid(minWidth: DesignTokens.RepoInfrastructure.cardMinWidth)
        let secondary = fittingSize(Text("Ag").textStyle(.secondary).fixedSize()).height
        for content in contents {
            let wide = fittingSize(ListCardFace(content, reduceMotion: true, wraps: true).fixedSize())
            for width in Self.contentWidths {
                let column = grid.columns(width).width
                let card = fittingSize(ListCardFace(content, reduceMotion: true, wraps: true).frame(width: column))
                XCTAssertLessThanOrEqual(Double(card.width), column + 0.5, "\(content.title) at \(width) pt")
                if Double(wide.width) > column + 0.5 {
                    // Too narrow for one line: the text takes more lines, it is never cut.
                    XCTAssertGreaterThan(Double(card.height), Double(wide.height) + Double(secondary) / 2, "\(content.title) wraps at \(width) pt")
                } else {
                    XCTAssertEqual(Double(card.height), Double(wide.height), accuracy: 0.5, "\(content.title) at \(width) pt")
                }
            }
        }
        // The new host's dated price line is longer than any column: it wraps at every width.
        let line = fittingSize(Text(newHost.line).textStyle(.secondary).fixedSize()).width
        XCTAssertGreaterThan(Double(line), grid.columns(DesignTokens.ReposPage.contentMaxWidth).width - 40)
    }

    /// The service tiles of a row share the row's height, so their bottom edges line up (QA measured 122, 138 and
    /// 120 pt in one row).
    func testTheServiceTilesOfARowShareItsHeight() throws {
        let draft = InfrastructureDraft(repositoryID: "docs-site", name: "production")
        let heights = TileHeights()
        let layout = InfrastructureCardGrid(minWidth: DesignTokens.RepoInfrastructure.tileMinWidth)
        let grid = layout {
            ForEach(InfrastructureCatalogue.allCases) { service in
                InfrastructureServiceTile(service: service, draft: draft.services[service] ?? .init(on: false)) { _ in }
                    .onGeometryChange(for: CGFloat.self, of: { $0.size.height }, action: { heights.values[service] = $0 })
            }
        }
        for width in Self.contentWidths {
            heights.values = [:]
            _ = fittingSize(grid.frame(width: width))
            let columns = layout.columns(width).count
            let services = InfrastructureCatalogue.allCases
            XCTAssertEqual(heights.values.count, services.count, "every tile drawn at \(width) pt")
            for start in stride(from: 0, to: services.count, by: columns) {
                let row = services[start ..< min(start + columns, services.count)].compactMap { heights.values[$0] }
                XCTAssertEqual(Double(row.max() ?? 0), Double(row.min() ?? 0), accuracy: 0.5, "row at \(start) at \(width) pt")
            }
        }
    }

    /// The domain provider's check line (Checked 5 min ago) reads whole beside its pop-up from a laptop's content to
    /// the page's widest: the row has room for it, and it is drawn at its full width.
    func testTheDomainCheckLineIsWholeBesideItsPopUp() throws {
        let section = try section()
        let account = try XCTUnwrap(section.domainAccounts.first)
        let check = try XCTUnwrap(section.domainCheck(account.id))
        XCTAssertTrue(check.line.hasPrefix("Checked"), check.line)
        let provider = InfrastructureDomainProvider(
            check: check, selection: .constant(account.id), choices: section.domainAccounts.map { PopUpChoice($0.id, $0.name) }
        )
        let whole = fittingSize(provider.fixedSize()).width
        let rowTokens = DesignTokens.SettingsRow.self
        let labelFont = DesignTokens.TypeStyle.font(size: rowTokens.labelSize, weight: rowTokens.labelWeight)
        let label = fittingSize(Text("Domain provider").font(labelFont).fixedSize()).width
        for width in Self.contentWidths {
            let row = fittingSize(SettingsRow("Domain provider") { provider }.frame(width: width))
            XCTAssertLessThanOrEqual(Double(row.width), width + 0.5, "no wider than \(width) pt")
            let room = width - 2 * rowTokens.horizontalPadding - rowTokens.columnGap - Double(label)
            XCTAssertLessThanOrEqual(Double(whole), room, "the line fits beside its label at \(width) pt")
            let drawn = fittingSize(provider.frame(width: width - 2 * rowTokens.horizontalPadding - rowTokens.columnGap - Double(label))).width
            XCTAssertGreaterThanOrEqual(Double(drawn), Double(whole) - 0.5, "drawn whole at \(width) pt")
        }
    }

    /// The environment step's cost line reads "On a new cloud-bs1.small host on Magalu · main" whole, with the price
    /// and its date whole at its end, on one line at the laptop's content width and wider (QA saw "· main" wrap); where
    /// the content is narrower, the price goes under the host whole, and nothing is cut or broken mid-word.
    func testTheCostLineStaysOneLineWithItsPriceAtItsEnd() throws {
        let section = try section()
        var draft = InfrastructureDraft(repositoryID: "docs-site", name: "production", accountID: "pac_01M8X6A")
        draft.host = .new(region: "br-se1", sizeID: "cloud-bs1.small")
        let cost = try XCTUnwrap(section.cost(draft))
        XCTAssertTrue(cost.host.hasSuffix("Magalu · main"), cost.host)
        XCTAssertTrue(cost.cost.contains("list price on"), cost.cost)
        let padding = 2 * DesignTokens.SettingsRow.horizontalPadding
        let whole = fittingSize(InfrastructureCostLine(cost: cost).frame(width: 2000))
        let tokens = DesignTokens.ReposPage.self
        let laptop = 1440 - DesignTokens.Layout.sidebarWidth - 2 * DesignTokens.Page.inset - tokens.listWidth - tokens.columnGap
            - DesignTokens.SectionList.width - tokens.sectionGap
        XCTAssertLessThanOrEqual(Double(fittingSize(InfrastructureCostLine(cost: cost).fixedSize()).width), laptop - padding, "one line fits the laptop")
        for width in Self.contentWidths + [min(laptop, tokens.contentMaxWidth)] {
            let line = fittingSize(SettingsLine { InfrastructureCostLine(cost: cost) }.frame(width: width))
            XCTAssertLessThanOrEqual(Double(line.width), width + 0.5, "no wider than \(width) pt")
            let drawn = fittingSize(InfrastructureCostLine(cost: cost).frame(width: width - padding))
            if width >= laptop {
                XCTAssertEqual(Double(drawn.height), Double(whole.height), accuracy: 0.5, "one line at \(width) pt")
            } else {
                XCTAssertLessThanOrEqual(Double(drawn.height), 2 * Double(whole.height) + DesignTokens.Space.s1 + 0.5, "at most two lines at \(width) pt")
            }
        }
    }

}

/// The tiles' heights as the grid placed them.
@MainActor
private final class TileHeights {
    var values: [InfrastructureCatalogue: CGFloat] = [:]
}
