import AppKit
import XCTest

// What the window tests share: where the scheme put what it built, the QA driver they drive the
// windows with (priv/qa_driver/symphony-qa-driver.swift, built as Symphony builds it for a QA host),
// its JSON replies, waiting for a condition, and launching the host app on a pad.
//
// The tests run in the UI test runner as the desktop user, symphony-desktop, whose Accessibility
// grant (scripts/qa-vm/provision.sh) the driver and the mouse events posted here use. A CI runner
// grants only its own service, so there the step runs the tests under scripts/ci/qa-driver-relay.sh,
// which runs the driver for them.

/// What the scheme built and the checkout's macos/ folder, from the test bundle's Info.plist.
enum Built {
    private final class Marker {}

    private static func folder(_ key: String) -> URL {
        let path = Bundle(for: Marker.self).object(forInfoDictionaryKey: key) as? String ?? ""
        return URL(fileURLWithPath: path).standardizedFileURL
    }

    /// The scheme's build products folder: the fixture app, the driver, the appearance library.
    static var products: URL { folder("SymphonyBuiltProducts") }
    /// The checkout's macos/ folder, where the Director's fixtures and Symphony.app are.
    static var macos: URL { folder("SymphonyMacosFolder") }

    static var driver: URL { products.appendingPathComponent("symphony-qa-driver") }
    static var appearanceLibrary: URL { products.appendingPathComponent("symphony-qa-appearance.dylib") }
    static var fixtureApp: URL { products.appendingPathComponent("QaFixture.app") }
}

/// A frame on screen, in points (x right, y down), as the driver reports it.
struct Frame: Equatable, CustomStringConvertible {
    let x: Double
    let y: Double
    let w: Double
    let h: Double

    init(x: Double, y: Double, w: Double, h: Double) {
        self.x = x
        self.y = y
        self.w = w
        self.h = h
    }

    init?(_ value: Any?) {
        guard let object = value as? [String: Any],
              let x = (object["x"] as? NSNumber)?.doubleValue, let y = (object["y"] as? NSNumber)?.doubleValue,
              let w = (object["w"] as? NSNumber)?.doubleValue, let h = (object["h"] as? NSNumber)?.doubleValue
        else { return nil }
        self.init(x: x, y: y, w: w, h: h)
    }

    var midX: Double { x + w / 2 }
    var midY: Double { y + h / 2 }
    var description: String { "{x \(x), y \(y), w \(w), h \(h)}" }
}

/// One JSON object the driver printed, or the error it gave.
struct Reply: CustomStringConvertible {
    let object: [String: Any]

    subscript(key: String) -> Any? { object[key] }

    var error: [String: Any]? { object["error"] as? [String: Any] }
    var errorCode: String? { error?["code"] as? String }
    var failed: Bool { error != nil }

    func string(_ key: String) -> String? { object[key] as? String }
    func bool(_ key: String) -> Bool? { (object[key] as? NSNumber)?.boolValue }
    func number(_ key: String) -> Double? { (object[key] as? NSNumber)?.doubleValue }
    func object(_ key: String) -> [String: Any] { object[key] as? [String: Any] ?? [:] }
    func list(_ key: String) -> [[String: Any]] { object[key] as? [[String: Any]] ?? [] }

    /// The element matches of an `ax-tree` reply.
    var matches: [Element] { list("matches").map(Element.init) }

    var description: String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8)
        else { return "\(object)" }
        return text.count > 400 ? String(text.prefix(400)) + "…" : text
    }
}

/// An element of an `ax-tree` reply.
struct Element: CustomStringConvertible {
    let object: [String: Any]

    var path: String? { object["path"] as? String }
    var frame: Frame? { Frame(object["frame"]) }
    var value: String { object["value"] as? String ?? "" }
    var title: String { object["title"] as? String ?? "" }
    var label: String { object["description"] as? String ?? "" }
    var identifier: String { object["identifier"] as? String ?? "" }
    /// Its value, else its title, else its description: the text it shows.
    var text: String { [value, title, label].first { !$0.isEmpty } ?? "" }
    var description: String { Reply(object: object).description }
}

/// How a program run from a test ended.
struct Ran {
    let status: Int32
    let output: String
    let errors: String
}

/// Runs `executable` with `arguments` to its end (killed after `timeout` seconds), reading its
/// output and errors as it writes them.
func runProgram(_ executable: URL, _ arguments: [String], environment: [String: String]? = nil, timeout: TimeInterval = 60) -> Ran {
    final class Box: @unchecked Sendable { var data = Data() }
    let process = Process()
    process.executableURL = executable
    process.arguments = arguments
    if let environment { process.environment = environment }
    let output = Pipe()
    let errors = Pipe()
    process.standardOutput = output
    process.standardError = errors
    process.standardInput = FileHandle.nullDevice
    let read = DispatchGroup()
    let printed = Box()
    let said = Box()
    for (pipe, box) in [(output, printed), (errors, said)] {
        read.enter()
        DispatchQueue.global().async {
            box.data = pipe.fileHandleForReading.readDataToEndOfFile()
            read.leave()
        }
    }
    do {
        try process.run()
    } catch {
        return Ran(status: -1, output: "", errors: "\(executable.path) did not start: \(error)")
    }
    if read.wait(timeout: .now() + timeout) == .timedOut {
        process.terminate()
        read.wait()
    }
    process.waitUntilExit()
    return Ran(status: process.terminationStatus, output: String(decoding: printed.data, as: UTF8.self), errors: String(decoding: said.data, as: UTF8.self))
}

/// Runs `executable` with `arguments` through the QA driver relay listening on the Unix socket at
/// `socketPath` (scripts/ci/qa-driver-relay.sh): on a CI runner the relay, started by the step, runs
/// the driver with the step's Accessibility grant, which this test runner, launched by testmanagerd,
/// does not have.
func runThroughRelay(_ socketPath: String, _ executable: URL, _ arguments: [String], timeout: TimeInterval = 60) -> Ran {
    func failed(_ why: String) -> Ran { Ran(status: -1, output: "", errors: "the QA driver relay at \(socketPath): \(why)") }

    let request: [String: Any] = ["driver": executable.path, "arguments": arguments, "timeout": timeout]
    guard var line = try? JSONSerialization.data(withJSONObject: request) else { return failed("unencodable request") }
    line.append(0x0A)

    let socket = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard socket >= 0 else { return failed("socket: \(String(cString: strerror(errno)))") }
    let handle = FileHandle(fileDescriptor: socket, closeOnDealloc: true)
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let pathBytes = Array(socketPath.utf8)
    guard pathBytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return failed("path too long") }
    withUnsafeMutableBytes(of: &address.sun_path) { buffer in buffer.copyBytes(from: pathBytes) }
    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(socket, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    guard connected == 0 else { return failed("connect: \(String(cString: strerror(errno)))") }

    do {
        try handle.write(contentsOf: line)
        guard let data = try handle.readToEnd(),
              let reply = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return failed("no reply") }
        return Ran(status: (reply["status"] as? NSNumber)?.int32Value ?? -1,
                   output: reply["output"] as? String ?? "",
                   errors: reply["errors"] as? String ?? "")
    } catch {
        return failed("\(error)")
    }
}

/// The QA driver, as a QA host runs it: one command per call, one JSON object back. Under
/// scripts/ci/qa-driver-relay.sh (SYMPHONY_QA_DRIVER_RELAY set) the relay runs it.
struct QaDriver {
    let binary: URL

    init(binary: URL = Built.driver) {
        self.binary = binary
    }

    func callAsFunction(_ arguments: CustomStringConvertible..., timeout: TimeInterval = 60) -> Reply {
        call(arguments.map(\.description), timeout: timeout)
    }

    func call(_ arguments: [String], timeout: TimeInterval = 60) -> Reply {
        let ran: Ran
        if let relay = ProcessInfo.processInfo.environment["SYMPHONY_QA_DRIVER_RELAY"], !relay.isEmpty {
            ran = runThroughRelay(relay, binary, arguments, timeout: timeout)
        } else {
            ran = runProgram(binary, arguments, timeout: timeout)
        }
        if let data = ran.output.data(using: .utf8), let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            return Reply(object: object)
        }
        return Reply(object: ["error": ["code": "unreadable", "message": String(ran.output.suffix(500)) + String(ran.errors.suffix(500))]])
    }

    /// Fails the test when the runner gives the driver no Accessibility grant.
    func requireAccessibility(file: StaticString = #filePath, line: UInt = #line) throws {
        let permissions = self("permissions")
        guard permissions.bool("accessibility") == true else {
            XCTFail("[permissions]: this runner gives the driver no Accessibility grant: \(permissions)", file: file, line: line)
            throw WindowTestStopped()
        }
    }
}

/// A check that leaves nothing for the rest of the test to check; the failure is already recorded.
struct WindowTestStopped: Error {}

/// Records a failure and stops the test.
func stop(_ message: String, file: StaticString = #filePath, line: UInt = #line) -> WindowTestStopped {
    XCTFail(message, file: file, line: line)
    return WindowTestStopped()
}

/// Whether `condition` holds within `seconds`, asked every `every` seconds, and once more at the end.
func waitFor(_ seconds: TimeInterval = 5, every: TimeInterval = 0.2, _ condition: () -> Bool) -> Bool {
    waitForValue(seconds, every: every) { condition() ? true : nil } ?? false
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

/// The runner's session can show a system dialog (UserNotificationCenter) over the window under
/// test. The driver is right to refuse to click under it; a test clears the dialog and retries once.
func clearSystemDialog(_ reply: Reply) {
    print("  covered, clearing the system dialog: \(reply)")
    _ = runProgram(URL(fileURLWithPath: "/usr/bin/killall"), ["UserNotificationCenter"], timeout: 10)
    Thread.sleep(forTimeInterval: 1)
}

/// The newest running app with `bundleIdentifier`'s PID.
func runningPid(_ bundleIdentifier: String) -> pid_t? {
    NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
        .filter { !$0.isTerminated }
        .max { ($0.launchDate ?? .distantPast) < ($1.launchDate ?? .distantPast) }?
        .processIdentifier
}

/// The host app launched on one of its pads (QaFixture/main.swift), and its PID for the driver.
final class FixtureApp {
    static let bundleIdentifier = "com.tonypine.symphony.qa-fixture"

    let app: XCUIApplication
    let pid: pid_t

    init(pad: String) throws {
        app = XCUIApplication()
        app.launchArguments = ["-QaFixturePad", pad]
        app.launch()
        guard let pid = waitForValue(10, { runningPid(Self.bundleIdentifier) }) else {
            throw stop("[launch]: the fixture app on the \(pad) pad is not running")
        }
        self.pid = pid
    }

    func terminate() {
        app.terminate()
    }
}

/// The groups `pattern` captures when it matches the whole of `text`; nil when it does not.
func wholeMatch(_ pattern: String, _ text: String) -> [String]? {
    guard let expression = try? NSRegularExpression(pattern: "^(?:\(pattern))$"),
          let match = expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
    else { return nil }
    return (1..<match.numberOfRanges).map { index in
        Range(match.range(at: index), in: text).map { String(text[$0]) } ?? ""
    }
}
