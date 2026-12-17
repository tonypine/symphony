import Combine
import Foundation

// Deploying an environment from the Repos page's Infrastructure section: what a deploy would change, read before
// anything does (`GET …/environments/:id/plan`), the deploy itself (`POST …/environments/:id/deploy`), and the record
// each environment carries of its last one and of the version that is live.

/// What a deploy changes: `what` is a service, `migration` or `address`; `from` is nil for what was not there.
public struct InfrastructureChange: Equatable {
    public var what: String
    public var from: String?
    public var to: String?

    public init(what: String, from: String?, to: String?) {
        self.what = what
        self.from = from
        self.to = to
    }
}

/// What stands in the way of a deploy: the sentence that says what to do, and where in Symphony it is done.
public struct InfrastructureProblem: Equatable {
    public enum Fix: String, Equatable {
        case environment, settings

        public var title: String {
            switch self {
            case .environment: "Edit…"
            case .settings: "Open Settings…"
            }
        }
    }

    public var message: String
    public var fix: Fix?

    public init(_ message: String, fix: Fix? = nil) {
        self.message = message
        self.fix = fix
    }
}

public struct InfrastructureDeployRefusal: Error, Equatable {
    public var problems: [InfrastructureProblem]

    static func problems(_ data: Data) -> [InfrastructureProblem]? {
        struct Payload: Decodable {
            struct Failure: Decodable {
                struct Problem: Decodable {
                    let message: String
                    let fix: String?
                }

                let problems: [Problem]?
            }

            let error: Failure
        }
        return (try? JSONDecoder().decode(Payload.self, from: data))?.error.problems?
            .map { InfrastructureProblem($0.message, fix: $0.fix.flatMap(InfrastructureProblem.Fix.init)) }
    }
}

/// A deploy of an environment: the commit it is of, and what its host said of a step that failed.
public struct InfrastructureDeploy: Equatable {
    public var id: String
    public var commit: String
    public var title: String?
    public var state: String
    public var output: String?
    public var finishedAt: Date?

    public init(id: String, commit: String, title: String? = nil, state: String, output: String? = nil, finishedAt: Date? = nil) {
        self.id = id
        self.commit = commit
        self.title = title
        self.state = state
        self.output = output
        self.finishedAt = finishedAt
    }

    /// "Show the mayor's agenda · f39d56d"; nil for what a person put up by hand.
    public var version: String? { commit.isEmpty ? nil : InfrastructureDeployPlan.version(commit, title) }

    struct Payload: Decodable {
        let id: String
        let commit: String?
        let title: String?
        let state: String?
        let output: String?
        let migrationOutput: String?
        let finishedAt: String?

        var deploy: InfrastructureDeploy {
            let said = [output, migrationOutput].compactMap { $0?.trimmingWhitespace() }.first { !$0.isEmpty }
            return InfrastructureDeploy(
                id: id, commit: commit ?? "", title: title, state: state ?? "", output: said, finishedAt: finishedAt.flatMap(SymphonyState.parseDate)
            )
        }
    }
}

/// What a deploy would do, read from the repository and the registry; nothing changed yet.
public struct InfrastructureDeployPlan: Equatable {
    /// A line of the plan: what changes, and how.
    public struct Line: Equatable, Identifiable {
        public var id: String { label }
        public let label: String
        public let value: String
    }

    /// The version that is live: no commit for one a person put up by hand.
    public struct Live: Equatable {
        public var commit: String?
        public var title: String?
        public var memoryMB: Int?

        public init(commit: String?, title: String?, memoryMB: Int?) {
            self.commit = commit
            self.title = title
            self.memoryMB = memoryMB
        }
    }

    public var commit: String
    public var title: String?
    public var changes: [InfrastructureChange]
    /// Nil before the first deploy.
    public var from: Live?
    /// The titles of the newest commits between the two versions, and how many there are.
    public var commits: [String]
    public var commitCount: Int
    /// The new migrations' files; nil where they can't be known: the repository does not say where they are, or what
    /// is live was put up by hand.
    public var migrations: [String]?
    public var memoryMB: Int?

    public init(
        commit: String, title: String?, changes: [InfrastructureChange], from: Live? = nil, commits: [String] = [], commitCount: Int? = nil,
        migrations: [String]? = nil, memoryMB: Int? = nil
    ) {
        self.commit = commit
        self.title = title
        self.changes = changes
        self.from = from
        self.commits = commits
        self.commitCount = commitCount ?? commits.count
        self.migrations = migrations
        self.memoryMB = memoryMB
    }

    static func decode(_ data: Data) -> InfrastructureDeployPlan? {
        struct Payload: Decodable {
            struct Change: Decodable {
                let what: String
                let from: String?
                let to: String?
            }

            struct Live: Decodable {
                let commit: String?
                let title: String?
                let memoryMb: Int?
            }

            struct Commits: Decodable {
                let titles: [String]
                let count: Int
            }

            struct Plan: Decodable {
                let commit: String
                let title: String?
                let changes: [Change]?
                let from: Live?
                let commits: Commits?
                let migrations: [String]?
                let memoryMb: Int?
            }

            let plan: Plan
        }
        guard let plan = try? InboxPayload.decoder.decode(Payload.self, from: data).plan else { return nil }
        return InfrastructureDeployPlan(
            commit: plan.commit, title: plan.title,
            changes: (plan.changes ?? []).map { InfrastructureChange(what: $0.what, from: $0.from, to: $0.to) },
            from: plan.from.map { Live(commit: $0.commit, title: $0.title, memoryMB: $0.memoryMb) },
            commits: plan.commits?.titles ?? [], commitCount: plan.commits?.count, migrations: plan.migrations, memoryMB: plan.memoryMb
        )
    }

    /// The version that is live and the new one, then what changes with it.
    public var lines: [Line] {
        let new = Self.version(commit, title)
        var lines: [Line] = []
        if let from, from.commit != commit {
            lines.append(Line(label: "Live now", value: from.commit.map { Self.version($0, from.title) } ?? "put up by hand"))
            lines.append(Line(label: "New version", value: new))
        } else {
            lines.append(Line(label: "Version", value: new))
        }
        let services = changes.filter { !["migration", "address"].contains($0.what) }
        let changed = services.filter { $0.to != nil }.map { Self.name($0.what) }
        if !changed.isEmpty { lines.append(Line(label: "Services", value: RepoInfrastructure.and(changed))) }
        let removed = services.filter { $0.to == nil }.map { Self.name($0.what) }
        if !removed.isEmpty { lines.append(Line(label: "Removed", value: RepoInfrastructure.and(removed))) }
        if let migrations {
            lines.append(Line(label: "Migrations", value: Self.migrations(migrations)))
        } else if changes.contains(where: { $0.what == "migration" }) {
            lines.append(Line(label: "Migrations", value: "those not run yet"))
        }
        if let memoryMB, memoryMB != from?.memoryMB {
            lines.append(Line(label: "Memory", value: [from?.memoryMB, memoryMB].compactMap { $0.map(Self.memory) }.joined(separator: " → ")))
        }
        if let address = changes.first(where: { $0.what == "address" }) {
            lines.append(Line(label: "Address", value: [address.from, address.to ?? "none"].compactMap { $0 }.joined(separator: " → ")))
        }
        return lines
    }

    /// The commits between the two versions, a line each, then how many more there are. The newest is the new version's
    /// own, which its line says.
    public var commitLines: [String] {
        let between = Array(commits.dropFirst())
        return commitCount > commits.count ? between + ["and \(commitCount - commits.count) more"] : between
    }

    public static let commitsTitle = "Commits in between"

    /// "Show the mayor's agenda · f39d56d".
    static func version(_ commit: String, _ title: String?) -> String {
        [title, String(commit.prefix(7))].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private static func migrations(_ names: [String]) -> String {
        switch names.count {
        case 0: "none new"
        case 1, 2: RepoInfrastructure.and(names)
        default: "\(names[0]) and \(names.count - 1) more"
        }
    }

    private static func memory(_ megabytes: Int) -> String {
        megabytes < 1024 ? "\(megabytes) MB" : "\((Double(megabytes) / 1024).formatted(.number.precision(.fractionLength(0 ... 1)).locale(Locale(identifier: "en_US")))) GB"
    }

    private static func name(_ what: String) -> String {
        InfrastructureCatalogue(rawValue: what)?.title ?? what.prefix(1).uppercased() + what.dropFirst()
    }
}

/// The plan's sheet over the section: the environment it is of, and how far it is.
public struct InfrastructureDeploySheet: Equatable, Identifiable {
    public enum Phase: Equatable {
        /// Symphony reads the repository and the registry.
        case reading
        case ready(InfrastructureDeployPlan)
        /// Deploy was pressed: Symphony has not answered yet.
        case starting(InfrastructureDeployPlan)
        /// Why it can't be deployed.
        case refused([InfrastructureProblem])
    }

    public var id: String { environmentID }
    public let environmentID: String
    public let name: String
    public var phase: Phase

    public init(environmentID: String, name: String, phase: Phase = .reading) {
        self.environmentID = environmentID
        self.name = name
        self.phase = phase
    }

    public var title: String { "Deploy \(name)" }
    public static let confirmTitle = "Deploy"
    public static let cancelTitle = "Cancel"
    public static let closeTitle = "Close"
    public static let checkAgainTitle = "Check Again"
    public static let startingReason = "Starting…"

    public var plan: InfrastructureDeployPlan? {
        switch phase {
        case let .ready(plan), let .starting(plan): plan
        case .reading, .refused: nil
        }
    }
}

/// Reads again, while its page shows, on each of Symphony's notices of an infrastructure write and when the live
/// channel connects again: a deploy's steps show as they end.
@MainActor
final class InfrastructureLiveReads {
    private let read: () async -> Void
    private(set) var shown = false
    private var refreshing = false
    private var refreshAgain = false
    private var channel: EventStreamState = .stopped
    private var cancellables = Set<AnyCancellable>()

    init(read: @escaping () async -> Void) {
        self.read = read
    }

    func appeared() async {
        shown = true
        await read()
    }

    func disappeared() {
        shown = false
    }

    func listen(to stream: EventStream) {
        cancellables.removeAll()
        stream.notices.sink { [weak self] in self?.noticed($0) }.store(in: &cancellables)
        stream.$state.removeDuplicates().sink { [weak self] in self?.channelChanged($0) }.store(in: &cancellables)
    }

    @discardableResult
    func noticed(_ notice: EventStreamNotice) -> Task<Void, Never>? {
        notice.issueId == InfrastructureSettings.streamIssueID ? refresh() : nil
    }

    @discardableResult
    func channelChanged(_ state: EventStreamState) -> Task<Void, Never>? {
        let wasConnected = channel == .connected
        channel = state
        return state == .connected && !wasConnected ? refresh() : nil
    }

    /// A notice that comes during a read has it read once more.
    private func refresh() -> Task<Void, Never>? {
        guard shown else { return nil }
        guard !refreshing else {
            refreshAgain = true
            return nil
        }
        refreshing = true
        return Task {
            repeat {
                refreshAgain = false
                await read()
            } while refreshAgain && shown
            refreshing = false
        }
    }
}
