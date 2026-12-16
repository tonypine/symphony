import AppKit
import Combine
import SymphonyBarCore
import SymphonyBarUI

/// QA mode only: opens what a QA session asks for in the running window (`QAOpenRequest`), through the functions the
/// window's own clicks call, and keeps the element report's state telling what the window shows.
@MainActor
final class QAWindowPlaces {
    private static let shownWithin: TimeInterval = 10
    private static let poll: Duration = .milliseconds(50)

    private let model: SymphonyWindowModel
    private let window: NSWindow
    private var changes: AnyCancellable?
    private var follower: QAOpenRequestFollower?
    private var opening: Task<Void, Never>?

    init(model: SymphonyWindowModel, window: NSWindow) {
        self.model = model
        self.window = window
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
            guard let self else { return }
            do {
                let steps = try request.steps()
                closeSheets()
                // AppKit shows one sheet at a time: the next one waits until the one before is gone.
                guard try await waits(until: { self.window.attachedSheet == nil }) else {
                    return answer(QAOpenAnswer(id: request.id, error: "the sheet open before did not close"))
                }
                for step in steps { try await take(step) }
                guard try await waits(until: { request.isShown(in: self.state) }) else {
                    return answer(QAOpenAnswer(id: request.id, error: "the window did not show it: \(state)"))
                }
                report()
                window.contentView?.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                answer(QAOpenAnswer(id: request.id, shown: true))
            } catch let refusal as QAOpenRequest.Refusal {
                answer(QAOpenAnswer(id: request.id, notFound: refusal.why))
            } catch {
                // A newer request took its place.
            }
        }
    }

    private func closeSheets() {
        model.dispatchPopoverShown = false
        model.pauseSheetShown = false
        model.stopSheet = nil
        model.moveSheet = nil
        model.ticketCancelSheet = nil
        model.inboxSheet = nil
        model.ticketViewSheet = nil
        model.setupSheet = nil
        model.githubUpdatesSheet = nil
        model.peek.close()
        model.inboxDrawerShown = false
        model.reposPage?.closeSheets()
    }

    private func initiative(_ matches: (Initiative) -> Bool) -> Initiative? {
        model.initiatives?.initiatives.first(where: matches)
    }

    private func take(_ step: QAOpenRequest.Step) async throws {
        switch step {
        case let .page(view):
            // A page opens as it first does, whatever was picked on it before.
            model.settingsPage?.section = .first
            model.shippedTab = .shipped
            model.initiativeSelection = nil
            model.providerSelection = nil
            model.show(view)
        case let .ticket(identifier): model.openTicket(identifier)
        case let .pullRequest(place): model.openPullRequest(place, url: nil)
        case let .settingsSection(section): model.settingsPage?.section = section
        case let .shippedTab(tab): model.shippedTab = tab
        case let .initiative(identifier):
            // Its card shows once the page has read the initiatives.
            _ = try await waits(until: { self.model.initiatives != nil })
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

    /// Whether `condition` came to hold in time; throws when a newer request cancelled this one.
    private func waits(until condition: () -> Bool) async throws -> Bool {
        let deadline = Date().addingTimeInterval(Self.shownWithin)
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
