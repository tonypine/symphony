import XCTest

// What the window tests share: where the checkout is, and waiting for a condition.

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
struct WindowTestStopped: Error {}

/// Records a failure and stops the test.
func stop(_ message: String, file: StaticString = #filePath, line: UInt = #line) -> WindowTestStopped {
    XCTFail(message, file: file, line: line)
    return WindowTestStopped()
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
