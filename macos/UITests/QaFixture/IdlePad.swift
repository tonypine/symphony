import AppKit

// What the host shows with no pad asked for.
final class IdlePad {
    let window: NSWindow

    init() {
        window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 320, height: 120), styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "qa-fixture"
        window.contentView = NSTextField(labelWithString: "No pad: launch with -QaFixturePad scroll, key or drag")
    }

    static func start() -> IdlePad {
        let pad = IdlePad()
        NSApp.setActivationPolicy(.regular)
        pad.window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        return pad
    }
}
