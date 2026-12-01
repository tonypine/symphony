import Foundation

/// An operator control the app sends to Symphony's `POST /api/v1/control/*`.
public enum ControlAction: Equatable {
    case pause
    /// Pause Dispatch from the window's sheet, with the reason typed there; the menu's reason when none was.
    case pauseWithReason(String)
    /// An update's pause: a `build` reason waiting on the version the update installs.
    case pauseForUpdate(version: String)
    case resume
    /// Lifts only the update's `build` pause for `version`, the one `pauseForUpdate` set: any other reason (a pause
    /// someone set while the update waited) stays, and dispatch stays paused while one remains.
    case resumeUpdate(version: String)
    /// Tells Symphony the update to `version` is downloaded and verified (TP-1590): dispatch goes on, and Symphony
    /// pauses on the update's `build` reason itself at the first moment no agent run is active, which is the app's
    /// moment to swap. A newer version replaces the one ready; `resumeUpdate` of its version calls it off.
    case updateReady(version: String)
    /// Asks whether Symphony may be stopped now, once dispatch is paused and no agent run is active (TP-1590): it is
    /// handed over (`done`) when no Conductor run is mid-run, and from then on none starts until it is up again; while
    /// one runs it answers `ControlAPI.conductorRunning`, and the drain asks again at its next poll.
    case handover
    /// Try Now: the Director says a usage limit is back, so Symphony checks the hold waiting on `condition`
    /// (`usage_limit:anthropic:all`) at once, with one held run as the canary, instead of at its recorded reset.
    case tryNow(condition: String)
    /// Lift Hold (TP-1604): the Director lifts a reserve hold on `condition` (`usage_limit:anthropic:all`). It is Resume
    /// with the condition, as Try Now is: on a reserve hold nothing is tried, the hold clears at once and its runs start.
    case liftHold(condition: String)
    /// Stops the agent running on the ticket.
    case stop(String)
    /// The Director's moves from the Inbox (DD4): each names the ticket; Symphony checks its state.
    case approvePlan(String)
    case rework(String, reason: String)
    /// The full reset (design doc D7): close the pull request, branch fresh from main, supersede the
    /// workpad, back to In Progress. A person's move; agents cannot ask for it.
    case restart(String, reason: String)
    /// Answers a plan's questions: each pick goes under the request it names.
    case decisions(String, picks: [DecisionPick])
    /// Asks for changes to a plan under review: the reason goes on it as a comment, and Symphony revises the plan
    /// in place, keeping its sub-tickets. `rework` is the rejection that cancels them.
    case changes(String, reason: String)
    case backlog(String, note: String?)
    /// Drops an open ticket for good (TP-1440's Cancel Ticket…): Symphony moves it to the team's canceled state, ends
    /// its run and closes its pull request; the note goes on its timeline.
    case cancel(String, note: String?)
    /// The free move (TP-1327): puts the ticket in phase `to`, any phase the state payload lists, keeping its
    /// workspace, branch and pull request; the note goes on its timeline with the move.
    case move(String, to: String, note: String?)
    /// Start now (TP-1330): Symphony starts the ticket's run at once, ahead of the dispatch queue and outside its
    /// order; it refuses, naming why, while Symphony or the repository is paused, a Question is open or a run works on it.
    /// With `slot` (from 1, TP-1610) it takes that slot: the ticket that held it stops and goes back to the queue's top.
    case start(String, note: String?, slot: Int? = nil)
    /// Moves the ticket to another place in the queue (`POST /api/v1/control/queue/move`, TP-1610): Home's drag and
    /// drop. Symphony refuses, naming why, a place its dependencies forbid.
    case queueMove(String, place: QueuePlace)
    /// Sets how many slots the factory runs, from 1 to 6 (`POST /api/v1/control/slots`, TP-1609): Home's slot count
    /// control. A free slot goes to the queue at once; a lowered count stops no ticket.
    case slots(Int)
    /// Answers a decision request: the picks, the request they answer, and the state the decision directs (`rework`,
    /// `done`) when it directs one.
    case decide(String, request: AnsweredRequest, picks: [DecisionPick], move: String?)
    /// Clears an access hold on the ticket; it continues where it is (state-machine §Holds).
    case unblock(String)
    /// Takes back the last move on the ticket, within 10 s of it.
    case undo(String)
    /// Writes the Director's message on the ticket of repo `repoKey` (`POST /api/v1/control/message`): it shows in the
    /// ticket's timeline. On a groomed ticket the ticket's Conductor answers it; on any other the next agent run reads it
    /// in the ticket's summary.
    case message(repoKey: String, identifier: String, text: String)
    /// Links (`add`) or unlinks the ticket `blocker` as a blocker of the ticket (TP-1354): Symphony writes the link to
    /// Linear, and the ticket waits for its blocker at once.
    case blocker(String, blocker: String, add: Bool)
    /// Sets the ticket's Linear priority to `priority` (TP-1355): Symphony writes it to Linear, and the dispatch reads it
    /// at once.
    case priority(String, priority: TicketPriority)
    /// Adds (`on`) or removes the label `label` on the ticket (TP-1356), one of the labels a person adds for Symphony
    /// to read; `title` is its toggle's name ("Skip QA"). Symphony writes it to Linear and reads it at once.
    case label(String, label: String, title: String, on: Bool)
    /// Records the Director's ruling `text` on the ticket (TP-1357), a decision no Question asked for: Symphony writes
    /// it into the ticket's Decisions, and every later run follows it.
    case decision(String, text: String)
    /// Pauses dispatch for the repository `key` alone, with the Director's reason when they typed one; its tickets
    /// stay where they are.
    case pauseRepository(key: String, reason: String)
    /// Resumes dispatch for the repository `key`.
    case resumeRepository(key: String)
    /// Pauses the provider `id` (`anthropic`), with no reason (TP-1532): no new run starts on it, and a working run
    /// goes on. `name` is its name for a person, for the failure line.
    case pauseProvider(String, name: String)
    /// Resumes the provider `id`: the runs waiting on it go on at once.
    case resumeProvider(String, name: String)
    /// Sets where new runs on the provider `id` stop, `percent` of any of its usage windows or none (nil), in the
    /// server's own symphony.yml (`POST /api/v1/control/providers/:provider/reserve`, TP-1719): "Stop new runs at" when
    /// the app names no symphony.yml of its own. `name` is its name for a person, for the failure line.
    case providerReserve(String, name: String, percent: Int?)
    /// Marks that the Director looked at the ticket now (TP-1451), in the repository `repoKey` when known: its next
    /// page shows what came after as new. A view mark, not a move: Symphony records no history for it.
    case looked(String, repoKey: String?)
    /// Saves a view of Tickets (TP-1457): a new one, or the one the draft's id names replaced. Every client lists it.
    case saveView(TicketViewDraft)
    /// Deletes the saved view `id`, named `name`, for every client.
    case deleteView(id: String, name: String)
    /// Tells Symphony about a Linear request the app sent itself, so its audit log holds it.
    case linearRequest(LinearRequestReport)

    /// The request a decision answers: its Question, by the id the Inbox row carries (TP-1240), or, from a Symphony
    /// whose row names none, the request comment its answer replies under. Symphony accepts either.
    public enum AnsweredRequest: Equatable {
        case question(String)
        case comment(String)

        /// The id named by the row: the Question's when it has one, else the request comment's; nil with neither.
        public init?(questionID: String?, commentID: String?) {
            if let questionID {
                self = .question(questionID)
            } else if let commentID {
                self = .comment(commentID)
            } else {
                return nil
            }
        }

        /// The field of the decide request that names it.
        var body: (key: String, value: String) {
            switch self {
            case let .question(id): ("question_id", id)
            case let .comment(id): ("request_comment_id", id)
            }
        }
    }

    /// A decision's question and the option the Director picked, or their own words, as `decisions` posts them; a
    /// plan's pick also names the request comment it answers, so the answer goes under it.
    public struct DecisionPick: Equatable {
        public var question: String
        public var answer: String
        public var requestCommentID: String?

        public init(question: String, answer: String, requestCommentID: String? = nil) {
            self.question = question
            self.answer = answer
            self.requestCommentID = requestCommentID
        }

        var body: [String: String] {
            var body = ["question": question, "answer": answer]
            if let requestCommentID { body["request_comment_id"] = requestCommentID }
            return body
        }
    }

    /// Reason Symphony records for a pause from the menu; the dashboard and the menu show it.
    public static let pauseReason = "paused from menu bar"


    var path: String {
        switch self {
        case .pause, .pauseWithReason, .pauseForUpdate:
            return "api/v1/control/pause"
        case .resume, .resumeUpdate, .tryNow, .liftHold:
            return "api/v1/control/resume"
        case .updateReady:
            return "api/v1/control/update_ready"
        case .handover:
            return "api/v1/control/handover"
        case .stop:
            return "api/v1/control/stop"
        case .approvePlan:
            return "api/v1/control/approve_plan"
        case .rework:
            return "api/v1/control/rework"
        case .restart:
            return "api/v1/control/restart"
        case .decisions:
            return "api/v1/control/decisions"
        case .changes:
            return "api/v1/control/changes"
        case .backlog:
            return "api/v1/control/backlog"
        case .cancel:
            return "api/v1/control/cancel"
        case .move:
            return "api/v1/control/move"
        case .start:
            return "api/v1/control/start"
        case .queueMove:
            return "api/v1/control/queue/move"
        case .slots:
            return "api/v1/control/slots"
        case .decide:
            return "api/v1/control/decide"
        case .unblock:
            return "api/v1/control/unblock"
        case .undo:
            return "api/v1/control/undo"
        case .message:
            return "api/v1/control/message"
        case .blocker:
            return "api/v1/control/blocker"
        case .priority:
            return "api/v1/control/priority"
        case .label:
            return "api/v1/control/label"
        case .decision:
            return "api/v1/control/decision"
        case let .pauseRepository(key, _):
            return "api/v1/control/repos/\(key)/pause"
        case let .resumeRepository(key):
            return "api/v1/control/repos/\(key)/resume"
        case let .pauseProvider(id, _):
            return "api/v1/control/providers/\(id)/pause"
        case let .resumeProvider(id, _):
            return "api/v1/control/providers/\(id)/resume"
        case let .providerReserve(id, _, _):
            return "api/v1/control/providers/\(id)/reserve"
        case .looked:
            return "api/v1/control/looked"
        case .saveView:
            return "api/v1/control/view"
        case let .deleteView(id, _):
            return "api/v1/control/view/\(id)"
        case .linearRequest:
            return "api/v1/control/audit/linear"
        }
    }

    /// The route a Symphony older than this app serves the action on, with the same body and the same answer, nil when
    /// the action has none: a message was a note (`POST /api/v1/control/note`).
    var olderPath: String? {
        if case .message = self { return "api/v1/control/note" }
        return nil
    }

    /// The HTTP method: DELETE for a view's deletion, POST for the rest.
    var method: String {
        if case .deleteView = self { return "DELETE" }
        return "POST"
    }

    /// The ticket a Director's move names, nil for the other controls.
    public var moveIdentifier: String? {
        switch self {
        case let .approvePlan(identifier), let .rework(identifier, _),
             let .restart(identifier, _),
             let .decisions(identifier, _), let .changes(identifier, _), let .backlog(identifier, _),
             let .cancel(identifier, _),
             let .move(identifier, _, _),
             let .decide(identifier, _, _, _), let .unblock(identifier), let .undo(identifier):
            return identifier
        case .pause, .pauseWithReason, .pauseForUpdate, .resume, .resumeUpdate, .updateReady, .handover, .tryNow, .liftHold, .stop, .start,
             .queueMove, .slots,
             .message, .blocker,
             .priority, .label, .decision, .pauseRepository, .resumeRepository, .pauseProvider, .resumeProvider, .providerReserve, .looked,
             .saveView, .deleteView, .linearRequest:
            return nil
        }
    }

    var body: [String: Any] {
        switch self {
        case .pause:
            return ["reason": Self.pauseReason]
        case let .pauseWithReason(reason):
            return ["reason": reason.isEmpty ? Self.pauseReason : reason]
        case let .pauseForUpdate(version):
            // The reason's kind and its field; `reason` is the line a Symphony that reads no kind makes it from.
            return ["kind": "build", "version": version, "reason": "updating to v\(version)"]
        case .resume, .resumeRepository, .pauseProvider, .resumeProvider, .deleteView, .handover:
            return [:]
        case let .resumeUpdate(version):
            return ["kind": "build", "version": version]
        case let .updateReady(version):
            return ["version": version]
        case let .slots(count):
            return ["count": count]
        case let .providerReserve(_, _, percent):
            // No reserve is an explicit null: a missing `percent` is refused.
            return ["percent": percent.map { $0 as Any } ?? NSNull()]
        case let .saveView(draft):
            return draft.body
        case let .tryNow(condition), let .liftHold(condition):
            return ["condition": condition]
        case let .pauseRepository(_, reason):
            // Without one, Symphony gives the pause its own line.
            let reason = reason.trimmingWhitespace()
            return reason.isEmpty ? [:] : ["reason": reason]
        case let .stop(identifier), let .approvePlan(identifier), let .unblock(identifier), let .undo(identifier):
            return ["issue_identifier": identifier]
        case let .rework(identifier, reason):
            return ["issue_identifier": identifier, "reason": reason]
        case let .restart(identifier, reason), let .changes(identifier, reason):
            return ["issue_identifier": identifier, "reason": reason]
        case let .decisions(identifier, picks):
            return ["issue_identifier": identifier, "picks": picks.map(\.body)]
        case let .backlog(identifier, note), let .cancel(identifier, note):
            return note.map { ["issue_identifier": identifier, "note": $0] } ?? ["issue_identifier": identifier]
        case let .start(identifier, note, slot):
            var body: [String: Any] = ["issue_identifier": identifier]
            if let note { body["note"] = note }
            if let slot { body["slot"] = slot }
            return body
        case let .queueMove(identifier, place):
            return ["issue_identifier": identifier, place.body.key: place.body.value]
        case let .move(identifier, to, note):
            var body = ["issue_identifier": identifier, "to": to]
            if let note { body["note"] = note }
            return body
        case let .decide(identifier, request, picks, move):
            var body: [String: Any] = [
                request.body.key: request.body.value,
                "picks": picks.map { ["question": $0.question, "answer": $0.answer] },
            ]
            // No ticket for a Question on Symphony or a repository: its id alone names it.
            if !identifier.isEmpty { body["issue_identifier"] = identifier }
            if let move { body["move"] = move }
            return body
        case let .message(repoKey, identifier, text):
            return ["repo_key": repoKey, "issue_identifier": identifier, "text": text]
        case let .blocker(identifier, blocker, add):
            return ["issue_identifier": identifier, "blocker": blocker, "action": add ? "add" : "remove"]
        case let .priority(identifier, priority):
            return ["issue_identifier": identifier, "priority": priority.rawValue]
        case let .label(identifier, label, _, on):
            return ["issue_identifier": identifier, "label": label, "action": on ? "add" : "remove"]
        case let .decision(identifier, text):
            return ["issue_identifier": identifier, "text": text]
        case let .looked(identifier, repoKey):
            return repoKey.map { ["issue_identifier": identifier, "repo_key": $0] } ?? ["issue_identifier": identifier]
        case let .linearRequest(report):
            return report.body
        }
    }

    /// Start of error messages, for example "Couldn't pause Symphony" or "Couldn't stop TP-123".
    var failurePrefix: String {
        switch self {
        case .pause, .pauseWithReason, .pauseForUpdate:
            return "Couldn't pause Symphony"
        case .resume, .resumeUpdate:
            return "Couldn't resume Symphony"
        case let .updateReady(version):
            return "Couldn't tell Symphony v\(version) is ready"
        case .handover:
            return "Symphony can't stop yet"
        case .tryNow:
            return "Couldn't check the usage limit"
        case .liftHold:
            return "Couldn't lift the hold"
        case let .stop(identifier):
            return "Couldn't stop \(identifier)"
        case let .approvePlan(identifier):
            return "Couldn't approve the plan of \(identifier)"
        case let .rework(identifier, _):
            return "Couldn't send \(identifier) to Rework"
        case let .restart(identifier, _):
            return "Couldn't restart \(identifier)"
        case let .decisions(identifier, _):
            return "Couldn't send the decisions on \(identifier)"
        case let .changes(identifier, _):
            return "Couldn't ask for changes to the plan of \(identifier)"
        case let .backlog(identifier, _):
            return "Couldn't move \(identifier) to Backlog"
        case let .cancel(identifier, _):
            return "Couldn't cancel \(identifier)"
        case let .move(identifier, to, _):
            return "Couldn't move \(identifier) to \(to)"
        case let .start(identifier, _, slot):
            return slot.map { "Couldn't start \(identifier) in slot \($0)" } ?? "Couldn't start \(identifier) now"
        case let .queueMove(identifier, _):
            return "Couldn't move \(identifier) in the queue"
        case let .slots(count):
            return "Couldn't set the slots to \(count)"
        case let .decide(identifier, _, _, _):
            return identifier.isEmpty ? "Couldn't send the decision" : "Couldn't send the decision on \(identifier)"
        case let .unblock(identifier):
            return "Couldn't unblock \(identifier)"
        case let .undo(identifier):
            return "Couldn't undo the move on \(identifier)"
        case let .message(_, identifier, _):
            return "Couldn't send the message to \(identifier)"
        case let .blocker(identifier, blocker, add):
            return add ? "Couldn't add \(blocker) as a blocker of \(identifier)" : "Couldn't remove \(blocker) as a blocker of \(identifier)"
        case let .priority(identifier, priority):
            return "Couldn't set \(identifier) to \(priority.title)"
        case let .label(identifier, _, title, on):
            return "Couldn't turn \(on ? "on" : "off") \(title) on \(identifier)"
        case let .decision(identifier, _):
            return "Couldn't record the decision on \(identifier)"
        case let .pauseRepository(key, _):
            return "Couldn't pause \(key)"
        case let .resumeRepository(key):
            return "Couldn't resume \(key)"
        case let .pauseProvider(_, name):
            return "Couldn't pause \(name)"
        case let .resumeProvider(_, name):
            return "Couldn't resume \(name)"
        case let .providerReserve(_, name, percent):
            return percent.map { "Couldn't stop new runs on \(name) at \($0) %" } ?? "Couldn't remove \(name)'s reserve"
        case let .looked(identifier, _):
            return "Couldn't mark \(identifier) as looked at"
        case let .saveView(draft):
            return draft.id == nil ? "Couldn't save the view “\(draft.name)”" : "Couldn't change the view “\(draft.name)”"
        case let .deleteView(_, name):
            return "Couldn't delete the view “\(name)”"
        case .linearRequest:
            return "Couldn't report a Linear request to the audit log"
        }
    }
}

/// Where a queue move puts the ticket: the queue's top or end, or just after or before another ticket of its scope.
public enum QueuePlace: Equatable {
    case top
    case end
    case after(String)
    case before(String)

    /// The request's field and its value: `position` (`top`, `end`), `after` or `before`.
    var body: (key: String, value: String) {
        switch self {
        case .top: ("position", "top")
        case .end: ("position", "end")
        case let .after(identifier): ("after", identifier)
        case let .before(identifier): ("before", identifier)
        }
    }
}

/// What Symphony answered to a Director's move: whether the ticket moved, and the state it is in now.
public struct MoveOutcome: Equatable {
    public var moved: Bool
    public var toState: String?

    public init(moved: Bool, toState: String?) {
        self.moved = moved
        self.toState = toState
    }
}

/// The outcome of sending a control action.
public enum ControlResult: Equatable {
    case done
    /// A Director's move was made; Symphony's answer says whether the ticket moved, and where.
    case moved(MoveOutcome)
    /// The message says what went wrong, for the menu.
    case failed(String)

    public var moveOutcome: MoveOutcome? {
        if case let .moved(outcome) = self { return outcome }
        return nil
    }
}

/// Sends control actions to Symphony's control plane.
public enum ControlAPI {
    public static let timeout: TimeInterval = 10

    /// Sends a request and returns the response; `URLSession.shared` in the app, a stub in tests.
    public typealias Transport = (URLRequest) async throws -> (Data, URLResponse)

    /// Sends `action` to the control URL in `stateRoot`, with the bearer token from the same directory.
    /// `fallback` is the control URL used while Symphony hasn't written one, and `token`, when given, is sent instead
    /// of the state directory's (the live Symphony's or the API fixtures' in QA mode). A 404 for an action an older
    /// Symphony serves on another route (`ControlAction.olderPath`) is sent once more there, and that answer is the
    /// result: during an update the app can be newer than the Symphony it talks to.
    public static func send(
        _ action: ControlAction,
        stateRoot: URL,
        fallback: URL? = SymphonyState.defaultBaseURL,
        token: String? = nil,
        transport: Transport = { try await URLSession.shared.data(for: $0) }
    ) async -> ControlResult {
        guard let base = StateRoot.controlURL(in: stateRoot, fallback: fallback) else {
            return missingControlURL(action, file: stateRoot.appendingPathComponent(StateRoot.controlURLFileName))
        }
        guard let token = token ?? StateRoot.controlToken(in: stateRoot) else {
            return missingToken(action, tokenFile: StateRoot.controlTokenFile(in: stateRoot))
        }
        guard var (data, response) = try? await transport(request(action, base: base, token: token)) else {
            return unreachable(action, base: base)
        }
        if (response as? HTTPURLResponse)?.statusCode == 404, let olderPath = action.olderPath {
            guard let older = try? await transport(request(action, base: base, token: token, path: olderPath)) else {
                return unreachable(action, base: base)
            }
            (data, response) = older
        }
        return result(action, statusCode: (response as? HTTPURLResponse)?.statusCode ?? 0, data: data)
    }

    /// The request for `action`, authenticated with the bearer token from the state directory; on `path` when given,
    /// else on the action's own.
    public static func request(_ action: ControlAction, base: URL, token: String, path: String? = nil) -> URLRequest {
        var request = URLRequest(
            url: base.appendingPathComponent(path ?? action.path),
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: timeout
        )
        request.httpMethod = action.method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        // Encoding strings, and arrays of string dictionaries, can't fail.
        request.httpBody = try? JSONSerialization.data(withJSONObject: action.body, options: [.sortedKeys])
        return request
    }

    /// Message for when the state directory holds no control token.
    public static func missingToken(_ action: ControlAction, tokenFile: URL) -> ControlResult {
        let path = (tokenFile.path as NSString).abbreviatingWithTildeInPath
        return .failed("\(action.failurePrefix): no control token in \(path)")
    }

    /// Message for when the state directory holds no control URL and there is no default to try.
    public static func missingControlURL(_ action: ControlAction, file: URL) -> ControlResult {
        let path = (file.path as NSString).abbreviatingWithTildeInPath
        return .failed("\(action.failurePrefix): no control URL in \(path)")
    }

    /// Message for when nothing answered on the control URL.
    public static func unreachable(_ action: ControlAction, base: URL) -> ControlResult {
        .failed("\(action.failurePrefix): nothing answered at \(base.absoluteString)")
    }

    /// What `ControlAction.handover` answers while a Conductor run is mid-run: the drain waits and asks again.
    public static let conductorRunning = "Symphony can't stop yet: a Conductor run is still running"

    /// Turns a control response into a result.
    public static func result(_ action: ControlAction, statusCode: Int, data: Data) -> ControlResult {
        let prefix = action.failurePrefix
        if action == .handover, statusCode == 409 { return .failed(conductorRunning) }
        if case .providerReserve = action, statusCode == 404, errorMessage(data) == nil {
            return .failed("\(prefix): this Symphony is older than the app and can't take a reserve from it. Name its symphony.yml in Settings to change the reserve there.")
        }
        switch statusCode {
        case 200:
            // Symphony answers 200 with `stopped: false` when no agent runs on the ticket.
            if case let .stop(identifier) = action, !stopped(data) {
                return .failed("\(prefix): no agent runs on \(identifier) anymore")
            }
            return moveOutcome(action, data).map(ControlResult.moved) ?? .done
        case 401:
            return .failed("\(prefix): it rejected the control token (HTTP 401)")
        case 503:
            return .failed("\(prefix): its orchestrator is unavailable (HTTP 503)")
        default:
            if let message = errorMessage(data) { return .failed(refusal(prefix, message, statusCode: statusCode)) }
            return .failed("\(prefix): HTTP \(statusCode)")
        }
    }

    /// The menu's line for a move Symphony refused with its own reason: what failed, the reason, the status.
    private static func refusal(_ prefix: String, _ reason: String, statusCode: Int) -> String {
        "\(prefix): \(reason) (HTTP \(statusCode))"
    }

    /// Symphony's own reason in the refusal (HTTP 409) `result(_:statusCode:data:)` made for `action` (TP-1645): Home
    /// says a refused drop or Start in the engine's words alone. Any other failure (no token, nothing answered, a token
    /// rejected, a bare status) is kept as it is.
    public static func reason(_ message: String, for action: ControlAction) -> String {
        let head = "\(action.failurePrefix): ", tail = " (HTTP 409)"
        guard message.count > head.count + tail.count, message.hasPrefix(head), message.hasSuffix(tail) else { return message }
        return String(message.dropFirst(head.count).dropLast(tail.count))
    }

    /// Symphony's answer to a Director's move (not Undo), nil when it doesn't read.
    private static func moveOutcome(_ action: ControlAction, _ data: Data) -> MoveOutcome? {
        struct Payload: Decodable {
            let moved: Bool?
            let to_state: String?
        }
        if case .undo = action { return nil }
        guard action.moveIdentifier != nil, let payload = try? JSONDecoder().decode(Payload.self, from: data), let moved = payload.moved
        else { return nil }
        return MoveOutcome(moved: moved, toState: payload.to_state)
    }

    private static func stopped(_ data: Data) -> Bool {
        struct Payload: Decodable {
            let stopped: Bool?
        }
        return (try? JSONDecoder().decode(Payload.self, from: data))?.stopped ?? false
    }

    private static func errorMessage(_ data: Data) -> String? {
        struct Payload: Decodable {
            struct Failure: Decodable {
                let message: String?
            }

            let error: Failure?
        }
        guard let message = (try? JSONDecoder().decode(Payload.self, from: data))?.error?.message?.trimmingWhitespace(),
            !message.isEmpty
        else { return nil }
        return message
    }
}
