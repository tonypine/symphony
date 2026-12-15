import AppKit

// One window, one card, one button: clicking Greet greets. AppKit alone, so the fixture builds with
// no Swift macro (SwiftUI's @State is one, and a sandbox's build may not load macro plugins). The
// card is the UI library's (GreetingUI), which HelloGallery draws too.
final class Greeter: NSObject {
    let greeting = NSTextField(labelWithString: "")

    @objc func greet() { greeting.stringValue = GreetingCard.text(for: "greeted") }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let greeter = Greeter()
let card = GreetingCard.make(state: "waiting", label: greeter.greeting)
let button = NSButton(title: "Greet", target: greeter, action: #selector(Greeter.greet))
button.setAccessibilityIdentifier("greet")
let stack = NSStackView(views: [card, button])
stack.orientation = .vertical
stack.edgeInsets = NSEdgeInsets(top: 24, left: 24, bottom: 24, right: 24)
let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 180), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
window.title = "Hello"
window.contentView = stack
window.center()
window.makeKeyAndOrderFront(nil)
app.activate(ignoringOtherApps: true)
app.run()
