import Combine
import Foundation

// A person's live session on a VM, from the app's Shell and Watch windows (`SymphonyElixir.Infrastructure.VmSession`):
// Symphony opens it on the VM's agent, the window follows what it puts out as one long read
// (`GET api/v1/control/infrastructure/sessions/<id>/output`, a JSON object a line) and sends what the person types or
// does in short requests. Closing the window ends it.

/// What a session opens: a login shell in a terminal, or the VM's desktop to watch.
public enum VmSessionKind: String, Equatable {
    case shell
    case watch
}

/// What a Watch window shows of a Mac's desktop.
public enum VmWatchView: String, Equatable, CaseIterable {
    case desktop
    case app

    public var title: String {
        switch self {
        case .desktop: "Desktop"
        case .app: "App Window"
        }
    }
}

/// A pointer or key event of the person who holds the desktop, as the VM's input helper takes it: a pointer's `x` and
/// `y` are fractions of the picture, 0 to 1.
public struct VmDesktopEvent: Equatable {
    public enum Kind: String, Equatable {
        case move
        case down
        case up
        case scroll
        case key
        case text
    }

    public var kind: Kind
    public var x: Double?
    public var y: Double?
    public var rightButton = false
    public var clicks: Int?
    public var scrollX: Double?
    public var scrollY: Double?
    public var keyCode: Int?
    public var keyDown = true
    public var modifiers: [String] = []
    public var text: String?

    public init(kind: Kind) {
        self.kind = kind
    }

    public static func pointer(_ kind: Kind, x: Double, y: Double, rightButton: Bool = false, clicks: Int? = nil) -> VmDesktopEvent {
        var event = VmDesktopEvent(kind: kind)
        event.x = min(max(x, 0), 1)
        event.y = min(max(y, 0), 1)
        event.rightButton = rightButton
        event.clicks = clicks
        return event
    }

    public static func scroll(dx: Double, dy: Double) -> VmDesktopEvent {
        var event = VmDesktopEvent(kind: .scroll)
        event.scrollX = dx
        event.scrollY = dy
        return event
    }

    public static func key(code: Int, down: Bool, modifiers: [String]) -> VmDesktopEvent {
        var event = VmDesktopEvent(kind: .key)
        event.keyCode = code
        event.keyDown = down
        event.modifiers = modifiers
        return event
    }

    public static func typed(_ text: String) -> VmDesktopEvent {
        var event = VmDesktopEvent(kind: .text)
        event.text = text
        return event
    }

    /// The event as the session's frame carries it.
    public var fields: [String: Any] {
        var fields: [String: Any] = ["type": kind.rawValue]
        switch kind {
        case .move, .down, .up:
            fields["x"] = x ?? 0
            fields["y"] = y ?? 0
            if rightButton { fields["button"] = "right" }
            if let clicks { fields["clicks"] = clicks }
        case .scroll:
            fields["dx"] = scrollX ?? 0
            fields["dy"] = scrollY ?? 0
        case .key:
            fields["key_code"] = keyCode ?? 0
            fields["down"] = keyDown
            if !modifiers.isEmpty { fields["modifiers"] = modifiers }
        case .text:
            fields["text"] = text ?? ""
        }
        return fields
    }
}

/// One thing the person sends the session.
public enum VmSessionInput: Equatable {
    /// What was typed in the terminal.
    case typed(Data)
    /// The terminal's new size.
    case size(cols: Int, rows: Int)
    case view(VmWatchView)
    /// "Control it yourself", once the person confirmed it.
    case takeControl
    case releaseControl
    case event(VmDesktopEvent)

    var fields: [String: Any] {
        switch self {
        case let .typed(data): ["input": data.base64EncodedString()]
        case let .size(cols, rows): ["size": ["cols": cols, "rows": rows]]
        case let .view(view): ["view": view.rawValue]
        case .takeControl: ["control": "take", "confirmed": true]
        case .releaseControl: ["control": "release"]
        case let .event(event): ["event": event.fields]
        }
    }
}

/// The desktop as the VM's agent tells it: whether the person holds it, whether a run waits for it meanwhile, why
/// the person does not hold control (it was refused, or it stopped), and a notice that changes nothing about who holds it.
public struct VmDesktopState: Equatable {
    public var runWaiting = false
    public var controlled = false
    public var refusal: String?
    public var notice: String?

    public init(runWaiting: Bool = false, controlled: Bool = false, refusal: String? = nil, notice: String? = nil) {
        self.runWaiting = runWaiting
        self.controlled = controlled
        self.refusal = refusal
        self.notice = notice
    }

    /// What the window tells the person about the desktop: the refusal, else the notice.
    public var note: String? { refusal ?? notice }
}

/// How a session ended: the shell's exit status, and why when it did not end by itself.
public struct VmSessionEnding: Equatable {
    public var exitStatus: Int
    public var cause: String?

    public init(exitStatus: Int, cause: String?) {
        self.exitStatus = exitStatus
        self.cause = cause
    }
}

/// One line of the session's output.
public enum VmSessionFrame: Equatable {
    case output(number: Int, Data)
    case picture(number: Int, Data)
    case desktop(number: Int, VmDesktopState)
    case ended(VmSessionEnding)
    /// Symphony saying the stream lives.
    case alive

    /// The frame `line` holds, nil for one that is not a frame.
    public static func decode(_ line: Data) -> VmSessionFrame? {
        struct Payload: Decodable {
            struct Desktop: Decodable {
                let runWaiting: Bool?
                let controlled: Bool?
                let refusal: String?
                let notice: String?
            }

            struct Ended: Decodable {
                let exitStatus: Int
                let cause: String?
            }

            let number: Int?
            let output: String?
            let picture: String?
            let desktop: Desktop?
            let ended: Ended?
        }
        guard let payload = try? InboxPayload.decoder.decode(Payload.self, from: line) else { return nil }
        if let ended = payload.ended { return .ended(VmSessionEnding(exitStatus: ended.exitStatus, cause: ended.cause)) }
        guard let number = payload.number else { return .alive }
        if let output = payload.output.flatMap({ Data(base64Encoded: $0) }) { return .output(number: number, output) }
        if let picture = payload.picture.flatMap({ Data(base64Encoded: $0) }) { return .picture(number: number, picture) }
        if let desktop = payload.desktop {
            let state = VmDesktopState(
                runWaiting: desktop.runWaiting ?? false, controlled: desktop.controlled ?? false, refusal: desktop.refusal,
                notice: desktop.notice
            )
            return .desktop(number: number, state)
        }
        return nil
    }

    var number: Int? {
        switch self {
        case let .output(number, _), let .picture(number, _), let .desktop(number, _): number
        case .ended, .alive: nil
        }
    }
}

/// The session's requests: the writes through the infrastructure API, the output through a stream.
public struct VmSessionAPI {
    public var api: InfrastructureAPI
    public var connect: EventStream.Connect

    /// An API with no Symphony to speak to: every call fails as Symphony not answering.
    public static var none: VmSessionAPI {
        VmSessionAPI(
            api: InfrastructureAPI(endpoint: { nil }, transport: { _ in throw URLError(.cannotConnectToHost) }),
            connect: { _ in throw URLError(.cannotConnectToHost) }
        )
    }

    public init(api: InfrastructureAPI, connect: @escaping EventStream.Connect) {
        self.api = api
        self.connect = connect
    }

    /// Opens the session: its id, or Symphony's sentence of why not.
    public func open(_ control: InfrastructureControl) async -> Result<String, VmSessionRefusal> {
        switch await api.send(control) {
        case let .done(data):
            struct Opened: Decodable {
                let sessionId: String
            }
            guard let opened = try? InboxPayload.decoder.decode(Opened.self, from: data) else {
                return .failure(VmSessionRefusal("\(control.failurePrefix): Symphony's answer couldn't be read"))
            }
            return .success(opened.sessionId)
        case let .refused(message), let .failed(message):
            return .failure(VmSessionRefusal(message))
        }
    }

    public func send(_ input: VmSessionInput, to sessionID: String) async -> InfrastructureAnswer {
        await api.send(.sessionInput(sessionID: sessionID, input: input))
    }

    public func end(_ sessionID: String) async {
        _ = await api.send(.endSession(sessionID: sessionID))
    }

    /// The session's frames after `number`, as they come; it ends when the read does.
    public func frames(_ sessionID: String, after number: Int) async throws -> AsyncThrowingStream<VmSessionFrame, Error> {
        guard let endpoint = api.endpoint(), let token = endpoint.token else { throw URLError(.cannotConnectToHost) }
        let url = endpoint.base.appendingPathComponent(InfrastructureControl.prefix + "sessions/\(sessionID)/output")
            .appending(queryItems: [URLQueryItem(name: "after", value: String(number))])
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: Self.quietLimit)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let response = try await connect(request)
        guard response.statusCode == 200 else { throw VmSessionAPI.Gone(status: response.statusCode) }
        return AsyncThrowingStream { continuation in
            let reader = Task {
                var line = Data()
                do {
                    for try await chunk in response.body {
                        line.append(chunk)
                        while let end = line.firstIndex(of: 0x0A) {
                            if let frame = VmSessionFrame.decode(line[line.startIndex..<end]) { continuation.yield(frame) }
                            line.removeSubrange(line.startIndex...end)
                        }
                    }
                    if let frame = VmSessionFrame.decode(line) { continuation.yield(frame) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in reader.cancel() }
        }
    }

    /// How long the read waits with nothing coming: Symphony says the stream lives every 10 s.
    public static let quietLimit: TimeInterval = 30

    /// Symphony answered the read with no stream: the session is over (404) or it refused (`status`).
    public struct Gone: Error, Equatable {
        public let status: Int
    }
}

/// Why a session did not open, as Symphony says it.
public struct VmSessionRefusal: Error, Equatable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }
}

/// One session's window: it opens the session, follows its output until it ends, and sends what the person does. A read
/// that drops is taken up again after the last frame it gave, for as long as Symphony keeps the session for a window
/// that comes back.
@MainActor
public final class VmSessionModel: ObservableObject {
    public enum State: Equatable {
        case opening
        case open
        /// Ended, and the sentence the window shows.
        case ended(String)
        /// Symphony refused to open it, saying why.
        case refused(String)
    }

    @Published public private(set) var state: State = .opening
    /// The newest picture of the desktop, JPEG.
    @Published public private(set) var picture: Data?
    @Published public private(set) var desktop = VmDesktopState()
    @Published public private(set) var view: VmWatchView = .desktop
    /// A write the VM did not take, shown until the next one goes.
    @Published public private(set) var failure: String?

    public let vm: HostLabel
    public let kind: VmSessionKind
    /// What the terminal shows: the shell's output as it comes.
    public var output: (Data) -> Void = { _ in }

    private let api: VmSessionAPI
    private let person: String
    private let runID: String?
    /// The VM's host id, which Symphony is asked for: a name two machines' VMs share is not enough.
    private let hostID: String?
    private var sessionID: String?
    private var lastNumber = 0
    private var reading: Task<Void, Never>?
    /// The last write on its way.
    private var sending: Task<Void, Never>?
    private let retryDelay: Duration

    /// How many times a read that dropped is taken up again, a second apart: Symphony keeps a session 15 s for a window
    /// that comes back.
    public static let rereads = 12

    /// A session on the VM `vm` names (`hostID`, when known, is what Symphony is asked for).
    public init(
        api: VmSessionAPI, vm: HostLabel, hostID: String? = nil, kind: VmSessionKind, person: String, runID: String? = nil, retryDelay: Duration = .seconds(1)
    ) {
        self.api = api
        self.vm = vm
        self.hostID = hostID
        self.kind = kind
        self.person = person
        self.runID = runID
        self.retryDelay = retryDelay
    }

    /// A window that shows what it is given and opens nothing: the gallery's pictures of it.
    public static func showing(
        vm: HostLabel, kind: VmSessionKind, state: State, picture: Data? = nil, desktop: VmDesktopState = VmDesktopState(), view: VmWatchView = .desktop
    ) -> VmSessionModel {
        let model = VmSessionModel(api: .none, vm: vm, kind: kind, person: "")
        model.state = state
        model.picture = picture
        model.desktop = desktop
        model.view = view
        return model
    }

    /// Opens the session sized `cols` x `rows` (a watch's are its own), and follows it.
    public func open(cols: Int, rows: Int) async {
        let control = InfrastructureControl.openSession(vm: hostID ?? vm.name, kind: kind, cols: cols, rows: rows, person: person, runID: runID)
        let answer = await api.open(control)
        // The window closed while it opened: what opened ends at once, never left with no one to see it.
        if case .ended = state {
            if case let .success(id) = answer { await api.end(id) }
            return
        }
        switch answer {
        case let .success(id):
            sessionID = id
            state = .open
            reading = Task { [weak self] in await self?.follow(id) }
        case let .failure(refusal):
            state = .refused(refusal.message)
        }
    }

    private func follow(_ id: String) async {
        var dropped = 0
        while !Task.isCancelled, state == .open {
            do {
                for try await frame in try await api.frames(id, after: lastNumber) {
                    dropped = 0
                    take(frame)
                }
            } catch let gone as VmSessionAPI.Gone {
                end(with: Self.goneText(gone))
                return
            } catch {}
            guard state == .open, !Task.isCancelled else { return }
            dropped += 1
            if dropped > Self.rereads {
                end(with: Self.lostText)
                return
            }
            try? await Task.sleep(for: retryDelay)
        }
    }

    func take(_ frame: VmSessionFrame) {
        // A frame already taken, read again after a reconnect, is not shown twice.
        if let number = frame.number {
            guard number > lastNumber else { return }
            lastNumber = number
        }
        switch frame {
        case let .output(_, data): output(data)
        case let .picture(_, data): picture = data
        case let .desktop(_, state): desktop = state
        case let .ended(ending): end(with: Self.endedText(ending, kind: kind))
        case .alive: break
        }
    }

    private func end(with text: String) {
        state = .ended(text)
        desktop.controlled = false
    }

    /// What the person typed in the terminal.
    public func type(_ data: Data) {
        send(.typed(data))
    }

    /// The terminal's new size.
    public func resize(cols: Int, rows: Int) {
        send(.size(cols: cols, rows: rows))
    }

    /// Shows the whole desktop or the front app's window; while the person holds the desktop, all of it shows, as
    /// their pointer is placed on it.
    public func show(_ view: VmWatchView) {
        guard !desktop.controlled || view == .desktop else { return }
        self.view = view
        send(.view(view))
    }

    /// "Control it yourself", once the person confirmed it: the whole desktop shows, as their pointer is placed on it.
    public func takeControl() {
        if view != .desktop { show(.desktop) }
        send(.takeControl)
    }

    public func releaseControl() {
        send(.releaseControl)
    }

    /// An event of the person's on the desktop: sent only while they hold it.
    public func send(_ event: VmDesktopEvent) {
        guard desktop.controlled else { return }
        send(.event(event))
    }

    /// Sends one after the other, in the order the person did them: a key after the control that lets it through.
    private func send(_ input: VmSessionInput) {
        guard let sessionID, state == .open else { return }
        let before = sending
        sending = Task {
            await before?.value
            switch await api.send(input, to: sessionID) {
            case .done: failure = nil
            case let .refused(message), let .failed(message): failure = message
            }
        }
    }

    /// The window closed: the session ends, and with it any control the person held.
    public func close() async {
        reading?.cancel()
        reading = nil
        let wasOpen = state == .open
        if case .refused = state { return }
        state = .ended(Self.closedText)
        guard wasOpen, let sessionID else { return }
        await api.end(sessionID)
    }

    // MARK: - Words

    public static let lostText = "The connection to the VM was lost."
    public static let closedText = "The session was closed."
    public static let runWaitingText = "A run is waiting for the desktop"
    public static let controlTitle = "Control it yourself"
    public static let controlRelease = "Give the desktop back"
    public static let confirmTitle = "Control the VM's desktop?"
    public static let confirmMessage = "Your pointer and keys go to the VM until you give it back or close the window. "
        + "A run that needs the desktop waits meanwhile, and the QA step under way runs again afterwards. It is recorded on the run's ticket."
    public static let confirmButton = "Control It"
    public static let screenshotTitle = "Take a screenshot"
    public static let viewTitle = "Show"
    public static let fullScreenTitle = "Full screen"
    public static let shellWord = "Shell"
    public static let watchWord = "Watch"
    public static let noPictureYet = "Waiting for the VM's first picture"

    static func endedText(_ ending: VmSessionEnding, kind: VmSessionKind) -> String {
        if let cause = ending.cause, ending.exitStatus == 255 || kind == .watch { return cause }
        switch kind {
        case .shell: return ending.exitStatus == 0 ? "The shell ended." : "The shell ended with status \(ending.exitStatus)."
        case .watch: return closedText
        }
    }

    static func goneText(_ gone: VmSessionAPI.Gone) -> String {
        gone.status == 404 ? "Symphony no longer has this session: it ended, or Symphony restarted." : "Symphony answered the session's read with HTTP \(gone.status)."
    }

    /// The name a screenshot of `vm`'s window is saved as, taken at `date`.
    public static func screenshotName(vm: String, at date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return "\(vm) \(formatter.string(from: date)).jpg"
    }
}

/// A Linux VM's Watch window: it has no desktop to watch live, so it shows the newest picture the run's QA pass kept,
/// read again every few seconds while the window is open (`GET api/v1/infrastructure/runs/<run>/picture`).
@MainActor
public final class RunPictureModel: ObservableObject {
    @Published public private(set) var picture: Data?
    @Published public private(set) var capturedAt: Date?
    /// Nothing to show yet, and why.
    @Published public private(set) var notice: String? = RunPictureModel.noPictureText

    public let vm: HostLabel
    public let runID: String
    private let api: InfrastructureAPI
    private var shownID: String?
    private var reading: Task<Void, Never>?
    private let every: Duration

    public static let noPictureText = "The run's QA pass has kept no picture yet"
    public static let unreadText = "Symphony's picture of the run couldn't be read"

    public init(api: InfrastructureAPI, vm: HostLabel, runID: String, every: Duration = .seconds(2)) {
        self.api = api
        self.vm = vm
        self.runID = runID
        self.every = every
    }

    /// A window that shows `picture`, or `notice`, and reads nothing: the gallery's pictures of it.
    public static func showing(vm: HostLabel, runID: String, picture: Data?, notice: String?) -> RunPictureModel {
        let model = RunPictureModel(api: VmSessionAPI.none.api, vm: vm, runID: runID)
        model.picture = picture
        model.notice = notice
        return model
    }

    public func start() {
        guard reading == nil else { return }
        reading = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await read()
                try? await Task.sleep(for: every)
            }
        }
    }

    public func stop() {
        reading?.cancel()
        reading = nil
    }

    /// Reads the run's newest picture, and its bytes when it is not the one shown.
    public func read() async {
        struct Payload: Decodable {
            struct Picture: Decodable {
                let artifactId: String
                let capturedAt: String?
            }

            let picture: Picture?
        }
        guard case let .success(data) = await api.read("api/v1/infrastructure/runs/\(runID)/picture"),
              let payload = try? InboxPayload.decoder.decode(Payload.self, from: data)
        else {
            if picture == nil { notice = Self.unreadText }
            return
        }
        guard let newest = payload.picture else {
            notice = picture == nil ? Self.noPictureText : nil
            return
        }
        guard newest.artifactId != shownID else { return }
        guard case let .success(bytes) = await api.read("api/v1/artifacts/\(newest.artifactId)") else {
            if picture == nil { notice = Self.unreadText }
            return
        }
        shownID = newest.artifactId
        picture = bytes
        capturedAt = newest.capturedAt.flatMap(SymphonyState.parseDate)
        notice = nil
    }
}
