import Foundation

// A repository's environments, as `GET /api/v1/infrastructure/environments` answers them: what each is saved with (one
// immutable revision: the services with their memory limits, and each web app's address), what serves, the last deploy
// with its steps, and a removal under way.

/// The address a web app of an environment is served at, by whom.
public struct EnvironmentAddress: Equatable {
    public var name: String
    public var accountID: String?

    public init(name: String, accountID: String? = nil) {
        self.name = name
        self.accountID = accountID
    }
}

/// One immutable revision of an environment: each service's memory limit and each web app's address, by name.
public struct InfrastructureRevision: Equatable {
    public var id: String
    public var number: Int
    public var savedBy: String?
    public var memoryLimitsMB: [String: Int]
    public var addresses: [String: EnvironmentAddress]
    public var createdAt: Date?

    public init(
        id: String, number: Int, savedBy: String? = nil, memoryLimitsMB: [String: Int] = [:], addresses: [String: EnvironmentAddress] = [:],
        createdAt: Date? = nil
    ) {
        self.id = id
        self.number = number
        self.savedBy = savedBy
        self.memoryLimitsMB = memoryLimitsMB
        self.addresses = addresses
        self.createdAt = createdAt
    }
}

/// Where one repository runs, as `GET /api/v1/infrastructure/environments` answers it.
public struct InfrastructureEnvironment: Equatable, Identifiable {
    /// A step of a deploy or a removal.
    public struct Step: Equatable {
        public enum State: String, Equatable {
            case done, current, failed, pending
        }

        public var title: String
        public var state: State
        public var seconds: Int?

        public init(title: String, state: State, seconds: Int? = nil) {
            self.title = title
            self.state = state
            self.seconds = seconds
        }
    }

    public var id: String
    public var repositoryID: String
    public var name: String
    public var hostID: String?
    public var currentRevisionID: String?
    public var appliedRevisionID: String?
    /// `draft` (saved, never deployed), `applying` (a deploy runs), `live` or `failed`.
    public var status: String
    public var steps: [Step]
    public var cause: String?
    public var updatedAt: Date?
    public var revision: InfrastructureRevision?
    /// Each service's health as its host last said it, of the version that is live and its data.
    public var health: [String: String]
    /// The version that is live, nil before the first deploy.
    public var live: InfrastructureDeploy?
    /// The last deploy, whatever came of it.
    public var deploy: InfrastructureDeploy?
    /// Whether its status is about a site put up by hand that Symphony takes over, or could not.
    public var adoption: Adoption?
    /// Its last move to another host, nil when it never moved.
    public var move: InfrastructureMove?
    /// Its host has not been heard: what it last said of the services is old.
    public var hostSilent: Bool
    /// Symphony's own words for it, which it refuses a deploy there with: "apps has not answered since 14:02 UTC".
    public var hostSilence: String?
    /// What serves does not answer at its address, asked from outside.
    public var addressUnanswered: Bool
    /// Its host is late with an undo of migrations, which a person may end as not undone.
    public var undoLate: Bool

    /// How many newer versions there are than the one that serves; nil when that is not known.
    public var versionsBehind: Int?
    /// The newest version, whether or not its images are published.
    public var latestCommit: String?
    /// The newest version that can be deployed; nil while none can.
    public var deployableCommit: String?
    /// It is saved with something no deploy has applied yet.
    public var changesWaiting: Bool
    /// Its removal, while one runs or once one stopped halfway.
    public var removal: Removal?
    /// The hostnames it is served at, its deploy's own; what it is saved with while nothing serves.
    public var addresses: [String]
    /// The memory it keeps on its host.
    public var memoryMB: Int?
    /// Its services with what each uses, as its page has them.
    public var services: [EnvironmentService]
    /// The secrets the newest version needs that nobody has set.
    public var missingVariables: [String]

    public enum Adoption: String, Equatable {
        case running, failed
    }

    /// Taking an environment away: what is done, and why it stopped.
    public struct Removal: Equatable {
        public enum State: String, Equatable {
            case running, failed
        }

        public var state: State
        public var steps: [Step]
        public var cause: String?

        public init(state: State, steps: [Step] = [], cause: String? = nil) {
            self.state = state
            self.steps = steps
            self.cause = cause
        }
    }

    public init(
        id: String, repositoryID: String, name: String, hostID: String?, currentRevisionID: String?, appliedRevisionID: String?,
        status: String, steps: [Step] = [], cause: String? = nil, updatedAt: Date? = nil, revision: InfrastructureRevision? = nil,
        health: [String: String] = [:], live: InfrastructureDeploy? = nil, deploy: InfrastructureDeploy? = nil,
        adoption: Adoption? = nil, move: InfrastructureMove? = nil, hostSilent: Bool = false, hostSilence: String? = nil, addressUnanswered: Bool = false, undoLate: Bool = false, versionsBehind: Int? = nil,
        latestCommit: String? = nil, deployableCommit: String? = nil, changesWaiting: Bool = false, removal: Removal? = nil, addresses: [String] = [], memoryMB: Int? = nil,
        services: [EnvironmentService] = [], missingVariables: [String] = []
    ) {
        self.id = id
        self.repositoryID = repositoryID
        self.name = name
        self.hostID = hostID
        self.currentRevisionID = currentRevisionID
        self.appliedRevisionID = appliedRevisionID
        self.status = status
        self.steps = steps
        self.cause = cause
        self.updatedAt = updatedAt
        self.revision = revision
        self.health = health
        self.live = live
        self.deploy = deploy
        self.adoption = adoption
        self.move = move
        self.hostSilent = hostSilent
        self.hostSilence = hostSilence
        self.addressUnanswered = addressUnanswered
        self.undoLate = undoLate
        self.versionsBehind = versionsBehind
        self.latestCommit = latestCommit
        self.deployableCommit = deployableCommit
        self.changesWaiting = changesWaiting
        self.removal = removal
        self.addresses = addresses
        self.memoryMB = memoryMB
        self.services = services
        self.missingVariables = missingVariables
    }

    /// A version of it serves, whatever its last deploy came to.
    public var serves: Bool { live != nil || status == "live" }

    /// The services that run: the live version's own, else those saved.
    public var runningServices: Set<String> { Set(live?.services ?? revision.map { Array($0.memoryLimitsMB.keys) } ?? []) }

    /// The storage limits its live version runs with: one can only grow from there.
    public var appliedStorageLimitsMB: [String: Int] {
        guard live != nil else { return [:] }
        return Dictionary(services.compactMap { service in service.storageLimitMB.map { (service.name, $0) } }, uniquingKeysWith: { first, _ in first })
    }

    /// The hostnames it answers at, or will once it is deployed.
    public var hostnames: [String] { addresses.isEmpty ? (revision?.addresses.values.map(\.name).sorted() ?? []) : addresses }

    /// A deploy of it runs, or a site put up by hand is being taken over.
    public var busy: Bool { status == "applying" }

    /// The move that runs now.
    public var runningMove: InfrastructureMove? { move.flatMap { $0.state == .running ? $0 : nil } }

    /// The move that failed, while nothing was deployed or moved since.
    public var failedMove: InfrastructureMove? {
        move.flatMap { status == "failed" && $0.state == .failed && $0.deployID == deploy?.id ? $0 : nil }
    }

    /// The services whose host last said they are not well; one its move stopped is said paused.
    public var unwell: [String] {
        health.filter { runningServices.contains($0.key) && !["healthy", "running", "starting", "paused"].contains($0.value) }.keys.sorted()
    }
}

/// What `GET /api/v1/infrastructure/environments` answers.
public struct InfrastructureEnvironments: Equatable {
    public static let path = "api/v1/infrastructure/environments"

    public var environments: [InfrastructureEnvironment]

    public init(environments: [InfrastructureEnvironment]) {
        self.environments = environments
    }

    /// The environments in a payload, nil when it isn't one.
    public static func decode(_ data: Data) -> InfrastructureEnvironments? {
        guard let payload = try? InboxPayload.decoder.decode(Payload.self, from: data), let environments = payload.environments else { return nil }
        return InfrastructureEnvironments(environments: environments.map(\.environment))
    }

    struct Payload: Decodable {
        struct Service: Decodable {
            let memoryMb: Int?
        }

        struct Address: Decodable {
            let name: String?
            let domainProviderAccountId: String?
        }

        struct Revision: Decodable {
            let id: String
            let number: Int
            let savedBy: String?
            let services: [String: Service]?
            let addresses: [String: Address]?
            let createdAt: String?

            var revision: InfrastructureRevision {
                InfrastructureRevision(
                    id: id, number: number, savedBy: savedBy, memoryLimitsMB: (services ?? [:]).compactMapValues(\.memoryMb),
                    addresses: (addresses ?? [:]).compactMapValues { address in
                        address.name.map { EnvironmentAddress(name: $0, accountID: address.domainProviderAccountId) }
                    },
                    createdAt: createdAt.flatMap(SymphonyState.parseDate)
                )
            }
        }

        struct Step: Decodable {
            let title: String
            let state: String?
            let seconds: Int?

            var step: InfrastructureEnvironment.Step {
                InfrastructureEnvironment.Step(title: title, state: state.flatMap(InfrastructureEnvironment.Step.State.init) ?? .pending, seconds: seconds)
            }
        }

        struct Removal: Decodable {
            let state: String?
            let steps: [Step]?
            let cause: String?
        }

        struct Environment: Decodable {
            let id: String
            let repositoryId: String
            let name: String
            let hostId: String?
            let currentRevisionId: String?
            let appliedRevisionId: String?
            let status: String?
            let steps: [Step]?
            let cause: String?
            let updatedAt: String?
            let currentRevision: Revision?
            let health: [String: String]?
            let live: InfrastructureDeploy.Payload?
            let deploy: InfrastructureDeploy.Payload?
            let adoption: String?
            let move: InfrastructureMove.Payload?
            let hostSilent: Bool?
            let hostSilence: String?
            let addressUnanswered: Bool?
            let undoLate: Bool?
            let behind: Int?
            let latestCommit: String?
            let deployableCommit: String?
            let changesWaiting: Bool?
            let removal: Removal?
            let addresses: [String]?
            let memoryMb: Int?
            let services: [EnvironmentDetail.Payload.Service]?
            let missingVariables: [String]?

            var environment: InfrastructureEnvironment {
                InfrastructureEnvironment(
                    id: id, repositoryID: repositoryId, name: name, hostID: hostId, currentRevisionID: currentRevisionId,
                    appliedRevisionID: appliedRevisionId, status: status ?? "draft",
                    steps: (steps ?? []).map(\.step),
                    cause: cause, updatedAt: updatedAt.flatMap(SymphonyState.parseDate), revision: currentRevision?.revision,
                    health: health ?? [:], live: live?.deploy, deploy: deploy?.deploy,
                    adoption: adoption.flatMap(InfrastructureEnvironment.Adoption.init), move: move?.move, hostSilent: hostSilent ?? false, hostSilence: hostSilence,
                    addressUnanswered: addressUnanswered ?? false, undoLate: undoLate ?? false, versionsBehind: behind, latestCommit: latestCommit,
                    deployableCommit: deployableCommit,
                    changesWaiting: changesWaiting ?? false,
                    removal: removal.map {
                        InfrastructureEnvironment.Removal(
                            state: $0.state.flatMap(InfrastructureEnvironment.Removal.State.init) ?? .running, steps: ($0.steps ?? []).map(\.step), cause: $0.cause
                        )
                    },
                    addresses: addresses ?? [], memoryMB: memoryMb, services: (services ?? []).map(\.service), missingVariables: missingVariables ?? []
                )
            }
        }

        let environments: [Environment]?
    }
}
