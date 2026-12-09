import XCTest
@testable import SymphonyBarCore

final class QANotificationReportTests: XCTestCase {
    func testTheReportSitsUnderTheQARootByProcess() {
        let qa = QAMode(root: URL(fileURLWithPath: "/tmp/qa", isDirectory: true))
        XCTAssertEqual(qa.notificationReport(pid: 77).path, "/tmp/qa/notifications/77.json")
    }

    func testWritesThePostedAndWithdrawnNotificationsAndReadsThemBack() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("qa-notifications-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = QAMode(root: root).notificationReport(pid: 4321)
        var report = QANotificationReport(pid: 4321)
        report.posted.append(.init(title: "Symphony rolled back to v0.0.1.90001", body: "v0.0.1.90002 failed its health check."))
        report.withdrawn.append("Updating Symphony to v0.0.1.90002")

        try report.write(to: file)
        try report.write(to: file)

        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        XCTAssertEqual(object["pid"] as? Int, 4321)
        XCTAssertEqual((object["posted"] as? [[String: String]])?.first?["title"], "Symphony rolled back to v0.0.1.90001")
        XCTAssertEqual(object["withdrawn"] as? [String], ["Updating Symphony to v0.0.1.90002"])
        XCTAssertEqual(try QANotificationReport.decoded(Data(contentsOf: file)), report)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path)
        XCTAssertEqual(leftovers, ["4321.json"], "a replaced report leaves no temporary file")
    }
}
