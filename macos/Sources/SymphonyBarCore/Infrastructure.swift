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

/// A site live on a host: the memory it is given with its data's, and how much its data holds, nil while its host has not
/// measured it.
public struct InfrastructureSite: Equatable {
    public var name: String
    public var memoryMB: Int?
    public var dataBytes: Int?

    public init(name: String, memoryMB: Int?, dataBytes: Int?) {
        self.name = name
        self.memoryMB = memoryMB
        self.dataBytes = dataBytes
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

    /// What a silent machine leaves to know: its VMs that still report, by name, none when nothing on it is heard.
    public struct Silence: Equatable {
        public var reportingVMs: [String]

        public init(reportingVMs: [String] = []) {
            self.reportingVMs = reportingVMs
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
    /// `machine` for a Windows PC or a Mac whose agent owns a host VM; `host` for a host (a host VM among them).
    public var kind: String
    /// The machine a host VM runs on; nil for any other host.
    public var machineID: String?
    /// The engine's status beside the heartbeat: "Restarting host", "Recreating host", "Machine offline", "Agent not reporting", "Takes no work: "
    /// and what to do about it, "Takes no macOS job: " and why; nil when none.
    public var status: String?
    /// The machine, or a host VM with its machine, is not heard, as the engine says it beside the words of `status`; nil
    /// while it is.
    public var silence: Silence?
    /// A machine's first host VM as Hyper-V or tart showed it in the machine's last report ("Running", "Off", "Missing").
    public var hostVMState: String?
    /// A host VM's settings, or those a machine with no host VM yet makes its first with: the ones it has, a change
    /// waiting or being applied, why the last change failed, and what each may be beside the machine's other VMs (nil
    /// before the machine said what it has).
    public var vmSettings: InfrastructureVMSettings?
    public var vmSettingsWanted: InfrastructureVMSettings?
    public var vmSettingsFailed: String?
    public var vmSettingsLimits: InfrastructureVMSettingsLimits?
    /// How much work a host that takes runs holds at once; nil for one that takes none.
    public var workLimits: InfrastructureWorkLimits?
    /// The system it runs; nil while the engine does not know it.
    public var system: HostSystem?
    /// It reported what runs it can take.
    public var takesRuns: Bool
    /// A VM's own name on its machine, which a person's Rename… does not change; nil for any other host.
    public var vmName: String?
    /// What a Recreate erases, in the engine's words; nil for a host nothing recreates. A machine has one only while it
    /// holds a VM another pairing made.
    public var recreate: InfrastructureErasure?
    /// What stopping a host VM takes offline, in the engine's words; nil for any other host and for one that is stopped.
    public var stop: InfrastructureErasure?
    /// What Replace does, as a person confirms it; nil for a host it is not offered on.
    public var replace: InfrastructureErasure?
    /// Why the host VM can't be replaced now; nil when it can, or Replace isn't offered.
    public var replaceRefusal: String?
    /// A host VM a person stopped: it stays so until one starts it.
    public var isStopped: Bool
    /// What one more VM on a machine is offered; nil for any other host, and before the machine said what it has.
    public var newVM: InfrastructureNewVMOffer?
    /// The sites live on it.
    public var sites: [InfrastructureSite]
    /// Whose turn it is at its desktop, a Mac's; nil while it is nobody's.
    public var desktop: InfrastructureDesktop?
    /// Why the machine could not carry out the step for this VM (making, restarting, recreating…); nil when it could, or is at it.
    public var stepFailed: String?
    /// What a Mac's job VM is made with as a person set it; nil when nobody did, and the engine's defaults hold.
    public var jobVM: InfrastructureJobVMSettings?
    /// Where a Mac's network fence for its job VMs stands, as its agent last said; nil for any other machine.
    public var jobVMFence: InfrastructureJobVMFence?
    /// What a Mac makes its ticket VMs with; nil for any other machine, and from a Symphony older than it.
    public var ticketVM: InfrastructureTicketVMSettings?
    /// The VMs a Mac made for tickets and for GitHub jobs; nil while its agent is older than saying them.
    public var macosVMs: [InfrastructureMacVM]?
    /// What a Mac makes its VMs from; nil while its agent is older than saying it.
    public var macosImage: InfrastructureMacImage?
    /// A machine whose first VM was deleted: it is not made again.
    public var firstVMDeleted: Bool
    /// What Delete… on a host VM asks; nil when it can't be deleted now, or isn't a host VM.
    public var delete: InfrastructureErasure?
    /// Why the host VM can't be deleted now; nil when it can, or Delete… isn't offered.
    public var deleteRefusal: String?
    /// What it and each VM its Mac made used over the last day; empty from an agent, or a Symphony, older than the reading.
    public var usage: [InfrastructureUsage]
    /// The warnings of what they use that stand, oldest first.
    public var usageWarnings: [InfrastructureUsageWarning]

    public init(
        id: String, name: String, accountID: String, createdBy: String? = nil, sizeID: String? = nil, enrolledAt: Date? = nil,
        lastReportedAt: Date? = nil, machine: Machine? = nil, repositories: [String] = [], agentVersion: String? = nil,
        ramUsedMB: Double? = nil, diskUsedGB: Double? = nil, services: [String: String] = [:], kind: String = "host",
        machineID: String? = nil, status: String? = nil, silence: Silence? = nil, hostVMState: String? = nil, vmSettings: InfrastructureVMSettings? = nil,
        vmSettingsWanted: InfrastructureVMSettings? = nil, vmSettingsFailed: String? = nil,
        vmSettingsLimits: InfrastructureVMSettingsLimits? = nil, workLimits: InfrastructureWorkLimits? = nil, system: HostSystem? = nil,
        takesRuns: Bool = false, vmName: String? = nil,
        recreate: InfrastructureErasure? = nil, stop: InfrastructureErasure? = nil, replace: InfrastructureErasure? = nil,
        replaceRefusal: String? = nil, isStopped: Bool = false, newVM: InfrastructureNewVMOffer? = nil, sites: [InfrastructureSite] = [], desktop: InfrastructureDesktop? = nil, stepFailed: String? = nil,
        jobVM: InfrastructureJobVMSettings? = nil, jobVMFence: InfrastructureJobVMFence? = nil,
        ticketVM: InfrastructureTicketVMSettings? = nil, macosVMs: [InfrastructureMacVM]? = nil, macosImage: InfrastructureMacImage? = nil,
        firstVMDeleted: Bool = false, delete: InfrastructureErasure? = nil, deleteRefusal: String? = nil,
        usage: [InfrastructureUsage] = [], usageWarnings: [InfrastructureUsageWarning] = []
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
        self.silence = silence
        self.hostVMState = hostVMState
        self.vmSettings = vmSettings
        self.vmSettingsWanted = vmSettingsWanted
        self.vmSettingsFailed = vmSettingsFailed
        self.vmSettingsLimits = vmSettingsLimits
        self.workLimits = workLimits
        self.system = system
        self.takesRuns = takesRuns
        self.vmName = vmName
        self.recreate = recreate
        self.stop = stop
        self.replace = replace
        self.replaceRefusal = replaceRefusal
        self.isStopped = isStopped
        self.newVM = newVM
        self.sites = sites
        self.desktop = desktop
        self.stepFailed = stepFailed
        self.jobVM = jobVM
        self.jobVMFence = jobVMFence
        self.ticketVM = ticketVM
        self.macosVMs = macosVMs
        self.macosImage = macosImage
        self.firstVMDeleted = firstVMDeleted
        self.delete = delete
        self.deleteRefusal = deleteRefusal
        self.usage = usage
        self.usageWarnings = usageWarnings
    }

    /// A Windows PC or a Mac whose agent owns a host VM.
    public var isMachine: Bool { kind == "machine" }

    /// A Mac's machine whose agent runs GitHub's macOS jobs in job VMs: only such an agent says where its network fence
    /// stands.
    public var runsJobVMs: Bool { isMachine && jobVMFence != nil }

    /// The Mac the app runs on: Symphony enrols its own Mac's machine itself (`created_by` `symphony`), and the app reads the
    /// Symphony that runs on this Mac.
    public var isThisMac: Bool { isMachine && createdBy == "symphony" }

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
                machineID: host.machineId, status: host.status,
                silence: host.silence.map { InfrastructureHost.Silence(reportingVMs: $0.reportingVms ?? []) }, hostVMState: host.lastReport?.hostVm?.state,
                vmSettings: (host.vmSize ?? host.vmSettings)?.settings,
                vmSettingsWanted: (host.vmSizeChange ?? host.vmSettingsChange)?.wanted?.settings,
                vmSettingsFailed: (host.vmSizeChange ?? host.vmSettingsChange)?.failed, vmSettingsLimits: host.vmSettingsLimits?.limits,
                workLimits: host.vmLimits,
                // A Symphony older than `system` says it only of a host that takes runs.
                system: (host.system ?? host.lastReport?.capacity?.hostKind).flatMap(HostSystem.init), takesRuns: host.lastReport?.capacity != nil,
                vmName: host.vmName, recreate: host.recreate, stop: host.stop,
                replace: host.replace?.confirmation, replaceRefusal: host.replace?.refusal, isStopped: host.stoppedBy != nil,
                newVM: host.newVm?.offer, sites: (host.sites ?? []).map { InfrastructureSite(name: $0.name, memoryMB: $0.memoryMb, dataBytes: $0.dataBytes) },
                desktop: host.desktop.map { InfrastructureDesktop(holder: $0.holder?.name, waiting: $0.waiting.map(\.name)) }, stepFailed: host.recovery?.failed,
                jobVM: host.jobVm, jobVMFence: host.lastReport?.jobVmFence.flatMap { $0.state == .unknown ? nil : $0 },
                ticketVM: host.ticketVm, macosVMs: host.macosVms?.compactMap(\.vm), macosImage: host.macosImage,
                firstVMDeleted: host.firstVmDeletedAt != nil, delete: host.delete?.confirmation, deleteRefusal: host.delete?.refused,
                usage: (host.usage ?? []).map(\.usage), usageWarnings: (host.usageWarnings ?? []).map(\.warning)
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
            let capacity: Capacity?
            let jobVmFence: InfrastructureJobVMFence?
        }

        struct Capacity: Decodable {
            let hostKind: String?
        }

        struct Silence: Decodable {
            let reportingVms: [String]?
        }

        struct HostVM: Decodable {
            let state: String?
        }

        struct Settings: Decodable {
            let cpuCores: Int
            let memoryGb: Int
            let diskGb: Int

            var settings: InfrastructureVMSettings { InfrastructureVMSettings(cpuCores: cpuCores, memoryGB: memoryGb, diskGB: diskGb) }
        }

        struct SettingsChange: Decodable {
            let wanted: Settings?
            let failed: String?
        }

        struct Site: Decodable {
            let name: String
            let memoryMb: Int?
            let dataBytes: Int?
        }

        struct Limit: Decodable {
            let min: Int
            let max: Int

            /// Nil when the machine is too small for a VM: the engine answers a least above its most.
            var range: ClosedRange<Int>? { min <= max ? min...max : nil }
        }

        struct Limits: Decodable {
            let cpuCores: Limit
            let memoryGb: Limit
            let diskGb: Limit

            /// Nil when any setting has no value the machine allows: the settings can't be changed.
            var limits: InfrastructureVMSettingsLimits? {
                guard let cpu = cpuCores.range, let memory = memoryGb.range, let disk = diskGb.range else { return nil }
                return InfrastructureVMSettingsLimits(cpuCores: cpu, memoryGB: memory, diskGB: disk)
            }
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
            let silence: Silence?
            let system: String?
            let vmName: String?
            let vmSettings: Settings?
            let vmSettingsChange: SettingsChange?
            /// A host VM's own settings; `vmSettings` are its machine's.
            let vmSize: Settings?
            let vmSizeChange: SettingsChange?
            let stoppedBy: StoppedBy?
            let vmSettingsLimits: Limits?
            let vmLimits: InfrastructureWorkLimits?
            let jobVm: InfrastructureJobVMSettings?
            let recreate: InfrastructureErasure?
            let stop: InfrastructureErasure?
            let replace: Replace?
            let newVm: NewVM?
            let sites: [Site]?
            let recovery: Recovery?
            let desktop: Desktop?
            let ticketVm: InfrastructureTicketVMSettings?
            let macosVms: [InfrastructureMacVM.Payload]?
            let macosImage: InfrastructureMacImage?
            let firstVmDeletedAt: String?
            let delete: Delete?
            let usage: [InfrastructureUsage.Payload]?
            let usageWarnings: [InfrastructureUsageWarning.Payload]?
        }

        /// What Delete… asks, or why it is refused.
        struct Delete: Decodable {
            let title: String
            let message: String
            let digest: String
            let refused: String?

            var confirmation: InfrastructureErasure? {
                refused == nil ? InfrastructureErasure(holds: "unknown", title: title, message: message, digest: digest) : nil
            }
        }

        struct Desktop: Decodable {
            struct Turn: Decodable {
                let name: String
            }

            let holder: Turn?
            let waiting: [Turn]
        }

        struct NewVM: Decodable {
            let system: String
            let limits: Limits
            let suggested: Settings
            let vmLimits: InfrastructureWorkLimits
            let refused: String?

            /// Refused by the engine whenever a setting has no value the machine allows.
            var offer: InfrastructureNewVMOffer? {
                guard refused == nil else { return .refused(refused!) }
                guard let limits = limits.limits else { return nil }
                return .open(system: system, limits: limits, suggested: suggested.settings, workLimits: vmLimits)
            }
        }

        /// What Replace… asks; an empty `action` is a refusal, `message` saying why.
        struct Replace: Decodable {
            let title: String
            let message: String
            let digest: String
            let action: String

            var confirmation: InfrastructureErasure? {
                action.isEmpty ? nil : InfrastructureErasure(holds: "nothing", title: title, message: message, digest: digest)
            }

            var refusal: String? { action.isEmpty ? message : nil }
        }

        struct Recovery: Decodable {
            let step: String?
            let failed: String?
        }

        struct StoppedBy: Decodable {
            let by: String
        }

        let hosts: [Host]?
    }
}

/// What a Recreate of a host VM erases, or a Stop of it takes offline, as the engine says it and a person confirms it: the
/// `digest` changes with what is on the VM, so a confirmation is of what was shown.
public struct InfrastructureErasure: Equatable, Decodable, Sendable {
    /// `nothing`, `something` or `unknown`.
    public let holds: String
    public let title: String
    public let message: String
    public let digest: String

    public init(holds: String, title: String, message: String, digest: String) {
        self.holds = holds
        self.title = title
        self.message = message
        self.digest = digest
    }

    /// The button that confirms a Recreate.
    public var action: String { holds == "nothing" ? "Recreate" : "Erase and Recreate" }
}

/// What a machine gives its host VM: cores, memory and disk in GB.
public struct InfrastructureVMSettings: Equatable {
    public var cpuCores: Int
    public var memoryGB: Int
    public var diskGB: Int

    public init(cpuCores: Int, memoryGB: Int, diskGB: Int) {
        self.cpuCores = cpuCores
        self.memoryGB = memoryGB
        self.diskGB = diskGB
    }

    /// "8 cores · 16 GB · 100 GB".
    public var line: String { "\(cpuCores) cores · \(memoryGB) GB · \(diskGB) GB" }
}

/// What each of a host VM's settings may be on its machine: the machine keeps 2 cores, 4 GB of memory and 20 GB of disk
/// for itself, and the disk only grows.
public struct InfrastructureVMSettingsLimits: Equatable {
    public var cpuCores: ClosedRange<Int>
    public var memoryGB: ClosedRange<Int>
    public var diskGB: ClosedRange<Int>

    public init(cpuCores: ClosedRange<Int>, memoryGB: ClosedRange<Int>, diskGB: ClosedRange<Int>) {
        self.cpuCores = cpuCores
        self.memoryGB = memoryGB
        self.diskGB = diskGB
    }

    public func allows(_ settings: InfrastructureVMSettings) -> Bool {
        cpuCores.contains(settings.cpuCores) && memoryGB.contains(settings.memoryGB) && diskGB.contains(settings.diskGB)
    }
}

/// What the engine offers for one more VM on a machine: what its size may be and the one suggested, with how much work a VM
/// of that size takes; or why none can be added now.
public enum InfrastructureNewVMOffer: Equatable {
    case open(system: String, limits: InfrastructureVMSettingsLimits, suggested: InfrastructureVMSettings, workLimits: InfrastructureWorkLimits)
    case refused(String)

    public var refusal: String? { if case let .refused(reason) = self { reason } else { nil } }
}

/// What a Mac's job VM is made with (the engine's `job_vm`): its cores, its memory in MB, and how many GitHub jobs of one
/// repository it runs at once.
public struct InfrastructureJobVMSettings: Equatable, Decodable, Sendable, InfrastructureVMTemplate {
    public var cpu: Int
    public var memoryMb: Int
    public var slots: Int

    public init(cpu: Int, memoryMb: Int, slots: Int) {
        self.cpu = cpu
        self.memoryMb = memoryMb
        self.slots = slots
    }

    /// What a job VM is made with when nobody set it: the engine's `JobVmSettings.default/0`.
    public static let defaults = InfrastructureJobVMSettings(cpu: 8, memoryMb: 6_144, slots: 1)
    /// What each setting may be: a job VM runs 4 jobs at once at most and needs 4 GB of memory at least.
    public static let slotsRange = 1...4
    public static let leastMemoryGB = 4

    /// The control API's name of each setting.
    static let names: [(name: String, value: KeyPath<InfrastructureJobVMSettings, Int>)] = [
        ("cpu", \.cpu), ("memory_mb", \.memoryMb), ("slots", \.slots),
    ]

    /// The settings that differ from `current`, by the control API's names: the engine keeps the others as they are.
    public func changes(from current: InfrastructureJobVMSettings) -> [String: Int] {
        Self.names.reduce(into: [:]) { changes, setting in
            if self[keyPath: setting.value] != current[keyPath: setting.value] { changes[setting.name] = self[keyPath: setting.value] }
        }
    }
}

/// Where a Mac's network fence for its job VMs stands, as the Mac's agent reports it (`job_vm_fence`): installed; fetched
/// and checked, at `source`, for a person to install; being fetched; or not fetched, and why. `sha256` is the digest of
/// the fence's program itself, which its installed copy must have.
public struct InfrastructureJobVMFence: Equatable, Decodable, Sendable {
    public enum State: String, Decodable, Sendable {
        case installed
        case readyToInstall = "ready_to_install"
        case fetching
        case failed
        /// A state this app does not know, from a newer agent: read as no fence at all.
        case unknown
    }

    public let state: State
    public let source: String?
    public let version: String?
    public let sha256: String?
    public let problem: String?

    public init(state: State, source: String? = nil, version: String? = nil, sha256: String? = nil, problem: String? = nil) {
        self.state = state
        self.source = source
        self.version = version
        self.sha256 = sha256
        self.problem = problem
    }

    private enum CodingKeys: String, CodingKey { case state, source, version, sha256, problem }

    /// Never fails: what it does not know it reads as `unknown`, so the hosts read still holds.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        state = (try? container.decode(State.self, forKey: .state)) ?? .unknown
        source = try? container.decode(String.self, forKey: .source)
        version = try? container.decode(String.self, forKey: .version)
        sha256 = try? container.decode(String.self, forKey: .sha256)
        problem = try? container.decode(String.self, forKey: .problem)
    }
}

/// The turns at a Mac's desktop, one at a time: what has it now ("SY-61 QA"), and what waits, in order.
public struct InfrastructureDesktop: Equatable, Sendable {
    public let holder: String?
    public let waiting: [String]

    public init(holder: String?, waiting: [String] = []) {
        self.holder = holder
        self.waiting = waiting
    }
}

/// How much work a host takes at once (the engine's `vm_limits`): the places its tickets and GitHub jobs share, the most of
/// each, the places tickets never take, the heavy steps that run together, and the memory of a place.
public struct InfrastructureWorkLimits: Equatable, Decodable, Sendable {
    public var places: Int
    public var tickets: Int
    public var githubJobs: Int
    public var keptForGithub: Int
    public var heavySteps: Int
    public var placeReserveMb: Int
    public var placeMaxMb: Int
    public var freeMemoryFloorMb: Int

    public init(
        places: Int, tickets: Int, githubJobs: Int, keptForGithub: Int, heavySteps: Int, placeReserveMb: Int, placeMaxMb: Int, freeMemoryFloorMb: Int
    ) {
        self.places = places
        self.tickets = tickets
        self.githubJobs = githubJobs
        self.keptForGithub = keptForGithub
        self.heavySteps = heavySteps
        self.placeReserveMb = placeReserveMb
        self.placeMaxMb = placeMaxMb
        self.freeMemoryFloorMb = freeMemoryFloorMb
    }

    /// The control API's name of each limit.
    static let names: [(name: String, value: KeyPath<InfrastructureWorkLimits, Int>)] = [
        ("places", \.places), ("tickets", \.tickets), ("github_jobs", \.githubJobs), ("kept_for_github", \.keptForGithub),
        ("heavy_steps", \.heavySteps), ("place_reserve_mb", \.placeReserveMb), ("place_max_mb", \.placeMaxMb),
        ("free_memory_floor_mb", \.freeMemoryFloorMb),
    ]

    /// A row of a sheet that sets the limits: one of them, with the least and the most its field takes.
    public struct Row: Identifiable {
        public let label: String
        public let value: WritableKeyPath<InfrastructureWorkLimits, Int>
        public let range: ClosedRange<Int>
        public var id: String { label }
    }

    public static let countsTitle = "Takes"
    /// What a Linux VM takes: tickets and GitHub jobs.
    public static let counts: [Row] = [
        Row(label: "Tickets and GitHub jobs at once", value: \.places, range: 0...32),
        Row(label: "Tickets at most", value: \.tickets, range: 0...32),
        Row(label: "GitHub jobs at most", value: \.githubJobs, range: 0...32),
        Row(label: "Always kept for GitHub jobs", value: \.keptForGithub, range: 0...32),
        Row(label: "Builds and test steps at once", value: \.heavySteps, range: 0...32),
    ]
    /// What a Mac VM takes: tickets, no GitHub job (the Mac runs those in a job VM of their own). Its tickets are what runs on
    /// it at once (`setting(_:to:ticketsOnly:)`).
    public static let macCounts: [Row] = [
        Row(label: "Tickets at once", value: \.tickets, range: 0...32),
        Row(label: "Builds and test steps at once", value: \.heavySteps, range: 0...32),
    ]

    /// The rows of what a VM takes: a Mac VM's (`ticketsOnly`) or a Linux VM's.
    public static func counts(ticketsOnly: Bool) -> [Row] { ticketsOnly ? macCounts : counts }

    public static let memoryTitle = "Memory"
    /// In GB.
    public static let memory: [Row] = [
        Row(label: "Reserved for each", value: \.placeReserveMb, range: 1...64),
        Row(label: "Most a GitHub job may use", value: \.placeMaxMb, range: 1...64),
        Row(label: "Always left free on the VM", value: \.freeMemoryFloorMb, range: 0...64),
    ]
    public static let memorySumLabel = "Needed"
    static let megabytesPerGigabyte = 1024

    /// `limit` set to `count` on a VM that takes tickets only (a Mac VM): its tickets are what runs at once, so setting them
    /// sets both; on any other VM, as `setting(_:to:)`.
    public func setting(_ limit: WritableKeyPath<InfrastructureWorkLimits, Int>, to count: Int, ticketsOnly: Bool) -> InfrastructureWorkLimits {
        guard ticketsOnly, limit == \.tickets else { return setting(limit, to: count) }
        var limits = setting(\.places, to: count)
        limits.tickets = count
        return limits
    }

    /// `limit` set to `count`. Lowering how many run at once lowers the others with it: none can be more.
    public func setting(_ limit: WritableKeyPath<InfrastructureWorkLimits, Int>, to count: Int) -> InfrastructureWorkLimits {
        var limits = self
        limits[keyPath: limit] = count
        guard limit == \.places, count < places else { return limits }
        for other in [\.tickets, \.githubJobs, \.keptForGithub, \.heavySteps] as [WritableKeyPath<InfrastructureWorkLimits, Int>] {
            limits[keyPath: other] = min(limits[keyPath: other], count)
        }
        return limits
    }

    /// A memory limit in the gigabytes its field shows.
    public func gigabytes(_ limit: KeyPath<InfrastructureWorkLimits, Int>) -> Int {
        Int((Double(self[keyPath: limit]) / Double(Self.megabytesPerGigabyte)).rounded())
    }

    /// `limit` set to `gigabytes`. One set to a part of a gigabyte elsewhere stays as it is while its field says the same.
    public func setting(_ limit: WritableKeyPath<InfrastructureWorkLimits, Int>, toGigabytes gigabytes: Int) -> InfrastructureWorkLimits {
        var limits = self
        if gigabytes != self.gigabytes(limit) { limits[keyPath: limit] = gigabytes * Self.megabytesPerGigabyte }
        return limits
    }

    private var neededMb: Int { places == 0 ? 0 : places * placeReserveMb + freeMemoryFloorMb }

    /// "5 × 2 GB + 1 GB free = 11 of 11 GB": what is reserved and left free, of the memory the VM has, nil for unknown.
    public func memorySum(ofVM memoryGB: Int?) -> String {
        let have = memoryGB.map { "\(Self.spoken(neededMb)) of \($0) GB" } ?? "\(Self.spoken(neededMb)) GB"
        guard places > 0 else { return have }
        return "\(places) × \(Self.spoken(placeReserveMb)) GB + \(Self.spoken(freeMemoryFloorMb)) GB free = \(have)"
    }

    /// "2 GB more than the VM has."; nil while it fits, or what the VM has is not known.
    public func missingMemory(ofVM memoryGB: Int?) -> String? {
        guard let memoryGB else { return nil }
        let missing = neededMb - memoryGB * Self.megabytesPerGigabyte
        return missing > 0 ? "\(Self.spoken(missing)) GB more than the VM has." : nil
    }

    /// Megabytes as a person reads gigabytes: "3", "1.8".
    static func spoken(_ megabytes: Int) -> String {
        let tenths = Int((Double(megabytes) * 10 / Double(megabytesPerGigabyte)).rounded())
        return tenths % 10 == 0 ? "\(tenths / 10)" : "\(tenths / 10).\(tenths % 10)"
    }

    /// The first row, of the ones shown, whose limit is no longer `current`'s: what a refusal is about. A VM that holds its
    /// runs to a memory of their own (`memory`) is a Linux VM; any other takes tickets only.
    public static func changedRow(_ chosen: InfrastructureWorkLimits, from current: InfrastructureWorkLimits, memory: Bool) -> Row? {
        (counts(ticketsOnly: !memory) + (memory ? Self.memory : [])).first { chosen[keyPath: $0.value] != current[keyPath: $0.value] }
    }

    /// Every limit, by the control API's names.
    public var fields: [String: Int] { Self.names.reduce(into: [:]) { $0[$1.name] = self[keyPath: $1.value] } }

    /// The limits that differ from `current`, by the control API's names: the engine keeps the others as they are.
    public func changes(from current: InfrastructureWorkLimits) -> [String: Int] {
        Self.names.reduce(into: [:]) { changes, limit in
            if self[keyPath: limit.value] != current[keyPath: limit.value] { changes[limit.name] = self[keyPath: limit.value] }
        }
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
    /// Mints the pairing code a person types on a Windows PC's setup page, under the account `ownerID` (Owned).
    case mintPairingCode(ownerID: String)
    /// Gives a host VM, or the one a machine makes first, new settings: kept at once, applied once the VM holds no run (`PUT`).
    case changeVMSettings(hostID: String, settings: InfrastructureVMSettings)
    /// Changes how much work a host takes at once (`PUT`), the limits in `changes` alone: it holds at once.
    case changeWorkLimits(hostID: String, changes: [String: Int])
    /// Gives a machine or a VM the name `by` chose (`PUT`).
    case renameHost(hostID: String, name: String, by: String)
    /// Changes what a Mac's job VM is made with (`PUT`), the settings in `changes` alone: how many jobs it runs at once
    /// holds at once, its cores and memory from the next one on.
    case changeJobVM(hostID: String, changes: [String: Int])
    /// Changes what a Mac's ticket VMs are made with (`PUT`), the settings in `changes` alone: from the next one made on.
    case changeTicketVM(hostID: String, changes: [String: Int])
    /// Has a Mac delete the VM `name` it made for a ticket or for a repository's GitHub jobs (`DELETE`). `confirmed` is the
    /// digest of what the person was shown.
    case deleteMacVM(machineID: String, name: String, by: String, confirmed: String)
    /// Has a machine delete a host VM with its disk (`DELETE`). `confirmed` is the digest of what the person was shown.
    case deleteHost(hostID: String, by: String, confirmed: String)
    /// Adds a VM to a machine, which makes it: its name, its size and how much work it takes.
    case createVM(machineID: String, name: String, size: InfrastructureVMSettings, limits: InfrastructureWorkLimits)
    /// Saves an environment's next revision (the Repos page's Infrastructure section, SY-9).
    case saveEnvironment(EnvironmentDraft)
    /// What a new environment of a repository starts with, or the one `environmentID` names.
    case setUpEnvironment(repositoryID: String, environmentID: String?)
    /// Whether a draft can be saved, and what it leaves on each host; nothing is written.
    case checkEnvironment(EnvironmentDraft)
    /// Takes an environment away with its data; `name` is what the person typed.
    case removeEnvironment(environmentID: String, name: String, by: String)
    /// Sets a variable of an environment, for the first time or again: the services that serve and read it start again.
    case setVariable(environmentID: String, name: String, value: String)
    /// Ends as not undone the undo of migrations the environment's host is late with.
    case endUndo(environmentID: String, by: String)
    /// Runs again what failed of the version's build at GitHub.
    case rerunVersion(environmentID: String, commit: String, by: String)
    /// Reads what a deploy of the environment's newest commit would change (`GET`): nothing changes.
    case planDeploy(environmentID: String, commit: String?, undoMigrations: Bool)
    /// Deploys `plan`'s commit to the environment, as `by` pressed it; refused when what the plan was read with changed.
    case deploy(environmentID: String, order: DeployOrder, by: String)
    /// Reads what moving the environment to a host would do (`GET`): nothing changes.
    case planMove(environmentID: String, hostID: String)
    /// Moves the environment to a host as it was read: `confirmed` is the plan's digest.
    case move(environmentID: String, hostID: String, confirmed: String, by: String)
    /// Ends a move before the site is on its new host.
    case stopMove(moveID: String, by: String)
    /// Has the old host delete the data a move left there; `confirmed` is the site's repository and environment.
    case removeOldCopy(moveID: String, confirmed: String, by: String)
    /// Has the machine restart its host VM, a Director move the host's ledger records.
    case restartHost(hostID: String)
    /// Has the machine recreate its host VM from its image. `confirmed` is the digest of what the person was shown it
    /// erases: the engine refuses another.
    case recreateHost(hostID: String, confirmed: String)
    /// Has Symphony replace a host VM with a new one from its machine's saved copy, its tickets' work saved first.
    /// `confirmed` is the digest of what the person was shown.
    case replaceHost(hostID: String, by: String, confirmed: String)
    /// Has the machine stop its host VM, which stays stopped until a Start. `confirmed` is the digest of what the person
    /// was shown goes offline, nil when nothing does.
    case stopHost(hostID: String, by: String, confirmed: String?)
    case startHost(hostID: String, by: String)
    /// Stores the one credential hosts pull the private run image with: kept in Symphony's store, never read back.
    case setImagePullCredential(username: String, token: String)
    /// Starts Connect Claude: Symphony runs Claude Code's own login and answers its id and the sign-in address.
    case startClaudeLogin
    /// Sends the code the sign-in page showed to the login `loginID`; Symphony keeps the token Claude Code prints.
    case submitClaudeLoginCode(loginID: String, code: String)
    /// Deletes the Claude token Symphony keeps; runs on hosts are held until Claude is connected again.
    case disconnectClaude
    /// Switches Symphony's public address: Tailscale Funnel on a network account, or a Cloudflare tunnel under
    /// `subdomain`.`zone`. Symphony answers at once with the address coming up and goes on in the background.
    case switchAddress(via: String, accountID: String, zone: String?, subdomain: String?)
    /// Tells Symphony this Mac's network changed (`NetworkChangeNotifier`): it brings its address back at once.
    case networkChanged
    /// Opens a person's live session on a VM (`VmSession`): its shell sized `cols` x `rows`, or its desktop to watch;
    /// `runID` is the run the window was opened from, on whose ticket a taken control is recorded.
    case openSession(vm: String, kind: VmSessionKind, cols: Int, rows: Int, person: String, runID: String?)
    /// One thing the person typed or did in the session's window.
    case sessionInput(sessionID: String, input: VmSessionInput)
    /// Ends the session: its window closed.
    case endSession(sessionID: String)

    public static let prefix = "api/v1/control/infrastructure/"

    public var path: String {
        switch self {
        case .addAccount: Self.prefix + "provider_accounts"
        case let .check(_, id): Self.prefix + "provider_accounts/\(id)/check"
        case let .remove(_, id): Self.prefix + "provider_accounts/\(id)/remove"
        case .mintEnrolmentToken: Self.prefix + "hosts/enrolment_tokens"
        case .mintPairingCode: Self.prefix + "pairing_codes"
        case let .changeVMSettings(id, _): Self.prefix + "hosts/\(id)/vm_settings"
        case let .changeWorkLimits(id, _): Self.prefix + "hosts/\(id)/limits"
        case let .renameHost(id, _, _): Self.prefix + "hosts/\(id)/name"
        case let .changeJobVM(id, _): Self.prefix + "hosts/\(id)/job_vm"
        case let .changeTicketVM(id, _): Self.prefix + "hosts/\(id)/ticket_vm"
        case let .deleteMacVM(machineID, name, _, _): Self.prefix + "hosts/\(machineID)/macos_vms/\(name)"
        case let .deleteHost(id, _, _): Self.prefix + "hosts/\(id)"
        case let .createVM(id, _, _, _): Self.prefix + "hosts/\(id)/vms"
        case .saveEnvironment: Self.prefix + "environments"
        case .setUpEnvironment: Self.prefix + "environments/setup"
        case .checkEnvironment: Self.prefix + "environments/check"
        case let .removeEnvironment(id, _, _): Self.prefix + "environments/\(id)/remove"
        case let .setVariable(id, _, _): Self.prefix + "environments/\(id)/variables"
        case let .endUndo(id, _): Self.prefix + "environments/\(id)/undo/end"
        case let .rerunVersion(id, commit, _): Self.prefix + "environments/\(id)/versions/\(commit)/rerun"
        case let .planDeploy(id, _, _): Self.prefix + "environments/\(id)/plan"
        case let .deploy(id, _, _): Self.prefix + "environments/\(id)/deploy"
        case let .planMove(id, _), let .move(id, _, _, _): Self.prefix + "environments/\(id)/move"
        case let .stopMove(id, _): Self.prefix + "moves/\(id)/stop"
        case let .removeOldCopy(id, _, _): Self.prefix + "moves/\(id)/remove_old_copy"
        case let .restartHost(id): Self.prefix + "hosts/\(id)/restart"
        case let .recreateHost(id, _): Self.prefix + "hosts/\(id)/recreate"
        case let .replaceHost(id, _, _): Self.prefix + "hosts/\(id)/replace"
        case let .stopHost(id, _, _): Self.prefix + "hosts/\(id)/stop"
        case let .startHost(id, _): Self.prefix + "hosts/\(id)/start"
        case .setImagePullCredential: Self.prefix + "image_pull_credential"
        case .startClaudeLogin: Self.prefix + "claude/login"
        case let .submitClaudeLoginCode(loginID, _): Self.prefix + "claude/login/\(loginID)/code"
        case .disconnectClaude: Self.prefix + "claude/disconnect"
        case .switchAddress: Self.prefix + "address"
        case .networkChanged: Self.prefix + "network_changed"
        case .openSession: Self.prefix + "sessions"
        case let .sessionInput(id, _): Self.prefix + "sessions/\(id)/input"
        case let .endSession(id): Self.prefix + "sessions/\(id)/end"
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
        case let .mintEnrolmentToken(ownerID), let .mintPairingCode(ownerID):
            return ["owner_id": ownerID]
        case let .changeVMSettings(_, settings):
            return ["cpu_cores": settings.cpuCores, "memory_gb": settings.memoryGB, "disk_gb": settings.diskGB]
        case let .createVM(_, name, size, limits):
            return ["name": name, "size": InfrastructureControl.changeVMSettings(hostID: "", settings: size).body, "limits": limits.fields]
        case let .changeWorkLimits(_, changes), let .changeJobVM(_, changes), let .changeTicketVM(_, changes):
            return changes
        case let .saveEnvironment(draft), let .checkEnvironment(draft):
            return draft.body
        case let .removeEnvironment(_, name, by), let .renameHost(_, name, by):
            return ["name": name, "by": by]
        case let .setVariable(_, name, value):
            return ["name": name, "value": value]
        case let .endUndo(_, by), let .rerunVersion(_, _, by):
            return ["by": by]
        case let .recreateHost(_, confirmed):
            return ["confirmed": confirmed]
        case let .replaceHost(_, by, confirmed), let .deleteHost(_, by, confirmed), let .deleteMacVM(_, _, by, confirmed):
            return ["by": by, "confirmed": confirmed]
        case let .stopHost(_, by, confirmed):
            var body = ["by": by]
            body["confirmed"] = confirmed
            return body
        case let .move(_, hostID, confirmed, by):
            return ["host_id": hostID, "confirmed": confirmed, "by": by]
        case let .removeOldCopy(_, confirmed, by):
            return ["confirmed": confirmed, "by": by]
        case let .startHost(_, by), let .stopMove(_, by):
            return ["by": by]
        case let .deploy(_, order, by):
            var body: [String: Any] = ["commit": order.commit, "by": by, "live_id": order.liveID ?? NSNull()]
            body["revision_id"] = order.revisionID
            if order.undoMigrations { body["undo_migrations"] = true }
            return body
        case .restartHost, .planDeploy, .planMove, .setUpEnvironment, .startClaudeLogin, .disconnectClaude, .networkChanged, .endSession:
            return [:]
        case let .openSession(vm, kind, cols, rows, person, runID):
            var body: [String: Any] = ["vm": vm, "kind": kind.rawValue, "cols": cols, "rows": rows, "person": person]
            if let runID { body["run_id"] = runID }
            return body
        case let .sessionInput(_, input):
            return input.fields
        case let .setImagePullCredential(username, token):
            return ["username": username, "token": token]
        case let .submitClaudeLoginCode(_, code):
            return ["code": code]
        case let .switchAddress(via, accountID, zone, subdomain):
            var body: [String: Any] = ["via": via, "account_id": accountID]
            if let zone { body["zone"] = zone }
            if let subdomain { body["subdomain"] = subdomain }
            return body
        }
    }

    /// What a `GET` asks with, in its address.
    public var query: [URLQueryItem] {
        switch self {
        case let .setUpEnvironment(repositoryID, environmentID):
            [URLQueryItem(name: "repository_id", value: repositoryID)] + (environmentID.map { [URLQueryItem(name: "environment_id", value: $0)] } ?? [])
        case let .planDeploy(_, commit, undoMigrations):
            (commit.map { [URLQueryItem(name: "commit", value: $0)] } ?? []) + (undoMigrations ? [URLQueryItem(name: "undo_migrations", value: "true")] : [])
        case let .planMove(_, hostID): [URLQueryItem(name: "host_id", value: hostID)]
        default: []
        }
    }

    /// The request's method: a settings change replaces them, a plan reads, a VM is deleted, every other one is a `POST`.
    public var method: String {
        switch self {
        case .changeVMSettings, .changeWorkLimits, .changeJobVM, .changeTicketVM, .renameHost: "PUT"
        case .deleteHost, .deleteMacVM: "DELETE"
        case .planDeploy, .planMove, .setUpEnvironment: "GET"
        default: "POST"
        }
    }

    /// How long the request may take. Symphony waits up to 30 s for Claude Code's sign-in address and up to 120 s for
    /// the token after the code (`SymphonyElixir.Infrastructure.ClaudeLogin`), so Connect and Finish wait longer than
    /// that: an answer arriving late is never shown as a failure while the engine went on.
    public var timeout: TimeInterval {
        switch self {
        case .startClaudeLogin: 30 + 15
        case .submitClaudeLoginCode: 120 + 30
        // Symphony asks the registry for each image and Cloudflare for the address, at the plan and again at the deploy.
        case .planDeploy, .deploy, .planMove, .move: 90
        default: InfrastructureAPI.timeout
        }
    }

    /// What a failure line starts with.
    public var failurePrefix: String {
        switch self {
        case .addAccount: "Couldn't add the account"
        case .check: "Couldn't check the account"
        case .remove: "Couldn't remove the account"
        case .mintEnrolmentToken: "Couldn't make an enrolment token"
        case .mintPairingCode: "Couldn't make a pairing code"
        case .changeVMSettings: "Couldn't change the host VM's settings"
        case .changeWorkLimits: "Couldn't change what the host takes"
        case .changeJobVM: "Couldn't change the job VM"
        case .changeTicketVM: "Couldn't change the ticket VMs"
        case .deleteHost, .deleteMacVM: "Couldn't delete the VM"
        case .renameHost: "Couldn't rename the host"
        case .createVM: "Couldn't add the VM"
        case .saveEnvironment: "Couldn't save the environment"
        case .setUpEnvironment: "Couldn't read the repository's services"
        case .checkEnvironment: "Couldn't check the environment"
        case .removeEnvironment: "Couldn't remove the environment"
        case let .setVariable(_, name, _): "Couldn't set \(name)"
        case .endUndo: "Couldn't end the undo"
        case .rerunVersion: "Couldn't run the build again"
        case .planDeploy: "Couldn't plan the deploy"
        case .deploy: "Couldn't deploy"
        case .planMove: "Couldn't plan the move"
        case .move: "Couldn't move the site"
        case .stopMove: "Couldn't stop the move"
        case .removeOldCopy: "Couldn't remove the old copy"
        case .restartHost: "Couldn't restart the host"
        case .recreateHost: "Couldn't recreate the host"
        case .replaceHost: "Couldn't replace the host"
        case .stopHost: "Couldn't stop the host"
        case .startHost: "Couldn't start the host"
        case .setImagePullCredential: "Couldn't set the pull credential"
        case .startClaudeLogin: "Couldn't connect Claude"
        case .submitClaudeLoginCode: "Couldn't finish connecting Claude"
        case .disconnectClaude: "Couldn't disconnect Claude"
        case .switchAddress: "Couldn't switch Symphony's address"
        case .networkChanged: "Couldn't tell Symphony the network changed"
        case .openSession(_, .shell, _, _, _, _): "Couldn't open the shell"
        case .openSession(_, .watch, _, _, _, _): "Couldn't watch the VM"
        case .sessionInput: "Couldn't send it to the VM"
        case .endSession: "Couldn't close the session"
        }
    }
}

/// A minted enrolment token and the cloud-init user-data that carries it, for a Linux machine; and, for a Windows PC, the
/// pairing code minted beside it (nil from a Symphony older than pairing).
public struct InfrastructureEnrolment: Equatable {
    public var token: String
    public var expiresAt: Date?
    public var userData: String
    public var pairing: InfrastructurePairing?
    /// Why the engine minted no pairing code, nil when it did or when Symphony predates pairing.
    public var pairingRefusal: String?

    public init(token: String, expiresAt: Date?, userData: String, pairing: InfrastructurePairing? = nil, pairingRefusal: String? = nil) {
        self.token = token
        self.expiresAt = expiresAt
        self.userData = userData
        self.pairing = pairing
        self.pairingRefusal = pairingRefusal
    }

    static func decode(_ data: Data) -> InfrastructureEnrolment? {
        struct Payload: Decodable {
            let token: String
            let expiresAt: String?
            let userData: String?
        }
        guard let payload = try? InboxPayload.decoder.decode(Payload.self, from: data) else { return nil }
        return InfrastructureEnrolment(token: payload.token, expiresAt: payload.expiresAt.flatMap(SymphonyState.parseDate), userData: payload.userData ?? "")
    }
}

/// A pairing code: what a person types on a Windows PC's setup page once the installer from the join address ran; one
/// use, for 10 minutes. The join address is nil while Symphony has no address a machine can reach. The certificate
/// fingerprint is the SHA-256 of Symphony's own certificate authority when the join address is its own HTTPS listener's
/// (nil for Tailscale's or a public name): the person compares it with what the browser shows at that address.
public struct InfrastructurePairing: Equatable {
    public var code: String
    public var expiresAt: Date?
    public var joinURL: String?
    public var certificateFingerprint: String?

    public init(code: String, expiresAt: Date?, joinURL: String?, certificateFingerprint: String? = nil) {
        self.code = code
        self.expiresAt = expiresAt
        self.joinURL = joinURL
        self.certificateFingerprint = certificateFingerprint
    }

    static func decode(_ data: Data) -> InfrastructurePairing? {
        struct Payload: Decodable {
            let code: String
            let expiresAt: String?
            let joinUrl: String?
            let caSha256: String?
        }
        guard let payload = try? InboxPayload.decoder.decode(Payload.self, from: data) else { return nil }
        return InfrastructurePairing(
            code: payload.code, expiresAt: payload.expiresAt.flatMap(SymphonyState.parseDate), joinURL: payload.joinUrl,
            certificateFingerprint: payload.caSha256)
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
        await sendAnswering(control).answer
    }

    /// Sends `control` and gives the HTTP status beside the answer (nil when nothing answered): a 404 is also how a
    /// Symphony older than the route answers.
    public func sendAnswering(_ control: InfrastructureControl) async -> (answer: InfrastructureAnswer, status: Int?) {
        let (answer, status, _) = await exchange(control)
        return (answer, status)
    }

    /// The body is nil when the request never reached Symphony, and empty when it may have and no answer came.
    private func exchange(_ control: InfrastructureControl) async -> (answer: InfrastructureAnswer, status: Int?, body: Data?) {
        guard let endpoint = endpoint() else { return (.failed("\(control.failurePrefix): Symphony isn't answering"), nil, nil) }
        guard let token = endpoint.token else { return (.failed("\(control.failurePrefix): no control token"), nil, nil) }
        let address = endpoint.base.appendingPathComponent(control.path)
        var request = URLRequest(
            url: control.query.isEmpty ? address : address.appending(queryItems: control.query), cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: control.timeout
        )
        request.httpMethod = control.method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if control.method != "GET" { request.httpBody = try? JSONSerialization.data(withJSONObject: control.body, options: [.sortedKeys]) }
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await transport(request)
        } catch {
            let never: [URLError.Code] = [.cannotConnectToHost, .cannotFindHost, .notConnectedToInternet]
            let reached = !never.contains((error as? URLError)?.code ?? .unknown)
            return (.failed("\(control.failurePrefix): nothing answered at \(endpoint.base.absoluteString)"), nil, reached ? Data() : nil)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 200 { return (.done(data), status, data) }
        if let message = Self.errorMessage(data) { return (.refused(message), status, data) }
        return (.failed("\(control.failurePrefix): HTTP \(status)"), status, data)
    }

    /// Sends a deploy's plan or start: its answer, or what stands in its way, each with where it is put right.
    public func sendDeploy(_ control: InfrastructureControl) async -> Result<Data, InfrastructureDeployRefusal> {
        let (answer, _, body) = await exchange(control)
        switch answer {
        case let .done(data): return .success(data)
        case let .failed(message) where body != nil:
            return .failure(InfrastructureDeployRefusal(problems: [InfrastructureProblem(message)], unanswered: true))
        case let .refused(message), let .failed(message):
            let problems = body.flatMap(InfrastructureDeployRefusal.problems) ?? []
            return .failure(InfrastructureDeployRefusal(problems: problems.isEmpty ? [InfrastructureProblem(message)] : problems))
        }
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
