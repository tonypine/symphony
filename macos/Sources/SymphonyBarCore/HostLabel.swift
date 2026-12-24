import Foundation

// How the app names a host wherever it does: the icon of its system, its name, and its machine's name when another host
// has the same one.

/// The system a host runs, as the engine says it (`SymphonyElixir.Infrastructure.host_system/2`).
public enum HostSystem: String, Equatable, CaseIterable {
    case macos, windows, linux

    public var word: String {
        switch self {
        case .macos: "macOS"
        case .windows: "Windows"
        case .linux: "Linux"
        }
    }
}

/// What names a host.
public struct HostLabel: Equatable {
    public var name: String
    /// Nil while the engine does not know it: no icon.
    public var system: HostSystem?
    /// The machine a VM runs on, when another host has the VM's name; nil otherwise.
    public var machine: String?

    public init(_ name: String, system: HostSystem? = nil, machine: String? = nil) {
        self.name = name
        self.system = system
        self.machine = machine
    }

    /// Its words, for a column's width, an element's name or VoiceOver.
    public var text: String { [name, machine].compactMap { $0 }.joined(separator: " ") }

    /// How a sentence says it: "symphony-host", or "symphony-host on tony-pc".
    public var phrase: String { [name, machine].compactMap { $0 }.joined(separator: " on ") }
}

extension InfrastructureHosts {
    /// How `host` is named outside its machine's own group.
    public func label(of host: InfrastructureHost) -> HostLabel {
        let name = host.name.lowercased()
        let shared = hosts.contains { $0.id != host.id && $0.name.lowercased() == name }
        return HostLabel(host.name, system: host.system, machine: shared ? hosts.first { $0.id == host.machineID }?.name : nil)
    }

    /// How the VM `run` is in is named. A job VM, and the VM a Mac makes for one ticket, are no hosts: they have the name
    /// and the system the engine gives them.
    public func label(of run: InfrastructureRuns.Run) -> HostLabel {
        var label = HostLabel(run.vm ?? "", system: run.system.flatMap(HostSystem.init))
        guard run.jobVm != true, let host = hosts.first(where: { $0.id == run.hostId }) else { return label }
        label.machine = self.label(of: host).machine
        return label
    }
}
