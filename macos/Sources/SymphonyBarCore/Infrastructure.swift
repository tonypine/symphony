import Foundation

// Settings › Infrastructure (SY-8): the infrastructure module's reads (`GET /api/v1/infrastructure/providers` and
// `/hosts`) and its writes (`POST /api/v1/control/infrastructure/*`), as the engine's README lists them. The page shows
// what the last read answered and nothing else: every write is followed by a fresh read.

/// A credential field a provider row declares: its name (`api_key`), and whether its value is a secret.
public struct InfrastructureCredentialField: Equatable, Hashable {
    public var name: String
    public var secret: Bool

    public init(name: String, secret: Bool = true) {
        self.name = name
        self.secret = secret
    }

    /// The field's label: its name in words, an `api` read as API. `api_key` is "API key", `secret_key` "Secret key".
    public var label: String {
        let words = name.split(separator: "_").map { $0 == "api" ? "API" : String($0) }
        guard let first = words.first else { return name }
        let head = first == "API" ? first : first.prefix(1).uppercased() + first.dropFirst()
        return ([head] + words.dropFirst()).joined(separator: " ")
    }
}

/// An account at a host provider or a domain provider, as the providers read answers it.
public struct InfrastructureAccount: Equatable, Identifiable {
    public var id: String
    public var name: String
    public var defaultRegion: String?
    /// `ok`, `refused`, or nil for an account nothing checks (Owned).
    public var credentialCheck: String?
    public var credentialCheckReason: String?
    public var credentialCheckedAt: Date?
    public var zones: [String]

    public init(
        id: String, name: String, defaultRegion: String? = nil, credentialCheck: String? = nil, credentialCheckReason: String? = nil,
        credentialCheckedAt: Date? = nil, zones: [String] = []
    ) {
        self.id = id
        self.name = name
        self.defaultRegion = defaultRegion
        self.credentialCheck = credentialCheck
        self.credentialCheckReason = credentialCheckReason
        self.credentialCheckedAt = credentialCheckedAt
        self.zones = zones
    }
}

/// A host provider (Magalu Cloud, Locaweb Cloud, Owned) or a domain provider (Cloudflare): a row of data, with the
/// credential fields an account at it needs, its regions and sizes, and our accounts at it.
public struct InfrastructureProvider: Equatable, Identifiable {
    /// A size a new host can have: what the machine is and its monthly list price.
    public struct Size: Equatable, Identifiable {
        public var id: String
        public var machine: InfrastructureHost.Machine?
        public var price: Double?

        public init(id: String, machine: InfrastructureHost.Machine? = nil, price: Double? = nil) {
            self.id = id
            self.machine = machine
            self.price = price
        }
    }

    public var id: String
    public var name: String
    public var driver: String
    /// What the provider is for: `host`, or `network` (a tailnet machines join, Tailscale).
    public var role: String
    public var credentialFields: [InfrastructureCredentialField]
    public var regions: [String]
    /// Each size's id and its monthly list price in reais, when the row has one.
    public var prices: [String: Double]
    public var accounts: [InfrastructureAccount]
    /// The sizes in the row's order.
    public var sizes: [Size]
    /// The day the row's prices are from (`2026-12-03`).
    public var pricesAsOf: String?

    public init(
        id: String, name: String, driver: String, role: String = "host", credentialFields: [InfrastructureCredentialField] = [],
        regions: [String] = [], prices: [String: Double] = [:], accounts: [InfrastructureAccount] = [], sizes: [Size] = [],
        pricesAsOf: String? = nil
    ) {
        self.id = id
        self.name = name
        self.driver = driver
        self.role = role
        self.credentialFields = credentialFields
        self.regions = regions
        self.prices = prices
        self.accounts = accounts
        self.sizes = sizes
        self.pricesAsOf = pricesAsOf
    }

    /// Owned: the person's own machines, with no API and no credential.
    public var isOwned: Bool { driver == "none" }

    /// A network: a tailnet a machine joins at enrolment, not a place hosts run.
    public var isNetwork: Bool { role == "network" }
}

/// What `GET /api/v1/infrastructure/providers` answers: the host providers and the domain providers, each with its
/// accounts.
public struct InfrastructureProviders: Equatable {
    public static let path = "api/v1/infrastructure/providers"

    public var providers: [InfrastructureProvider]
    public var domainProviders: [InfrastructureProvider]

    public init(providers: [InfrastructureProvider], domainProviders: [InfrastructureProvider]) {
        self.providers = providers
        self.domainProviders = domainProviders
    }

    /// The providers in a payload, nil when it isn't one.
    public static func decode(_ data: Data) -> InfrastructureProviders? {
        guard let payload = try? InboxPayload.decoder.decode(Payload.self, from: data), let providers = payload.providers else { return nil }
        return InfrastructureProviders(
            providers: providers.map(\.provider), domainProviders: (payload.domainProviders ?? []).map(\.provider)
        )
    }

    struct Payload: Decodable {
        struct Field: Decodable {
            let name: String
            let secret: Bool?
        }

        struct Size: Decodable {
            let id: String
            let vcpu: Int?
            let ramGb: Double?
            let diskGb: Double?
            let priceBrlPerMonth: Double?
        }

        struct Account: Decodable {
            let id: String
            let name: String
            let defaultRegion: String?
            let credentialCheck: String?
            let credentialCheckReason: String?
            let credentialCheckedAt: String?
            let zones: [String]?
        }

        struct Provider: Decodable {
            let id: String
            let name: String
            let driver: String?
            let role: String?
            let credentialFields: [Field]?
            let regions: [String]?
            let sizes: [Size]?
            let pricesAsOf: String?
            let accounts: [Account]?

            var provider: InfrastructureProvider {
                InfrastructureProvider(
                    id: id, name: name, driver: driver ?? "", role: role ?? "host",
                    credentialFields: (credentialFields ?? []).map { InfrastructureCredentialField(name: $0.name, secret: $0.secret ?? true) },
                    regions: regions ?? [],
                    prices: Dictionary((sizes ?? []).compactMap { size in size.priceBrlPerMonth.map { (size.id, $0) } }, uniquingKeysWith: { a, _ in a }),
                    accounts: (accounts ?? []).map {
                        InfrastructureAccount(
                            id: $0.id, name: $0.name, defaultRegion: $0.defaultRegion, credentialCheck: $0.credentialCheck,
                            credentialCheckReason: $0.credentialCheckReason,
                            credentialCheckedAt: $0.credentialCheckedAt.flatMap(SymphonyState.parseDate), zones: $0.zones ?? []
                        )
                    },
                    sizes: (sizes ?? []).map { size in
                        InfrastructureProvider.Size(
                            id: size.id,
                            machine: size.vcpu.map { InfrastructureHost.Machine(vcpu: $0, ramGB: size.ramGb ?? 0, diskGB: size.diskGb ?? 0) },
                            price: size.priceBrlPerMonth
                        )
                    },
                    pricesAsOf: pricesAsOf
                )
            }
        }

        let providers: [Provider]?
        let domainProviders: [Provider]?
    }
}

/// A machine the Symphony agent runs on, as `GET /api/v1/infrastructure/hosts` answers it.
public struct InfrastructureHost: Equatable, Identifiable {
    /// What the agent last said the machine is.
    public struct Machine: Equatable {
        public var vcpu: Int
        public var ramGB: Double
        public var diskGB: Double

        public init(vcpu: Int, ramGB: Double, diskGB: Double) {
            self.vcpu = vcpu
            self.ramGB = ramGB
            self.diskGB = diskGB
        }
    }

    public var id: String
    public var name: String
    public var accountID: String
    /// `person` for a machine the person booted and enrolled (Owned), `symphony` for one Symphony created.
    public var createdBy: String?
    public var sizeID: String?
    public var enrolledAt: Date?
    /// When its agent last reported: its heartbeat. Nil for a host that never reported.
    public var lastReportedAt: Date?
    public var machine: Machine?
    /// The repositories with an environment on it.
    public var repositories: [String]
    public var agentVersion: String?
    /// What the machine's last report said it uses: memory in MB and disk in GB.
    public var ramUsedMB: Double?
    public var diskUsedGB: Double?
    /// Each service's health in the last report (`healthy`, `running`, `unhealthy`), by service.
    public var services: [String: String]
    /// `machine` for a Windows PC whose agent owns a host VM; `host` for a host (a host VM among them).
    public var kind: String
    /// The machine a host VM runs on; nil for any other host.
    public var machineID: String?
    /// The engine's status beside the heartbeat: "Restarting host", "Recreating host", "Machine offline"; nil when none.
    public var status: String?
    /// A machine's host VM as Hyper-V showed it in the machine's last report ("Running", "Off", "Missing").
    public var hostVMState: String?

    public init(
        id: String, name: String, accountID: String, createdBy: String? = nil, sizeID: String? = nil, enrolledAt: Date? = nil,
        lastReportedAt: Date? = nil, machine: Machine? = nil, repositories: [String] = [], agentVersion: String? = nil,
        ramUsedMB: Double? = nil, diskUsedGB: Double? = nil, services: [String: String] = [:], kind: String = "host",
        machineID: String? = nil, status: String? = nil, hostVMState: String? = nil
    ) {
        self.id = id
        self.name = name
        self.accountID = accountID
        self.createdBy = createdBy
        self.sizeID = sizeID
        self.enrolledAt = enrolledAt
        self.lastReportedAt = lastReportedAt
        self.machine = machine
        self.repositories = repositories
        self.agentVersion = agentVersion
        self.ramUsedMB = ramUsedMB
        self.diskUsedGB = diskUsedGB
        self.services = services
        self.kind = kind
        self.machineID = machineID
        self.status = status
        self.hostVMState = hostVMState
    }

    /// A Windows PC whose agent owns a host VM.
    public var isMachine: Bool { kind == "machine" }

    /// Memory and disk in use, in percent of the machine, when its report says both.
    public var memoryPercent: Int? {
        guard let used = ramUsedMB, let total = machine?.ramGB, total > 0 else { return nil }
        return Int((used / (total * 1024) * 100).rounded())
    }

    public var diskPercent: Int? {
        guard let used = diskUsedGB, let total = machine?.diskGB, total > 0 else { return nil }
        return Int((used / total * 100).rounded())
    }
}

/// What `GET /api/v1/infrastructure/hosts` answers.
public struct InfrastructureHosts: Equatable {
    public static let path = "api/v1/infrastructure/hosts"

    public var hosts: [InfrastructureHost]

    public init(hosts: [InfrastructureHost]) {
        self.hosts = hosts
    }

    /// The hosts in a payload, nil when it isn't one.
    public static func decode(_ data: Data) -> InfrastructureHosts? {
        guard let payload = try? InboxPayload.decoder.decode(Payload.self, from: data), let hosts = payload.hosts else { return nil }
        return InfrastructureHosts(hosts: hosts.map { host in
            InfrastructureHost(
                id: host.id, name: host.name, accountID: host.providerAccountId, createdBy: host.createdBy, sizeID: host.sizeId,
                enrolledAt: host.enrolledAt.flatMap(SymphonyState.parseDate),
                lastReportedAt: host.lastReportedAt.flatMap(SymphonyState.parseDate),
                machine: host.lastReport.flatMap { report in
                    report.vcpu.map { InfrastructureHost.Machine(vcpu: $0, ramGB: report.ramGb ?? 0, diskGB: report.diskGb ?? 0) }
                },
                repositories: host.repositories ?? [], agentVersion: host.agentVersion, ramUsedMB: host.lastReport?.ramUsedMb,
                diskUsedGB: host.lastReport?.diskUsedGb, services: host.lastReport?.services ?? [:], kind: host.kind ?? "host",
                machineID: host.machineId, status: host.status, hostVMState: host.lastReport?.hostVm?.state
            )
        })
    }

    struct Payload: Decodable {
        struct Report: Decodable {
            let vcpu: Int?
            let ramGb: Double?
            let diskGb: Double?
            let ramUsedMb: Double?
            let diskUsedGb: Double?
            let services: [String: String]?
            let hostVm: HostVM?
        }

        struct HostVM: Decodable {
            let state: String?
        }

        struct Host: Decodable {
            let id: String
            let name: String
            let providerAccountId: String
            let createdBy: String?
            let sizeId: String?
            let enrolledAt: String?
            let lastReportedAt: String?
            let lastReport: Report?
            let repositories: [String]?
            let agentVersion: String?
            let kind: String?
            let machineId: String?
            let status: String?
        }

        let hosts: [Host]?
    }
}

/// Which list an account is on: Hosts (an account at a host provider), Networks (at a network provider) or Domains (at
/// a domain provider).
public enum InfrastructureKind: String, Equatable, CaseIterable {
    case host, network, domain

    /// The control API's `kind`: a network provider is a row of the host providers' table.
    public var apiKind: String { self == .domain ? "domain" : "host" }
}

/// A write of the page, one `POST /api/v1/control/infrastructure/*` each.
public enum InfrastructureControl: Equatable {
    /// Adds an account, only once its credential passes the driver's check (`require_accepted_check`).
    case addAccount(kind: InfrastructureKind, providerID: String, name: String, region: String?, credentials: [String: String])
    /// Checks an account's credential again.
    case check(kind: InfrastructureKind, accountID: String)
    /// Removes an account; refused while a host or an environment uses it.
    case remove(kind: InfrastructureKind, accountID: String)
    /// Mints an enrolment token under the account `ownerID` (Owned), with the user-data a machine boots with.
    case mintEnrolmentToken(ownerID: String)
    /// Saves an environment's next revision (the Repos page's Infrastructure section, SY-9).
    case saveEnvironment(InfrastructureEnvironmentSave)
    /// Has the machine restart its host VM, a Director move the host's ledger records.
    case restartHost(hostID: String)
    /// Has the machine recreate its host VM from its image; the sandboxes on it are lost.
    case recreateHost(hostID: String)

    public static let prefix = "api/v1/control/infrastructure/"

    public var path: String {
        switch self {
        case .addAccount: Self.prefix + "provider_accounts"
        case let .check(_, id): Self.prefix + "provider_accounts/\(id)/check"
        case let .remove(_, id): Self.prefix + "provider_accounts/\(id)/remove"
        case .mintEnrolmentToken: Self.prefix + "hosts/enrolment_tokens"
        case .saveEnvironment: Self.prefix + "environments"
        case let .restartHost(id): Self.prefix + "hosts/\(id)/restart"
        case let .recreateHost(id): Self.prefix + "hosts/\(id)/recreate"
        }
    }

    public var body: [String: Any] {
        switch self {
        case let .addAccount(kind, providerID, name, region, credentials):
            var body: [String: Any] = [
                "kind": kind.apiKind, "provider_id": providerID, "name": name, "credentials": credentials, "require_accepted_check": true,
            ]
            if let region { body["default_region"] = region }
            return body
        case let .check(kind, _), let .remove(kind, _):
            return ["kind": kind.apiKind]
        case let .mintEnrolmentToken(ownerID):
            return ["owner_id": ownerID]
        case let .saveEnvironment(save):
            return save.draft.body(savedBy: save.savedBy)
        case .restartHost, .recreateHost:
            return [:]
        }
    }

    /// What a failure line starts with.
    public var failurePrefix: String {
        switch self {
        case .addAccount: "Couldn't add the account"
        case .check: "Couldn't check the account"
        case .remove: "Couldn't remove the account"
        case .mintEnrolmentToken: "Couldn't make an enrolment token"
        case .saveEnvironment: "Couldn't save the environment"
        case .restartHost: "Couldn't restart the host"
        case .recreateHost: "Couldn't recreate the host"
        }
    }
}

/// A minted enrolment token, the cloud-init user-data that carries it, and the PowerShell command that installs the
/// agent on a Windows PC with it (empty from a Symphony older than machines).
public struct InfrastructureEnrolment: Equatable {
    public var token: String
    public var expiresAt: Date?
    public var userData: String
    public var windowsCommand: String

    public init(token: String, expiresAt: Date?, userData: String, windowsCommand: String = "") {
        self.token = token
        self.expiresAt = expiresAt
        self.userData = userData
        self.windowsCommand = windowsCommand
    }

    static func decode(_ data: Data) -> InfrastructureEnrolment? {
        struct Payload: Decodable {
            let token: String
            let expiresAt: String?
            let userData: String?
            let windowsCommand: String?
        }
        guard let payload = try? InboxPayload.decoder.decode(Payload.self, from: data) else { return nil }
        return InfrastructureEnrolment(
            token: payload.token, expiresAt: payload.expiresAt.flatMap(SymphonyState.parseDate), userData: payload.userData ?? "",
            windowsCommand: payload.windowsCommand ?? ""
        )
    }
}

/// What a write answered: done (with its body), refused with the engine's own sentence, or failed.
public enum InfrastructureAnswer: Equatable {
    case done(Data)
    /// The engine refused it; the message is its own ("The API key was refused (401).", "br-se1-a still uses this
    /// account.").
    case refused(String)
    case failed(String)
}

/// Where the page's requests go: the base URL and the control token, nil while neither is known.
public struct InfrastructureEndpoint: Equatable {
    public var base: URL
    public var token: String?

    public init(base: URL, token: String?) {
        self.base = base
        self.token = token
    }
}

/// The page's requests: the two reads and the writes, through one transport.
public struct InfrastructureAPI {
    public static let timeout: TimeInterval = 20

    public var endpoint: () -> InfrastructureEndpoint?
    public var transport: ControlAPI.Transport

    public init(endpoint: @escaping () -> InfrastructureEndpoint?, transport: @escaping ControlAPI.Transport) {
        self.endpoint = endpoint
        self.transport = transport
    }

    /// The read of `path`: its body, or why there is none.
    public func read(_ path: String) async -> Result<Data, InfrastructureReadError> {
        guard let endpoint = endpoint() else { return .failure(.unreachable) }
        let request = URLRequest(
            url: endpoint.base.appendingPathComponent(path), cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: Self.timeout
        )
        guard let (data, response) = try? await transport(request) else { return .failure(.unreachable) }
        switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
        case 200: return .success(data)
        case 404: return .failure(.unsupported)
        case let status: return .failure(.failed("Symphony answered the infrastructure read with HTTP \(status)"))
        }
    }

    /// Sends `control` with the control token.
    public func send(_ control: InfrastructureControl) async -> InfrastructureAnswer {
        guard let endpoint = endpoint() else { return .failed("\(control.failurePrefix): Symphony isn't answering") }
        guard let token = endpoint.token else { return .failed("\(control.failurePrefix): no control token") }
        var request = URLRequest(
            url: endpoint.base.appendingPathComponent(control.path), cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: Self.timeout
        )
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try? JSONSerialization.data(withJSONObject: control.body, options: [.sortedKeys])
        guard let (data, response) = try? await transport(request) else {
            return .failed("\(control.failurePrefix): nothing answered at \(endpoint.base.absoluteString)")
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 200 { return .done(data) }
        if let message = Self.errorMessage(data) { return .refused(message) }
        return .failed("\(control.failurePrefix): HTTP \(status)")
    }

    static func errorMessage(_ data: Data) -> String? {
        struct Payload: Decodable {
            struct Failure: Decodable {
                let message: String?
            }

            let error: Failure?
        }
        guard let message = (try? JSONDecoder().decode(Payload.self, from: data))?.error?.message?.trimmingWhitespace(), !message.isEmpty
        else { return nil }
        return message
    }
}

/// Why a read has no body: nothing answered, a Symphony older than the reads, or another answer.
public enum InfrastructureReadError: Error, Equatable {
    case unreachable
    case unsupported
    case failed(String)
}
