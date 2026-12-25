import AppKit
import SwiftUI
import XCTest
@testable import SymphonyBarCore
@testable import SymphonyBarUI

/// The Infrastructure section's views: their grids, and what the keyboard presses on their sheets.
@MainActor
final class RepoInfrastructureViewTests: XCTestCase {
    private func fittingSize(_ view: some View) -> CGSize {
        let host = NSHostingView(rootView: view)
        host.layoutSubtreeIfNeeded()
        return host.fittingSize
    }

    /// The cards are never narrower than the least width, nor spread over columns they don't fill.
    func testTheCardGridTakesAsManyColumnsAsFitItsCards() {
        let least = DesignTokens.RepoInfrastructure.cardMinWidth
        let grid = CardGrid(minWidth: least, spacing: DesignTokens.RepoInfrastructure.cardGap)
        XCTAssertEqual(grid.columns(800, cells: 5).count, 2)
        XCTAssertEqual(grid.columns(800, cells: 1).count, 1)
        XCTAssertEqual(grid.columns(200, cells: 5).count, 1)
        XCTAssertEqual(grid.columns(.infinity, cells: 5).count, 5)
        for width in stride(from: least, through: 1400, by: 50) { XCTAssertGreaterThanOrEqual(grid.columns(width, cells: 6).width, least) }
    }

    /// A table's columns fill its width, the fixed ones at theirs.
    func testATablesColumnsFillItsWidth() {
        let tokens = DesignTokens.RepoInfrastructure.self
        for columns in [tokens.versionColumns, tokens.variableColumns] {
            for width in [700.0, 922, 1018] {
                XCTAssertEqual(DesignTokens.RepoInfrastructure.Column.widths(columns, in: width).reduce(0, +), width, accuracy: 0.5)
            }
        }
    }

    /// The whole page takes the width it gets, from a laptop's to the page's widest.
    func testThePageIsNoWiderThanItsWindow() throws {
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/repo-infrastructure", isDirectory: true)
        let data = { (path: String) in try Data(contentsOf: fixtures.appendingPathComponent("\(path).json")) }
        let section = RepoInfrastructure(
            environments: try XCTUnwrap(InfrastructureEnvironments.decode(data("environments/behind"))),
            hosts: try XCTUnwrap(InfrastructureHosts.decode(data("hosts"))), now: Date()
        )
        var form = EnvironmentForm(repositoryID: "shop", setup: EnvironmentSetup.decode(try data("setup/two-web-apps")))
        form.answered(try XCTUnwrap(EnvironmentCheck.decode(data("check/two-web-apps"))), about: try XCTUnwrap(form.draft))
        let detail = try XCTUnwrap(EnvironmentDetail.decode(data("environment/variable-missing")))
        let environment = RepoInfrastructureContent(repository: "shop", section: section, openedID: detail.environmentID, detail: detail)
        let cards = RepoInfrastructureContent(repository: "shop", section: section)
        for content in EnvironmentTab.allCases.map({ environment.on($0) }) + [cards, RepoInfrastructureContent(repository: "shop", section: section, form: form)] {
            for width in [920.0, 1145, 2165] {
                let page = RepoInfrastructureView(content: content, actions: .none, scrolls: false).environment(\.offscreenSnapshot, true)
                let size = fittingSize(page.frame(width: width))
                XCTAssertLessThanOrEqual(Double(size.width), width + 0.5)
                XCTAssertGreaterThan(size.height, 400)
            }
        }
    }

    /// A title keeps its height with a button beside it, so its card stands as far under it.
    func testAButtonBesideATitleMovesNoCard() {
        let alone = InfrastructureBlock(title: "Versions") { Color.clear.frame(height: 44) }
        let withButton = InfrastructureBlock(title: "Versions") { InfrastructureButton("Deploy Latest…", size: .small) {} } content: { Color.clear.frame(height: 44) }
        XCTAssertEqual(fittingSize(alone.frame(width: 700)).height, fittingSize(withButton.frame(width: 700)).height)
    }

    /// Return pressed twice on Check Again must not deploy the plan that came in between.
    func testReturnChecksAgainAndNeverDeploys() throws {
        let version = VersionSummary(commit: "b81e6f2")
        let plan = InfrastructureDeployPlan(kind: .deploy, version: version)
        var pressed: [String] = []
        var actions = RepoInfrastructureActions()
        actions.confirmDeploy = { pressed.append("deploy") }
        actions.checkDeployAgain = { pressed.append("check") }
        for phase in [InfrastructureDeploySheet.Phase.refused([InfrastructureProblem("No image.")]), .ready(plan)] {
            let sheet = InfrastructureDeploySheetView(
                sheet: InfrastructureDeploySheet(environmentID: "e", name: "production", version: version, phase: phase), section: nil, actions: actions
            )
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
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
                sheet: InfrastructureMoveSheet(environmentID: "e", name: "production", targets: [.init(id: "b", label: HostLabel("b"))], targetID: "b", phase: phase),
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
}
