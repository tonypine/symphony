import Foundation

/// QA mode, for test launches: `SYMPHONY_BAR_QA_ROOT=<dir>` keeps the app's settings, secrets, Launch at Login,
/// logs, update downloads, Symphony's state and logs and the embedded Symphony's unpacked release under `<dir>`,
/// never in UserDefaults, the app's secrets file or the folders a normal launch uses. With
/// `SYMPHONY_QA_OPENROUTER_URL` it talks to Symphony's OpenRouter stub instead of openrouter.ai (and to the stub's
/// OpenCode Go models list instead of OpenCode Go's), with
/// `SYMPHONY_BAR_QA_API_FIXTURES` it reads Symphony's local API from files (see `APIFixtures`), with
/// `SYMPHONY_QA_LINEAR_URL` the Add Repo sheet asks a Linear stub instead of api.linear.app, and with
/// `SYMPHONY_BAR_QA_OPEN_PANEL_DIR` the sheet's folder picker opens in that folder. With `SYMPHONY_BAR_QA_APPEARANCE`
/// the app draws in light or dark whatever the Mac's own appearance, which QA never changes. With
/// `SYMPHONY_BAR_CONTROL_URL` and `SYMPHONY_BAR_CONTROL_TOKEN` it talks to a live Symphony, the QA pass's own server,
/// instead of the fixtures (see `LiveControl`). With `SYMPHONY_BAR_QA_OPEN_TICKET` the app opens its window on that
/// ticket's page at launch, with `SYMPHONY_BAR_QA_OPEN_VIEW` on that page, by its name or its title (`audit`, `Home`).
public struct QAMode: Equatable {
    /// The directory QA mode keeps everything under. QA mode is on while it is set and not blank.
    public static let environmentKey = "SYMPHONY_BAR_QA_ROOT"
    /// `1` makes the app scriptable: see `QAScript`.
    public static let scriptedKey = "SYMPHONY_BAR_QA_SCRIPTED"
    /// The releases/latest URL update checks read instead of GitHub's, for a local update feed.
    public static let updateURLKey = "SYMPHONY_BAR_UPDATE_URL"
    /// Seconds between background update checks in every mode, in place of the mode's and the setting's, so a test
    /// sees a release within seconds. A failed check still backs off to 6 hours.
    public static let updateCheckIntervalKey = "SYMPHONY_BAR_UPDATE_CHECK_INTERVAL"
    /// The API base of the OpenRouter stub QA starts (`symphony openrouter-stub`), such as
    /// `http://127.0.0.1:4100/api`. The Symphony the app runs reads it too, also only in QA mode.
    public static let openRouterURLKey = "SYMPHONY_QA_OPENROUTER_URL"
    /// A directory of API fixtures the app reads Symphony's local API from instead of Symphony: see `APIFixtures`.
    public static let apiFixturesKey = "SYMPHONY_BAR_QA_API_FIXTURES"
    /// The GraphQL endpoint of a Linear stub the QA agent serves, such as `http://localhost:4101/graphql`.
    public static let linearURLKey = "SYMPHONY_QA_LINEAR_URL"
    /// The folder the Add Repo sheet's folder picker opens in, such as a checkout QA prepared, so a QA pass can
    /// pick it with the panel's Choose button: the panel has no path field to type into.
    public static let openPanelDirectoryKey = "SYMPHONY_BAR_QA_OPEN_PANEL_DIR"
    /// `light` or `dark`: the appearance the app draws in, so QA can judge both on one Mac without switching the Mac's.
    public static let appearanceKey = "SYMPHONY_BAR_QA_APPEARANCE"
    /// The control URL of a live Symphony the app talks to instead of the fixtures, such as `http://127.0.0.1:4000`.
    public static let controlURLKey = "SYMPHONY_BAR_CONTROL_URL"
    /// The bearer token the live Symphony at `SYMPHONY_BAR_CONTROL_URL` takes control requests with.
    public static let controlTokenKey = "SYMPHONY_BAR_CONTROL_TOKEN"
    /// A ticket identifier, such as `TP-9001`: the app opens its window on that ticket's page at launch.
    public static let openTicketKey = "SYMPHONY_BAR_QA_OPEN_TICKET"
    /// A window page's name or title, such as `audit` or `Home`: the app opens its window on that page at launch (QA's
    /// `qa_launch_app` `page`, the table scroll test).
    public static let openViewKey = "SYMPHONY_BAR_QA_OPEN_VIEW"
    /// Where Symphony writes its logs (`SymphonyElixir.Paths`).
    public static let symphonyLogsRootKey = "SYMPHONY_LOGS_ROOT"

    public static let settingsFileName = "settings.plist"
    public static let secretsFileName = "secrets.json"
    public static let logsFolder = "logs"
    public static let symphonyLogsFolder = "symphony-logs"
    public static let updatesFolder = "updates"
    public static let stateFolder = "state"
    /// The copy of the fixtures' `symphony.yml` under the QA root (`AppStores.reposConfigPath(saved:)`).
    public static let fixtureConfigFileName = "fixture-symphony.yml"

    /// An appearance QA launches the app in.
    public enum Appearance: String, Equatable {
        case light
        case dark
    }

    /// A live Symphony the app reads its state from and sends its moves to, in place of the fixtures: the server a
    /// live QA pass runs on the QA host, with the control token that pass made for it.
    public struct LiveControl: Equatable {
        public let url: URL
        public let token: String

        public init(url: URL, token: String) {
            self.url = url
            self.token = token
        }

        /// The live target from `SYMPHONY_BAR_CONTROL_URL` and `SYMPHONY_BAR_CONTROL_TOKEN`, or nil unless the URL is
        /// a loopback http(s) URL and the token isn't blank. The server runs beside the app, so no other host is
        /// accepted and the token never leaves the Mac.
        public static func detect(environment: [String: String]) -> LiveControl? {
            guard let url = environment[controlURLKey].flatMap(loopbackURL),
                  let token = environment[controlTokenKey].flatMap(StateRoot.token(contents:))
            else { return nil }
            return LiveControl(url: url, token: token)
        }
    }

    public let root: URL
    /// True when `SYMPHONY_BAR_QA_SCRIPTED` is `1`.
    public let scripted: Bool
    /// The update feed from `SYMPHONY_BAR_UPDATE_URL`, nil for GitHub's.
    public let updateURL: URL?
    /// Seconds between update checks from `SYMPHONY_BAR_UPDATE_CHECK_INTERVAL`, nil to follow the settings.
    public let updateCheckInterval: TimeInterval?
    /// The OpenRouter stub from `SYMPHONY_QA_OPENROUTER_URL`, nil for openrouter.ai.
    public let openRouterURL: URL?
    /// The API fixtures directory from `SYMPHONY_BAR_QA_API_FIXTURES`, nil for Symphony's own API.
    public let apiFixturesDirectory: URL?
    /// The Linear stub from `SYMPHONY_QA_LINEAR_URL`, nil for api.linear.app.
    public let linearURL: URL?
    /// The folder picker's first folder from `SYMPHONY_BAR_QA_OPEN_PANEL_DIR`, nil for the panel's own choice.
    public let openPanelDirectory: URL?
    /// The appearance from `SYMPHONY_BAR_QA_APPEARANCE`, nil to follow the Mac's.
    public let appearance: Appearance?
    /// The live Symphony from `SYMPHONY_BAR_CONTROL_URL` and `SYMPHONY_BAR_CONTROL_TOKEN`, nil for the fixtures.
    public let liveControl: LiveControl?
    /// The ticket from `SYMPHONY_BAR_QA_OPEN_TICKET` whose page the window opens on at launch, nil for none.
    public let openTicket: String?
    /// The page from `SYMPHONY_BAR_QA_OPEN_VIEW` the window opens on at launch, nil for none or a name it lacks.
    public let openView: SymphonyView?

    public init(
        root: URL,
        scripted: Bool = false,
        updateURL: URL? = nil,
        updateCheckInterval: TimeInterval? = nil,
        openRouterURL: URL? = nil,
        apiFixturesDirectory: URL? = nil,
        linearURL: URL? = nil,
        openPanelDirectory: URL? = nil,
        appearance: Appearance? = nil,
        liveControl: LiveControl? = nil,
        openTicket: String? = nil,
        openView: SymphonyView? = nil
    ) {
        self.root = root.standardizedFileURL
        self.scripted = scripted
        self.updateURL = updateURL
        self.updateCheckInterval = updateCheckInterval
        self.openRouterURL = openRouterURL
        self.apiFixturesDirectory = apiFixturesDirectory?.standardizedFileURL
        self.linearURL = linearURL
        self.openPanelDirectory = openPanelDirectory
        self.appearance = appearance
        self.liveControl = liveControl
        self.openTicket = openTicket
        self.openView = openView
    }

    /// QA mode from `SYMPHONY_BAR_QA_ROOT`, or nil when it is unset or blank. `~` is expanded.
    public static func detect(environment: [String: String]) -> QAMode? {
        guard let path = environment[environmentKey]?.trimmingWhitespace(), !path.isEmpty else { return nil }
        let updateURL = environment[updateURLKey].flatMap { URL(string: $0.trimmingWhitespace()) }
        return QAMode(
            root: URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true),
            scripted: environment[scriptedKey]?.trimmingWhitespace() == "1",
            updateURL: updateURL.flatMap { ["http", "https"].contains($0.scheme ?? "") ? $0 : nil },
            updateCheckInterval: environment[updateCheckIntervalKey].flatMap(positiveSeconds),
            openRouterURL: environment[openRouterURLKey].flatMap(loopbackURL),
            apiFixturesDirectory: environment[apiFixturesKey].map { $0.trimmingWhitespace() }.flatMap { path in
                path.isEmpty ? nil : URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
            },
            linearURL: environment[linearURLKey].flatMap(loopbackURL),
            openPanelDirectory: environment[openPanelDirectoryKey].flatMap(absoluteFolder),
            appearance: environment[appearanceKey].flatMap { Appearance(rawValue: $0.trimmingWhitespace()) },
            liveControl: LiveControl.detect(environment: environment),
            openTicket: environment[openTicketKey].map { $0.trimmingWhitespace() }.flatMap { $0.isEmpty ? nil : $0 },
            openView: environment[openViewKey].flatMap(SymphonyView.named)
        )
    }

    /// Where the window opens at a QA launch.
    public enum Opening: Equatable {
        /// A page of the window (Repos opens its own window).
        case page(SymphonyView)
        /// Home with the Inbox's drawer: the Inbox is Home's drawer, not a page of its own.
        case inbox
        /// A ticket's page.
        case ticket(String)
    }

    /// What the window opens on at launch, in order: the page, then the ticket's page over it, so Back returns to the
    /// page. A ticket opens over Tickets when the launch names no page, as a person opens it from the Tickets list,
    /// never over whatever page the window was on (Settings at a first launch). Empty when the launch names neither.
    public var openings: [Opening] {
        let view = openView ?? (openTicket == nil ? nil : .tickets)
        let page: [Opening] = view.map { [$0 == .inbox ? .inbox : .page($0)] } ?? []
        return page + (openTicket.map { [.ticket($0)] } ?? [])
    }

    /// `value` as a positive whole number of seconds, else nil.
    static func positiveSeconds(_ value: String) -> TimeInterval? {
        guard let seconds = Int(value.trimmingWhitespace()), seconds > 0 else { return nil }
        return TimeInterval(seconds)
    }

    /// `value` as a folder URL when it is an absolute path, else nil.
    static func absoluteFolder(_ value: String) -> URL? {
        let path = value.trimmingWhitespace()
        guard path.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
    }

    /// `value` as an http(s) URL on a loopback host without a trailing slash, or nil. The stub only ever runs on the
    /// app's own Mac, so no other host is accepted, and a key typed in QA never leaves it.
    static func loopbackURL(_ value: String) -> URL? {
        var text = value.trimmingWhitespace()
        while text.hasSuffix("/") { text.removeLast() }
        guard let components = URLComponents(string: text),
              ["http", "https"].contains(components.scheme ?? ""),
              ["127.0.0.1", "localhost", "::1", "[::1]"].contains(components.host ?? ""),
              components.user == nil, components.password == nil, components.query == nil, components.fragment == nil
        else { return nil }
        return components.url
    }

    public var settingsFile: URL { root.appendingPathComponent(Self.settingsFileName) }
    public var secretsFile: URL { root.appendingPathComponent(Self.secretsFileName) }
    public var logDirectory: URL { root.appendingPathComponent(Self.logsFolder, isDirectory: true) }
    public var symphonyLogsRoot: URL { root.appendingPathComponent(Self.symphonyLogsFolder, isDirectory: true) }
    public var updateCacheDirectory: URL { root.appendingPathComponent(Self.updatesFolder, isDirectory: true) }
    public var stateRoot: URL { root.appendingPathComponent(Self.stateFolder, isDirectory: true) }

    /// The fixtures the app reads Symphony's API from, logging control requests under the QA root; nil without
    /// `SYMPHONY_BAR_QA_API_FIXTURES`, and nil with a live Symphony, which answers in their place.
    public var apiFixtures: APIFixtures? {
        guard liveControl == nil else { return nil }
        return apiFixturesDirectory.map {
            APIFixtures(directory: $0, requestLog: root.appendingPathComponent(APIFixtures.requestLogFileName))
        }
    }
}

/// Where the app keeps its settings and secrets, and the environment it reads Symphony's state root from:
/// UserDefaults, the secrets file and macOS's login item normally, files under the QA root in QA mode.
public struct AppStores {
    public let qaMode: QAMode?
    public let defaults: KeyValueStore
    public let secrets: SecretStore
    public let loginItem: LoginItemService
    public let logDirectory: URL
    /// Where update downloads go, nil for the default caches folder.
    public let updateCacheDirectory: URL?
    /// The releases/latest URL update checks read.
    public let updateURL: URL
    /// Seconds between background update checks in every mode, only in QA mode with
    /// `SYMPHONY_BAR_UPDATE_CHECK_INTERVAL`; nil to follow the settings.
    public let updateCheckInterval: TimeInterval?
    /// The OpenRouter API base Settings talks to: openrouter.ai's, whatever the environment says, except in QA mode
    /// with a stub.
    public let openRouterBaseURL: URL
    /// The OpenCode Go API base a provider page's Test connection asks: OpenCode Go's, except in QA mode with the
    /// OpenRouter stub, which answers its models list too.
    public let openCodeGoBaseURL: URL
    /// The Linear GraphQL endpoint the Add Repo sheet asks: Linear's, except in QA mode with a stub.
    public let linearEndpoint: URL
    /// The control URL used while Symphony hasn't written one. Nil in QA mode, so the app never mistakes the
    /// Symphony a normal launch runs, on the default port, for its own.
    public let controlURLFallback: URL?
    /// The API fixtures that answer instead of Symphony, only in QA mode with `SYMPHONY_BAR_QA_API_FIXTURES` and no
    /// live Symphony.
    public let apiFixtures: APIFixtures?
    /// The live Symphony the app talks to, only in QA mode with `SYMPHONY_BAR_CONTROL_URL` and
    /// `SYMPHONY_BAR_CONTROL_TOKEN`: the state polls, the live channel and every control request go to it over the
    /// network, as a normal launch's go to the local Symphony.
    public let liveControl: QAMode.LiveControl?
    /// The app's environment. In QA mode `SYMPHONY_STATE_ROOT` and `SYMPHONY_LOGS_ROOT` default to folders
    /// under the QA root, so the app neither sees nor controls a Symphony started outside QA mode, and the
    /// Symphony it starts keeps its state and logs there.
    public let environment: [String: String]

    public init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) {
        guard let qaMode = QAMode.detect(environment: environment) else {
            self.qaMode = nil
            defaults = UserDefaults.standard
            secrets = MigratingSecretStore(file: FileSecretStore(file: MigratingSecretStore.defaultFile(home: home)))
            loginItem = MainAppLoginItem()
            logDirectory = ChildLog.defaultDirectory(home: home)
            updateCacheDirectory = nil
            updateURL = UpdateChecker.latestReleaseURL
            updateCheckInterval = nil
            openRouterBaseURL = OpenRouterClient.baseURL
            openCodeGoBaseURL = OpenCodeGoClient.baseURL
            linearEndpoint = LinearClient.endpoint
            controlURLFallback = SymphonyState.defaultBaseURL
            apiFixtures = nil
            liveControl = nil
            self.environment = environment
            return
        }

        self.qaMode = qaMode
        let defaults = PropertyListFileStore(file: qaMode.settingsFile)
        self.defaults = defaults
        secrets = FileSecretStore(file: qaMode.secretsFile)
        loginItem = FileLoginItem(defaults: defaults)
        logDirectory = qaMode.logDirectory
        updateCacheDirectory = qaMode.updateCacheDirectory
        updateURL = qaMode.updateURL ?? UpdateChecker.latestReleaseURL
        updateCheckInterval = qaMode.updateCheckInterval
        openRouterBaseURL = qaMode.openRouterURL.map(OpenRouterClient.baseURL(api:)) ?? OpenRouterClient.baseURL
        openCodeGoBaseURL = qaMode.openRouterURL.map(OpenCodeGoClient.baseURL(stub:)) ?? OpenCodeGoClient.baseURL
        linearEndpoint = qaMode.linearURL ?? LinearClient.endpoint
        controlURLFallback = nil
        apiFixtures = qaMode.apiFixtures
        liveControl = qaMode.liveControl
        var environment = environment
        for (key, folder) in [
            (StateRoot.environmentKey, qaMode.stateRoot),
            (QAMode.symphonyLogsRootKey, qaMode.symphonyLogsRoot),
        ] where environment[key]?.trimmingWhitespace().isEmpty ?? true {
            environment[key] = folder.path
        }
        self.environment = environment
    }

    public var isQAMode: Bool { qaMode != nil }

    /// What sends the app's requests to Symphony's local API: the fixtures when they answer, else the network, logged
    /// under the QA root as the fixtures log them when a live Symphony answers in QA mode.
    public var apiTransport: ControlAPI.Transport {
        if let apiFixtures { return apiFixtures.transport }
        let network: ControlAPI.Transport = { try await URLSession.shared.data(for: $0) }
        return liveRequestLog.map { APIFixtures.logging(network, requestLog: $0) } ?? network
    }

    /// Where the app logs its requests to a live Symphony in QA mode: the request log under the QA root, nil
    /// otherwise.
    public var liveRequestLog: URL? {
        guard liveControl != nil, let qaMode else { return nil }
        return qaMode.root.appendingPathComponent(APIFixtures.requestLogFileName)
    }

    /// What opens Symphony's live channel (`EventStream`): the fixtures when they answer, else a stream from the network.
    public var apiStreamTransport: EventStream.Connect {
        apiFixtures.map { EventStream.buffered($0.transport) } ?? EventStream.streaming()
    }

    /// The base URL used while Symphony hasn't written a control URL: the live Symphony's, else the fixtures' when
    /// they answer.
    public var apiFallback: URL? {
        liveControl?.url ?? (apiFixtures == nil ? controlURLFallback : APIFixtures.baseURL)
    }

    /// The control token sent instead of the state directory's: the live Symphony's, else the fixtures' when they
    /// answer.
    public var apiToken: String? {
        liveControl?.token ?? (apiFixtures == nil ? nil : APIFixtures.token)
    }

    /// The update helper's environment. In QA mode it is the app's, so the app the helper relaunches is in QA mode
    /// too and keeps the same folders.
    public var updateHelperEnvironment: [String: String] {
        guard isQAMode else { return ["PATH": UpdateHelper.path] }
        var environment = environment
        environment["PATH"] = environment["PATH"].flatMap { $0.isEmpty ? nil : $0 } ?? UpdateHelper.path
        return environment
    }

    /// Sends a control action to Symphony, the live Symphony or the API fixtures when they answer.
    public func sendControl(_ action: ControlAction, stateRoot: URL) async -> ControlResult {
        await ControlAPI.send(action, stateRoot: stateRoot, fallback: apiFallback, token: apiToken, transport: apiTransport)
    }

    /// Asks Symphony, the live Symphony or the API fixtures when they answer, for its repos.
    public func fetchRepos(stateRoot: URL) async -> ReposPoll {
        await ReposAPI.fetch(stateRoot: stateRoot, fallback: apiFallback, transport: apiTransport)
    }

    /// The `symphony.yml` the Repos page reads and edits: the path saved in Settings, else, in QA mode with fixtures
    /// that carry a `config/symphony.yml`, a copy of it under the QA root, so a launch on such a fixture shows its repos
    /// with no Settings save. The copy is made once and edits change it, never the fixtures, which are read-only.
    public func reposConfigPath(saved: String) -> String {
        let saved = saved.trimmingWhitespace()
        guard saved.isEmpty, let qaMode, let source = apiFixtures?.configFile else { return saved }
        let copy = qaMode.root.appendingPathComponent(QAMode.fixtureConfigFileName)
        let files = FileManager.default
        if !files.fileExists(atPath: copy.path) {
            try? files.createDirectory(at: qaMode.root, withIntermediateDirectories: true)
            try? files.copyItem(at: source, to: copy)
        }
        return files.fileExists(atPath: copy.path) ? copy.path : saved
    }

    public func settingsStore() -> SettingsStore {
        SettingsStore(defaults: defaults, secrets: secrets)
    }

    /// Where Symphony hands the GitHub webhook secret off: its state root's file, or the fixtures' while they stand for
    /// Symphony (`APIFixtures`).
    public func webhookSecretHandOff(stateRoot: URL) -> URL {
        apiFixtures.map { $0.directory.appendingPathComponent(WebhookSecret.handOffFileName) } ?? WebhookSecret.handOffFile(stateRoot: stateRoot)
    }
}

/// A key-value store in a property list file, read on every lookup so separate instances agree.
public final class PropertyListFileStore: KeyValueStore {
    public let file: URL

    public init(file: URL) {
        self.file = file
    }

    public func object(forKey defaultName: String) -> Any? {
        load()[defaultName]
    }

    /// Stores `value`, or removes the key for nil. Like UserDefaults, a failed write is dropped.
    public func set(_ value: Any?, forKey defaultName: String) {
        var values = load()
        values[defaultName] = value
        try? save(values)
    }

    /// The stored values; empty when the file is missing or not a dictionary.
    func load() -> [String: Any] {
        guard let data = try? Data(contentsOf: file),
            let values = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return [:] }
        return values
    }

    private func save(_ values: [String: Any]) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try writeReplacing(
            file,
            with: PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0),
            permissions: 0o644
        )
    }
}

/// Secrets in a JSON file readable only by the user, one string per account.
public struct FileSecretStore: SecretStore {
    public let file: URL

    public init(file: URL) {
        self.file = file
    }

    public func value(forAccount account: String) throws -> String? {
        try load()[account]
    }

    public func setValue(_ value: String, forAccount account: String) throws {
        var values = try load()
        values[account] = value
        try save(values)
    }

    public func removeValue(forAccount account: String) throws {
        var values = try load()
        guard values.removeValue(forKey: account) != nil else { return }
        try save(values)
    }

    public func accounts() throws -> [String] {
        try load().keys.sorted()
    }

    /// The stored secrets; empty when the file doesn't exist yet. Throws when it can't be read or parsed.
    private func load() throws -> [String: String] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [:] }
        return try JSONDecoder().decode([String: String].self, from: Data(contentsOf: file))
    }

    /// Replaces every stored secret with `values`.
    func save(_ values: [String: String]) throws {
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        // Created 0600 before the secrets go in, so they are never readable by others.
        try writeReplacing(file, with: encoder.encode(values), permissions: 0o600)
    }
}

/// Launch at Login kept in a key-value store instead of macOS's login items, for QA mode.
public final class FileLoginItem: LoginItemService {
    public static let key = "launchAtLogin"

    private let defaults: KeyValueStore

    public init(defaults: KeyValueStore) {
        self.defaults = defaults
    }

    public var status: LoginItemStatus {
        defaults.object(forKey: Self.key) as? Bool == true ? .enabled : .notRegistered
    }

    public func register() throws {
        defaults.set(true, forKey: Self.key)
    }

    public func unregister() throws {
        defaults.set(false, forKey: Self.key)
    }
}

/// Writes `data` to a new file with `permissions` next to `file`, then renames it over `file`, so readers see the old
/// contents or the new ones, never part of a write.
func writeReplacing(_ file: URL, with data: Data, permissions: mode_t) throws {
    let temporary = file.deletingLastPathComponent().appendingPathComponent(".\(file.lastPathComponent).\(UUID())")
    let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, permissions)
    guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    do {
        try handle.write(contentsOf: data)
        try handle.close()
        guard rename(temporary.path, file.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    } catch {
        try? FileManager.default.removeItem(at: temporary)
        throw error
    }
}
