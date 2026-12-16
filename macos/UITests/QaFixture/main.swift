import AppKit

// The end-to-end tests' host app. Its launch argument picks what it shows:
//
//   -QaFixturePad scroll   a ScrollView that loads pages at its end, and a List (the scroll window checks)
//   -QaFixturePad key      the Director's menus and a SwiftUI pane of controls (the key window checks);
//                          -QaFixtureLongPane deep, crowd or none keeps one or none of its
//                          second window's long panes (KeyPad)
//   -QaFixturePad drag     a pad that counts the mouse events it gets (the drag window checks)
//   -QaFixturePad conformance  the UI adapters' conformance app (ConformancePad, adapters/macos-appium)
//   --entries              prints the gallery's entries as JSON and exits (GalleryEntries)
//   --open <c> --variation <s> --appearance <a>  the conformance pad, naming the gallery entry it opens
//   --shot-list <file>     draws the gallery entries the file lists with no window and exits
//
// Each pad but the conformance one is the fixture the Python test it replaces built, unchanged.

if CommandLine.arguments.contains("--entries") {
    GalleryEntries.printEntries()
}
if CommandLine.arguments.contains("--shot-list") {
    GalleryEntries.drawList()
}

let app = NSApplication.shared
let pad: AnyObject?
let entry = GalleryEntries.opened()
if let appearance = entry?.appearance { app.appearance = appearance }
switch entry == nil ? UserDefaults.standard.string(forKey: "QaFixturePad") : "conformance" {
case "scroll": pad = ScrollPad.start()
case "key": pad = KeyPad.start()
case "drag": pad = DragPad.start()
case "conformance": pad = ConformancePad.start(entry: entry)
default: pad = IdlePad.start()
}
withExtendedLifetime(pad) { app.run() }
