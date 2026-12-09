import Foundation
import SymphonyBarCore

/// QA mode only: records the notifications the app posts and withdraws in its `QANotificationReport` instead of
/// posting them to Notification Center. Outside QA mode there is none, and notifications are posted.
final class QANotificationRecorder: @unchecked Sendable {
    /// The recorder of a QA-mode launch, nil otherwise.
    static let shared: QANotificationRecorder? = AppStores.current.qaMode.map { qaMode in
        let pid = ProcessInfo.processInfo.processIdentifier
        return QANotificationRecorder(file: qaMode.notificationReport(pid: pid), pid: pid)
    }

    private let file: URL
    private let lock = NSLock()
    private var report: QANotificationReport

    init(file: URL, pid: Int32) {
        self.file = file
        report = QANotificationReport(pid: pid)
    }

    /// Records a notification the app posts.
    func recordPosted(title: String, body: String) {
        update { $0.posted.append(.init(title: title, body: body)) }
    }

    /// Records that the app withdrew the posted notification titled `title`.
    func recordWithdrawn(title: String) {
        update { $0.withdrawn.append(title) }
    }

    private func update(_ change: (inout QANotificationReport) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        change(&report)
        do {
            try report.write(to: file)
        } catch {
            NSLog("Symphony QA: couldn't write \(file.path): \(error.localizedDescription)")
        }
    }
}
