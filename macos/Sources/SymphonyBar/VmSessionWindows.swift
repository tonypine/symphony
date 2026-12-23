import AppKit
import SwiftUI
import SymphonyBarCore
import SymphonyBarUI

/// The VMs' Shell and Watch windows: each a window of its own, as many as the person opens. A Shell or a Mac's Watch is a
/// live session on the VM (`VmSessionModel`), ended when its window closes; a Linux VM's Watch reads the run's newest
/// picture while it is open (`RunPictureModel`).
@MainActor
final class VmSessionWindows: NSObject, NSWindowDelegate {
    static let shellSize = NSSize(width: 820, height: 520)
    static let watchSize = NSSize(width: 1100, height: 760)
    static let minimumSize = NSSize(width: 480, height: 320)

    private let sessions: VmSessionAPI
    private let api: InfrastructureAPI
    private let person: () -> String
    /// Each open window and what ends with it.
    private var open: [NSWindow: () -> Void] = [:]

    init(sessions: VmSessionAPI, api: InfrastructureAPI, person: @escaping () -> String = { NSUserName() }) {
        self.sessions = sessions
        self.api = api
        self.person = person
    }

    /// A login shell on the VM `run` is in, on the host `hostID` (named `name`), in a terminal sized as the window.
    func openShell(hostID: String, name: String, run: InfrastructureRuns.Run) {
        let model = VmSessionModel(api: sessions, vm: name, hostID: hostID, kind: .shell, person: person(), runID: run.id)
        show(VmShellWindowView(model: model), title: "\(name) \(VmSessionModel.shellWord)", size: Self.shellSize) {
            Task { await model.close() }
        }
    }

    /// Watches the VM `hostID` (named `name`), from `run` when it was opened from one: a Mac's desktop live, a Linux VM's
    /// run's newest picture.
    func openWatch(hostID: String, name vm: String, mac: Bool, run: InfrastructureRuns.Run?) {
        let detail = run.map { "\($0.name) \($0.what) · \($0.step)" }
        let title = "\(VmSessionModel.watchWord) \(vm)"
        if mac {
            let model = VmSessionModel(api: sessions, vm: vm, hostID: hostID, kind: .watch, person: person(), runID: run?.id)
            Task { await model.open(cols: 1, rows: 1) }
            show(title: title, size: Self.watchSize, onClose: { Task { await model.close() } }) { window, fullScreen in
                VmWatchWindowView(model: model, detail: detail, isFullScreen: fullScreen, actions: Self.actions(window, vm: vm))
            }
        } else if let run {
            let model = RunPictureModel(api: api, vm: vm, runID: run.id)
            model.start()
            show(title: title, size: Self.watchSize, onClose: { model.stop() }) { window, fullScreen in
                RunPictureWindowView(model: model, detail: detail, isFullScreen: fullScreen, actions: Self.actions(window, vm: vm))
            }
        }
    }

    private static func actions(_ window: NSWindow?, vm: String) -> VmWatchActions {
        VmWatchActions(
            keepScreenshot: { picture in Self.saveToDownloads(picture, vm: vm) },
            toggleFullScreen: { window?.toggleFullScreen(nil) }
        )
    }

    /// Keeps `picture` in Downloads, named for the VM and the time, and shows it in the Finder.
    private static func saveToDownloads(_ picture: Data, vm: String) {
        guard let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first else { return }
        let file = downloads.appendingPathComponent(VmSessionModel.screenshotName(vm: vm, at: Date()))
        guard (try? picture.write(to: file)) != nil else { return }
        NSWorkspace.shared.activateFileViewerSelecting([file])
    }

    private func show<Content: View>(_ content: Content, title: String, size: NSSize, onClose: @escaping () -> Void) {
        show(title: title, size: size, onClose: onClose) { _, _ in content }
    }

    /// Opens a window of `content`, drawn again when it enters or leaves full screen.
    private func show<Content: View>(
        title: String, size: NSSize, onClose: @escaping () -> Void, content: @escaping (NSWindow?, Bool) -> Content
    ) {
        let state = WindowFullScreen()
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        let hosting = NSHostingController(rootView: FullScreenReading(state: state) { [weak window] in content(window, $0) }.pointerButtons())
        hosting.sizingOptions = []
        window.contentViewController = hosting
        window.title = title
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.contentMinSize = Self.minimumSize
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.setContentSize(size)
        window.center()
        open[window] = onClose
        fullScreens[window] = state
        window.makeKeyAndOrderFront(nil)
    }

    private var fullScreens: [NSWindow: WindowFullScreen] = [:]

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        open.removeValue(forKey: window)?()
        fullScreens.removeValue(forKey: window)
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        fullScreens[window]?.on = true
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        fullScreens[window]?.on = false
    }
}

/// Whether a session's window fills the screen, which its full-screen control shows.
@MainActor
private final class WindowFullScreen: ObservableObject {
    @Published var on = false
}

private struct FullScreenReading<Content: View>: View {
    @ObservedObject var state: WindowFullScreen
    let content: (Bool) -> Content

    var body: some View { content(state.on) }
}
