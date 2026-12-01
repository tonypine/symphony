import Foundation

/// Sends an HTTP request to Linear; `URLSessionLinearTransport` in the app, a stub in tests.
public protocol LinearTransport {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

/// Sends Linear requests with a session that keeps no cache or cookies, so nothing about the key is stored.
public struct URLSessionLinearTransport: LinearTransport {
    private let session: URLSession

    public init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: configuration)
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, http)
    }
}

/// A Linear request the app sent itself, as it reports it to Symphony's audit log (`POST /api/v1/control/audit/linear`):
/// the operation's name, whether it reads or writes, its outcome, its HTTP status and how long it took. Names only:
/// never the key, the variables or the answer.
public struct LinearRequestReport: Equatable {
    public var operation: String
    public var access: String
    public var outcome: String
    public var durationMs: Int
    public var status: Int?

    public init(operation: String, access: String = "read", outcome: String, durationMs: Int, status: Int?) {
        self.operation = operation
        self.access = access
        self.outcome = outcome
        self.durationMs = durationMs
        self.status = status
    }

    var body: [String: Any] {
        var body: [String: Any] = ["operation": operation, "access": access, "outcome": outcome, "duration_ms": durationMs]
        if let status { body["status"] = status }
        return body
    }

    /// The outcome of a request: `ok`, `rate_limited` when Linear said so, `error` otherwise.
    static func outcome<Payload>(_ result: Result<Payload, LinearFailure>) -> String {
        switch result {
        case .success: "ok"
        case .failure(.rateLimited): "rate_limited"
        case .failure: "error"
        }
    }

    /// The name a GraphQL document gives its operation (`query SymphonyBarProjects(...)`), `unnamed` without one.
    static func operationName(_ query: String) -> String {
        let words = query.split(whereSeparator: { $0.isWhitespace || $0 == "(" || $0 == "{" })
        guard words.count > 1, words[0] == "query" || words[0] == "mutation" else { return "unnamed" }
        return String(words[1])
    }
}

/// A Linear project a repo's route can name.
public struct LinearProject: Equatable, Identifiable {
    public var id: String
    public var name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

/// A Linear team a project belongs to; its `key` is what `route.team` names.
public struct LinearTeam: Equatable, Identifiable {
    public var id: String
    public var key: String?

    public init(id: String, key: String? = nil) {
        self.id = id
        self.key = key
    }
}

/// What the Add Repo sheet reads for a picked project: its teams and the labels its issues can carry.
public struct LinearProjectScope: Equatable {
    public var teams: [LinearTeam]
    public var labels: [LinearLabel]

    public init(teams: [LinearTeam] = [], labels: [LinearLabel] = []) {
        self.teams = teams
        self.labels = labels
    }

    /// The key Add Repo writes as `route.team`: the project's one team, nil when it has none or several.
    public var teamKey: String? {
        guard teams.count == 1, let key = teams[0].key?.trimmingWhitespace(), !key.isEmpty else { return nil }
        return key
    }
}

/// A Linear issue label a repo's route can require. Group labels are left out: an issue can't carry them.
public struct LinearLabel: Equatable, Identifiable {
    public var id: String
    public var name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }

    /// The labels' names, each once (a workspace label and a team label can share one), sorted.
    public static func names(_ labels: [LinearLabel]) -> [String] {
        Set(labels.map(\.name)).sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }
}

/// Why a Linear call failed, as shown in the Add Repo sheet. Never holds the key.
public struct LinearFailure: Error, Equatable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public static let missingKey = LinearFailure("LINEAR_API_KEY isn't set. Add it in Settings to list Linear projects.")
    public static let unreachable = LinearFailure("Couldn't reach Linear. Check the network connection.")
    public static let rejectedKey = LinearFailure("Linear rejected LINEAR_API_KEY. Check the key in Settings.")
    public static let rateLimited = LinearFailure("Linear's rate limit is reached; try again in a minute.")
    public static let unreadable = LinearFailure("Linear's answer couldn't be read.")
    /// Linear turns down a query whose complexity is over its limit; the picker's queries are kept under it.
    public static let tooComplex = LinearFailure(
        "Linear turned the request down as too large to answer at once. Retry, and report it if it keeps happening."
    )

    public static func httpStatus(_ status: Int) -> LinearFailure {
        LinearFailure("Linear answered with HTTP \(status).")
    }

    public static func graphQL(_ message: String) -> LinearFailure {
        LinearFailure("Linear reported an error: \(message)")
    }
}

/// Lists the projects of the Linear workspace an API key belongs to, and the labels of one of them, through Linear's
/// GraphQL API. Each query reads one connection, with small pages and only the fields the Add Repo sheet shows, so it
/// stays far below Linear's query complexity limit: a connection multiplies the cost of what it holds by its page size.
public struct LinearClient {
    public static let endpoint = URL(string: "https://api.linear.app/graphql")!
    public static let timeout: TimeInterval = 20
    /// Items asked for per page.
    static let pageSize = 50
    /// Most pages read per list, so a huge workspace can't keep the sheet loading for long.
    static let maxPages = 20

    static let projectsQuery = """
        query SymphonyBarProjects($first: Int!, $after: String) {
          projects(first: $first, after: $after) {
            nodes { id name }
            pageInfo { hasNextPage endCursor }
          }
        }
        """

    static let projectTeamsQuery = """
        query SymphonyBarProjectTeams($projectId: String!, $first: Int!, $after: String) {
          project(id: $projectId) {
            teams(first: $first, after: $after) {
              nodes { id key }
              pageInfo { hasNextPage endCursor }
            }
          }
        }
        """

    /// Labels matching `filter`, every label without one.
    static let labelsQuery = """
        query SymphonyBarLabels($filter: IssueLabelFilter, $first: Int!, $after: String) {
          issueLabels(filter: $filter, first: $first, after: $after) {
            nodes { id name isGroup }
            pageInfo { hasNextPage endCursor }
          }
        }
        """

    private let apiKey: String
    private let transport: LinearTransport
    private let endpoint: URL
    /// Told about each request sent, so Symphony's audit log holds the requests the app makes to Linear itself.
    private let report: (LinearRequestReport) -> Void

    public init(
        apiKey: String,
        transport: LinearTransport = URLSessionLinearTransport(),
        endpoint: URL = LinearClient.endpoint,
        report: @escaping (LinearRequestReport) -> Void = { _ in }
    ) {
        self.apiKey = apiKey.trimmingWhitespace()
        self.transport = transport
        self.endpoint = endpoint
        self.report = report
    }

    /// The workspace's projects, sorted by name.
    public func projects() async -> Result<[LinearProject], LinearFailure> {
        await fetchAll(Self.projectsQuery, as: ProjectsData.self) { $0.projects }.map { nodes in
            nodes
                .map { LinearProject(id: $0.id, name: $0.name) }
                .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        }
    }

    /// The labels an issue in the project can carry: workspace labels and its teams' labels, sorted by name; every label
    /// of the workspace without a project.
    public func labels(forProject projectID: String?) async -> Result<[LinearLabel], LinearFailure> {
        await scope(forProject: projectID).map(\.labels)
    }

    /// The project's teams and the labels an issue in it can carry; without a project, no team and every label of the
    /// workspace. Reads the project's teams first, then the labels, so neither request nests one connection in another.
    public func scope(forProject projectID: String?) async -> Result<LinearProjectScope, LinearFailure> {
        var variables: [String: Any] = [:]
        var teams: [LinearTeam] = []
        if let projectID {
            switch await fetchAll(Self.projectTeamsQuery, variables: ["projectId": projectID], as: ProjectTeamsData.self, connection: {
                $0.project?.teams
            }) {
            case let .success(nodes):
                teams = nodes.map { LinearTeam(id: $0.id, key: $0.key) }
                variables["filter"] = ["or": [["team": ["null": true]], ["team": ["id": ["in": teams.map(\.id)]]]]]
            case let .failure(failure):
                return .failure(failure)
            }
        }
        return await fetchAll(Self.labelsQuery, variables: variables, as: LabelsData.self) {
            $0.issueLabels
        }.map { nodes in
            let plain = nodes.filter { !($0.isGroup ?? false) }
            let unsorted: [LinearLabel] = plain.map { LinearLabel(id: $0.id, name: $0.name) }
            let labels = unsorted.sorted { (a: LinearLabel, b: LinearLabel) -> Bool in
                a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
            }
            return LinearProjectScope(teams: teams, labels: labels)
        }
    }

    /// A GraphQL POST with the key as Linear expects a personal API key: bare, without `Bearer`.
    public func request(query: String, variables extra: [String: Any] = [:], after cursor: String?) -> URLRequest {
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: Self.timeout)
        request.httpMethod = "POST"
        request.setValue(apiKey, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        var variables = extra
        variables["first"] = Self.pageSize
        if let cursor { variables["after"] = cursor }
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["query": query, "variables": variables], options: [.sortedKeys])
        return request
    }

    /// Reads every page of one connection, up to `maxPages`.
    private func fetchAll<Payload: Decodable, Node: Decodable>(
        _ query: String,
        variables: [String: Any] = [:],
        as type: Payload.Type,
        connection: (Payload) -> Connection<Node>?
    ) async -> Result<[Node], LinearFailure> {
        guard !apiKey.isEmpty else { return .failure(.missingKey) }
        var nodes: [Node] = []
        var cursor: String?
        for _ in 0..<Self.maxPages {
            let page: Connection<Node>
            switch await fetch(request(query: query, variables: variables, after: cursor), operation: LinearRequestReport.operationName(query), as: type) {
            case let .success(data):
                guard let found = connection(data) else { return .failure(.unreadable) }
                page = found
            case let .failure(failure):
                return .failure(failure)
            }
            nodes += page.nodes
            guard page.pageInfo?.hasNextPage == true, let next = page.pageInfo?.endCursor else { break }
            cursor = next
        }
        return .success(nodes)
    }

    /// Sends one request and reports it (`report`), whatever its outcome.
    private func fetch<Payload: Decodable>(_ request: URLRequest, operation: String, as type: Payload.Type) async -> Result<Payload, LinearFailure> {
        let started = Date()
        let sent = try? await transport.send(request)
        let result: Result<Payload, LinearFailure> = sent.map { Self.parse($0.0, statusCode: $0.1.statusCode, as: type) } ?? .failure(.unreachable)
        report(LinearRequestReport(
            operation: operation,
            outcome: LinearRequestReport.outcome(result),
            durationMs: max(0, Int(Date().timeIntervalSince(started) * 1000)),
            status: sent?.1.statusCode
        ))
        return result
    }

    /// Turns a GraphQL response into its data or the failure it reports. Linear answers a bad key and the rate limit
    /// with GraphQL errors as well as an HTTP status, so both are read. Another error shows Linear's message for people
    /// when it gives one, rather than the raw GraphQL one.
    static func parse<Payload: Decodable>(_ body: Data, statusCode: Int, as type: Payload.Type) -> Result<Payload, LinearFailure> {
        let payload = try? JSONDecoder().decode(Response<Payload>.self, from: body)
        let errors = payload?.errors ?? []
        let codes = errors.compactMap { $0.extensions?.code?.uppercased() }
        if statusCode == 401 || statusCode == 403 || codes.contains("AUTHENTICATION_ERROR") { return .failure(.rejectedKey) }
        if statusCode == 429 || codes.contains("RATELIMITED") { return .failure(.rateLimited) }
        if errors.contains(where: \.isTooComplex) { return .failure(.tooComplex) }
        if let error = errors.first {
            return .failure(.graphQL(error.extensions?.userPresentableMessage ?? error.message ?? "unknown error"))
        }
        guard statusCode == 200 else { return .failure(.httpStatus(statusCode)) }
        guard let data = payload?.data else { return .failure(.unreadable) }
        return .success(data)
    }

    // MARK: Payloads

    private struct Response<Payload: Decodable>: Decodable {
        let data: Payload?
        let errors: [GraphQLError]?
    }

    private struct GraphQLError: Decodable {
        struct Extensions: Decodable {
            let code: String?
            let userPresentableMessage: String?
        }

        let message: String?
        let extensions: Extensions?

        /// Linear's answer to a query over its complexity limit, such as "Query too complex".
        var isTooComplex: Bool {
            [message, extensions?.userPresentableMessage, extensions?.code]
                .compactMap { $0?.lowercased() }
                .contains { $0.contains("complex") }
        }
    }

    struct Connection<Node: Decodable>: Decodable {
        struct PageInfo: Decodable {
            let hasNextPage: Bool?
            let endCursor: String?
        }

        let nodes: [Node]
        let pageInfo: PageInfo?
    }

    struct ProjectsData: Decodable {
        struct Project: Decodable {
            let id: String
            let name: String
        }

        let projects: Connection<Project>?
    }

    struct ProjectTeamsData: Decodable {
        struct Project: Decodable {
            let teams: Connection<Team>?
        }

        struct Team: Decodable {
            let id: String
            let key: String?
        }

        let project: Project?
    }

    struct LabelsData: Decodable {
        struct Label: Decodable {
            let id: String
            let name: String
            let isGroup: Bool?
        }

        let issueLabels: Connection<Label>?
    }
}
