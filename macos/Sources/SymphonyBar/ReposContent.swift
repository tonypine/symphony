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
    @ObservedObject var infrastructure: RepoInfrastructureModel

    init(model: SymphonyWindowModel, host: ReposPageHost) {
        self.model = model
        self.host = host
        repos = host.model
        infrastructure = host.infrastructure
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
            actions: Self.actions(repos),
            infrastructure: RepoInfrastructureContent(
                repository: repos.selection ?? "", section: infrastructure.section, readError: infrastructure.readError,
                flow: infrastructure.flow, saving: infrastructure.saving, saveError: infrastructure.saveError, dataLoss: infrastructure.dataLoss,
                deploySheet: infrastructure.deploySheet
            ).moving(infrastructure.moveSheet, oldCopy: infrastructure.oldCopySheet, stopRefusal: infrastructure.stopRefusal),
            infrastructureActions: Self.infrastructureActions(infrastructure, repos: repos, openSettings: host.openInfrastructureSettings)
        )
        // The Infrastructure section reads each time it shows (SY-9), and on Symphony's notices while it does.
        .task(id: repos.section) {
            if repos.section == .infrastructure { await infrastructure.appeared() } else { infrastructure.disappeared() }
        }
        .onDisappear { infrastructure.disappeared() }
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

    /// What the Infrastructure section's controls do, on the repo shown.
    static func infrastructureActions(
        _ infrastructure: RepoInfrastructureModel, repos: ReposViewModel, openSettings: @escaping () -> Void
    ) -> RepoInfrastructureActions {
        var actions = RepoInfrastructureActions(
            add: { [weak infrastructure, weak repos] in
                guard let key = repos?.selected?.key ?? repos?.window.repos.first?.key else { return }
                infrastructure?.add(key)
            },
            edit: { [weak infrastructure] in infrastructure?.edit($0) },
            cancel: { [weak infrastructure] in infrastructure?.cancel() },
            back: { [weak infrastructure] in infrastructure?.back() },
            next: { [weak infrastructure] in infrastructure?.next() },
            chooseAccount: { [weak infrastructure] in infrastructure?.choose(account: $0) },
            chooseHost: { [weak infrastructure] in infrastructure?.choose(host: $0) },
            chooseNewHost: { [weak infrastructure] region, size in infrastructure?.chooseNewHost(region: region, size: size) },
            update: { [weak infrastructure] change in infrastructure?.update(change) },
            save: { [weak infrastructure] in Task { await infrastructure?.save() } },
            confirmDataLoss: { [weak infrastructure] in Task { await infrastructure?.confirmDataLoss() } },
            dismissDataLoss: { [weak infrastructure] in infrastructure?.dismissDataLoss() },
            openSettings: openSettings
        )
        actions.openDeploy = { [weak infrastructure] id in Task { await infrastructure?.openDeploy(id) } }
        actions.confirmDeploy = { [weak infrastructure] in Task { await infrastructure?.confirmDeploy() } }
        actions.dismissDeploy = { [weak infrastructure] in infrastructure?.dismissDeploy() }
        actions.openMove = { [weak infrastructure] id in Task { await infrastructure?.openMove(id) } }
        actions.chooseMoveTarget = { [weak infrastructure] id in Task { await infrastructure?.chooseMoveTarget(id) } }
        actions.readMove = { [weak infrastructure] in Task { await infrastructure?.readMove() } }
        actions.confirmMove = { [weak infrastructure] in Task { await infrastructure?.confirmMove() } }
        actions.dismissMove = { [weak infrastructure] in infrastructure?.dismissMove() }
        actions.stopMove = { [weak infrastructure] id in Task { await infrastructure?.stopMove(id) } }
        actions.askRemoveOldCopy = { [weak infrastructure] in infrastructure?.askRemoveOldCopy($0) }
        actions.confirmRemoveOldCopy = { [weak infrastructure] in Task { await infrastructure?.confirmRemoveOldCopy() } }
        actions.dismissRemoveOldCopy = { [weak infrastructure] in infrastructure?.dismissRemoveOldCopy() }
        actions.openURL = { URLOpener.open($0) }
        return actions
    }

    /// A row's button on the repo `key`.
    static func perform(_ action: RepoRowAction.Kind, on key: String, in repos: ReposViewModel) {
        switch action {
        case let .reveal(path), let .revealWorktree(path):
            reveal(path)
        case let .openOnGitHub(url):
            URLOpener.open(url)
        case let .copy(text):
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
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
                            AddRepoView(model: addRepo) { model.addRepo = nil }.componentGroup(named: QAElementNames.addRepoSheet)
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
