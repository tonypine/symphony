import AppKit
import SwiftUI
import SymphonyBarCore
import SymphonyBarUI

// Factory › Repos in the Symphony window (SY-4): the page is drawn from what its host read (`ReposPageHost`), the
// tickets waiting for a slot in each repo come from the window's state, and the page's sheets (Add Repo, Edit,
// Disconnect, Set Up WORKFLOW.md) open over the window, as they opened over the old Repos window.

/// The page, with its sheets.
struct ReposContent: View {
    @ObservedObject var model: SymphonyWindowModel
    let host: ReposPageHost
    @ObservedObject var repos: ReposViewModel

    init(model: SymphonyWindowModel, host: ReposPageHost) {
        self.model = model
        self.host = host
        repos = host.model
    }

    var body: some View {
        ReposPageView(
            page: ReposPage(
                window: repos.window, queued: ReposPage.queuedCounts(model.overviewState?.slotWaiting ?? []), canStart: repos.canStart
            ),
            selection: repos.selection,
            section: repos.section,
            state: ReposPageState(
                banner: repos.shownBanner, restart: repos.restartChip, stopping: repos.stopping, stopFailures: repos.stopFailures
            ),
            actions: Self.actions(repos)
        )
        .onAppear { host.enter() }
        .onDisappear { host.leave() }
        .modifier(ReposSheets(model: repos))
    }

    /// What the page's controls do: the old window's actions, through its model.
    static func actions(_ repos: ReposViewModel) -> ReposPageActions {
        ReposPageActions(
            select: { [weak repos] in repos?.selection = $0 },
            selectSection: { [weak repos] in repos?.section = $0 },
            addRepo: { [weak repos] in repos?.onAddRepo() },
            edit: { [weak repos] key, section in repos?.onEdit(key, section) },
            perform: { [weak repos] key, action in repos.map { perform(action, on: key, in: $0) } },
            pause: { [weak repos] control, action in await repos?.onPauseControl(control, action) ?? false },
            fix: { [weak repos] in repos?.onFix($0) },
            dismissBanner: { [weak repos] in repos?.banner = nil },
            openSettings: { [weak repos] in repos?.onOpenSettings() },
            revealConfig: reveal,
            tryAgain: { [weak repos] in repos?.onTryAgain() },
            restartNow: { [weak repos] in repos?.onRestartNow() },
            cancelRestart: { [weak repos] in repos?.onCancelRestart() }
        )
    }

    /// A row's button on the repo `key`.
    static func perform(_ action: RepoRowAction.Kind, on key: String, in repos: ReposViewModel) {
        switch action {
        case let .reveal(path), let .revealWorktree(path):
            reveal(path)
        case let .openOnGitHub(url):
            URLOpener.open(url)
        case let .preview(path):
            NSWorkspace.shared.open(URL(fileURLWithPath: path))
        case .removeClone:
            repos.onRemoveClone(key)
        case let .stop(identifier):
            repos.onFix(.stopRun(issueIdentifier: identifier))
        case .startSymphony:
            repos.onStart()
        case .disconnect:
            repos.onDisconnect(key)
        }
    }
}

/// Shows `path` selected in a Finder window.
@MainActor private func reveal(_ path: String) {
    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
}

/// The page's sheets over the window: Add Repo or a section's Edit, Set Up WORKFLOW.md, and Disconnect.
struct ReposSheets: ViewModifier {
    @ObservedObject var model: ReposViewModel

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: Binding(get: { model.addRepo != nil }, set: { if !$0 { model.addRepo = nil } })) {
                if let addRepo = model.addRepo {
                    Group {
                        if addRepo.editing == nil {
                            AddRepoView(model: addRepo) { model.addRepo = nil }
                        } else {
                            EditRepoSheet(model: addRepo) { model.addRepo = nil }
                        }
                    }
                    .pointerButtons()
                }
            }
            .sheet(isPresented: Binding(get: { model.workflowSetup != nil }, set: { if !$0 { model.workflowSetup = nil } })) {
                if let workflowSetup = model.workflowSetup {
                    WorkflowSetupSheet(model: workflowSetup) { model.workflowSetup = nil }
                        .pointerButtons()
                }
            }
            .sheet(item: $model.disconnect) { sheet in
                DisconnectRepoView(
                    sheet: sheet,
                    repo: model.window.repos.first { $0.key == sheet.content.key },
                    cancel: { model.disconnect = nil },
                    confirm: { model.onConfirmDisconnect(sheet) }
                )
                .pointerButtons()
            }
    }
}
