import Combine
import Foundation

// Settings › Symphony › Address: Symphony's own public address, where GitHub's and Linear's webhooks arrive and hosts
// enrol. Symphony keeps it (`SymphonyElixir.Infrastructure.Address`), never symphony.yml: the block reads it from
// `GET /api/v1/infrastructure/address` and switches it with `POST /api/v1/control/infrastructure/address`. A switch
// brings the new address up, checks it from outside, then moves the webhooks and hosts and takes the old one down; each
// step is an event on the infrastructure stream, whose notices read the block again.

/// One of Symphony's addresses, as the read answers it.
public struct SymphonyAddress: Equatable, Identifiable {
    /// A consumer moved to it, or not: GitHub's webhooks, Linear's, the hosts (`moving` while Symphony waits for
    /// each enrolled host to connect at the new name, the names it waits for in `waiting`), and the runs going that
    /// report to an old name (`moving` until each ends, their tickets in `waiting`).
    /// The hosts Symphony no longer waits for are in `skipped`, each with why: `gone`, silent for 7 days.
    public struct Consumer: Equatable {
        public struct Skipped: Equatable {
            public var name: String
            public var why: String

            public init(name: String, why: String) {
                self.name = name
                self.why = why
            }
        }

        public var result: String
        public var reason: String?
        public var waiting: [String]
        public var skipped: [Skipped]

        public init(result: String, reason: String? = nil, waiting: [String] = [], skipped: [Skipped] = []) {
            self.result = result
            self.reason = reason
            self.waiting = waiting
            self.skipped = skipped
        }
    }

    public enum State: String, Equatable {
        case bringingUp = "bringing_up"
        case active, retiring, failed, retired
    }

    public var id: String
    /// `tailscale` or `cloudflare`.
    public var via: String
    public var accountID: String?
    public var hostname: String
    public var url: String
    public var zone: String?
    public var subdomain: String?
    public var state: State
    /// Why it isn't up, in Symphony's words; nil while all is well.
    public var reason: String?
    /// What a switch is doing while it brings it up ("Creating the tunnel", "Waiting for DNS").
    public var step: String?
    /// What a failed switch made and couldn't delete yet ("the tunnel"); Symphony deletes it later.
    public var leftBehind: [String]
    /// Cloudflare's answer to the last try to delete `leftBehind`, and whether Symphony stopped trying (after 5 tries).
    public var cleanupError: String?
    public var cleanupStopped: Bool
    /// Each check from the last time Symphony checked it: `funnel`, `tunnel`, `dns`, `reachable`.
    public var checks: [String: Bool]
    public var consumers: [String: Consumer]

    public init(
        id: String, via: String, accountID: String? = nil, hostname: String, url: String? = nil, zone: String? = nil, subdomain: String? = nil,
        state: State, reason: String? = nil, step: String? = nil, leftBehind: [String] = [], cleanupError: String? = nil,
        cleanupStopped: Bool = false, checks: [String: Bool] = [:], consumers: [String: Consumer] = [:]
    ) {
        self.id = id
        self.via = via
        self.accountID = accountID
        self.hostname = hostname
        self.url = url ?? "https://\(hostname)"
        self.zone = zone
        self.subdomain = subdomain
        self.state = state
        self.reason = reason
        self.step = step
        self.leftBehind = leftBehind
        self.cleanupError = cleanupError
        self.cleanupStopped = cleanupStopped
        self.checks = checks
        self.consumers = consumers
    }

    public var isTailscale: Bool { via == SymphonyAddressChoice.tailscale }
}

/// A network or domain account the address can come through: a Tailscale network (this Mac's fixed name, or why it
/// has none) or a Cloudflare account (its zones).
public struct SymphonyAddressChoice: Equatable, Identifiable {
    public static let tailscale = "tailscale"
    public static let cloudflare = "cloudflare"

    public var id: String
    public var via: String
    public var accountID: String
    public var label: String
    public var hostname: String?
    public var reason: String?
    public var zones: [String]

    public init(via: String, accountID: String, label: String, hostname: String? = nil, reason: String? = nil, zones: [String] = []) {
        id = "\(via):\(accountID)"
        self.via = via
        self.accountID = accountID
        self.label = label
        self.hostname = hostname
        self.reason = reason
        self.zones = zones
    }

    public var isTailscale: Bool { via == Self.tailscale }
}

/// What `GET /api/v1/infrastructure/address` answers.
public struct SymphonyAddressRead: Equatable {
    public static let path = "api/v1/infrastructure/address"

    public var active: SymphonyAddress?
    /// The address a switch is bringing up, else the last one that failed since the active one changed.
    public var pending: SymphonyAddress?
    /// Earlier addresses still up: a consumer didn't move, or Symphony couldn't take one down.
    public var retiring: [SymphonyAddress]
    public var choices: [SymphonyAddressChoice]
    public var funnelPorts: [Int]

    public init(
        active: SymphonyAddress? = nil, pending: SymphonyAddress? = nil, retiring: [SymphonyAddress] = [], choices: [SymphonyAddressChoice] = [],
        funnelPorts: [Int] = [443, 8443, 10000]
    ) {
        self.active = active
        self.pending = pending
        self.retiring = retiring
        self.choices = choices
        self.funnelPorts = funnelPorts
    }

    public static func decode(_ data: Data) -> SymphonyAddressRead? {
        struct Host: Decodable {
            let name: String
        }

        struct Skipped: Decodable {
            let name: String
            let why: String
        }

        struct Consumer: Decodable {
            let result: String
            let reason: String?
            let waiting: [Host]?
            let skipped: [Skipped]?
        }

        struct Address: Decodable {
            let id: String
            let via: String
            let accountId: String?
            let hostname: String
            let url: String?
            let zone: String?
            let subdomain: String?
            let state: String
            let reason: String?
            let step: String?
            let leftBehind: [String]?
            let cleanupError: String?
            let cleanupStopped: Bool?
            let checks: [String: Bool]?
            let consumers: [String: Consumer]?

            var address: SymphonyAddress? {
                SymphonyAddress.State(rawValue: state).map { state in
                    SymphonyAddress(
                        id: id, via: via, accountID: accountId, hostname: hostname, url: url, zone: zone, subdomain: subdomain, state: state,
                        reason: reason, step: step, leftBehind: leftBehind ?? [], cleanupError: cleanupError,
                        cleanupStopped: cleanupStopped ?? false, checks: checks ?? [:],
                        consumers: (consumers ?? [:]).mapValues {
                            SymphonyAddress.Consumer(
                                result: $0.result, reason: $0.reason, waiting: ($0.waiting ?? []).map(\.name),
                                skipped: ($0.skipped ?? []).map { SymphonyAddress.Consumer.Skipped(name: $0.name, why: $0.why) }
                            )
                        }
                    )
                }
            }
        }

        struct Choice: Decodable {
            let via: String
            let accountId: String
            let label: String
            let hostname: String?
            let reason: String?
            let zones: [String]?
        }

        struct Payload: Decodable {
            let active: Address?
            let pending: Address?
            let retiring: [Address]?
            let choices: [Choice]?
            let funnelPorts: [Int]?
        }

        guard let payload = try? InboxPayload.decoder.decode(Payload.self, from: data) else { return nil }
        return SymphonyAddressRead(
            active: payload.active?.address, pending: payload.pending?.address, retiring: (payload.retiring ?? []).compactMap(\.address),
            choices: (payload.choices ?? []).map {
                SymphonyAddressChoice(via: $0.via, accountID: $0.accountId, label: $0.label, hostname: $0.hostname, reason: $0.reason, zones: $0.zones ?? [])
            },
            funnelPorts: payload.funnelPorts ?? []
        )
    }

    /// Where the webhooks arrive and hosts enrol: the active address, nil while there is none.
    public var publicURL: String? { active?.url }
}

/// What the block's fields hold: the account picked, and for Cloudflare the domain (Cloudflare's zone) and the
/// subdomain typed.
public struct SymphonyAddressDraft: Equatable {
    public var choiceID: String?
    public var zone: String?
    public var subdomain: String

    public init(choiceID: String? = nil, zone: String? = nil, subdomain: String = "") {
        self.choiceID = choiceID
        self.zone = zone
        self.subdomain = subdomain
    }

    /// The fields as `address` set them, or the first account's when there is none.
    public static func from(_ address: SymphonyAddress?, choices: [SymphonyAddressChoice]) -> SymphonyAddressDraft {
        if let address, let accountID = address.accountID, choices.contains(where: { $0.id == "\(address.via):\(accountID)" }) {
            return SymphonyAddressDraft(choiceID: "\(address.via):\(accountID)", zone: address.zone, subdomain: address.subdomain ?? "")
        }
        guard let first = choices.first else { return SymphonyAddressDraft() }
        return SymphonyAddressDraft(choiceID: first.id, zone: first.zones.first, subdomain: first.isTailscale ? "" : SymphonyAddressBlock.subdomainPlaceholder)
    }
}

/// The Address block as it draws: its rows, each one line, from the read, the fields and the switch on its way.
public struct SymphonyAddressBlock: Equatable {
    public static let title = "Address"
    public static let throughLabel = "Reach Symphony through"
    public static let addAccountTitle = "Add one in Infrastructure"
    public static let nameLabel = "Name"
    public static let domainLabel = "Domain"
    public static let subdomainLabel = "Subdomain"
    public static let limitsLabel = "Limits"
    public static let subdomainPlaceholder = "symphony"
    public static let webhooksLabel = "Webhooks arrive at"
    public static let hostsLabel = "Hosts enrol at"

    /// A subdomain Cloudflare takes, as Symphony checks it: one DNS label of letters, digits and inner hyphens, at
    /// most 63 long.
    static func isLabel(_ text: String) -> Bool {
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789-")
        return (1...63).contains(text.count) && text.allSatisfy(allowed.contains) && text.first != "-" && text.last != "-"
    }

    /// One address's state row, one line: its name, a dot and its state, or the cause of a failure in the problem
    /// colour ("No DNS record yet", "TLS refused", "Health answered 502").
    public struct StateRow: Equatable, Identifiable {
        public var id: String
        public var hostname: String
        public var status: DesignTokens.Status
        public var live: Bool
        /// "Funnel on · reachable from outside", "Bringing it up", "DNS points elsewhere".
        public var value: String

        /// The value says what failed.
        public var isProblem: Bool { status == .problem }
    }

    /// A consumer that didn't move to the active address, one line: what it is, and why.
    public struct ConsumerRow: Equatable, Identifiable {
        public var id: String
        public var label: String
        public var reason: String
    }

    public var read: SymphonyAddressRead
    public var draft: SymphonyAddressDraft
    /// A switch on its way to Symphony.
    public var sending: Bool
    /// Symphony's refusal of the last switch.
    public var refusal: String?

    public init(read: SymphonyAddressRead, draft: SymphonyAddressDraft, sending: Bool = false, refusal: String? = nil) {
        self.read = read
        self.draft = draft
        self.sending = sending
        self.refusal = refusal
    }

    public var choices: [SymphonyAddressChoice] { read.choices }
    public var choice: SymphonyAddressChoice? { read.choices.first { $0.id == draft.choiceID } }

    /// Funnel's limits on one line: its ports, and Tailscale running on this Mac.
    public var limits: String {
        "Ports \(read.funnelPorts.map(String.init).joined(separator: ", ")) · Tailscale running on this Mac"
    }

    /// The subdomain as Symphony keeps it.
    public var subdomain: String { draft.subdomain.trimmingWhitespace().lowercased() }

    /// The name the fields make: this Mac's tailnet name, or the subdomain under the zone; nil while it can't be made.
    public var hostname: String? {
        guard let choice else { return nil }
        if choice.isTailscale { return choice.hostname }
        guard let zone = draft.zone, choice.zones.contains(zone), !subdomain.isEmpty else { return nil }
        return "\(subdomain).\(zone)"
    }

    /// Why the name can't be made, under the Name row: Tailscale's own reason, or a subdomain Cloudflare won't take.
    public var nameError: String? {
        guard let choice else { return nil }
        if choice.isTailscale { return choice.hostname == nil ? choice.reason : nil }
        if subdomain.isEmpty { return nil }
        return !Self.isLabel(subdomain) ? "Use letters, digits and hyphens, without a dot." : nil
    }

    /// The switch Symphony would run, nil while the fields make no name.
    public var control: InfrastructureControl? {
        guard let choice, hostname != nil, nameError == nil else { return nil }
        return choice.isTailscale
            ? .switchAddress(via: choice.via, accountID: choice.accountID, zone: nil, subdomain: nil)
            : .switchAddress(via: choice.via, accountID: choice.accountID, zone: draft.zone, subdomain: subdomain)
    }

    /// A switch is under way: Symphony's or this block's.
    public var switching: Bool { sending || read.pending?.state == .bringingUp }

    /// The button beside the name: Turn on with no address, Switch to another, Check again on the active address when
    /// it isn't up; nil on the active address that is.
    public var actionTitle: String? {
        guard let hostname else { return read.active == nil ? "Turn on" : "Switch" }
        guard let active = read.active else { return "Turn on" }
        if active.hostname != hostname { return "Switch" }
        return active.reason == nil ? nil : "Check again"
    }

    /// Why the button is off: a switch under way, or a name the fields don't make yet.
    public var actionWaitReason: String? {
        if switching { return "Symphony is switching its address" }
        if control == nil { return choice?.isTailscale == false ? "Choose a domain and type a subdomain" : "Choose how to reach Symphony" }
        return nil
    }

    /// The addresses' state rows: the active one, the one a switch brings up or that failed, then those still being
    /// taken down, each naming the hosts or counting the runs that keep it up.
    public var stateRows: [StateRow] {
        let consumers = read.active?.consumers ?? [:]
        return [read.active, read.pending].compactMap { $0 }.map { Self.stateRow($0) } + read.retiring.map { Self.stateRow($0, consumers: consumers) }
    }

    /// The consumers that didn't move to the active address. The hosts are named on the address they keep up, when
    /// there is one. The hosts Symphony didn't wait for are named on one more row: they reconnect through their own
    /// network's address, or enrol again.
    public var consumerRows: [ConsumerRow] {
        guard let active = read.active else { return [] }
        let rows: [ConsumerRow] = [("github", "GitHub webhooks"), ("linear", "Linear webhooks"), ("hosts", "Hosts")].compactMap { key, label in
            guard let consumer = active.consumers[key], consumer.result == "failed" else { return nil }
            // Runs never fail to move: they end.
            if key == "hosts", !read.retiring.isEmpty { return nil }
            return ConsumerRow(id: key, label: label, reason: consumer.reason ?? "Not moved")
        }
        guard let skipped = active.consumers["hosts"]?.skipped, !skipped.isEmpty else { return rows }
        let names = skipped.map { "\($0.name) (\(Self.skippedWords($0.why)))" }.joined(separator: ", ")
        return rows + [ConsumerRow(id: "skipped", label: "Hosts not moved", reason: names)]
    }

    /// "gone" reads "silent 7 days"; anything else as it is.
    static func skippedWords(_ why: String) -> String {
        why == "gone" ? "silent 7 days" : why
    }

    static func stateRow(_ address: SymphonyAddress, consumers: [String: SymphonyAddress.Consumer] = [:]) -> StateRow {
        let row = { (status: DesignTokens.Status, live: Bool, value: String) in
            StateRow(id: address.id, hostname: address.hostname, status: status, live: live, value: value)
        }
        switch address.state {
        case .bringingUp: return row(.working, true, address.step ?? bringingUpLine(address))
        case .failed: return row(.problem, false, failedLine(address))
        case .retiring:
            if let reason = address.reason { return row(.problem, false, reason) }
            return keptUpRow(hosts: consumers["hosts"], runs: consumers["runs"], row: row)
        case .retired: return row(.idle, false, "Taken down")
        case .active: return address.reason.map { row(.problem, false, $0) } ?? row(.done, false, upLine(address))
        }
    }

    /// A retiring address kept up: for the hosts that didn't make it to the new one, those still on their way, or
    /// the runs that started on it and haven't ended.
    static func keptUpRow(
        hosts: SymphonyAddress.Consumer?, runs: SymphonyAddress.Consumer?, row: (DesignTokens.Status, Bool, String) -> StateRow
    ) -> StateRow {
        if let hosts, !hosts.waiting.isEmpty {
            let names = hosts.waiting.joined(separator: ", ")
            return hosts.result == "moving" ? row(.working, true, "Up until \(names) moves") : row(.problem, false, "Kept up: \(hosts.reason ?? names)")
        }
        if let runs, runs.result == "moving", !runs.waiting.isEmpty {
            return row(.working, true, "Kept up: \(runs.waiting.count) \(runs.waiting.count == 1 ? "run" : "runs") still on it")
        }
        return row(.idle, false, "Still up")
    }

    /// The checks an address passes when it is up, in order, and their words.
    static func checkWords(_ address: SymphonyAddress) -> [(key: String, words: String)] {
        address.isTailscale
            ? [("funnel", "Funnel on"), ("reachable", "reachable from outside")]
            : [("tunnel", "Tunnel connected"), ("dns", "DNS record set"), ("reachable", "reachable from outside")]
    }

    /// "Funnel on · reachable from outside"; "Tunnel connected · DNS record set · reachable from outside".
    static func upLine(_ address: SymphonyAddress) -> String {
        checkWords(address).map(\.words).joined(separator: " · ")
    }

    /// The cause of a failure, then what the switch left behind, which Symphony deletes: "Tunnel not connected · Left
    /// the tunnel; Symphony deletes it". While Symphony cleans up, its step.
    static func failedLine(_ address: SymphonyAddress) -> String {
        let cause = address.reason ?? "Failed"
        if let step = address.step { return "\(cause) · \(step)" }
        guard !address.leftBehind.isEmpty else { return cause }
        let left = address.leftBehind.joined(separator: ", ")
        let them = address.leftBehind.count == 1 ? "it" : "them"
        // Cloudflare's answer is a sentence; inside the line it goes without its full stop.
        let answer = address.cleanupError.map { $0.hasSuffix(".") ? String($0.dropLast()) : $0 }
        if address.cleanupStopped {
            return "\(cause) · Couldn't delete \(left): \(answer ?? "Cloudflare refused"); delete \(them) in Cloudflare"
        }
        let because = answer.map { " (\($0))" } ?? ""
        return "\(cause) · Left \(left)\(because); Symphony deletes \(them)"
    }

    /// The checks passed so far while it comes up, then what it waits for.
    static func bringingUpLine(_ address: SymphonyAddress) -> String {
        let passed = checkWords(address).filter { address.checks[$0.key] == true }.map(\.words)
        guard !passed.isEmpty else { return "Bringing it up" }
        return (passed + ["checking from outside"]).joined(separator: " · ").capitalizedFirst
    }
}

extension String {
    /// The string with its first letter in capitals.
    fileprivate var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}

/// Settings › Symphony › Address: the read, the fields, a switch on its way and Symphony's refusal of it. It reads when
/// a section that shows the address comes on screen, and again on each notice of an infrastructure write while one
/// shows, so each step of a switch shows as Symphony takes it. The GitHub and Linear blocks and the Infrastructure page
/// read `publicURL` from it.
@MainActor
public final class SymphonyAddressModel: ObservableObject {
    /// Nil until read, and from a Symphony older than the address, which draws no block.
    @Published public private(set) var read: SymphonyAddressRead?
    @Published public private(set) var draft = SymphonyAddressDraft()
    @Published public private(set) var sending = false
    @Published public private(set) var refusal: String?

    private let api: InfrastructureAPI
    /// The fields were changed by hand: a read no longer sets them from the address.
    private var edited = false
    /// How many sections that show the address are on screen.
    private var shown = 0
    private var channel: EventStreamState = .stopped
    private var cancellables = Set<AnyCancellable>()

    public init(api: InfrastructureAPI) {
        self.api = api
    }

    /// The block as it draws, nil before the first read.
    public var block: SymphonyAddressBlock? {
        read.map { SymphonyAddressBlock(read: $0, draft: draft, sending: sending, refusal: refusal) }
    }

    /// Where the webhooks arrive and hosts enrol, nil while there is no active address.
    public var publicURL: String? { read?.publicURL }

    /// Reads the address again. A failed read draws no block; the fields follow the address until they are edited.
    public func read() async {
        guard let answered = (try? await api.read(SymphonyAddressRead.path).get()).flatMap(SymphonyAddressRead.decode) else {
            read = nil
            return
        }
        read = answered
        if !edited || !answered.choices.contains(where: { $0.id == draft.choiceID }) {
            draft = SymphonyAddressDraft.from(answered.pending?.state == .bringingUp ? answered.pending : answered.active, choices: answered.choices)
            edited = false
        }
    }

    // MARK: The live channel

    /// A section that shows the address came on screen: it reads, and notices read it again while one shows.
    public func appeared() async {
        shown += 1
        await read()
    }

    public func disappeared() {
        shown = max(0, shown - 1)
    }

    public var isShown: Bool { shown > 0 }

    /// Listens to `stream`: its notices of infrastructure writes and its reconnects.
    public func listen(to stream: EventStream) {
        cancellables.removeAll()
        stream.notices.sink { [weak self] notice in self?.noticed(notice) }.store(in: &cancellables)
        stream.$state.removeDuplicates().sink { [weak self] state in self?.channelChanged(state) }.store(in: &cancellables)
    }

    /// Symphony wrote on the infrastructure stream (a step of a switch among them): the block reads again.
    @discardableResult
    public func noticed(_ notice: EventStreamNotice) -> Task<Void, Never>? {
        guard notice.issueId == InfrastructureSettings.streamIssueID, isShown else { return nil }
        return Task { await read() }
    }

    /// The channel connected again: what was written while it was down shows.
    @discardableResult
    public func channelChanged(_ state: EventStreamState) -> Task<Void, Never>? {
        let wasConnected = channel == .connected
        channel = state
        guard state == .connected, !wasConnected, isShown else { return nil }
        return Task { await read() }
    }

    // MARK: The fields

    /// Picks the account the address comes through; a Cloudflare account offers its first zone.
    public func choose(_ choiceID: String) {
        guard let choice = read?.choices.first(where: { $0.id == choiceID }), choiceID != draft.choiceID else { return }
        edited = true
        draft.choiceID = choiceID
        draft.zone = choice.zones.first
        if !choice.isTailscale, draft.subdomain.isEmpty { draft.subdomain = SymphonyAddressBlock.subdomainPlaceholder }
        refusal = nil
    }

    public func chooseZone(_ zone: String) {
        edited = true
        draft.zone = zone
        refusal = nil
    }

    /// The fields follow the address again: what was typed and not sent is gone.
    public func forgetEdits() {
        edited = false
        draft = SymphonyAddressDraft()
        refusal = nil
    }

    public func editSubdomain(_ subdomain: String) {
        edited = true
        draft.subdomain = subdomain
        refusal = nil
    }

    /// Turn on, Switch or Check again: Symphony starts the switch and answers at once with the address coming up;
    /// its steps then show as their notices arrive. A refusal shows under the block and nothing changes.
    public func switchAddress() async {
        guard !sending, let block, block.actionWaitReason == nil, let control = block.control else { return }
        sending = true
        refusal = nil
        switch await api.send(control) {
        case let .done(data):
            if let answered = SymphonyAddressRead.decode(data) { read = answered }
            edited = false
        case let .refused(message), let .failed(message):
            refusal = message
        }
        sending = false
    }
}
