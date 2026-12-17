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
        public let mono: Bool
    }

    public var commit: String
    public var title: String?
    public var changes: [InfrastructureChange]

    public init(commit: String, title: String?, changes: [InfrastructureChange]) {
        self.commit = commit
        self.title = title
        self.changes = changes
    }

    static func decode(_ data: Data) -> InfrastructureDeployPlan? {
        struct Payload: Decodable {
            struct Change: Decodable {
                let what: String
                let from: String?
                let to: String?
            }

            struct Plan: Decodable {
                let commit: String
                let title: String?
                let changes: [Change]?
            }

            let plan: Plan
        }
        guard let plan = try? InboxPayload.decoder.decode(Payload.self, from: data).plan else { return nil }
        return InfrastructureDeployPlan(
            commit: plan.commit, title: plan.title,
            changes: (plan.changes ?? []).map { InfrastructureChange(what: $0.what, from: $0.from, to: $0.to) }
        )
    }

    /// The version first, then each thing that changes.
    public var lines: [Line] {
        [Line(label: "Version", value: Self.version(commit, title), mono: false)] + changes.map { change in
            let value = switch (change.from, change.to) {
            case let (from?, to?): "\(from) → \(to)"
            case (nil, "started"?): "new"
            case let (nil, to?): to
            case (_, nil): "removed"
            }
            return Line(label: Self.label(change.what), value: value, mono: value != "new" && value != "removed")
        }
    }

    /// "Show the mayor's agenda · f39d56d".
    static func version(_ commit: String, _ title: String?) -> String {
        [title, String(commit.prefix(7))].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private static func label(_ what: String) -> String {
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
        /// Why it can't be deployed, a sentence each.
        case refused([String])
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

    public var plan: InfrastructureDeployPlan? {
        switch phase {
        case let .ready(plan), let .starting(plan): plan
        case .reading, .refused: nil
        }
    }

    static func sentences(_ message: String) -> [String] {
        message.split(separator: "\n").map { String($0).trimmingWhitespace() }.filter { !$0.isEmpty }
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
