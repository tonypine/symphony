import AppKit

// One window, one button: clicking Greet sets the greeting. AppKit alone, so the fixture builds with
// no Swift macro (SwiftUI's @State is one, and a sandbox's build may not load macro plugins).
final class Greeter: NSObject {
    let greeting = NSTextField(labelWithString: "Not yet")

    @objc func greet() { greeting.stringValue = "Hello, world!" }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let greeter = Greeter()
greeter.greeting.setAccessibilityIdentifier("greeting")
let button = NSButton(title: "Greet", target: greeter, action: #selector(Greeter.greet))
button.setAccessibilityIdentifier("greet")
let stack = NSStackView(views: [greeter.greeting, button])
stack.orientation = .vertical
stack.edgeInsets = NSEdgeInsets(top: 40, left: 40, bottom: 40, right: 40)
let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 160), styleMask: [.titled, .closable], backing: .buffered, defer: false)
window.title = "Hello"
window.contentView = stack
window.center()
window.makeKeyAndOrderFront(nil)
app.activate(ignoringOtherApps: true)
app.run()
