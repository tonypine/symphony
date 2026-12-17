import XCTest
@testable import SymphonyBarCore

final class QAOpenRequestTests: XCTestCase {
    private func steps(_ request: QAOpenRequest) throws -> [QAOpenRequest.Step] { try request.steps() }

    private func refusal(_ request: QAOpenRequest) -> String? {
        do { _ = try request.steps(); return nil } catch { return (error as? QAOpenRequest.Refusal)?.why }
    }

    func testARequestOpensWhatItNamesOverThePageAClickWouldOpenItFrom() throws {
        XCTAssertEqual(try steps(.init(id: 1, page: "Journal")), [.page(.journal)])
        XCTAssertEqual(try steps(.init(id: 1, ticket: "TP-1")), [.page(.tickets), .ticket("TP-1")])
        XCTAssertEqual(
            try steps(.init(id: 1, page: "overview", pullRequest: "web-shop#448")),
            [.page(.overview), .pullRequest(PullRequestPlace(repoKey: "web-shop", number: 448))]
        )
        XCTAssertEqual(try steps(.init(id: 1, page: "settings", tab: "records")), [.page(.settings), .settingsSection(.records)])
        XCTAssertEqual(try steps(.init(id: 1, page: "shipped", tab: "learnings")), [.page(.shipped), .shippedTab(.learnings)])
        XCTAssertEqual(try steps(.init(id: 1, page: "initiatives", item: "TP-9")), [.page(.initiatives), .initiative("TP-9")])
        XCTAssertEqual(try steps(.init(id: 1, page: "providers", item: "anthropic")), [.page(.providers), .provider("anthropic")])
        XCTAssertEqual(try steps(.init(id: 1, page: "repos", item: "web-shop")), [.page(.repos), .repo("web-shop")])
        XCTAssertEqual(try steps(.init(id: 1, sheet: "pause")), [.page(.overview), .sheet(.pause)])
        XCTAssertEqual(try steps(.init(id: 1, sheet: "add-repo")), [.page(.repos), .sheet(.addRepo)])
    }

    func testARequestTheAppCannotFollowIsRefusedWithWhatItCan() throws {
        XCTAssertEqual(refusal(.init(id: 1)), "the request names no page, ticket, pull_request or sheet")
        let pages = try XCTUnwrap(refusal(.init(id: 1, page: "inbox")))
        XCTAssertTrue(pages.hasPrefix("no page is named inbox: overview, journal"), pages)
        XCTAssertTrue(try XCTUnwrap(refusal(.init(id: 1, page: "settings", tab: "x"))).hasPrefix("Settings has no section x: symphony,"))
        XCTAssertEqual(refusal(.init(id: 1, page: "shipped", tab: "x")), "Shipped has no tab x: shipped, learnings")
        XCTAssertEqual(refusal(.init(id: 1, page: "audit", tab: "x")), "audit has no tab: settings and shipped have")
        XCTAssertEqual(refusal(.init(id: 1, page: "audit", item: "x")), "audit selects no item: initiatives, providers and repos do")
        XCTAssertEqual(refusal(.init(id: 1, sheet: "x")), "no sheet is named x: inbox, pause, add-repo")
        for name in ["448", "#448", "web-shop#x", "a#1#2"] {
            XCTAssertEqual(refusal(.init(id: 1, pullRequest: name)), "pull_request is \(name), not <repo key>#<number>")
        }
    }

    func testARequestIsShownOnceEachFieldItNamesIsWhatTheWindowShows() {
        let request = QAOpenRequest(id: 1, page: "Settings", tab: "records")
        XCTAssertTrue(request.isShown(in: .init(page: "settings", tab: "records", item: "anything")))
        XCTAssertFalse(request.isShown(in: .init(page: "settings", tab: "symphony")))
        XCTAssertFalse(QAOpenRequest(id: 1, ticket: "TP-1").isShown(in: .init(page: "tickets")))
    }

    @MainActor
    func testTheFollowerHandsOverEachRequestOnceAndAnswersBesideTheFile() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("qa-open-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = QAMode(root: root).openRequestFile
        var requests: [QAOpenRequest] = []
        let follower = QAOpenRequestFollower(file: file) { requests.append($0) }
        try follower.start()
        defer { follower.stop() }
        XCTAssertEqual(requests, [])

        try Data(#"{"id": 3, "page": "audit", "pull_request": null}"#.utf8).write(to: file, options: .atomic)
        for _ in 0 ..< 100 where requests.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(requests, [QAOpenRequest(id: 3, page: "audit")])
        // Taken: neither it nor a follower after it (the app started again) finds it.
        follower.read()
        let later = QAOpenRequestFollower(file: file) { requests.append($0) }
        try later.start()
        later.stop()
        XCTAssertEqual(requests.count, 1)

        let shown = URL(fileURLWithPath: file.path + ".shown")
        try follower.answer(QAOpenAnswer(id: 2, shown: true))
        XCTAssertFalse(FileManager.default.fileExists(atPath: shown.path), "an answer to an older request was written")
        try follower.answer(QAOpenAnswer(id: 3, notFound: "no page"))
        let answer = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: shown)) as? [String: AnyHashable])
        XCTAssertEqual(answer, ["id": 3, "not_found": "no page"])
    }
}
