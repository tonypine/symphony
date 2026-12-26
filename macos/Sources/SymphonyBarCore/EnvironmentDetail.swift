import Foundation

// One environment read in full (`GET /api/v1/infrastructure/environments/:id`): the versions of its repository with
// what each is here, what each of its services uses, and its variables.

/// A version of the repository: a commit of its main branch, and where it stands in this environment.
public struct EnvironmentVersion: Equatable, Identifiable {
    /// Whether the version's images are in the registry; `unknown` while nobody has answered.
    public enum Images: String, Equatable {
        case published, none, unknown
    }

    public enum State: String, Equatable {
        case live, deploying, failed
        case rollingBack = "rolling_back"
    }

    public enum Action: String, Equatable {
        case deploy
        case rollBack = "roll_back"
    }

    /// Where it stands: here first, else what GitHub built of it.
    public enum Status: String, Equatable {
        case live, deploying, published, building, reading, unknown
        case rollingBack = "rolling_back"
        case deployFailed = "deploy_failed"
        case buildFailed = "build_failed"
        case buildCancelled = "build_cancelled"
        /// Its build passed, and the registry lacks an image of it.
        case notPublished = "not_published"
        /// GitHub lists no build of it.
        case neverBuilt = "never_built"
        case nothingToDeploy = "nothing_to_deploy"
    }

    /// The workflow run that builds its images, or that stopped before it did.
    public struct Build: Equatable {
        public var workflow: String?
        /// The checks that failed, as GitHub names them.
        public var checks: [String]
        public var url: URL?
        public var startedAt: Date?
        public var finishedAt: Date?
        /// Why it was not run again when that was last asked, in Symphony's words with GitHub's.
        public var refusal: String?

        public init(
            workflow: String? = nil, checks: [String] = [], url: URL? = nil, startedAt: Date? = nil, finishedAt: Date? = nil, refusal: String? = nil
        ) {
            self.workflow = workflow
            self.checks = checks
            self.url = url
            self.startedAt = startedAt
            self.finishedAt = finishedAt
            self.refusal = refusal
        }
    }

    public var id: String { commit }
    public var commit: String
    public var title: String
    public var committedAt: Date?
    /// The files of the migrations it adds.
    public var migrations: [String]
    public var images: Images
    /// Of one that ran here, the services switched on since whose images are not published: it ran without them.
    public var unpublished: [String]
    /// It was live here before.
    public var ran: Bool
    /// The newest one that can be deployed.
    public var latest: Bool
    public var state: State?
    public var status: Status
    public var build: Build?
    /// What failed of its build can be run again.
    public var rerun: Bool
    /// What can be done with it now.
    public var action: Action?

    public init(
        commit: String, title: String, committedAt: Date? = nil, migrations: [String] = [], images: Images = .published, unpublished: [String] = [],
        ran: Bool = false, latest: Bool = false, state: State? = nil, status: Status = .published, build: Build? = nil, rerun: Bool = false, action: Action? = nil
    ) {
        self.commit = commit
        self.title = title
        self.committedAt = committedAt
        self.migrations = migrations
        self.images = images
        self.unpublished = unpublished
        self.ran = ran
        self.latest = latest
        self.state = state
        self.status = status
        self.build = build
        self.rerun = rerun
        self.action = action
    }

    /// "c749c2d".
    public static func shortHash(_ commit: String) -> String { String(commit.prefix(7)) }
}

/// What a service used over the last day: its value now, nil while its host is silent, its highest with when, and the day's line.
public struct ServiceUsage: Equatable {
    public struct Point: Equatable {
        public var at: Date
        public var value: Double

        public init(at: Date, value: Double) {
            self.at = at
            self.value = value
        }
    }

    public var now: Double?
    public var highest: Double
    public var highestAt: Date?
    public var points: [Point]

    public init(now: Double?, highest: Double, highestAt: Date? = nil, points: [Point] = []) {
        self.now = now
        self.highest = highest
        self.highestAt = highestAt
        self.points = points
    }

    /// The day's line as points of a drawing one unit wide, the last 24 hours up to `end`, and as high as `top`: 0 is the
    /// bottom. A value above `top` is drawn at it. The line ends where the readings do. With `sinceFirst`, the drawing is as
    /// wide as the time since the day's first reading: the life of a thing that began within the day.
    public func line(upTo end: Date, top: Double, sinceFirst: Bool = false) -> [(x: Double, y: Double)] {
        guard top > 0 else { return [] }
        let lived = points.first.map { end.timeIntervalSince($0.at) } ?? Self.day
        let width = sinceFirst && lived > 0 ? min(lived, Self.day) : Self.day
        return points.compactMap { point in
            let x = 1 - end.timeIntervalSince(point.at) / width
            return (0...1).contains(x) ? (x, min(max(point.value, 0), top) / top) : nil
        }
    }

    static let day: TimeInterval = 24 * 60 * 60

    /// Several usages as one: at each moment any of them was read, what they used together; the highest is of those sums.
    public static func total(_ usages: [ServiceUsage]) -> ServiceUsage {
        let points = Dictionary(grouping: usages.flatMap(\.points), by: \.at)
            .map { Point(at: $0, value: $1.map(\.value).reduce(0, +)) }
            .sorted { $0.at < $1.at }
        let nows = usages.compactMap(\.now)
        let now = nows.isEmpty ? nil : nows.reduce(0, +)
        let peak = points.max { $0.value < $1.value }
        return ServiceUsage(now: now, highest: max(peak?.value ?? 0, now ?? 0), highestAt: peak?.at, points: points)
    }
}

/// The kinds a service of an environment can be, each with its glyph; one Symphony names later is a service.
public enum EnvironmentServiceKind: String, Equatable {
    case web, worker, service, database, cache
    case fileStorage = "file_storage"

    public init(_ name: String?) { self = name.flatMap(Self.init(rawValue:)) ?? .service }

    public var symbol: String {
        switch self {
        case .web: "globe"
        case .worker: "square.2.layers.3d"
        case .service: "bolt"
        case .database: "cylinder.split.1x2"
        case .cache: "shippingbox"
        case .fileStorage: "externaldrive"
        }
    }

    /// What it keeps is gone once the environment is removed.
    public var keepsData: Bool {
        switch self {
        case .database, .cache, .fileStorage: true
        case .web, .worker, .service: false
        }
    }
}

/// A service of an environment with its health and what it uses; a usage is nil while its host has told none.
public struct EnvironmentService: Equatable, Identifiable {
    public var id: String { name }
    public var name: String
    public var kind: EnvironmentServiceKind
    public var health: String?
    /// Percents of the whole host's processors.
    public var cpu: ServiceUsage?
    /// Megabytes.
    public var memory: ServiceUsage?
    public var memoryLimitMB: Int?
    public var storageMB: Int?
    /// How much it may store; nil for a service whose storage has no limit.
    public var storageLimitMB: Int?

    public init(
        name: String, kind: EnvironmentServiceKind, health: String? = nil, cpu: ServiceUsage? = nil, memory: ServiceUsage? = nil,
        memoryLimitMB: Int? = nil, storageMB: Int? = nil, storageLimitMB: Int? = nil
    ) {
        self.name = name
        self.kind = kind
        self.health = health
        self.cpu = cpu
        self.memory = memory
        self.memoryLimitMB = memoryLimitMB
        self.storageMB = storageMB
        self.storageLimitMB = storageLimitMB
    }
}

public struct EnvironmentDetail: Equatable {
    public var environmentID: String
    public var versions: [EnvironmentVersion]
    /// Why what is published could not be read, in Symphony's words.
    public var versionsProblem: String?
    public var services: [EnvironmentService]
    public var variables: EnvironmentVariables

    public init(
        environmentID: String, versions: [EnvironmentVersion] = [], versionsProblem: String? = nil, services: [EnvironmentService] = [],
        variables: EnvironmentVariables = EnvironmentVariables()
    ) {
        self.environmentID = environmentID
        self.versions = versions
        self.versionsProblem = versionsProblem
        self.services = services
        self.variables = variables
    }

    public static func path(_ environmentID: String) -> String { "\(InfrastructureEnvironments.path)/\(environmentID)" }

    public static func decode(_ data: Data) -> EnvironmentDetail? {
        guard let payload = try? InboxPayload.decoder.decode(Payload.self, from: data) else { return nil }
        return EnvironmentDetail(
            environmentID: payload.environment.id, versions: payload.versions.list.map(\.version), versionsProblem: payload.versions.problem,
            services: payload.services.map(\.service), variables: payload.variables?.variables ?? EnvironmentVariables()
        )
    }

    struct Payload: Decodable {
        struct Environment: Decodable {
            let id: String
        }

        struct Versions: Decodable {
            let problem: String?
            let list: [Version]
        }

        struct Build: Decodable {
            let workflow: String?
            let checks: [String]?
            let url: String?
            let startedAt: String?
            let finishedAt: String?
            let refusal: String?

            var build: EnvironmentVersion.Build {
                EnvironmentVersion.Build(
                    workflow: workflow, checks: checks ?? [], url: url.flatMap(URL.init(string:)), startedAt: startedAt.flatMap(SymphonyState.parseDate),
                    finishedAt: finishedAt.flatMap(SymphonyState.parseDate), refusal: refusal
                )
            }
        }

        struct Version: Decodable {
            let commit: String
            let title: String?
            let committedAt: String?
            let migrations: [String]?
            let images: String?
            let unpublished: [String]?
            let ran: Bool?
            let latest: Bool?
            let state: String?
            let status: String?
            let build: Build?
            let rerun: Bool?
            let action: String?

            var version: EnvironmentVersion {
                EnvironmentVersion(
                    commit: commit, title: title ?? "", committedAt: committedAt.flatMap(SymphonyState.parseDate), migrations: migrations ?? [],
                    images: images.flatMap(EnvironmentVersion.Images.init) ?? .unknown, unpublished: unpublished ?? [], ran: ran ?? false, latest: latest ?? false,
                    state: state.flatMap(EnvironmentVersion.State.init), status: status.flatMap(EnvironmentVersion.Status.init) ?? .unknown,
                    build: build?.build, rerun: rerun ?? false, action: action.flatMap(EnvironmentVersion.Action.init)
                )
            }
        }

        struct Point: Decodable {
            let at: String
            let value: Double

            static func usage(_ points: [Point]?) -> [ServiceUsage.Point] {
                (points ?? []).compactMap { point in SymphonyState.parseDate(point.at).map { ServiceUsage.Point(at: $0, value: point.value) } }
            }
        }

        struct CPU: Decodable {
            let now: Double?
            let highest: Double?
            let highestAt: String?
            let points: [Point]?
        }

        struct Memory: Decodable {
            let nowMb: Double?
            let highestMb: Double?
            let highestAt: String?
            let limitMb: Int?
            let points: [Point]?
        }

        struct Service: Decodable {
            let name: String
            let kind: String?
            let health: String?
            let cpu: CPU?
            let memory: Memory?
            let storageMb: Double?
            let storageLimitMb: Int?

            var service: EnvironmentService {
                EnvironmentService(
                    name: name, kind: EnvironmentServiceKind(kind), health: health,
                    cpu: cpu.flatMap { cpu in
                        guard let highest = cpu.highest ?? cpu.now else { return nil }
                        return ServiceUsage(
                            now: cpu.now, highest: highest, highestAt: cpu.highestAt.flatMap(SymphonyState.parseDate), points: Point.usage(cpu.points)
                        )
                    },
                    memory: memory.flatMap { memory in
                        guard let highest = memory.highestMb ?? memory.nowMb else { return nil }
                        return ServiceUsage(
                            now: memory.nowMb, highest: highest, highestAt: memory.highestAt.flatMap(SymphonyState.parseDate),
                            points: Point.usage(memory.points)
                        )
                    },
                    memoryLimitMB: memory?.limitMb, storageMB: storageMb.map { Int($0.rounded(.up)) }, storageLimitMB: storageLimitMb
                )
            }
        }

        let environment: Environment
        let versions: Versions
        let services: [Service]
        let variables: EnvironmentVariables.Payload?
    }
}
