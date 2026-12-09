import Foundation

/// Where Symphony's Claude connection stands, never its token: connected or not, and when the token expires.
public struct ClaudeConnection: Equatable {
    public var connected: Bool
    public var expired: Bool
    public var expiresAt: Date?

    public init(connected: Bool, expired: Bool = false, expiresAt: Date? = nil) {
        self.connected = connected
        self.expired = expired
        self.expiresAt = expiresAt
    }

    /// The read of the connection: `{"connected", "expired", "set_at", "expires_at"}`, never the token.
    public static let path = "api/v1/infrastructure/claude"

    static func decode(_ data: Data) -> ClaudeConnection? {
        struct Payload: Decodable {
            let connected: Bool
            let expired: Bool?
            let expiresAt: String?
        }
        guard let payload = try? InboxPayload.decoder.decode(Payload.self, from: data) else { return nil }
        return ClaudeConnection(
            connected: payload.connected, expired: payload.expired ?? false, expiresAt: payload.expiresAt.flatMap(SymphonyState.parseDate)
        )
    }
}

/// A Claude login under way: the sign-in address opened in the browser, and the code the person copies back from it.
public struct ClaudeLogin: Equatable {
    public enum Phase: Equatable {
        case editing
        case finishing
    }

    public let loginID: String
    public let url: URL
    public var code = ""
    public var phase: Phase = .editing

    public init(loginID: String, url: URL) {
        self.loginID = loginID
        self.url = url
    }

    /// Finish is on once a code is entered, and off while it is on its way.
    public var canFinish: Bool { phase == .editing && !code.trimmingWhitespace().isEmpty }

    static func decode(_ data: Data) -> ClaudeLogin? {
        struct Payload: Decodable {
            let loginId: String
            let url: String
        }
        guard let payload = try? InboxPayload.decoder.decode(Payload.self, from: data), let url = URL(string: payload.url) else { return nil }
        return ClaudeLogin(loginID: payload.loginId, url: url)
    }
}

/// The Claude account's row: where the connection stands, the login under way, an action on its way, and the engine's
/// last refusal. One row now; the Claude block can hold a list of them later.
public struct ClaudeAccountRow: Equatable {
    public var connection: ClaudeConnection
    public var login: ClaudeLogin?
    public var acting: Bool
    public var refusal: String?

    public init(connection: ClaudeConnection, login: ClaudeLogin? = nil, acting: Bool = false, refusal: String? = nil) {
        self.connection = connection
        self.login = login
        self.acting = acting
        self.refusal = refusal
    }

    /// Why Connect, Reconnect and Disconnect are off: one of them is on its way.
    public var actingReason: String? { acting ? "Working" : nil }

    /// Why Finish is off: no code yet, or the code on its way.
    public var finishWaitReason: String? {
        guard let login else { return nil }
        if login.phase == .finishing { return "Finishing" }
        return login.canFinish ? nil : "Enter the code the sign-in page showed"
    }
}

/// Factory › Providers › Anthropic's Claude block: Symphony's Claude connection as `GET /api/v1/infrastructure/claude`
/// answers it, the login under way, an action on its way and the engine's last refusal. Connect starts Claude Code's
/// login and opens the sign-in page; Finish sends the code back; Disconnect deletes the token. Each write is followed
/// by a read.
@MainActor
public final class ClaudeConnectionModel: ObservableObject {
    /// Where the connection stands; nil until read, and from a Symphony older than Connect Claude, which draws no block.
    @Published public private(set) var connection: ClaudeConnection?
    /// The login under way: its code field and Finish show in the block.
    @Published public private(set) var login: ClaudeLogin?
    /// Connect, Finish or Disconnect on its way.
    @Published public private(set) var acting = false
    /// The engine's refusal of the last Connect, Finish or Disconnect, under the row.
    @Published public private(set) var refusal: String?

    private let api: InfrastructureAPI
    private let open: (URL) -> Void

    /// `open` shows an address in the default browser: the Claude sign-in page.
    public init(api: InfrastructureAPI, open: @escaping (URL) -> Void = { _ in }) {
        self.api = api
        self.open = open
    }

    /// Reads the connection again; a failed read draws no block.
    public func read() async {
        connection = (try? await api.read(ClaudeConnection.path).get()).flatMap(ClaudeConnection.decode)
    }

    /// Connect or Reconnect: Symphony starts Claude Code's login and the sign-in page opens in the browser; the row then
    /// shows the code field and Finish. A refusal shows under the row.
    public func connect() async {
        guard !acting else { return }
        acting = true
        refusal = nil
        switch await api.send(.startClaudeLogin) {
        case let .done(data):
            if let started = ClaudeLogin.decode(data) {
                login = started
                open(started.url)
            } else {
                refusal = "\(InfrastructureControl.startClaudeLogin.failurePrefix): Symphony's answer couldn't be read"
            }
        case let .refused(message), let .failed(message):
            refusal = message
        }
        acting = false
    }

    /// Changes the code being entered; nothing while it is on its way.
    public func editCode(_ code: String) {
        guard var editing = login, editing.phase == .editing else { return }
        editing.code = code
        login = editing
    }

    /// Finish: Symphony hands the code to Claude Code and keeps the token it prints. Either way the login is over: a
    /// refusal (a wrong code, a login that ended) shows under the row, and Connect starts again.
    public func finish() async {
        guard var finishing = login, finishing.canFinish else { return }
        finishing.phase = .finishing
        login = finishing
        acting = true
        refusal = nil
        switch await api.send(.submitClaudeLoginCode(loginID: finishing.loginID, code: finishing.code.trimmingWhitespace())) {
        case .done:
            break
        case let .refused(message), let .failed(message):
            refusal = message
        }
        login = nil
        acting = false
        await read()
    }

    /// Cancel during a login whose code was never sent: the block goes back to the connection. Symphony ends the login
    /// on its own (no code within its wait), and the next Connect replaces it.
    public func cancelLogin() {
        guard let login, login.phase == .editing else { return }
        self.login = nil
    }

    /// Disconnect, once confirmed: Symphony deletes the token it keeps.
    public func disconnect() async {
        guard !acting else { return }
        acting = true
        refusal = nil
        login = nil
        switch await api.send(.disconnectClaude) {
        case .done:
            break
        case let .refused(message), let .failed(message):
            refusal = message
        }
        acting = false
        await read()
    }

    /// The Claude row as the block draws it; nil until the connection is read.
    public var row: ClaudeAccountRow? {
        connection.map { ClaudeAccountRow(connection: $0, login: login, acting: acting, refusal: refusal) }
    }
}
