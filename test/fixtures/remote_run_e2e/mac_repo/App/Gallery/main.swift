import AppKit

// HelloGallery, the catalog of the UI library (GreetingUI): one entry, the greeting card, in each of
// its states. As a QA pass's instrument (the manifest's catalog) it answers three ways:
//   HelloGallery --entries                         its entries as JSON (entries[].id, .variations)
//   HelloGallery --shot <entry> --variation <state> --width <pt> --appearance <light|dark> --out <dir>
//                                                  draws the entry with no window into <dir>/<entry>-<state>.png
//   HelloGallery [--open <entry> --variation <state>]  a window showing the entry (every state by default)
let entry = "greeting-card"

func value(_ flag: String, in arguments: [String]) -> String? {
    guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
    return arguments[index + 1]
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
    exit(1)
}

func shot(state: String, width: CGFloat, appearance: String, out: String) {
    guard GreetingCard.states.contains(state) else { fail("no state \(state) of \(entry)") }
    let card = GreetingCard.make(state: state)
    card.appearance = NSAppearance(named: appearance == "dark" ? .darkAqua : .aqua)
    card.frame = NSRect(x: 0, y: 0, width: width, height: max(card.fittingSize.height, 60))
    card.layoutSubtreeIfNeeded()
    guard let picture = card.bitmapImageRepForCachingDisplay(in: card.bounds) else { fail("could not draw \(entry)/\(state)") }
    card.appearance!.performAsCurrentDrawingAppearance {
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: picture)
        NSColor.windowBackgroundColor.setFill()
        card.bounds.fill()
        NSGraphicsContext.restoreGraphicsState()
        card.cacheDisplay(in: card.bounds, to: picture)
    }
    guard let png = picture.representation(using: .png, properties: [:]) else { fail("could not encode \(entry)/\(state)") }
    let file = URL(fileURLWithPath: out).appendingPathComponent("\(entry)-\(state).png")
    do { try png.write(to: file) } catch { fail("could not write \(file.path): \(error)") }
}

let arguments = CommandLine.arguments
let app = NSApplication.shared

if arguments.contains("--entries") {
    let listed: [String: Any] = ["entries": [["id": entry, "variations": GreetingCard.states]]]
    FileHandle.standardOutput.write(try! JSONSerialization.data(withJSONObject: listed))
    exit(0)
}

if let shotEntry = value("--shot", in: arguments) {
    guard shotEntry == entry else { fail("no entry \(shotEntry): the gallery lists \(entry)") }
    guard let out = value("--out", in: arguments) else { fail("--shot needs --out <dir>") }
    let width = CGFloat(Double(value("--width", in: arguments) ?? "") ?? 320)
    shot(state: value("--variation", in: arguments) ?? GreetingCard.states[0], width: width, appearance: value("--appearance", in: arguments) ?? "light", out: out)
    exit(0)
}

app.setActivationPolicy(.regular)
let opened = value("--open", in: arguments)
if let opened, opened != entry { fail("no entry \(opened): the gallery lists \(entry)") }
let states = value("--variation", in: arguments).map { [$0] } ?? GreetingCard.states
let stack = NSStackView(views: states.map { GreetingCard.make(state: $0) })
stack.orientation = .vertical
stack.edgeInsets = NSEdgeInsets(top: 24, left: 24, bottom: 24, right: 24)
let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 240), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
window.title = "Hello Gallery"
window.contentView = stack
window.center()
window.makeKeyAndOrderFront(nil)
app.activate(ignoringOtherApps: true)
app.run()
