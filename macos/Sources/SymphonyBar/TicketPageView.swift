import AppKit
import SwiftUI
import SymphonyBarCore
import SymphonyBarUI

// MARK: - The window model's ticket page, navigation and Stop Run

extension SymphonyWindowModel {
    /// The ticket whose page the window shows, nil on a sidebar view.
    var shownTicket: String? {
        if case let .ticket(identifier) = history.current { return identifier }
        return nil
    }

    /// True on a ticket's or a pull request's page, where no sidebar view is selected.
    var showsPage: Bool { history.current.isPage }

    /// The page of the ticket shown, as last built from the client's last state and what the page read itself; nil
    /// until its first build. Reading it builds nothing (TP-1479).
    var ticketPage: TicketPage? { shownTicketModel?.page }

    /// The shown page's Timeline, built with the page.
    var ticketTimeline: TimelineModel? { shownTicketModel?.timeline }

    /// The model built last, while it is the shown ticket's.
    private var shownTicketModel: TicketPageModel? {
        guard let model = ticketPageStore.model, model.identifier == shownTicket else { return nil }
        return model
    }

    /// Asks for the shown page built again from its sources now; the builder builds only when they changed. `state` is
    /// the poll's.
    func buildTicketPage(state: Data?? = nil) {
        let identifier = shownTicket
        var sources = ticketSources
        sources.state = state ?? client.latestStateJSON
        sources.stops = localStops
        sources.inboxDecision = identifier.map { identifier in
            inbox?.items.contains { $0.identifier == identifier && $0.isDecision } ?? false
        } ?? false
        let store = ticketPageStore
        Task { await store.update(identifier: identifier, sources: sources) }
    }

    /// The store took a built page: the window bar's breadcrumb takes its epic, and its repo, now known, starts the feed
    /// and the look.
    func ticketPageBuilt(_ model: TicketPageModel?) {
        let epic = model.flatMap { $0.identifier == shownTicket ? $0.page.epicChip : nil }
        if ticketEpic != epic { ticketEpic = epic }
        guard let model, model.identifier == shownTicket else { return }
        ticketLook.repoKnown(model.repoKey, for: model.identifier)
        followTicketFeed(afterPoll: false)
    }

    /// The window is about to change: what the ticket page shows from it is set again once the change is made, once
    /// for every change made in the same turn of the run loop.
    func ticketContextChanging() {
        guard !ticketContextDue else { return }
        ticketContextDue = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            ticketContextDue = false
            showTicketContext()
        }
    }

    /// Sets what the ticket page shows from the window: the page draws again only when it differs (TP-1480).
    func showTicketContext() {
        ticketPageStore.show(ticketContext)
    }

    /// The shown ticket's open Questions and their picks, the chips, the Review, the event opened at and the banner.
    var ticketContext: TicketPageContext {
        guard let identifier = shownTicket else { return TicketPageContext() }
        let items = inbox?.items ?? []
        let open = ticketQuestions(identifier)
        return TicketPageContext(
            questions: open.questions,
            picks: open.picks(inboxPicks),
            sending: answering(identifier),
            failure: answerFailures[identifier],
            references: items.first { $0.identifier == identifier }?.references ?? [:],
            reviewItemID: items.first { $0.identifier == identifier && $0.waitsOnDirector }?.id,
            focus: ticketFocus?.identifier == identifier ? ticketFocus : nil,
            banner: ticketBanner(identifier)
        )
    }

    /// Opens the page of ticket `identifier` (D3), from any row that shows it.
    func openTicket(_ identifier: String) {
        guard shownTicket != identifier else { return }
        history.visit(.ticket(identifier))
        showPlace()
    }

    /// ⌘[: the peek's page before, while the Inbox shows one; the environments from one, or what the page that makes or
    /// edits one was opened from; else the place before.
    func goBack() {
        if peekCanGoBack {
            peek.goBack()
            return
        }
        if environmentFormShown {
            reposPage?.infrastructure.closeForm()
            return
        }
        if environmentShown {
            reposPage?.infrastructure.closeEnvironment()
            return
        }
        guard history.goBack() != nil else { return }
        showPlace()
    }

    var canGoBack: Bool { peekCanGoBack || environmentFormShown || environmentShown || history.canGoBack }

    /// The Repos page shows the page that makes or edits an environment.
    private var environmentFormShown: Bool { !showsPage && selection == .repos && repoInfrastructurePlace?.formTitle != nil }

    /// The Repos page shows one environment.
    private var environmentShown: Bool { !showsPage && selection == .repos && repoInfrastructurePlace?.environmentName != nil }

    /// ⌘[ in the drawer's peek returns to the page under it first.
    private var peekCanGoBack: Bool { inboxDrawerShown && peek.canGoBack }

    /// ⌘].
    func goForward() {
        guard history.goForward() != nil else { return }
        showPlace()
    }

    /// Shows the history's current place: a view takes the sidebar's selection; a page reads its endpoints.
    func showPlace() {
        // A page that opens reads its ticket's feed from the start.
        ticketFeed.follow(identifier: nil, repoKey: nil)
        switch history.current {
        case let .view(view):
            ticketFocus = nil
            selection = view
            buildTicketPage()
            readJournalIfDue()
        case let .ticket(identifier):
            // A Journal row's event stays the page's focus only on its own ticket.
            if ticketFocus?.identifier != identifier { ticketFocus = nil }
            ticketMessage.show(identifier)
            ticketDecisions.show(identifier)
            ticketSources = TicketPage.Sources()
            ticketSlowReadAt = nil
            ticketReads = ConditionalReads()
            readTicket(force: true)
            followTicketFeed(afterPoll: false)
        case .pullRequest:
            ticketFocus = nil
            pullRequestResult = nil
            buildTicketPage()
            readPullRequest()
        }
    }

    /// Follows the shown ticket's events feed once its repo is known (the reader reads it all then), and after a state
    /// poll reads what is new while the live channel isn't there to say so.
    func followTicketFeed(afterPoll: Bool) {
        guard let identifier = shownTicket else {
            ticketFeed.follow(identifier: nil, repoKey: nil)
            return
        }
        let started = ticketFeed.follow(identifier: identifier, repoKey: ticketPage?.repoKey)
        if afterPoll, !started { ticketFeed.statePolled() }
    }

    /// The feed's reader read: the page shows what it holds, or today's timeline without it.
    func ticketEventsChanged(_ events: TicketEventsPayload?) {
        guard let identifier = shownTicket, identifier == ticketFeed.identifier else { return }
        // The sources build the page again only when they changed.
        var sources = ticketSources
        sources.events = events
        sources.feedAbsence = ticketFeed.absence
        ticketSources = sources
    }

    /// Reads the shown ticket's endpoints: `/api/v1/:issue_identifier` and its decisions after each state poll, its runs
    /// and audit records every `ticketSlowInterval` or when `force`d. The ticket and decisions reads send the tag of the
    /// answer the page shows (TP-1492): an unchanged one comes back `304` with no body and leaves the page as it is.
    func readTicket(force: Bool = false) {
        guard let identifier = shownTicket, !readingTicket, state.countsKnown else { return }
        let slow = force || ticketSlowReadAt.map { Date().timeIntervalSince($0) >= Self.ticketSlowInterval } ?? true
        readingTicket = true
        Task {
            var sources = ticketSources
            var reads = ticketReads
            if case let .changed(data) = await client.read(TicketPage.issuePath(identifier), through: &reads) {
                sources.issue = data
            }
            if slow {
                if case let .loaded(data) = await client.get(TicketPage.runsPath) { sources.runs = data }
                var audit: [Data] = []
                for path in TicketPage.auditPaths(identifier, now: Date()) {
                    if case let .loaded(data) = await client.get(path) { audit.append(data) }
                }
                sources.audit = audit
                ticketSlowReadAt = Date()
            }
            let decisions = await client.read(TicketDecisionsEditor.path(identifier), through: &reads)
            readingTicket = false
            // A page left while its reads were out doesn't take them.
            guard shownTicket == identifier else { return }
            ticketReads = reads
            if case let .changed(data) = decisions { ticketDecisions.apply(data, for: identifier) }
            // A Check Now answer and the feed's events that came in meanwhile stay.
            sources.check = ticketSources.check
            sources.events = ticketSources.events
            sources.feedAbsence = ticketSources.feedAbsence
            // The page is built again once the sources changed; its repo starts the feed then (`ticketPageBuilt`).
            ticketSources = sources
        }
    }

    /// A run's More › Read the whole session: the session reader on `run` of `identifier`, following the run while the
    /// page shows the ticket.
    func readSession(_ identifier: String, run: RunGroupModel) {
        let runID = run.id
        onReadSession(identifier, run) { [weak self] in self?.sessionRun(identifier, runID: runID) }
    }

    /// Run `runID` of `identifier` as the page has it now; nil once the page shows another ticket or lost the run.
    func sessionRun(_ identifier: String, runID: String) -> RunGroupModel? {
        guard shownTicket == identifier else { return nil }
        return ticketTimeline?.run(runID)
    }

    /// Opens the Stop Run sheet on `identifier`; nothing is sent until its button is pressed.
    func openStopRun(_ identifier: String, origin: StopRunSheet.Origin) {
        guard !stopInFlight else { return }
        let running = overviewState?.running.first { $0.identifier == identifier }
        stopError = nil
        stopSheet = StopRunSheet(identifier: identifier, origin: origin, isRunning: running != nil, state: running?.state)
    }

    func cancelStop() {
        guard !stopInFlight else { return }
        stopSheet = nil
        stopError = nil
    }

    /// The sheet's button: the stop, then the Backlog move with the note when it is on. A failure keeps the sheet
    /// open and says why; once the run has stopped, pressing again only retries the move.
    func confirmStop(_ sheet: StopRunSheet, alsoBacklog: Bool, note: String) {
        guard !stopInFlight, sheet.canSend(alsoBacklog: alsoBacklog) else { return }
        stopInFlight = true
        stopError = nil
        Task {
            var sheet = sheet
            var failure: String?
            var stop: TicketPage.LocalStop?
            for action in sheet.actions(alsoBacklog: alsoBacklog, note: note) {
                if case let .failed(message) = await onControl(action) {
                    failure = message
                    break
                }
                switch action {
                case .stop:
                    stop = TicketPage.LocalStop(identifier: sheet.identifier, at: Date(), movedToBacklog: false)
                    sheet.isRunning = false
                case let .backlog(_, note):
                    if stop != nil {
                        stop?.movedToBacklog = true
                        stop?.note = note
                    } else if let index = localStops.lastIndex(where: { $0.identifier == sheet.identifier && Date().timeIntervalSince($0.at) < 120 }) {
                        // The move retried after the stop went through.
                        localStops[index].movedToBacklog = true
                        localStops[index].note = note
                    }
                default:
                    break
                }
            }
            if let stop { localStops.append(stop) }
            stopInFlight = false
            if let failure {
                stopError = failure
                stopSheet = sheet
            } else {
                stopSheet = nil
            }
            client.refresh()
            readTicket(force: true)
        }
    }

    /// A Move to… pick (TP-1328): opens the move's sheet; nothing moves until its button is pressed.
    func openMove(_ sheet: MoveSheet) {
        guard !moveInFlight else { return }
        moveError = nil
        moveSheet = sheet
    }

    func cancelMove() {
        guard !moveInFlight else { return }
        moveSheet = nil
        moveError = nil
    }

    /// The sheet's button: the move with the note. On success the sheet closes, the banner offers Undo for 10 s and
    /// the state and the page are read again at once; a failure keeps the sheet open and says why.
    func confirmMove(_ sheet: MoveSheet, note: String) {
        guard !moveInFlight else { return }
        moveInFlight = true
        moveError = nil
        Task {
            let result = await onControl(sheet.action(note: note))
            moveInFlight = false
            switch result {
            case .done, .moved:
                moveSheet = nil
                showMoveBanner(sheet.banner(after: result.moveOutcome ?? sheet.expectedOutcome))
            case let .failed(message):
                moveError = message
            }
            client.refresh()
            readTicket(force: true)
        }
    }

    /// Cancel Ticket… (TP-1317): opens the cancel's sheet; nothing is cancelled until its button is pressed.
    func openCancel(_ sheet: CancelTicketSheet) {
        guard !cancelInFlight else { return }
        cancelError = nil
        ticketCancelSheet = sheet
    }

    /// Keep It: the sheet closes and nothing is sent.
    func keepTicket() {
        guard !cancelInFlight else { return }
        ticketCancelSheet = nil
        cancelError = nil
    }

    /// The sheet's button: the cancel with the note. On success the sheet closes, the banner offers Undo for 10 s and
    /// the state and the page are read again at once; a refusal or a failure keeps the sheet open, with the note, and
    /// says why.
    func confirmCancel(_ sheet: CancelTicketSheet, note: String) {
        guard !cancelInFlight else { return }
        cancelInFlight = true
        cancelError = nil
        Task {
            let result = await onControl(sheet.action(note: note))
            cancelInFlight = false
            switch result {
            case .done, .moved:
                ticketCancelSheet = nil
                showMoveBanner(sheet.banner(after: result.moveOutcome ?? sheet.expectedOutcome))
            case let .failed(message):
                cancelError = message
            }
            client.refresh()
            readTicket(force: true)
        }
    }

    /// Start now (TP-1330): Symphony starts the ticket's run at once, ahead of the queue. The button is only clickable
    /// when the payload said it may start; on success the state and the page are read again at once, so the running
    /// line shows. A refusal (the state changed between the read and the click) shows Symphony's reason on the banner.
    func startNow(_ identifier: String) {
        guard startInFlight == nil else { return }
        startInFlight = identifier
        Task {
            let result = await onControl(TicketStart.action(identifier))
            if case let .failed(message) = result {
                showMoveBanner(.failed(itemID: identifier, identifier: identifier, message: message))
            }
            client.refresh()
            readTicket(force: true)
            startInFlight = nil
        }
    }

    /// The banner of the last Move to… or refused Start now, while it shows.
    var moveBanner: InboxBanner? {
        guard let banner = inboxBanner, banner.id == moveBannerID else { return nil }
        return banner
    }

    /// The banner under ticket `identifier`'s page: a Move to…'s, a refused Start now's, or the answer's sent from the
    /// page ("Sending your decision" with Undo, then "Sent your decision" or why Symphony refused it).
    func ticketBanner(_ identifier: String) -> InboxBanner? {
        guard let banner = inboxBanner, banner.identifier == identifier else { return nil }
        return banner
    }

    /// Undo on the page's banner: a Move to…'s takes the move back; an answer's takes it back as the Inbox's does.
    func undoTicketBanner(_ banner: InboxBanner) {
        if banner.id == moveBannerID { undoMove(banner) } else { undo(banner) }
    }

    // MARK: Answering from the page (TP-1450)

    /// The shown ticket's open Questions, with the Inbox's picks.
    func ticketQuestions(_ identifier: String) -> TicketQuestions {
        TicketQuestions(identifier: identifier, in: inbox?.items ?? [])
    }

    /// Picks option `option` in the page's Question `question`: the Inbox's item takes the same pick.
    func pickOnTicketPage(_ option: Int, question: Int, identifier: String) {
        guard let item = ticketQuestions(identifier).item(question) else { return }
        pick(option, decision: 0, itemID: item.id)
    }

    /// Keeps the own words of the page's Question `question` with its Inbox item's picks.
    func writeInOnTicketPage(_ text: String, question: Int, identifier: String) {
        guard let item = ticketQuestions(identifier).item(question) else { return }
        writeIn(text, decision: 0, itemID: item.id)
    }

    /// Send on the page: the Inbox's consequence sheet of Send Decision on the first answered Question, which sends it
    /// through the same `decide` once confirmed. Nothing is sent before that, nor while an answer is on its way.
    func answerFromTicketPage(_ identifier: String) {
        guard !answering(identifier), let item = ticketQuestions(identifier).toSend(inboxPicks) else { return }
        open(.decide, on: item)
    }

    func showMoveBanner(_ banner: InboxBanner) {
        moveBannerID = banner.id
        showBanner(banner)
    }

    /// Undo on a Move to… banner: Symphony takes the move back; the banner says it did, or why it couldn't.
    func undoMove(_ banner: InboxBanner) {
        guard banner.undo else { return }
        dismissBanner()
        Task {
            switch await onControl(.undo(banner.identifier)) {
            case .done, .moved:
                showMoveBanner(.undone(itemID: banner.itemID, identifier: banner.identifier))
            case let .failed(message):
                showMoveBanner(.failed(itemID: banner.itemID, identifier: banner.identifier, message: message))
            }
            client.refresh()
            readTicket(force: true)
        }
    }

    /// ⌘↩ or Send in the box above the timeline: the message goes on the shown ticket, then the page reads what is new
    /// in its feed and the ticket read again, so the message is the timeline's newest entry at once, and VoiceOver says
    /// it was sent.
    func submitMessage() {
        guard let page = ticketPage else { return }
        Task {
            if await ticketMessage.submit(on: page, send: onControl, read: { [ticketFeed] in ticketFeed.read() }) {
                AccessibilityNotification.Announcement(TicketMessageComposer.sentAnnouncement).post()
                readTicket()
            }
        }
    }

    // MARK: The look (TP-1451)

    /// The place changed: leaving a ticket page sends its look, once, when the person had it in front for at least
    /// `TicketLook.minimumVisit`; a read of the page never does, so the marker stays put for the visit.
    func followTicketLook(now: Date = Date()) {
        sendLook(ticketLook.show(shownTicket, at: now))
    }

    /// The window closes or the app quits: the page shown is left. The task ends once Symphony answered.
    @discardableResult
    func leaveTicketPage(now: Date = Date()) -> Task<Void, Never>? {
        sendLook(ticketLook.leave(at: now))
    }

    /// Whether leaving now sends a look, so quitting waits for it.
    var holdsLook: Bool { ticketLook.looks(at: Date()) }

    /// Sends `look` quietly: a look Symphony didn't take only leaves the next visit's marker where it was.
    @discardableResult
    private func sendLook(_ look: ControlAction?) -> Task<Void, Never>? {
        guard let look else { return nil }
        return Task { _ = await onControl(look) }
    }

    func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

// MARK: - D3: the ticket page (TP-1448)

/// What the ticket page's controls do.
struct TicketPageActions {
    /// A move on the Action rail, after the page took the ones it shows itself (Answer, Restart…, Write a Note…) and
    /// its links (Open Pull Request, Open in Linear, Copy Link, Copy Workspace Path), which go to `openURL` and `copy`.
    var move: (TicketActionRail.Request) -> Void = { _ in }
    var openURL: (URL) -> Void = { _ in }
    /// A click on a ticket or pull request chip in the page's text.
    var openMention: (Mention) -> Void = { _ in }
    /// A blocker's or a held ticket's row in the Connected panel.
    var openTicket: (String) -> Void = { _ in }
    /// The epic's row in the Connected panel: its place in Initiatives.
    var openInitiatives: () -> Void = {}
    /// More › Copy Workspace Path: the text on the general pasteboard.
    var copy: (String) -> Void = { text in
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
    /// ⌘↩ or Send in the box above the timeline.
    var sendMessage: () -> Void = {}
    /// A run's More › Read the whole session: the session reader on that run.
    var readSession: (RunGroupModel) -> Void = { _ in }
    /// The decisions line's Review: the Inbox's drawer on the ticket's item, nil while the Inbox lists none (TP-1454).
    var review: (() -> Void)?
}

extension SymphonyWindowModel {
    /// A move the Action rail asks for on `page`: the control call sent, or its sheet opened. Answer, Restart… and
    /// Write a Note… are the page's own and never get here.
    func performMove(_ request: TicketActionRail.Request, on page: TicketPage) {
        switch request {
        case let .send(action):
            if action == TicketStart.action(page.identifier) { startNow(page.identifier) } else { send(action) }
        case .sheet(.stopRun):
            openStopRun(page.identifier, origin: .ticketPage)
        case let .sheet(.moveTo(state)):
            if let sheet = page.moveSheet(to: state) { openMove(sheet) }
        case .sheet(.cancel):
            openCancel(page.cancelSheet)
        case let .open(url):
            onOpenURL(url)
        case let .copy(text):
            copy(text)
        case .sheet(.answer), .sheet(.restart), .sheet(.note):
            break
        }
    }
}

/// The answers to the page's Questions and what answering does (TP-1450): the picks are the Inbox's, so the page and
/// the Inbox agree, and Send opens the Inbox's consequence sheet.
struct TicketPageAnswers {
    var picks = DecisionPicks()
    /// Picks option (first) in Question (second).
    var pick: (Int, Int) -> Void = { _, _ in }
    /// Keeps a Question's own words: (text, Question).
    var writeIn: (String, Int) -> Void = { _, _ in }
    var send: () -> Void = {}
    /// True while the answer is held for the banner's Undo or on its way: Send stays off, so it can't go twice.
    var sending = false
    /// Why Symphony refused the last answer sent, under Send.
    var failure: String?

    /// Why Send stays off whatever is picked: while an answer is on its way.
    var sendOff: String? { sending ? DecisionsLine.sendingReason : nil }
}

/// D3 for the window: the page with its sheets, or a placeholder while it reads. It observes the page's own store
/// (TP-1480), not the window: a change elsewhere in the window draws nothing here.
struct TicketPageContent: View, Equatable {
    let model: SymphonyWindowModel
    /// The ticket the window shows: the page another ticket's store still holds is never drawn under it.
    let identifier: String?
    @ObservedObject var store: TicketPageStore
    @ObservedObject var decisions: TicketDecisionsEditor

    init(model: SymphonyWindowModel) {
        self.model = model
        identifier = model.shownTicket
        store = model.ticketPageStore
        decisions = model.ticketDecisions
    }

    /// The window drawing again gives the same page: only another ticket, the store and the decisions draw it again.
    nonisolated static func == (lhs: TicketPageContent, rhs: TicketPageContent) -> Bool {
        lhs.identifier == rhs.identifier && lhs.model === rhs.model && lhs.store === rhs.store && lhs.decisions === rhs.decisions
    }

    var body: some View {
        content
            // The Inbox's drawer, opened from the decisions line's Review (TP-1454).
            .modifier(InboxDrawerPresenter(model: model))
            // C17: the Send of the page's Question asks first, with the Inbox's own consequence sheet.
            .modifier(InboxSheetPresenter(model: model))
    }

    @ViewBuilder private var content: some View {
        if let page = store.page, page.identifier == identifier {
            let identifier = page.identifier
            let context = store.context
            let model = model
            TicketPageView(
                page: page,
                timelineStore: store.timeline,
                questions: context.questions,
                answers: TicketPageAnswers(
                    picks: context.picks,
                    pick: { model.pickOnTicketPage($0, question: $1, identifier: identifier) },
                    writeIn: { model.writeInOnTicketPage($0, question: $1, identifier: identifier) },
                    send: { model.answerFromTicketPage(identifier) },
                    sending: context.sending,
                    failure: context.failure
                ),
                references: context.references,
                actions: TicketPageActions(
                    move: { request in
                        if let page = model.ticketPage { model.performMove(request, on: page) }
                    },
                    openURL: { model.onOpenURL($0) },
                    openMention: { model.openDirectly($0) },
                    openTicket: { model.openTicket($0) },
                    openInitiatives: { model.show(.initiatives) },
                    copy: { model.copy($0) },
                    sendMessage: { model.submitMessage() },
                    readSession: { model.readSession(identifier, run: $0) },
                    review: context.reviewItemID.map { id in { model.reviewInDrawer(id) } }
                ),
                transcripts: model.stepTranscripts,
                focus: context.focus,
                message: model.ticketMessage,
                decisions: decisions.decisions,
                restart: { model.send(.restart(identifier, reason: TicketPageView.restartReason)) },
                banner: context.banner,
                undo: { model.undoTicketBanner($0) },
                closeBanner: { model.dismissBanner() }
            )
            .environment(\.artifactImages, model.artifactImages)
            .environment(\.openImageViewer, OpenImageViewerAction { model.onOpenImageViewer($0, $1, $2) })
        } else {
            EmptyState(title: "Reading the ticket…", symbol: "doc.text.magnifyingglass", showsSpinner: true)
        }
    }
}

/// The ticket page in a scroll view that scrolls as one, laid out for the width it gets, with the decision sheet over
/// it.
struct TicketPageView: View {
    let page: TicketPage
    /// The page's Timeline as the window built it with the page; nil builds it from the page.
    var timeline: TimelineModel?
    /// The window's Timeline, on its own object: the Timeline section alone draws again when it changes (TP-1480).
    var timelineStore: TicketTimelineStore?
    /// The ticket's open Questions with their options, from the Inbox.
    var questions: [InboxReview.Action] = []
    /// Their answers, and Send.
    var answers = TicketPageAnswers()
    /// The chips in the page's text, from the ticket's Inbox item.
    var references: [String: Reference] = [:]
    let actions: TicketPageActions
    let transcripts: StepTranscripts
    /// The event the page opened at (a Journal row's), selected and scrolled into view once the timeline holds it.
    var focus: TimelineFocus?
    let message: TicketMessageComposer
    var decisions: [TicketDecision] = []
    /// Restart… once confirmed.
    var restart: () -> Void = {}
    /// A Move to…'s banner, with its Undo for 10 s, under the page.
    var banner: InboxBanner?
    var undo: (InboxBanner) -> Void = { _ in }
    var closeBanner: () -> Void = {}
    @State private var width: CGFloat = TicketPageLayout.laptopPageWidth
    @State private var scroll = TicketPageScroll()
    @State private var sheetOpen = false
    @State private var confirmingRestart = false
    /// The brief unfolded: it stays so while the page shows the same ticket.
    @State private var briefOpen = false
    @FocusState private var answerFocused: Bool
    @FocusState private var messageFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let restartReason = "Restarted from the ticket page"
    /// The box above the timeline, which Write a Note… scrolls to.
    static let composerAnchor = "ticket-composer"

    private var desktop: Bool { TicketPageLayout.isDesktop(page: width) }
    private var waiting: Bool { DecisionsLine(openQuestions: page.openQuestions, questions: questions).waiting }
    private var decisionsWidth: Double? {
        TicketPageLayout.arrangement(page: width, decisions: waiting).decisionsWidth
    }

    var body: some View {
        ScrollViewReader { proxy in
            TicketPageScroller(insets: { scroll.update(insets: $0) }) {
                TicketPageBody(
                    page: page, timeline: timeline, timelineStore: timelineStore, questions: questions, width: width, transcripts: transcripts, focus: focus, message: message, decisions: decisions,
                    actions: actions, sheetOpen: sheetOpen, answerFocus: $answerFocused, messageFocus: $messageFocused,
                    move: { handle($0, proxy: proxy) }, answer: { sheetOpen = true },
                    scroll: scroll, decisionsInRow: false, briefOpen: $briefOpen
                )
                .environment(\.mentionReferences, references)
                // A duration so far counts on by itself; the page isn't built again for it (TP-1479).
                .environment(\.liveDurations, true)
            }
            // The page never asks the window for more width than it gives: without this the desktop's columns held the
            // detail at their own width, so narrowing the window squeezed the sidebar instead and the page measured
            // itself still past the breakpoint (TP-1449's QA). Its width is the window's, whatever the page holds.
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .top)
            .coordinateSpace(name: TicketPageBody.viewportSpace)
            // The desktop's decisions column is pinned over the scroll view, outside the page it scrolls: its height and
            // place follow the page's scroll, and nothing they do can change the page's own layout (TP-1449's QA found a
            // column inside the page, sized from the page's measured row, hanging the app).
            .overlay(alignment: .topLeading) {
                if let decisionsWidth {
                    PinnedDecisions(scroll: scroll, width: decisionsWidth) {
                        TicketDecisionsColumn(page: page, questions: questions, answers: answers)
                    }
                    // §4: once the read drops the answered Question the column slides out to the right; under Reduce
                    // Motion it goes at once.
                    .transition(reduceMotion ? .identity : .move(edge: .trailing).combined(with: .opacity))
                }
            }
        }
        // The scroll view and the pinned column run the page column's whole width, which the page's layout is measured
        // on; the page's content keeps the page container's padding inside the scroll view.
        .pageFullBleed()
        // The page glides into its shape without the Question: the main column takes the column's room, the decisions
        // line fades to its quiet form.
        .animation(.motion(.sheet, reduceMotion: reduceMotion), value: waiting)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
            if width != size.width { width = size.width }
            scroll.update(viewport: size.height)
        }
        .onChange(of: desktop) { _, wide in
            // The desktop's decisions are a column on the page: the laptop's sheet has nothing left to cover.
            if wide { sheetOpen = false }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let banner {
                InboxBannerView(banner: banner, undo: { undo(banner) }, close: closeBanner)
                    .padding(.horizontal, DesignTokens.Space.s5)
                    .padding(.bottom, DesignTokens.Space.s3)
            }
        }
        .decisionSheet(isPresented: desktop ? .constant(false) : $sheetOpen, returnFocus: $answerFocused) {
            DecisionSheet(
                questions: questions, picks: answers.picks, subtitle: page.sheetSubtitle,
                pick: answers.pick, writeIn: answers.writeIn, send: answers.send, close: { sheetOpen = false },
                sendOff: answers.sendOff, failure: answers.failure
            )
            .environment(\.mentionReferences, references)
        }
        .onChange(of: answers.sending) { _, sending in
            // §4: once the answer is confirmed the laptop's sheet slides out as the dimmed page clears.
            if sending { sheetOpen = false }
        }
        .onChange(of: waiting) { _, waits in
            // Answered in the Inbox meanwhile: the sheet has nothing left to answer.
            if !waits { sheetOpen = false }
        }
        .confirmationDialog("Restart \(page.identifier)?", isPresented: $confirmingRestart) {
            Button("Restart", role: .destructive, action: restart)
            Button("Keep It", role: .cancel) {}
        } message: {
            Text("Symphony closes \(page.identifier)'s pull request and starts it over from a fresh branch.")
        }
        .onChange(of: page.identifier) { _, _ in
            sheetOpen = false
            briefOpen = false
        }
    }

    /// A move on the rail: the page shows Answer's sheet (the desktop's header has no Answer), asks before Restart… and
    /// takes Write a Note… to the box above the timeline, with the keyboard in it; the rest go to the window.
    private func handle(_ request: TicketActionRail.Request, proxy: ScrollViewProxy) {
        switch request {
        case .sheet(.answer):
            sheetOpen = true
        case .sheet(.restart): confirmingRestart = true
        case .sheet(.note):
            withAnimation { proxy.scrollTo(Self.composerAnchor, anchor: .center) }
            messageFocused = true
        case let .open(url): actions.openURL(url)
        case let .copy(text): actions.copy(text)
        default: actions.move(request)
        }
    }
}

/// The page's scroll view. It says what the window covers at its edges, and keeps its place when the timeline grows
/// above what it shows (TP-1481): a new event at the top of a page scrolled down the timeline leaves the lines the person
/// reads where they were. Its own state is only the scroll position it sets then; the page it scrolls is built by the
/// view around it, so setting the position draws nothing of the page again.
private struct TicketPageScroller<Content: View>: View {
    let insets: (EdgeInsets) -> Void
    let content: Content
    @State private var position = ScrollPosition()
    @State private var growth = TimelineGrowth()

    init(insets: @escaping (EdgeInsets) -> Void, @ViewBuilder content: () -> Content) {
        self.insets = insets
        self.content = content()
    }

    /// What the scroll view reports: its chrome, how tall its content is and where it is scrolled.
    private struct Geometry: Equatable {
        var insets: EdgeInsets
        var height: CGFloat
        var offset: CGFloat
    }

    var body: some View {
        ScrollView(.vertical) {
            content.environment(\.timelineGrowth, growth)
                .pageScrollInset()
        }
        .pageScrollContent()
        .scrollPosition($position)
        .onScrollGeometryChange(for: Geometry.self) { geometry in
            Geometry(insets: geometry.contentInsets, height: geometry.contentSize.height, offset: geometry.contentOffset.y)
        } action: { old, new in
            if old.insets != new.insets { insets(new.insets) }
            guard old.height != new.height else { return }
            let delta = growth.compensation(for: new.height - old.height)
            if delta != 0 { position.scrollTo(y: new.offset + delta) }
        }
    }
}

/// Where the page's scroll view is, for the sticky columns: the window's height and chrome, and, only while the desktop's
/// decisions column is on the page, where the columns' row is as the page scrolls. Only the views that read it draw
/// again, never the timeline beside them. What it holds only places those columns (an offset, the pinned decisions
/// column over the scroll view), never sizes anything inside the page, so a measure can't feed back into itself. A
/// value set again unchanged publishes nothing.
final class TicketPageScroll: ObservableObject {
    /// The scroll view's height.
    @Published private(set) var viewport: Double
    /// What the window covers at the scroll view's edges: a toolbar on top, a banner at the foot.
    @Published private(set) var insets = EdgeInsets()
    /// The columns' row in the scroll view: it moves up as the page scrolls. In a snapshot, with no scroll view, where
    /// it is in the page.
    @Published private(set) var row: CGRect = .zero

    init(viewport: Double = TicketPageLayout.laptopWindowHeight) {
        self.viewport = viewport
    }

    func update(viewport: Double) {
        if self.viewport != viewport { self.viewport = viewport }
    }

    func update(insets: EdgeInsets) {
        if self.insets != insets { self.insets = insets }
    }

    func update(row: CGRect) {
        if self.row != row { self.row = row }
    }
}

/// The page's zones, outside the scroll view so they also render offscreen: the header across the page; under it,
/// in the main column, the decisions line, the Lifecycle section and the Timeline section; the facts rail beside
/// them, 340 pt wide. Below the width where the main column fits beside the rail, the rail goes under it.
///
/// From 1600 pt on, the desktop's (TP-1449): the moves on the identifier's line; no decisions line, the open
/// Questions instead as a 600 pt column on the far right with their Send; the rail at 440 pt; the main column fluid
/// beside them, up to 1040 pt with the columns centred when nothing waits. The rail and the decisions column are
/// sticky within the page's scroll.
struct TicketPageBody: View {
    let page: TicketPage
    /// The page's Timeline as the window built it; nil (a snapshot) builds it from the page in `calendar`'s days.
    var timeline: TimelineModel?
    /// The window's Timeline on its own object, observed by the Timeline section alone (TP-1480).
    var timelineStore: TicketTimelineStore?
    var questions: [InboxReview.Action] = []
    /// Their answers and Send, for a snapshot's decisions column drawn in its row.
    var answers = TicketPageAnswers()
    let width: CGFloat
    let transcripts: StepTranscripts
    /// The event the page opened at, selected on the timeline.
    var focus: TimelineFocus?
    let message: TicketMessageComposer
    var decisions: [TicketDecision] = []
    var actions = TicketPageActions()
    /// Answer stays pressed while the sheet is open.
    var sheetOpen = false
    var answerFocus: FocusState<Bool>.Binding?
    /// The keyboard in the box above the timeline.
    var messageFocus: FocusState<Bool>.Binding?
    /// Snapshots only: the box drawn in one state.
    var composerDrawnAs: DesignTokens.Field.State?
    /// A move on the Action rail.
    var move: (TicketActionRail.Request) -> Void = { _ in }
    /// The decisions line's Answer.
    var answer: () -> Void = {}
    /// Where the page's scroll view is; a snapshot's page hasn't scrolled.
    var scroll = TicketPageScroll()
    /// A snapshot draws the desktop's decisions column in its row, as tall as the window lets it be unscrolled; the
    /// window's page keeps only its room there and pins the column over its scroll view (`PinnedDecisions`).
    var decisionsInRow = true
    var calendar: Calendar = .current
    /// The brief's fold, which the page keeps; a snapshot draws it still.
    var briefOpen: Binding<Bool> = .constant(false)

    /// The page's scroll view, where the columns' row is measured as the page scrolls.
    static let viewportSpace = "ticket-page-viewport"
    /// The columns' row, which a sticky column never leaves.
    static let rowSpace = "ticket-page-row"

    private var gap: CGFloat { TicketPageLayout.gap }
    private var line: DecisionsLine { DecisionsLine(openQuestions: page.openQuestions, questions: questions) }
    private var arrangement: TicketPageLayout.Arrangement {
        TicketPageLayout.arrangement(page: width, decisions: line.waiting, rail: railHasPanels)
    }

    var body: some View {
        let arrangement = arrangement
        VStack(alignment: .leading, spacing: gap) {
            TicketPageHeader(page: page, desktop: arrangement.desktop, move: move)
            if arrangement.railBeside {
                HStack(alignment: .top, spacing: arrangement.columnGap) {
                    mainColumn(desktop: arrangement.desktop).frame(maxWidth: .infinity, alignment: .topLeading)
                    // A rail with no panel draws no column: the main column takes its room (TP-1652).
                    if arrangement.rail {
                        StickyColumn(scroll: scroll) { rail(width: arrangement.railWidth) }
                            .frame(width: arrangement.railWidth)
                    }
                    if let decisionsWidth = arrangement.decisionsWidth {
                        if decisionsInRow {
                            UnscrolledDecisions(scroll: scroll) {
                                TicketDecisionsColumn(page: page, questions: questions, answers: answers)
                            }
                            .frame(width: decisionsWidth)
                        } else {
                            Color.clear.frame(width: decisionsWidth, height: 0)
                        }
                    }
                }
                .coordinateSpace(name: Self.rowSpace)
                .modifier(RowMeasure(scroll: scroll, measures: arrangement.decisionsWidth != nil))
            } else {
                mainColumn(desktop: false)
                if arrangement.rail { rail(width: nil) }
            }
        }
        // At most as wide as the columns need, never wider than the scroll view gives: a scroller beside the page
        // narrows the page instead of pushing it sideways.
        .frame(maxWidth: arrangement.desktop ? arrangement.contentWidth : nil, alignment: .topLeading)
        .padding(.vertical, gap)
        .frame(maxWidth: .infinity, alignment: arrangement.desktop ? .top : .topLeading)
        .environment(\.openMention, OpenMentionAction(handler: actions.openMention))
        // A Conductor message's Question block is the Inbox's, answered through the same picks and Send as the decisions column.
        .environment(\.conductorQuestions, ConductorQuestionContext(
            questions: questions, picks: answers.picks, pick: answers.pick, writeIn: answers.writeIn, send: answers.send,
            decisions: decisions, narrow: !arrangement.desktop
        ))
    }

    private func mainColumn(desktop: Bool) -> some View {
        VStack(alignment: .leading, spacing: gap) {
            // The desktop shows the Questions in their own column: no line, no Answer.
            if !desktop {
                DecisionsLineView(line: line, open: sheetOpen, focus: answerFocus, answer: answer, review: actions.review)
                    .qaSection(QAElementNames.ticketDecisionsLine)
            }
            // The plan first on a groomed ticket, in the brief's place; else the brief, above the Lifecycle. A ticket with
            // neither a brief nor a description has none.
            if let plan = PlanPanelModel.build(page.detailsRead) {
                if !plan.isEmpty { PlanPanel(model: plan, open: briefOpen).qaSection(QAElementNames.ticketPlan) }
            } else if let brief = BriefPanelModel.build(page.detailsRead, runs: page.history?.runs ?? [:], reference: page.reference, calendar: calendar) {
                BriefPanel(model: brief, open: briefOpen).qaSection(QAElementNames.ticketBrief)
            }
            // An epic with no stage of its own draws its tokens alone, and nothing before it used any (TP-1652).
            if let lifecycle = page.lifecycleRead?.lifecycle {
                let model = LifecycleModel.build(
                    lifecycle, path: page.lifecycleRead?.phasePath, situation: page.situation, conductorTokens: page.history?.conductorTokens ?? 0,
                    hasSubTickets: !(page.factsRead?.connected?.subTickets.isEmpty ?? true)
                )
                if model.drawn {
                    LifecycleSection(model: model)
                        .equatable()
                        .qaSection(QAElementNames.ticketLifecycle)
                }
            }
            VStack(alignment: .leading, spacing: DesignTokens.Space.s2) {
                TimelineTitle(marks: page.marksRead)
                    .qaPart("title")
                // Writing to the ticket: one box above the first entry; none on a Done or Cancelled ticket with no plan.
                if page.takesMessages {
                    TimelineComposer(composer: message, focus: messageFocus, drawnAs: composerDrawnAs, send: actions.sendMessage)
                        .qaPart("composer")
                        .id(TicketPageView.composerAnchor)
                }
                Group {
                    if let timelineStore {
                        StoredTimelineSection(
                            store: timelineStore, idle: page.idleLine, transcripts: transcripts, calendar: calendar, focus: focus
                        )
                    } else {
                        TimelineSection(
                            model: timeline ?? page.timelineModel(calendar: calendar),
                            idle: page.idleLine,
                            transcripts: transcripts, calendar: calendar, focus: focus
                        )
                    }
                }
                .id(page.identifier)
                .environment(\.readSession, ReadSessionAction(page.identifier, actions.readSession))
            }
            .qaSection(QAElementNames.ticketTimeline)
        }
    }

    /// Whether the rail has a panel to draw: a pull request, a connection or an answered decision.
    private var railHasPanels: Bool {
        TicketPageLayout.railHasPanels(
            pullRequest: PullRequestPanelModel.build(page.factsRead?.pullRequest),
            connected: ConnectedPanelModel.build(page.factsRead?.connected),
            decided: DecisionsPanelModel.build(decisions, reference: page.reference, calendar: calendar)
        )
    }

    private func rail(width: CGFloat?) -> some View {
        let connected = ConnectedPanelModel.build(page.factsRead?.connected)
        let decided = DecisionsPanelModel.build(decisions, reference: page.reference, calendar: calendar)
        // Pull request, Connected, Decisions (`docs/design/director-window-and-home.md`); there is no Details panel.
        return VStack(alignment: .leading, spacing: gap) {
            // Each card draws again only when its model changed; their actions don't open the gate (TP-1480).
            // Pull request only once the ticket has one of its own: an epic's sub-tickets open theirs (TP-1652).
            if let pullRequest = PullRequestPanelModel.build(page.factsRead?.pullRequest) {
                PullRequestPanel(model: pullRequest, open: actions.openURL)
                    .equatable()
                    .qaSection(QAElementNames.ticketPullRequest)
            }
            // A ticket connected to nothing has no Connected panel.
            if !connected.isEmpty {
                ConnectedPanel(model: connected, openTicket: actions.openTicket, openInitiatives: actions.openInitiatives)
                    .equatable()
                    .qaSection(QAElementNames.ticketConnected)
            }
            // Decisions only once the person has answered something on the ticket.
            if !decided.isEmpty {
                DecisionsPanel(model: decided)
                    .equatable()
                    .qaSection(QAElementNames.ticketDecided)
            }
        }
        .frame(width: width, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Facts")
    }
}

/// A column that stays in view as the page scrolls (§5): shorter than the window, it sticks under the window's top;
/// taller, it scrolls with the page until its foot is in view and stays there. It moves as it draws, from where the
/// scroll view has it (`visualEffect`): scrolling writes no state and lays nothing out again, and its offset never
/// changes its size, nor the row's. Only the window's height and chrome, which no page content changes, come from
/// `scroll`.
private struct StickyColumn<Content: View>: View {
    @ObservedObject var scroll: TicketPageScroll
    @ViewBuilder let content: () -> Content

    var body: some View {
        let visible = scroll.viewport - scroll.insets.top - scroll.insets.bottom
        let insetTop = scroll.insets.top
        let rowSpace = TicketPageBody.rowSpace
        content()
            .visualEffect { effect, proxy in
                // Where the column (and so its row) starts in what the window shows, as the page has scrolled; and
                // how tall its row is. A snapshot has no scroll view: the page, unscrolled.
                let top = proxy.frame(in: .scrollView).minY - insetTop
                let room = proxy.bounds(of: .named(rowSpace))?.height ?? proxy.size.height
                return effect.offset(
                    y: TicketPageLayout.stickyOffset(scroll: 0, viewport: visible, top: top, height: proxy.size.height, room: room)
                )
            }
    }
}

/// Measures the columns' row in the page's scroll view for the decisions column, only while there is one: the pinned
/// column follows it as the page scrolls. A page without a Question measures nothing as it scrolls.
private struct RowMeasure: ViewModifier {
    let scroll: TicketPageScroll
    let measures: Bool

    func body(content: Content) -> some View {
        if measures {
            content.onGeometryChange(for: CGRect.self) { $0.frame(in: .named(TicketPageBody.viewportSpace)) } action: { frame in
                scroll.update(row: frame)
            }
        } else {
            content
        }
    }
}

/// The desktop's decisions column pinned over the page's scroll view: its top with the columns' row until the row
/// scrolls under the window's top, its foot above the window's bottom, so its header and Send are always in view. It
/// sits over the row's room for it, at the row's right edge.
private struct PinnedDecisions<Content: View>: View {
    @ObservedObject var scroll: TicketPageScroll
    let width: Double
    @ViewBuilder let content: () -> Content

    var body: some View {
        let pinned = TicketPageLayout.pinnedDecisions(
            rowTop: scroll.row.minY, viewport: scroll.viewport, insetTop: scroll.insets.top, insetBottom: scroll.insets.bottom
        )
        content()
            .frame(width: width, height: pinned.height)
            .offset(x: scroll.row.maxX - width, y: pinned.top)
            // Until the row is measured there is nowhere to put it.
            .opacity(scroll.row == .zero ? 0 : 1)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Decisions")
    }
}

/// A snapshot's decisions column in its row: from the row's top to the window's bottom margin, the page unscrolled.
private struct UnscrolledDecisions<Content: View>: View {
    @ObservedObject var scroll: TicketPageScroll
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .frame(height: TicketPageLayout.decisionsColumnRoom(viewport: scroll.viewport, top: scroll.row.minY))
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Decisions")
    }
}

/// The desktop's decisions column: the decision sheet's content without its sheet chrome (no close button, no
/// shadow), its header on top and its Send at the foot, the Questions scrolling between them.
struct TicketDecisionsColumn: View {
    let page: TicketPage
    let questions: [InboxReview.Action]
    /// The answers picked so far, what picking one does, and Send.
    var answers = TicketPageAnswers()

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
        Group {
            if questions.isEmpty {
                // Symphony names a Question the Inbox doesn't hold yet: its options come with the Inbox's next read.
                VStack(spacing: DesignTokens.Space.s3) {
                    ProgressView().controlSize(.small)
                    Text(DecisionsLine(openQuestions: page.openQuestions, questions: questions).title)
                        .font(DesignTokens.TypeStyle.rowTitle.font)
                    Text(DecisionsLine.readingReason)
                        .font(DesignTokens.TypeStyle.secondary.font)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(DesignTokens.Surface.window.color)
                .accessibilityElement(children: .combine)
            } else {
                DecisionSheet(
                    questions: questions, picks: answers.picks, subtitle: page.sheetSubtitle, pick: answers.pick,
                    writeIn: answers.writeIn, send: answers.send, close: nil, sendOff: answers.sendOff, failure: answers.failure
                )
            }
        }
        .clipShape(shape)
        .overlay(shape.strokeBorder(DesignTokens.Surface.separator.color))
        .qaSection(QAElementNames.ticketDecisions)
    }
}

/// The header's situation line, its age ("for 8 min") counting on by itself on the window's page while the page model
/// stays as it was built (TP-1479); a snapshot's measures against the page's reference.
private struct LiveSituationLine: View {
    let situation: Situation
    let reference: Date
    @Environment(\.liveDurations) private var live

    var body: some View {
        if live {
            TimelineView(.periodic(from: .now, by: 30)) { context in
                SituationLine(situation, reference: max(context.date, reference))
            }
        } else {
            SituationLine(situation, reference: reference)
        }
    }
}

/// The header across the page (TP-1485, the catalog's Page header): the identifier with its repo and epic chips, its
/// priority and labels after a hairline, the title in the title style, where the ticket stands and why (the Situation
/// line), and the moves on their own row under them. On a desktop (TP-1449) the moves sit on the identifier's line, at
/// its right, with Stop Run… on the rail, so the title has the whole width under them. VoiceOver reads it in that
/// order: identity, title, situation, moves.
struct TicketPageHeader: View {
    let page: TicketPage
    var desktop = false
    var move: (TicketActionRail.Request) -> Void = { _ in }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.s3) {
            VStack(alignment: .leading, spacing: DesignTokens.Space.s2) {
                if desktop, let moves = page.moves {
                    HStack(alignment: .top, spacing: DesignTokens.Space.s8) {
                        identifierLine
                            .frame(minHeight: DesignTokens.Control.medium.height)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        // The decisions column is always open beside the page: no Answer (§5).
                        ActionRail(rail: rail(moves, omitting: [.answer]), perform: move)
                            .layoutPriority(1)
                            .accessibilitySortPriority(Self.order.moves)
                            .qaPart("moves")
                    }
                } else {
                    identifierLine
                }
                Text(page.headerTitle ?? page.identifier)
                    .textStyle(.title)
                    .lineLimit(TicketPageHeaderLayout.titleLines)
                    .truncationMode(.tail)
                    .frame(maxWidth: TicketPageHeaderLayout.titleWidth(desktop: desktop), alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .help(page.headerTitle ?? "")
                    .accessibilityAddTraits(.isHeader)
                    .accessibilitySortPriority(Self.order.title)
                    .qaPart("title")
            }
            Group {
                if let situation = page.situation {
                    LiveSituationLine(situation: situation, reference: page.reference)
                } else {
                    Text(page.phaseSentence)
                        .font(DesignTokens.TypeStyle.body.font)
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilitySortPriority(Self.order.situation)
            .qaPart("situation")
            if let note = page.repositoryPausedNote {
                Label(note, systemImage: "pause.circle")
                    .font(DesignTokens.TypeStyle.body.font)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilitySortPriority(Self.order.situation)
            }
            if !desktop, let moves = page.moves {
                ActionRail(rail: rail(moves), perform: move)
                    .accessibilitySortPriority(Self.order.moves)
                    .qaPart("moves")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .qaName(QAElementNames.ticketHead)
    }

    /// VoiceOver's order across the header, highest first: identity chips, title, situation, moves.
    static let order = (identity: 4.0, title: 3.0, situation: 2.0, moves: 1.0)

    private func rail(_ moves: TicketMoves, omitting: Set<TicketActionRail.Move> = []) -> TicketActionRail {
        TicketActionRail(identifier: page.identifier, moves: moves, links: page.railLinks, omitting: omitting, stopOnRail: desktop)
    }

    /// The identifier, the repo and epic chips, then after a hairline the priority and the labels (the catalog's
    /// `ident-line`): no priority, no hairline; no labels, the priority alone. It wraps before anything is cut.
    private var identifierLine: some View {
        WrappingStack(spacing: DesignTokens.Space.s2) {
            Text(page.identifier)
                .font(DesignTokens.TypeStyle.label.font)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .frame(height: Chip.height)
                .qaPart("identifier")
            if let linear = page.linearReference { linearChip(linear) }
            if let behind = page.linearBehind {
                Chip(behind.text, kind: .status(.idle))
                    .help(behind.help)
                    .accessibilityLabel(behind.spoken)
                    .qaPart("linear-behind")
            }
            if let repo = page.repoKey { Chip(repo, kind: .repo).qaPart("repo") }
            if let epic = page.epicChip {
                Chip(epic.shortName, kind: .epic, maxTextWidth: EpicChip.maxTextWidth, fullText: epic.fullTitle)
                    .qaPart("epic")
            }
            if let priority = page.headerPriority {
                // `.ident-sep`: the shared hairline, 14 pt tall.
                HairlineDivider(.vertical, length: 14)
                    .padding(.horizontal, DesignTokens.Space.s1)
                    .frame(height: Chip.height)
                PriorityMark(priority)
                    .frame(height: Chip.height)
                    .qaPart("priority")
            }
            ForEach(page.headerLabels, id: \.self) { label in
                Chip(label, kind: .label(.idle))
                    .frame(height: Chip.height)
                    .qaPart("label-" + QAElementNames.slug(label))
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilitySortPriority(Self.order.identity)
    }

    /// The ticket's Linear key beside its Symphony identifier (TP-1727): a plain chip that opens the issue in Linear.
    @ViewBuilder
    private func linearChip(_ linear: LinearReference) -> some View {
        let chip = Chip(linear.key)
            .help(linear.help)
            .accessibilityLabel(linear.spoken)
            .qaPart("linear-reference")
        if let url = linear.url {
            // The pointing hand, as every click target sets it (`buttonPointer`), registered on the chip itself: the
            // smallest recorded place under the pointer, so nothing around it in the head sets the chip's pointer.
            Link(destination: url) { chip }
                .buttonStyle(.plain)
                .buttonPointer(enabled: true)
        } else {
            chip
        }
    }
}

/// The decisions line (§2, question 1): "A question waits on you" in the Waiting on you tint with Answer, which opens
/// the decision sheet and stays pressed while it is open; or "Nothing needs you" in the same place and height.
struct DecisionsLineView: View {
    let line: DecisionsLine
    var open = false
    var focus: FocusState<Bool>.Binding?
    let answer: () -> Void
    /// Review: the Inbox's drawer on the ticket's item (TP-1454), nil while the Inbox lists none.
    var review: (() -> Void)?

    /// The line's height either way, so the page never jumps when a Question comes or goes.
    static let height: CGFloat = 56

    private var tint: Color { DesignTokens.Status.you.tint }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
        HStack(spacing: DesignTokens.Space.s3) {
            mark
            VStack(alignment: .leading, spacing: 2) {
                Text(line.title)
                    .font(line.waiting ? DesignTokens.TypeStyle.rowTitle.font : DesignTokens.TypeStyle.body.font)
                    .foregroundStyle(line.waiting ? .primary : .secondary)
                Text(line.detail)
                    .font(DesignTokens.TypeStyle.secondary.font)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: DesignTokens.Measure.reading, alignment: .leading)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(line.accessibilityLabel)
            if line.waiting, let review {
                Button(HomeInbox.reviewTitle, action: review)
                    .directorButton(.secondary, size: .medium)
                    .help("Open the question's review in the Inbox drawer")
            }
            if line.waiting { answerButton }
        }
        .padding(.leading, DesignTokens.Space.s4)
        .padding(.trailing, DesignTokens.Space.s3)
        .frame(minHeight: Self.height)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(line.waiting ? AnyShapeStyle(tint.opacity(0.12)) : AnyShapeStyle(DesignTokens.Surface.content.color), in: shape)
        .overlay(shape.strokeBorder(line.waiting ? tint.opacity(0.25) : DesignTokens.Surface.separator.color))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Decisions")
    }

    @ViewBuilder private var mark: some View {
        if line.waiting {
            Image(systemName: "questionmark")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 32, height: 32)
                .background(tint, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .accessibilityHidden(true)
        } else {
            Image(systemName: "checkmark.circle")
                .font(.system(size: 17))
                .foregroundStyle(.tertiary)
                .frame(width: 32, height: 32)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder private var answerButton: some View {
        let button = Button(DecisionsLine.answerTitle, action: answer)
            .directorButton(.primary, size: .medium, selected: open)
            .disabledReason(line.answerReason)
            .help(line.answerReason ?? "Open the question to answer it")
            .accessibilityHint(line.answerReason ?? "Opens the decision sheet")
        if let focus {
            button.focused(focus)
        } else {
            button
        }
    }
}

/// Lays its views out in lines, left to right, starting a new line when the next one doesn't fit.
struct WrappingStack: Layout {
    var spacing: CGFloat
    /// Between one line and the next; `spacing` when nil.
    var lineSpacing: CGFloat?

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(width: proposal.width, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let places = arrange(width: bounds.width, subviews: subviews).places
        for (subview, place) in zip(subviews, places) {
            subview.place(at: CGPoint(x: bounds.minX + place.x, y: bounds.minY + place.y), proposal: .unspecified)
        }
    }

    private func arrange(width: CGFloat?, subviews: Subviews) -> (places: [CGPoint], size: CGSize) {
        let maxWidth = width ?? .infinity
        var places: [CGPoint] = []
        var x: CGFloat = 0, y: CGFloat = 0, lineHeight: CGFloat = 0, widest: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > maxWidth {
                x = 0
                y += lineHeight + (lineSpacing ?? spacing)
                lineHeight = 0
            }
            places.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
            widest = max(widest, x - spacing)
        }
        return (places, CGSize(width: widest, height: y + lineHeight))
    }
}

// MARK: - TP-1330: Start now

/// A Tickets row's Start Now entry: disabled with Symphony's reason under its title when the start would be refused.
struct StartNowMenuItem: View {
    let identifier: String
    let start: TicketStart
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(TicketStart.title)
            if !start.allowed { Text(start.help(identifier)) }
        }
        .disabled(!start.allowed)
        .help(start.help(identifier))
        .accessibilityLabel(start.accessibilityLabel(identifier))
    }
}

// MARK: - TP-1328: Move to…

/// Move to…'s entries, in a Tickets row's context menu.
struct MoveToMenuItems: View {
    let menu: TicketMoveMenu
    let move: (MoveSheet) -> Void

    var body: some View {
        ForEach(menu.entries) { entry in
            if entry.isCurrent {
                // A checked item, off: the phase the ticket is in.
                Toggle(entry.name, isOn: .constant(true))
                    .disabled(true)
                    .accessibilityLabel(TicketMoveMenu.accessibilityLabel(entry))
            } else {
                Button(entry.name) { menu.sheet(for: entry).map(move) }
                    .accessibilityLabel(TicketMoveMenu.accessibilityLabel(entry))
            }
        }
    }
}

/// The move's sheet: the question, what happens and what stays, the optional note, then Cancel and the move.
struct MoveSheetView: View {
    let sheet: MoveSheet
    let working: Bool
    let error: String?
    let cancel: () -> Void
    let confirm: (_ note: String) -> Void
    @State private var note: String
    @FocusState private var noteFocused: Bool
    @Environment(\.offscreenSnapshot) private var offscreenSnapshot

    init(sheet: MoveSheet, working: Bool, error: String?, note: String = "", cancel: @escaping () -> Void,
         confirm: @escaping (String) -> Void) {
        self.sheet = sheet
        self.working = working
        self.error = error
        self.cancel = cancel
        self.confirm = confirm
        _note = State(initialValue: note)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.s4) {
            Text(sheet.title)
                .font(DesignTokens.TypeStyle.sentence.font)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            Text(sheet.happens)
                .font(DesignTokens.TypeStyle.body.font)
                .fixedSize(horizontal: false, vertical: true)
            Text(sheet.stays)
                .font(DesignTokens.TypeStyle.body.font)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if offscreenSnapshot {
                // `ImageRenderer` can't draw a text field: its text stands in.
                Text(note.isEmpty ? MoveSheet.notePlaceholder : note)
                    .font(DesignTokens.TypeStyle.body.font)
                    .foregroundStyle(note.isEmpty ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.primary))
                    .padding(.horizontal, DesignTokens.Space.s2)
                    .padding(.vertical, DesignTokens.Space.s1)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .topLeading)
                    .background(DesignTokens.Surface.content.color, in: RoundedRectangle(cornerRadius: 5))
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(DesignTokens.Surface.separator.color))
            } else {
                TextField(MoveSheet.notePlaceholder, text: $note, axis: .vertical)
                    .lineLimit(2...5)
                    .textFieldStyle(.roundedBorder)
                    .focused($noteFocused)
                    .accessibilityLabel(MoveSheet.notePrompt)
            }
            if let error {
                Label(error, systemImage: DesignTokens.Status.problem.symbol)
                    .font(DesignTokens.TypeStyle.secondary.font)
                    .foregroundStyle(DesignTokens.Status.problem.tint)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(alignment: .top, spacing: DesignTokens.Space.s2) {
                if working {
                    ProgressView().controlSize(.small).accessibilityLabel("Working")
                }
                Spacer(minLength: 0)
                Button("Cancel", role: .cancel, action: cancel)
                    .keyboardShortcut(.cancelAction)
                    .directorButton(disabledReason: working ? TicketList.waitReason : nil)
                Button(sheet.verb) { confirm(note) }
                    .keyboardShortcut(.defaultAction)
                    .directorButton(.primary, disabledReason: working ? TicketList.waitReason : nil)
            }
        }
        .padding(DesignTokens.Space.s5)
        .frame(width: 460)
        .onAppear { noteFocused = true }
    }
}

/// Presents the window model's Move to… sheet on any view that offers Move to….
struct MoveSheetPresenter: ViewModifier {
    @ObservedObject var model: SymphonyWindowModel

    func body(content: Content) -> some View {
        content.sheet(item: $model.moveSheet) { sheet in
            MoveSheetView(
                sheet: sheet,
                working: model.moveInFlight,
                error: model.moveError,
                cancel: model.cancelMove,
                confirm: { note in model.confirmMove(sheet, note: note) }
            )
            .pointerButtons()
        }
    }
}

// MARK: - TP-1317: the Cancel Ticket sheet

/// The Cancel Ticket sheet: the question, what the cancel does and what Undo gives back, the note ("Why it is
/// cancelled"), then Keep It and Cancel Ticket in the destructive style. A refusal shows under the note and keeps it.
struct CancelTicketSheetView: View {
    let sheet: CancelTicketSheet
    let working: Bool
    let error: String?
    let keep: () -> Void
    let confirm: (_ note: String) -> Void
    @State private var note: String
    @FocusState private var noteFocused: Bool

    init(sheet: CancelTicketSheet, working: Bool, error: String?, note: String = "", keep: @escaping () -> Void,
         confirm: @escaping (String) -> Void) {
        self.sheet = sheet
        self.working = working
        self.error = error
        self.keep = keep
        self.confirm = confirm
        _note = State(initialValue: note)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.s4) {
            Text(sheet.title)
                .font(DesignTokens.TypeStyle.sentence.font)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            Text(sheet.happens)
                .font(DesignTokens.TypeStyle.body.font)
                .foregroundStyle(DesignTokens.Status.problem.tint)
                .fixedSize(horizontal: false, vertical: true)
            Text(sheet.stays)
                .font(DesignTokens.TypeStyle.body.font)
                .foregroundStyle(DesignTokens.TextColor.secondary.color)
                .fixedSize(horizontal: false, vertical: true)
            DirectorTextField(
                nil, text: $note, placeholder: CancelTicketSheet.notePlaceholder,
                disabledReason: working ? TicketList.waitReason : nil, focused: $noteFocused
            )
            .accessibilityLabel(CancelTicketSheet.notePrompt)
            if let error {
                Label(error, systemImage: DesignTokens.Status.problem.symbol)
                    .font(DesignTokens.TypeStyle.secondary.font)
                    .foregroundStyle(DesignTokens.Status.problem.tint)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(alignment: .top, spacing: DesignTokens.Space.s2) {
                if working {
                    ProgressView().controlSize(.small).accessibilityLabel("Working")
                }
                Spacer(minLength: 0)
                Button(CancelTicketSheet.keepTitle, role: .cancel, action: keep)
                    .keyboardShortcut(.cancelAction)
                    .directorButton(disabledReason: working ? TicketList.waitReason : nil)
                Button(CancelTicketSheet.verb, role: .destructive) { confirm(note) }
                    .keyboardShortcut(.defaultAction)
                    .directorButton(.destructiveFilled, disabledReason: working ? TicketList.waitReason : nil)
            }
        }
        .padding(DesignTokens.Space.s5)
        .frame(width: 460)
        .onAppear { noteFocused = true }
    }
}

/// Presents the window model's Cancel Ticket sheet on any view that offers Cancel Ticket….
struct CancelTicketSheetPresenter: ViewModifier {
    @ObservedObject var model: SymphonyWindowModel

    func body(content: Content) -> some View {
        content.sheet(item: $model.ticketCancelSheet) { sheet in
            CancelTicketSheetView(
                sheet: sheet,
                working: model.cancelInFlight,
                error: model.cancelError,
                keep: model.keepTicket,
                confirm: { note in model.confirmCancel(sheet, note: note) }
            )
            .pointerButtons()
        }
    }
}

// MARK: - D12c: the Stop Run sheet

/// C17: the Stop Run sheet. The title is the question; then what happens, what stays the same, Also move to Backlog
/// with its note, and Cancel with Stop Run in the destructive style.
struct StopRunSheetView: View {
    /// Why the verb is off: the call is on its way, or nothing runs and the ticket isn't moving to Backlog either.
    private var sendReason: String? {
        if working { return TicketList.waitReason }
        return sheet.canSend(alsoBacklog: alsoBacklog) ? nil : StopRunSheet.nothingToSendReason
    }

    let sheet: StopRunSheet
    let working: Bool
    let error: String?
    let cancel: () -> Void
    let confirm: (_ alsoBacklog: Bool, _ note: String) -> Void
    @State private var alsoBacklog: Bool
    @State private var note: String

    init(sheet: StopRunSheet, working: Bool, error: String?, note: String = "", cancel: @escaping () -> Void,
         confirm: @escaping (Bool, String) -> Void) {
        self.sheet = sheet
        self.working = working
        self.error = error
        self.cancel = cancel
        self.confirm = confirm
        _alsoBacklog = State(initialValue: sheet.alsoBacklogByDefault)
        _note = State(initialValue: note)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.s4) {
            Text(sheet.title)
                .font(DesignTokens.TypeStyle.sentence.font)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            Text(sheet.happens(alsoBacklog: alsoBacklog))
                .font(DesignTokens.TypeStyle.body.font)
                .foregroundStyle(sheet.isRunning ? AnyShapeStyle(DesignTokens.Status.problem.tint) : AnyShapeStyle(.primary))
                .fixedSize(horizontal: false, vertical: true)
            Text(sheet.stays(alsoBacklog: alsoBacklog))
                .font(DesignTokens.TypeStyle.body.font)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: DesignTokens.Space.s2) {
                Toggle(StopRunSheet.alsoBacklogTitle, isOn: $alsoBacklog)
                    .toggleStyle(.checkbox)
                if alsoBacklog {
                    TextField(StopRunSheet.notePlaceholder, text: $note, axis: .vertical)
                        .lineLimit(2...5)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel(StopRunSheet.notePrompt)
                }
            }
            if let error {
                Label(error, systemImage: DesignTokens.Status.problem.symbol)
                    .font(DesignTokens.TypeStyle.secondary.font)
                    .foregroundStyle(DesignTokens.Status.problem.tint)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(alignment: .top, spacing: DesignTokens.Space.s2) {
                if working {
                    ProgressView().controlSize(.small).accessibilityLabel("Working")
                }
                Spacer(minLength: 0)
                Button("Cancel", role: .cancel, action: cancel)
                    .keyboardShortcut(.cancelAction)
                    .directorButton(disabledReason: working ? TicketList.waitReason : nil)
                Button(sheet.verb, role: sheet.isRunning ? .destructive : nil) { confirm(alsoBacklog, note) }
                    .keyboardShortcut(.defaultAction)
                    .directorButton(sheet.isRunning ? .destructiveFilled : .primary, disabledReason: sendReason)
            }
        }
        .padding(DesignTokens.Space.s5)
        .frame(width: 460)
    }
}

/// Presents the window model's Stop Run sheet on any view that offers Stop Run….
struct StopRunSheetPresenter: ViewModifier {
    @ObservedObject var model: SymphonyWindowModel

    func body(content: Content) -> some View {
        content.sheet(item: $model.stopSheet) { sheet in
            StopRunSheetView(
                sheet: sheet,
                working: model.stopInFlight,
                error: model.stopError,
                cancel: model.cancelStop,
                confirm: { alsoBacklog, note in model.confirmStop(sheet, alsoBacklog: alsoBacklog, note: note) }
            )
            .pointerButtons()
        }
    }
}

/// The Timeline section of the window's page, observing the Timeline's own object: an event that changes only the
/// timeline draws only this (TP-1480).
private struct StoredTimelineSection: View {
    @ObservedObject var store: TicketTimelineStore
    let idle: TimelineIdleLine?
    let transcripts: StepTranscripts
    let calendar: Calendar
    let focus: TimelineFocus?

    var body: some View {
        TimelineSection(
            model: store.model ?? TimelineModel(days: []), idle: idle, transcripts: transcripts, calendar: calendar, focus: focus
        )
    }
}
