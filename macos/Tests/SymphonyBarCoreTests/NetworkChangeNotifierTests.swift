import Foundation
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
