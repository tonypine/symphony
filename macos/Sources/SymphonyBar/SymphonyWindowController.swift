import AppKit
import SwiftUI
import SymphonyBarCore

/// Owns the single Symphony window (DD1). While it is open the app is a regular app, with a Dock icon, a ⌘-Tab entry
/// and its main menu; once it closes the app is back in the menu bar only (DD2). Its frame and view come back after
/// a close and a relaunch.
@MainActor
final class SymphonyWindowController: NSObject, NSWindowDelegate, NSMenuItemValidation {
    static let windowTitle = "Symphony"
    /// The window's frame, in the app's defaults so QA mode keeps it under the QA root.
    private let frame = WindowFrameStore(name: "SymphonyMainWindow", defaults: AppStores.current.defaults)
    /// The app's defaults key for the view shown last.
    private static let viewKey = "SymphonyWindowView"

    let client: LiveAPIClient
    /// The app's version, shown in the sidebar footer while Symphony doesn't say its own.
    var appVersion = ""
    /// Symphony's state directory, for the control URL Diagnostics shows.
    var stateRoot: () -> URL = { StateRoot.locate(environment: AppStores.current.environment) }
    var onAction: (WindowState.Action) -> Void = { _ in }
    /// Opens the Repos page; with a repo key, on that repo's Review sheet.
    var openRepos: (String?) -> Void = { _ in }
    var canOpenLogs: () -> Bool = { false }
    /// Called once a control request from the window was answered, so the menu follows too.
    var afterControl: () -> Void = {}
    /// The app's own build, for Setup's build warning.
    var appBuild = AppBuild(build: 0, isDevelopment: true)
    /// The app's secrets, for the `symphony check` a Setup settings fix runs.
    var secrets: SecretsReader?
    /// The app's graceful restart of Symphony, for the guided setup's Restart Symphony.
    var restartSymphony: () -> Void = {}
    /// The Settings page's form (TP-1575): its unsaved edits stay while the window is open and go when it closes.
    var settingsPage: SettingsPage?
    /// The Repos page (SY-4): its selection stays across launches, its sheets close with the window.
    var reposPage: ReposPageHost?
    /// Providers › Anthropic's Claude block: Symphony's Claude connection and its login.
    var claudeConnection: ClaudeConnectionModel?

    private var window: NSWindow?
    private(set) var model: SymphonyWindowModel?
    /// Draws a model in the window, in place of the one before.
    private var showContent: (SymphonyWindowModel) -> Void = { _ in }
    /// The session readers (D4, TP-1452), which stay open after the main window closes.
    private lazy var readers = SessionReaderWindows(client: client)
    /// The image viewer, one window for every screenshot.
    private let imageViewer = ImageViewerWindow()
    /// QA mode only: opens what a QA session asks for, and reports what the window shows.
    private(set) var qaPlaces: QAWindowPlaces?
    private var state = WindowState.stopped
    private var paused = false
    private var updateHold: UpdateHold?

    init(client: LiveAPIClient) {
        self.client = client
    }

    var isOpen: Bool { window != nil }

    /// What waits on the Director, shown on the Dock icon while the window is open (the app has no Dock icon
    /// otherwise); nil clears it.
    var dockBadge: Int? {
        didSet { showDockBadge() }
    }

    private func showDockBadge() {
        NSApp.dockTile.badgeLabel = window == nil ? nil : dockBadge.map(String.init)
    }

    /// Opens the window on `view`.
    func show(view: SymphonyView) {
        show()
        model?.show(view)
    }

    /// SU12: opens the window on the Setup page, with the first launch's welcome line when `welcome` is given.
    func showSetup(welcome: String?) {
        show(view: .setup)
        model?.setupWelcome = welcome
    }

    /// Opens the window on Home with the Inbox's drawer, on the item of issue id `id` when it is listed.
    func showInbox(selecting id: String?) {
        show()
        model?.showInbox(selecting: id)
    }

    /// Opens the window on the Inbox item of issue id `id` with its `move` sheet: nothing changes until the sheet's
    /// button is pressed.
    func showInbox(selecting id: String, opening move: InboxMove) {
        show()
        model?.showInbox(selecting: id, opening: move)
    }

    /// Opens the window on the page of ticket `identifier` (QA mode's `SYMPHONY_BAR_QA_OPEN_TICKET`).
    func showTicket(_ identifier: String) {
        show()
        model?.openTicket(identifier)
    }

    /// Opens the window with the Pause Dispatch sheet: nothing pauses until its button is pressed.
    func showPauseSheet() {
        show()
        model?.openPauseSheet()
    }

    /// Opens the window on its Repos page (SY-4), on the repo and the sheet `opening` asks for.
    func showRepos(_ opening: ReposOpening) {
        show(view: opening.view)
        reposPage?.open(opening)
    }

    /// Opens the window, or brings it to the front.
    /// The GitHub updates card shows `section` until the state poll reports something new (Add Repo's Instant updates).
    func showGitHubUpdates(_ section: GitHubUpdatesSection) {
        model?.acceptGitHubUpdates(section)
    }

    /// Grant Permission… and Sign In…: Terminal runs the app's `gh` with `arguments` from a `.command` script in the
    /// app's temporary folder, so the person approves in gh's own words. Answers why it couldn't.
    static func openGitHubTerminal(_ arguments: [String]) -> String? {
        let environment = AppStores.current.environment
        guard let gh = GitHubCLI.locate(environment: environment) else {
            return "Couldn't find the GitHub CLI (gh). Install it with brew install gh, then try again."
        }
        guard let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: TerminalDashboard.terminalBundleIdentifier) else {
            return "Terminal.app was not found."
        }
        let script = FileManager.default.temporaryDirectory.appendingPathComponent(GitHubUpdatesSetup.terminalScriptFileName)
        do {
            try GitHubUpdatesSetup.terminalScript(gh: gh, arguments: arguments, environment: environment).write(to: script, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        } catch {
            return "Couldn't open Terminal: \(error.localizedDescription)"
        }
        NSWorkspace.shared.open([script], withApplicationAt: terminal, configuration: NSWorkspace.OpenConfiguration()) { _, error in
            guard let error else { return }
            DispatchQueue.main.async { SymphonyRunner.showAlert(title: "Couldn't open Terminal", body: error.localizedDescription) }
        }
        return nil
    }

    func show() {
        if window == nil { makeWindow() }

        NSApp.setActivationPolicy(.regular)
        showDockBadge()
        SymphonyRunner.activateApp()
        window?.makeKeyAndOrderFront(nil)
        // Puts the window in front even if the system still declined to activate the app.
        window?.orderFrontRegardless()
        client.isVisible = true
    }

    /// The window, not yet in front, on the content a launch opens.
    func makeWindow() {
        let model = newModel()
        self.model = model
        let hostingController = NSHostingController(rootView: Self.content(of: model))
        showContent = { [weak hostingController] in hostingController?.rootView = Self.content(of: $0) }
        // The Director draws its own bar (TP-1496): nothing of SwiftUI's goes in a system toolbar, the window has
        // none, and its title is not drawn; the window buttons stay over the sidebar's top.
        hostingController.sceneBridgingOptions = []
        // The window keeps the size the user set: the content's minimum never widens it, `contentMinSize` bounds it.
        hostingController.sizingOptions = []
        let window = NSWindow(contentViewController: hostingController)
        window.title = Self.windowTitle
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.styleMask = [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView]
        window.toolbar = nil
        // No line or band of the system's under the window's buttons (SY-46): the sidebar runs unbroken behind
        // them, and the window bar's own hairline is the only line, at its 44 pt.
        window.titlebarSeparatorStyle = .none
        window.setContentSize(NSSize(width: DesignTokens.Layout.windowWidth, height: DesignTokens.Layout.windowHeight))
        window.contentMinSize = NSSize(
            width: DesignTokens.Layout.minWindowWidth,
            height: DesignTokens.Layout.minWindowHeight
        )
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.restoreFrame(from: frame)
        self.window = window
        if let qaMode = AppStores.current.qaMode {
            let places = QAWindowPlaces(model: model, window: window) { [weak self] in self?.startContentAnew() }
            places.follow(qaMode.openRequestFile)
            qaPlaces = places
        }
    }

    /// What the window draws. Another model is another tree: nothing a view kept for itself (a sort, an unfolded row)
    /// goes with it.
    private static func content(of model: SymphonyWindowModel) -> some View {
        SymphonyWindowView(model: model).id(ObjectIdentifier(model)).environment(\.openURL, URLOpener.action).pointerButtons()
    }

    /// QA mode only: the window's content as a first launch opens it, in the window that shows. The content before it is
    /// left as a close leaves it, and what it remembered (the scope, a page's slice, the repo picked) is forgotten;
    /// what was saved, sent or deleted stays.
    @discardableResult
    func startContentAnew() -> SymphonyWindowModel {
        leaveContent()
        settingsPage?.forgetChoices()
        reposPage?.forgetChoices()
        let defaults = AppStores.current.defaults
        OverviewScope.all.save(to: defaults)
        InsightsSlice().save(to: defaults)
        RecentlyDoneChoices().save(to: defaults)
        let model = newModel()
        self.model = model
        showContent(model)
        // Its pages read with the next poll: this one.
        client.refresh()
        return model
    }

    /// The content's end, at the window's close and before new content.
    private func leaveContent() {
        // An Inbox answer held for Undo goes now: its banner closes with the window.
        model?.sendHeldNow()
        // The ticket page shown is left: its look goes now.
        model?.leaveTicketPage()
        // The live channel closes with the window; the next window opens its own.
        model?.eventStream.stop()
        // The Settings page's unsaved edits close with the window, as the old Settings window's did.
        settingsPage?.leave()
        // The Repos page's sheets close with the window, as they closed with the old Repos window.
        reposPage?.windowClosed()
    }

    /// What the window shows, as the app stands now.
    private func newModel() -> SymphonyWindowModel {
        let saved = AppStores.current.defaults.object(forKey: Self.viewKey) as? String
        let eventStream = EventStream(
            base: { [weak self] in self.flatMap { StateRoot.controlURL(in: $0.stateRoot(), fallback: AppStores.current.apiFallback) } },
            connect: AppStores.current.apiStreamTransport
        )
        let model = SymphonyWindowModel(client: client, eventStream: eventStream, selection: SidebarRows().restoredView(saved: saved))
        model.state = state
        model.paused = paused
        model.updateHold = updateHold
        model.appVersion = appVersion
        model.apiURL = { [weak self] in self.flatMap { StateRoot.controlURL(in: $0.stateRoot(), fallback: AppStores.current.apiFallback) } }
        model.canOpenLogs = { [weak self] in self?.canOpenLogs() ?? false }
        model.onSelect = { view in AppStores.current.defaults.set(view.rawValue, forKey: Self.viewKey) }
        model.onAction = { [weak self] action in self?.onAction(action) }
        model.onOpenRepos = { [weak self] key in self?.openRepos(key) }
        model.settingsPage = settingsPage
        // Settings › Infrastructure reads again on Symphony's notices of infrastructure writes while it shows.
        settingsPage?.infrastructure?.listen(to: eventStream)
        // So does the address, each step of a switch among them.
        settingsPage?.address?.listen(to: eventStream)
        // And the Repos page's Infrastructure section, each step of a deploy among them.
        reposPage?.infrastructure.listen(to: eventStream)
        model.reposPage = reposPage
        if let claudeConnection { model.claudeConnection = claudeConnection }
        model.scope = OverviewScope.load(from: AppStores.current.defaults)
        model.onScopeChange = { scope in scope.save(to: AppStores.current.defaults) }
        model.insightsSlice = InsightsSlice.load(from: AppStores.current.defaults)
        model.onInsightsSliceChange = { slice in slice.save(to: AppStores.current.defaults) }
        model.onControl = { [weak self] action in
            guard let self else { return .done }
            let result = await AppStores.current.sendControl(action, stateRoot: stateRoot())
            afterControl()
            return result
        }
        model.onCheckNow = { [weak self] identifier in
            guard let self else { return .failed("") }
            return await WatchCheck.send(
                identifier, stateRoot: stateRoot(), fallback: AppStores.current.apiFallback, transport: AppStores.current.apiTransport
            )
        }
        model.onOpenURL = { url in URLOpener.open(url) }
        model.appBuild = appBuild
        model.configPath = { AppStores.current.settingsStore().loadSettings().configPath }
        model.onSetupRequest = { [weak self] fix in
            guard let self else { return .failed("") }
            let result = await SetupAPI.send(
                fix: fix, stateRoot: stateRoot(), fallback: AppStores.current.apiFallback, transport: AppStores.current.apiTransport
            )
            afterControl()
            return result
        }
        model.onGitHubUpdatesRequest = { [weak self] action, params in
            guard let self else { return .failed("") }
            let result = await GitHubUpdatesAPI.send(
                action, params: params, stateRoot: stateRoot(), fallback: AppStores.current.apiFallback, transport: AppStores.current.apiTransport
            )
            afterControl()
            return result
        }
        model.onGitHubUpdatesRead = { [weak self] in
            guard let self else { return .failed("") }
            return await GitHubUpdatesAPI.read(stateRoot: stateRoot(), fallback: AppStores.current.apiFallback, transport: AppStores.current.apiTransport)
        }
        model.onMoveWebhookSecret = { [weak self] in
            guard let self else { return .nothingHandedOff }
            let stores = AppStores.current
            return stores.settingsStore().moveWebhookSecret(handedOffAt: stores.webhookSecretHandOff(stateRoot: stateRoot()))
        }
        model.onWebhookSecretStored = { AppStores.current.settingsStore().hasWebhookSecret }
        model.onOpenGitHubTerminal = { arguments in Self.openGitHubTerminal(arguments) }
        model.onRestartSymphony = { [weak self] in self?.restartSymphony() }
        model.onCheckConfig = { [weak self] path in
            guard let secrets = self?.secrets else { return .failed("The app's secrets aren't available to run symphony check.") }
            return await ReposPageHost.configCheck(path, secrets: secrets)
        }
        model.onOpenImageViewer = { [weak self] set, current, images in
            self?.imageViewer.open(set, current: current, images: images)
        }
        model.onReadSession = { [weak self] identifier, run, follow in
            self?.readers.open(identifier: identifier, run: run, follow: follow)
        }
        model.loadProviderKeys(with: secrets)
        return model
    }

    /// Called after each status poll and child process event. `lag` says why the status's state isn't current: the
    /// pages stay, and the status line says so (TP-1562).
    func update(status: SymphonyStatus, configPath: String, lag: String? = nil) {
        let next = WindowState(status: status, hasConfig: WindowState.hasConfig(path: configPath), lag: lag)
        if case .paused = status { paused = true } else { paused = false }
        // Fresh values as soon as Symphony answers, rather than at the next poll.
        if next == .connected, state != .connected { client.refresh() }
        state = next
        model?.state = next
        model?.paused = paused
    }

    /// Called after each change to the update under way: nil once none is.
    func update(updateHold: UpdateHold?) {
        guard updateHold != self.updateHold else { return }
        self.updateHold = updateHold
        model?.updateHold = updateHold
    }

    // MARK: View menu

    /// The main menu's View items: one per destination on ⌘1–⌘5 (TP-1455), Open Inbox on ⇧⌘I (Home's drawer), Hide or
    /// Show Sidebar on ⌃⌘S (TP-1498), Back
    /// and Forward on ⌘[ and ⌘], ⌘F (the page's search on Tickets, Shipped and Audit, Find a Ticket elsewhere), Find a
    /// Ticket on ⌥⌘F beside a page's search (TP-1497), and Refresh on ⌘R.
    func viewMenu() -> NSMenu {
        let menu = NSMenu(title: "View")
        for entry in SidebarRows().menuItems {
            let item = NSMenuItem(title: entry.title, action: #selector(selectDestination(_:)), keyEquivalent: entry.keyEquivalent)
            item.representedObject = entry.destination.rawValue
            item.target = self
            menu.addItem(item)
        }
        let inbox = NSMenuItem(title: HomeInbox.openInboxTitle, action: #selector(openInbox(_:)), keyEquivalent: "I")
        inbox.keyEquivalentModifierMask = [.command, .shift]
        inbox.target = self
        menu.addItem(inbox)
        menu.addItem(.separator())
        // The sidebar folds to its glyphs and back (TP-1498), as the window bar's toggle does.
        let sidebar = NSMenuItem(title: "Hide Sidebar", action: #selector(toggleSidebar(_:)), keyEquivalent: "s")
        sidebar.keyEquivalentModifierMask = [.command, .control]
        sidebar.target = self
        menu.addItem(sidebar)
        menu.addItem(.separator())
        let back = NSMenuItem(title: NavigationHistory.backTitle, action: #selector(goBack(_:)), keyEquivalent: String(NavigationHistory.backKey))
        back.target = self
        menu.addItem(back)
        let forward = NSMenuItem(title: NavigationHistory.forwardTitle, action: #selector(goForward(_:)), keyEquivalent: "]")
        forward.target = self
        menu.addItem(forward)
        menu.addItem(.separator())
        let find = NSMenuItem(title: TicketFinder.menuTitle, action: #selector(find(_:)), keyEquivalent: "f")
        find.target = self
        menu.addItem(find)
        let findItem = NSMenuItem(title: TicketFinder.menuTitle, action: #selector(findTicket(_:)), keyEquivalent: "f")
        findItem.keyEquivalentModifierMask = [.command, .option]
        findItem.target = self
        menu.addItem(findItem)
        let inspector = NSMenuItem(title: "Show Inspector", action: #selector(toggleInspector(_:)), keyEquivalent: "i")
        inspector.keyEquivalentModifierMask = [.command, .option]
        inspector.target = self
        menu.addItem(inspector)
        menu.addItem(.separator())
        let refresh = NSMenuItem(title: "Refresh", action: #selector(refresh(_:)), keyEquivalent: "r")
        refresh.target = self
        menu.addItem(refresh)
        return menu
    }

    @objc private func selectDestination(_ sender: NSMenuItem) {
        guard let destination = (sender.representedObject as? String).flatMap(Destination.init(rawValue:)) else { return }
        model?.show(destination)
    }

    @objc private func openInbox(_ sender: Any?) {
        model?.showInbox()
    }

    @objc private func refresh(_ sender: Any?) {
        if let model { model.refresh() } else { client.refresh() }
    }

    @objc private func find(_ sender: Any?) {
        model?.find()
    }

    @objc private func findTicket(_ sender: Any?) {
        model?.findTicket()
    }

    @objc private func toggleInspector(_ sender: Any?) {
        model?.toggleInspector()
    }

    @objc private func toggleSidebar(_ sender: Any?) {
        model?.toggleSidebar()
    }

    @objc private func goBack(_ sender: Any?) {
        model?.goBack()
    }

    @objc private func goForward(_ sender: Any?) {
        model?.goForward()
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard window?.isKeyWindow == true else { return false }
        switch menuItem.action {
        case #selector(goBack(_:)): return model?.canGoBack ?? false
        case #selector(goForward(_:)): return model?.history.canGoForward ?? false
        case #selector(toggleInspector(_:)):
            menuItem.title = model?.inspectorTitle ?? "Show Inspector"
            return model?.hasInspector ?? false
        case #selector(toggleSidebar(_:)):
            menuItem.title = model?.sidebarMenuTitle ?? "Hide Sidebar"
            return model != nil
        case #selector(find(_:)):
            menuItem.title = model?.commandF.menuTitle ?? TicketFinder.menuTitle
            return true
        case #selector(findTicket(_:)):
            // ⌘F is Find a Ticket where the page has no search of its own: one item says it.
            menuItem.isHidden = !(model?.hasPageSearch ?? false)
            return model?.hasPageSearch ?? false
        default: return true
        }
    }

    // MARK: NSWindowDelegate

    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard let window else { return }
        client.isVisible = window.occlusionState.contains(.visible)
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

    /// Whether the Inbox holds an answer for Undo, still to send.
    var holdsAnswer: Bool { model?.holdsAnswer ?? false }

    /// Sends the Inbox answer held for Undo at once, and waits for Symphony's answer: the app is quitting.
    func sendHeldAnswer() async {
        await model?.sendHeldNow()?.value
    }

    /// Whether the ticket page shown sends its look when it is left.
    var holdsLook: Bool { model?.holdsLook ?? false }

    /// Sends the look of the ticket page shown and waits for Symphony's answer: the app is quitting.
    func sendLook() async {
        await model?.leaveTicketPage()?.value
    }

    func windowWillClose(_ notification: Notification) {
        window?.saveFrame(to: frame, after: notification)
        leaveContent()
        qaPlaces?.stop()
        qaPlaces = nil
        window = nil
        model = nil
        client.isVisible = false
        showDockBadge()
        NSApp.setActivationPolicy(.accessory)
    }
}
