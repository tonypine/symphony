import Combine
import Foundation

// Deploying a version to an environment, rolling back to one and taking an environment away, from the Repos page's
// Infrastructure section: what a deploy would do, read before anything does it (`GET …/environments/:id/plan`), the
// deploy itself (`POST …/environments/:id/deploy`), and the record each environment carries of its last one.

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
    /// Symphony may have had the request and gave no answer: what came of it is not known.
    public var unanswered = false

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
    /// What the step that failed printed.
    public var output: String?
    public var finishedAt: Date?
    /// The services it runs with its data's: its own, whatever was saved since.
    public var services: [String]
    /// It was asked to undo the migrations of the versions it takes off.
    public var undoMigrations: Bool

    public init(
        id: String, commit: String, title: String? = nil, state: String, output: String? = nil, finishedAt: Date? = nil,
        services: [String] = [], undoMigrations: Bool = false
    ) {
        self.id = id
        self.commit = commit
        self.title = title
        self.state = state
        self.output = output
        self.finishedAt = finishedAt
        self.services = services
        self.undoMigrations = undoMigrations
    }

    /// "f39d56d"; nil for what a person put up by hand.
    public var hash: String? { commit.isEmpty ? nil : EnvironmentVersion.shortHash(commit) }

    struct Payload: Decodable {
        let id: String
        let commit: String?
        let title: String?
        let state: String?
        let output: String?
        let finishedAt: String?
        let services: [String]?
        let undoMigrations: Bool?

        var deploy: InfrastructureDeploy {
            let printed = output?.trimmingWhitespace()
            return InfrastructureDeploy(
                id: id, commit: commit ?? "", title: title, state: state ?? "", output: printed.flatMap { $0.isEmpty ? nil : $0 },
                finishedAt: finishedAt.flatMap(SymphonyState.parseDate), services: services ?? [],
                undoMigrations: undoMigrations ?? false
            )
        }
    }
}

/// A version in a line: its hash, its title and its day.
public struct VersionSummary: Equatable, Identifiable {
    public var id: String { commit }
    public var commit: String
    public var title: String?
    public var committedAt: Date?

    public init(commit: String, title: String? = nil, committedAt: Date? = nil) {
        self.commit = commit
        self.title = title
        self.committedAt = committedAt
    }

    public init(_ version: EnvironmentVersion) {
        self.init(commit: version.commit, title: version.title, committedAt: version.committedAt)
    }

    public var hash: String { EnvironmentVersion.shortHash(commit) }
}

/// What is sent to start a deploy: the version, and what it was read against.
public struct DeployOrder: Equatable {
    public var commit: String
    public var revisionID: String?
    /// The deploy that was live; nil before the first.
    public var liveID: String?
    public var undoMigrations: Bool

    public init(commit: String, revisionID: String?, liveID: String?, undoMigrations: Bool = false) {
        self.commit = commit
        self.revisionID = revisionID
        self.liveID = liveID
        self.undoMigrations = undoMigrations
    }
}

/// What a deploy or a rollback would do, read from the repository and the registry; nothing changed yet.
public struct InfrastructureDeployPlan: Equatable {
    public enum Kind: String, Equatable {
        case deploy, rollback
    }

    /// The version that is live: no commit for one a person put up by hand.
    public struct Live: Equatable {
        public var id: String
        public var version: VersionSummary?

        public init(id: String, version: VersionSummary?) {
            self.id = id
            self.version = version
        }
    }

    /// Whether the migrations of the versions taken off can be undone, and why not.
    public struct Undo: Equatable {
        public var available: Bool
        public var reason: String?

        public init(available: Bool, reason: String? = nil) {
            self.available = available
            self.reason = reason
        }
    }

    public struct Unread: Equatable {
        public var error: String
        public var fetchedAt: Date?

        public init(error: String, fetchedAt: Date?) {
            self.error = error
            self.fetchedAt = fetchedAt
        }

        /// "The newest commit could not be read (…): this is the newest Symphony has, from 3 h ago."
        public func sentence(now: Date) -> String {
            let age = fetchedAt.map { ", from \(InfrastructurePage.ago($0, now: now))" } ?? ""
            return "The newest commit could not be read (\(error)): this is the newest Symphony has\(age)."
        }
    }

    public var kind: Kind
    public var version: VersionSummary
    /// Nil before the first deploy.
    public var live: Live?
    /// The revision of the environment it was read with.
    public var revisionID: String?
    /// Why it is not of the repository's newest commit, and when Symphony last had one; nil when it is.
    public var unread: Unread?
    /// The versions a deploy adds to the site, or a rollback takes off it.
    public var commits: [VersionSummary]
    /// The files of the migrations a deploy runs, or a rollback leaves in the database; nil where they can't be known.
    public var migrations: [String]?
    public var undo: Undo?

    public init(
        kind: Kind = .deploy, version: VersionSummary, live: Live? = nil, revisionID: String? = nil, unread: Unread? = nil,
        commits: [VersionSummary] = [], migrations: [String]? = nil, undo: Undo? = nil
    ) {
        self.kind = kind
        self.version = version
        self.live = live
        self.revisionID = revisionID
        self.unread = unread
        self.commits = commits
        self.migrations = migrations
        self.undo = undo
    }

    public static func decode(_ data: Data) -> InfrastructureDeployPlan? {
        struct Payload: Decodable {
            struct Version: Decodable {
                let commit: String
                let title: String?
                let committedAt: String?

                var summary: VersionSummary { VersionSummary(commit: commit, title: title, committedAt: committedAt.flatMap(SymphonyState.parseDate)) }
            }

            struct Live: Decodable {
                let id: String
                let commit: String?
                let title: String?
                let committedAt: String?
            }

            struct Unread: Decodable {
                let error: String
                let fetchedAt: String?
            }

            struct Undo: Decodable {
                let available: Bool
                let reason: String?
            }

            struct Plan: Decodable {
                let kind: String?
                let commit: String
                let title: String?
                let committedAt: String?
                let live: Live?
                let revisionId: String?
                let unread: Unread?
                let commits: [Version]?
                let migrations: [String]?
                let undo: Undo?
            }

            let plan: Plan
        }
        guard let plan = try? InboxPayload.decoder.decode(Payload.self, from: data).plan else { return nil }
        return InfrastructureDeployPlan(
            kind: plan.kind.flatMap(Kind.init) ?? .deploy,
            version: VersionSummary(commit: plan.commit, title: plan.title, committedAt: plan.committedAt.flatMap(SymphonyState.parseDate)),
            live: plan.live.map { live in
                Live(id: live.id, version: live.commit.flatMap { $0.isEmpty ? nil : $0 }.map {
                    VersionSummary(commit: $0, title: live.title, committedAt: live.committedAt.flatMap(SymphonyState.parseDate))
                })
            },
            revisionID: plan.revisionId, unread: plan.unread.map { Unread(error: $0.error, fetchedAt: $0.fetchedAt.flatMap(SymphonyState.parseDate)) },
            commits: (plan.commits ?? []).map(\.summary), migrations: plan.migrations,
            undo: plan.undo.map { Undo(available: $0.available, reason: $0.reason) }
        )
    }
}

/// The sheet that deploys a version or rolls back to one: the environment, the version picked, and how far it is.
public struct InfrastructureDeploySheet: Equatable, Identifiable {
    public enum Phase: Equatable {
        /// Symphony reads the repository and the registry.
        case reading
        case ready(InfrastructureDeployPlan)
        /// Deploy was pressed: Symphony has not answered yet.
        case starting(InfrastructureDeployPlan)
        /// Deploy was pressed and no answer came: the environment's own line settles whether it started.
        case unanswered(InfrastructureDeployPlan)
        /// Why it can't be deployed.
        case refused([InfrastructureProblem])
    }

    public var id: String { environmentID }
    public let environmentID: String
    public let name: String
    /// What serves; nil before the first deploy, its version nil for a site put up by hand.
    public var live: InfrastructureDeployPlan.Live?
    /// The versions it can be given, newest first.
    public var choices: [EnvironmentVersion]
    public var version: VersionSummary
    public var undoMigrations: Bool
    public var phase: Phase
    /// When its plan was asked for.
    public var readAt: Date

    public init(
        environmentID: String, name: String, live: InfrastructureDeployPlan.Live? = nil, choices: [EnvironmentVersion] = [], version: VersionSummary,
        undoMigrations: Bool = false, phase: Phase = .reading, readAt: Date = Date()
    ) {
        self.environmentID = environmentID
        self.name = name
        self.live = live
        self.choices = choices
        self.version = version
        self.undoMigrations = undoMigrations
        self.phase = phase
        self.readAt = readAt
    }

    /// The plan says which it is; before it, what can be done with the version.
    public var isRollback: Bool {
        plan.map { $0.kind == .rollback } ?? (choices.first { $0.commit == version.commit }?.action == .rollBack)
    }

    public var title: String { isRollback ? "Roll back \(name)" : "Deploy to \(name)" }
    public var confirmTitle: String { isRollback ? "Roll Back" : "Deploy" }
    public var versionLabel: String { isRollback ? "Back to" : "Version" }
    public var commitsTitle: String { isRollback ? "Taken off the site" : "Added to the site" }

    /// What happens to the database: its label, what is done, and to which files. Nil until it is read.
    public var database: (label: String, verb: String, files: [String])? {
        guard let plan else { return nil }
        guard plan.kind == .rollback else {
            guard let files = plan.migrations else { return ("Migrations", "Those not run yet", []) }
            return ("Migrations", files.isEmpty ? "None" : "Runs", files)
        }
        guard let files = plan.migrations else { return ("Database", "Keeps its migrations", []) }
        return ("Database", files.isEmpty ? "Unchanged" : undoMigrations ? "Undoes" : "Keeps", files)
    }

    /// Whether the sheet asks about undoing migrations: a rollback that has some to undo.
    public var asksUndo: Bool { plan.map { $0.kind == .rollback && $0.undo != nil && $0.migrations?.isEmpty != true } ?? false }

    public static let undoTitle = "Also undo migrations"
    public static let cancelTitle = "Cancel"
    public static let closeTitle = "Close"
    public static let checkAgainTitle = "Check Again"
    public static let unansweredSentence = "Symphony gave no answer, so whether the deploy started is not known yet. This closes by itself if it did."

    public var plan: InfrastructureDeployPlan? {
        switch phase {
        case let .ready(plan), let .starting(plan), let .unanswered(plan): plan
        case .reading, .refused: nil
        }
    }
}

/// The sheet that takes an environment away: what goes with it, and its name to type.
public struct EnvironmentRemovalSheet: Equatable, Identifiable {
    public var id: String { environmentID }
    public let environmentID: String
    public let name: String
    /// The services whose data goes with it, and the hostnames that stop answering.
    public var dataServices: [String]
    public var hostnames: [String]
    public var hostName: String?
    public var freedMB: Int?
    public var typedName: String
    public var removing: Bool
    /// Why the last press removed nothing.
    public var problem: String?

    public init(
        environmentID: String, name: String, dataServices: [String] = [], hostnames: [String] = [], hostName: String? = nil, freedMB: Int? = nil,
        typedName: String = "", removing: Bool = false, problem: String? = nil
    ) {
        self.environmentID = environmentID
        self.name = name
        self.dataServices = dataServices
        self.hostnames = hostnames
        self.hostName = hostName
        self.freedMB = freedMB
        self.typedName = typedName
        self.removing = removing
        self.problem = problem
    }

    public var title: String { "Remove \(name)?" }
    public var fieldLabel: String { "Type \(name) to confirm" }
    public static let confirmTitle = "Remove"
    public var canRemove: Bool { typedName == name && !removing }

    /// "The data of postgres and redis".
    public var dataLine: String? { dataServices.isEmpty ? nil : "The data of \(RepoInfrastructure.and(dataServices))" }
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
