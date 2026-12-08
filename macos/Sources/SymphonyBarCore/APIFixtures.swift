import Foundation

/// Symphony's local API served from files, for QA mode with `SYMPHONY_BAR_QA_API_FIXTURES=<dir>`: each GET reads
/// `<dir>/<path>.json` (for example `api/v1/state.json`), or `<dir>/<path>.<query>.json` first for a GET with a query
/// (a filtered read); without one it answers `<path>.png` or `<path>.jpg` with its
/// image type (a screenshot's bytes), `<path>.txt` as plain text (a step's output), `<path>.410.json` with a 410 (a
/// file Symphony no longer keeps). A GET the directory has none of them for is answered from the shared base,
/// `_base` inside the QA host's copy of a fixture, else beside the fixtures, else the copy the QA build carries in its
/// bundle (`QAFixturesBase`, from `make qa-app`), with the same files: a fixture states only what
/// its story needs, and the base answers every other read the window makes, so each page draws as a real Symphony's
/// would. The base's Tickets list holds a row for each ticket file the fixture has (`api/v1/<identifier>.json`). A new
/// view's read is added to the base in the change that adds the view. A view's read neither holds, nested or not, is a fixture fault:
/// a 500 whose message names the read and the fixture, logged with it in the read log, never the 404 that draws
/// "Update Symphony" (a live Symphony's answer that it predates the read). The 404 stays for the live channel (so the
/// app reads after each state poll), the drain and health reads, and a page's own read of one ticket, repository, pull request or file; each POST is
/// appended to the request log as one JSON line and answered 200, with `<dir>/<path>.json` when there is one, or 409
/// with `<path>.409.json` when only that is there (Symphony refusing the move). A POST
/// whose answer changes from one request to the next reads `<path>.1.json` the first time, `<path>.2.json` the second,
/// and the last one there is after that (Setup's fix, Undo, fix again). A GET whose answer changes once a move was made
/// reads `<path>.after-<move>.json` once the request log holds a POST to `.../control/<move>` (a Question answered from
/// the ticket page: the Inbox, the ticket and its feed as Symphony serves them after `decide`), or
/// `<path>.after-<move>.<n>.json` after the `n`th such POST, when the same move changes it more than once (a view saved,
/// then renamed). A PUT is a move like a POST (a machine's VM settings). A DELETE is a move like a POST: logged with its method, answered 200, and its last path component is
/// the move (`DELETE .../control/view/view-a1` reads `<path>.after-view-a1.json`). `<dir>/github_webhook_secret` stands for the
/// webhook secret Symphony hands off (`WebhookSecret`), a made-up value. `<dir>/api/v1/state.late.json`
/// (`{"after": 30, "for": 60}`) makes Symphony slow to give its state (TP-1562): a state read that arrives between
/// `after` and `after + for` seconds from the fixtures' first answer is held until that window ends, while every other
/// read answers at once, so QA sees the Director keep its pages and then answer again. No request leaves the app, so
/// QA walks every view with fixed data and no Linear or model calls. Each GET is logged too, to the read log beside
/// the request log (`api-reads.jsonl`) with its time, path, query and status, so QA can judge which reads the app
/// made; the moves' log stays the one the after-fixtures read.
///
/// A fixture tells its story relative to the launch: `<dir>/clock.json` (`{"now": "2026-10-30T09:08:00Z"}`) names the
/// moment the story is told, and every ISO-8601 time in a JSON answer from that directory is served that far from the
/// launch, so a run that started eight minutes before the story's `now` reads as eight minutes old on any day. The base
/// reads its own `clock.json` the same way; a directory without one serves its times as written. The state read
/// carries the running app's own build (`appBuild`) in place of the one a fixture captured, so the status bar names the
/// build QA launched.
/// A fixture's `config/symphony.yml` is the one the Repos page reads while Settings names none, copied under the QA
/// root (`AppStores.reposConfigPath(saved:)`), so its repos show with no Settings save.
/// A per-ticket read neither the fixture nor the base holds a file for (`api/v1/tickets/<identifier>/decisions`) is
/// answered from the same path with the identifier written `_ticket` (`perTicketSegment`), the fixture's first, then
/// the base's: the base states a whole ticket's defaults once, for any identifier.
public struct APIFixtures: Equatable {
    /// The base URL requests are built on while fixtures answer. Never contacted: the transport answers by path.
    public static let baseURL = URL(string: "http://symphony-fixtures.invalid")!
    /// The control token control requests carry while fixtures answer.
    public static let token = "qa-fixtures"
    /// The request log's file name, under the QA root.
    public static let requestLogFileName = "api-requests.jsonl"
    /// The read log's file name, beside the request log: the GETs, which change no fixture's answer.
    public static let readLogFileName = "api-reads.jsonl"
    /// When the fixtures first answered in this process: a late state's window counts from it.
    public static let clockStart = Date()

    /// The window in which the state read is late, from `state.late.json` (TP-1562).
    public struct LateState: Decodable, Equatable {
        /// Seconds from the fixtures' first answer until the state read is late.
        public var after: TimeInterval
        /// Seconds the state read stays late.
        public var `for`: TimeInterval
    }

    public let directory: URL
    public let requestLog: URL
    /// The base the app carries itself (`make qa-app` copies `_base` into the bundle), the last place `base` looks:
    /// a QA host whose Symphony predates the driver's shipping of `_base` still answers every read.
    public let bundledBase: URL?

    /// The running app's build, which the state read carries in place of a fixture's captured one; nil drops it.
    public let appBuild: DiagnosticsPayload.Build?

    public init(
        directory: URL,
        requestLog: URL,
        bundledBase: URL? = APIFixtures.bundledBaseDirectory,
        appBuild: DiagnosticsPayload.Build? = APIFixtures.runningAppBuild
    ) {
        self.directory = directory.standardizedFileURL
        self.requestLog = requestLog
        self.bundledBase = bundledBase
        self.appBuild = appBuild
    }

    /// The running app's build: its bundle's version, nil outside a bundle that names one.
    public static var runningAppBuild: DiagnosticsPayload.Build? {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
            .flatMap { $0.isEmpty ? nil : DiagnosticsPayload.Build(version: $0, sha: nil) }
    }

    /// The read log beside `requestLog`.
    public var readLog: URL { Self.readLog(beside: requestLog) }

    /// The read log beside a request log.
    public static func readLog(beside requestLog: URL) -> URL {
        requestLog.deletingLastPathComponent().appendingPathComponent(readLogFileName)
    }

    /// Whether `method` is a move (a POST, PUT or DELETE), logged to the request log; anything else is a read.
    static func isMove(_ method: String) -> Bool {
        method == "POST" || method == "PUT" || method == "DELETE"
    }

    /// The fixture file for a request path such as `/api/v1/state`, nil for a path that would leave the directory.
    public func file(forPath path: String) -> URL? {
        let parts = path.split(separator: "/").map(String.init)
        guard !parts.isEmpty, !parts.contains(where: { $0 == ".." || $0 == "." }) else { return nil }
        return directory.appendingPathComponent(parts.joined(separator: "/") + ".json")
    }

    /// Answers `request` from the fixtures: a GET with its file, a POST by logging it. A directory's times read from
    /// `launch` (its `clock.json`), and the state read carries `appBuild`.
    public func answer(_ request: URLRequest, now: Date = Date(), launch: Date = APIFixtures.clockStart) -> (Data, HTTPURLResponse) {
        let (answered, response) = answerUnlogged(request, now: now, launch: launch)
        var data = answered
        if response.statusCode == 200, request.url?.path == SymphonyState.stateURL(base: Self.baseURL).path {
            data = withAppBuild(data)
        }
        if !Self.isMove(request.httpMethod?.uppercased() ?? "GET") {
            let fault = response.statusCode == Self.faultStatus
                ? Self.fault(path: request.url?.path ?? "/", fixture: directory.lastPathComponent) : nil
            Self.logRead(request, statusCode: response.statusCode, fault: fault, at: now, to: readLog)
        }
        return (data, response)
    }

    private func answerUnlogged(_ request: URLRequest, now: Date, launch: Date) -> (Data, HTTPURLResponse) {
        let url = request.url ?? Self.baseURL
        let file = file(forPath: url.path)
        let method = request.httpMethod?.uppercased() ?? "GET"
        let isPost = Self.isMove(method)
        if !isPost, let generated = homeQueue(url) { return (generated, response(url, statusCode: 200)) }
        let fixture = (isPost ? file.flatMap { try? Data(contentsOf: $0) } : file.flatMap { read(file: $0, query: url.query) })
            .map { shifted($0, launch: launch) }
        if isPost, let refusal = homeQueueFixture()?.refusal(path: url.path, body: Self.body(of: request), after: loggedMoves()) {
            Self.logMove(request, method: method, path: url.path, at: now, to: requestLog)
            let body: [String: Any] = ["error": ["code": "move_not_allowed", "message": refusal]]
            return ((try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])) ?? Data(), response(url, statusCode: 409))
        }
        if isPost {
            let answer = fixture ?? file.flatMap { sequenceFile(of: $0, request: postCount(url.path) + 1) }
                .flatMap { try? Data(contentsOf: $0) }.map { shifted($0, launch: launch) }
            Self.logMove(request, method: method, path: url.path, at: now, to: requestLog)
            if answer == nil, let refusal = file.flatMap(refusalFixture(of:)) {
                return (refusal, response(url, statusCode: 409))
            }
            return (answer ?? Data(#"{"ok":true}"#.utf8), response(url, statusCode: 200))
        }
        guard let fixture else {
            if let file, let other = otherFixture(of: file) {
                return (other.data, response(url, statusCode: other.statusCode, contentType: other.contentType))
            }
            if let base, let shared = base.file(forPath: url.path).flatMap({ base.read(file: $0, query: url.query) }).map({ base.shifted($0, launch: launch) }) {
                return (url.path == "/" + TicketsPayload.path ? withOwnTickets(shared, launch: launch) : shared, response(url, statusCode: 200))
            }
            if let perTicket = perTicketDefault(path: url.path, query: url.query, launch: launch) {
                return (perTicket, response(url, statusCode: 200))
            }
            if let fault = Self.fault(path: url.path, fixture: directory.lastPathComponent) {
                let body: [String: Any] = ["error": ["code": Self.faultCode, "message": fault]]
                return ((try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])) ?? Data(), response(url, statusCode: Self.faultStatus))
            }
            let body = #"{"error":{"code":"not_found","message":"No fixture for this path"}}"#
            return (Data(body.utf8), response(url, statusCode: 404))
        }
        return (fixture, response(url, statusCode: 200))
    }

    /// The GET answer for `file` (`<path>.json`): its after-move file, its query file, or the file itself.
    func read(file: URL, query: String?) -> Data? {
        afterFixture(of: file) ?? queryFixture(of: file, query: query) ?? (try? Data(contentsOf: file))
    }

    // MARK: - The shared base

    /// The name of the shared base's directory: `_base` beside the fixtures, or inside the QA host's copy of one.
    public static let baseDirectoryName = "_base"
    /// The status of a fixture fault: a view's read neither the fixture nor the base answers.
    static let faultStatus = 500
    /// The error code of a fixture fault's answer.
    static let faultCode = "fixture_missing"

    /// The name of the base's copy in the app's bundle, under `Contents/Resources` (`make qa-app`).
    public static let bundledBaseName = "QAFixturesBase"
    /// The base's copy in the running app's bundle, nil outside a bundle.
    public static var bundledBaseDirectory: URL? {
        Bundle.main.resourceURL?.appendingPathComponent(bundledBaseName, isDirectory: true)
    }

    /// The shared base the fixtures fall back to for a GET they have no file for: `_base` inside the directory (the
    /// copy the QA driver ships), else `_base` beside it (the checkout), else the copy the app carries
    /// (`bundledBase`). Nil without one, and for the base itself.
    public var base: APIFixtures? {
        guard directory.lastPathComponent != Self.baseDirectoryName else { return nil }
        let candidates = [
            directory.appendingPathComponent(Self.baseDirectoryName, isDirectory: true),
            directory.deletingLastPathComponent().appendingPathComponent(Self.baseDirectoryName, isDirectory: true),
        ] + (bundledBase.map { [$0] } ?? [])
        return candidates.first { url in
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
        }
        .map { APIFixtures(directory: $0, requestLog: requestLog, bundledBase: nil) }
    }

    /// The reads under `api/v1` whose 404 stays one: the status machine's (the live channel, the drain, health), and
    /// the families of a page's own read of one ticket, repository, pull request or file, whose 404 says it is unknown.
    static let ownReadRoots: Set<String> = [
        String(EventStream.path.dropFirst("api/v1/".count)), "drain", "health", "artifacts", "issues", "pull_requests", "repos", "control",
    ]

    /// Why a GET of `path` that neither the fixture nor the base answers is the fixture's fault, naming the read and
    /// the fixture: any view's read under `api/v1`, nested ones (`api/v1/audit/verify`) too. Nil for a 404 that stays
    /// one: a read of `ownReadRoots`, and any read that names a ticket (`api/v1/SHOP-410`).
    static func fault(path: String, fixture: String) -> String? {
        let parts = path.split(separator: "/").map(String.init)
        guard parts.count >= 3, parts[0] == "api", parts[1] == "v1",
              !ownReadRoots.contains(parts[2]),
              !parts.dropFirst(2).contains(where: isIdentifier)
        else { return nil }
        return "The fixture \(fixture) has no answer for GET \(path), and the shared base (\(baseDirectoryName)) has none either."
    }

    /// Whether `name` reads as a ticket identifier, such as `SHOP-410`.
    static func isIdentifier(_ name: String) -> Bool {
        name.range(of: #"^[A-Za-z][A-Za-z0-9]*-[0-9]+$"#, options: .regularExpression) != nil
    }

    /// The base's Tickets answer with the fixture's own tickets added: one row for each ticket file the fixture holds
    /// (`api/v1/<identifier>.json`), so a ticket whose page the fixture shows is on its Tickets list.
    func withOwnTickets(_ data: Data, launch: Date = APIFixtures.clockStart) -> Data {
        guard var root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return data }
        let rows = (root["tickets"] as? [[String: Any]] ?? []) + ownTicketRows(launch: launch)
        root["tickets"] = rows
        root["count"] = rows.count
        return (try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])) ?? data
    }

    /// A Tickets row for each ticket file in the fixture, by identifier: its title and phase from the ticket's read,
    /// else from the fixture's state; its situation, since when and link as the state's Tickets list reads them, so
    /// the row says what the ticket's details say.
    func ownTicketRows(launch: Date = APIFixtures.clockStart) -> [[String: Any]] {
        let folder = directory.appendingPathComponent("api/v1", isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        let stateData = (try? Data(contentsOf: folder.appendingPathComponent("state.json"))).map { shifted($0, launch: launch) }
        let state = stateData.flatMap { try? JSONSerialization.jsonObject(with: $0) }
        let list = stateData.flatMap(OverviewState.decode).map { TicketList(state: $0, now: Date()) }
        return names.filter { $0.hasSuffix(".json") && Self.isIdentifier(String($0.dropLast(5))) }.sorted().compactMap { name -> [String: Any]? in
            guard let data = (try? Data(contentsOf: folder.appendingPathComponent(name))).map({ shifted($0, launch: launch) }),
                  let issue = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            else { return nil }
            let identifier = issue["issue_identifier"] as? String ?? String(name.dropLast(5))
            let parts = ["ticket", "running", "tracked", "retry", "watching"].compactMap { issue[$0] as? [String: Any] }
                + Self.entries(in: state, identifier: identifier)
            var row: [String: Any] = ["identifier": identifier]
            row["issue_id"] = issue["issue_id"] as? String
            row["repo"] = issue["repo_key"] as? String ?? parts.lazy.compactMap { $0["repo_key"] as? String }.first
            row["title"] = parts.lazy.compactMap { $0["title"] as? String }.first
            row["phase"] = parts.lazy.compactMap { ($0["phase"] ?? $0["state"]) as? String }.first
            if let tracked = list?.row(identifier) {
                row["situation"] = tracked.line.kind.apiKind
                row["situation_since"] = (tracked.line.since ?? tracked.since).map { ISO8601DateFormatter().string(from: $0) }
                row["url"] = tracked.url?.absoluteString
            }
            return row
        }
    }

    // MARK: - Times told from the launch, the app's build and per-ticket defaults

    /// The `symphony.yml` a fixture carries for the pages that read it (`<dir>/config/symphony.yml`), such as Repos.
    public static let configFilePath = "config/symphony.yml"

    /// The fixture's own `symphony.yml`, nil when it carries none.
    public var configFile: URL? {
        let file = directory.appendingPathComponent(Self.configFilePath)
        return FileManager.default.fileExists(atPath: file.path) ? file : nil
    }

    /// The file at a directory's root naming the moment its story is told: `{"now": "<ISO-8601 time>"}`.
    public static let clockFileName = "clock.json"
    /// The path segment that stands for any ticket identifier in a per-ticket default (`api/v1/tickets/_ticket/...`).
    public static let perTicketSegment = "_ticket"

    private static let timePattern = try! NSRegularExpression(pattern: #""([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2})(\.[0-9]+)?Z""#)

    /// The moment the directory's story is told, from its `clock.json`; nil without one.
    public var storyNow: Date? {
        struct Clock: Decodable { let now: String }
        return (try? Data(contentsOf: directory.appendingPathComponent(Self.clockFileName)))
            .flatMap { try? JSONDecoder().decode(Clock.self, from: $0) }
            .flatMap { ISO8601DateFormatter().date(from: $0.now) }
    }

    /// `data`, an answer from this directory, with each ISO-8601 time moved by as much as the launch is after the
    /// story's `now`, to the whole second, keeping its fraction; `data` as it was without a clock.
    func shifted(_ data: Data, launch: Date) -> Data {
        guard let storyNow, let text = String(data: data, encoding: .utf8) else { return data }
        let offset = launch.timeIntervalSince(storyNow).rounded()
        let formatter = ISO8601DateFormatter()
        var moved = text
        for match in Self.timePattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let whole = Range(match.range, in: moved), let seconds = Range(match.range(at: 1), in: moved),
                  let time = formatter.date(from: String(moved[seconds]) + "Z")
            else { continue }
            let fraction = Range(match.range(at: 2), in: moved).map { String(moved[$0]) } ?? ""
            let served = formatter.string(from: time.addingTimeInterval(offset)).dropLast()
            moved.replaceSubrange(whole, with: "\"\(served)\(fraction)Z\"")
        }
        return Data(moved.utf8)
    }

    /// The state answer `data` with the running app's build in place of the one it carries, without one when the app
    /// names none; `data` as it was when it isn't a JSON object, or carries no build for an app that names none.
    func withAppBuild(_ data: Data) -> Data {
        guard var root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              appBuild != nil || root["build"] != nil
        else { return data }
        if let appBuild {
            var build: [String: Any] = [:]
            build["version"] = appBuild.version
            build["sha"] = appBuild.sha
            root["build"] = build
        } else {
            root["build"] = nil
        }
        return (try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])) ?? data
    }

    /// The per-ticket default for a GET of `path`, a read that names a ticket (`api/v1/tickets/SHOP-410/decisions`):
    /// the same path with each identifier written `perTicketSegment`, from the fixture, else from the base. Nil for a
    /// path that names no ticket, or when neither holds a default.
    func perTicketDefault(path: String, query: String?, launch: Date) -> Data? {
        let parts = path.split(separator: "/").map(String.init)
        guard parts.contains(where: Self.isIdentifier) else { return nil }
        let general = "/" + parts.map { Self.isIdentifier($0) ? Self.perTicketSegment : $0 }.joined(separator: "/")
        return ([self] + (base.map { [$0] } ?? [])).lazy.compactMap { fixtures in
            fixtures.file(forPath: general).flatMap { fixtures.read(file: $0, query: query) }.map { fixtures.shifted($0, launch: launch) }
        }.first
    }

    /// Every object in `json` that names the ticket `identifier` (`identifier` or `issue_identifier`).
    static func entries(in json: Any?, identifier: String) -> [[String: Any]] {
        switch json {
        case let object as [String: Any]:
            let own = (object["identifier"] as? String ?? object["issue_identifier"] as? String) == identifier ? [object] : []
            return own + object.keys.sorted().flatMap { entries(in: object[$0], identifier: identifier) }
        case let list as [Any]:
            return list.flatMap { entries(in: $0, identifier: identifier) }
        default:
            return []
        }
    }

    /// The Home read from a generated queue (`HomeQueueFixture`) for a GET of `api/v1/home` when the directory holds
    /// `api/v1/home.queue.json`; nil otherwise.
    func homeQueue(_ url: URL) -> Data? {
        guard url.path == "/" + HomeRead.path, let fixture = homeQueueFixture() else { return nil }
        let views = try? Data(contentsOf: homeQueueFile.deletingLastPathComponent().appendingPathComponent("views.json"))
        return fixture.answer(query: url.query, views: views, slotCount: lastSlotCount(), moves: loggedMoves())
    }

    /// `api/v1/home.queue.json` in the directory.
    var homeQueueFile: URL {
        directory.appendingPathComponent(HomeRead.path).deletingLastPathComponent().appendingPathComponent(HomeQueueFixture.fileName)
    }

    /// The generated queue the directory holds, nil without one.
    func homeQueueFixture() -> HomeQueueFixture? {
        (try? Data(contentsOf: homeQueueFile)).flatMap(HomeQueueFixture.init)
    }

    /// Each POST the request log holds, oldest first, with its body.
    func loggedMoves() -> [HomeQueueFixture.Move] {
        guard let text = try? String(contentsOf: requestLog, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { line in
            guard let entry = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  let path = entry["path"] as? String
            else { return nil }
            return HomeQueueFixture.Move(path: path, body: entry["body"] as? [String: Any] ?? [:])
        }
    }

    /// The JSON object `request` carries, nil without one.
    static func body(of request: URLRequest) -> [String: Any]? {
        request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    /// The count the last `POST /api/v1/control/slots` in the request log set, nil before one.
    func lastSlotCount() -> Int? {
        guard let text = try? String(contentsOf: requestLog, encoding: .utf8) else { return nil }
        return text.split(separator: "\n").compactMap { line -> Int? in
            guard let entry = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  entry["path"] as? String == "/" + ControlAction.slots(1).path
            else { return nil }
            return (entry["body"] as? [String: Any])?["count"] as? Int
        }.last
    }

    /// The GET answer `<path>.png`, `<path>.jpg`, `<path>.txt` or `<path>.410.json` gives next to `file` (`<path>.json`).
    func otherFixture(of file: URL) -> (data: Data, statusCode: Int, contentType: String)? {
        let stem = file.deletingPathExtension()
        let candidates = [
            (stem.appendingPathExtension("png"), 200, "image/png"),
            (stem.appendingPathExtension("jpg"), 200, "image/jpeg"),
            (stem.appendingPathExtension("txt"), 200, "text/plain; charset=utf-8"),
            (stem.appendingPathExtension("410").appendingPathExtension("json"), 410, "application/json"),
        ]
        for (url, statusCode, contentType) in candidates {
            if let data = try? Data(contentsOf: url) { return (data, statusCode, contentType) }
        }
        return nil
    }

    /// The GET answer `<path>.<query>.json` gives next to `file` (`<path>.json`) for a request with `query`, the query
    /// as the app wrote it (`api/v1/events.epic=TP-1381&limit=200&notable=true.json`): a read whose filters change its
    /// answer. Nil without a query, or a query that would leave the directory.
    func queryFixture(of file: URL, query: String?) -> Data? {
        guard let query, !query.isEmpty, !query.contains("/") else { return nil }
        let stem = file.deletingPathExtension()
        return try? Data(contentsOf: stem.deletingLastPathComponent().appendingPathComponent("\(stem.lastPathComponent).\(query).json"))
    }

    /// The GET answer `<path>.after-<move>.json` gives next to `file` (`<path>.json`) once the request log holds a POST
    /// whose path ends in `<move>`; the newest such POST wins.
    func afterFixture(of file: URL) -> Data? {
        let stem = file.deletingPathExtension()
        let moves = postedMoves()
        for (index, move) in moves.enumerated().reversed() {
            let after = stem.appendingPathExtension("after-\(move)")
            let number = moves[...index].filter { $0 == move }.count
            if let data = try? Data(contentsOf: after.appendingPathExtension("\(number)").appendingPathExtension("json")) { return data }
            if let data = try? Data(contentsOf: after.appendingPathExtension("json")) { return data }
        }
        return nil
    }

    /// The last path component of each POST the request log holds that Symphony took, oldest first: a POST the
    /// fixtures refuse (only `<path>.409.json` there) changed nothing.
    func postedMoves() -> [String] {
        postedPaths().filter { !refuses($0) }.compactMap { $0.split(separator: "/").last.map(String.init) }
    }

    /// Whether a POST to `path` is answered with its refusal.
    private func refuses(_ path: String) -> Bool {
        guard let file = file(forPath: path) else { return false }
        return !FileManager.default.fileExists(atPath: file.path) && refusalFixture(of: file) != nil
    }

    /// The POST answer `<path>.409.json` gives next to `file` (`<path>.json`): Symphony's refusal of the move.
    func refusalFixture(of file: URL) -> Data? {
        try? Data(contentsOf: file.deletingPathExtension().appendingPathExtension("409").appendingPathExtension("json"))
    }

    /// A transport for `ControlAPI`, `ReposAPI` and the window's client that answers from the fixtures, holding a
    /// late state read until its window ends.
    public var transport: ControlAPI.Transport {
        let start = Self.clockStart
        return { request in
            let wait = hold(request, now: Date(), since: start)
            if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
            let (data, response) = answer(request, launch: start)
            return (data, response)
        }
    }

    /// The late state the fixtures give, nil without `api/v1/state.late.json`.
    public var lateState: LateState? {
        guard let file = file(forPath: SymphonyState.stateURL(base: Self.baseURL).path) else { return nil }
        let late = file.deletingPathExtension().appendingPathExtension("late").appendingPathExtension("json")
        return (try? Data(contentsOf: late)).flatMap { try? JSONDecoder().decode(LateState.self, from: $0) }
    }

    /// Seconds to hold `request` before it is answered: until the late state's window ends for a state read that
    /// arrives inside it, `start` seconds being the fixtures' first answer; 0 for every other read.
    public func hold(_ request: URLRequest, now: Date, since start: Date) -> TimeInterval {
        guard let late = lateState, (request.httpMethod?.uppercased() ?? "GET") == "GET",
            request.url?.path == SymphonyState.stateURL(base: Self.baseURL).path
        else { return 0 }
        let elapsed = now.timeIntervalSince(start)
        guard elapsed >= late.after, elapsed < late.after + late.for else { return 0 }
        return late.after + late.for - elapsed
    }

    /// `<path>.<number>.json` next to `file` (`<path>.json`), or the highest-numbered one there is below it; nil when
    /// there is none.
    func sequenceFile(of file: URL, request number: Int) -> URL? {
        let stem = file.deletingPathExtension()
        let manager = FileManager.default
        for candidate in stride(from: number, through: 1, by: -1) {
            let url = stem.appendingPathExtension("\(candidate)").appendingPathExtension("json")
            if manager.fileExists(atPath: url.path) { return url }
        }
        return nil
    }

    /// The POSTs to `path` the request log holds.
    func postCount(_ path: String) -> Int {
        postedPaths().filter { $0 == path }.count
    }

    /// The path of each POST the request log holds, oldest first.
    private func postedPaths() -> [String] {
        guard let text = try? String(contentsOf: requestLog, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { line in
            (try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])?["path"] as? String
        }
    }

    private func response(_ url: URL, statusCode: Int, contentType: String = "application/json") -> HTTPURLResponse {
        // HTTPURLResponse's initializer only fails for a malformed HTTP version.
        HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": contentType]
        )!
    }

    /// A transport that sends each request with `transport` and logs it as the fixtures do: a move to `requestLog`
    /// with its body, a read to the read log beside it with its status. For the live Symphony QA talks to, so a pass
    /// sees the same logs with either.
    public static func logging(_ transport: @escaping ControlAPI.Transport, requestLog: URL, now: @escaping () -> Date = Date.init) -> ControlAPI.Transport {
        { request in
            let method = request.httpMethod?.uppercased() ?? "GET"
            let path = request.url?.path ?? "/"
            if isMove(method) {
                logMove(request, method: method, path: path, at: now(), to: requestLog)
                return try await transport(request)
            }
            do {
                let (data, response) = try await transport(request)
                logRead(request, statusCode: (response as? HTTPURLResponse)?.statusCode, at: now(), to: readLog(beside: requestLog))
                return (data, response)
            } catch {
                logRead(request, statusCode: nil, at: now(), to: readLog(beside: requestLog))
                throw error
            }
        }
    }

    /// Appends `{"at", "method", "path", "body"}` to the request log, creating it if needed.
    static func logMove(_ request: URLRequest, method: String, path: String, at date: Date, to log: URL) {
        var entry: [String: Any] = [
            "at": ISO8601DateFormatter().string(from: date),
            "method": method,
            "path": path,
        ]
        if let body = request.httpBody, let json = try? JSONSerialization.jsonObject(with: body) {
            entry["body"] = json
        }
        append(entry, to: log)
    }

    /// Appends `{"at", "method", "path", "query", "status", "fault"}` to the read log, creating it if needed: no query
    /// without one, no status for a read that got no answer, and a fault only for a read the fixtures lack.
    static func logRead(_ request: URLRequest, statusCode: Int?, fault: String? = nil, at date: Date, to log: URL) {
        var entry: [String: Any] = [
            "at": ISO8601DateFormatter().string(from: date),
            "method": request.httpMethod?.uppercased() ?? "GET",
            "path": request.url?.path ?? "/",
        ]
        if let query = request.url?.query, !query.isEmpty { entry["query"] = query }
        if let statusCode { entry["status"] = statusCode }
        if let fault { entry["fault"] = fault }
        append(entry, to: log)
    }

    private static func append(_ entry: [String: Any], to log: URL) {
        guard var line = try? JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys, .withoutEscapingSlashes]) else { return }
        line.append(0x0A)
        let manager = FileManager.default
        try? manager.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !manager.fileExists(atPath: log.path) {
            manager.createFile(atPath: log.path, contents: nil)
        }
        guard let handle = try? FileHandle(forWritingTo: log) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: line)
    }
}
