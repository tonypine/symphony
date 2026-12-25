import XCTest
@testable import SymphonyBar
@testable import SymphonyBarCore

/// Serves two releases at GitHub's URLs, as seconds after a release: 0.0.1.42 by its tag, 0.0.1.41 as the latest.
private final class JustReleasedTransport: UpdateTransport {
    private(set) var releaseURLs: [URL] = []

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url else { throw URLError(.badURL) }
        let build = url.absoluteString.contains("0.0.1.42") ? 42 : 41
        let version = "0.0.1.\(build)"
        var body: [String: Any] = ["version": version, "build": build, "zip": "app.zip"]
        if url.lastPathComponent != "version.json" {
            releaseURLs.append(url)
            let download = "https://github.com/tonypine/symphony/releases/download/v\(version)"
            body = [
                "tag_name": "v\(version)",
                "html_url": "https://github.com/tonypine/symphony/releases/tag/v\(version)",
                "assets": ["app.zip", "app.zip.sha256", "version.json"]
                    .map { ["name": $0, "browser_download_url": "\(download)/\($0)"] },
            ]
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])!
        return (try JSONSerialization.data(withJSONObject: body), response)
    }
}

@MainActor
final class UpdatePollerTests: XCTestCase {
    func testAReportedReleaseIsCheckedByItsTagAndAnOlderLatestDoesNotWithdrawIt() async {
        let transport = JustReleasedTransport()
        let poller = UpdatePoller(
            current: AppBuild(build: 41, isDevelopment: false, version: "0.0.1.41"),
            checker: UpdateChecker(transport: transport),
            schedule: UpdateCheckSchedule(mode: .onRelease, releaseCheckMinutes: 60)
        )
        var results: [UpdateCheckResult] = []
        var finished = expectation(description: "the reported release's check")
        poller.onResult = { result, _ in
            results.append(result)
            finished.fulfill()
        }

        poller.reported(ReportedRelease(tag: "v0.0.1.42"))
        await fulfillment(of: [finished], timeout: 5)
        finished = expectation(description: "the manual check")
        poller.check(manual: true)
        await fulfillment(of: [finished], timeout: 5)

        XCTAssertEqual(
            transport.releaseURLs,
            [UpdateChecker.releaseTagsURL.appendingPathComponent("v0.0.1.42"), UpdateChecker.latestReleaseURL]
        )
        let builds = results.map { result -> Int? in
            guard case let .available(release) = result else { return nil }
            return release.build
        }
        XCTAssertEqual(builds, [42, 42])
    }
}
