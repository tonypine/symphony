import AppKit
import SwiftUI

struct ScrollFixture: View {
    var body: some View {
        List(1...200, id: \.self) { row in Text("List row \(row)") }.frame(width: 300, height: 400)
    }
}

// A window with a List of 200 rows.
final class ScrollPad {
    let window: NSWindow

    init() {
        window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 300, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "qa-scroll-fixture"
        window.contentView = NSHostingView(rootView: ScrollFixture())
    }

    static func start() -> ScrollPad {
        let pad = ScrollPad()
        NSApp.setActivationPolicy(.regular)
        pad.window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        return pad
    }
}
