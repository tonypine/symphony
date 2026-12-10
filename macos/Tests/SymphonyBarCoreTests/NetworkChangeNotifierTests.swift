import Foundation
import Network
import XCTest

@testable import SymphonyBarCore

final class NetworkChangeNotifierTests: XCTestCase {
    func testTheNetworkAtStartIsNoChangeAndEachDifferentPathAfterItIsOne() {
        var changes = NetworkChangeNotifier.Changes()
        let wifi = NetworkChangeNotifier.Snapshot(status: "satisfied", interfaces: ["en0"])
        XCTAssertFalse(changes.isChange(wifi))
        XCTAssertFalse(changes.isChange(wifi))
        XCTAssertTrue(changes.isChange(.init(status: "satisfied", interfaces: ["en0", "utun4"])))
        XCTAssertTrue(changes.isChange(.init(status: "unsatisfied", interfaces: [])))
        XCTAssertTrue(changes.isChange(wifi))
    }

    func testOnlyTheMacsOwnPhysicalInterfacesCount() {
        let interfaces: [(name: String, type: NWInterface.InterfaceType)] = [
            ("en0", .wifi), ("en5", .wiredEthernet), ("pdp_ip0", .cellular), ("utun4", .other),
            ("bridge100", .wiredEthernet), ("anpi0", .wiredEthernet), ("awdl0", .other), ("llw0", .other),
            ("lo0", .loopback), ("ap1", .wifi),
        ]
        XCTAssertEqual(NetworkChangeNotifier.Snapshot.own(interfaces), ["en0", "en5", "pdp_ip0"])

        // A VM's bridge or a VPN coming up is no change; the status going down is.
        var changes = NetworkChangeNotifier.Changes()
        let wifi = NetworkChangeNotifier.Snapshot(status: "satisfied", interfaces: NetworkChangeNotifier.Snapshot.own([("en0", .wifi)]))
        let withPeers = NetworkChangeNotifier.Snapshot(
            status: "satisfied", interfaces: NetworkChangeNotifier.Snapshot.own([("en0", .wifi), ("bridge100", .wiredEthernet), ("utun4", .other)])
        )
        XCTAssertFalse(changes.isChange(wifi))
        XCTAssertFalse(changes.isChange(withPeers))
        XCTAssertTrue(changes.isChange(.init(status: "unsatisfied", interfaces: [])))
    }

    func testAChangeTellsSymphonyThroughTheControlAPI() async throws {
        var told = 0
        let notifier = NetworkChangeNotifier { told += 1 }
        notifier.update(.init(status: "satisfied", interfaces: ["en0"]))
        notifier.update(.init(status: "satisfied", interfaces: ["en1"]))
        XCTAssertEqual(told, 1)

        var sent: URLRequest?
        let api = InfrastructureAPI(
            endpoint: { InfrastructureEndpoint(base: URL(string: "http://127.0.0.1:4000")!, token: "t") },
            transport: { request in
                sent = request
                return (Data(#"{"ok":true}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        )
        let answer = await api.send(.networkChanged)
        XCTAssertEqual(sent?.url?.path, "/api/v1/control/infrastructure/network_changed")
        XCTAssertEqual(sent?.httpMethod, "POST")
        guard case .done = answer else { return XCTFail("\(answer)") }
        XCTAssertEqual(InfrastructureControl.networkChanged.failurePrefix, "Couldn't tell Symphony the network changed")
    }
}
