import Foundation

// What a host, and each VM a Mac made, used over the last day, and the warnings of it that stand, as their rows on Owned show
// them.

/// What one of them used of the cores and the memory it has: the host itself, or its VM named `vm` (an entry of the engine's
/// `usage`).
public struct InfrastructureUsage: Equatable {
    public var vm: String?
    public var cores: Int
    public var memoryMB: Int
    /// In cores and in MB; nil when no reading of the day says it.
    public var cpu: ServiceUsage?
    public var memory: ServiceUsage?

    public init(vm: String? = nil, cores: Int, memoryMB: Int, cpu: ServiceUsage?, memory: ServiceUsage?) {
        self.vm = vm
        self.cores = cores
        self.memoryMB = memoryMB
        self.cpu = cpu
        self.memory = memory
    }

    struct Payload: Decodable {
        struct Used: Decodable {
            let now: Double?
            let highest: Double?
            let highestAt: String?
            let points: [EnvironmentDetail.Payload.Point]?

            var usage: ServiceUsage? {
                highest.map {
                    ServiceUsage(now: now, highest: $0, highestAt: highestAt.flatMap(SymphonyState.parseDate), points: EnvironmentDetail.Payload.Point.usage(points))
                }
            }
        }

        let vm: String?
        let cores: Int
        let memoryMb: Int
        let cpu: Used?
        let memory: Used?

        var usage: InfrastructureUsage { InfrastructureUsage(vm: vm, cores: cores, memoryMB: memoryMb, cpu: cpu?.usage, memory: memory?.usage) }
    }
}

/// A warning of what a VM uses, in the engine's words (an entry of `usage_warnings`).
public struct InfrastructureUsageWarning: Equatable {
    public var vm: String?
    public var sentence: String
    public var since: Date?

    public init(vm: String? = nil, sentence: String, since: Date?) {
        self.vm = vm
        self.sentence = sentence
        self.since = since
    }

    struct Payload: Decodable {
        let vm: String?
        let sentence: String
        let since: String?

        var warning: InfrastructureUsageWarning { InfrastructureUsageWarning(vm: vm, sentence: sentence, since: since.flatMap(SymphonyState.parseDate)) }
    }
}

extension InfrastructurePage {
    /// What a host or a VM used, on one line: the day of its CPU and of its memory, each as high as what it has.
    public struct UsageRow: Equatable {
        public let cpu: RepoInfrastructure.ServiceRow.Usage?
        public let memory: RepoInfrastructure.ServiceRow.Usage?
    }

    /// "1.4 cores used beside the work, most by mds_stores", and "12 min ago", when it began.
    public struct UsageWarningRow: Equatable, Identifiable {
        public var id: String { sentence }
        public let sentence: String
        public let since: String?
    }

    public static let cpuTitle = "CPU"
    public static let memoryTitle = "Memory"

    /// The line of `vm` of `host`, nil for the host itself; nil when nothing was read of it in the day.
    func usageRow(of vm: String?, on host: InfrastructureHost) -> UsageRow? {
        guard let usage = host.usage.first(where: { $0.vm == vm }), usage.cpu != nil || usage.memory != nil else { return nil }
        return UsageRow(
            cpu: usage.cpu.map { used in
                line(
                    used, of: Double(usage.cores), sinceFirst: vm != nil, nowText: used.now.map { "\(Self.tenths($0)) of \(Self.cores(usage.cores))" },
                    highest: "\(Self.tenths(used.highest)) cores"
                )
            },
            memory: usage.memory.map { used in
                line(
                    used, of: Double(usage.memoryMB), sinceFirst: vm != nil, nowText: used.now.map { MemoryText.used($0, of: usage.memoryMB) },
                    highest: MemoryText.limit(Int(used.highest.rounded()))
                )
            }
        )
    }

    func usageWarningRows(of vm: String?, on host: InfrastructureHost) -> [UsageWarningRow] {
        host.usageWarnings.filter { $0.vm == vm }.map { UsageWarningRow(sentence: $0.sentence, since: $0.since.map { Self.ago($0, now: now) }) }
    }

    /// A VM's line is as wide as its life when that began within the day: a CI job's VM lives minutes.
    private func line(_ used: ServiceUsage, of given: Double, sinceFirst: Bool, nowText: String?, highest: String) -> RepoInfrastructure.ServiceRow.Usage {
        RepoInfrastructure.ServiceRow.Usage(
            usage: used, top: given, lineEnd: now, lineSinceFirst: sinceFirst, nowText: nowText, highestText: highest,
            peakHelp: "Highest \(highest)" + (used.highestAt.map { ", \(Self.ago($0, now: now))" } ?? "")
        )
    }

    private static func tenths(_ cores: Double) -> String { String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), cores) }
    private static func cores(_ cores: Int) -> String { "\(cores) \(cores == 1 ? "core" : "cores")" }
}
