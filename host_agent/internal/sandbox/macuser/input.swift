// The input helper of a Watch window's "Control it yourself" (vmsession): the person's pointer and keys, one
// JSON object a line on its standard input, posted to the desktop it runs in as that desktop's user. Built
// once at the VM's setup (InputHelperApp), signed with the VM's own certificate and granted Accessibility, so
// macOS takes its events. A pointer's x and y are fractions of the main display, 0 to 1, as the window's
// picture shows it. With `--front-window` it only prints the id of the front app's window (what the Watch window's
// "App Window" shows, `screencapture -l`), and nothing when no app has one.
import CoreGraphics
import Foundation

if CommandLine.arguments.dropFirst().first == "--front-window" {
    let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    // The first ordinary window (layer 0) from the front, not the menu bar's nor the Dock's.
    if let front = windows.first(where: { ($0[kCGWindowLayer as String] as? Int) == 0 }), let id = front[kCGWindowNumber as String] as? Int {
        print(id)
    }
    exit(0)
}

let bounds = CGDisplayBounds(CGMainDisplayID())
let source = CGEventSource(stateID: .hidSystemState)
var pressed: CGMouseButton? = nil

func point(_ event: [String: Any]) -> CGPoint {
    let x = min(max(event["x"] as? Double ?? 0, 0), 1)
    let y = min(max(event["y"] as? Double ?? 0, 0), 1)
    return CGPoint(x: bounds.minX + x * bounds.width, y: bounds.minY + y * bounds.height)
}

func post(_ event: CGEvent?) { event?.post(tap: .cghidEventTap) }

func pointer(_ type: CGEventType, _ event: [String: Any], _ button: CGMouseButton) {
    let made = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point(event), mouseButton: button)
    if let clicks = event["clicks"] as? Int { made?.setIntegerValueField(.mouseEventClickState, value: Int64(clicks)) }
    post(made)
}

func flags(_ event: [String: Any]) -> CGEventFlags {
    var flags: CGEventFlags = []
    let names = event["modifiers"] as? [String] ?? []
    if names.contains("command") { flags.insert(.maskCommand) }
    if names.contains("shift") { flags.insert(.maskShift) }
    if names.contains("option") { flags.insert(.maskAlternate) }
    if names.contains("control") { flags.insert(.maskControl) }
    return flags
}

while let line = readLine() {
    guard let data = line.data(using: .utf8),
          let event = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let type = event["type"] as? String
    else { continue }
    let button: CGMouseButton = (event["button"] as? String) == "right" ? .right : .left
    switch type {
    case "move":
        if let held = pressed {
            pointer(held == .right ? .rightMouseDragged : .leftMouseDragged, event, held)
        } else {
            pointer(.mouseMoved, event, .left)
        }
    case "down":
        pressed = button
        pointer(button == .right ? .rightMouseDown : .leftMouseDown, event, button)
    case "up":
        pressed = nil
        pointer(button == .right ? .rightMouseUp : .leftMouseUp, event, button)
    case "scroll":
        post(CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                     wheel1: Int32(event["dy"] as? Double ?? 0), wheel2: Int32(event["dx"] as? Double ?? 0), wheel3: 0))
    case "key":
        let made = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(event["key_code"] as? Int ?? 0), keyDown: event["down"] as? Bool ?? true)
        made?.flags = flags(event)
        post(made)
    case "text":
        for character in (event["text"] as? String ?? "") {
            let units = Array(String(character).utf16)
            for down in [true, false] {
                let made = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down)
                made?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                post(made)
            }
        }
    default:
        continue
    }
}
