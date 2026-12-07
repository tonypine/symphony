import AppKit

// An ordinary AppKit program that knows nothing of Symphony, as QA's appearance library meets it:
// it finishes launching and prints its effective appearance and whether DYLD_INSERT_LIBRARIES is
// still in its environment.
enum AppearanceProbe {
    static func run() -> Never {
        let app = NSApplication.shared
        app.finishLaunching()
        print("appearance=\(app.effectiveAppearance.name.rawValue)")
        print("inserted=\(getenv("DYLD_INSERT_LIBRARIES").map { String(cString: $0) } ?? "unset")")
        fflush(stdout)
        exit(0)
    }
}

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
