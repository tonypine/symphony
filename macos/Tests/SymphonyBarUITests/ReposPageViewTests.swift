import AppKit
import SwiftUI
import XCTest
@testable import SymphonyBarCore
@testable import SymphonyBarUI

/// Factory › Repos as a page of the Symphony window (SY-4): the list and the picked repo fit the laptop viewport beside
/// the sidebar, every section draws its groups, the Needs attention box opens a repo with a problem, and the empty
/// list draws why.
@MainActor
final class ReposPageViewTests: XCTestCase {
    private let web = RepoDetail(
        key: "web-shop", isDefault: true, github: "acme/web-shop",
        source: .init(kind: .local, path: "/Projects/web-shop", baseBranch: "main"),
        routing: .init(sentence: "Issues of team SHOP go to web-shop.", fields: [RepoField("Team", "SHOP")]),
        live: .status(
            workflow: RepoField("Status", "Valid"), lastFetch: RepoField("Last fetch", "1m ago"),
            agents: [.init(issueIdentifier: "SHOP-410", worktreePath: "/w/SHOP-410", activity: "Running for 3m")], agentsProblem: nil
        ),
        manualReview: RepoField("Manual review", "On"),
        health: RepoHealth(status: .healthy),
        workflowPath: "/Projects/web-shop/WORKFLOW.md"
    )

    private var broken: RepoDetail {
        var repo = web
        repo.key = "billing-api"
        repo.health = RepoHealth(status: .notWorking, problems: [.init(id: "fetch", severity: .error, title: "The last fetch failed")])
        return repo
    }

    private var page: ReposPage {
        ReposPage(
            window: ReposWindow(chip: .running, content: .repos([web, broken]), issueStates: .defaults), queued: ["web-shop": 4]
        )
    }

    private func fittingSize(_ view: some View) -> CGSize {
        let host = NSHostingView(rootView: view)
        host.layoutSubtreeIfNeeded()
        return host.fittingSize
    }

    func testThePageFitsTheLaptopViewportBesideTheSidebar() {
        let width = 1440 - DesignTokens.Layout.sidebarWidth
        let size = fittingSize(ReposPageView(page: page, selection: "web-shop", actions: .none, scrolls: false).frame(width: width))
        XCTAssertLessThanOrEqual(Double(size.width), width)
        XCTAssertGreaterThan(size.height, 0)
        let tokens = DesignTokens.ReposPage.self
        let main = width - 2 * DesignTokens.Page.inset - tokens.listWidth - tokens.columnGap
        XCTAssertGreaterThan(main, DesignTokens.SectionList.width + 400, "the section menu and the groups fit beside the list")
    }

    /// A scrolled column never draws above its top, so the Infrastructure section scrolls under the repo's head (QA
    /// saw its tiles over Resume); its cards' shadows and rings still draw past its sides and its bottom.
    func testAColumnClipsItsTopAndKeepsItsSidesForTheShadows() {
        let rect = CGRect(x: 0, y: 0, width: 600, height: 400)
        let clip = ColumnClip().path(in: rect).boundingRect
        let tokens = DesignTokens.ReposPage.self
        XCTAssertLessThan(ColumnClip.topOverhang, tokens.titleBottom, "the clip stops inside the gap under the head")
        XCTAssertEqual(Double(clip.minY), -ColumnClip.topOverhang, accuracy: 0.01)
        XCTAssertEqual(Double(clip.minX), -ColumnClip.overhang, accuracy: 0.01)
        XCTAssertEqual(Double(clip.maxX), 600 + ColumnClip.overhang, accuracy: 0.01)
        XCTAssertEqual(Double(clip.maxY), 400 + ColumnClip.overhang, accuracy: 0.01)
        XCTAssertGreaterThanOrEqual(ColumnClip.topOverhang, DesignTokens.FocusRing.width + DesignTokens.FocusRing.offset, "a focus ring is whole")
        XCTAssertGreaterThanOrEqual(ColumnClip.overhang, 10, "a raised card's shadow is whole at the sides")
    }

    func testEverySectionDrawsItsGroups() throws {
        for section in RepoSection.allCases {
            let repo = try XCTUnwrap(page.selected("web-shop"))
            let groups = page.groups(repo, section: section)
            // Infrastructure draws its environments from the infrastructure reads (`RepoInfrastructure`), not groups.
            XCTAssertEqual(groups.isEmpty, section == .infrastructure, section.title)
            if section == .infrastructure {
                let screen = ReposPageView(page: page, selection: "web-shop", section: section, actions: .none, scrolls: false)
                XCTAssertGreaterThan(fittingSize(screen.frame(width: 1200)).height, 0, section.title)
                continue
            }
            if section == .linear { XCTAssertEqual(groups[0].rows.last?.label, ReposPage.statesLabel, "the shared states draw last") }
            let size = fittingSize(RepoSectionView(repo: repo, groups: groups, state: ReposPageState(), actions: .none).frame(width: 600))
            XCTAssertGreaterThan(size.height, 0, section.title)
            let screen = ReposPageView(page: page, selection: "web-shop", section: section, actions: .none, scrolls: false)
            XCTAssertGreaterThan(fittingSize(screen.frame(width: 1200)).height, 0, section.title)
        }
    }

    func testARepoThatNeedsAttentionOpensWithItsBox() throws {
        let repo = try XCTUnwrap(page.selected("billing-api"))
        let groups = page.groups(repo, section: .source)
        let withBox = fittingSize(RepoSectionView(repo: repo, groups: groups, state: ReposPageState(), actions: .none).frame(width: 600))
        let healthy = try XCTUnwrap(page.selected("web-shop"))
        let without = fittingSize(
            RepoSectionView(repo: healthy, groups: page.groups(healthy, section: .source), state: ReposPageState(), actions: .none)
                .frame(width: 600)
        )
        XCTAssertGreaterThan(withBox.height, without.height, "the Needs attention box sits above the groups")
    }

    func testTheHeadDrawsTheNameTheSituationAndPause() throws {
        var repo = try XCTUnwrap(page.selected("web-shop"))
        repo.pause = RepoPauseControl(key: "web-shop", state: .dispatching)
        let head = RepoHeadView(repo: repo, situation: ReposPage.situation(repo, queued: 4), actions: .none)
        XCTAssertGreaterThan(fittingSize(head.frame(width: 800)).height, 0)
        XCTAssertGreaterThan(fittingSize(RepoSituationLine(situation: ReposPage.situation(repo, queued: 4))).width, 0)
    }

    func testARowsButtonsAskTheirActionAndAStopOnItsWayIsOff() {
        var asked: [RepoRowAction.Kind] = []
        let row = RepoRow(
            "SHOP-410", value: "Running", actions: [RepoRowAction(.stop(issueIdentifier: "SHOP-410"), title: ReposPage.stopTitle)]
        )
        let view = RepoRowView(row: row, state: ReposPageState(stopping: ["SHOP-410"], stopFailures: [:]), perform: { asked.append($0) })
        XCTAssertGreaterThan(fittingSize(view.frame(width: 600)).height, 0)
        view.perform(.stop(issueIdentifier: "SHOP-410"))
        XCTAssertEqual(asked, [.stop(issueIdentifier: "SHOP-410")])
        let failed = RepoRowView(row: row, state: ReposPageState(stopFailures: ["SHOP-410": "Symphony refused"]), perform: { _ in })
        let plain = RepoRowView(row: row, state: ReposPageState(), perform: { _ in })
        XCTAssertGreaterThan(fittingSize(failed.frame(width: 600)).height, fittingSize(plain.frame(width: 600)).height, "the failure shows")
    }

    /// A running agent's line reads in full beside Reveal Worktree and Stop at the content's width, and at a narrow one
    /// it wraps rather than being cut in the middle of its sentence (SY-4 QA).
    func testARunningAgentsLineReadsInFullBesideItsButtons() {
        func agent(_ activity: String) -> RepoRow {
            RepoRow(
                "SHOP-410", value: activity, detail: "~/w/SHOP-410",
                actions: [
                    RepoRowAction(.revealWorktree(path: "/w/SHOP-410"), title: ReposList.revealWorktreeTitle),
                    RepoRowAction(.stop(issueIdentifier: "SHOP-410"), title: ReposPage.stopTitle),
                ]
            )
        }
        func height(_ row: RepoRow, _ width: Double) -> CGFloat {
            fittingSize(RepoRowView(row: row, state: ReposPageState(), perform: { _ in }).frame(width: width)).height
        }
        let sentence = "Running for 12h 34m · last activity 13h 21m ago"
        let content = DesignTokens.ReposPage.contentMaxWidth
        XCTAssertEqual(height(agent(sentence), content), height(agent("Running"), content), "the sentence keeps one line: nothing cut")
        XCTAssertGreaterThan(height(agent(sentence), 560), height(agent("Running"), 560), "squeezed, the sentence wraps")
        let path = RepoRow("Folder", value: "/Projects/a/very/long/path/that/goes/on/and/on/web-shop", mono: true)
        XCTAssertEqual(height(path, 560), height(RepoRow("Folder", value: "/p", mono: true), 560), "a path keeps one line, cut in its middle")
    }

    /// The width of the Repos page in the main window `windowWidth` wide with the sidebar showing.
    private static func pageWidth(window windowWidth: Double) -> Double { windowWidth - DesignTokens.Layout.sidebarWidth }

    /// A running agent's line reads in full in the window QA judges, 1400 pt wide with the sidebar showing: the label
    /// and its long worktree path give way down to their minimum before the sentence is squeezed, and the sentence
    /// wraps rather than ending in an ellipsis (SY-4 QA, Workflow › Activity). The row is measured where the page draws
    /// it, through the QA element report's frames, not at a picked width.
    func testARunningAgentsLineIsNotCutInTheWindowQAJudges() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("repos-row-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            QAElementRecorder.use(nil)
            try? FileManager.default.removeItem(at: root)
        }
        let sentence = "Running for 15m · last activity 2m ago"
        var repo = web
        repo.live = .status(
            workflow: RepoField("Status", "Valid"), lastFetch: RepoField("Last fetch", "1m ago"),
            agents: [.init(
                issueIdentifier: "SHOP-410", worktreePath: "/Users/admin/.local/share/symphony/workspaces/web-shop/SHOP-410",
                activity: sentence
            )],
            agentsProblem: nil
        )
        let page = ReposPage(window: ReposWindow(chip: .running, content: .repos([repo])), queued: [:])
        for windowWidth in [1400.0, 1440] {
            weak var hostView: NSView?
            let window = QAElementReport.Window(number: 1, title: "Test", frame: .init(x: 0, y: 0, w: windowWidth, h: 900), key: true)
            let recorder = QAElementRecorder(
                writer: QAElementReportWriter(file: QAMode(root: root).elementsReport(pid: 9)), pid: 9,
                now: { Date(timeIntervalSince1970: 1_800_000_000) },
                locate: { view in
                    guard let host = hostView else { return nil }
                    let rect = view.convert(view.bounds, to: host)
                    return .init(frame: .init(x: rect.minX, y: rect.minY, w: rect.width, h: rect.height), visible: true, window: window)
                }
            )
            QAElementRecorder.use(recorder)
            let width = Self.pageWidth(window: windowWidth)
            let view = ReposPageView(page: page, selection: "web-shop", section: .workflow, actions: .none, scrolls: false)
                .frame(width: width).environment(\.offscreenSnapshot, true)
            let host = NSHostingView(rootView: view)
            host.frame = CGRect(x: 0, y: 0, width: width, height: 1400)
            host.layoutSubtreeIfNeeded()
            hostView = host

            let row = try XCTUnwrap(recorder.report().elements.first { $0.name == QAElementNames.settingsRow("SHOP-410") }, "\(windowWidth)")
            let value = try XCTUnwrap(row.parts["value"], "\(windowWidth)")
            let font = DesignTokens.TypeStyle.body.nsFont
            let needed = (sentence as NSString).boundingRect(
                with: CGSize(width: value.w, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin], attributes: [.font: font]
            )
            let oneLine = (sentence as NSString).size(withAttributes: [.font: font])
            XCTAssertGreaterThanOrEqual(value.h + 1, needed.height, "\(windowWidth): every line of the sentence is drawn")
            XCTAssertLessThanOrEqual(needed.height, 2 * oneLine.height + 1, "\(windowWidth): the sentence takes at most two lines")
        }
    }

    /// A row whose button is off says why once, with its lock, as its line under the label, and its dimmed button keeps
    /// the row's right edge: the row is as tall as an enabled row with a one-line help, not three lines of a reason
    /// wrapped under the button (SY-4 QA, Remove Clone).
    func testARowWhoseButtonIsOffSaysWhyOnceUnderItsLabel() {
        let reason = "/Clones/repos/acme/docs-site isn't inside Symphony's clones folder, so the app didn't delete it."
        let off = RepoRow("Remove Clone", actions: [RepoRowAction(.removeClone, title: "Remove Clone…", disabledReason: reason, destructive: true)])
        XCTAssertEqual(off.disabledReason, reason)
        let on = RepoRow("Disconnect", detail: reason, actions: [RepoRowAction(.disconnect, title: "Disconnect…", destructive: true)])
        XCTAssertNil(on.disabledReason)
        func height(_ row: RepoRow) -> CGFloat {
            fittingSize(RepoRowView(row: row, state: ReposPageState(), perform: { _ in }).frame(width: DesignTokens.ReposPage.contentMaxWidth)).height
        }
        XCTAssertEqual(height(off), height(on), "the reason is the row's one line; the button draws none under itself")
        // A row with one button on keeps each button's own reason.
        let mixed = RepoRow("SHOP-410", actions: [
            RepoRowAction(.revealWorktree(path: "/w"), title: "Reveal Worktree"),
            RepoRowAction(.stop(issueIdentifier: "SHOP-410"), title: "Stop…", disabledReason: "Stopping…"),
        ])
        XCTAssertNil(mixed.disabledReason)
    }

    func testThePagesActionsReachTheirCallers() {
        var selected: [String] = []
        var sections: [RepoSection] = []
        var added = 0
        var edited: [String] = []
        var performed: [String] = []
        let actions = ReposPageActions(
            select: { selected.append($0) }, selectSection: { sections.append($0) }, addRepo: { added += 1 },
            edit: { key, section in edited.append("\(key) \(section.rawValue)") }, perform: { key, _ in performed.append(key) }
        )
        actions.select("billing-api")
        actions.selectSection(.review)
        actions.addRepo()
        actions.edit("web-shop", .review)
        actions.perform("web-shop", .disconnect)
        XCTAssertEqual(selected, ["billing-api"])
        XCTAssertEqual(sections, [.review])
        XCTAssertEqual(added, 1)
        XCTAssertEqual(edited, ["web-shop Review"])
        XCTAssertEqual(performed, ["web-shop"])
        let none = ReposPageActions.none
        none.select("x")
        none.addRepo()
    }

    func testTheEmptyListDrawsWhy() {
        let empty = ReposPage(window: ReposWindow(chip: .running, content: .empty(.noRepos)))
        let size = fittingSize(ReposPageView(page: empty, selection: nil, actions: .none, scrolls: false).frame(width: 1200))
        XCTAssertGreaterThan(size.height, 0)
        XCTAssertGreaterThan(fittingSize(ReposEmptyView(state: .noRepos, actions: .none).frame(width: 600)).height, 0)
    }
}
