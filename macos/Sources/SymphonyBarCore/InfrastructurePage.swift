import Combine
import Foundation

// Settings › Infrastructure (SY-8), as the prototype draws it (`docs/design/prototypes/repos-infrastructure`, Page =
// Settings): lists of List cards, Hosts (every account at a host provider, Owned among them), Networks (every account
// at a network provider: the tailnet a machine joins when it enrols) and Domains (every account at a domain provider),
// each with its Add…, and beside them the picked account: its name and its check as a
// Situation line, Remove…, its Access (the credential fields, the default region, the last check and Check again), and
// its hosts or, for Owned, its machines with Add a machine…; a domain account's zones. Everything comes from the last
// read; the page computes only words and ages.

/// The page drawn from one read of the providers and one of the hosts.
/// Where the run image's pull credential stands: not set, set, or refused by ghcr until a person replaces it.
public enum PullCredentialState: Equatable {
    case notSet, set, refused
}

/// Where Symphony's Claude connection stands, never its token: connected or not, and when the token expires.
public struct ClaudeConnection: Equatable {
    public var connected: Bool
    public var expired: Bool
    public var expiresAt: Date?

    public init(connected: Bool, expired: Bool = false, expiresAt: Date? = nil) {
        self.connected = connected
        self.expired = expired
        self.expiresAt = expiresAt
    }

    /// The read of the connection: `{"connected", "expired", "set_at", "expires_at"}`, never the token.
    public static let path = "api/v1/infrastructure/claude"

    static func decode(_ data: Data) -> ClaudeConnection? {
        struct Payload: Decodable {
            let connected: Bool
            let expired: Bool?
            let expiresAt: String?
        }
        guard let payload = try? InboxPayload.decoder.decode(Payload.self, from: data) else { return nil }
        return ClaudeConnection(
            connected: payload.connected, expired: payload.expired ?? false, expiresAt: payload.expiresAt.flatMap(SymphonyState.parseDate)
        )
    }
}

/// A Claude login under way: the sign-in address opened in the browser, and the code the person copies back from it.
public struct ClaudeLogin: Equatable {
    public enum Phase: Equatable {
        case editing
        case finishing
    }

    public let loginID: String
    public let url: URL
    public var code = ""
    public var phase: Phase = .editing

    public init(loginID: String, url: URL) {
        self.loginID = loginID
        self.url = url
    }

    /// Finish is on once a code is entered, and off while it is on its way.
    public var canFinish: Bool { phase == .editing && !code.trimmingWhitespace().isEmpty }

    static func decode(_ data: Data) -> ClaudeLogin? {
        struct Payload: Decodable {
            let loginId: String
            let url: String
        }
        guard let payload = try? InboxPayload.decoder.decode(Payload.self, from: data), let url = URL(string: payload.url) else { return nil }
        return ClaudeLogin(loginID: payload.loginId, url: url)
    }
}

/// The Claude account's row: where the connection stands, the login under way, an action on its way, and the engine's
/// last refusal. One row now; the Anthropic group can hold a list of them later.
public struct ClaudeAccountRow: Equatable {
    public var connection: ClaudeConnection
    public var login: ClaudeLogin?
    public var acting: Bool
    public var refusal: String?

    public init(connection: ClaudeConnection, login: ClaudeLogin? = nil, acting: Bool = false, refusal: String? = nil) {
        self.connection = connection
        self.login = login
        self.acting = acting
        self.refusal = refusal
    }

    /// Why Connect, Reconnect and Disconnect are off: one of them is on its way.
    public var actingReason: String? { acting ? "Working" : nil }

    /// Why Finish is off: no code yet, or the code on its way.
    public var finishWaitReason: String? {
        guard let login else { return nil }
        if login.phase == .finishing { return "Finishing" }
        return login.canFinish ? nil : "Enter the code the sign-in page showed"
    }
}

public struct InfrastructurePage: Equatable {
    public let providers: InfrastructureProviders
    public let hosts: InfrastructureHosts
    public let now: Date

    public init(providers: InfrastructureProviders, hosts: InfrastructureHosts, now: Date) {
        self.providers = providers
        self.hosts = hosts
        self.now = now
    }

    public static let hostsTitle = "Hosts"
    public static let networksTitle = "Networks"
    public static let domainsTitle = "Domains"
    public static let addHostProviderTitle = "Add a Host Provider…"
    public static let addNetworkTitle = "Add a Network…"
    public static let addDomainProviderTitle = "Add a Domain Provider…"
    public static let addMachineTitle = "Add a machine…"
    public static let accessTitle = "Access"
    public static let machinesTitle = "Machines"
    public static let zonesTitle = "Zones"
    public static let checkAgainTitle = "Check again"
    public static let removeTitle = "Remove…"
    public static let defaultRegionLabel = "Default region"
    public static let lastCheckLabel = "Last check"
    /// A stored credential is never read back: its field shows it is set.
    public static let storedCredential = "••••••••"
    public static let noHeartbeat = "No heartbeat"
    public static let runImageTitle = "Run image"
    public static let pullCredentialLabel = "Pull credential"
    public static let setTitle = "Set…"
    public static let replaceTitle = "Replace…"
    public static let anthropicTitle = "Anthropic"
    public static let claudeLabel = "Claude"
    public static let connectTitle = "Connect"
    public static let reconnectTitle = "Reconnect"
    public static let disconnectTitle = "Disconnect"
    public static let disconnectConfirmation = "Disconnect Claude?"
    public static let finishTitle = "Finish"
    public static let claudeCodePlaceholder = "Code"

    /// The Claude account's one line: never the token itself.
    public static func claudeConnectionState(_ connection: ClaudeConnection, timeZone: TimeZone = .current) -> String {
        guard connection.connected else { return "Not connected" }
        let word = connection.expired ? "Expired" : "Connected · expires"
        guard let expiresAt = connection.expiresAt else { return connection.expired ? "Expired" : "Connected" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "MMM d, yyyy"
        return "\(word) \(formatter.string(from: expiresAt))"
    }

    /// The pull credential's one word: the app never holds the credential itself.
    public static func pullCredentialState(_ state: PullCredentialState) -> String {
        switch state {
        case .notSet: "Not set"
        case .set: "Set"
        case .refused: "Refused"
        }
    }

    /// One List card: the account's name, its one fact (its hosts, machines or zones) and its check.
    public struct Card: Equatable, Identifiable {
        public let id: String
        public let kind: InfrastructureKind
        public let title: String
        public let fact: String?
        public let status: DesignTokens.Status
        public let statusLine: String
        public let live: Bool
    }

    /// A host on one line: its heartbeat dot, its name, what the machine is, the repositories on it, and its price or
    /// when it enrolled with its heartbeat. A machine's host VM follows its machine, nested, with Restart and Recreate.
    public struct HostRow: Equatable, Identifiable {
        public let id: String
        public let name: String
        public let spec: String?
        public let repositories: String?
        public let trail: String
        /// It reported: the dot is live.
        public let reporting: Bool
        /// The engine's status beside the heartbeat ("Restarting host", "Machine offline"), nil when none.
        public var status: String? = nil
        /// A machine's host VM: drawn under its machine, with Restart and Recreate.
        public var hostVM: Bool = false
        /// A machine's host VM settings ("8 cores · 16 GB · 100 GB"), the ones waiting while a change is, nil before any.
        public var vmSettings: String? = nil
        /// A machine whose host VM settings can be changed here: it said what it has.
        public var vmSettingsEditable: Bool = false

        /// Working while the engine restarts or recreates it, a problem while its machine is offline, done while it
        /// reports, else idle.
        public var dot: DesignTokens.Status {
            switch status {
            case InfrastructurePage.machineOffline: .problem
            case .some: .working
            case nil: reporting ? .done : .idle
            }
        }
    }

    public static let machineOffline = "Machine offline"
    public static let restartHostTitle = "Restart"
    public static let recreateHostTitle = "Recreate…"
    public static let recreateConfirmation = "Recreate the host VM from its image? The sandboxes on it are lost."
    public static let vmSettingsTitle = "VM settings…"

    /// One row of Access: a credential field, the default region, or the last check.
    public struct AccessRow: Equatable, Identifiable {
        public var id: String { label }
        public let label: String
        public let value: String
        public let mono: Bool
        public let error: String?
    }

    /// The picked account.
    public struct Detail: Equatable {
        public let id: String
        public let kind: InfrastructureKind
        public let name: String
        public let provider: String
        public let owned: Bool
        public let state: ProvidersPage.State
        /// Its credential fields and default region; empty for Owned.
        public let access: [AccessRow]
        /// "Checked 2 h ago", with Check again beside it; nil for Owned.
        public let lastCheck: String?
        /// Hosts, or Owned's machines.
        public let hosts: [HostRow]
        public let zones: [String]
    }

    /// Every account at a host provider, in the read's order: Owned among them, always, with no credential line.
    public var hostCards: [Card] {
        providers.providers.filter { !$0.isNetwork }.flatMap { provider in provider.accounts.map { card($0, at: provider, kind: .host) } }
    }

    /// Every account at a network provider: the tailnet a machine joins when it enrols.
    public var networkCards: [Card] {
        providers.providers.filter(\.isNetwork).flatMap { provider in provider.accounts.map { card($0, at: provider, kind: .network) } }
    }

    private var cards: [Card] { hostCards + networkCards + domainCards }

    /// Every account at a domain provider.
    public var domainCards: [Card] {
        providers.domainProviders.flatMap { provider in provider.accounts.map { card($0, at: provider, kind: .domain) } }
    }

    /// The card shown picked: `selection`, else the first host account.
    public func selected(_ selection: String?) -> Card? {
        cards.first { $0.id == selection } ?? cards.first
    }

    /// The id `step` cards from `selection` across the lists, for the arrow keys; nil past either end.
    public func id(after selection: String?, step: Int) -> String? {
        let ids = cards.map(\.id)
        guard let current = selected(selection), let index = ids.firstIndex(of: current.id) else { return nil }
        let next = index + step
        return ids.indices.contains(next) ? ids[next] : nil
    }

    /// The account's id that mints enrolment tokens: Owned's.
    public var ownedAccountID: String? {
        providers.providers.first(where: \.isOwned)?.accounts.first?.id
    }

    /// The providers Add… offers on a list: every row the read holds, Owned aside (it is always there, with no
    /// credential to add).
    public func addChoices(_ kind: InfrastructureKind) -> [InfrastructureProvider] {
        switch kind {
        case .host: providers.providers.filter { !$0.isOwned && !$0.isNetwork }
        case .network: providers.providers.filter(\.isNetwork)
        case .domain: providers.domainProviders
        }
    }

    public func provider(_ id: String, kind: InfrastructureKind) -> InfrastructureProvider? {
        rows(kind).first { $0.id == id }
    }

    private func rows(_ kind: InfrastructureKind) -> [InfrastructureProvider] {
        kind == .domain ? providers.domainProviders : providers.providers
    }

    /// The picked account's page.
    public func detail(_ selection: String?) -> Detail? {
        guard let card = selected(selection) else { return nil }
        guard let provider = rows(card.kind).first(where: { $0.accounts.contains { $0.id == card.id } }),
            let account = provider.accounts.first(where: { $0.id == card.id })
        else { return nil }
        let owned = provider.isOwned
        let hosts = card.kind == .host ? hostsOf(account.id) : []
        var access: [AccessRow] = []
        if !owned {
            let refusal = account.credentialCheck == "refused" ? account.credentialCheckReason : nil
            access = provider.credentialFields.enumerated().map { index, field in
                AccessRow(label: field.label, value: Self.storedCredential, mono: true, error: index == 0 ? refusal : nil)
            }
            if let region = account.defaultRegion { access.append(AccessRow(label: Self.defaultRegionLabel, value: region, mono: true, error: nil)) }
        }
        return Detail(
            id: account.id, kind: card.kind, name: account.name, provider: provider.name, owned: owned,
            state: owned ? ownedState(hosts) : checkState(account), access: access, lastCheck: owned ? nil : checkLine(account),
            hosts: Self.machinesFirst(hosts).map { hostRow($0, owned: owned, provider: provider) }, zones: account.zones
        )
    }

    // MARK: - Words

    private func card(_ account: InfrastructureAccount, at provider: InfrastructureProvider, kind: InfrastructureKind) -> Card {
        if kind != .host {
            let status = Self.checkStatus(account)
            let fact = kind == .domain ? Self.count(account.zones.count, "zone") : nil
            return Card(
                id: account.id, kind: kind, title: account.name, fact: fact, status: status.status,
                statusLine: checkLine(account), live: status.live
            )
        }
        let hosts = hostsOf(account.id)
        if provider.isOwned {
            // A machine's host VM is not a machine of its own.
            let hosts = hosts.filter { $0.machineID == nil }
            return Card(
                id: account.id, kind: kind, title: account.name, fact: Self.count(hosts.count, "machine"),
                status: hosts.isEmpty ? .idle : .done, statusLine: hosts.isEmpty ? "No machine yet" : "Enrolled", live: !hosts.isEmpty
            )
        }
        let status = Self.checkStatus(account)
        return Card(
            id: account.id, kind: kind, title: account.name, fact: Self.count(hosts.count, "host"), status: status.status,
            statusLine: checkLine(account), live: status.live
        )
    }

    /// "Checked 2 h ago", "Refused · 3 h ago", "Not checked".
    func checkLine(_ account: InfrastructureAccount) -> String {
        let age = account.credentialCheckedAt.map { Self.ago($0, now: now) }
        switch account.credentialCheck {
        case "ok": return ["Checked", age].compactMap { $0 }.joined(separator: " ")
        case "refused": return ["Refused", age].compactMap { $0 }.joined(separator: " · ")
        default: return "Not checked"
        }
    }

    static func checkStatus(_ account: InfrastructureAccount) -> (status: DesignTokens.Status, live: Bool) {
        switch account.credentialCheck {
        case "ok": (.done, true)
        case "refused": (.problem, false)
        default: (.idle, false)
        }
    }

    private func checkState(_ account: InfrastructureAccount) -> ProvidersPage.State {
        let age = account.credentialCheckedAt.map { Self.ago($0, now: now) } ?? ""
        switch account.credentialCheck {
        case "ok":
            return ProvidersPage.State(status: .done, word: "Checked", cause: age, waits: nil, short: checkLine(account), live: true)
        case "refused":
            return ProvidersPage.State(
                status: .problem, word: "Refused", cause: age, waits: account.credentialCheckReason, short: checkLine(account), live: false
            )
        default:
            return ProvidersPage.State(status: .idle, word: "Not checked", cause: "", waits: nil, short: "Not checked", live: false)
        }
    }

    private func ownedState(_ hosts: [InfrastructureHost]) -> ProvidersPage.State {
        guard !hosts.isEmpty else {
            return ProvidersPage.State(status: .idle, word: "No machine yet", cause: "", waits: nil, short: "No machine yet", live: false)
        }
        let word = Self.count(hosts.filter { $0.machineID == nil }.count, "machine") ?? ""
        let cause = hosts.allSatisfy { $0.lastReportedAt != nil } ? "every one with a heartbeat" : ""
        return ProvidersPage.State(status: .done, word: word, cause: cause, waits: nil, short: word, live: true)
    }

    private func hostRow(_ host: InfrastructureHost, owned: Bool, provider: InfrastructureProvider) -> HostRow {
        let heartbeat = host.lastReportedAt.map { Self.ago($0, now: now) } ?? Self.noHeartbeat
        let first: String? = owned
            ? host.enrolledAt.map { "enrolled \(Self.ago($0, now: now))" }
            : host.sizeID.flatMap { provider.prices[$0] }.map(Self.price)
        let vm = host.isMachine ? host.hostVMState.map { "VM \($0.lowercased())" } : nil
        return HostRow(
            id: host.id, name: host.name, spec: host.machine.map(Self.spec),
            repositories: host.repositories.isEmpty ? nil : host.repositories.joined(separator: ", "),
            trail: [first, vm, host.status, heartbeat].compactMap { $0 }.joined(separator: " · "), reporting: host.lastReportedAt != nil,
            status: host.status, hostVM: host.machineID != nil, vmSettings: (host.vmSettingsWanted ?? host.vmSettings).map { "VM \($0.line)" },
            vmSettingsEditable: host.isMachine && host.vmSettingsLimits != nil
        )
    }

    /// The hosts in the read's order, each machine's host VMs right after it (a VM whose machine isn't listed stays in
    /// its place).
    static func machinesFirst(_ hosts: [InfrastructureHost]) -> [InfrastructureHost] {
        let ids = Set(hosts.map(\.id))
        let nested = { (host: InfrastructureHost) in host.machineID.map(ids.contains) ?? false }
        return hosts.filter { !nested($0) }.flatMap { host in [host] + hosts.filter { $0.machineID == host.id } }
    }

    private func hostsOf(_ accountID: String) -> [InfrastructureHost] {
        hosts.hosts.filter { $0.accountID == accountID }
    }

    /// "1 host", "3 zones"; nil for none.
    static func count(_ count: Int, _ noun: String) -> String? {
        count == 0 ? nil : count == 1 ? "1 \(noun)" : "\(count) \(noun)s"
    }

    /// "2 vCPU · 4 GB · 50 GB".
    static func spec(_ machine: InfrastructureHost.Machine) -> String {
        "\(machine.vcpu) vCPU · \(number(machine.ramGB)) GB · \(number(machine.diskGB)) GB"
    }

    /// "R$ 103/mo".
    static func price(_ reais: Double) -> String { "R$ \(number(reais))/mo" }

    static func number(_ value: Double) -> String {
        value.rounded() == value ? String(Int(value)) : String(format: "%.1f", value)
    }

    /// "4 s ago", "2 h ago".
    static func ago(_ date: Date, now: Date) -> String {
        "\(Overview.duration(Int(now.timeIntervalSince(date)))) ago"
    }
}

// MARK: - The sheets

/// Add… on a list: the providers it offers, the one picked, the account's name, the credential fields that provider's
/// row declares and its default region when it has regions; then the check, and the engine's refusal when it fails.
public struct InfrastructureAddDraft: Equatable {
    public enum Phase: Equatable {
        case editing
        /// The add is on its way: the engine checks the credential before the account joins.
        case checking
        /// The engine refused it, with its reason; nothing was added.
        case refused(String)
    }

    public let kind: InfrastructureKind
    public let choices: [InfrastructureProvider]
    public var providerID: String
    public var name: String
    public var values: [String: String]
    public var region: String?
    public var phase: Phase

    public init(kind: InfrastructureKind, choices: [InfrastructureProvider]) {
        self.kind = kind
        self.choices = choices
        providerID = choices.first?.id ?? ""
        name = ""
        values = [:]
        region = nil
        phase = .editing
        pick(providerID)
    }

    public var title: String {
        if phase == .checking, let provider { return "Checking \(provider.name)" }
        switch kind {
        case .host: return "Add a host provider"
        case .network: return "Add a network"
        case .domain: return "Add a domain provider"
        }
    }

    public static let submitTitle = "Check and Add"
    public static let addTitle = "Add"
    public static let nameLabel = "Name"
    public static let credentialLabel = "Credential"
    public static let checkingLine = "checking"

    public var provider: InfrastructureProvider? { choices.first { $0.id == providerID } }
    public var fields: [InfrastructureCredentialField] { provider?.credentialFields ?? [] }
    /// The regions the picker offers: the provider's, and none (no picker) when it has none.
    public var regions: [String] { kind == .host ? provider?.regions ?? [] : [] }

    /// Picks the provider `id`: its fields start empty, its first region is picked, and the name starts as the
    /// prototype's.
    public mutating func pick(_ id: String) {
        guard let provider = choices.first(where: { $0.id == id }) else { return }
        providerID = id
        values = [:]
        region = regions.first
        name = "\(provider.name.split(separator: " ").first.map(String.init) ?? provider.name) · main"
        if case .refused = phase { phase = .editing }
    }

    /// Check and Add waits for a name and every credential field, and for an add on its way.
    public var canSubmit: Bool {
        phase != .checking && provider != nil && !name.trimmingWhitespace().isEmpty
            && fields.allSatisfy { !(values[$0.name] ?? "").trimmingWhitespace().isEmpty }
    }

    /// Why the sheet's button waits: the check on its way. A field left empty draws no reason; the button does nothing
    /// until every field is filled (`canSubmit`).
    public var waitReason: String? {
        phase == .checking ? "Checking the credential" : nil
    }

    /// The add this draft sends.
    public var control: InfrastructureControl {
        InfrastructureControl.addAccount(
            kind: kind, providerID: providerID, name: name.trimmingWhitespace(), region: regions.isEmpty ? nil : region,
            credentials: Dictionary(uniqueKeysWithValues: fields.map { ($0.name, (values[$0.name] ?? "").trimmingWhitespace()) })
        )
    }

    /// The refusal shown on the first credential field.
    public var refusal: String? {
        if case let .refused(reason) = phase { return reason }
        return nil
    }
}

/// Owned's Add a machine…: for a Windows PC, the join address and the pairing code; for a Linux machine, the token
/// minted under Owned and the user-data to boot it with.
public enum InfrastructureEnrolmentSheet: Equatable {
    case minting
    case minted(InfrastructureEnrolment)
    case refused(String)

    public static let title = "Add a machine"
    public static let windowsTitle = "On a Windows PC, open this address and type the code"
    public static let joinLabel = "Address"
    public static let pairingLabel = "Pairing code"
    public static let noJoinAddress = "Start Tailscale on this Mac for an address"
    public static let copyAddressTitle = "Copy address"
    public static let tokenLabel = "Enrolment token"
    public static let userDataTitle = "On a Linux machine, boot an Ubuntu cloud image with this user-data"
    public static let waitingLine = "Waiting for the machine to join…"
    public static let copyTitle = "Copy user-data"
    public static let closeTitle = "Close"

    /// The token as the sheet shows it: its start and its end. The whole token is in the user-data.
    public static func shortToken(_ token: String) -> String {
        token.count <= 16 ? token : "\(token.prefix(12))…\(token.suffix(2))"
    }

    /// "one use, expires in 59 min".
    public static func expiry(_ expiresAt: Date?, now: Date) -> String {
        guard let expiresAt else { return "one use" }
        return "one use, expires in \(Overview.duration(Int(expiresAt.timeIntervalSince(now).rounded())))"
    }
}

/// The engine's refusal of a Check again or Remove, on the account it was for.
public struct InfrastructureNotice: Equatable {
    public let accountID: String
    public let message: String

    public init(accountID: String, message: String) {
        self.accountID = accountID
        self.message = message
    }
}

/// A machine's host VM settings as VM settings… edits them: the machine, the settings it has, the ones chosen, what
/// each may be, and whether the change is on its way or was refused.
public struct InfrastructureVMSettingsDraft: Equatable {
    public enum Phase: Equatable {
        case editing
        case saving
        case refused(String)
    }

    public let hostID: String
    public let machineName: String
    public let current: InfrastructureVMSettings?
    public let limits: InfrastructureVMSettingsLimits
    public var chosen: InfrastructureVMSettings
    public var phase: Phase = .editing

    public static let cpuLabel = "CPU"
    public static let memoryLabel = "Memory"
    public static let diskLabel = "Disk"
    public static let saveTitle = "Save"
    public static let savingTitle = "Saving…"

    public init(hostID: String, machineName: String, current: InfrastructureVMSettings?, limits: InfrastructureVMSettingsLimits, chosen: InfrastructureVMSettings) {
        self.hostID = hostID
        self.machineName = machineName
        self.current = current
        self.limits = limits
        self.chosen = chosen
    }

    /// "Host VM · tony-pc".
    public var title: String { "Host VM · \(machineName)" }

    /// Why Save is off: nothing changed, a value out of what the machine allows, or the change on its way.
    public var waitReason: String? {
        if phase == .saving { return "Saving" }
        if !limits.allows(chosen) { return "Outside what this machine allows" }
        if chosen == current { return "Nothing changed" }
        return nil
    }

    public var canSubmit: Bool { waitReason == nil }

    public var control: InfrastructureControl { .changeVMSettings(hostID: hostID, settings: chosen) }

    /// The engine's refusal, shown under the settings.
    public var refusal: String? {
        if case let .refused(reason) = phase { return reason }
        return nil
    }
}

/// The run image's pull credential being entered: a username and a token, sent once and never shown again.
public struct InfrastructurePullCredentialDraft: Equatable {
    public enum Phase: Equatable {
        case editing
        case saving
        case refused(String)
    }

    public var username = ""
    public var token = ""
    public var phase: Phase = .editing

    public static let title = "Run image pull credential"
    public static let usernameLabel = "Username"
    public static let tokenLabel = "Token"
    public static let saveTitle = "Save"
    public static let savingTitle = "Saving…"

    public init() {}

    /// Why Save is off: a field left empty, or the credential on its way.
    public var waitReason: String? {
        if phase == .saving { return "Saving" }
        if username.trimmingWhitespace().isEmpty || token.trimmingWhitespace().isEmpty { return "Enter a username and a token" }
        return nil
    }

    public var canSubmit: Bool { waitReason == nil }

    public var control: InfrastructureControl {
        .setImagePullCredential(username: username.trimmingWhitespace(), token: token.trimmingWhitespace())
    }

    /// The engine's refusal, shown under the fields.
    public var refusal: String? {
        if case let .refused(reason) = phase { return reason }
        return nil
    }
}

/// The sheet over the page.
public enum InfrastructureSheet: Equatable {
    case add(InfrastructureAddDraft)
    case enrol(InfrastructureEnrolmentSheet)
    case vmSettings(InfrastructureVMSettingsDraft)
    case pullCredential(InfrastructurePullCredentialDraft)
}

// MARK: - The page's reads and writes

/// What the page holds while it shows: the last read of the providers and the hosts, the account picked, the sheet
/// over it, and the engine's refusal of the last Check again or Remove. Every write is followed by a read, and the page
/// shows what that read answered: nothing of an earlier read is kept when a read fails.
@MainActor
public final class InfrastructureSettings: ObservableObject {
    @Published public private(set) var page: InfrastructurePage?
    /// Why there is no page: nothing answered, a Symphony older than the reads, or another answer.
    @Published public private(set) var readError: InfrastructureReadError?
    @Published public var selection: String?
    @Published public var sheet: InfrastructureSheet?
    /// The account a Check again or Remove is on its way for.
    @Published public private(set) var acting: String?
    /// The engine's refusal of the last Check again or Remove, on the account it was for.
    @Published public private(set) var notice: InfrastructureNotice?
    /// Where the run image's pull credential stands; nil from a Symphony older than it, which draws no row for it.
    @Published public private(set) var pullCredential: PullCredentialState?
    /// Where Symphony's Claude connection stands; nil from a Symphony older than it, which draws no Anthropic group.
    @Published public private(set) var claudeConnection: ClaudeConnection?
    /// The Claude login under way: its code field and Finish show in the Claude row.
    @Published public private(set) var claudeLogin: ClaudeLogin?
    /// Connect, Finish or Disconnect on its way.
    @Published public private(set) var claudeActing = false
    /// The engine's refusal of the last Connect, Finish or Disconnect, under the Claude row.
    @Published public private(set) var claudeRefusal: String?

    /// The read of whether the pull credential is set, and whether ghcr refused it: `{"set": bool, "refused": bool}`,
    /// never the credential.
    public static let pullCredentialPath = "api/v1/infrastructure/image_pull_credential"

    private let api: InfrastructureAPI
    private let clock: () -> Date
    private let copy: (String) -> Void
    private let open: (URL) -> Void
    private var reading = false

    /// `open` shows an address in the default browser: the Claude sign-in page.
    public init(
        api: InfrastructureAPI, now: @escaping () -> Date = Date.init, copy: @escaping (String) -> Void, open: @escaping (URL) -> Void = { _ in }
    ) {
        self.api = api
        clock = now
        self.copy = copy
        self.open = open
    }

    /// Reads both lists again and shows what they answer; a failed read shows why, and no earlier read.
    public func read() async {
        async let providers = api.read(InfrastructureProviders.path)
        async let hosts = api.read(InfrastructureHosts.path)
        async let pullCredential = api.read(Self.pullCredentialPath)
        async let claude = api.read(ClaudeConnection.path)
        let (providersRead, hostsRead, pullCredentialRead, claudeRead) = await (providers, hosts, pullCredential, claude)
        self.pullCredential = (try? pullCredentialRead.get()).flatMap(Self.credentialState)
        claudeConnection = (try? claudeRead.get()).flatMap(ClaudeConnection.decode)
        switch (providersRead, hostsRead) {
        case let (.success(providersData), .success(hostsData)):
            guard let providers = InfrastructureProviders.decode(providersData), let hosts = InfrastructureHosts.decode(hostsData) else {
                show(nil, error: .failed("Symphony's infrastructure couldn't be read"))
                return
            }
            show(InfrastructurePage(providers: providers, hosts: hosts, now: clock()), error: nil)
        case let (.failure(error), _), let (_, .failure(error)):
            show(nil, error: error)
        }
    }

    private func show(_ page: InfrastructurePage?, error: InfrastructureReadError?) {
        self.page = page
        readError = error
    }

    // MARK: Add…

    /// Add… on a list: the sheet offering that list's providers.
    public func openAdd(_ kind: InfrastructureKind) {
        guard let page else { return }
        sheet = .add(InfrastructureAddDraft(kind: kind, choices: page.addChoices(kind)))
    }

    /// Changes the add draft in place; nothing while its check runs.
    public func editAdd(_ change: (inout InfrastructureAddDraft) -> Void) {
        guard case var .add(draft) = sheet, draft.phase != .checking else { return }
        change(&draft)
        if case .refused = draft.phase { draft.phase = .editing }
        sheet = .add(draft)
    }

    /// Check and Add: the sheet shows the check while the add is on its way. An account the engine adds closes the
    /// sheet and is picked; a refusal shows its reason, the sheet stays open and nothing joins.
    public func submitAdd() async {
        guard case var .add(draft) = sheet, draft.canSubmit else { return }
        draft.phase = .checking
        sheet = .add(draft)
        let answer = await api.send(draft.control)
        switch answer {
        case let .done(data):
            sheet = nil
            if let id = Self.accountID(data) { selection = id }
        case let .refused(message), let .failed(message):
            if case .add(var current) = sheet {
                current.phase = .refused(message)
                sheet = .add(current)
            }
        }
        await read()
    }

    // MARK: The account

    /// Check again on an account.
    public func check(_ accountID: String, kind: InfrastructureKind) async {
        await act(.check(kind: kind, accountID: accountID), on: accountID)
    }

    /// Remove… on an account, once confirmed: the engine refuses it, with its reason, while a host or an environment
    /// uses the account.
    public func remove(_ accountID: String, kind: InfrastructureKind) async {
        await act(.remove(kind: kind, accountID: accountID), on: accountID)
    }

    private func act(_ control: InfrastructureControl, on accountID: String) async {
        guard acting == nil else { return }
        acting = accountID
        notice = nil
        switch await api.send(control) {
        case .done:
            break
        case let .refused(message), let .failed(message):
            notice = InfrastructureNotice(accountID: accountID, message: message)
        }
        acting = nil
        await read()
    }

    /// The refusal shown on `accountID`'s page, nil when there is none.
    public func notice(for accountID: String) -> String? {
        notice.flatMap { $0.accountID == accountID ? $0.message : nil }
    }

    // MARK: Add a machine…

    /// Add a machine… under Owned: mints a pairing code (a Windows PC) and an enrolment token (a Linux machine's
    /// user-data) and shows both. A Symphony that mints no pairing code shows the token alone.
    public func addMachine() async {
        guard let owner = page?.ownedAccountID else { return }
        sheet = .enrol(.minting)
        async let tokenAnswer = api.send(.mintEnrolmentToken(ownerID: owner))
        async let codeAnswer = api.send(.mintPairingCode(ownerID: owner))
        let (answer, code) = await (tokenAnswer, codeAnswer)
        guard case .enrol = sheet else { return }
        switch answer {
        case let .done(data):
            guard var enrolment = InfrastructureEnrolment.decode(data) else {
                sheet = .enrol(.refused("Symphony's answer couldn't be read"))
                return
            }
            if case let .done(codeData) = code { enrolment.pairing = InfrastructurePairing.decode(codeData) }
            sheet = .enrol(.minted(enrolment))
        case let .refused(message), let .failed(message):
            sheet = .enrol(.refused(message))
        }
    }

    /// Copy user-data: the sheet's user-data on the clipboard.
    public func copyUserData() {
        guard case let .enrol(.minted(enrolment)) = sheet else { return }
        copy(enrolment.userData)
    }

    /// Copy address: the sheet's join address on the clipboard.
    public func copyJoinAddress() {
        guard case let .enrol(.minted(enrolment)) = sheet, let address = enrolment.pairing?.joinURL else { return }
        copy(address)
    }

    // MARK: A machine's host VM settings

    /// VM settings… on a machine: the sheet with its settings (the ones waiting while a change is), within what it allows.
    public func openVMSettings(_ hostID: String) {
        guard let host = page?.hosts.hosts.first(where: { $0.id == hostID }), host.isMachine, let limits = host.vmSettingsLimits else { return }
        let chosen = host.vmSettingsWanted ?? host.vmSettings
            ?? InfrastructureVMSettings(cpuCores: limits.cpuCores.lowerBound, memoryGB: limits.memoryGB.lowerBound, diskGB: limits.diskGB.lowerBound)
        sheet = .vmSettings(InfrastructureVMSettingsDraft(hostID: hostID, machineName: host.name, current: host.vmSettings, limits: limits, chosen: chosen))
    }

    /// Changes the settings draft in place; nothing while it saves.
    public func editVMSettings(_ change: (inout InfrastructureVMSettingsDraft) -> Void) {
        guard case var .vmSettings(draft) = sheet, draft.phase != .saving else { return }
        change(&draft)
        if case .refused = draft.phase { draft.phase = .editing }
        sheet = .vmSettings(draft)
    }

    /// Save: the engine keeps the settings (the machine's ledger records the Director's move) and applies them once the
    /// VM holds no run; the sheet closes. A refusal shows its reason and the sheet stays.
    public func submitVMSettings() async {
        guard case var .vmSettings(draft) = sheet, draft.canSubmit else { return }
        draft.phase = .saving
        sheet = .vmSettings(draft)
        switch await api.send(draft.control) {
        case .done:
            sheet = nil
        case let .refused(message), let .failed(message):
            if case var .vmSettings(current) = sheet {
                current.phase = .refused(message)
                sheet = .vmSettings(current)
            }
        }
        await read()
    }

    // MARK: A machine's host VM

    /// Restart on a host VM: the machine restarts it, and the host's ledger records the Director's move.
    public func restartHost(_ hostID: String) async {
        await act(.restartHost(hostID: hostID), on: accountOf(hostID))
    }

    /// Recreate… on a host VM, once confirmed: the machine recreates it from its image, its sandboxes lost.
    public func recreateHost(_ hostID: String) async {
        await act(.recreateHost(hostID: hostID), on: accountOf(hostID))
    }

    /// The account a host is under, where the page shows a refusal of its action.
    private func accountOf(_ hostID: String) -> String {
        page?.hosts.hosts.first { $0.id == hostID }?.accountID ?? hostID
    }

    /// Closes the sheet; the lists read again, so a machine that enrolled meanwhile shows.
    public func closeSheet() async {
        guard let shown = sheet else { return }
        switch shown {
        case let .add(draft) where draft.phase == .checking: return
        case let .vmSettings(draft) where draft.phase == .saving: return
        case let .pullCredential(draft) where draft.phase == .saving: return
        default: break
        }
        sheet = nil
        await read()
    }

    // MARK: The run image's pull credential

    /// Set… beside the pull credential: the sheet with empty fields, since the stored credential is never read back.
    public func openPullCredential() {
        sheet = .pullCredential(InfrastructurePullCredentialDraft())
    }

    /// Changes the credential draft in place; nothing while it saves.
    public func editPullCredential(_ change: (inout InfrastructurePullCredentialDraft) -> Void) {
        guard case var .pullCredential(draft) = sheet, draft.phase != .saving else { return }
        change(&draft)
        if case .refused = draft.phase { draft.phase = .editing }
        sheet = .pullCredential(draft)
    }

    /// Save: Symphony stores the credential and the sheet closes; a refusal shows its reason and the sheet stays.
    public func submitPullCredential() async {
        guard case var .pullCredential(draft) = sheet, draft.canSubmit else { return }
        draft.phase = .saving
        sheet = .pullCredential(draft)
        switch await api.send(draft.control) {
        case .done:
            sheet = nil
        case let .refused(message), let .failed(message):
            if case var .pullCredential(current) = sheet {
                current.phase = .refused(message)
                sheet = .pullCredential(current)
            }
        }
        await read()
    }

    // MARK: Claude

    /// Connect or Reconnect: Symphony starts Claude Code's login and the sign-in page opens in the browser; the row then
    /// shows the code field and Finish. A refusal shows under the row.
    public func connectClaude() async {
        guard !claudeActing else { return }
        claudeActing = true
        claudeRefusal = nil
        switch await api.send(.startClaudeLogin) {
        case let .done(data):
            if let login = ClaudeLogin.decode(data) {
                claudeLogin = login
                open(login.url)
            } else {
                claudeRefusal = "\(InfrastructureControl.startClaudeLogin.failurePrefix): Symphony's answer couldn't be read"
            }
        case let .refused(message), let .failed(message):
            claudeRefusal = message
        }
        claudeActing = false
    }

    /// Changes the code being entered; nothing while it is on its way.
    public func editClaudeCode(_ code: String) {
        guard var login = claudeLogin, login.phase == .editing else { return }
        login.code = code
        claudeLogin = login
    }

    /// Finish: Symphony hands the code to Claude Code and keeps the token it prints. Either way the login is over: a
    /// refusal (a wrong code, a login that ended) shows under the row, and Connect starts again.
    public func finishClaudeLogin() async {
        guard var login = claudeLogin, login.canFinish else { return }
        login.phase = .finishing
        claudeLogin = login
        claudeActing = true
        claudeRefusal = nil
        switch await api.send(.submitClaudeLoginCode(loginID: login.loginID, code: login.code.trimmingWhitespace())) {
        case .done:
            break
        case let .refused(message), let .failed(message):
            claudeRefusal = message
        }
        claudeLogin = nil
        claudeActing = false
        await read()
    }

    /// Disconnect, once confirmed: Symphony deletes the token it keeps.
    public func disconnectClaude() async {
        guard !claudeActing else { return }
        claudeActing = true
        claudeRefusal = nil
        claudeLogin = nil
        switch await api.send(.disconnectClaude) {
        case .done:
            break
        case let .refused(message), let .failed(message):
            claudeRefusal = message
        }
        claudeActing = false
        await read()
    }

    /// The Claude row as the page draws it; nil from a Symphony older than Connect Claude.
    public var claudeRow: ClaudeAccountRow? {
        claudeConnection.map { ClaudeAccountRow(connection: $0, login: claudeLogin, acting: claudeActing, refusal: claudeRefusal) }
    }

    public var now: Date { clock() }

    static func credentialState(_ data: Data) -> PullCredentialState? {
        struct Payload: Decodable {
            let set: Bool
            /// Absent from a Symphony older than the refusal.
            let refused: Bool?
        }
        guard let payload = try? JSONDecoder().decode(Payload.self, from: data) else { return nil }
        if payload.refused == true { return .refused }
        return payload.set ? .set : .notSet
    }

    static func accountID(_ data: Data) -> String? {
        struct Payload: Decodable {
            struct Account: Decodable {
                let id: String
            }

            let account: Account?
        }
        return (try? JSONDecoder().decode(Payload.self, from: data))?.account?.id
    }
}
