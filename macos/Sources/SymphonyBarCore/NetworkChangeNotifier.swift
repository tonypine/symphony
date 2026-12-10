import Foundation
import Network

/// Tells Symphony when this Mac's network changes, so its public address comes back at once rather than at the end of
/// a retry's wait (`SymphonyElixir.Infrastructure.Address.network_changed/1`): the app watches the network with
/// `NWPathMonitor` and sends `POST /api/v1/control/infrastructure/network_changed` (`InfrastructureControl.networkChanged`).
/// The first path the monitor gives is the network as it is when the app starts, not a change; after it, a path whose
/// status or interfaces differ from the last is one.
public final class NetworkChangeNotifier {
    /// What a path update says about the network: whether it is up, and through which interfaces.
    public struct Snapshot: Equatable {
        public var status: String
        public var interfaces: [String]

        public init(status: String, interfaces: [String]) {
            self.status = status
            self.interfaces = interfaces
        }

        init(_ path: NWPath) {
            self.init(status: "\(path.status)", interfaces: path.availableInterfaces.map(\.name))
        }
    }

    /// Decides which updates are changes: none for the first, then each that differs from the last.
    public struct Changes {
        private var last: Snapshot?

        public init() {}

        public mutating func isChange(_ snapshot: Snapshot) -> Bool {
            defer { last = snapshot }
            guard let last else { return false }
            return last != snapshot
        }
    }

    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "symphony.network-change")
    private var changes = Changes()
    private let tell: () -> Void

    /// `tell` is called once per change, on the monitor's queue.
    public init(tell: @escaping () -> Void) {
        self.tell = tell
    }

    public func start() {
        monitor.pathUpdateHandler = { [weak self] path in self?.update(Snapshot(path)) }
        monitor.start(queue: queue)
    }

    public func stop() {
        monitor.cancel()
    }

    func update(_ snapshot: Snapshot) {
        if changes.isChange(snapshot) { tell() }
    }

    deinit {
        monitor.cancel()
    }
}
