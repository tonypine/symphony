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
                repository: repository ?? "", section: infrastructure.section, readError: infrastructure.readError,
                pickedID: infrastructure.environment?.id, detail: infrastructure.detail, detailError: infrastructure.detailError,
                form: infrastructure.form, deploySheet: infrastructure.deploySheet, removalSheet: infrastructure.removalSheet,
                retrying: infrastructure.retrying, retryProblems: infrastructure.retryProblems
            ).moving(infrastructure.moveSheet, oldCopy: infrastructure.oldCopySheet, stopRefusal: infrastructure.stopRefusal),
            infrastructureActions: Self.infrastructureActions(infrastructure, repos: repos, openSettings: host.openInfrastructureSettings)
        )
        .task(id: repository) { await infrastructure.show(repository: repository) }
        .onChange(of: place, initial: true) { model.repoInfrastructurePlace = place }
        .onDisappear { model.repoInfrastructurePlace = nil }
        // The Infrastructure section reads each time it shows, and on Symphony's notices while it does.
        .task(id: repos.section) {
            if repos.section == .infrastructure { await infrastructure.appeared() } else { infrastructure.disappeared() }
        }
        .onDisappear { infrastructure.disappeared() }
        .onAppear { host.enter() }
        .onDisappear { host.leave() }
        .modifier(ReposSheets(model: repos))
    }

    /// The repository shown: the one picked, else the first.
    private var repository: String? { repos.selected?.key ?? repos.window.repos.first?.key }

    private var place: RepoInfrastructurePlace? {
        guard repos.section == .infrastructure, let repository else { return nil }
        return RepoInfrastructurePlace(repository: repository, formTitle: infrastructure.form?.title)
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
        let run = { [weak infrastructure] (work: @escaping @MainActor (RepoInfrastructureModel) async -> Void) in
            guard let infrastructure else { return }
            Task { await work(infrastructure) }
        }
        var actions = RepoInfrastructureActions()
        actions.selectSection = { [weak repos] in repos?.section = $0 }
        actions.pick = { id in run { await $0.pick(id) } }
        actions.openNewForm = { [weak repos] in
            guard let key = repos?.selected?.key ?? repos?.window.repos.first?.key else { return }
            run { await $0.openNewForm(in: key) }
        }
        actions.openEditForm = { id in run { await $0.openEditForm(id) } }
        actions.closeForm = { [weak infrastructure] in infrastructure?.closeForm() }
        actions.changeForm = { [weak infrastructure] change in infrastructure?.changeForm(change) }
        actions.askAgain = { run { await $0.askAgain() } }
        actions.saveForm = { run { await $0.saveForm() } }
        actions.openDeploy = { id, commit in run { await $0.openDeploy(id, commit: commit) } }
        actions.chooseVersion = { commit in run { await $0.chooseVersion(commit) } }
        actions.chooseUndo = { undo in run { await $0.chooseUndo(undo) } }
        actions.confirmDeploy = { run { await $0.confirmDeploy() } }
        actions.checkDeployAgain = { run { await $0.plan() } }
        actions.dismissDeploy = { [weak infrastructure] in infrastructure?.dismissDeploy() }
        actions.openMove = { id in run { await $0.openMove(id) } }
        actions.chooseMoveTarget = { id in run { await $0.chooseMoveTarget(id) } }
        actions.readMove = { run { await $0.readMove() } }
        actions.confirmMove = { run { await $0.confirmMove() } }
        actions.dismissMove = { [weak infrastructure] in infrastructure?.dismissMove() }
        actions.stopMove = { id in run { await $0.stopMove(id) } }
        actions.askRemoveOldCopy = { [weak infrastructure] in infrastructure?.askRemoveOldCopy($0) }
        actions.confirmRemoveOldCopy = { run { await $0.confirmRemoveOldCopy() } }
        actions.dismissRemoveOldCopy = { [weak infrastructure] in infrastructure?.dismissRemoveOldCopy() }
        actions.retryDeploy = { id in run { await $0.retryDeploy(id) } }
        actions.endUndo = { id in run { await $0.endUndo(id) } }
        actions.openRemoval = { id in run { await $0.openRemoval(id) } }
        actions.typeRemovalName = { [weak infrastructure] in infrastructure?.typeRemovalName($0) }
        actions.confirmRemoval = { run { await $0.confirmRemoval() } }
        actions.dismissRemoval = { [weak infrastructure] in infrastructure?.dismissRemoval() }
        actions.openSettings = openSettings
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
