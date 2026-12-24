import Foundation

// A Mac's VMs under its machine on Owned: what it makes a ticket's VM and a repository's job VM with, the ones there now, and
// the image it makes them from. The Mac makes each when a ticket or a GitHub job needs it, so none is a host.

/// The cores and memory a Mac makes a kind of VM with.
public protocol InfrastructureVMTemplate {
    var cpu: Int { get set }
    var memoryMb: Int { get set }
}

extension InfrastructureVMTemplate {
    static var megabytesPerGigabyte: Int { 1_024 }

    /// The memory in the gigabytes its field shows.
    public var memoryGB: Int { Int((Double(memoryMb) / Double(Self.megabytesPerGigabyte)).rounded()) }

    /// The memory set to `gigabytes`. One set to a part of a gigabyte elsewhere stays as it is while its field says the same.
    public func setting(memoryGB gigabytes: Int) -> Self {
        var settings = self
        if gigabytes != memoryGB { settings.memoryMb = gigabytes * Self.megabytesPerGigabyte }
        return settings
    }
}

/// What a Mac's ticket VMs are made with (the engine's `ticket_vm`): from the next one made on.
public struct InfrastructureTicketVMSettings: Equatable, Decodable, Sendable, InfrastructureVMTemplate {
    public var cpu: Int
    public var memoryMb: Int
    /// A ticket VM needs 4 GB of memory at least, and macOS runs two macOS VMs at once.
    public static let leastMemoryGB = 4
    public static let mostAtOnce = 2

    public init(cpu: Int, memoryMb: Int) {
        self.cpu = cpu
        self.memoryMb = memoryMb
    }
}

/// A VM a Mac made for a ticket or for a repository's GitHub jobs (an entry of the engine's `macos_vms`).
public struct InfrastructureMacVM: Equatable {
    public enum Kind: String { case ticket, job }
    public enum State: String { case making, starting, on, off, deleting }

    public struct Ticket: Equatable, Decodable {
        public let issueId: String
        public let identifier: String?
        public let title: String?

        public init(issueId: String, identifier: String?, title: String?) {
            self.issueId = issueId
            self.identifier = identifier
            self.title = title
        }
    }

    /// Its name on the Mac.
    public var name: String
    public var kind: Kind
    /// Its ticket's sandbox, or its repository.
    public var key: String
    public var state: State
    /// When it entered its state.
    public var since: Date?
    public var cpu: Int?
    public var memoryMb: Int?
    /// Why its last start or its deletion failed, in the Mac's words.
    public var failed: String?
    public var repository: String?
    /// Nil for a job VM, and for a ticket Symphony has no record of.
    public var ticket: Ticket?
    /// A person asked to delete it; the Mac may not have heard yet.
    public var deletionAsked: Bool
    /// What Delete… asks; nil when it can't be deleted now.
    public var delete: InfrastructureErasure?
    public var deleteRefusal: String?

    var toBeDeleted: Bool { state == .deleting || deletionAsked }
    var isOn: Bool { state == .on && !toBeDeleted }

    public init(
        name: String, kind: Kind, key: String, state: State, since: Date? = nil, cpu: Int? = nil, memoryMb: Int? = nil, failed: String? = nil,
        repository: String? = nil, ticket: Ticket? = nil, deletionAsked: Bool = false, delete: InfrastructureErasure? = nil, deleteRefusal: String? = nil
    ) {
        self.name = name
        self.kind = kind
        self.key = key
        self.state = state
        self.since = since
        self.cpu = cpu
        self.memoryMb = memoryMb
        self.failed = failed
        self.repository = repository
        self.ticket = ticket
        self.deletionAsked = deletionAsked
        self.delete = delete
        self.deleteRefusal = deleteRefusal
    }

    struct Payload: Decodable {
        struct Asked: Decodable {}

        let name: String
        let kind: String
        let key: String
        let state: String
        let since: String?
        let cpu: Int?
        let memoryMb: Int?
        let failed: String?
        let repository: String?
        let ticket: Ticket?
        let deleting: Asked?
        let delete: InfrastructureHosts.Payload.Delete?

        /// Nil for one of a kind or in a state this app does not know, from a newer Symphony.
        var vm: InfrastructureMacVM? {
            guard let kind = Kind(rawValue: kind), let state = State(rawValue: state) else { return nil }
            return InfrastructureMacVM(
                name: name, kind: kind, key: key, state: state, since: since.flatMap(SymphonyState.parseDate), cpu: cpu, memoryMb: memoryMb, failed: failed,
                repository: repository, ticket: ticket, deletionAsked: deleting != nil, delete: delete?.confirmation, deleteRefusal: delete?.refused
            )
        }
    }
}

/// The macOS a Mac makes its VMs from (the engine's `macos_image`): its versions, its disk, and the Mac's copy of it.
public struct InfrastructureMacImage: Equatable, Decodable {
    public struct Copy: Equatable, Decodable {
        /// `ready`, `making`, `failed`, or `missing` while none was made yet.
        public let state: String
        public let failed: String?

        public init(state: String, failed: String? = nil) {
            self.state = state
            self.failed = failed
        }
    }

    public var macosVersion: String?
    public var xcodeVersion: String?
    public var diskGb: Double?
    public var copy: Copy

    public init(macosVersion: String?, xcodeVersion: String?, diskGb: Double?, copy: Copy) {
        self.macosVersion = macosVersion
        self.xcodeVersion = xcodeVersion
        self.diskGb = diskGb
        self.copy = copy
    }
}

// MARK: - The rows

extension InfrastructurePage {
    /// The rows under a Mac's machine, before its host VMs.
    public struct MacVMs: Equatable {
        public let ticketVMs: VMTemplateRow
        public let ciJobsVM: VMTemplateRow?
        public let baseImage: BaseImageRow?
    }

    /// What a Mac makes a kind of VM with, and the ones there now: "Ticket VMs", "6 cores · 8 GB · 2 at once", "1 on".
    public struct VMTemplateRow: Equatable {
        public let title: String
        public let spec: String
        /// How many are on; nil when none is.
        public let trail: String?
        public let vms: [MacVMRow]
    }

    /// "Base image", "macOS 26.2 · Xcode 26.6 · 73 GB", and what the Mac's copy of it is at while it isn't ready.
    public struct BaseImageRow: Equatable {
        public let spec: String
        public let progress: String?
        public let failure: String?
    }

    /// A VM a Mac made, on one line: whose it is, its size when it isn't its template's, and its state.
    public struct MacVMRow: Equatable, Identifiable {
        public let id: String
        public let machineID: String
        public let vmName: String
        /// Its ticket, or its repository.
        public let name: String
        public let title: String?
        public let size: String?
        /// Its state's word; "on for" and the time since `onSince` in its place while it is on.
        public let state: String
        public let onSince: Date?
        public let dot: DesignTokens.Status
        /// It is being deleted: dimmed, with nothing to do to it.
        public let deleting: Bool
        public let failure: String?
        /// The run in it whose screen can be watched.
        public let watch: InfrastructureRuns.Run?
        public let delete: InfrastructureErasure?
        public let deleteRefusal: String?
        /// What it used over the last day; nil when nothing was read of it.
        public let usage: UsageRow?
        public let usageWarnings: [UsageWarningRow]

        /// "on for 24 min", "Making", "Off".
        public func trail(now: Date) -> String {
            onSince.map { "on for \(Overview.duration(Int(now.timeIntervalSince($0))))" } ?? state
        }
    }

    public static let ticketVMsTitle = "Ticket VMs"
    public static let ciJobsVMTitle = "CI jobs VM"
    public static let baseImageTitle = "Base image"
    public static let editTitle = "Edit…"
    public static let deleteTitle = "Delete…"
    public static let deleteAction = "Delete"
    public static let makingCopy = "Making a copy"
    public static let deletingWord = "Deleting"

    /// The rows under `host`; nil for a machine that is no Mac, and for one whose agent, or whose Symphony, is older than them.
    func macVMs(of host: InfrastructureHost) -> MacVMs? {
        guard let vms = host.macosVMs, let ticketVM = host.ticketVM else { return nil }
        let rows = { (kind: InfrastructureMacVM.Kind, template: any InfrastructureVMTemplate) in
            vms.filter { $0.kind == kind }.map { self.macVMRow($0, on: host, template: template) }
        }
        let on = vms.filter { $0.kind == .ticket && $0.isOn }.count
        return MacVMs(
            ticketVMs: VMTemplateRow(
                title: Self.ticketVMsTitle, spec: Self.join([Self.size(ticketVM), host.workLimits.map { "\($0.tickets) at once" }]),
                trail: on == 0 ? nil : "\(on) on", vms: rows(.ticket, ticketVM)
            ),
            ciJobsVM: host.jobVM.map { jobVM in
                VMTemplateRow(
                    title: Self.ciJobsVMTitle, spec: "\(Self.size(jobVM)) · \(jobVM.slots) \(jobVM.slots == 1 ? "job" : "jobs") at once", trail: nil,
                    vms: rows(.job, jobVM)
                )
            },
            baseImage: host.macosImage.map(Self.baseImageRow)
        )
    }

    private static func baseImageRow(_ image: InfrastructureMacImage) -> BaseImageRow {
        let spec = join([image.macosVersion.map { "macOS \($0)" }, image.xcodeVersion.map { "Xcode \($0)" }, image.diskGb.map { "\(number($0)) GB" }])
        return BaseImageRow(
            spec: spec, progress: image.copy.state == "making" ? makingCopy : nil,
            failure: image.copy.state == "failed" ? image.copy.failed ?? makingCopyFailed : nil
        )
    }

    static let makingCopyFailed = "Making a copy failed"

    private func macVMRow(_ vm: InfrastructureMacVM, on host: InfrastructureHost, template: any InfrastructureVMTemplate) -> MacVMRow {
        let toBeDeleted = vm.toBeDeleted
        // A deletion that failed is tried again by the Mac, and can be asked again.
        let deleting = toBeDeleted && vm.failed == nil
        let size: String? = vm.cpu.flatMap { cpu in
            vm.memoryMb.flatMap { cpu == template.cpu && $0 == template.memoryMb ? nil : Self.size(cpu: cpu, memoryMb: $0) }
        }
        return MacVMRow(
            id: "\(host.id)/\(vm.name)", machineID: host.id, vmName: vm.name,
            name: (vm.kind == .ticket ? vm.ticket?.identifier : vm.repository) ?? vm.key, title: vm.ticket?.title, size: size,
            state: deleting ? Self.deletingWord : toBeDeleted ? Self.deleteFailed : Self.word(vm.state), onSince: vm.isOn ? vm.since : nil,
            dot: deleting ? .working : vm.failed != nil ? .problem : Self.dot(vm.state), deleting: deleting, failure: vm.failed,
            watch: vm.isOn ? watchableRun(in: vm, on: host) : nil, delete: deleting ? nil : vm.delete, deleteRefusal: deleting ? nil : vm.deleteRefusal,
            usage: usageRow(of: vm.name, on: host), usageWarnings: usageWarningRows(of: vm.name, on: host)
        )
    }

    /// The run in a ticket's VM whose screen the app can show.
    private func watchableRun(in vm: InfrastructureMacVM, on host: InfrastructureHost) -> InfrastructureRuns.Run? {
        guard let ticket = vm.ticket else { return nil }
        return runs?.running.first { $0.hostId == host.id && $0.issueId == ticket.issueId && $0.isWatchable }
    }

    private static func word(_ state: InfrastructureMacVM.State) -> String {
        switch state {
        case .making: "Making"
        case .starting: "Starting"
        case .on: "On"
        case .off: "Off"
        case .deleting: deletingWord
        }
    }

    private static func dot(_ state: InfrastructureMacVM.State) -> DesignTokens.Status {
        switch state {
        case .making, .starting, .deleting: .working
        case .on: .done
        case .off: .idle
        }
    }

    private static func size(_ template: any InfrastructureVMTemplate) -> String { size(cpu: template.cpu, memoryMb: template.memoryMb) }

    /// "6 cores · 8 GB".
    static func size(cpu: Int, memoryMb: Int) -> String {
        "\(cpu) \(cpu == 1 ? "core" : "cores") · \(number(Double(memoryMb) / 1_024)) GB"
    }

    private static func join(_ parts: [String?]) -> String { parts.compactMap { $0 }.joined(separator: " · ") }
}

// MARK: - Edit… on Ticket VMs

/// What a Mac's ticket VMs are made with and how many run at once, as Edit… changes them. The engine keeps the two apart: a save
/// sends what changed of each, in the order in which neither is refused for what the other still is.
public struct InfrastructureTicketVMDraft: Equatable {
    public enum Field: Equatable { case cores, memory, atOnce }

    public enum Phase: Equatable {
        case editing
        case saving
        /// The engine refused it: why, and the field it is about.
        case refused(String, Field)
    }

    public let hostID: String
    public let machineName: String
    public private(set) var current: InfrastructureTicketVMSettings
    public var chosen: InfrastructureTicketVMSettings
    /// How many run at once; nil from a Mac that has not said how many runs it takes.
    public private(set) var currentAtOnce: Int?
    public var atOnce: Int?
    public let cpuRange: ClosedRange<Int>
    public let memoryGBRange: ClosedRange<Int>
    public let atOnceRange: ClosedRange<Int>
    public var phase: Phase = .editing

    public static let cpuLabel = "Cores"
    public static let memoryLabel = "Memory"
    public static let atOnceLabel = "At once"
    public static let saveTitle = "Save"
    public static let savingTitle = "Saving…"

    /// Nil for a machine that makes no ticket VMs.
    public init?(machine: InfrastructureHost) {
        guard let settings = machine.ticketVM else { return nil }
        hostID = machine.id
        machineName = machine.name
        current = settings
        chosen = settings
        currentAtOnce = machine.workLimits?.tickets
        atOnce = currentAtOnce
        (cpuRange, memoryGBRange) = InfrastructureJobVMDraft.ranges(on: machine, leastMemoryGB: InfrastructureTicketVMSettings.leastMemoryGB)
        atOnceRange = 0...max(InfrastructureTicketVMSettings.mostAtOnce, currentAtOnce ?? 0)
    }

    /// "Ticket VMs · studio-mac".
    public var title: String { "\(InfrastructurePage.ticketVMsTitle) · \(machineName)" }

    /// Why Save is off: a value outside what the Mac has, nothing changed, or the change on its way.
    public var waitReason: String? {
        if phase == .saving { return "Saving" }
        let allowed = cpuRange.contains(chosen.cpu) && memoryGBRange.contains(chosen.memoryGB) && atOnce.map(atOnceRange.contains) != false
        if !allowed { return "Outside what this machine allows" }
        return controls.isEmpty ? "Nothing changed" : nil
    }

    public var canSubmit: Bool { waitReason == nil }

    /// What Save sends, in order: fewer at once before a larger size, a smaller size before more at once.
    public var controls: [InfrastructureControl] {
        var size: [String: Int] = [:]
        if chosen.cpu != current.cpu { size["cpu"] = chosen.cpu }
        if chosen.memoryMb != current.memoryMb { size["memory_mb"] = chosen.memoryMb }
        let template: [InfrastructureControl] = size.isEmpty ? [] : [.changeTicketVM(hostID: hostID, changes: size)]
        guard let atOnce, let currentAtOnce, atOnce != currentAtOnce else { return template }
        // Only tickets run in them: what runs at once is their number.
        let limits = [InfrastructureControl.changeWorkLimits(hostID: hostID, changes: ["tickets": atOnce, "places": atOnce])]
        return atOnce < currentAtOnce ? limits + template : template + limits
    }

    /// The engine keeps what `control` sent: another Save sends only the rest.
    mutating func keep(_ control: InfrastructureControl) {
        if case .changeWorkLimits = control { currentAtOnce = atOnce } else { current = chosen }
    }

    /// The field a refusal of `control` is about: of a size, the cores when they alone changed, else the memory, which is all
    /// the Mac has too little of within the fields' ranges.
    func field(of control: InfrastructureControl) -> Field {
        if case .changeWorkLimits = control { return .atOnce }
        return chosen.memoryMb == current.memoryMb ? .cores : .memory
    }

    /// The engine's refusal when it is about `field`.
    public func refusal(of field: Field) -> String? {
        if case let .refused(reason, refused) = phase, refused == field { return reason }
        return nil
    }
}
