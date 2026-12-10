import Foundation
import Network

/// Tells Symphony when this Mac's network changes, so its public address comes back at once rather than at the end of
/// a retry's wait (`SymphonyElixir.Infrastructure.Address.network_changed/1`): the app watches the network with
/// `NWPathMonitor` and sends `POST /api/v1/control/infrastructure/network_changed` (`InfrastructureControl.networkChanged`).
/// The first path the monitor gives is the network as it is when the app starts, not a change; after it, a path whose
/// status or own interfaces differ from the last is one. Own interfaces are the Mac's physical ones (Wi-Fi, wired,
/// cellular), never a VPN's, the VMs' bridge, AirDrop's or Continuity's (`utun`, `bridge`, `awdl`, `llw`, `anpi`):
/// those come and go without the Mac moving, as Symphony's own watch (`NetworkWatch`) also leaves them out.
public final class NetworkChangeNotifier {
    /// What a path update says about the network: whether it is up, and through which of the Mac's own interfaces.
    public struct Snapshot: Equatable {
        public var status: String
        public var interfaces: [String]

        public init(status: String, interfaces: [String]) {
            self.status = status
            self.interfaces = interfaces
        }

        init(_ path: NWPath) {
            let interfaces = path.availableInterfaces.map { (name: $0.name, type: $0.type) }
            self.init(status: "\(path.status)", interfaces: Self.own(interfaces))
        }

        static let physical: [NWInterface.InterfaceType] = [.wifi, .wiredEthernet, .cellular]
        static let peerPrefixes = ["utun", "bridge", "awdl", "llw", "anpi", "ipsec", "ap"]

        /// The names of `interfaces` that are the Mac's own: physical, and not a peer or virtual one by name
        /// (a Thunderbolt bridge or a VM's can report itself wired).
        static func own(_ interfaces: [(name: String, type: NWInterface.InterfaceType)]) -> [String] {
            interfaces
                .filter { physical.contains($0.type) && !isPeer($0.name) }
                .map(\.name)
        }

        private static func isPeer(_ name: String) -> Bool {
            guard let prefix = name.split(whereSeparator: \.isNumber).first else { return false }
            return peerPrefixes.contains(String(prefix))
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
