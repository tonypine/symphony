import Foundation

/// QA mode's notification report: the notifications the app posted and the ones it withdrew, in place of posting them
/// to the Mac's Notification Center, which lies outside the QA root like the rest of a normal launch's places. A test
/// or a QA pass reads what the app said there; the alerts and windows it shows stay on screen, for the UI to read.
///
/// Only a QA-mode launch writes it: `QAMode.notificationReport(pid:)`, rewritten atomically after each notification,
/// so a reader never sees part of a write. A normal launch posts to Notification Center and writes nothing.
public struct QANotificationReport: Codable, Equatable, Sendable {
    /// A notification as the app posted it.
    public struct Notification: Codable, Equatable, Sendable {
        public var title: String
        public var body: String

        public init(title: String, body: String) {
            self.title = title
            self.body = body
        }
    }

    public var pid: Int32
    /// The notifications the app posted, oldest first.
    public var posted: [Notification]
    /// The titles of the posted notifications the app withdrew, such as an update's start notification once the
    /// update ends, oldest first.
    public var withdrawn: [String]

    public init(pid: Int32, posted: [Notification] = [], withdrawn: [String] = []) {
        self.pid = pid
        self.posted = posted
        self.withdrawn = withdrawn
    }

    /// The report as the file holds it, with sorted keys.
    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }

    public static func decoded(_ data: Data) throws -> QANotificationReport {
        try JSONDecoder().decode(QANotificationReport.self, from: data)
    }

    /// Replaces `file` with the report.
    public func write(to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try writeReplacing(file, with: encoded(), permissions: 0o644)
    }
}

extension QAMode {
    /// The folder under the QA root the app writes its notification report into, one file per process.
    public static let notificationsFolder = "notifications"

    /// The notification report of the app with `pid`: `<QA root>/notifications/<pid>.json`.
    public func notificationReport(pid: Int32) -> URL {
        root.appendingPathComponent(Self.notificationsFolder, isDirectory: true).appendingPathComponent("\(pid).json")
    }
}
