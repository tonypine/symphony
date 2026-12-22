import AppKit

// The app a new VM's check opens: one window, all of it a button, magenta until it is clicked and green after.
final class Delegate: NSObject, NSApplicationDelegate {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
    let button = NSButton(title: "Click", target: nil, action: nil)

    func applicationDidFinishLaunching(_: Notification) {
        button.target = self
        button.action = #selector(clicked)
        button.isBordered = false
        button.wantsLayer = true
        button.layer?.backgroundColor = NSColor(srgbRed: 1, green: 0, blue: 1, alpha: 1).cgColor
        button.setAccessibilityIdentifier("vm-check")
        window.title = "Symphony"
        window.contentView = button
        window.level = .floating
        // The very middle: that is where the check looks for its colour.
        let screen = NSScreen.main?.frame ?? .zero
        window.setFrameOrigin(NSPoint(x: screen.midX - window.frame.width / 2, y: screen.midY - window.frame.height / 2))
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func clicked() {
        button.layer?.backgroundColor = NSColor(srgbRed: 0, green: 1, blue: 0, alpha: 1).cgColor
    }
}

let delegate = Delegate()
NSApplication.shared.delegate = delegate
NSApplication.shared.setActivationPolicy(.regular)
NSApplication.shared.run()
