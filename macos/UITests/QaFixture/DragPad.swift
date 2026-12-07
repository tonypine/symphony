import AppKit

// Counts the mouse events it gets and shows them in the label, with how far the pointer went
// from the press, in points on screen (x right, y down).
final class Pad: NSView {
    var label: NSTextField!
    var downs = 0
    var moves = 0
    var ups = 0
    var start = NSPoint.zero

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        downs += 1
        start = event.locationInWindow
        show(event)
    }

    override func mouseDragged(with event: NSEvent) {
        moves += 1
        show(event)
    }

    override func mouseUp(with event: NSEvent) {
        ups += 1
        show(event)
    }

    func show(_ event: NSEvent) {
        let point = event.locationInWindow
        let dx = Int((point.x - start.x).rounded())
        let dy = Int((start.y - point.y).rounded())
        label.stringValue = "Drag: down \(downs) moved \(moves) up \(ups) dx \(dx) dy \(dy)"
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.systemTeal.setFill()
        dirtyRect.fill()
    }
}

// A window with the pad and its label.
final class DragPad {
    let window: NSWindow

    init() {
        window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 480, height: 320), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "qa-drag-fixture"
        window.isReleasedWhenClosed = false

        let content = NSView(frame: NSRect(x: 0, y: 0, width: 480, height: 320))
        let label = NSTextField(labelWithString: "Drag: none")
        label.frame = NSRect(x: 20, y: 280, width: 440, height: 24)
        let pad = Pad(frame: NSRect(x: 20, y: 20, width: 440, height: 240))
        pad.label = label
        pad.setAccessibilityElement(true)
        pad.setAccessibilityRole(.group)
        pad.setAccessibilityLabel("Drag pad")
        content.addSubview(label)
        content.addSubview(pad)
        window.contentView = content
    }

    static func start() -> DragPad {
        let pad = DragPad()
        NSApp.setActivationPolicy(.regular)
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            pad.window.makeKeyAndOrderFront(nil)
        }
        return pad
    }
}
