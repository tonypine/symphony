import Foundation

// The New environment page, and the same page on one that exists (Edit). Symphony gives what it starts with
// (`GET …/environments/setup`) and answers every question about a draft (`POST …/environments/check`): whether the name
// and the addresses can be used, what it takes in memory, and what that leaves on each host. The page only says it.

/// What a new environment of a repository, or an environment being edited, starts with.
public struct EnvironmentSetup: Equatable {
    public struct Domain: Equatable {
        public var name: String
        public var accountID: String

        public init(name: String, accountID: String) {
            self.name = name
            self.accountID = accountID
        }
    }

    public struct Service: Equatable, Identifiable {
        public var id: String { name }
        public var name: String
        public var kind: EnvironmentServiceKind
        public var stack: [String]
        public var needs: [String]
        public var memoryMB: Int
        /// Why its memory limit can't be changed.
        public var memoryFixedReason: String?
        /// How much it may store; nil for a service whose storage has no limit.
        public var storageLimitMB: Int?
        /// Whether it runs as the environment was saved, Symphony's word: for data, whether something that runs needs it.
        public var on: Bool

        public init(
            name: String, kind: EnvironmentServiceKind, stack: [String] = [], needs: [String] = [], memoryMB: Int, memoryFixedReason: String? = nil,
            storageLimitMB: Int? = nil, on: Bool = true
        ) {
            self.name = name
            self.kind = kind
            self.stack = stack
            self.needs = needs
            self.memoryMB = memoryMB
            self.memoryFixedReason = memoryFixedReason
            self.storageLimitMB = storageLimitMB
            self.on = on
        }
    }

    public var name: String
    public var nameFixed: Bool
    public var hostID: String?
    public var hostFixed: Bool
    public var domains: [Domain]
    /// The memory limits a service can be given.
    public var memoryStepsMB: [Int]
    /// The storage limits a service that has one can be given.
    public var storageLimitStepsMB: [Int]
    public var services: [Service]
    public var addresses: [String: EnvironmentDraft.Address]

    public init(
        name: String, nameFixed: Bool = false, hostID: String? = nil, hostFixed: Bool = false, domains: [Domain], memoryStepsMB: [Int],
        storageLimitStepsMB: [Int] = [], services: [Service], addresses: [String: EnvironmentDraft.Address]
    ) {
        self.name = name
        self.nameFixed = nameFixed
        self.hostID = hostID
        self.hostFixed = hostFixed
        self.domains = domains
        self.memoryStepsMB = memoryStepsMB
        self.storageLimitStepsMB = storageLimitStepsMB
        self.services = services
        self.addresses = addresses
    }

    public static func decode(_ data: Data) -> EnvironmentSetup? {
        struct Payload: Decodable {
            struct Domain: Decodable {
                let name: String
                let accountId: String
            }

            struct Service: Decodable {
                let name: String
                let kind: String?
                let stack: [String]?
                let needs: [String]?
                let memoryMb: Int
                let memoryFixedReason: String?
                let storageLimitMb: Int?
                let on: Bool?
            }

            struct Address: Decodable {
                let subdomain: String?
                let domain: String?
                let accountId: String?
            }

            struct Setup: Decodable {
                let name: String?
                let nameFixed: Bool?
                let hostId: String?
                let hostFixed: Bool?
                let domains: [Domain]?
                let memorySteps: [Int]?
                let storageLimitSteps: [Int]?
                let services: [Service]
                let addresses: [String: Address]?
            }

            let setup: Setup
        }
        guard let setup = try? InboxPayload.decoder.decode(Payload.self, from: data).setup else { return nil }
        return EnvironmentSetup(
            name: setup.name ?? "", nameFixed: setup.nameFixed ?? false, hostID: setup.hostId, hostFixed: setup.hostFixed ?? false,
            domains: (setup.domains ?? []).map { Domain(name: $0.name, accountID: $0.accountId) }, memoryStepsMB: setup.memorySteps ?? [],
            storageLimitStepsMB: setup.storageLimitSteps ?? [],
            services: setup.services.map {
                Service(
                    name: $0.name, kind: EnvironmentServiceKind($0.kind), stack: $0.stack ?? [], needs: $0.needs ?? [], memoryMB: $0.memoryMb,
                    memoryFixedReason: $0.memoryFixedReason, storageLimitMB: $0.storageLimitMb, on: $0.on ?? true
                )
            },
            addresses: (setup.addresses ?? [:]).mapValues {
                EnvironmentDraft.Address(subdomain: $0.subdomain ?? "", domain: $0.domain ?? "", accountID: $0.accountId ?? "")
            }
        )
    }
}

/// An environment as the page has it, saved or not.
public struct EnvironmentDraft: Equatable {
    public struct Address: Equatable {
        public var subdomain: String
        public var domain: String
        public var accountID: String

        public init(subdomain: String, domain: String, accountID: String) {
            self.subdomain = subdomain
            self.domain = domain
            self.accountID = accountID
        }
    }

    public var repositoryID: String
    /// Nil for a new one.
    public var environmentID: String?
    public var name: String
    public var hostID: String?
    /// The services it has, each with its memory limit in megabytes.
    public var memoryLimitsMB: [String: Int]
    /// The storage limits of those that have one, in megabytes.
    public var storageLimitsMB: [String: Int]
    /// Where each web app it has is served.
    public var addresses: [String: Address]

    public init(
        repositoryID: String, environmentID: String? = nil, name: String, hostID: String?, memoryLimitsMB: [String: Int], storageLimitsMB: [String: Int] = [:],
        addresses: [String: Address]
    ) {
        self.repositoryID = repositoryID
        self.environmentID = environmentID
        self.name = name
        self.hostID = hostID
        self.memoryLimitsMB = memoryLimitsMB
        self.storageLimitsMB = storageLimitsMB
        self.addresses = addresses
    }

    public var body: [String: Any] {
        let services = Dictionary(uniqueKeysWithValues: memoryLimitsMB.map { name, memoryMB in
            var limits = ["memory_mb": memoryMB]
            limits["storage_limit_mb"] = storageLimitsMB[name]
            return (name, limits)
        })
        var body: [String: Any] = [
            "repository_id": repositoryID, "name": name, "host_id": hostID ?? NSNull(),
            "services": services,
            "addresses": addresses.mapValues { ["subdomain": $0.subdomain, "domain": $0.domain, "account_id": $0.accountID] },
        ]
        if let environmentID { body["environment_id"] = environmentID }
        return body
    }
}

/// What a draft comes to on one host: what is there, what it adds and what it leaves.
public struct EnvironmentHostRoom: Equatable, Identifiable {
    public struct Neighbour: Equatable {
        public var label: String
        public var memoryMB: Int

        public init(label: String, memoryMB: Int) {
            self.label = label
            self.memoryMB = memoryMB
        }
    }

    public var id: String
    public var name: String
    /// The machine it is on, and each one's system.
    public var machine: String?
    public var system: HostSystem?
    public var machineSystem: HostSystem?
    public var spec: String?
    public var totalMB: Int
    public var environments: [Neighbour]
    public var addsMB: Int
    /// The tickets that fit at once beside this environment, and those that fit now.
    public var tickets: Int
    public var ticketsNow: Int
    public var ticketMemoryMB: Int
    public var leftMB: Int
    /// What it is short of; 0 when the environment fits.
    public var missingMB: Int
    public var selectable: Bool

    public init(
        id: String, name: String, machine: String? = nil, system: HostSystem? = nil, machineSystem: HostSystem? = nil, spec: String? = nil, totalMB: Int, environments: [Neighbour] = [],
        addsMB: Int, tickets: Int = 0, ticketsNow: Int = 0, ticketMemoryMB: Int = 0, leftMB: Int, missingMB: Int = 0, selectable: Bool = true
    ) {
        self.id = id
        self.name = name
        self.machine = machine
        self.system = system
        self.machineSystem = machineSystem
        self.spec = spec
        self.totalMB = totalMB
        self.environments = environments
        self.addsMB = addsMB
        self.tickets = tickets
        self.ticketsNow = ticketsNow
        self.ticketMemoryMB = ticketMemoryMB
        self.leftMB = leftMB
        self.missingMB = missingMB
        self.selectable = selectable
    }

    public var fits: Bool { missingMB <= 0 }

    /// A part of the host's memory: whose it is, how much, and what the line says.
    public struct Part: Equatable {
        public enum Owner: Equatable {
            case environment, thisEnvironment, tickets, left
            /// What the host lacks: a line of the list, no part of the bar.
            case missing
        }

        public var owner: Owner
        public var label: String
        public var amount: String
        public var megabytes: Int
        /// Fewer tickets fit than now.
        public var fewerTickets = false
    }

    /// The list under the bar: each environment, this one, the tickets, and what is left or missing.
    public var parts: [Part] {
        var parts = environments.map { Part(owner: .environment, label: $0.label, amount: MemoryText.gigabytes($0.memoryMB), megabytes: $0.memoryMB) }
        parts.append(Part(owner: .thisEnvironment, label: "This environment", amount: MemoryText.gigabytes(addsMB), megabytes: addsMB))
        if ticketsNow > 0 {
            let fewer = tickets < ticketsNow
            let taken = tickets * ticketMemoryMB
            parts.append(Part(
                owner: .tickets, label: "Tickets, \(tickets) at once" + (fewer ? " instead of \(ticketsNow)" : ""), amount: MemoryText.gigabytes(taken),
                megabytes: taken, fewerTickets: fewer
            ))
        }
        if fits {
            parts.append(Part(owner: .left, label: "Left to spare", amount: "\(MemoryText.gigabytes(leftMB)) of \(MemoryText.gigabytes(totalMB))", megabytes: leftMB))
        } else {
            parts.append(Part(owner: .missing, label: "Missing", amount: MemoryText.gigabytes(missingMB), megabytes: missingMB))
        }
        return parts
    }

    /// How much of the bar `part` takes, from 0 to 1.
    public func share(_ part: Part) -> Double { totalMB > 0 ? min(1, Double(part.megabytes) / Double(totalMB)) : 0 }
}

/// Symphony's answer about a draft.
public struct EnvironmentCheck: Equatable {
    /// What is wrong with the name; nil when it can be used.
    public var nameProblem: String?
    /// What is wrong with a web app's address, by the app.
    public var addressProblems: [String: String]
    public var serviceCount: Int
    /// The services that run with the draft, Symphony's word; nil from a Symphony that does not say.
    public var running: Set<String>?
    public var memoryMB: Int
    public var hosts: [EnvironmentHostRoom]
    public var fits: Bool
    public var canSave: Bool

    public init(
        nameProblem: String? = nil, addressProblems: [String: String] = [:], serviceCount: Int, running: Set<String>? = nil, memoryMB: Int,
        hosts: [EnvironmentHostRoom], fits: Bool, canSave: Bool
    ) {
        self.nameProblem = nameProblem
        self.addressProblems = addressProblems
        self.serviceCount = serviceCount
        self.running = running
        self.memoryMB = memoryMB
        self.hosts = hosts
        self.fits = fits
        self.canSave = canSave
    }

    public static func decode(_ data: Data) -> EnvironmentCheck? {
        struct Payload: Decodable {
            struct Neighbour: Decodable {
                let label: String
                let memoryMb: Int
            }

            struct Host: Decodable {
                let id: String
                let name: String
                let machine: String?
                let system: String?
                let machineSystem: String?
                let spec: String?
                let totalMb: Int
                let environments: [Neighbour]?
                let addsMb: Int
                let tickets: Int?
                let ticketsNow: Int?
                let ticketMemoryMb: Int?
                let leftMb: Int?
                let missingMb: Int?
                let selectable: Bool?
            }

            struct Check: Decodable {
                let name: String?
                let addresses: [String: String?]?
                let serviceCount: Int
                let running: [String]?
                let memoryMb: Int
                let hosts: [Host]
                let fits: Bool
                let canSave: Bool
            }

            let check: Check
        }
        guard let check = try? InboxPayload.decoder.decode(Payload.self, from: data).check else { return nil }
        return EnvironmentCheck(
            nameProblem: check.name, addressProblems: (check.addresses ?? [:]).compactMapValues { $0 }, serviceCount: check.serviceCount,
            running: check.running.map(Set.init), memoryMB: check.memoryMb,
            hosts: check.hosts.map { host in
                EnvironmentHostRoom(
                    id: host.id, name: host.name, machine: host.machine, system: host.system.flatMap(HostSystem.init),
                    machineSystem: host.machineSystem.flatMap(HostSystem.init), spec: host.spec,
                    totalMB: host.totalMb, environments: (host.environments ?? []).map { .init(label: $0.label, memoryMB: $0.memoryMb) },
                    addsMB: host.addsMb, tickets: host.tickets ?? 0, ticketsNow: host.ticketsNow ?? 0, ticketMemoryMB: host.ticketMemoryMb ?? 0,
                    leftMB: host.leftMb ?? 0, missingMB: host.missingMb ?? 0, selectable: host.selectable ?? true
                )
            },
            fits: check.fits, canSave: check.canSave
        )
    }
}

/// The page: what is being written, what Symphony last answered about it, and what it says.
public struct EnvironmentForm: Equatable {
    public let repositoryID: String
    /// The environment being edited: nil for a new one.
    public let environmentID: String?
    /// Its name when the page opened, which its title says.
    public let environmentName: String?
    /// The storage limits its live version runs with: one can only grow from there.
    public let appliedStorageLimitsMB: [String: Int]
    public private(set) var setup: EnvironmentSetup?
    /// Why the page has nothing to start with.
    public private(set) var setupProblem: String?
    public private(set) var name = ""
    public private(set) var hostID: String?
    /// The web apps that are off.
    public private(set) var offWebApps: Set<String> = []
    public private(set) var memoryLimitsMB: [String: Int] = [:]
    public private(set) var storageLimitsMB: [String: Int] = [:]
    public private(set) var addresses: [String: EnvironmentDraft.Address] = [:]
    /// A subdomain was written by hand: the name no longer fills it.
    private var subdomainWritten = false
    public private(set) var check: EnvironmentCheck?
    /// The draft the last answer is about.
    private var checkedDraft: EnvironmentDraft?
    /// Why the last question got no answer.
    public private(set) var checkProblem: String?
    public internal(set) var saving = false
    /// Why the last press of the button saved nothing.
    public internal(set) var saveProblem: String?

    public init(
        repositoryID: String, environmentID: String? = nil, environmentName: String? = nil, appliedStorageLimitsMB: [String: Int] = [:],
        setup: EnvironmentSetup? = nil
    ) {
        self.repositoryID = repositoryID
        self.environmentID = environmentID
        self.environmentName = environmentName
        self.appliedStorageLimitsMB = appliedStorageLimitsMB
        if let setup { start(with: setup) }
    }

    public mutating func start(with setup: EnvironmentSetup) {
        self.setup = setup
        setupProblem = nil
        name = setup.name
        hostID = setup.hostID
        offWebApps = Set(setup.services.filter { $0.kind == .web && !$0.on }.map(\.name))
        memoryLimitsMB = Dictionary(setup.services.map { ($0.name, $0.memoryMB) }, uniquingKeysWith: { first, _ in first })
        storageLimitsMB = Dictionary(
            setup.services.compactMap { service in service.storageLimitMB.map { (service.name, $0) } }, uniquingKeysWith: { first, _ in first }
        )
        addresses = setup.addresses
        subdomainWritten = environmentID != nil
    }

    // MARK: Writing

    public mutating func write(name: String) {
        guard setup?.nameFixed != true else { return }
        self.name = name
        if !subdomainWritten, let first = webApps.first?.name { addresses[first]?.subdomain = name }
    }

    public mutating func write(subdomain: String, of service: String) {
        addresses[service]?.subdomain = subdomain
        subdomainWritten = true
    }

    public mutating func choose(domain name: String, of service: String) {
        guard let domain = setup?.domains.first(where: { $0.name == name }) else { return }
        addresses[service]?.domain = domain.name
        addresses[service]?.accountID = domain.accountID
    }

    public mutating func choose(memoryMB: Int, of service: String) { memoryLimitsMB[service] = memoryMB }

    public mutating func choose(storageLimitMB: Int, of service: String) { storageLimitsMB[service] = storageLimitMB }

    public mutating func choose(host id: String) {
        guard setup?.hostFixed != true else { return }
        hostID = id
    }

    public mutating func toggle(webApp name: String) {
        guard switchReason(name) == nil else { return }
        if offWebApps.remove(name) == nil { offWebApps.insert(name) }
    }

    // MARK: Asking

    /// What is sent to Symphony, for its answer and to be saved; nil before there is anything to start with.
    public var draft: EnvironmentDraft? {
        guard setup != nil else { return nil }
        // Every limit but an off web app's: Symphony says which data runs, and reads only those limits.
        return EnvironmentDraft(
            repositoryID: repositoryID, environmentID: environmentID, name: name, hostID: hostID,
            memoryLimitsMB: memoryLimitsMB.filter { !offWebApps.contains($0.key) }, storageLimitsMB: storageLimitsMB,
            addresses: addresses.filter { !offWebApps.contains($0.key) }
        )
    }

    public mutating func answered(_ check: EnvironmentCheck, about draft: EnvironmentDraft) {
        self.check = check
        checkedDraft = draft
        checkProblem = nil
    }

    public mutating func unanswered(_ problem: String) { checkProblem = problem }

    public mutating func setupFailed(_ problem: String) { setupProblem = problem }

    public mutating func saveRefused(_ problem: String) {
        saving = false
        saveProblem = problem
    }

    /// The last answer is about what the page now says.
    public var isChecked: Bool { checkedDraft != nil && checkedDraft == draft }

    public var canSave: Bool { !saving && isChecked && check?.canSave == true }

    // MARK: What it says

    public var title: String { environmentName.map { "Edit \($0)" } ?? "New environment" }
    public var saveTitle: String { environmentID == nil ? "Create Environment" : "Save" }

    public var services: [EnvironmentSetup.Service] { setup?.services ?? [] }
    public var webApps: [EnvironmentSetup.Service] { services.filter { $0.kind == .web } }
    /// The web apps with an address: those that are on.
    public var servedWebApps: [EnvironmentSetup.Service] { webApps.filter(isOn) }

    /// A web app is on as the page sets it; whether data runs is Symphony's word, from its last check of the draft, or as
    /// it was saved before the first.
    public func isOn(_ service: EnvironmentSetup.Service) -> Bool {
        switch service.kind {
        case .web: !offWebApps.contains(service.name)
        case .database, .cache, .fileStorage: check?.running.map { $0.contains(service.name) } ?? service.on
        default: true
        }
    }

    /// The storage limits Symphony offers `service`, none below what its live version has, and the one it has when it is none of them.
    public func storageLimitStepsMB(of service: String) -> [Int] {
        guard let limit = storageLimitsMB[service] else { return [] }
        let steps = (setup?.storageLimitStepsMB ?? []).filter { $0 >= appliedStorageLimitsMB[service] ?? 0 }
        return steps.contains(limit) ? steps : (steps + [limit]).sorted()
    }

    /// The services that are on and need `name`. Whether one is on is asked only of those: for a data service it asks this.
    public func users(of name: String) -> [String] { services.filter { $0.needs.contains(name) && isOn($0) }.map(\.name) }

    /// The services `name` depends on, and those that depend on it.
    public func kin(of name: String) -> Set<String> {
        Set((services.first { $0.name == name }?.needs ?? []) + users(of: name))
    }

    /// Why a service can't be switched; nil when it can.
    public func switchReason(_ name: String) -> String? {
        let users = users(of: name)
        if !users.isEmpty { return "\(RepoInfrastructure.and(users)) depend\(users.count > 1 ? "" : "s") on it" }
        guard let service = services.first(where: { $0.name == name }) else { return nil }
        guard service.kind == .web else {
            guard !isOn(service) else { return "Always deployed" }
            let needing = services.filter { $0.needs.contains(name) }.map(\.name)
            let one = needing.count == 1
            return "Only \(RepoInfrastructure.and(needing)) \(one ? "uses" : "use") it, and \(one ? needing[0] : "they") \(one ? "is" : "are") off"
        }
        if webApps.count == 1 { return "The only web app" }
        return isOn(service) && servedWebApps.count == 1 ? "At least one web app" : nil
    }

    /// "Address", or "Address of admin" when there are several.
    public func addressLabel(_ service: String) -> String { servedWebApps.count > 1 ? "Address of \(service)" : "Address" }

    public var nameProblem: String? { check?.nameProblem }

    public func addressProblem(_ service: String) -> String? { check?.addressProblems[service] }

    /// The host chosen, as the last answer has it.
    public var host: EnvironmentHostRoom? { check?.hosts.first { $0.id == hostID } }

    /// How the host it goes on is named: with its machine when another host has the same name.
    public var hostLabel: HostLabel? {
        host.map { host in
            let name = host.name.lowercased()
            let shared = check?.hosts.contains { $0.id != host.id && $0.name.lowercased() == name } == true
            return HostLabel(host.name, system: host.system, machine: shared ? host.machine : nil)
        }
    }

    /// What the summary says of the draft: each question with whether it is settled.
    public struct Verdict: Equatable {
        public var settled: Bool
        public var sentence: String
    }

    /// None while Symphony gives no answer: the last ones are about an earlier draft.
    public var verdicts: [Verdict] {
        guard let check, checkProblem == nil else { return [] }
        let address = servedWebApps.lazy.compactMap { check.addressProblems[$0.name] }.first
        var verdicts = [
            Verdict(settled: check.nameProblem == nil, sentence: check.nameProblem.map { "Name: \(Self.continued($0))" } ?? "Name is free"),
            Verdict(settled: address == nil, sentence: address.map { "Address: \(Self.continued($0))" }
                ?? (servedWebApps.count > 1 ? "Addresses are free" : "Address is free")),
        ]
        if let host {
            verdicts.append(Verdict(
                settled: host.fits, sentence: host.fits ? "Fits on \(host.name)" : "\(host.name) is \(MemoryText.gigabytes(host.missingMB)) short"
            ))
        } else {
            verdicts.append(Verdict(settled: false, sentence: "No host is chosen"))
        }
        return verdicts
    }

    /// `sentence` after a colon: its first letter small.
    private static func continued(_ sentence: String) -> String { sentence.prefix(1).lowercased() + sentence.dropFirst() }
}

/// Memory and storage in words.
public enum MemoryText {
    /// A limit: "512 MB", "1 GB", "1.5 GB".
    public static func limit(_ megabytes: Int) -> String {
        guard megabytes >= 1024 else { return "\(megabytes) MB" }
        let tenths = Int((Double(megabytes) / 1024 * 10).rounded())
        return tenths % 10 == 0 ? "\(tenths / 10) GB" : "\(tenths / 10).\(tenths % 10) GB"
    }

    /// An amount to compare with others: "0.9 GB", "19.5 GB".
    public static func gigabytes(_ megabytes: Int) -> String {
        let tenths = Int((Double(megabytes) / 1024 * 10).rounded())
        return "\(tenths / 10).\(abs(tenths % 10)) GB"
    }

    /// What is used of a limit: "53 of 512 MB", "55 of 1 GB", "1.2 GB of 2 GB".
    public static func used(_ megabytes: Double, of limitMB: Int?) -> String {
        let used = Int(megabytes.rounded())
        guard let limitMB else { return limit(used) }
        return used < 1024 ? "\(used) of \(limit(limitMB))" : "\(limit(used)) of \(limit(limitMB))"
    }

    /// What is stored, of a limit when there is one: "48 MB stored", "300 MB of 5 GB", "1.2 GB of 5 GB".
    public static func stored(_ megabytes: Int, of limitMB: Int?) -> String {
        limit(megabytes) + (limitMB.map { " of \(limit($0))" } ?? " stored")
    }
}
