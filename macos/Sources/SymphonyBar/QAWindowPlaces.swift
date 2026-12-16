import AppKit
import Combine
import SymphonyBarCore
import SymphonyBarUI

/// QA mode only: opens what a QA session asks for in the running window (`QAOpenRequest`), through the functions the
/// window's own clicks call, and keeps the element report's state telling what the window shows. Each opens from the
/// window's content as a first launch opens it, so a place is the same whatever the session before it did.
@MainActor
final class QAWindowPlaces {
    /// How long a request has in all. Who asks waits longer (the adapter's SHOWN_WITHIN_MS), so it hears why.
    nonisolated static let shownWithin: TimeInterval = 10
    private static let poll: Duration = .milliseconds(50)

    private var model: SymphonyWindowModel
    private let window: NSWindow
    private var changes: AnyCancellable?
    private var follower: QAOpenRequestFollower?
    private var opening: Task<Void, Never>?

    /// Puts the content a first launch opens in the window, and answers its model; nil once the window closed.
    private let startAnew: () -> SymphonyWindowModel?
    private let shownWithin: TimeInterval

    init(
        model: SymphonyWindowModel, window: NSWindow, shownWithin: TimeInterval = QAWindowPlaces.shownWithin,
        startAnew: @escaping () -> SymphonyWindowModel?
    ) {
        self.model = model
        self.window = window
        self.shownWithin = shownWithin
        self.startAnew = startAnew
        observe()
    }

    private func observe() {
        let observed = [model.objectWillChange.eraseToAnyPublisher(), model.settingsPage?.objectWillChange.eraseToAnyPublisher(),
                        model.reposPage?.model.objectWillChange.eraseToAnyPublisher()].compactMap(\.self)
        // After the turn that changes it: the publishers tell of a change before it is made.
        changes = Publishers.MergeMany(observed).receive(on: DispatchQueue.main).sink { [weak self] in self?.report() }
        report()
    }

    func follow(_ file: URL) {
        let follower = QAOpenRequestFollower(file: file) { [weak self] in self?.open($0) }
        self.follower = follower
        do { try follower.start() } catch { NSLog("QA open requests can't be followed at \(file.path): \(error)") }
    }

    func stop() {
        opening?.cancel()
        follower?.stop()
        changes = nil
    }

    // MARK: What shows

    private func report() {
        let state = state
        QAElementRecorder.current?.setPage(
            SymphonyView(rawValue: state.page ?? ""), ticket: state.ticket, pullRequest: state.pullRequest, tab: state.tab, item: state.item,
            sheet: state.sheet
        )
    }

    private var state: QAElementReport.State {
        let onPage = !model.showsPage
        return QAElementReport.State(
            page: model.selection.rawValue, pageTitle: model.selection.title, ticket: model.shownTicket,
            pullRequest: model.shownPullRequest.map { "\($0.repoKey)#\($0.number)" }, tab: onPage ? tab : nil, item: onPage ? item : nil, sheet: sheet
        )
    }

    private var tab: String? {
        switch model.selection {
        case .settings: model.settingsPage?.section.rawValue
        case .shipped: model.shippedTab.rawValue
        default: nil
        }
    }

    private var item: String? {
        switch model.selection {
        case .initiatives: initiative { $0.id == self.model.initiativeSelection }?.identifier
        case .providers: model.providerSelection
        case .repos: model.reposPage?.model.selection
        default: nil
        }
    }

    /// The sheet over the window by name, or the Inbox's drawer.
    private var sheet: String? {
        let repos = model.selection == .repos ? model.reposPage?.model : nil
        let open: [(String, Bool)] = [
            (QAOpenRequest.Sheet.pause.rawValue, model.pauseSheetShown), ("stop", model.stopSheet != nil), ("move", model.moveSheet != nil),
            ("cancel", model.ticketCancelSheet != nil), ("inbox-move", model.inboxSheet != nil), ("ticket-view", model.ticketViewSheet != nil),
            ("setup", model.setupSheet != nil), ("github-updates", model.githubUpdatesSheet != nil),
            (QAOpenRequest.Sheet.addRepo.rawValue, repos?.addRepo != nil), ("disconnect", repos?.disconnect != nil),
            ("workflow", repos?.workflowSetup != nil),
            (QAOpenRequest.Sheet.inbox.rawValue, model.inboxDrawerShown && model.presentsInboxDrawer),
        ]
        return open.first(where: \.1)?.0
    }

    // MARK: Opening

    private func open(_ request: QAOpenRequest) {
        opening?.cancel()
        opening = Task { [weak self] in
            guard let answer = await self?.opened(request) else { return }
            self?.answer(answer)
        }
    }

    /// Opens what `request` asks for and says how it went; nil when a newer request took its place.
    func opened(_ request: QAOpenRequest) async -> QAOpenAnswer? {
        let deadline = Date().addingTimeInterval(shownWithin)
        do {
            let steps = try request.steps()
            guard let fresh = startAnew() else { return QAOpenAnswer(id: request.id, error: "the window closed") }
            model = fresh
            observe()
            closeWindowsOver()
            // AppKit shows one sheet at a time: the next one waits until the one before is gone.
            guard try await waits(to: deadline, until: { self.window.attachedSheet == nil }) else {
                return QAOpenAnswer(id: request.id, error: "the sheet open before did not close")
            }
            for step in steps { try await take(step, by: deadline) }
            guard try await waits(to: deadline, until: { request.isShown(in: self.state) }) else {
                return QAOpenAnswer(id: request.id, error: "the window did not show it: \(state)")
            }
            report()
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            return QAOpenAnswer(id: request.id, shown: true)
        } catch let refusal as QAOpenRequest.Refusal {
            return QAOpenAnswer(id: request.id, notFound: refusal.why)
        } catch {
            return nil
        }
    }

    /// The sheets and the app's other windows (a session reader, the image viewer) of what showed before.
    private func closeWindowsOver() {
        window.sheets.forEach(window.endSheet)
        for other in NSApp.windows where other !== window && other.isVisible && other.styleMask.contains(.closable) { other.close() }
    }

    private func initiative(_ matches: (Initiative) -> Bool) -> Initiative? {
        model.initiatives?.initiatives.first(where: matches)
    }

    private func take(_ step: QAOpenRequest.Step, by deadline: Date) async throws {
        switch step {
        case let .page(view): model.show(view)
        case let .ticket(identifier): model.openTicket(identifier)
        case let .pullRequest(place): model.openPullRequest(place, url: nil)
        case let .settingsSection(section): model.settingsPage?.section = section
        case let .shippedTab(tab): model.shippedTab = tab
        case let .initiative(identifier):
            // Its card shows once the page has read the initiatives.
            _ = try await waits(to: deadline, until: { self.model.initiatives != nil })
            guard let initiative = initiative({ $0.identifier == identifier }) else {
                let known = model.initiatives?.initiatives.map(\.identifier).joined(separator: ", ") ?? "none was read"
                throw QAOpenRequest.Refusal(why: "no initiative is \(identifier): \(known)")
            }
            model.showInitiative(initiative.id)
        case let .provider(id): model.providerSelection = id
        case let .repo(key): model.reposPage?.model.selection = key
        case .sheet(.inbox): model.toggleInboxDrawer()
        case .sheet(.pause): model.openPauseSheet()
        case .sheet(.addRepo): model.reposPage?.model.onAddRepo()
        }
    }

    /// Whether `condition` came to hold by `deadline`; throws when a newer request cancelled this one.
    private func waits(to deadline: Date, until condition: () -> Bool) async throws -> Bool {
        while !condition() {
            if Date() >= deadline { return false }
            try await Task.sleep(for: Self.poll)
        }
        return true
    }

    private func answer(_ answer: QAOpenAnswer) {
        do { try follower?.answer(answer) } catch { NSLog("QA's open request \(answer.id) could not be answered: \(error)") }
    }
}
