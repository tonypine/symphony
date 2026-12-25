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

public struct InfrastructurePage: Equatable {
    public let providers: InfrastructureProviders
    public let hosts: InfrastructureHosts
    public let now: Date
    /// What runs on the VMs and what waits for them; nil from a Symphony older than run records, which has no Runs tab.
    public let runs: InfrastructureRuns?

    public init(providers: InfrastructureProviders, hosts: InfrastructureHosts, now: Date, runs: InfrastructureRuns? = nil) {
        self.providers = providers
        self.hosts = hosts
        self.now = now
        self.runs = runs
    }

    /// The page's two tabs: what runs, and the machines and accounts.
    public enum Tab: String, CaseIterable {
        case runs, machines

        public var title: String { self == .runs ? InfrastructureRuns.tabTitle : InfrastructureRuns.machinesTabTitle }
    }

    /// A VM's line in the Runs tab: its name and system, how many of Symphony's runs and GitHub's jobs it runs now of
    /// what it takes, and its state.
    public struct RunsVM: Equatable, Identifiable {
        public let id: String
        public let label: HostLabel
        public let symphonyRuns: String
        public let githubJobs: String
        public let state: String
        public let dot: DesignTokens.Status
    }

    /// Each VM that takes work, with what runs on it now: one the engine says takes none (`takesNoWorkPrefix`) is on the
    /// Machines tab alone. A Mac that gives each ticket a VM of its own is one of them, in place of those VMs: they come and
    /// go with the runs.
    public var runsVMs: [RunsVM] {
        let running = runs?.running ?? []
        let takesWork = { (host: InfrastructureHost) in host.status?.hasPrefix(Self.takesNoWorkPrefix) != true }
        return hosts.hosts.filter { ($0.takesRuns || !$0.isMachine && $0.machineID != nil) && takesWork($0) }.map { host in
            let symphony = running.filter { $0.hostId == host.id && !$0.isGitHub }.count
            let github = running.filter { $0.hostId == host.id && $0.isGitHub }.count
            let takes = host.workLimits
            // A Mac's GitHub jobs run in its job VMs, which its limits don't count.
            let runsJobVMs = host.isMachine && host.jobVM != nil
            let githubJobs = takes.map { runsJobVMs ? "\(github)" : $0.githubJobs == 0 ? "Off" : "\(github) of \($0.githubJobs)" } ?? "\(github)"
            return RunsVM(
                id: host.id, label: hosts.label(of: host),
                symphonyRuns: takes.map { "\(symphony) of \($0.tickets)" } ?? "\(symphony)", githubJobs: githubJobs,
                state: host.status ?? (host.lastReportedAt != nil ? Self.readyWord : Self.noHeartbeat), dot: Self.runsDot(host)
            )
        }
    }

    public static let readyWord = "Ready"

    /// A VM's dot in the Runs tab: as its row's on the Machines tab.
    static func runsDot(_ host: InfrastructureHost) -> DesignTokens.Status {
        if host.silence != nil { return .problem }
        return switch host.status {
        case let status? where status.hasPrefix(stoppedByPrefix): .idle
        case let status? where isProblem(status): .problem
        case .some: .working
        case nil: host.lastReportedAt != nil ? .done : .idle
        }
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
    /// when it enrolled with its heartbeat. A machine's host VMs follow it, nested, each with its own settings, Restart, Stop
    /// or Start, and Recreate.
    public struct HostRow: Equatable, Identifiable {
        public let id: String
        /// Its name and system, with its machine when another host has the same name: the row is under its machine, and
        /// leaves that out.
        public let label: HostLabel
        public var name: String { label.name }
        public let spec: String?
        public let repositories: String?
        public let trail: String
        /// It reported: the dot is live.
        public let reporting: Bool
        /// The engine's status beside the heartbeat ("Restarting host", "Machine offline"), nil when none.
        public var status: String? = nil
        /// The engine does not hear it: a problem, whatever words `status` says it in.
        public var isSilent: Bool = false
        /// Why the status says failed, on the line under the host; nil when nothing did.
        public var failure: String? = nil
        /// A machine's host VM: drawn under its machine, with Restart, Stop or Start, and Recreate.
        public var hostVM: Bool = false
        /// What a machine gives its host VMs: the memory of each, of what they may have together ("VMs 11 + 11 + 4 of 27
        /// GB"), or the settings its first is made with ("VM 8 cores · 16 GB · 100 GB"); nil before any.
        public var vmSettings: String? = nil
        /// A host VM whose settings can be changed here, or a machine's whose first is not made: the machine said what it has.
        public var vmSettingsEditable: Bool = false
        /// A host VM that takes runs: how much work it takes at once can be changed here.
        public var workLimitsEditable: Bool = false
        /// A machine of the person's or a VM on one: Rename… is offered.
        public var renameable: Bool = false
        /// A Mac's machine that runs GitHub's macOS jobs in job VMs and has no CI jobs VM row: what its job VM is made with
        /// is changed from its More.
        public var jobVMEditable: Bool = false
        /// This Mac's machine, whose agent fetched the network fence for a person to install: Install the network fence… is
        /// offered.
        public var fenceInstallable: Bool = false
        /// What Recreate… erases, and asks; nil for a row with no Recreate….
        public var recreate: InfrastructureErasure? = nil
        /// What Stop takes offline, and asks; nil for a row with no Stop.
        public var stop: InfrastructureErasure? = nil
        /// What Replace… does, and asks; nil for a row with no Replace….
        public var replace: InfrastructureErasure? = nil
        /// Why Replace… is off; nil when it can be picked.
        public var replaceRefusal: String? = nil
        /// Another VM can be added to this machine; nil for a row that is no machine's, or before it said what it has.
        public var newVM: InfrastructureNewVMOffer? = nil
        /// The sites live on it, a line each.
        public var sites: [SiteLine] = []
        /// What has its desktop and what comes next, "SY-61 QA, then macos checks (app)"; nil while nothing does.
        public var desktop: String? = nil
        /// What Delete… on a host VM deletes, and asks; nil for a row with no Delete….
        public var delete: InfrastructureErasure? = nil
        /// Why Delete… is off; nil when it can be picked.
        public var deleteRefusal: String? = nil
        /// It is being deleted: dimmed, with nothing to do to it.
        public var deleting: Bool = false
        /// A Mac's rows of the VMs it makes for tickets and GitHub jobs; nil for any other host, and from an older agent.
        public var macVMs: MacVMs? = nil
        /// What it used over the last day; nil when nothing was read of it.
        public var usage: UsageRow? = nil
        /// The warnings of what it uses that stand, a line each.
        public var usageWarnings: [UsageWarningRow] = []
        /// A host VM a person stopped: Start stands in Stop's place.
        public var isStopped: Bool = false
        /// The start of `trail` that gives way when the row is narrow (when it enrolled, or its price, and its VM's state),
        /// with the separator after it; empty when the trail is only its status and heartbeat.
        public var trailLead: String = ""
        /// The rest of `trail`: its status and heartbeat, always drawn whole.
        public var trailRest: String { String(trail.dropFirst(trailLead.count)) }

        /// A VM being deleted takes nothing else, and one whose deletion failed only another Delete….
        mutating func keepOnlyDelete(deleting: Bool) {
            (vmSettingsEditable, workLimitsEditable, renameable, isStopped) = (false, false, false, false)
            (recreate, stop, replace, replaceRefusal) = (nil, nil, nil, nil)
            self.deleting = deleting
            if deleting { (delete, deleteRefusal) = (nil, nil) }
        }

        /// Stop asks first, unless nothing goes offline.
        public var stopAsks: Bool { stop.map { $0.holds != "nothing" } ?? false }

        /// A problem while its machine is not heard or a step failed, idle once a person stopped it or while it takes no work
        /// (it runs, and nothing is wrong with it), working while the engine
        /// restarts, stops, recreates or applies settings to it, done while it reports, else idle. A Mac whose fence waits to
        /// be installed, or that takes no macOS job, is itself fine: its dot is its heartbeat's.
        public var dot: DesignTokens.Status {
            if isSilent { return .problem }
            return switch status {
            case InfrastructurePage.fenceNotInstalled?: reporting ? .done : .idle
            case let status? where status.hasPrefix(InfrastructurePage.takesNoMacOSJobPrefix): reporting ? .done : .idle
            case let status? where status.hasPrefix(InfrastructurePage.stoppedByPrefix): .idle
            case let status? where status.hasPrefix(InfrastructurePage.takesNoWorkPrefix): .idle
            case let status? where InfrastructurePage.isProblem(status): .problem
            case .some: .working
            case nil: reporting ? .done : .idle
            }
        }
    }

    /// A site under its host: "mayor-profile production", "1.9 GB of memory · 48 MB of data".
    public struct SiteLine: Equatable, Identifiable {
        public var id: String { name }
        public let name: String
        public let uses: String

        init(_ site: InfrastructureSite) {
            name = site.name
            uses = [
                site.memoryMB.map { "\(InfrastructureMovePlan.size($0 * 1_048_576)) of memory" },
                site.dataBytes.map { "\(InfrastructureMovePlan.size($0)) of data" },
            ].compactMap { $0 }.joined(separator: " · ")
        }
    }

    public static let desktopTitle = "Desktop"
    /// What the line under a silent machine's row starts with, its VMs that report after it.
    static let reportingVMsPrefix = "Its VMs still report: "
    public static let restartFailed = "Restart failed"
    public static let recreateFailed = "Recreate failed"
    public static let settingsFailed = "Settings failed"
    public static let stopFailed = "Stop failed"
    public static let startFailed = "Start failed"
    public static let makingVM = "Making VM"
    public static let makingFailed = "Making failed"
    public static let deletingVM = "Deleting VM"
    public static let deleteFailed = "Delete failed"
    /// A Mac's network fence for its job VMs, as its machine's row says it: being fetched, not fetched (why under it), or
    /// fetched and waiting for a person to install it: until then the Mac runs no macOS job.
    public static let fetchingFence = "Fetching fence"
    public static let fenceFailed = "Fence failed"
    public static let fenceNotInstalled = "Fence not installed"
    /// What the engine's status of a VM a person stopped starts with, their name after it.
    static let stoppedByPrefix = "Stopped by "
    /// What the engine's status of a Mac's VM that takes no work starts with (`HostVm.no_work_status/0`), what a person does
    /// about it after it: while it runs beside the Mac's other VM, the Mac can make no job VM for GitHub's macOS jobs.
    static let takesNoWorkPrefix = takesNoWork + ": "
    public static let takesNoWork = "Takes no work"
    /// What the engine's status of a Mac that can make no job VM starts with (`HostVm.no_macos_job_prefix/0`), why after
    /// it, in the words of the Mac's own agent: "This Mac already runs two macOS VMs.", for one.
    static let takesNoMacOSJobPrefix = takesNoMacOSJob + ": "
    public static let takesNoMacOSJob = "Takes no macOS job"
    /// The engine kept a silent host VM that holds more than sandboxes: a person acts.
    public static let silentAfterRestart = "Silent after restart"
    /// The engine's statuses of a VM that is not there yet, or no more: no heartbeat is missing.
    private static let silentStatuses: Set<String> = [makingVM, makingFailed, deletingVM, deleteFailed]
    /// The engine's statuses for a step that will not proceed: the row shows a problem, not a step under way.
    public static let problemStatuses: Set<String> = [
        restartFailed, recreateFailed, settingsFailed, stopFailed, startFailed, makingFailed, deleteFailed, silentAfterRestart, fenceFailed,
    ]
    /// What the engine's status of a new VM that failed its checks starts with, the check after it.
    static let checkFailedPrefix = checkFailed + ": "
    static let checkFailed = "Check failed"

    static func isProblem(_ status: String) -> Bool {
        problemStatuses.contains(status) || status.hasPrefix(checkFailedPrefix) || status.hasPrefix(replaceStoppedPrefix)
    }
    public static let restartHostTitle = "Restart"
    public static let stopHostTitle = "Stop"
    public static let startHostTitle = "Start"
    public static let moreTitle = "More"
    public static let recreateHostTitle = "Recreate…"
    public static let replaceHostTitle = "Replace…"
    /// The status of a host VM whose replace stopped, before why.
    static let replaceStoppedPrefix = "Replace stopped: "
    /// The status of a host VM being replaced, before its stage.
    static let replacingPrefix = "Replacing: "
    public static let replaceStopped = "Replace stopped"
    public static let vmSettingsTitle = "VM settings…"
    public static let workLimitsTitle = "Limits…"
    public static let jobVMTitle = "Job VM…"
    public static let renameTitle = "Rename…"
    public static let addVMTitle = "Add a VM…"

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
        let cause = hosts.allSatisfy { $0.lastReportedAt != nil && $0.silence == nil } ? "every one with a heartbeat" : ""
        return ProvidersPage.State(status: .done, word: word, cause: cause, waits: nil, short: word, live: true)
    }

    private func hostRow(_ host: InfrastructureHost, owned: Bool, provider: InfrastructureProvider) -> HostRow {
        var host = host
        host.status = host.status ?? Self.fenceStatus(of: host)
        let heartbeat = host.lastReportedAt.map { Self.ago($0, now: now) } ?? Self.noHeartbeat
        let hostVM = host.machineID != nil
        let vms = hosts.hosts.filter { $0.machineID == host.id }
        // A host VM's row keeps its width for what is done to it: its machine says when it enrolled.
        let first: String? = hostVM ? nil : owned
            ? host.enrolledAt.map { "enrolled \(Self.ago($0, now: now))" }
            : host.sizeID.flatMap { provider.prices[$0] }.map(Self.price)
        let makesFirstVM = host.isMachine && vms.isEmpty && !host.firstVMDeleted
        let state = makesFirstVM ? host.hostVMState.map { "VM \($0.lowercased())" } : nil
        // A VM that is stopped, not made yet or being deleted reports nothing, as it should.
        let silent = host.status.map { $0.hasPrefix(Self.stoppedByPrefix) || Self.silentStatuses.contains($0) } ?? false
        let macVMs = macVMs(of: host)
        // A VM being replaced is restarted, stopped and recreated by its replace alone.
        let replacing = host.status?.hasPrefix(Self.replacingPrefix) == true
        var row = HostRow(
            id: host.id, label: hosts.label(of: host), spec: Self.spec(of: host),
            repositories: host.repositories.isEmpty || !host.sites.isEmpty ? nil : host.repositories.joined(separator: ", "),
            trail: [first, state, Self.shortStatus(host), silent ? nil : heartbeat].compactMap { $0 }.joined(separator: " · "),
            reporting: host.lastReportedAt != nil && !silent, status: host.status, isSilent: host.silence != nil, failure: Self.failure(of: host), hostVM: hostVM,
            vmSettings: hostVM ? nil : vmsLine(of: host, vms: vms),
            vmSettingsEditable: (hostVM || makesFirstVM) && host.vmSettingsLimits != nil && !host.isStopped,
            workLimitsEditable: hostVM && host.workLimits != nil, renameable: owned, jobVMEditable: host.runsJobVMs && macVMs?.ciJobsVM == nil,
            fenceInstallable: Self.fenceInstallable(host), recreate: host.isStopped || replacing ? nil : host.recreate, stop: replacing ? nil : host.stop,
            replace: host.replace, replaceRefusal: host.replaceRefusal, newVM: host.newVM,
            sites: host.sites.map(SiteLine.init), desktop: host.desktop.flatMap(Self.desktopLine), delete: host.delete, deleteRefusal: host.deleteRefusal,
            macVMs: macVMs, usage: usageRow(of: nil, on: host), usageWarnings: usageWarningRows(of: nil, on: host), isStopped: host.isStopped
        )
        if host.status == Self.deletingVM || host.status == Self.deleteFailed { row.keepOnlyDelete(deleting: host.status == Self.deletingVM) }
        let lead = [first, state].compactMap { $0 }.joined(separator: " · ")
        if !lead.isEmpty, row.trail.count > lead.count { row.trailLead = lead + " · " }
        return row
    }

    /// The row's status of a Mac's network fence, when the engine says none of its own: fetching, failed, or fetched and not
    /// installed (on this Mac, Install the network fence… is in its More). An installed one is nothing to say.
    static func fenceStatus(of host: InfrastructureHost) -> String? {
        switch host.jobVMFence?.state {
        case .fetching?: fetchingFence
        case .failed?: fenceFailed
        case .readyToInstall?: fenceNotInstalled
        default: nil
        }
    }

    /// Install the network fence… is offered on this Mac's machine once its agent fetched the fence: the prompt installs it
    /// on the Mac the app runs on.
    static func fenceInstallable(_ host: InfrastructureHost) -> Bool {
        guard let fence = host.jobVMFence, fence.state == .readyToInstall, fence.source != nil, fence.sha256 != nil else { return false }
        return host.isThisMac
    }

    /// "6 cores · 11 GB · 100 GB", with how much a host VM takes at once after it, unless the row has a status to say.
    static func spec(of host: InfrastructureHost) -> String? {
        let size = (host.machineID == nil ? nil : host.vmSettings?.line) ?? host.machine.map(spec)
        guard host.machineID != nil, host.status == nil, let places = host.workLimits?.places, places > 0 else { return size }
        return [size, "\(places) at once"].compactMap { $0 }.joined(separator: " · ")
    }

    /// "SY-61 QA, then SY-62 end-to-end test, macos checks (app)"; what waits for a desktop something left there holds, alone.
    static func desktopLine(_ desktop: InfrastructureDesktop) -> String? {
        let next = desktop.waiting.joined(separator: ", ")
        guard let holder = desktop.holder else { return next.isEmpty ? nil : "Next \(next)" }
        return next.isEmpty ? holder : "\(holder), then \(next)"
    }

    /// The memory a machine gives each of its VMs, of what they may have together: "VMs 11 + 11 + 4 of 27 GB". What one
    /// may have beside the others, and the others', is all there is.
    static func memoryLine(_ vms: [InfrastructureHost]) -> String? {
        let given = vms.compactMap { $0.vmSettings?.memoryGB }
        guard !given.isEmpty else { return nil }
        let limited = vms.first { $0.vmSettings != nil && $0.vmSettingsLimits != nil }
        let total = limited.map { vm in vm.vmSettingsLimits!.memoryGB.upperBound + given.reduce(0, +) - vm.vmSettings!.memoryGB }
        let line = given.map(String.init).joined(separator: " + ") + (total.map { " of \($0)" } ?? "")
        return "\(vms.count == 1 ? "VM" : "VMs") \(line) GB"
    }

    /// What a machine's VMs take of its memory, or what its first one is made with. Not of a Mac whose tickets' and jobs' VMs
    /// are known: its host VMs are only a part of what runs on it.
    private func vmsLine(of host: InfrastructureHost, vms: [InfrastructureHost]) -> String? {
        if vms.isEmpty { return host.firstVMDeleted ? nil : host.vmSettings.map { "VM \($0.line)" } }
        return host.macosVMs == nil ? Self.memoryLine(vms) ?? host.vmSettings.map { "VM \($0.line)" } : nil
    }

    /// The engine's statuses of a step its machine's agent could not carry out.
    private static let failedSteps: Set<String> = [restartFailed, recreateFailed, stopFailed, startFailed, makingFailed, deleteFailed]

    /// The engine's status as the row reads it: of a check that failed, that it did; of a VM that takes no work, or a Mac
    /// that takes no macOS job, that.
    static func shortStatus(_ host: InfrastructureHost) -> String? {
        if host.status?.hasPrefix(replaceStoppedPrefix) == true { return replaceStopped }
        if host.status?.hasPrefix(takesNoWorkPrefix) == true { return takesNoWork }
        if host.status == deletingVM { return deletingWord }
        if host.status?.hasPrefix(takesNoMacOSJobPrefix) == true { return takesNoMacOSJob }
        return host.status?.hasPrefix(checkFailedPrefix) == true ? checkFailed : host.status
    }

    /// Why the host's status says failed: what its machine's agent answered, or the check that did not pass. Of a VM that
    /// takes no work, what a person does about it; of a Mac that takes no macOS job, why; of a silent machine, its VMs that report.
    static func failure(of host: InfrastructureHost) -> String? {
        if let reporting = host.silence?.reportingVMs, !reporting.isEmpty { return reportingVMsPrefix + reporting.joined(separator: ", ") }
        guard let status = host.status else { return nil }
        if status.hasPrefix(takesNoWorkPrefix) { return String(status.dropFirst(takesNoWorkPrefix.count)) }
        if status.hasPrefix(takesNoMacOSJobPrefix) { return String(status.dropFirst(takesNoMacOSJobPrefix.count)) }
        if status.hasPrefix(checkFailedPrefix) { return String(status.dropFirst(checkFailedPrefix.count)) }
        if status.hasPrefix(replaceStoppedPrefix) { return String(status.dropFirst(replaceStoppedPrefix.count)) }
        if status == settingsFailed { return host.vmSettingsFailed }
        if status == fenceFailed { return host.jobVMFence?.problem }
        return failedSteps.contains(status) ? host.stepFailed : nil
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
    public static let certificateLabel = "Certificate"
    /// The join address's value while Symphony has none a machine can reach, wherever Symphony runs.
    public static let noJoinAddress = "No address"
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
    /// The VM's name; nil for the first of a machine, not made yet.
    public let vmName: String?
    public let current: InfrastructureVMSettings?
    /// The change waiting for the VM's runs, nil when none waits (a failed one doesn't).
    public let waiting: InfrastructureVMSettings?
    public let limits: InfrastructureVMSettingsLimits
    public var chosen: InfrastructureVMSettings
    public var phase: Phase = .editing

    public static let cpuLabel = "Cores"
    public static let memoryLabel = "Memory"
    public static let diskLabel = "Disk"
    public static let saveTitle = "Save"
    public static let savingTitle = "Saving…"

    public init(
        hostID: String, machineName: String, vmName: String? = nil, current: InfrastructureVMSettings?, waiting: InfrastructureVMSettings? = nil,
        limits: InfrastructureVMSettingsLimits, chosen: InfrastructureVMSettings
    ) {
        self.hostID = hostID
        self.machineName = machineName
        self.vmName = vmName
        self.current = current
        self.waiting = waiting
        self.limits = limits
        self.chosen = chosen
    }

    /// "android · tony-pc", and "Host VM · tony-pc" for the first one before it is made.
    public var title: String { "\(vmName ?? "Host VM") · \(machineName)" }

    /// Why Save is off: nothing changed, a value out of what the machine allows, or the change on its way. Nothing
    /// changed is measured against what the engine will apply: the change waiting, else the VM's settings. So choosing
    /// the VM's own settings while a change waits withdraws it.
    public var waitReason: String? {
        if phase == .saving { return "Saving" }
        if !limits.allows(chosen) { return "Outside what this machine allows" }
        if chosen == (waiting ?? current) { return "Nothing changed" }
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

/// How much work a host VM takes at once, as Limits… edits it: the limits it works by, the ones chosen, and whether the
/// change is on its way or was refused. The engine says which limits don't agree.
public struct InfrastructureWorkLimitsDraft: Equatable {
    public enum Phase: Equatable {
        case editing
        case saving
        case refused(String)
    }

    public let hostID: String
    public let machineName: String
    public let vmName: String
    /// A macOS VM holds its runs to no memory of their own, so it has no memory limits to set.
    public let holdsMemoryPerPlace: Bool
    /// The memory the VM has, in GB; nil while it is not known.
    public let vmMemoryGB: Int?
    public let current: InfrastructureWorkLimits
    public var chosen: InfrastructureWorkLimits
    public var phase: Phase = .editing

    public static let saveTitle = "Save"
    public static let savingTitle = "Saving…"
    public init(
        hostID: String, machineName: String, vmName: String, holdsMemoryPerPlace: Bool, vmMemoryGB: Int? = nil, current: InfrastructureWorkLimits
    ) {
        self.hostID = hostID
        self.machineName = machineName
        self.vmName = vmName
        self.holdsMemoryPerPlace = holdsMemoryPerPlace
        self.vmMemoryGB = vmMemoryGB
        self.current = current
        chosen = current
    }

    /// "android · tony-pc".
    public var title: String { "\(vmName) · \(machineName)" }

    /// A Mac VM takes tickets only: the Mac runs GitHub's macOS jobs in a job VM of their own.
    public var ticketsOnly: Bool { !holdsMemoryPerPlace }

    /// Why Save is off: nothing changed, more memory than the VM has, or the change on its way.
    public var waitReason: String? {
        if phase == .saving { return "Saving" }
        if holdsMemoryPerPlace, chosen.missingMemory(ofVM: vmMemoryGB) != nil { return "Too much memory" }
        return chosen == current ? "Nothing changed" : nil
    }

    public var canSubmit: Bool { waitReason == nil }

    public var control: InfrastructureControl { .changeWorkLimits(hostID: hostID, changes: chosen.changes(from: current)) }

    /// The engine's refusal, shown under the limits.
    public var refusal: String? {
        if case let .refused(reason) = phase { return reason }
        return nil
    }
}

/// A VM being added to a machine: its name, its size within what the machine has left, and how much work it takes, all but
/// the name filled in by the engine.
public struct InfrastructureNewVMDraft: Equatable {
    public enum Phase: Equatable {
        case editing
        case saving
        case refused(String)
    }

    public let machineID: String
    public let machineName: String
    /// The names the machine's VMs have on it.
    public let takenNames: Set<String>
    /// A macOS VM holds its runs to no memory of their own, so it has no memory limits to set.
    public let holdsMemoryPerPlace: Bool
    public let limits: InfrastructureVMSettingsLimits
    public let suggestedWork: InfrastructureWorkLimits
    public var name = ""
    public var size: InfrastructureVMSettings
    public var work: InfrastructureWorkLimits
    public var phase: Phase = .editing

    public static let nameLabel = "Name"
    public static let addTitle = "Add"
    public static let addingTitle = "Adding…"
    static let longestName = 40

    /// Nil when the machine can take none now.
    public init?(machine: InfrastructureHost, takenNames: Set<String>) {
        guard case let .open(system, limits, suggested, workLimits)? = machine.newVM else { return nil }
        machineID = machine.id
        machineName = machine.name
        self.takenNames = takenNames
        holdsMemoryPerPlace = system != "macos"
        self.limits = limits
        size = suggested
        work = workLimits
        suggestedWork = workLimits
    }

    public var title: String { "New VM · \(machineName)" }

    /// What is wrong with the name typed, for its row; nil while there is none.
    public var nameError: String? {
        if name.isEmpty { return nil }
        if takenNames.contains(name) { return "Already used." }
        let allowed = name.allSatisfy { $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "-") }
        guard allowed, !name.hasPrefix("-"), !name.hasSuffix("-"), name.count <= Self.longestName else { return "Only a-z, 0-9 and -." }
        return nil
    }

    /// A Mac VM takes tickets only: the Mac runs GitHub's macOS jobs in a job VM of their own.
    public var ticketsOnly: Bool { !holdsMemoryPerPlace }

    /// Why Add is off.
    public var waitReason: String? {
        if phase == .saving { return "Adding" }
        if name.isEmpty { return "Enter a name" }
        if nameError != nil { return "Choose another name" }
        if !limits.allows(size) { return "Outside what this machine allows" }
        if holdsMemoryPerPlace, work.missingMemory(ofVM: size.memoryGB) != nil { return "Too much memory" }
        return nil
    }

    public var canSubmit: Bool { waitReason == nil }

    public var control: InfrastructureControl { .createVM(machineID: machineID, name: name, size: size, limits: work) }

    /// The engine's refusal, shown under the limit changed, or the name when none was.
    public var refusal: String? {
        if case let .refused(reason) = phase { return reason }
        return nil
    }

    public var refused: InfrastructureWorkLimits.Row? { InfrastructureWorkLimits.changedRow(work, from: suggestedWork, memory: holdsMemoryPerPlace) }
}

/// What a Mac's job VM is made with, as Job VM… edits it: how many GitHub jobs it runs at once, its cores and its memory,
/// within what the Mac has, and whether the change is on its way or was refused. Jobs at once holds at once; cores and
/// memory hold from the next job VM the Mac makes.
public struct InfrastructureJobVMDraft: Equatable {
    public enum Phase: Equatable {
        case editing
        case saving
        case refused(String)
    }

    public let hostID: String
    public let machineName: String
    /// What the job VM is made with now: what a person set, else the engine's defaults.
    public let current: InfrastructureJobVMSettings
    public var chosen: InfrastructureJobVMSettings
    /// What cores and memory (GB) may be, when the Mac said what it has: up to its cores, and up to its memory less what
    /// it keeps for itself (`macKeepsGB`), as the Mac refuses to make a larger job VM.
    public let cpuRange: ClosedRange<Int>
    public let memoryGBRange: ClosedRange<Int>
    public var phase: Phase = .editing

    public static let slotsLabel = "Jobs at once"
    public static let cpuLabel = "Cores"
    public static let memoryLabel = "Memory"
    public static let saveTitle = "Save"
    public static let savingTitle = "Saving…"
    /// What each may be when the Mac has not said what it has.
    static let mostCores = 64
    static let mostMemoryGB = 256
    /// The memory (GB) a Mac keeps for itself beside its job VM: its agent refuses a job VM with more than the rest.
    static let macKeepsGB = 4

    public init(machine: InfrastructureHost) {
        hostID = machine.id
        machineName = machine.name
        current = machine.jobVM ?? .defaults
        chosen = current
        (cpuRange, memoryGBRange) = Self.ranges(on: machine, leastMemoryGB: InfrastructureJobVMSettings.leastMemoryGB)
    }

    /// What the cores and memory (GB) of a VM may be on the Mac `machine`.
    static func ranges(on machine: InfrastructureHost, leastMemoryGB: Int) -> (cpu: ClosedRange<Int>, memoryGB: ClosedRange<Int>) {
        let cores = machine.machine.map(\.vcpu) ?? mostCores
        let memory = machine.machine.map { Int($0.ramGB) - macKeepsGB } ?? mostMemoryGB
        return (1...max(cores, 1), leastMemoryGB...max(memory, leastMemoryGB))
    }

    /// "CI jobs VM · tony-mac".
    public var title: String { "\(InfrastructurePage.ciJobsVMTitle) · \(machineName)" }

    /// Why Save is off: a value outside what the Mac has, nothing changed, or the change on its way.
    public var waitReason: String? {
        if phase == .saving { return "Saving" }
        let allowed = InfrastructureJobVMSettings.slotsRange.contains(chosen.slots) && cpuRange.contains(chosen.cpu)
            && memoryGBRange.contains(chosen.memoryGB)
        if !allowed { return "Outside what this machine allows" }
        return chosen == current ? "Nothing changed" : nil
    }

    public var canSubmit: Bool { waitReason == nil }

    public var control: InfrastructureControl { .changeJobVM(hostID: hostID, changes: chosen.changes(from: current)) }

    /// The engine's refusal, shown under the settings.
    public var refusal: String? {
        if case let .refused(reason) = phase { return reason }
        return nil
    }
}

/// Rename… on a machine or a VM: the name typed. The engine says what a name may be.
public struct InfrastructureRenameDraft: Equatable {
    public enum Phase: Equatable {
        case editing
        case saving
        case refused(String)
    }

    public let hostID: String
    /// The host as it is named now.
    public let current: HostLabel
    public var name: String
    public var phase: Phase = .editing

    public static let nameLabel = "Name"
    public static let saveTitle = "Rename"
    public static let savingTitle = "Renaming…"

    public init(hostID: String, current: HostLabel) {
        self.hostID = hostID
        self.current = current
        name = current.name
    }

    /// "Rename symphony-host", with its machine when another host has its name.
    public var title: String { "Rename \(current.phrase)" }

    /// Why Rename is off: no name, or it is on its way.
    public var waitReason: String? {
        if phase == .saving { return "Renaming" }
        return name.trimmingWhitespace().isEmpty ? "Enter a name" : nil
    }

    public var canSubmit: Bool { waitReason == nil }

    public func control(by person: String) -> InfrastructureControl {
        .renameHost(hostID: hostID, name: name.trimmingWhitespace(), by: person)
    }

    /// The engine's refusal, shown under the field.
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
    case workLimits(InfrastructureWorkLimitsDraft)
    case rename(InfrastructureRenameDraft)
    case jobVM(InfrastructureJobVMDraft)
    case ticketVM(InfrastructureTicketVMDraft)
    case newVM(InfrastructureNewVMDraft)
    case pullCredential(InfrastructurePullCredentialDraft)
}

// MARK: - The page's reads and writes

/// What the page holds while it shows: the last read of the providers and the hosts, the account picked, the sheet
/// over it, and the engine's refusal of the last Check again or Remove. Every write is followed by a read, and the page
/// shows what that read answered: nothing of an earlier read is kept when a read fails. While the page shows, Symphony's
/// notice of an infrastructure write on the live channel (`EventStream`, the infrastructure stream's `issue_id`) reads
/// it again at once, as does the channel connecting again: a step the engine finishes on its own (a restart, settings
/// applied, a machine gone silent) shows without leaving the page.
@MainActor
public final class InfrastructureSettings: ObservableObject {
    @Published public private(set) var page: InfrastructurePage?
    /// Why there is no page: nothing answered, a Symphony older than the reads, or another answer.
    @Published public private(set) var readError: InfrastructureReadError?
    @Published public var selection: String?
    @Published public var sheet: InfrastructureSheet?
    /// The tab shown: the machines and accounts, or what runs on the VMs.
    @Published public var tab: InfrastructurePage.Tab = .machines
    /// Which runs the Runs tab shows.
    @Published public var runFilter: InfrastructureRuns.Filter = .all
    /// The run whose page the Runs tab shows; nil shows every run.
    @Published public var openRun: String?
    /// Open Ticket on a run's page: the window shows the ticket's page.
    public var openTicket: (String) -> Void = { _ in }
    /// Opens a Watch window on a VM (its host id and how it is named), from the run when one was watched.
    public var openWatchWindow: (_ hostID: String, _ vm: HostLabel, _ run: InfrastructureRuns.Run?) -> Void = { _, _, _ in }
    /// Opens a Shell window on the VM a run is in: its host id and how it is named.
    public var openShellWindow: (_ hostID: String, _ vm: HostLabel, _ run: InfrastructureRuns.Run) -> Void = { _, _, _ in }
    /// Runs an AppleScript on this Mac (`InfrastructureAppleScript.run`): nil when it ran, else its error number and message.
    public var runAppleScript: (String) async -> (number: Int, message: String)? = { await InfrastructureAppleScript.run($0) }
    /// The account a Check again or Remove is on its way for.
    @Published public private(set) var acting: String?
    /// The host VM, or the row of a Mac's VM, an action is on its way for, until the read after it shows the engine's status.
    @Published public private(set) var actingHost: String?
    /// The engine's refusal of the last Check again or Remove, on the account it was for.
    @Published public private(set) var notice: InfrastructureNotice?
    /// Where the run image's pull credential stands; nil from a Symphony older than it, which draws no row for it.
    @Published public private(set) var pullCredential: PullCredentialState?
    /// The read of whether the pull credential is set, and whether ghcr refused it: `{"set": bool, "refused": bool}`,
    /// never the credential.
    public static let pullCredentialPath = "api/v1/infrastructure/image_pull_credential"

    /// The `issue_id` Symphony's live-channel notices carry for a write on the infrastructure stream.
    nonisolated public static let streamIssueID = "infrastructure"

    private let api: InfrastructureAPI
    private let clock: () -> Date
    private let copy: (String) -> Void
    /// Who a Stop and a Start are recorded as asked by.
    private let person: () -> String
    /// The page is on screen: only then does a notice read it again.
    public private(set) var shown = false
    /// A read a notice started is on its way; another notice meanwhile reads once more after it.
    private var refreshing = false
    private var refreshAgain = false
    /// Bumped by each read, so a read that answers after a later one changes nothing.
    private var readGeneration = 0
    /// The live channel's state, as it was last told.
    private var channel: EventStreamState = .stopped
    private var cancellables = Set<AnyCancellable>()

    public init(
        api: InfrastructureAPI, now: @escaping () -> Date = Date.init, person: @escaping () -> String = { NSUserName() },
        copy: @escaping (String) -> Void
    ) {
        self.person = person
        self.api = api
        clock = now
        self.copy = copy
    }

    /// What was picked, opened or refused is gone: the page as it first shows.
    public func forgetChoices() {
        selection = nil
        sheet = nil
        notice = nil
    }

    /// Reads both lists again and shows what they answer; a failed read shows why, and no earlier read. A read that
    /// answers after one started later changes nothing.
    public func read() async {
        readGeneration += 1
        let generation = readGeneration
        async let providers = api.read(InfrastructureProviders.path)
        async let hosts = api.read(InfrastructureHosts.path)
        async let pullCredential = api.read(Self.pullCredentialPath)
        async let runs = api.read(InfrastructureRuns.path)
        let (providersRead, hostsRead, pullCredentialRead, runsRead) = await (providers, hosts, pullCredential, runs)
        guard generation == readGeneration else { return }
        self.pullCredential = (try? pullCredentialRead.get()).flatMap(Self.credentialState)
        switch (providersRead, hostsRead) {
        case let (.success(providersData), .success(hostsData)):
            guard let providers = InfrastructureProviders.decode(providersData), let hosts = InfrastructureHosts.decode(hostsData) else {
                show(nil, error: .failed("Symphony's infrastructure couldn't be read"))
                return
            }
            // A Symphony older than run records answers none: the page has no Runs tab.
            let runs = (try? runsRead.get()).flatMap(InfrastructureRuns.decode)
            show(InfrastructurePage(providers: providers, hosts: hosts, now: clock(), runs: runs), error: nil)
        case let (.failure(error), _), let (_, .failure(error)):
            show(nil, error: error)
        }
    }

    private func show(_ page: InfrastructurePage?, error: InfrastructureReadError?) {
        self.page = page
        readError = error
    }

    // MARK: The live channel

    /// Watches the VM `run` runs on: a Mac's desktop live, a Linux VM's QA pictures.
    public func watch(_ run: InfrastructureRuns.Run) {
        guard let hosts = page?.hosts, let host = host(of: run) else { return }
        openWatchWindow(host.id, Self.vmLabel(of: run, on: host, among: hosts), run)
    }

    /// Opens a shell on the VM `run` runs on.
    public func shell(_ run: InfrastructureRuns.Run) {
        guard let hosts = page?.hosts, let host = host(of: run) else { return }
        openShellWindow(host.id, Self.vmLabel(of: run, on: host, among: hosts), run)
    }

    private func host(of run: InfrastructureRuns.Run) -> InfrastructureHost? { page?.hosts.hosts.first { $0.id == run.hostId } }

    /// How the VM is named, or, on a Mac that gives each ticket a VM of its own, the ticket's.
    static func vmLabel(of run: InfrastructureRuns.Run, on host: InfrastructureHost, among hosts: InfrastructureHosts) -> HostLabel {
        guard host.isMachine else { return hosts.label(of: host) }
        return HostLabel("\(run.name) on \(host.name)", system: run.system.flatMap(HostSystem.init) ?? host.system)
    }

    /// Shows `tab`; the Runs tab opens on every run.
    public func showTab(_ tab: InfrastructurePage.Tab) {
        self.tab = tab
        openRun = nil
    }

    /// The page came on screen: it reads, and notices read it again until it leaves.
    public func appeared() async {
        shown = true
        await read()
    }

    /// The page left the screen: notices read nothing until it shows again.
    public func disappeared() {
        shown = false
    }

    /// Listens to `stream`: its notices of infrastructure writes and its reconnects.
    public func listen(to stream: EventStream) {
        cancellables.removeAll()
        stream.notices
            .sink { [weak self] notice in self?.noticed(notice) }
            .store(in: &cancellables)
        stream.$state
            .removeDuplicates()
            .sink { [weak self] state in self?.channelChanged(state) }
            .store(in: &cancellables)
    }

    /// Symphony wrote on the infrastructure stream: the page reads again, when it shows.
    public func noticed(_ notice: EventStreamNotice) {
        // What a run reports is on its ticket: while the Runs tab shows, any ticket's notice reads it again.
        guard notice.issueId == Self.streamIssueID || tab == .runs else { return }
        refresh()
    }

    /// The channel connected again: the page reads what was written while it was down, when it shows.
    public func channelChanged(_ state: EventStreamState) {
        let wasConnected = channel == .connected
        channel = state
        if state == .connected, !wasConnected { refresh() }
    }

    /// Reads again while the page shows; notices that come during the read read once more after it.
    @discardableResult
    public func refresh() -> Task<Void, Never>? {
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
    /// user-data) and shows both. A Symphony that mints no pairing code shows the token alone; the engine's refusal of
    /// the pairing code shows in its place.
    public func addMachine() async {
        guard let owner = page?.ownedAccountID else { return }
        sheet = .enrol(.minting)
        async let tokenAnswer = api.send(.mintEnrolmentToken(ownerID: owner))
        async let codeAnswer = api.sendAnswering(.mintPairingCode(ownerID: owner))
        let (answer, code) = await (tokenAnswer, codeAnswer)
        guard case .enrol = sheet else { return }
        switch answer {
        case let .done(data):
            guard var enrolment = InfrastructureEnrolment.decode(data) else {
                sheet = .enrol(.refused("Symphony's answer couldn't be read"))
                return
            }
            switch code {
            case let (.done(codeData), _): enrolment.pairing = InfrastructurePairing.decode(codeData)
            // A Symphony older than pairing has no such route: the token alone shows.
            case (_, 404?): break
            case let (.refused(message), _), let (.failed(message), _): enrolment.pairingRefusal = message
            }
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

    /// VM settings… on a host VM, or on a machine before its first is made: the sheet with its settings (the ones waiting
    /// while a change is, the ones that failed with why when the last change failed), within what the machine allows.
    public func openVMSettings(_ hostID: String) {
        guard let host = page?.hosts.hosts.first(where: { $0.id == hostID }), let limits = host.vmSettingsLimits else { return }
        let machine = page?.hosts.hosts.first { $0.id == host.machineID }
        let chosen = host.vmSettingsWanted ?? host.vmSettings
            ?? InfrastructureVMSettings(cpuCores: limits.cpuCores.lowerBound, memoryGB: limits.memoryGB.lowerBound, diskGB: limits.diskGB.lowerBound)
        let waiting = host.vmSettingsFailed == nil ? host.vmSettingsWanted : nil
        var draft = InfrastructureVMSettingsDraft(
            hostID: hostID, machineName: machine?.name ?? host.name, vmName: machine == nil ? nil : host.name, current: host.vmSettings,
            waiting: waiting, limits: limits, chosen: chosen
        )
        if let failure = host.vmSettingsFailed { draft.phase = .refused(failure) }
        sheet = .vmSettings(draft)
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

    // MARK: What a host VM takes

    /// Limits… on a host VM: the sheet with the limits it works by.
    public func openWorkLimits(_ hostID: String) {
        guard let host = page?.hosts.hosts.first(where: { $0.id == hostID }), let limits = host.workLimits,
            let machine = page?.hosts.hosts.first(where: { $0.id == host.machineID })
        else { return }
        sheet = .workLimits(InfrastructureWorkLimitsDraft(
            hostID: hostID, machineName: machine.name, vmName: host.name, holdsMemoryPerPlace: host.system != .macos,
            vmMemoryGB: host.vmSettings?.memoryGB ?? host.machine.map { Int($0.ramGB) }, current: limits
        ))
    }

    /// Changes the limits draft in place; nothing while it saves.
    public func editWorkLimits(_ change: (inout InfrastructureWorkLimitsDraft) -> Void) {
        guard case var .workLimits(draft) = sheet, draft.phase != .saving else { return }
        change(&draft)
        if case .refused = draft.phase { draft.phase = .editing }
        sheet = .workLimits(draft)
    }

    /// Save: the limits hold at once and the sheet closes. A refusal shows its reason and the sheet stays.
    public func submitWorkLimits() async {
        guard case var .workLimits(draft) = sheet, draft.canSubmit else { return }
        draft.phase = .saving
        sheet = .workLimits(draft)
        switch await api.send(draft.control) {
        case .done:
            sheet = nil
        case let .refused(message), let .failed(message):
            if case var .workLimits(current) = sheet {
                current.phase = .refused(message)
                sheet = .workLimits(current)
            }
        }
        await read()
    }

    // MARK: A Mac's job VM

    /// Edit… on a Mac's CI jobs VM, or Job VM… in its machine's More: the sheet with what its job VM is made with.
    public func openJobVM(_ hostID: String) {
        guard let machine = page?.hosts.hosts.first(where: { $0.id == hostID }), machine.runsJobVMs || machine.macosVMs != nil else { return }
        sheet = .jobVM(InfrastructureJobVMDraft(machine: machine))
    }

    /// Changes the job VM's draft in place; nothing while it saves.
    public func editJobVM(_ change: (inout InfrastructureJobVMDraft) -> Void) {
        guard case var .jobVM(draft) = sheet, draft.phase != .saving else { return }
        change(&draft)
        if case .refused = draft.phase { draft.phase = .editing }
        sheet = .jobVM(draft)
    }

    /// Save: the engine keeps the settings (jobs at once holds at once, cores and memory from the next job VM the Mac
    /// makes), and the sheet closes. A refusal shows its reason and the sheet stays.
    public func submitJobVM() async {
        guard case var .jobVM(draft) = sheet, draft.canSubmit else { return }
        draft.phase = .saving
        sheet = .jobVM(draft)
        switch await api.send(draft.control) {
        case .done:
            sheet = nil
        case let .refused(message), let .failed(message):
            if case var .jobVM(current) = sheet {
                current.phase = .refused(message)
                sheet = .jobVM(current)
            }
        }
        await read()
    }

    // MARK: A Mac's ticket VMs

    /// Edit… on a Mac's Ticket VMs: the sheet with what they are made with and how many run at once.
    public func openTicketVM(_ hostID: String) {
        guard let machine = page?.hosts.hosts.first(where: { $0.id == hostID }), let draft = InfrastructureTicketVMDraft(machine: machine) else { return }
        sheet = .ticketVM(draft)
    }

    /// Changes the ticket VMs' draft in place; nothing while it saves.
    public func editTicketVM(_ change: (inout InfrastructureTicketVMDraft) -> Void) {
        guard case var .ticketVM(draft) = sheet, draft.phase != .saving else { return }
        change(&draft)
        if case .refused = draft.phase { draft.phase = .editing }
        sheet = .ticketVM(draft)
    }

    /// Save: each change is sent in order and the sheet closes. A refusal shows under its field and the sheet stays, with what
    /// was sent before it kept.
    public func submitTicketVM() async {
        guard case var .ticketVM(draft) = sheet, draft.canSubmit else { return }
        let controls = draft.controls
        draft.phase = .saving
        sheet = .ticketVM(draft)
        for control in controls {
            switch await api.send(control) {
            case .done:
                draft.keep(control)
            case let .refused(message), let .failed(message):
                draft.phase = .refused(message, draft.field(of: control))
                sheet = .ticketVM(draft)
                await read()
                return
            }
        }
        sheet = nil
        await read()
    }

    /// Install the network fence… on this Mac's machine: one administrator prompt copies the fence the agent fetched into
    /// root's folder, checks it and sets its bit (`InfrastructureFenceInstall`). The row shows the working mark until it
    /// ended; then the page reads again, and shows what the agent reports next. Why it failed shows on the machine's account;
    /// a person's Cancel is no failure.
    public func installFence(_ hostID: String) async {
        guard actingHost == nil, let machine = page?.hosts.hosts.first(where: { $0.id == hostID }),
            InfrastructurePage.fenceInstallable(machine), let fence = machine.jobVMFence, let source = fence.source, let sha256 = fence.sha256
        else { return }
        notice = nil
        let failure: String?
        do {
            let script = try InfrastructureFenceInstall.appleScript(source: source, sha256: sha256)
            actingHost = hostID
            let error = await runAppleScript(script)
            actingHost = nil
            failure = error.flatMap { $0.number == InfrastructureFenceInstall.cancelled ? nil : $0.message }
        } catch let refusal as InfrastructureFenceInstall.Refusal {
            failure = refusal.message
        } catch {
            failure = error.localizedDescription
        }
        if let failure { notice = InfrastructureNotice(accountID: machine.accountID, message: "Couldn't install the network fence: \(failure)") }
        await read()
    }

    // MARK: A host's name

    /// Rename… on a machine or a VM: the sheet with the name it has.
    public func openRename(_ hostID: String) {
        guard let hosts = page?.hosts, let host = hosts.hosts.first(where: { $0.id == hostID }) else { return }
        sheet = .rename(InfrastructureRenameDraft(hostID: hostID, current: hosts.label(of: host)))
    }

    /// Changes the name typed; nothing while it is on its way.
    public func editRename(_ change: (inout InfrastructureRenameDraft) -> Void) {
        guard case var .rename(draft) = sheet, draft.phase != .saving else { return }
        change(&draft)
        if case .refused = draft.phase { draft.phase = .editing }
        sheet = .rename(draft)
    }

    /// Rename: the host has the name everywhere at once and the sheet closes. A refusal shows its reason and the sheet stays.
    public func submitRename() async {
        guard case var .rename(draft) = sheet, draft.canSubmit else { return }
        draft.phase = .saving
        sheet = .rename(draft)
        switch await api.send(draft.control(by: person())) {
        case .done:
            sheet = nil
        case let .refused(message), let .failed(message):
            if case var .rename(current) = sheet {
                current.phase = .refused(message)
                sheet = .rename(current)
            }
        }
        await read()
    }

    // MARK: One more VM

    /// Add a VM… on a machine: the sheet with what the engine offers; nothing when the machine can take none.
    public func openNewVM(_ machineID: String) {
        guard let hosts = page?.hosts.hosts, let machine = hosts.first(where: { $0.id == machineID }),
            let draft = InfrastructureNewVMDraft(machine: machine, takenNames: Set(hosts.filter { $0.machineID == machineID }.map { $0.vmName ?? $0.name }))
        else { return }
        sheet = .newVM(draft)
    }

    /// Changes the new VM's draft in place; nothing while it is added.
    public func editNewVM(_ change: (inout InfrastructureNewVMDraft) -> Void) {
        guard case var .newVM(draft) = sheet, draft.phase != .saving else { return }
        change(&draft)
        if case .refused = draft.phase { draft.phase = .editing }
        sheet = .newVM(draft)
    }

    /// Add: the VM has its row at once, "Making VM" until it reports, and the sheet closes. A refusal shows its reason and
    /// the sheet stays.
    public func submitNewVM() async {
        guard case var .newVM(draft) = sheet, draft.canSubmit else { return }
        draft.phase = .saving
        sheet = .newVM(draft)
        switch await api.send(draft.control) {
        case .done:
            sheet = nil
        case let .refused(message), let .failed(message):
            if case var .newVM(current) = sheet {
                current.phase = .refused(message)
                sheet = .newVM(current)
            }
        }
        await read()
    }

    // MARK: A machine's host VM

    /// Restart on a host VM: the machine restarts it, and the host's ledger records the Director's move.
    public func restartHost(_ hostID: String) async {
        await act(.restartHost(hostID: hostID), onHost: hostID)
    }

    /// Recreate… on a host VM, once confirmed: the machine recreates it from its image. `confirmed` is the
    /// digest of what the confirmation showed.
    public func recreateHost(_ hostID: String, confirmed: String) async {
        await act(.recreateHost(hostID: hostID, confirmed: confirmed), onHost: hostID)
    }

    /// Stop on a host VM: the machine shuts it down, and it stays so. `confirmed` is the digest of what the confirmation
    /// showed goes offline, nil when there was none.
    /// Replace… on a host VM, once confirmed: Symphony saves its tickets' work and has it made again from the saved copy.
    public func replaceHost(_ hostID: String, confirmed: String) async {
        await act(.replaceHost(hostID: hostID, by: person(), confirmed: confirmed), onHost: hostID)
    }

    public func stopHost(_ hostID: String, confirmed: String?) async {
        await act(.stopHost(hostID: hostID, by: person(), confirmed: confirmed), onHost: hostID)
    }

    /// Start on a host VM a person stopped.
    public func startHost(_ hostID: String) async {
        await act(.startHost(hostID: hostID, by: person()), onHost: hostID)
    }

    /// Delete… on a host VM, once confirmed: its machine deletes it with its disk. `confirmed` is the digest of what the
    /// confirmation showed.
    public func deleteHost(_ hostID: String, confirmed: String) async {
        await act(.deleteHost(hostID: hostID, by: person(), confirmed: confirmed), onHost: hostID)
    }

    /// Delete… on a VM a Mac made for a ticket or for GitHub jobs, once confirmed.
    public func deleteMacVM(_ vm: InfrastructurePage.MacVMRow, confirmed: String) async {
        await act(.deleteMacVM(machineID: vm.machineID, name: vm.vmName, by: person(), confirmed: confirmed), onHost: vm.machineID, row: vm.id)
    }

    /// An action on a VM: its row (`row`, else the host's own) shows the working mark until the read after it.
    private func act(_ control: InfrastructureControl, onHost hostID: String, row: String? = nil) async {
        guard acting == nil else { return }
        actingHost = row ?? hostID
        await act(control, on: accountOf(hostID))
        actingHost = nil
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
        case let .jobVM(draft) where draft.phase == .saving: return
        case let .ticketVM(draft) where draft.phase == .saving: return
        case let .rename(draft) where draft.phase == .saving: return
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
