import Foundation

// Moving an environment's site to another host with its data, from the Repos page's Infrastructure section: what a move
// would do, read before anything does (`GET …/environments/:id/move`), the move itself (`POST` there), its stop, and the
// old copy of the data, which stays on the old host until a person has it removed.

/// The last move of an environment, as the read API shows it.
public struct InfrastructureMove: Equatable {
    public enum State: String, Equatable {
        case running, done, failed
    }

    /// What the old host still holds of the data.
    public enum OldCopy: String, Equatable {
        case kept, removing, removed
    }

    public var id: String
    public var state: State
    public var from: String
    public var to: String
    public var steps: [InfrastructureEnvironment.Step]
    /// The deploy it runs as: the environment's last one while nothing was deployed since.
    public var deployID: String?
    public var canStop: Bool
    /// A person stopped it, and the old site is being put back as it was.
    public var stopping: Bool
    /// Whether the site takes what its visitors save.
    public var saving: Bool
    public var finishedAt: Date?
    public var oldCopy: OldCopy?

    public init(
        id: String, state: State, from: String, to: String, steps: [InfrastructureEnvironment.Step] = [], deployID: String? = nil,
        canStop: Bool = false, stopping: Bool = false, saving: Bool = true, finishedAt: Date? = nil, oldCopy: OldCopy? = nil
    ) {
        self.id = id
        self.state = state
        self.from = from
        self.to = to
        self.steps = steps
        self.deployID = deployID
        self.canStop = canStop
        self.stopping = stopping
        self.saving = saving
        self.finishedAt = finishedAt
        self.oldCopy = oldCopy
    }

    /// "Moving to sites-1".
    public var title: String {
        switch state {
        case .running: stopping ? "Stopping the move to \(to)" : "Moving to \(to)"
        case .failed: "Not moved to \(to)"
        case .done: "Moved to \(to)"
        }
    }

    public static let stopTitle = "Stop the Move"

    struct Payload: Decodable {
        let id: String
        let state: String?
        let from: String?
        let to: String?
        let steps: [InfrastructureEnvironments.Payload.Step]?
        let deployId: String?
        let canStop: Bool?
        let stopping: Bool?
        let saving: Bool?
        let finishedAt: String?
        let oldCopy: String?

        var move: InfrastructureMove? {
            guard let state = state.flatMap(State.init) else { return nil }
            return InfrastructureMove(
                id: id, state: state, from: from ?? "", to: to ?? "", steps: (steps ?? []).map(\.step), deployID: deployId, canStop: canStop ?? false,
                stopping: stopping ?? false, saving: saving ?? true, finishedAt: finishedAt.flatMap(SymphonyState.parseDate),
                oldCopy: oldCopy.flatMap(OldCopy.init)
            )
        }
    }
}

/// What a move would do, read from both hosts; nothing changed yet.
public struct InfrastructureMovePlan: Equatable {
    /// A data service that goes with the site, and how much it holds: nil when its host did not say.
    public struct DataService: Equatable {
        public var service: String
        public var bytes: Int?

        public init(service: String, bytes: Int?) {
            self.service = service
            self.bytes = bytes
        }
    }

    public var from: String
    public var to: String
    public var steps: [String]
    /// About how long the site is down for maintenance.
    public var savingOffSeconds: Int
    public var data: [DataService]
    /// What is in the way; empty when it can be moved.
    public var blocked: [String]
    /// What the move is confirmed by: another once anything it was read with changed.
    public var digest: String

    public init(from: String, to: String, steps: [String], savingOffSeconds: Int, data: [DataService], blocked: [String] = [], digest: String) {
        self.from = from
        self.to = to
        self.steps = steps
        self.savingOffSeconds = savingOffSeconds
        self.data = data
        self.blocked = blocked
        self.digest = digest
    }

    static func decode(_ data: Data) -> InfrastructureMovePlan? {
        struct Payload: Decodable {
            struct Service: Decodable {
                let service: String
                let bytes: Int?
            }

            struct Move: Decodable {
                let from: String
                let to: String
                let steps: [String]
                let savingOffSeconds: Int
                let data: [Service]
                let blocked: [String]
                let digest: String
            }

            let move: Move
        }
        guard let move = try? InboxPayload.decoder.decode(Payload.self, from: data).move else { return nil }
        return InfrastructureMovePlan(
            from: move.from, to: move.to, steps: move.steps, savingOffSeconds: move.savingOffSeconds,
            data: move.data.map { DataService(service: $0.service, bytes: $0.bytes) }, blocked: move.blocked, digest: move.digest
        )
    }

    /// A fact of the move.
    public struct Line: Equatable, Identifiable {
        public var id: String { label }
        public let label: String
        public let value: String
    }

    /// The data that goes with the site, for how long the site is down for maintenance meanwhile, and what stays behind.
    public var lines: [Line] {
        guard !data.isEmpty else { return [] }
        let services = data.map { service in
            [Self.title(service.service), service.bytes.map(Self.size)].compactMap { $0 }.joined(separator: " ")
        }
        return [
            .init(label: "Data copied", value: services.joined(separator: ", ")),
            .init(label: "Down for maintenance", value: "about \(Self.duration(savingOffSeconds))"),
            .init(label: "Old copy", value: "kept on \(from) until you remove it"),
        ]
    }

    /// "Postgres", "File storage".
    private static func title(_ service: String) -> String { service.prefix(1).uppercased() + service.dropFirst().replacingOccurrences(of: "-", with: " ") }

    /// "48 MB", "1.2 GB"; a little is at least 1 MB.
    static func size(_ bytes: Int) -> String {
        let megabytes = max(1, (Double(bytes) / 1_048_576).rounded())
        return megabytes < 1024 ? "\(Int(megabytes)) MB" : "\(InfrastructurePage.number((megabytes / 1024 * 10).rounded() / 10)) GB"
    }

    /// "2 min": whole minutes, rounded up.
    static func duration(_ seconds: Int) -> String {
        "\(max(1, Int((Double(seconds) / 60).rounded(.up)))) min"
    }
}

/// Move…: the host it goes to, what that does, and Move.
public struct InfrastructureMoveSheet: Equatable, Identifiable {
    public struct Target: Equatable, Identifiable {
        public let id: String
        public let label: HostLabel

        public init(id: String, label: HostLabel) {
            self.id = id
            self.label = label
        }
    }

    public enum Phase: Equatable {
        /// Symphony reads both hosts.
        case reading
        case ready(InfrastructureMovePlan)
        /// Move was pressed: Symphony has not answered yet.
        case starting(InfrastructureMovePlan)
        /// Move was pressed and no answer came: the environment's own line settles whether it started.
        case unanswered
        /// Why it can't be moved there.
        case refused([String])
    }

    public var id: String { environmentID }
    public let environmentID: String
    public let name: String
    public let targets: [Target]
    public var targetID: String
    public var phase: Phase

    public init(environmentID: String, name: String, targets: [Target], targetID: String, phase: Phase = .reading) {
        self.environmentID = environmentID
        self.name = name
        self.targets = targets
        self.targetID = targetID
        self.phase = phase
    }

    public var title: String { "Move \(name)" }
    public var target: Target? { targets.first { $0.id == targetID } }
    public var confirmTitle: String { "Move to \(target?.label.phrase ?? "")" }
    public static let openTitle = "Move…"
    public static let cancelTitle = "Cancel"
    public static let closeTitle = "Close"
    public static let checkAgainTitle = "Check Again"
    public static let targetLabel = "Move to"
    public static let stepsTitle = "Steps"
    public static let readingLine = "Reading both hosts"
    public static let startingReason = "Starting…"
    public static let unansweredSentence = "Symphony gave no answer, so whether the move started is not known yet. This closes by itself if it did."

    public var plan: InfrastructureMovePlan? {
        switch phase {
        case let .ready(plan), let .starting(plan): plan
        case .reading, .unanswered, .refused: nil
        }
    }
}

/// Remove… on the old copy of a site's data: what goes, and whether Symphony took it.
public struct InfrastructureOldCopySheet: Equatable, Identifiable {
    public enum Phase: Equatable {
        case asking
        case sending
        case refused(String)
    }

    public var id: String { moveID }
    public let moveID: String
    /// What confirms it: the repository and the environment, whose site it was.
    public let site: String
    public let host: String
    public var phase: Phase = .asking

    public init(moveID: String, site: String, host: String, phase: Phase = .asking) {
        self.moveID = moveID
        self.site = site
        self.host = host
        self.phase = phase
    }

    public var title: String { "Remove the old copy on \(host)?" }
    public var line: String { "The data of \(site) as it was before the move is deleted for good." }
    public static let openTitle = "Remove…"
    public static let confirmTitle = "Remove the Old Copy"
    /// Why Remove the Old Copy is off while Symphony removes it.
    public static let removingReason = "Removing the old copy"

    public var refusal: String? { if case let .refused(reason) = phase { reason } else { nil } }
}

extension RepoInfrastructure {
    /// The hosts the site of `environment` can move to: every one but its own, a machine and a Mac's VM.
    public func moveTargets(_ environment: InfrastructureEnvironment) -> [InfrastructureMoveSheet.Target] {
        guard environment.live != nil, environment.status != "applying", environment.hostID != nil else { return [] }
        return hosts.hosts
            .filter { $0.id != environment.hostID && !$0.isMachine && $0.system != .macos && $0.lastReportedAt != nil && !$0.isStopped }
            .map { InfrastructureMoveSheet.Target(id: $0.id, label: hosts.label(of: $0)) }
    }
}
