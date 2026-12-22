import XCTest

// What the end-to-end tests share: where the checkout is, launching the app on a fixture, and waiting for a condition.

/// Where the checkout is, from the test bundle's Info.plist.
enum Built {
    private final class Marker {}

    /// The checkout's macos/ folder, where the Director's fixtures and the Symphony.app the scheme builds are.
    static var macos: URL {
        let path = Bundle(for: Marker.self).object(forInfoDictionaryKey: "SymphonyMacosFolder") as? String ?? ""
        return URL(fileURLWithPath: path).standardizedFileURL
    }
}

/// A check that leaves nothing for the rest of the test to check; the failure is already recorded.
struct TestStopped: Error {}

/// Records a failure and stops the test.
func stop(_ message: String, file: StaticString = #filePath, line: UInt = #line) -> TestStopped {
    XCTFail(message, file: file, line: line)
    return TestStopped()
}

/// The first value `condition` gives within `seconds`, asked every `every` seconds, and once more at
/// the end; nil when it gives none.
func waitForValue<T>(_ seconds: TimeInterval = 5, every: TimeInterval = 0.2, _ condition: () -> T?) -> T? {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if let value = condition() { return value }
        Thread.sleep(forTimeInterval: every)
    }
    return condition()
}

extension XCUIElement {
    /// Whether the element is there within `seconds`. It looks at once and then every 0.1 s: XCUITest's own
    /// `waitForExistence` first looks a second later, so each wait for an element already there cost a second.
    func exists(within seconds: TimeInterval) -> Bool {
        waitForValue(seconds, every: 0.1) { exists ? true : nil } ?? false
    }

    /// Whether the element is gone within `seconds`, looked for as `exists(within:)` looks.
    func isGone(within seconds: TimeInterval) -> Bool {
        waitForValue(seconds, every: 0.1) { exists ? nil : true } ?? false
    }
}

extension XCTestCase {
    /// The window's size when the app opens (DesignTokens.Layout), which macOS shrinks on a smaller screen.
    private static let windowSize = CGSize(width: 1440, height: 900)

    /// Launches the Symphony.app the scheme built on `fixture` (Tests/Fixtures/director-app), with a QA root of its own,
    /// its window open on `page`, and closes it when the test ends.
    func launchSymphony(_ fixture: String, page: String) throws -> XCUIApplication {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("symphony-tests.\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let fixtureFolder = Built.macos.appendingPathComponent("Tests/Fixtures/director-app/\(fixture)")
        // A config path, so the app opens no Settings at launch; with fixtures it never starts Symphony. The file is the
        // fixture's own when it has one, whose repositories the Repos page lists.
        let config = root.appendingPathComponent("symphony.yml")
        let fixtureConfig = fixtureFolder.appendingPathComponent("config/symphony.yml")
        if FileManager.default.fileExists(atPath: fixtureConfig.path) { try FileManager.default.copyItem(at: fixtureConfig, to: config) }
        let settings: [String: Any] = ["configPath": config.path, "startOnLaunch": false]
        try PropertyListSerialization.data(fromPropertyList: settings, format: .xml, options: 0)
            .write(to: root.appendingPathComponent("settings.plist"))

        let app = XCUIApplication(url: Built.macos.appendingPathComponent("build/Symphony.app"))
        app.launchEnvironment = [
            "SYMPHONY_BAR_QA_ROOT": root.path,
            "SYMPHONY_BAR_QA_API_FIXTURES": fixtureFolder.path,
            "SYMPHONY_BAR_QA_OPEN_VIEW": page,
        ]
        addTeardownBlock {
            app.terminate()
            try? FileManager.default.removeItem(at: root)
        }
        app.launch()

        let window = app.windows.firstMatch
        XCTAssertTrue(window.exists(within: 40), "the app's window never showed")
        let size = window.frame.size
        XCTAssertTrue(
            size.width >= Self.windowSize.width && size.height >= Self.windowSize.height,
            "the screen is too small for these tests: Symphony's window is \(Int(size.width))x\(Int(size.height)), not "
                + "\(Int(Self.windowSize.width))x\(Int(Self.windowSize.height))"
        )
        return app
    }
}
