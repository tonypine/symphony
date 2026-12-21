import SwiftUI
import SymphonyBarCore
import SymphonyBarUI

// Factory › Repos (SY-4), a page of the Symphony window, from the `repos-page` fixture QA walks: web-shop flowing with
// two agents and four tickets queued, docs-site paused by the Director, billing-api whose last fetch failed and two
// tickets queued. Each story is one state: a flowing repo (on each of its four sections), a paused one, one that needs
// attention, and the empty list.

/// Symphony's clock for the stories: the fixture's, Wednesday 2 December 2026, 14:00 UTC.
private let reposNow = Date(timeIntervalSince1970: 1_796_220_000)

/// The fixture's page: its state and repos as Symphony serves them, its `symphony.yml` as the app reads it.
@MainActor
func galleryReposPage() -> ReposPage {
    let fixture = here.appendingPathComponent("../Tests/Fixtures/director-app/repos-page").standardizedFileURL
    let api = fixture.appendingPathComponent("api/v1")
    let stateData = try! Data(contentsOf: api.appendingPathComponent("state.json"))
    guard case let .state(snapshot) = SymphonyState.poll(data: stateData, statusCode: 200) else {
        fatalError("the repos-page fixture doesn't read as a state")
    }
    let window = ReposList.window(
        status: .running(snapshot, external: false),
        poll: ReposAPI.poll(data: try! Data(contentsOf: api.appendingPathComponent("repos.json")), statusCode: 200),
        config: ReposConfig.read(path: fixture.appendingPathComponent("config/symphony.yml").path), now: reposNow,
        isDirectory: { _ in true },
        cloneRemoval: { gitHub in gitHub == "acme/docs-site" ? .allowed(path: "/Clones/repos/acme/docs-site") : .blocked("") }
    )
    let waiting = OverviewState.decode(stateData)?.slotWaiting ?? []
    return ReposPage(window: window, queued: ReposPage.queuedCounts(waiting))
}

/// The page in a window `window` pt wide, beside the sidebar, drawn unscrolled at its whole height.
@MainActor
func reposScreen(_ page: ReposPage, selection: String?, section: RepoSection = .first, window: CGFloat) -> some View {
    ReposPageView(page: page, selection: selection, section: section, actions: .none, scrolls: false)
        .inPageContainer()
        .environment(\.offscreenSnapshot, true)
        .frame(width: window - DesignTokens.Layout.sidebarWidth, alignment: .top)
        .fixedSize(horizontal: false, vertical: true)
        .background(DesignTokens.Surface.window.color)
}

/// The page's states, by name: a flowing repo on each section, a paused one, one that needs attention, the empty list.
@MainActor
let reposStates: [(name: String, page: ReposPage, selection: String?, section: RepoSection)] = [
    ("repos-page-flowing", galleryReposPage(), "web-shop", .source),
    ("repos-page-flowing-linear", galleryReposPage(), "web-shop", .linear),
    ("repos-page-flowing-workflow", galleryReposPage(), "web-shop", .workflow),
    ("repos-page-flowing-review", galleryReposPage(), "web-shop", .review),
    ("repos-page-paused", galleryReposPage(), "docs-site", .source),
    ("repos-page-needs-attention", galleryReposPage(), "billing-api", .workflow),
    ("repos-page-jobs-off", galleryReposPage(), "billing-api", .source),
    ("repos-page-empty", ReposPage(window: ReposWindow(chip: .running, content: .empty(.noRepos))), nil, .source),
]
