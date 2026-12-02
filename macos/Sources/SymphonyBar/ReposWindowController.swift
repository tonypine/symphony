import AppKit
import SwiftUI
import SymphonyBarCore

/// What the Repos window shows, refreshed by its controller.
@MainActor
final class ReposViewModel: ObservableObject {
    @Published var window = ReposWindow()
    /// The key of the repo shown in the detail.
    @Published var selection: String? {
        didSet {
            guard let selection, selection != oldValue else { return }
            // Picking another repo drops the wait for the banner's.
            if selection != pendingSelection { pendingSelection = nil }
            onSelect(selection)
        }
    }
    /// The banner's repo while the window doesn't list it yet, selected once it does.
    var pendingSelection: String?
    /// The open Add Repo sheet, nil while none is.
    @Published var addRepo: AddRepoViewModel?
    /// The open Disconnect sheet, nil while none is.
    @Published var disconnect: DisconnectSheetModel?
    /// The open Set Up WORKFLOW.md sheet of a connected repo, nil while none is.
    @Published var workflowSetup: WorkflowSetupSheetModel?
    /// What the last Add Repo, Edit, Disconnect or Remove Clone did, shown at the top of its repo's detail.
    @Published var banner: ReposBanner? {
        didSet {
            if banner == nil { pendingSelection = nil }
        }
    }
    /// The toolbar chip while a restart is under way, nil while none is.
    @Published var restartChip: ReposRestartChip?
    /// Whether Start Symphony would start it now.
    @Published var canStart = false
    /// Issue identifiers whose Stop Run is out.
    @Published var stopping: Set<String> = []
    /// Why Stop Run failed, by issue identifier, shown under its line in the Needs attention box.
    @Published var stopFailures: [String: String] = [:]
    var onSelect: (_ key: String) -> Void = { _ in }
    var onAddRepo: () -> Void = {}
    var onEdit: (_ key: String, _ section: EditRepo.Section) -> Void = { _, _ in }
    var onDisconnect: (_ key: String) -> Void = { _ in }
    var onConfirmDisconnect: (_ sheet: DisconnectSheetModel) -> Void = { _ in }
    var onRemoveClone: (_ key: String) -> Void = { _ in }
    var onStart: () -> Void = {}
    var onOpenSettings: () -> Void = {}
    var onTryAgain: () -> Void = {}
    var onRestartNow: () -> Void = {}
    var onCancelRestart: () -> Void = {}
    var onFix: (_ fix: RepoHealth.Fix) -> Void = { _ in }
    /// Sends a repository's Pause or Resume; true once Symphony took it.
    var onPauseControl: (_ control: RepoPauseControl, _ action: ControlAction) async -> Bool = { _, _ in false }

    var selected: RepoDetail? {
        window.repos.first { $0.key == selection }
    }

    /// The banner on the detail shown now.
    var shownBanner: ReposBanner? {
        banner.flatMap { $0.isShown(on: selection, listed: window.repos.map(\.key)) ? $0 : nil }
    }
}

/// Owns the single Repos window. While it is open, each status poll refreshes it: from Symphony's
/// `GET /api/v1/repos` while Symphony answers, otherwise from the repositories in `symphony.yml`.
@MainActor
final class ReposWindowController: NSObject, NSWindowDelegate, NSToolbarDelegate {
    private static let initialContentSize = NSSize(width: ReposView.defaultWidth, height: ReposView.defaultHeight)
    /// The window's frame, in the app's defaults so QA mode keeps it under the QA root.
    private let frame = WindowFrameStore(name: "SymphonyReposWindow", defaults: AppStores.current.defaults)
    /// The app's defaults key for the repo selected last.
    private static let selectionKey = "ReposWindowSelection"
    private static let chipItem = NSToolbarItem.Identifier("ReposChip")
    private static let addItem = NSToolbarItem.Identifier("ReposAdd")

    /// Symphony's state directory, looked up before each request since Symphony rewrites its control URL on start.
    var stateRoot: () -> URL = { StateRoot.locate(environment: AppStores.current.environment) }
    /// Restarts the app's Symphony gracefully, so it sets up a repo just added or changed.
    var restart: () -> Void = {}
    /// Starts the app's Symphony, and whether it can now.
    var start: () -> Void = {}
    var canStart: () -> Bool = { false }
    var openSettings: () -> Void = {}
    /// The app's graceful restart, which the toolbar chip follows, and its Restart Now and Cancel Restart.
    var restartMachine: () -> RestartMachine = { RestartMachine() }
    var restartNow: () -> Void = {}
    var cancelRestart: () -> Void = {}
    /// Records a repo Add Repo saved while Symphony was stopped: Setup opens at its start if the repo has an error.
    var checkAtStart: (_ key: String) -> Void = { _ in }
    /// The app's Check for Updates…, an `open` fix's destination.
    var checkForUpdates: () -> Void = {}
    /// Opens the Symphony window on the Setup page.
    var openSetup: () -> Void = {}
    /// Polls Symphony's state at once after a control went through, so the window shows it.
    var afterControl: () -> Void = {}
    /// Hands Setup's GitHub updates card the section Add Repo's Instant updates step left, so it lists the repo at once.
    var showGitHubUpdates: (GitHubUpdatesSection) -> Void = { _ in }

    private let secrets: SecretsReader
    /// The `WORKFLOW.md` files Add Repo added that Symphony can't read yet.
    private let pendingWorkflows = PendingWorkflowStore(defaults: AppStores.current.defaults)

    /// `secrets` is shared with Start, so the Add Repo sheet and Start can't each put up a Keychain prompt.
    init(secrets: SecretsReader) {
        self.secrets = secrets
    }

    private var window: NSWindow?
    private var model: ReposViewModel?
    private var status = SymphonyStatus.stopped
    /// The last answer to `GET /api/v1/repos`, nil before the first and while Symphony isn't answering.
    private var poll: ReposPoll?
    private var inFlight = false

    /// Shows the window; with `editing`, on that repo's Review sheet, where its manual review is.
    func show(status: SymphonyStatus, editing key: String? = nil) {
        if window == nil {
            let model = ReposViewModel()
            model.onSelect = { key in AppStores.current.defaults.set(key, forKey: Self.selectionKey) }
            model.onAddRepo = { [weak self] in self?.showSheet(editing: nil) }
            model.onEdit = { [weak self] key, section in self?.showSheet(editing: key, section: section) }
            model.onDisconnect = { [weak self] key in self?.disconnect(key) }
            model.onConfirmDisconnect = { [weak self] sheet in self?.confirmDisconnect(sheet) }
            model.onRemoveClone = { [weak self] key in self?.removeClone(key) }
            model.onStart = { [weak self] in self?.start() }
            model.onOpenSettings = { [weak self] in self?.openSettings() }
            model.onTryAgain = { [weak self] in self.map { $0.update(status: $0.status) } }
            model.onRestartNow = { [weak self] in self?.restartNow() }
            model.onCancelRestart = { [weak self] in self?.cancelRestart() }
            model.onFix = { [weak self] fix in self?.fix(fix) }
            model.onPauseControl = { [weak self] control, action in await self?.sendPause(control, action) ?? false }
            self.model = model
            let hostingController = NSHostingController(
                rootView: ReposView(model: model).environment(\.openURL, URLOpener.action).pointerButtons()
            )
            // Only the minimum: the window keeps the size it was left at.
            hostingController.sizingOptions = [.minSize]
            let window = NSWindow(contentViewController: hostingController)
            window.title = ReposList.windowTitle
            window.styleMask = [.titled, .closable, .resizable, .miniaturizable]
            window.toolbar = toolbar()
            window.toolbarStyle = .unified
            window.setContentSize(Self.initialContentSize)
            window.contentMinSize = NSSize(width: ReposView.minWidth, height: ReposView.minHeight)
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.restoreFrame(from: frame)
            self.window = window
        }
        update(status: status)

        SymphonyRunner.activateApp()
        window?.makeKeyAndOrderFront(nil)
        // Puts the window in front even if the system still declined to activate the app.
        window?.orderFrontRegardless()
        if let key {
            model?.selection = key
            showSheet(editing: key, section: .review)
        }
    }

    /// Called after each status poll and child process event. Does nothing while the window is closed.
    func update(status: SymphonyStatus) {
        guard model != nil else { return }
        self.status = status
        if !ReposList.isAnswering(status) { poll = nil }
        model?.canStart = canStart()
        showDisplay()
        guard ReposList.isAnswering(status), !inFlight else { return }
        inFlight = true
        Task {
            let result = await AppStores.current.fetchRepos(stateRoot: stateRoot())
            inFlight = false
            // The window may have closed, or Symphony stopped, while the request was out.
            guard model != nil, ReposList.isAnswering(self.status) else { return }
            poll = result
            showDisplay()
        }
    }

    /// Called after each step of a restart, so the toolbar chip follows it. Does nothing while the window is closed.
    func restartChanged() {
        showDisplay()
    }

    private var configPath: String {
        AppStores.current.settingsStore().loadSettings().configPath.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func showDisplay() {
        guard let model else { return }
        let config = ReposConfig.read(path: configPath)
        let shown = ReposList.window(
            status: status, poll: poll, config: config, pendingWorkflows: pendingWorkflows
        ) { [status, poll] gitHub in
            ManagedClones.removal(gitHub: gitHub, root: config.clonesRoot, status: status, poll: poll)
        }
        model.window = shown
        model.restartChip = ReposRestartChip(machine: restartMachine(), window: shown)
        select(in: model)
    }

    /// Selects the banner's repo once the window lists it, else keeps the selection while listed, else restores it.
    private func select(in model: ReposViewModel) {
        let saved = AppStores.current.defaults.object(forKey: Self.selectionKey) as? String
        let next = ReposList.selection(
            current: model.selection, pending: model.pendingSelection, saved: saved, in: model.window
        )
        model.selection = next.selection
        model.pendingSelection = next.pending
    }

    // MARK: Toolbar

    private func toolbar() -> NSToolbar {
        let toolbar = NSToolbar(identifier: "SymphonyRepos")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        return toolbar
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, Self.chipItem, Self.addItem]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: itemIdentifier)
        switch itemIdentifier {
        case Self.chipItem:
            guard let model else { return nil }
            item.label = "Symphony"
            item.view = NSHostingView(rootView: ReposChipView(model: model).pointerButtons())
        case Self.addItem:
            item.label = AddRepo.buttonTitle
            item.toolTip = AddRepo.buttonTitle
            item.image = NSImage(systemSymbolName: "plus", accessibilityDescription: AddRepo.buttonTitle)
            item.isBordered = true
            item.target = self
            item.action = #selector(addRepo(_:))
        default:
            return nil
        }
        return item
    }

    @objc private func addRepo(_ sender: Any?) {
        showSheet(editing: nil)
    }

    /// Opens the Add Repo sheet, or with `editing` the Edit sheet of that repo's `section`.
    private func showSheet(editing key: String?, section: EditRepo.Section = .routing) {
        guard let model, model.addRepo == nil, model.disconnect == nil, model.workflowSetup == nil else { return }
        let sheet = AddRepoViewModel(
            configPath: configPath, secrets: secrets, editing: key, section: section, prefixes: Self.prefixes(poll)
        ) { [weak self] saved in
            self?.saved(saved)
        }
        sheet.configCheck = { [secrets] path in await Self.configCheck(path, secrets: secrets) }
        // Also on the repo, so the error is still there once the sheet is closed.
        sheet.onSaveError = { [weak self] message in self?.show(ReposChange.failed(key: key, message: message).banner) }
        sheet.openSettings = { [weak self] in self?.openSettings() }
        sheet.apply = { [weak self] in self.map { AddRepo.apply(status: $0.status) } ?? .onNextStart }
        // SU11: the Check setup step asks Symphony, once it has read the repo saved.
        sheet.checkRepo = { [weak self] key in
            await SetupAPI.checkRepo(key) { repo in await self?.setupRequest(repo: repo) ?? .failed("") }
        }
        sheet.setupRequest = { [weak self] fix in await self?.setupRequest(fix: fix) ?? .failed("") }
        // S13: while instant updates are on, the sheet ends by connecting and testing the repo.
        sheet.readGitHubUpdates = { [weak self] in
            guard let self else { return .failed("") }
            return await GitHubUpdatesAPI.read(stateRoot: stateRoot(), fallback: AppStores.current.apiFallback, transport: AppStores.current.apiTransport)
        }
        sheet.gitHubUpdatesRequest = { [weak self] action, params in
            guard let self else { return .failed("") }
            return await GitHubUpdatesAPI.send(
                action, params: params, stateRoot: stateRoot(), fallback: AppStores.current.apiFallback, transport: AppStores.current.apiTransport
            )
        }
        sheet.onGitHubUpdates = { [weak self] section in self?.showGitHubUpdates(section) }
        sheet.loadInstantUpdates()
        sheet.startSymphony = { [weak self] in self?.start() }
        sheet.canStartSymphony = { [weak self] in self?.canStart() ?? false }
        sheet.openDestination = { [weak self] destination in self?.open(destination) }
        sheet.close = { [weak model] in model?.addRepo = nil }
        model.addRepo = sheet
    }

    /// Each repo's identifier prefix as Symphony last reported it, by key; empty while it isn't answering.
    private static func prefixes(_ poll: ReposPoll?) -> [String: RepoStatus.Prefix] {
        guard case let .repos(repos, _)? = poll else { return [:] }
        return Dictionary(repos.compactMap { repo in repo.prefix.map { (repo.key, $0) } }, uniquingKeysWith: { first, _ in first })
    }

    /// Check Again for `repo`, or `fix`, sent to the Symphony running now.
    private func setupRequest(fix: [String: Any]? = nil, repo: String? = nil) async -> SetupAPI.Result {
        await SetupAPI.send(
            fix: fix, repo: repo, stateRoot: stateRoot(), fallback: AppStores.current.apiFallback, transport: AppStores.current.apiTransport
        )
    }

    /// Where an `open` fix in the Check setup step goes.
    private func open(_ destination: SetupDestination) {
        switch destination {
        case .settings:
            openSettings()
        case .symphonyYML:
            NSWorkspace.shared.open(URL(fileURLWithPath: configPath))
        case let .linear(url):
            URLOpener.open(url ?? URL(string: "https://linear.app")!)
        case let .drainReport(url):
            if let url { URLOpener.open(url) } else { openSetup() }
        case .repos:
            // The repo is saved: the sheet closes on it.
            model?.addRepo?.finish()
        case .update:
            checkForUpdates()
        }
    }

    /// Shows the repo from the file and gets Symphony to use it: Symphony reads routes while it runs, but makes a repo's
    /// workflow store and its own clone only when it starts. An Edit sheet closes; Add Repo's goes on to Check setup.
    private func saved(_ saved: AddRepoViewModel.Saved) {
        switch saved {
        case let .added(key, madeDefault, workflow):
            if let workflow { pendingWorkflows.record(workflow, for: key) }
            let apply = AddRepo.apply(status: status)
            if apply == .onNextStart { checkAtStart(key) }
            // The sheet stays open on its Check setup step.
            finish(
                .added(key: key, apply: apply, madeDefault: madeDefault, workflow: workflow),
                apply: apply,
                closesSheet: false,
                question: { AddRepo.restartQuestion(key: key, runs: $0) }
            )
        case let .edited(original, entry, previousDefault):
            let apply = EditRepo.apply(status: status, from: original, to: entry)
            let madeDefault = entry.isDefault == true && original.isDefault != true
            finish(
                .edited(key: entry.key, apply: apply, madeDefault: madeDefault, previousDefault: previousDefault),
                apply: apply,
                question: { EditRepo.restartQuestion(key: entry.key, runs: $0) }
            )
        }
    }

    /// `symphony check` on the copy of `symphony.yml` at `path`, run as Start would run Symphony now. Setup's settings
    /// fixes run it too.
    static func configCheck(_ path: String, secrets: SecretsReader) async -> ConfigCheckResult {
        let settings = AppStores.current.settingsStore().loadSettings()
        let read = await withCheckedContinuation { continuation in
            secrets.read { continuation.resume(returning: $0) }
        }
        guard case let .success(values) = read else {
            return .failed("Couldn't read the app's secrets to run symphony check.")
        }
        return await SettingsViewModel.runConfigCheck(configPath: path, settings: settings, secrets: values)
    }

    /// Opens the Disconnect sheet on `key`, unless `symphony.yml` can't be read or the repo can't be disconnected.
    private func disconnect(_ key: String) {
        guard let model, model.addRepo == nil, model.disconnect == nil, model.workflowSetup == nil else { return }
        let entries: [RepositoryEntry]
        switch ReposConfig.read(path: configPath).entries {
        case let .success(read):
            entries = read
        case let .failure(problem):
            show(ReposChange.failed(key: key, message: problem.message).banner)
            return
        }
        if let problem = DisconnectRepo.problem(key: key, entries: entries) {
            show(ReposChange.failed(key: key, message: problem).banner)
            return
        }
        guard let entry = entries.first(where: { $0.key == key }) else { return }
        model.disconnect = DisconnectSheetModel(DisconnectRepo.Sheet(entry: entry, entries: entries))
    }

    /// Removes the sheet's repo from `symphony.yml`, making the picked repo the default first. When the sheet asks to,
    /// then asks Symphony again whether an agent uses the clone and deletes it only if not. Never deletes a local
    /// folder.
    private func confirmDisconnect(_ sheet: DisconnectSheetModel) {
        guard let model else { return }
        let key = sheet.content.key
        let newDefault = sheet.content.candidates == nil ? nil : sheet.newDefault
        // Checked again after the write: a clone that became busy while the sheet was open stays, and the banner
        // says why.
        let gitHub = sheet.deleteClone ? sheet.content.gitHub : nil
        let next = DisconnectRepo.nextSelection(after: key, in: model.window.repos.map(\.key))
        model.disconnect = nil
        do {
            try SymphonyConfigFile(path: configPath).disconnectRepository(key, newDefault: newDefault)
        } catch {
            show(ReposChange.failed(key: key, message: "Couldn't disconnect \(key): \(error.localizedDescription)").banner)
            return
        }
        pendingWorkflows.clear(key)
        let apply = AddRepo.apply(status: status)
        let question = { (runs: Int) in DisconnectRepo.restartQuestion(key: key, runs: runs) }
        guard let gitHub else {
            finish(.disconnected(key: key, apply: apply, newDefault: newDefault, next: next), apply: apply, question: question)
            return
        }
        Task {
            let outcome = await removeCheckedClone(of: gitHub)
            finish(
                .disconnected(key: key, apply: apply, newDefault: newDefault, next: next, clone: outcome),
                apply: apply,
                question: question
            )
        }
    }

    /// Asks before deleting Symphony's clone of a managed repo, asks Symphony again whether an agent uses it, then
    /// deletes it if it is inside the clones folder.
    private func removeClone(_ key: String) {
        guard let model, let repo = model.window.repos.first(where: { $0.key == key }),
              let gitHub = repo.source.managedGitHub, let path = repo.actions.cloneRemoval?.path else { return }
        let question = ManagedClones.question(key: key, gitHub: gitHub, path: path)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = question.title
        alert.informativeText = question.message
        alert.addButton(withTitle: ManagedClones.confirmTitle).hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        Task {
            let change: ReposChange
            switch await removeCheckedClone(of: gitHub) {
            case let .removed(path):
                change = .cloneRemoved(key: key, path: path)
            case let .kept(reason):
                change = .cloneKept(key: key, reason: reason)
            case let .failed(message):
                change = .failed(key: key, message: message)
            }
            update(status: status)
            show(change.banner)
        }
    }

    /// Checks again whether Symphony's clone of `gitHub` can go, since an agent may have started on it while the
    /// question was open, and deletes it only then.
    private func removeCheckedClone(of gitHub: String) async -> ManagedClones.Outcome {
        if ReposList.isAnswering(status) {
            poll = await AppStores.current.fetchRepos(stateRoot: stateRoot())
        }
        let root = ReposConfig.read(path: configPath).clonesRoot
        let removal = ManagedClones.removal(gitHub: gitHub, root: root, status: status, poll: poll)
        return await Task.detached { ManagedClones.remove(removal, root: root) }.value
    }

    /// Shows `banner` in place of the last one, and selects its repo now or once the window lists it.
    private func show(_ banner: ReposBanner) {
        guard let model else { return }
        model.banner = banner
        model.pendingSelection = banner.key
        select(in: model)
    }

    /// Runs a fix from the Needs attention box.
    private func fix(_ fix: RepoHealth.Fix) {
        switch fix {
        case let .openWorkflow(url), let .viewPullRequest(url), let .openOnGitHub(url), let .openInLinear(url):
            URLOpener.open(url)
        case let .revealInFinder(path), let .revealWorktree(path):
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        case let .copyError(error):
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(error, forType: .string)
        case let .stopRun(identifier):
            stopRun(identifier)
        case let .setUpWorkflow(setup):
            setUpWorkflow(setup)
        }
    }

    /// Opens the WORKFLOW.md page on its own for a connected repo that has none. Create keeps the file in the pending
    /// store, so the repo shows it pending until Symphony reads it; `symphony.yml` is left as it is.
    private func setUpWorkflow(_ setup: ConnectedWorkflowSetup) {
        guard let model, model.addRepo == nil, model.disconnect == nil, model.workflowSetup == nil else { return }
        model.workflowSetup = WorkflowSetupSheetModel(setup: setup) { [weak self] pending in
            guard let self else { return }
            pendingWorkflows.record(pending, for: setup.key)
            // A Create that finishes after Cancel still added the file, but leaves a sheet opened since alone.
            if self.model?.workflowSetup?.setup == setup { self.model?.workflowSetup = nil }
            update(status: status)
            show(ReposBanner(key: setup.key, text: setup.createdMessage(pending)))
        }
    }

    /// Asks before stopping the agent on `identifier`, then asks Symphony to stop it. A failure shows under the
    /// problem's line.
    private func stopRun(_ identifier: String) {
        guard let model, !model.stopping.contains(identifier) else { return }
        let question = RepoHealth.stopQuestion(issueIdentifier: identifier)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = question.title
        alert.informativeText = question.message
        alert.addButton(withTitle: RepoHealth.stopConfirmTitle).hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        model.stopping.insert(identifier)
        model.stopFailures[identifier] = nil
        let key = model.selection
        let stateRoot = stateRoot()
        Task {
            let result = await AppStores.current.sendControl(.stop(identifier), stateRoot: stateRoot)
            guard let model = self.model else { return }
            model.stopping.remove(identifier)
            switch result {
            case .done, .moved:
                show(ReposBanner(key: key, text: RepoHealth.stoppedMessage(issueIdentifier: identifier)))
            case let .failed(message):
                model.stopFailures[identifier] = message
            }
            update(status: status)
        }
    }

    /// Sends a repository's Pause or Resume and polls at once, so its row shows the pause; the banner says what it did
    /// or why it failed.
    private func sendPause(_ control: RepoPauseControl, _ action: ControlAction) async -> Bool {
        let result = await AppStores.current.sendControl(action, stateRoot: stateRoot())
        afterControl()
        switch result {
        case .done, .moved:
            show(ReposBanner(key: control.key, text: control.doneMessage(action)))
            return true
        case let .failed(message):
            show(ReposChange.failed(key: control.key, message: message).banner)
            return false
        }
    }

    /// Shows what a change did and gets Symphony to use it, asking first when the restart waits for agent runs.
    private func finish(
        _ change: ReposChange,
        apply: AddRepoApply?,
        closesSheet: Bool = true,
        question: @escaping (_ runs: Int) -> (title: String, message: String)
    ) {
        if closesSheet { model?.addRepo = nil }
        update(status: status)
        show(change.banner)
        switch apply {
        case .restart?:
            restart()
        case let .askToRestart(runs)?:
            // After the sheet has closed, so the alert sits on the window.
            DispatchQueue.main.async { [weak self] in self?.askToRestart(question(runs), later: change.laterBanner) }
        case .onNextStart?, .restartManually?, nil:
            break
        }
    }

    private func askToRestart(_ question: (title: String, message: String), later: ReposBanner) {
        let alert = NSAlert()
        alert.messageText = question.title
        alert.informativeText = question.message
        alert.addButton(withTitle: "Restart When Runs Finish")
        alert.addButton(withTitle: "Later")
        if alert.runModal() == .alertFirstButtonReturn {
            restart()
        } else {
            show(later)
        }
    }

    func windowDidMove(_ notification: Notification) {
        window?.saveFrame(to: frame, after: notification)
    }

    func windowDidResize(_ notification: Notification) {
        window?.saveFrame(to: frame, after: notification)
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        window?.saveFrame(to: frame, after: notification)
    }

    func windowWillClose(_ notification: Notification) {
        window?.saveFrame(to: frame, after: notification)
        window = nil
        model = nil
        poll = nil
    }
}
