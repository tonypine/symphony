import Combine
import Foundation

// The Repos page's Infrastructure section (SY-9), as the prototype draws it (`docs/design/prototypes/repos-infrastructure`,
// Page = Repos, Section = Infrastructure): a repository's environments, each saved as a revision through the
// infrastructure module (`docs/design/infrastructure.md`, section 3.3 for the catalogue). With no environment the
// section walks three steps (a host provider account from the pool, a host on it, then the environment: its services,
// its domain and its rollout); Save writes one revision (`POST /api/v1/control/infrastructure/environments`) and nothing
// else. With environments it lists each with its host, its revision and its status, and draws what an apply left: its
// steps while it runs, the environment's URL and each service's health once it is live, its cause once it failed. This
// file says what each card, line and row says, so it is tested without a window.

// MARK: - The environments read

/// A service of an environment's revision: its size, its disk, its public cache. A service the revision lacks is off.
public struct InfrastructureService: Equatable {
    public var size: String?
    public var diskGB: Int?
    public var publicCache: Bool?

    public init(size: String? = nil, diskGB: Int? = nil, publicCache: Bool? = nil) {
        self.size = size
        self.diskGB = diskGB
        self.publicCache = publicCache
    }
}

/// An environment's domain: its name, the domain provider account that owns its zone, and whether that provider is in front.
public struct InfrastructureDomain: Equatable {
    public var name: String
    public var accountID: String?
    public var proxied: Bool

    public init(name: String, accountID: String?, proxied: Bool) {
        self.name = name
        self.accountID = accountID
        self.proxied = proxied
    }
}

/// How a new version replaces the old: the path its health is read on and how long the old one drains.
public struct InfrastructureRollout: Equatable {
    public var healthPath: String?
    public var drainSeconds: Int?

    public init(healthPath: String?, drainSeconds: Int?) {
        self.healthPath = healthPath
        self.drainSeconds = drainSeconds
    }
}

/// One immutable revision of an environment.
public struct InfrastructureRevision: Equatable {
    public var id: String
    public var number: Int
    public var savedBy: String?
    public var services: [String: InfrastructureService]
    public var domain: InfrastructureDomain?
    public var rollout: InfrastructureRollout?
    public var createdAt: Date?

    public init(
        id: String, number: Int, savedBy: String? = nil, services: [String: InfrastructureService] = [:], domain: InfrastructureDomain? = nil,
        rollout: InfrastructureRollout? = nil, createdAt: Date? = nil
    ) {
        self.id = id
        self.number = number
        self.savedBy = savedBy
        self.services = services
        self.domain = domain
        self.rollout = rollout
        self.createdAt = createdAt
    }
}

/// Where one repository runs, as `GET /api/v1/infrastructure/environments` answers it.
public struct InfrastructureEnvironment: Equatable, Identifiable {
    /// A step of an apply under way.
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
    /// What serves does not answer at its address, asked from outside.
    public var addressUnanswered: Bool

    public enum Adoption: String, Equatable {
        case running, failed
    }

    public init(
        id: String, repositoryID: String, name: String, hostID: String?, currentRevisionID: String?, appliedRevisionID: String?,
        status: String, steps: [Step] = [], cause: String? = nil, updatedAt: Date? = nil, revision: InfrastructureRevision? = nil,
        health: [String: String] = [:], live: InfrastructureDeploy? = nil, deploy: InfrastructureDeploy? = nil,
        adoption: Adoption? = nil, move: InfrastructureMove? = nil, hostSilent: Bool = false, addressUnanswered: Bool = false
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
        self.addressUnanswered = addressUnanswered
    }

    /// A version of it serves, whatever its last deploy came to.
    public var serves: Bool { live != nil || status == "live" }

    /// When the version that serves went live; nil for one put up by hand, which served before Symphony knew it.
    public var servesSince: Date? { serves && live?.commit != "" ? live?.finishedAt ?? updatedAt : nil }

    /// The services that run: the live version's own, else those saved.
    public var runningServices: Set<String> { Set(live?.services ?? revision.map { Array($0.services.keys) } ?? []) }

    /// The address that is served: the live version's own, else the one saved.
    public var address: String? { live == nil ? revision?.domain?.name : live?.address }

    /// The services whose host last said they are not well.
    public var unwell: [String] {
        health.filter { runningServices.contains($0.key) && !["healthy", "running", "starting", "paused"].contains($0.value) }.keys.sorted()
    }

    /// The move that runs now.
    public var runningMove: InfrastructureMove? { move.flatMap { $0.state == .running ? $0 : nil } }

    /// The move that failed, while nothing was deployed or moved since.
    public var failedMove: InfrastructureMove? {
        move.flatMap { status == "failed" && $0.state == .failed && $0.deployID == deploy?.id ? $0 : nil }
    }

    /// Its current revision is the one applied.
    public var applied: Bool { currentRevisionID != nil && currentRevisionID == appliedRevisionID }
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
            let size: String?
            let diskGb: Int?
            let publicCache: Bool?
        }

        struct Domain: Decodable {
            let name: String?
            let domainProviderAccountId: String?
            let proxied: Bool?
        }

        struct Rollout: Decodable {
            let healthPath: String?
            let drainSeconds: Int?
        }

        struct Revision: Decodable {
            let id: String
            let number: Int
            let savedBy: String?
            let services: [String: Service]?
            let domain: Domain?
            let rollout: Rollout?
            let createdAt: String?

            var revision: InfrastructureRevision {
                InfrastructureRevision(
                    id: id, number: number, savedBy: savedBy,
                    services: (services ?? [:]).mapValues { InfrastructureService(size: $0.size, diskGB: $0.diskGb, publicCache: $0.publicCache) },
                    domain: domain.flatMap { domain in
                        domain.name.map { InfrastructureDomain(name: $0, accountID: domain.domainProviderAccountId, proxied: domain.proxied ?? false) }
                    },
                    rollout: rollout.map { InfrastructureRollout(healthPath: $0.healthPath, drainSeconds: $0.drainSeconds) },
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
            let addressUnanswered: Bool?

            var environment: InfrastructureEnvironment {
                InfrastructureEnvironment(
                    id: id, repositoryID: repositoryId, name: name, hostID: hostId, currentRevisionID: currentRevisionId,
                    appliedRevisionID: appliedRevisionId, status: status ?? "draft",
                    steps: (steps ?? []).map(\.step),
                    cause: cause, updatedAt: updatedAt.flatMap(SymphonyState.parseDate), revision: currentRevision?.revision,
                    health: health ?? [:], live: live?.deploy, deploy: deploy?.deploy,
                    adoption: adoption.flatMap(InfrastructureEnvironment.Adoption.init), move: move?.move, hostSilent: hostSilent ?? false,
                    addressUnanswered: addressUnanswered ?? false
                )
            }
        }

        let environments: [Environment]?
    }
}

// MARK: - The catalogue

/// A service of the catalogue (v1), in the tiles' order.
public enum InfrastructureCatalogue: String, CaseIterable, Identifiable {
    case site, api, worker, postgres, redis

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .site: "Site"
        case .api: "API"
        case .worker: "Worker"
        case .postgres: "Postgres"
        case .redis: "Redis"
        }
    }

    /// The tile's line under its name.
    public var what: String {
        switch self {
        case .site: "Next.js, ISR, one process per core"
        case .api: "Node, one process per core, a DB pool"
        case .worker: "Background jobs, no public port"
        case .postgres: "One instance, a database per environment"
        case .redis: "Present when the app declares it"
        }
    }

    /// The SF Symbol of its tile.
    public var symbol: String {
        switch self {
        case .site: "globe"
        case .api: "bolt"
        case .worker: "square.stack.3d.up"
        case .postgres: "cylinder"
        case .redis: "shippingbox"
        }
    }

    /// It takes a size (Small, Medium, Large).
    public var sized: Bool { self == .site || self == .api || self == .worker }
    /// It keeps data on a disk.
    public var hasDisk: Bool { self == .postgres }
    /// It keeps data that removing it loses.
    public var holdsData: Bool { self == .postgres || self == .redis }

    /// On in a new environment: Redis and Worker are off.
    public var onByDefault: Bool { self == .site || self == .api || self == .postgres }

    /// The sizes a sized service takes, with their names.
    public static let sizes: [(id: String, title: String)] = [("s", "Small"), ("m", "Medium"), ("l", "Large")]
    public static let defaultDiskGB = 20

    public static func sizeTitle(_ id: String) -> String {
        sizes.first { $0.id == id }?.title ?? id
    }
}

// MARK: - The draft

/// What the person describes before Save: the account, the host, and the environment.
public struct InfrastructureDraft: Equatable {
    /// The host: one that exists, or a new one on the account with a region and a size.
    public enum HostChoice: Equatable {
        case existing(String)
        case new(region: String?, sizeID: String?)
    }

    /// One tile.
    public struct ServiceDraft: Equatable {
        public var on: Bool
        public var size: String
        public var diskGB: Int
        public var publicCache: Bool

        public init(on: Bool, size: String = "s", diskGB: Int = InfrastructureCatalogue.defaultDiskGB, publicCache: Bool = false) {
            self.on = on
            self.size = size
            self.diskGB = diskGB
            self.publicCache = publicCache
        }
    }

    public var repositoryID: String
    public var accountID: String?
    public var host: HostChoice?
    public var name: String
    /// An existing environment's next revision: its name is fixed.
    public var editing: Bool
    public var services: [InfrastructureCatalogue: ServiceDraft]
    public var domainName: String
    public var domainAccountID: String?
    public var proxied: Bool
    public var healthPath: String
    public var drainSeconds: String

    public static let defaultHealthPath = "/health"
    public static let defaultDrainSeconds = "15"

    /// A new environment of `repositoryID` named `name`: the catalogue's defaults, Proxied on.
    public init(repositoryID: String, name: String, accountID: String? = nil, domainAccountID: String? = nil) {
        self.repositoryID = repositoryID
        self.accountID = accountID
        host = nil
        self.name = name
        editing = false
        services = Dictionary(uniqueKeysWithValues: InfrastructureCatalogue.allCases.map { ($0, ServiceDraft(on: $0.onByDefault)) })
        domainName = ""
        self.domainAccountID = domainAccountID
        proxied = true
        healthPath = Self.defaultHealthPath
        drainSeconds = Self.defaultDrainSeconds
    }

    /// The next revision of `environment`, starting from its current one, on its host (whose account is `accountID`).
    public init(editing environment: InfrastructureEnvironment, accountID: String?) {
        self.init(repositoryID: environment.repositoryID, name: environment.name, accountID: accountID)
        editing = true
        host = environment.hostID.map(HostChoice.existing)
        let revision = environment.revision
        for service in InfrastructureCatalogue.allCases {
            let saved = revision?.services[service.rawValue]
            services[service] = ServiceDraft(
                on: saved != nil, size: saved?.size ?? "s", diskGB: saved?.diskGB ?? InfrastructureCatalogue.defaultDiskGB,
                publicCache: saved?.publicCache ?? false
            )
        }
        domainName = revision?.domain?.name ?? ""
        domainAccountID = revision?.domain?.accountID
        proxied = revision?.domain?.proxied ?? true
        healthPath = revision?.rollout?.healthPath ?? Self.defaultHealthPath
        drainSeconds = revision?.rollout?.drainSeconds.map(String.init) ?? Self.defaultDrainSeconds
    }

    /// The services that are on, in the catalogue's order.
    public var onServices: [InfrastructureCatalogue] {
        InfrastructureCatalogue.allCases.filter { services[$0]?.on == true }
    }

    /// The host that exists, nil for a new one or none.
    public var existingHostID: String? {
        if case let .existing(id) = host { return id }
        return nil
    }

    /// The revision's body for `POST /api/v1/control/infrastructure/environments`: a service that is off is absent.
    public func body(savedBy: String) -> [String: Any] {
        var services: [String: Any] = [:]
        for service in onServices {
            let draft = self.services[service] ?? ServiceDraft(on: true)
            var settings: [String: Any] = [:]
            if service.sized { settings["size"] = draft.size }
            if service == .api, draft.publicCache { settings["public_cache"] = true }
            if service.hasDisk { settings["disk_gb"] = draft.diskGB }
            services[service.rawValue] = settings
        }
        var body: [String: Any] = [
            "repository_id": repositoryID, "name": name, "services": services, "saved_by": savedBy,
            "rollout": ["health_path": healthPath.trimmingWhitespace(), "drain_seconds": Int(drainSeconds.trimmingWhitespace()) ?? 0],
        ]
        if let hostID = existingHostID { body["host_id"] = hostID }
        let domain = domainName.trimmingWhitespace()
        if !domain.isEmpty, let account = domainAccountID {
            body["domain"] = ["name": domain, "domain_provider_account_id": account, "proxied": proxied]
        }
        return body
    }

    /// What saving this draft over `revision` loses, one line per piece of data: a service that holds data turned off,
    /// a disk that shrinks. Empty when nothing is lost.
    public func dataLoss(from revision: InfrastructureRevision?) -> [String] {
        guard let revision else { return [] }
        var lost: [String] = []
        for service in InfrastructureCatalogue.allCases where service.holdsData {
            guard let saved = revision.services[service.rawValue] else { continue }
            let draft = services[service]
            if draft?.on != true {
                lost.append("\(service.title) and its data are removed.")
            } else if service.hasDisk, let before = saved.diskGB, let after = draft?.diskGB, after < before {
                lost.append("\(service.title)'s disk shrinks from \(before) GB to \(after) GB.")
            }
        }
        return lost
    }
}

/// A write of the section: the environment's next revision.
public struct InfrastructureEnvironmentSave: Equatable {
    public var draft: InfrastructureDraft
    public var savedBy: String

    public init(draft: InfrastructureDraft, savedBy: String) {
        self.draft = draft
        self.savedBy = savedBy
    }
}

// MARK: - The section's words

/// The step of the walk from no environment to its Save.
public enum InfrastructureStep: String, CaseIterable, Equatable {
    case provider, host, environment

    public var title: String {
        switch self {
        case .provider: "Provider"
        case .host: "Host"
        case .environment: "Environment"
        }
    }
}

/// The section of one repository drawn from one read of the providers, the hosts and the environments.
public struct RepoInfrastructure: Equatable {
    public let providers: InfrastructureProviders
    public let hosts: InfrastructureHosts
    public let environments: InfrastructureEnvironments
    public let now: Date

    public init(providers: InfrastructureProviders, hosts: InfrastructureHosts, environments: InfrastructureEnvironments, now: Date) {
        self.providers = providers
        self.hosts = hosts
        self.environments = environments
        self.now = now
    }

    public static let noEnvironmentTitle = "No environment"
    public static let noEnvironmentLine = "Pick a host from your pool and describe the environment, then deploy to it."
    public static let addEnvironmentTitle = "Add an Environment"
    public static let addAnotherTitle = "Add an Environment…"
    public static let editTitle = "Edit…"
    public static let hostsTitle = "Hosts"
    public static let addProviderTitle = "Add a provider"
    public static let addMachineTitle = "Add a machine"
    public static let settingsPath = "Settings › Infrastructure"
    public static let ownedSettingsPath = "Settings › Infrastructure › Owned"
    public static let chooseHostTitle = "Choose Host"
    public static let describeTitle = "Describe the Environment"
    public static let cancelTitle = "Cancel"
    public static let backTitle = "Back"
    public static let saveTitle = "Save"
    public static let servicesTitle = "Services"
    public static let environmentsTitle = "Environments"
    public static let deployTitle = "Deploy…"
    public static let tryAgainTitle = "Try Again…"
    /// Why Save is off on a new host: nothing creates a host before the apply ticket.
    public static let newHostReason = "Symphony can't create a host yet."
    public static let proxiedOn = "Cloudflare in front: TLS, cache, DDoS absorbed"
    public static let proxiedOff = "Direct to the host"
    public static let drainLine = "the old container stops this long after the new one is healthy"
    public static let newHostLine = "the agent installed by cloud-init on first boot"
    public static let environmentNames = ["production", "staging"]

    // MARK: Reads of the rows

    /// The repository's environments, oldest first.
    public func environments(of repository: String) -> [InfrastructureEnvironment] {
        environments.environments.filter { $0.repositoryID == repository }
    }

    public func host(_ id: String?) -> InfrastructureHost? {
        hosts.hosts.first { $0.id == id }
    }

    /// The provider of the host account `id` and the account.
    public func account(_ id: String?) -> (provider: InfrastructureProvider, account: InfrastructureAccount)? {
        for provider in providers.providers {
            if let account = provider.accounts.first(where: { $0.id == id }) { return (provider, account) }
        }
        return nil
    }

    public func domainAccount(_ id: String?) -> InfrastructureAccount? {
        providers.domainProviders.flatMap(\.accounts).first { $0.id == id }
    }

    /// Every domain provider account, with its provider's name.
    public var domainAccounts: [InfrastructureAccount] { providers.domainProviders.flatMap(\.accounts) }

    /// The repositories with an environment on the host `id`: a query over the environments, never a field of the host.
    public func repositories(on hostID: String) -> [String] {
        var seen: [String] = []
        for environment in environments.environments where environment.hostID == hostID && !seen.contains(environment.repositoryID) {
            seen.append(environment.repositoryID)
        }
        return seen
    }

    /// The name a new environment of `repository` starts with: production, else staging, else the next free one.
    public func newName(for repository: String) -> String {
        let taken = Set(environments(of: repository).map(\.name))
        return Self.environmentNames.first { !taken.contains($0) } ?? "environment-\(taken.count + 1)"
    }

    /// The names the environment step offers for a new environment of `repository`: those it hasn't yet.
    public func names(for repository: String) -> [String] {
        let taken = Set(environments(of: repository).map(\.name))
        let free = Self.environmentNames.filter { !taken.contains($0) }
        return free.isEmpty ? [newName(for: repository)] : free
    }

    // MARK: The provider step

    /// An account of the pool as a card.
    public struct AccountCard: Equatable, Identifiable {
        public let id: String
        public let title: String
        public let symbol: String
        /// "from R$ 103/mo", when the provider has a price.
        public let from: String?
        public let status: DesignTokens.Status
        public let live: Bool
        public let line: String
        public let hosts: String
        public let driver: String
        /// Why it can't be chosen, nil when it can.
        public let disabledReason: String?
    }

    /// Every account at a host provider, in the read's order: a refused one, and Owned with no host to run on, can't
    /// be chosen. A network account is no place to run hosts: it isn't offered. Owned counts its machines (a Windows
    /// PC or a Mac, not the host VM it owns) and offers their host VMs.
    public var accountCards: [AccountCard] {
        providers.providers.filter { !$0.isNetwork }.flatMap { provider in
            provider.accounts.map { account in
                let hosts = hostsOf(account.id)
                let machines = self.hosts.hosts.filter { $0.accountID == account.id && $0.machineID == nil }
                let status: DesignTokens.Status
                let line: String
                var reason: String?
                if account.credentialCheck == "refused" {
                    status = .problem
                    line = ["Refused", account.credentialCheckedAt.map { InfrastructurePage.ago($0, now: now) }].compactMap { $0 }.joined(separator: " · ")
                    reason = account.credentialCheckReason ?? "Its credential was refused."
                } else if provider.isOwned {
                    status = hosts.isEmpty ? .idle : .done
                    line = machines.isEmpty ? "No machine enrolled" : machines.count == 1 ? "1 machine enrolled" : "\(machines.count) machines enrolled"
                    if machines.isEmpty { reason = "No machine enrolled" } else if hosts.isEmpty { reason = "No host yet" }
                } else {
                    status = .done
                    line = account.defaultRegion ?? provider.regions.first ?? provider.name
                }
                let cheapest = provider.sizes.compactMap(\.price).min()
                return AccountCard(
                    id: account.id, title: account.name, symbol: provider.isOwned ? "server.rack" : "cloud",
                    from: cheapest.map { "from \(InfrastructurePage.price($0))" }, status: status, live: status == .done, line: line,
                    hosts: InfrastructurePage.count(hosts.count, "host") ?? "No host yet",
                    driver: provider.isOwned ? "cloud-init you boot" : "driver \(provider.driver)", disabledReason: reason
                )
            }
        }
    }

    /// The account a new walk starts on: the first one that can be chosen.
    public var firstChoosableAccount: String? {
        accountCards.first { $0.disabledReason == nil }?.id
    }

    /// Why Choose Host is off for `accountID`: none picked, or one that can't be chosen.
    public func chooseHostReason(_ accountID: String?) -> String? {
        guard let card = accountCards.first(where: { $0.id == accountID }) else { return "Pick a host provider account." }
        return card.disabledReason
    }

    // MARK: The host step

    /// A host that exists, as a card: its name, its price, what the machine is and what else runs on it, its use and its
    /// heartbeat.
    public struct HostCard: Equatable, Identifiable {
        public let id: String
        public let name: String
        public let price: String?
        public let line: String
        public let memory: Int?
        public let disk: Int?
        public let heartbeat: String
        public let reporting: Bool
    }

    /// A new host's choices: its regions and the sizes with their dated price.
    public struct NewHost: Equatable {
        public struct Size: Equatable, Identifiable {
            public let id: String
            public let spec: String?
            public let price: String?
        }

        public let title: String
        public let regions: [String]
        public let defaultRegion: String?
        public let sizes: [Size]
        /// "list price on 2026-12-03 · the agent installed by cloud-init on first boot".
        public let line: String
    }

    /// The hosts an environment can be put on: a machine's agent owns its host VM and applies no manifest, so a machine
    /// is not offered, its host VM is.
    public func hostCards(_ accountID: String) -> [HostCard] {
        let provider = account(accountID)?.provider
        return hostsOf(accountID).map { host in
            let repositories = repositories(on: host.id)
            let spec = host.machine.map(InfrastructurePage.spec)
            let on = repositories.isEmpty ? "nothing yet" : repositories.joined(separator: ", ")
            let heartbeat = host.lastReportedAt.map { InfrastructurePage.ago($0, now: now) } ?? InfrastructurePage.noHeartbeat
            return HostCard(
                id: host.id, name: host.name, price: host.sizeID.flatMap { provider?.prices[$0] }.map(InfrastructurePage.price),
                line: [spec, on].compactMap { $0 }.joined(separator: " · "), memory: host.memoryPercent, disk: host.diskPercent,
                heartbeat: [host.agentVersion.map { "agent \($0)" }, heartbeat].compactMap { $0 }.joined(separator: " · "),
                reporting: host.lastReportedAt != nil
            )
        }
    }

    /// A new host on `accountID`: none for Owned, whose machines enrol on their own.
    public func newHost(_ accountID: String) -> NewHost? {
        guard let (provider, account) = account(accountID), !provider.isOwned else { return nil }
        let dated = provider.pricesAsOf.map { "list price on \($0)" }
        return NewHost(
            title: "New host on \(account.name)", regions: provider.regions, defaultRegion: account.defaultRegion ?? provider.regions.first,
            sizes: provider.sizes.map { NewHost.Size(id: $0.id, spec: $0.machine.map(InfrastructurePage.spec), price: $0.price.map(InfrastructurePage.price)) },
            line: [dated, Self.newHostLine].compactMap { $0 }.joined(separator: " · ")
        )
    }

    /// The account is Owned: its step offers Add a machine in place of a new host.
    public func isOwned(_ accountID: String?) -> Bool { account(accountID)?.provider.isOwned ?? false }

    /// Why Describe the Environment is off: no host picked, or a new host with no size.
    public func describeReason(_ draft: InfrastructureDraft) -> String? {
        switch draft.host {
        case .existing?: return nil
        case let .new(_, size)?: return size == nil ? "Pick a size." : nil
        case nil: return "Pick a host."
        }
    }

    // MARK: The environment step

    /// "On br-se1-a" and what it costs: the new host's price with its date, ≈ nothing more on a shared host, or the
    /// person's own machine.
    public struct CostLine: Equatable {
        public let host: String
        public let cost: String
    }

    public func cost(_ draft: InfrastructureDraft) -> CostLine? {
        guard let (provider, account) = account(draft.accountID) else { return nil }
        switch draft.host {
        case let .new(_, sizeID?)?:
            let size = provider.sizes.first { $0.id == sizeID }
            let price = size?.price.map(InfrastructurePage.price)
            let dated = provider.pricesAsOf.map { "list price on \($0)" }
            return CostLine(host: "a new \(sizeID) host on \(account.name)", cost: [price, dated].compactMap { $0 }.joined(separator: " · "))
        case let .existing(id)?:
            guard let host = host(id) else { return nil }
            if provider.isOwned { return CostLine(host: host.name, cost: "your machine") }
            let others = repositories(on: id).filter { $0 != draft.repositoryID }
            return CostLine(
                host: host.name, cost: "≈ R$ 0 more · shares \(host.name)" + (others.isEmpty ? "" : " with \(others.joined(separator: ", "))")
            )
        default:
            return nil
        }
    }

    /// The domain account's check, as the Domain provider row shows it: "Checked 5 min ago".
    public func domainCheck(_ accountID: String?) -> (status: DesignTokens.Status, line: String)? {
        guard let account = domainAccount(accountID) else { return nil }
        let age = account.credentialCheckedAt.map { InfrastructurePage.ago($0, now: now) }
        switch account.credentialCheck {
        case "ok": return (.done, ["Checked", age].compactMap { $0 }.joined(separator: " "))
        case "refused": return (.problem, ["Refused", age].compactMap { $0 }.joined(separator: " · "))
        default: return (.idle, "Not checked")
        }
    }

    /// Why Save is off: a new host (nothing creates one yet), or a name, health path or drain that can't be sent.
    public func saveReason(_ draft: InfrastructureDraft) -> String? {
        if case .new? = draft.host { return Self.newHostReason }
        if draft.existingHostID == nil { return "Pick a host." }
        if draft.name.trimmingWhitespace().isEmpty { return "Name the environment." }
        if Int(draft.drainSeconds.trimmingWhitespace()) == nil { return "The drain is a number of seconds." }
        return nil
    }

    // MARK: The environments

    /// Where the repository's environments stand, as the section's head says it.
    public struct Situation: Equatable {
        public let status: DesignTokens.Status
        public let word: String
        public let cause: String?
        public let age: String?
        public let live: Bool

        /// The situation as the providers' situation line draws it.
        public var state: ProvidersPage.State {
            ProvidersPage.State(status: status, word: word, cause: cause ?? "", waits: age, short: word, live: live)
        }
    }

    /// An environment on one line of the table: what serves now, whatever its last deploy came to.
    public struct EnvironmentRow: Equatable, Identifiable {
        public let id: String
        public let name: String
        public let status: DesignTokens.Status
        public let live: Bool
        public let domain: String?
        public let host: String
        public let state: String
        /// The state with the version that serves, where there is room.
        public let versionedState: String
        /// What its button says, which opens the plan; nil while a deploy runs.
        public let deployTitle: String?
        /// Whether its button is the thing to do next.
        public let deployFirst: Bool
        public var notes: [EnvironmentNote] = []
    }

    /// What is said under an environment's line.
    public enum EnvironmentNote: Equatable {
        case deploying(title: String, steps: [InfrastructureEnvironment.Step])
        case failed(title: String, age: String?, steps: [InfrastructureEnvironment.Step], cause: String, output: String?)
        case moving(InfrastructureMove)
        /// The data a move left on the old host: `removable` until a person has it removed.
        case oldCopy(sentence: String, removable: Bool)
        /// What is not done yet after a deploy, or not deployed yet.
        case attention(String)
    }

    /// A service and its health from the host's last report.
    public struct ServiceHealth: Equatable, Identifiable {
        public var id: String { service.rawValue }
        public let service: InfrastructureCatalogue
        public let health: String?
        public let status: DesignTokens.Status
        /// Its container's health, by its host: nobody asked the public address.
        public var said: String { health.map { "\($0) on its host" } ?? "not reported" }
    }

    /// A row of "Where production runs".
    public struct WhereRow: Equatable, Identifiable {
        public var id: String { label }
        public let label: String
        public let value: String
        public let detail: String?
        public let mono: Bool
        public let status: DesignTokens.Status?
        /// Where a click on the value goes.
        public var url: URL? = nil
        /// Whether the site can be moved from it.
        public var movable = false
    }

    /// The head's line: what serves; while nothing does, the first deploy under way or what it came to. Nil before
    /// the first one, which each environment's own line says.
    public func situation(_ repository: String) -> Situation? {
        let environments = environments(of: repository)
        let live = environments.filter(\.serves)
        if let first = live.first {
            // Each of several has its own age, on its line.
            let one = live.count == 1
            if let unsure = live.first(where: { serving($0).status == .problem }) ?? live.first(where: { serving($0).status != .done }) {
                let (status, word) = serving(unsure)
                return Situation(status: status, word: word, cause: on(unsure), age: nil, live: false)
            }
            return Situation(status: .done, word: "Live", cause: one ? on(first) : Self.and(live.map(\.name)), age: one ? first.servesSince.map(age) : nil, live: true)
        }
        if let applying = environments.first(where: { $0.status == "applying" }) {
            return Situation(status: .working, word: Self.applyingWord(applying), cause: on(applying), age: nil, live: true)
        }
        // One that could not be taken over serves as it did, outside Symphony: its line says so.
        return environments.first { $0.status == "failed" && $0.adoption == nil }.map { Situation(status: .problem, word: "Not live", cause: on($0), age: nil, live: false) }
    }

    public func rows(_ repository: String) -> [EnvironmentRow] {
        environments(of: repository).map { environment in
            let applying = environment.status == "applying"
            let failed = environment.status == "failed" && environment.adoption == nil && environment.failedMove == nil
            let well = serving(environment).status == .done
            let age = well ? environment.servesSince.map(age) : nil
            let commit = environment.live.map { String($0.commit.prefix(7)) }.flatMap { $0.isEmpty ? nil : $0 }
            let (status, state): (DesignTokens.Status, String) =
                if environment.serves { serving(environment) } else if applying { (.working, Self.applyingWord(environment)) } else if failed { (.problem, "Not live") } else { (.you, "Not deployed yet") }
            return EnvironmentRow(
                id: environment.id, name: environment.name, status: status, live: applying || (environment.serves && well),
                domain: environment.address, host: host(environment.hostID)?.name ?? environment.hostID ?? "No host",
                state: [state, age].compactMap { $0 }.joined(separator: " · "),
                versionedState: [state, commit, age].compactMap { $0 }.joined(separator: " · "),
                deployTitle: applying ? nil : failed ? Self.tryAgainTitle : Self.deployTitle,
                deployFirst: failed || (!environment.serves && environment.adoption == nil), notes: notes(environment)
            )
        }
    }

    /// How what serves is: "Live" only while its address answers, and its host is heard and says every service is well.
    private func serving(_ environment: InfrastructureEnvironment) -> (status: DesignTokens.Status, word: String) {
        if environment.addressUnanswered { return (.problem, "Not answering") }
        if environment.hostSilent { return (.you, "Host silent") }
        // A move under way that holds the site asks nothing of a person: it is down for maintenance until the switch.
        if let move = environment.runningMove { return move.saving ? (.done, "Live") : (.working, "Down for maintenance") }
        let unwell = environment.unwell
        guard let first = unwell.first else { return (.done, "Live") }
        guard unwell.count == 1 else { return (.problem, "\(unwell.count) services not healthy") }
        return (.problem, "\(InfrastructureCatalogue(rawValue: first)?.title ?? first) \(environment.health[first] ?? "not healthy")")
    }

    private static func applyingWord(_ environment: InfrastructureEnvironment) -> String {
        environment.adoption == .running ? "Taking over" : "Deploying"
    }

    private func notes(_ environment: InfrastructureEnvironment) -> [EnvironmentNote] {
        let version = environment.deploy?.version
        var notes: [EnvironmentNote] = []
        switch environment.status {
        case "applying":
            if let move = environment.runningMove { notes.append(.moving(move)) } else if !environment.steps.isEmpty { notes.append(.deploying(title: ["Deploying", version].compactMap { $0 }.joined(separator: " "), steps: environment.steps)) }
        case "failed" where environment.adoption == .failed:
            notes.append(.failed(
                title: "The site put up by hand was not taken over", age: environment.updatedAt.map(age), steps: [],
                cause: environment.cause ?? "Symphony has no cause for it.", output: nil
            ))
        case "failed" where environment.failedMove != nil:
            notes.append(.failed(
                title: environment.failedMove?.title ?? "", age: environment.failedMove?.finishedAt.map(age), steps: environment.steps.filter { $0.state != .pending },
                cause: environment.cause ?? "Symphony has no cause for it.", output: environment.deploy?.output
            ))
        case "failed":
            let failed = environment.deploy.flatMap { $0.state == "failed" ? $0 : nil }
            notes.append(.failed(
                title: failed?.version.map { "\($0) was not deployed" } ?? "The deploy failed", age: failed?.finishedAt.map(age),
                steps: environment.steps.filter { $0.state != .pending }, cause: environment.cause ?? "Symphony has no cause for it.", output: failed?.output
            ))
        default:
            if let cause = environment.cause { notes.append(.attention(cause)) }
        }
        switch environment.move?.oldCopy {
        case .kept?: notes.append(.oldCopy(sentence: "The old copy of the data is still on \(environment.move?.from ?? "").", removable: true))
        case .removing?: notes.append(.oldCopy(sentence: "Removing the old copy of the data from \(environment.move?.from ?? "").", removable: false))
        case .removed?, nil: break
        }
        if environment.serves, !environment.applied, environment.status != "applying", let revision = environment.revision {
            notes.append(.attention(["Changes saved", revision.createdAt.map(age), "are not deployed yet."].compactMap { $0 }.joined(separator: " ")))
        }
        return notes
    }

    /// "4 h ago": past an hour the minutes only take a line's room.
    private func age(_ date: Date) -> String {
        InfrastructurePage.ago(date, now: now).replacingOccurrences(of: #"( h) \d+ min"#, with: "$1", options: .regularExpression)
    }

    /// The environment "Where … runs" is about: production when it serves, else the first that does.
    public func featured(_ repository: String) -> InfrastructureEnvironment? {
        let live = environments(of: repository).filter(\.serves)
        return live.first { $0.name == "production" } ?? live.first
    }

    /// Each service that runs with its health as its host last said it, which a silent host no longer says.
    public func health(_ environment: InfrastructureEnvironment) -> [ServiceHealth] {
        InfrastructureCatalogue.allCases.filter { environment.runningServices.contains($0.rawValue) }.map { service in
            let health = environment.hostSilent ? nil : environment.health[service.rawValue]
            let status: DesignTokens.Status = switch health {
            case "healthy"?, "running"?: .done
            case "starting"?: .working
            case nil, "paused"?: .idle
            default: .problem
            }
            return ServiceHealth(service: service, health: health, status: status)
        }
    }

    /// The environment's address: its domain over HTTPS.
    public func url(_ environment: InfrastructureEnvironment) -> URL? {
        environment.address.flatMap { URL(string: "https://\($0)") }
    }

    /// "Where production runs": its live version, its provider, its host, its agent, its domain and its rollout. Its services are drawn apart.
    public func whereRows(_ environment: InfrastructureEnvironment) -> [WhereRow] {
        var rows: [WhereRow] = []
        if let live = environment.live {
            rows.append(WhereRow(label: "Version", value: live.version ?? "put up by hand", detail: nil, mono: false, status: nil))
        }
        let host = host(environment.hostID)
        // A machine of one's own has no provider to speak of.
        if let host, let (provider, account) = account(host.accountID), !provider.isOwned {
            rows.append(WhereRow(
                label: "Provider", value: account.name, detail: account.defaultRegion, mono: false, status: InfrastructurePage.checkStatus(account).status
            ))
        }
        if let host {
            let others = repositories(on: host.id).filter { $0 != environment.repositoryID }
            let detail = [host.machine.map(InfrastructurePage.spec), others.isEmpty ? nil : "shared with \(others.joined(separator: ", "))"]
                .compactMap { $0 }.joined(separator: " · ")
            rows.append(WhereRow(label: "Host", value: host.name, detail: detail.isEmpty ? nil : detail, mono: true, status: nil, movable: !moveTargets(environment).isEmpty))
            let heartbeat = host.lastReportedAt.map { "heartbeat \(InfrastructurePage.ago($0, now: now))" } ?? InfrastructurePage.noHeartbeat
            rows.append(WhereRow(
                label: "Agent", value: [host.agentVersion, heartbeat].compactMap { $0 }.joined(separator: " · "), detail: nil, mono: false, status: nil
            ))
        }
        if let url = url(environment) {
            // What is said of a domain is of the one saved, which may be another than the one served.
            let domain = environment.revision?.domain.flatMap { $0.name == environment.address ? $0 : nil }
            let detail = [domain.flatMap { domainAccount($0.accountID)?.name }, domain?.proxied == true ? "proxied" : nil].compactMap { $0 }.joined(separator: ", ")
            rows.append(WhereRow(label: "Domain", value: url.absoluteString, detail: detail.isEmpty ? nil : detail, mono: true, status: nil, url: url))
        }
        if environment.live == nil || environment.applied, let rollout = environment.revision?.rollout {
            let parts = [rollout.healthPath.map { "health \($0)" }, rollout.drainSeconds.map { "drain \($0) s" }].compactMap { $0 }
            if !parts.isEmpty { rows.append(WhereRow(label: "Rollout", value: parts.joined(separator: " · "), detail: nil, mono: false, status: nil)) }
        }
        return rows
    }

    /// "production on br-se1-a".
    private func on(_ environment: InfrastructureEnvironment) -> String {
        "\(environment.name) on \(host(environment.hostID)?.name ?? "a new host")"
    }

    /// The hosts of `accountID` an environment can run on: every one but a machine.
    private func hostsOf(_ accountID: String) -> [InfrastructureHost] {
        hosts.hosts.filter { $0.accountID == accountID && !$0.isMachine }
    }

    /// "production", "production and staging", "a, b and c".
    static func and(_ names: [String]) -> String {
        guard names.count > 1 else { return names.first ?? "" }
        return names.dropLast().joined(separator: ", ") + " and " + (names.last ?? "")
    }
}

// MARK: - The section's reads and writes

/// What Save asks before it sends: the data the new revision loses, named.
public struct InfrastructureDataLoss: Equatable, Identifiable {
    public var id: String { environment }
    public let environment: String
    public let lines: [String]

    public init(environment: String, lines: [String]) {
        self.environment = environment
        self.lines = lines
    }

    public var title: String { "Save \(environment)?" }
    public static let confirmTitle = "Save and Remove the Data"
    public static let cancelTitle = "Cancel"
}

/// The walk under way on one repository: its step and its draft.
public struct InfrastructureFlow: Equatable {
    public var repository: String
    public var step: InfrastructureStep
    public var draft: InfrastructureDraft

    public init(repository: String, step: InfrastructureStep, draft: InfrastructureDraft) {
        self.repository = repository
        self.step = step
        self.draft = draft
    }
}

/// What the section holds while it shows: the last read of the providers, the hosts and the environments, the walk under
/// way, the Save sheet's question, and the engine's refusal of the last Save. Its one write is Save, followed by a read.
@MainActor
public final class RepoInfrastructureModel: ObservableObject {
    @Published public private(set) var section: RepoInfrastructure?
    @Published public private(set) var readError: InfrastructureReadError?
    @Published public private(set) var flow: InfrastructureFlow?
    /// The Save sheet's question while a Save loses data.
    @Published public private(set) var dataLoss: InfrastructureDataLoss?
    @Published public private(set) var saving = false
    /// Why the last Save failed, shown under its button.
    @Published public private(set) var saveError: String?
    /// The plan of the deploy being considered, nil when none is.
    @Published public private(set) var deploySheet: InfrastructureDeploySheet?
    /// The move being considered, nil when none is.
    @Published public private(set) var moveSheet: InfrastructureMoveSheet?
    /// The old copy whose removal is being confirmed.
    @Published public private(set) var oldCopySheet: InfrastructureOldCopySheet?
    /// Why a move could not be stopped.
    @Published public private(set) var stopRefusal: String?
    /// The environment's last move when Move was pressed: another one after it is the one that started.
    private var moveBefore: String?
    private var moveGeneration = 0
    /// Bumped by each plan opened or closed, so an answer to an earlier one changes nothing.
    private var planGeneration = 0
    /// Bumped by each read, so a read that answers after a later one changes nothing.
    private var readGeneration = 0
    /// The environment's last deploy when Deploy was pressed: another one after it is the one that started.
    private var deployBefore: String?
    private lazy var liveReads = InfrastructureLiveReads { [weak self] in await self?.read() }

    private let api: InfrastructureAPI
    private let clock: () -> Date
    private let person: () -> String

    /// `person` names who saves a revision (`saved_by`).
    public init(api: InfrastructureAPI, now: @escaping () -> Date = Date.init, person: @escaping () -> String = { NSUserName() }) {
        self.api = api
        clock = now
        self.person = person
    }

    /// Reads the three lists again and shows what they answer; a failed read shows why, and no earlier read.
    public func read() async {
        readGeneration += 1
        let generation = readGeneration
        async let providers = api.read(InfrastructureProviders.path)
        async let hosts = api.read(InfrastructureHosts.path)
        async let environments = api.read(InfrastructureEnvironments.path)
        let (providersRead, hostsRead, environmentsRead) = await (providers, hosts, environments)
        guard generation == readGeneration else { return }
        switch (providersRead, hostsRead, environmentsRead) {
        case let (.success(providersData), .success(hostsData), .success(environmentsData)):
            guard let providers = InfrastructureProviders.decode(providersData), let hosts = InfrastructureHosts.decode(hostsData),
                let environments = InfrastructureEnvironments.decode(environmentsData)
            else {
                section = nil
                readError = .failed("Symphony's infrastructure couldn't be read")
                return
            }
            section = RepoInfrastructure(providers: providers, hosts: hosts, environments: environments, now: clock())
            readError = nil
            settleDeploy()
            settleMove()
        case let (.failure(error), _, _), let (_, .failure(error), _), let (_, _, .failure(error)):
            section = nil
            readError = error
        }
    }

    /// The section came on screen: it reads, and Symphony's notices read it again until it leaves.
    public func appeared() async { await liveReads.appeared() }

    public func disappeared() { liveReads.disappeared() }

    public func listen(to stream: EventStream) { liveReads.listen(to: stream) }

    @discardableResult
    func noticed(_ notice: EventStreamNotice) -> Task<Void, Never>? { liveReads.noticed(notice) }

    @discardableResult
    func channelChanged(_ state: EventStreamState) -> Task<Void, Never>? { liveReads.channelChanged(state) }

    // MARK: Deploy

    /// Deploy… and Try Again…: the sheet opens and Symphony works out what a deploy of the newest commit would change.
    public func openDeploy(_ environmentID: String) async {
        guard let environment = section?.environments.environments.first(where: { $0.id == environmentID }) else { return }
        planGeneration += 1
        let generation = planGeneration
        deploySheet = InfrastructureDeploySheet(environmentID: environmentID, name: environment.name, readAt: clock())
        let answer = await api.sendDeploy(.planDeploy(environmentID: environmentID))
        guard generation == planGeneration else { return }
        deploySheet?.phase = switch answer {
        case let .success(data): InfrastructureDeployPlan.decode(data).map { .ready($0) } ?? .refused([InfrastructureProblem("Symphony's plan couldn't be read.")])
        case let .failure(refusal): .refused(refusal.problems)
        }
    }

    /// Deploy on the sheet: the commit the plan showed. Its steps show on the section once Symphony took it.
    public func confirmDeploy() async {
        guard let sheet = deploySheet, case let .ready(plan) = sheet.phase else { return }
        let generation = planGeneration
        deployBefore = section?.environments.environments.first { $0.id == sheet.environmentID }?.deploy?.id
        deploySheet?.phase = .starting(plan)
        let answer = await api.sendDeploy(.deploy(environmentID: sheet.environmentID, plan: plan, by: person()))
        if generation == planGeneration {
            switch answer {
            case .success: deploySheet = nil
            case let .failure(refusal) where refusal.unanswered: deploySheet?.phase = .unanswered(plan)
            case let .failure(refusal): deploySheet?.phase = .refused(refusal.problems)
            }
        }
        await read()
    }

    /// An unanswered Deploy that did start shows on its environment's line: its sheet has no more to say.
    private func settleDeploy() {
        guard let sheet = deploySheet, case .unanswered = sheet.phase,
            let deploy = section?.environments.environments.first(where: { $0.id == sheet.environmentID })?.deploy, deploy.id != deployBefore
        else { return }
        dismissDeploy()
    }

    /// Cancel and Close.
    public func dismissDeploy() {
        planGeneration += 1
        deploySheet = nil
    }

    // MARK: Move

    private func environment(_ id: String) -> InfrastructureEnvironment? {
        section?.environments.environments.first { $0.id == id }
    }

    /// Move…: the sheet opens on the first host it can go to, and Symphony works out what that would do.
    public func openMove(_ environmentID: String) async {
        guard let section, let environment = environment(environmentID), let first = section.moveTargets(environment).first else { return }
        moveSheet = InfrastructureMoveSheet(environmentID: environmentID, name: environment.name, targets: section.moveTargets(environment), targetID: first.id)
        await readMove()
    }

    /// Another host on the sheet: what moving there would do.
    public func chooseMoveTarget(_ hostID: String) async {
        guard moveSheet?.targets.contains(where: { $0.id == hostID }) == true else { return }
        moveSheet?.targetID = hostID
        await readMove()
    }

    /// Reads what the move on the sheet would do, again on Check Again.
    public func readMove() async {
        guard let sheet = moveSheet else { return }
        moveGeneration += 1
        let generation = moveGeneration
        moveSheet?.phase = .reading
        let answer = await api.sendDeploy(.planMove(environmentID: sheet.environmentID, hostID: sheet.targetID))
        guard generation == moveGeneration else { return }
        moveSheet?.phase = switch answer {
        case let .success(data):
            InfrastructureMovePlan.decode(data).map { $0.blocked.isEmpty ? .ready($0) : .refused($0.blocked) } ?? .refused(["Symphony's plan couldn't be read."])
        case let .failure(refusal): .refused(refusal.problems.map(\.message))
        }
    }

    /// Move on the sheet, as it was read. Its steps show on the section once Symphony took it.
    public func confirmMove() async {
        guard let sheet = moveSheet, case let .ready(plan) = sheet.phase else { return }
        let generation = moveGeneration
        moveBefore = environment(sheet.environmentID)?.move?.id
        stopRefusal = nil
        moveSheet?.phase = .starting(plan)
        let answer = await api.sendDeploy(.move(environmentID: sheet.environmentID, hostID: sheet.targetID, confirmed: plan.digest, by: person()))
        if generation == moveGeneration {
            switch answer {
            case .success: moveSheet = nil
            case let .failure(refusal) where refusal.unanswered: moveSheet?.phase = .unanswered
            case let .failure(refusal): moveSheet?.phase = .refused(refusal.problems.map(\.message))
            }
        }
        await read()
    }

    private func settleMove() {
        if section?.environments.environments.contains(where: { $0.runningMove?.canStop == true }) != true { stopRefusal = nil }
        guard let sheet = moveSheet, sheet.phase == .unanswered, let move = environment(sheet.environmentID)?.move, move.id != moveBefore else { return }
        dismissMove()
    }

    public func dismissMove() {
        moveGeneration += 1
        moveSheet = nil
    }

    /// Stop the Move: the site stays on its old host, and saves there again.
    public func stopMove(_ moveID: String) async {
        let answer = await api.send(.stopMove(moveID: moveID, by: person()))
        await read()
        stopRefusal = switch answer {
        case .done: nil
        case let .refused(message), let .failed(message): message
        }
    }

    /// Remove… on the old copy of the data: asks first.
    public func askRemoveOldCopy(_ environmentID: String) {
        guard let environment = environment(environmentID), let move = environment.move, move.oldCopy == .kept else { return }
        oldCopySheet = InfrastructureOldCopySheet(moveID: move.id, site: "\(environment.repositoryID) \(environment.name)", host: move.from)
    }

    public func confirmRemoveOldCopy() async {
        guard let sheet = oldCopySheet, sheet.phase != .sending else { return }
        oldCopySheet?.phase = .sending
        switch await api.send(.removeOldCopy(moveID: sheet.moveID, confirmed: sheet.site, by: person())) {
        case .done: oldCopySheet = nil
        case let .refused(message), let .failed(message): oldCopySheet?.phase = .refused(message)
        }
        await read()
    }

    public func dismissRemoveOldCopy() {
        guard oldCopySheet?.phase != .sending else { return }
        oldCopySheet = nil
    }

    /// The walk on `repository`, nil when another repository's (or none) is under way.
    public func flow(for repository: String) -> InfrastructureFlow? {
        flow?.repository == repository ? flow : nil
    }

    /// Add an Environment: the first step, on the first account that can be chosen.
    public func add(_ repository: String) {
        guard let section else { return }
        let draft = InfrastructureDraft(
            repositoryID: repository, name: section.newName(for: repository), accountID: section.firstChoosableAccount,
            domainAccountID: section.domainAccounts.first?.id
        )
        flow = InfrastructureFlow(repository: repository, step: .provider, draft: draft)
        saveError = nil
    }

    /// Edit…: the environment step, from the environment's current revision.
    public func edit(_ environment: InfrastructureEnvironment) {
        let account = section?.host(environment.hostID)?.accountID
        var draft = InfrastructureDraft(editing: environment, accountID: account)
        if draft.domainAccountID == nil { draft.domainAccountID = section?.domainAccounts.first?.id }
        flow = InfrastructureFlow(repository: environment.repositoryID, step: .environment, draft: draft)
        saveError = nil
    }

    /// Cancel: back to the section as the read shows it.
    public func cancel() {
        flow = nil
        dataLoss = nil
        saveError = nil
        dismissDeploy()
        dismissMove()
    }

    /// Picks the account `id`; a refused one, or Owned with no machine, can't be picked.
    public func choose(account id: String) {
        guard var flow, section?.accountCards.first(where: { $0.id == id })?.disabledReason == nil else { return }
        if flow.draft.accountID != id { flow.draft.host = nil }
        flow.draft.accountID = id
        self.flow = flow
    }

    /// Picks a host that exists.
    public func choose(host id: String) {
        guard var flow else { return }
        flow.draft.host = .existing(id)
        self.flow = flow
    }

    /// Picks a new host on the account, with `region` and `size` (the account's region and its first size by default).
    public func chooseNewHost(region: String? = nil, size: String? = nil) {
        guard var flow, let new = section?.newHost(flow.draft.accountID ?? "") else { return }
        let current: (String?, String?) = if case let .new(region, size)? = flow.draft.host { (region, size) } else { (nil, nil) }
        flow.draft.host = .new(region: region ?? current.0 ?? new.defaultRegion, sizeID: size ?? current.1 ?? new.sizes.first?.id)
        self.flow = flow
    }

    /// Choose Host, Describe the Environment: the next step, once the current one is answered.
    public func next() {
        guard var flow, let section else { return }
        switch flow.step {
        case .provider:
            guard section.chooseHostReason(flow.draft.accountID) == nil else { return }
            flow.step = .host
        case .host:
            guard section.describeReason(flow.draft) == nil else { return }
            flow.step = .environment
        case .environment:
            return
        }
        self.flow = flow
    }

    /// Back: the step before; from the first, Cancel. An edit's environment step goes back to the section.
    public func back() {
        guard var flow else { return }
        switch flow.step {
        case .provider: cancel()
            return
        case .host: flow.step = .provider
        case .environment:
            if flow.draft.editing {
                cancel()
                return
            }
            flow.step = .host
        }
        self.flow = flow
    }

    /// Changes the draft in place.
    public func update(_ change: (inout InfrastructureDraft) -> Void) {
        guard var flow else { return }
        change(&flow.draft)
        self.flow = flow
        saveError = nil
    }

    /// Save: asks in the sheet first when the revision loses data, else sends it.
    public func save() async {
        guard let flow, let section, section.saveReason(flow.draft) == nil, !saving else { return }
        let current = section.environments(of: flow.repository).first { $0.name == flow.draft.name }?.revision
        let lost = flow.draft.dataLoss(from: current)
        if !lost.isEmpty {
            dataLoss = InfrastructureDataLoss(environment: flow.draft.name, lines: lost)
            return
        }
        await send(flow.draft)
    }

    /// The Save sheet's confirmation: sends the revision that loses the named data.
    public func confirmDataLoss() async {
        guard dataLoss != nil, let flow else { return }
        dataLoss = nil
        await send(flow.draft)
    }

    /// The Save sheet's Cancel: nothing is sent, the draft stays.
    public func dismissDataLoss() {
        dataLoss = nil
    }

    private func send(_ draft: InfrastructureDraft) async {
        saving = true
        saveError = nil
        let answer = await api.send(.saveEnvironment(InfrastructureEnvironmentSave(draft: draft, savedBy: person())))
        saving = false
        switch answer {
        case .done:
            flow = nil
        case let .refused(message), let .failed(message):
            saveError = message
        }
        await read()
    }
}
