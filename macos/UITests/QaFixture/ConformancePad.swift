import AppKit

// The UI adapters' conformance app on a Mac (test/support/ui_adapter_conformance.exs, the fixture app every adapter's
// suite drives), for macos-appium. At `qa-fixture://home`: a button Save (test id `save`, with a context menu) that
// sets the status text (`status`) from Ready to Saved, a Name field (`name`), a list of 30 items (`items`) taller than
// its scroll area, and a button (`hang`) that blocks the app for three seconds. Beside it, a
// button (`rebuild`) the app builds again at each click, reading how many times it did (Rebuilt 0), as a SwiftUI list
// does with a row; a segmented control (`density`), a slider (`volume`, at 4 of 10) and a stepper (`count`, at 2);
// a pop-up button (`options`) whose menu holds Small and Large, the one picked
// read in `status`; a checkbox (`agree`) the element report does not hold; and a button (`ask`) that asks in a
// modal alert (OK, Cancel). At `qa-fixture://other`: another view.
// A status-bar item (`qa-status-item`) and a main menu stand in for the menu bar, the window is resizable, and with
// SYMPHONY_BAR_QA_ROOT set the app writes its element report (`<root>/elements/<pid>.json`, version 1, the shape
// SymphonyBarCore's QAElementReport has), as a QA-mode Symphony app does, and logs its API requests there as
// SymphonyBarCore's APIFixtures does: a read of GET /api/items at launch (api-reads.jsonl) and a POST /api/items at
// each Save (api-requests.jsonl). A text (`appearance`) reads the app's effective appearance, the
// AppleInterfaceStyle its launch arguments gave, or none, and the system's own appearance (Dark or Light, read from
// the global domain, past any argument), with the app's process, and is written again when the effective one changes as
// the app runs. A text (`version`) reads the bundle's version and build, a button
// (`check-update`) runs the fixture's updater (FixtureUpdater) and a text (`update-status`) reads what it did.
// The report's state says the view open (`page`) and the status text. With the same folder set the app also opens the view
// `<root>/open.json` names ({id, view}), each time the file is replaced, and answers in `open.json.shown` once its
// report says so, as a QA-mode Symphony app does (target.qa_root.open_request).
// A text (`catalog-entry`) names the gallery entry last asked for (`--follow <file>`, GalleryEntries), or none.
final class ConformancePad: NSObject {
    let window: NSWindow
    let status = NSTextField(labelWithString: "Ready")
    let name = NSTextField(string: "")
    let save = NSButton(title: "Save", target: nil, action: nil)
    let hang = NSButton(title: "Hang", target: nil, action: nil)
    var rebuild = NSButton(title: "Rebuilt 0", target: nil, action: nil)
    var rebuilds = 0
    let options = NSPopUpButton(frame: .zero, pullsDown: false)
    let density = NSSegmentedControl(labels: ["Regular", "Compact"], trackingMode: .selectOne, target: nil, action: nil)
    let volume = NSSlider(value: 4, minValue: 0, maxValue: 10, target: nil, action: nil)
    let count = NSStepper()
    let ask = NSButton(title: "Ask", target: nil, action: nil)
    let agree = NSButton(checkboxWithTitle: "Agree", target: nil, action: nil)
    let items = NSScrollView()
    let appearance = NSTextField(labelWithString: "")
    let version = NSTextField(labelWithString: "version \(FixtureUpdater.ownVersion) build \(FixtureUpdater.ownBuild)")
    let checkUpdate = NSButton(title: "Check for updates", target: nil, action: nil)
    let updateStatus = NSTextField(labelWithString: "Update: idle")
    var updater: FixtureUpdater?
    let catalogEntry = NSTextField(labelWithString: "catalog entry: none")
    var home: NSView!
    var other: NSView!
    var statusItem: NSStatusItem?
    var reportTimer: Timer?
    var reportFile: URL?
    var openRequests: DispatchSourceFileSystemObject?
    var appearanceChanges: NSKeyValueObservation?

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
        prepareRebuild()
        options.addItems(withTitles: ["Small", "Large"])
        options.target = self
        options.action = #selector(picked(_:))
        options.setAccessibilityIdentifier("options")
        density.selectedSegment = 0
        density.setAccessibilityIdentifier("density")
        volume.setAccessibilityIdentifier("volume")
        volume.widthAnchor.constraint(equalToConstant: 80).isActive = true
        count.integerValue = 2
        count.setAccessibilityIdentifier("count")
        ask.target = self
        ask.action = #selector(asked(_:))
        ask.setAccessibilityIdentifier("ask")

        agree.setAccessibilityIdentifier("agree")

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

        appearance.setAccessibilityIdentifier("appearance")
        catalogEntry.setAccessibilityIdentifier("catalog-entry")
        version.setAccessibilityIdentifier("version")
        checkUpdate.target = self
        checkUpdate.action = #selector(checkForUpdates(_:))
        checkUpdate.setAccessibilityIdentifier("check-update")
        updateStatus.setAccessibilityIdentifier("update-status")
        updater = FixtureUpdater { [weak self] text in self?.updateStatus.stringValue = text }

        let view = NSStackView(views: [save, status, name, NSStackView(views: [hang, rebuild, options, ask]), NSStackView(views: [density, volume, count, agree]), items, appearance, version, checkUpdate, updateStatus, catalogEntry])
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

    @objc func checkForUpdates(_ sender: Any?) { updater?.check() }

    @objc func saved(_ sender: Any?) {
        status.stringValue = "Saved"
        logRequest("api-requests.jsonl", ["method": "POST", "path": "/api/items", "body": ["name": name.stringValue]])
    }

    // MARK: - The API requests and the appearance

    // One line of a request log under SYMPHONY_BAR_QA_ROOT, as APIFixtures writes it.
    private func logRequest(_ log: String, _ request: [String: Any]) {
        guard let root = ProcessInfo.processInfo.environment["SYMPHONY_BAR_QA_ROOT"], !root.isEmpty else { return }
        var line = request
        line["at"] = ISO8601DateFormatter().string(from: Date())
        guard var data = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys]) else { return }
        data.append(0x0A)
        let file = URL(fileURLWithPath: root).appendingPathComponent(log)
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let handle = try? FileHandle(forWritingTo: file) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: file)
        }
    }

    private func showAppearance() {
        let arguments = CommandLine.arguments
        let given = arguments.firstIndex(of: "-AppleInterfaceStyle").flatMap { index in
            arguments.indices.contains(index + 1) ? arguments[index + 1] : nil
        }
        // The global domain's value, which a launch argument does not reach: the system's own appearance.
        CFPreferencesSynchronize(kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        let system = CFPreferencesCopyValue("AppleInterfaceStyle" as CFString, kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? String
        appearance.stringValue = "appearance=\(NSApp.effectiveAppearance.name.rawValue) argument=\(given ?? "none") system=\(system == "Dark" ? "Dark" : "Light") process=\(getpid())"
    }

    // Blocks the main thread longer than the suite's two-second bound, as a hung app does.
    @objc func hung(_ sender: Any?) { Thread.sleep(forTimeInterval: 3) }

    private func prepareRebuild() {
        rebuild.target = self
        rebuild.action = #selector(rebuilt(_:))
        rebuild.setAccessibilityIdentifier("rebuild")
    }

    // Puts a new button in the old one's place, with its identifier.
    @objc func rebuilt(_ sender: Any?) {
        guard let row = rebuild.superview as? NSStackView, let place = row.arrangedSubviews.firstIndex(of: rebuild) else { return }
        rebuild.removeFromSuperview()
        rebuilds += 1
        rebuild = NSButton(title: "Rebuilt \(rebuilds)", target: nil, action: nil)
        prepareRebuild()
        row.insertArrangedSubview(rebuild, at: place)
    }

    @objc func picked(_ sender: Any?) { status.stringValue = options.titleOfSelectedItem ?? "" }

    @objc func asked(_ sender: Any?) {
        let alert = NSAlert()
        alert.messageText = "Go on?"
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        alert.runModal()
    }

    // `qa-fixture://<view>`, the views an adapter opens with ui_open.
    @objc func openURL(_ event: NSAppleEventDescriptor, withReplyEvent reply: NSAppleEventDescriptor) {
        guard let text = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue, let url = URL(string: text) else { return }
        show(url.host == "other" ? other : home)
    }

    private func show(_ view: NSView) {
        window.contentView = view
        window.makeKeyAndOrderFront(nil)
    }

    // MARK: - The open requests

    private struct OpenRequest: Decodable { let id: Int; let view: String? }

    private func followOpenRequests() {
        guard let root = ProcessInfo.processInfo.environment["SYMPHONY_BAR_QA_ROOT"], !root.isEmpty else { return }
        let file = URL(fileURLWithPath: root).appendingPathComponent("open.json")
        let folder = open(root, O_EVTONLY)
        guard folder >= 0 else { return }
        let changes = DispatchSource.makeFileSystemObjectSource(fileDescriptor: folder, eventMask: .write, queue: .main)
        changes.setEventHandler { [weak self] in self?.answerOpenRequest(in: file) }
        changes.resume()
        openRequests = changes
        answerOpenRequest(in: file)
    }

    private func answerOpenRequest(in file: URL) {
        let taken = file.path + ".taken"
        guard rename(file.path, taken) == 0, let data = FileManager.default.contents(atPath: taken),
            let request = try? JSONDecoder().decode(OpenRequest.self, from: data)
        else { return }
        var answer: [String: Any] = ["id": request.id, "shown": true]
        switch request.view {
        case "home": show(home)
        case "other": show(other)
        default: answer = ["id": request.id, "not_found": "no view is named \(request.view ?? "none")"]
        }
        window.displayIfNeeded()
        if let reportFile { writeReport(to: reportFile) }
        try? JSONSerialization.data(withJSONObject: answer).write(to: URL(fileURLWithPath: file.path + ".shown"), options: .atomic)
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
        reportFile = file
        let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in self?.writeReport(to: file) }
        // In every mode: a modal alert runs the loop in its own.
        RunLoop.main.add(timer, forMode: .common)
        reportTimer = timer
        writeReport(to: file)
    }

    private func writeReport(to file: URL) {
        let named: [(String, NSView)] = [("save", save), ("status", status), ("name", name), ("hang", hang), ("items", items)]
        let elements = named.compactMap { name, view in element(name, view) }
        let report: [String: Any] = [
            "version": 1, "at": ISO8601DateFormatter().string(from: Date()), "pid": Int(getpid()),
            "windows": [["number": window.windowNumber, "title": window.title, "frame": rect(window.frame), "key": window.isKeyWindow]],
            "state": ["page": window.contentView === other ? "other" : "home", "status": status.stringValue, "value": name.stringValue, "selected": [String](), "focused": [String]()],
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
        pad.followOpenRequests()
        pad.showAppearance()
        pad.appearanceChanges = NSApp.observe(\.effectiveAppearance) { [weak pad] _, _ in
            DispatchQueue.main.async { pad?.showAppearance() }
        }
        DispatchQueue.main.async { pad.showAppearance() }
        GalleryEntries.follow { [weak pad] entry in
            pad?.catalogEntry.stringValue = "catalog entry: \(entry)"
            pad?.window.contentView = pad?.home
            pad?.showAppearance()
        }
        pad.logRequest("api-reads.jsonl", ["method": "GET", "path": "/api/items", "status": 200])
        return pad
    }
}

// The scroll area's document grows downward from its top, so Item 1 shows first.
final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}
