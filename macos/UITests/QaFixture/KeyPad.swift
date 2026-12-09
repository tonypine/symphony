import AppKit
import SwiftUI

// The Director's menus and kind of controls: it starts as a status-bar app (accessory), opens its
// window and turns into a regular app, as the Director does. Its main menu holds Settings… (⌘,),
// View › Inbox (⌘1) and Back (⌘[), and Window › Close (⌘W); a label in the window shows the last
// View command. The window also holds a SwiftUI pane, as the Director's pages are: a button, a list,
// a link inside text and a button that opens a popover, with a label naming the last thing clicked.
// A second window holds 1800 lines before a button whose title flips on a click, and a crowd of
// 1800 flat lines before another. `-QaFixtureLongPane deep`, `crowd` or `none` keeps only that part
// of the second window (none: no second window); without it the window holds both. Every element
// in the app makes each of WebDriverAgentMac's reads slower, so the conformance suite starts the
// key pad with none and the deep fold and the crowd on pads of their own.

// What the pane shows.
final class PaneState: ObservableObject {
    @Published var last = "nothing"
    @Published var row: String?
    @Published var showing = false
}

// The Director's kind of controls, each naming itself in the label when it takes a click.
struct ClickPane: View {
    @ObservedObject var state: PaneState

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Clicked: \(state.last)")
            HStack {
                Button("Count") { state.last = "Count" }
                Button("Details") { state.showing = true }
                    .popover(isPresented: $state.showing, arrowEdge: .trailing) {
                        Text("Popover open")
                            .padding(20)
                            .onAppear { state.last = "Popover" }
                    }
                    // The popover closing is read from its binding, which a click outside always
                    // clears. Its content's `onDisappear` is not called on every macOS 26 release
                    // (26.6 keeps the closed popover's window, off screen).
                    .onChange(of: state.showing) { _, showing in if !showing { state.last = "Closed" } }
            }
            List(["Alpha", "Beta"], id: \.self, selection: $state.row) { Text("Row \($0)") }
                .frame(width: 240, height: 70)
                .onChange(of: state.row) { _, value in if let value { state.last = "Row \(value)" } }
            Text(try! AttributedString(markdown: "[the report](qa://report)"))
                .environment(\.openURL, OpenURLAction { url in
                    state.last = "Link \(url.host ?? "")"
                    return .handled
                })
        }
        .padding(8)
        .frame(width: 300, alignment: .leading)
    }
}

// A long page's fold: a button whose title flips on a click, after more lines than the
// driver's window-wide change check reads, as a run's fold header sits on a 500-event
// timeline (TP-1513). The lines are stacked on one point, so the window stays small. They
// come in sections, as a timeline's events hold their own lines: 1800 siblings in one
// element are no page's shape, and XCTest's snapshot keeps only 1000 children of one.
//
// Beside them, the crowd (`crowd`): 1800 flat lines in one group of their own, beside a button
// Collapse crowd that reads Expand crowd once clicked. The conformance suite's crowd case finds
// that button within `crowd` through the platform's own query: the lines are children of their
// group, not the button's siblings, so the button is not past XCTest's 1000 children of one.
final class DeepState: ObservableObject {
    @Published var folded = false
    @Published var crowdFolded = false
}

// Which parts of the second window the pad shows, from `-QaFixtureLongPane`.
struct LongPane {
    let deep: Bool
    let crowd: Bool

    static func fromLaunchArguments() -> LongPane {
        switch UserDefaults.standard.string(forKey: "QaFixtureLongPane") {
        case "deep": return LongPane(deep: true, crowd: false)
        case "crowd": return LongPane(deep: false, crowd: true)
        case "none": return LongPane(deep: false, crowd: false)
        default: return LongPane(deep: true, crowd: true)
        }
    }
}

struct DeepPane: View {
    @ObservedObject var state: DeepState
    let parts: LongPane

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if parts.deep { deepLines }
            if parts.crowd { crowd }
        }
        .padding(8)
        .frame(width: 200, alignment: .leading)
    }

    @ViewBuilder var deepLines: some View {
        ZStack {
            ForEach(0..<60, id: \.self) { section in
                ZStack {
                    ForEach(0..<30, id: \.self) { line in
                        Text("Line \(section * 30 + line)").font(.system(size: 1)).frame(width: 1, height: 1)
                    }
                }
                .accessibilityElement(children: .contain)
            }
        }
        .frame(width: 2, height: 2)
        Button(state.folded ? "Expand deep" : "Collapse deep") { state.folded.toggle() }
    }

    var crowd: some View {
        VStack(alignment: .leading, spacing: 4) {
            ZStack {
                ForEach(0..<1800, id: \.self) { line in
                    Text("Line \(line)").font(.system(size: 1)).frame(width: 1, height: 1)
                }
            }
            .frame(width: 2, height: 2)
            .accessibilityElement(children: .contain)
            Button(state.crowdFolded ? "Expand crowd" : "Collapse crowd") { state.crowdFolded.toggle() }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("crowd")
    }
}

final class KeyPad: NSObject, NSWindowDelegate {
    let status = NSTextField(labelWithString: "Shown: Home")
    let field = NSTextField(string: "")
    var window: NSWindow!
    var deep: NSWindow?
    var settings: NSWindow?

    func show(_ page: String) { status.stringValue = "Shown: \(page)" }
    @objc func back(_ sender: Any?) { show("Back") }
    @objc func inbox(_ sender: Any?) { show("Inbox") }

    @objc func openSettings(_ sender: Any?) {
        if settings == nil {
            let panel = NSWindow(contentRect: NSRect(x: 260, y: 260, width: 320, height: 160), styleMask: [.titled, .closable], backing: .buffered, defer: false)
            panel.title = "qa-key-settings"
            panel.isReleasedWhenClosed = false
            panel.contentView = NSTextField(labelWithString: "Settings")
            settings = panel
        }
        settings?.makeKeyAndOrderFront(nil)
    }

    func install() {
        let app = NSMenu(title: "Fixture")
        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(openSettings(_:)), keyEquivalent: ",")
        settingsItem.target = self
        app.addItem(settingsItem)
        app.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let view = NSMenu(title: "View")
        let inboxItem = NSMenuItem(title: "Inbox", action: #selector(inbox(_:)), keyEquivalent: "1")
        inboxItem.target = self
        view.addItem(inboxItem)
        let backItem = NSMenuItem(title: "Back", action: #selector(back(_:)), keyEquivalent: "[")
        backItem.target = self
        view.addItem(backItem)

        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")

        let main = NSMenu()
        for menu in [app, view, windowMenu] {
            let item = NSMenuItem(title: menu.title, action: nil, keyEquivalent: "")
            item.submenu = menu
            main.addItem(item)
        }
        NSApp.mainMenu = main
        NSApp.windowsMenu = windowMenu
    }

    func open() {
        window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 480, height: 400), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "qa-key-fixture"
        window.isReleasedWhenClosed = false
        let stack = NSStackView(views: [status, field, NSHostingView(rootView: ClickPane(state: PaneState()))])
        stack.orientation = .vertical
        window.contentView = stack
        let parts = LongPane.fromLaunchArguments()
        if parts.deep || parts.crowd {
            let pane = NSWindow(contentRect: NSRect(x: 720, y: 200, width: 220, height: 160), styleMask: [.titled], backing: .buffered, defer: false)
            pane.title = "qa-key-deep"
            pane.isReleasedWhenClosed = false
            pane.contentView = NSHostingView(rootView: DeepPane(state: DeepState(), parts: parts))
            pane.orderFront(nil)
            deep = pane
        }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(field)
    }

    static func start() -> KeyPad {
        let pad = KeyPad()
        NSApp.setActivationPolicy(.accessory)
        pad.install()
        DispatchQueue.main.async { pad.open() }
        return pad
    }
}
