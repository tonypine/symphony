import AppKit

// The UI adapters' conformance app on a Mac (test/support/ui_adapter_conformance.exs, the fixture app every adapter's
// suite drives), for macos-appium. At `qa-fixture://home`: a button Save (test id `save`, with a context menu) that
// sets the status text (`status`) from Ready to Saved, a Name field (`name`), a list of 30 items (`items`) taller than
// its scroll area, and a button (`hang`) that blocks the app for three seconds. At `qa-fixture://other`: another view.
// A status-bar item (`qa-status-item`) and a main menu stand in for the menu bar, the window is resizable, and with
// SYMPHONY_BAR_QA_ROOT set the app writes its element report (`<root>/elements/<pid>.json`, version 1, the shape
// SymphonyBarCore's QAElementReport has), as a QA-mode Symphony app does.
final class ConformancePad: NSObject {
    let window: NSWindow
    let status = NSTextField(labelWithString: "Ready")
    let name = NSTextField(string: "")
    let save = NSButton(title: "Save", target: nil, action: nil)
    let hang = NSButton(title: "Hang", target: nil, action: nil)
    let items = NSScrollView()
    var home: NSView!
    var other: NSView!
    var statusItem: NSStatusItem?
    var reportTimer: Timer?

    override init() {
        window = NSWindow(
            contentRect: NSRect(x: 200, y: 200, width: 640, height: 480), styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        window.title = "qa-conformance-fixture"
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 320, height: 240)
        super.init()
        home = makeHome()
        other = makeOther()
        window.contentView = home
    }

    private func makeHome() -> NSView {
        save.target = self
        save.action = #selector(saved(_:))
        save.setAccessibilityIdentifier("save")
        let menu = NSMenu(title: "Save")
        menu.addItem(withTitle: "Save a copy", action: nil, keyEquivalent: "")
        menu.addItem(withTitle: "Rename", action: nil, keyEquivalent: "")
        save.menu = menu

        status.setAccessibilityIdentifier("status")

        name.setAccessibilityIdentifier("name")
        name.setAccessibilityLabel("Name")
        name.placeholderString = "Name"

        hang.target = self
        hang.action = #selector(hung(_:))
        hang.setAccessibilityIdentifier("hang")

        let rows = NSStackView(views: (1...30).map { number in
            let row = NSTextField(labelWithString: "Item \(number)")
            row.setAccessibilityLabel("Item \(number)")
            return row
        })
        rows.orientation = .vertical
        rows.alignment = .leading
        rows.spacing = 6
        rows.translatesAutoresizingMaskIntoConstraints = false
        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(rows)
        items.documentView = document
        items.hasVerticalScroller = true
        items.setAccessibilityIdentifier("items")
        items.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            rows.topAnchor.constraint(equalTo: document.topAnchor),
            rows.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 8),
            rows.bottomAnchor.constraint(equalTo: document.bottomAnchor),
            document.widthAnchor.constraint(equalTo: items.contentView.widthAnchor),
            items.heightAnchor.constraint(equalToConstant: 120),
            items.widthAnchor.constraint(equalToConstant: 280),
        ])

        let view = NSStackView(views: [save, status, name, hang, items])
        view.orientation = .vertical
        view.alignment = .leading
        view.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        return view
    }

    private func makeOther() -> NSView {
        let label = NSTextField(labelWithString: "Other")
        label.setAccessibilityIdentifier("other-view")
        let view = NSStackView(views: [label])
        view.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        return view
    }

    @objc func saved(_ sender: Any?) { status.stringValue = "Saved" }

    // Blocks the main thread longer than the suite's two-second bound, as a hung app does.
    @objc func hung(_ sender: Any?) { Thread.sleep(forTimeInterval: 3) }

    // `qa-fixture://<view>`, the views an adapter opens with ui_open.
    @objc func openURL(_ event: NSAppleEventDescriptor, withReplyEvent reply: NSAppleEventDescriptor) {
        guard let text = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue, let url = URL(string: text) else { return }
        switch url.host {
        case "other": window.contentView = other
        default: window.contentView = home
        }
        window.makeKeyAndOrderFront(nil)
    }

    private func installMenus() {
        let app = NSMenu(title: "QaFixture")
        app.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let views = NSMenu(title: "Views")
        views.addItem(withTitle: "Home", action: nil, keyEquivalent: "")
        let main = NSMenu()
        for menu in [app, views] {
            let item = NSMenuItem(title: menu.title, action: nil, keyEquivalent: "")
            item.submenu = menu
            main.addItem(item)
        }
        NSApp.mainMenu = main

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.title = "QA"
        item.button?.setAccessibilityIdentifier("qa-status-item")
        statusItem = item
    }

    // MARK: - The element report

    private func startReporting() {
        guard let root = ProcessInfo.processInfo.environment["SYMPHONY_BAR_QA_ROOT"], !root.isEmpty else { return }
        let file = URL(fileURLWithPath: root).appendingPathComponent("elements").appendingPathComponent("\(getpid()).json")
        reportTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.writeReport(to: file) }
        writeReport(to: file)
    }

    private func writeReport(to file: URL) {
        let named: [(String, NSView)] = [("save", save), ("status", status), ("name", name), ("hang", hang), ("items", items)]
        let elements = named.compactMap { name, view in element(name, view) }
        let report: [String: Any] = [
            "version": 1, "at": ISO8601DateFormatter().string(from: Date()), "pid": Int(getpid()),
            "windows": [["number": window.windowNumber, "title": window.title, "frame": rect(window.frame), "key": window.isKeyWindow]],
            "state": ["page": window.contentView === other ? "other" : "home", "selected": [String](), "focused": [String]()],
            "elements": elements, "names": [[String: Any]](),
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }

    private func element(_ name: String, _ view: NSView) -> [String: Any]? {
        guard let window = view.window else { return nil }
        let frame = window.convertToScreen(view.convert(view.bounds, to: nil))
        let shown = !view.visibleRect.isEmpty
        return [
            "name": name, "frame": rect(frame), "visible": shown, "fully_visible": view.visibleRect.size == view.bounds.size,
            "window": window.windowNumber, "selected": false, "focused": window.firstResponder === view, "parts": [String: Any](),
        ]
    }

    // A frame in screen points from the top left of the main display, as the report and the accessibility tree have it.
    private func rect(_ frame: NSRect) -> [String: Double] {
        let height = NSScreen.screens.first?.frame.height ?? 0
        return ["x": frame.minX, "y": height - frame.maxY, "w": frame.width, "h": frame.height]
    }

    static func start() -> ConformancePad {
        let pad = ConformancePad()
        // After AppKit finishes launching, so its own handler for URLs never replaces this one.
        DispatchQueue.main.async {
            NSAppleEventManager.shared().setEventHandler(
                pad, andSelector: #selector(openURL(_:withReplyEvent:)), forEventClass: AEEventClass(kInternetEventClass),
                andEventID: AEEventID(kAEGetURL))
        }
        NSApp.setActivationPolicy(.regular)
        pad.installMenus()
        pad.window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        pad.startReporting()
        return pad
    }
}

// The scroll area's document grows downward from its top, so Item 1 shows first.
final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}
