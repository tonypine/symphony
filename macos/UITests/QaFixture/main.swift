import AppKit

// The window tests' host app. Its launch argument picks what it shows:
//
//   -QaFixturePad scroll   a ScrollView that loads pages at its end, and a List (QaScrollTests)
//   -QaFixturePad key      the Director's menus and a SwiftUI pane of controls (QaKeyTests);
//                          -QaFixtureLongPane deep, crowd or none keeps one or none of its
//                          second window's long panes (KeyPad)
//   -QaFixturePad drag     a pad that counts the mouse events it gets (QaDragTests)
//   -QaFixturePad conformance  the UI adapters' conformance app (ConformancePad, adapters/macos-appium)
//   --entries              prints the gallery's entries as JSON and exits (GalleryEntries)
//   --open <c> --variation <s>  the conformance pad, naming the gallery entry it opens
//   --shot <c> --variation <s> --out <folder>  draws the gallery entry with no window and exits
//   --appearance-probe     finishes launching, prints its appearance and whether
//                          DYLD_INSERT_LIBRARIES is still set, and exits (QaAppearanceTests)
//
// Each pad but the conformance one is the fixture the Python test it replaces built, unchanged.

if CommandLine.arguments.contains("--appearance-probe") {
    AppearanceProbe.run()
}
if CommandLine.arguments.contains("--entries") {
    GalleryEntries.printEntries()
}
if CommandLine.arguments.contains("--shot") {
    GalleryEntries.drawShot()
}

let app = NSApplication.shared
let pad: AnyObject?
let entry = GalleryEntries.opened()
switch entry == nil ? UserDefaults.standard.string(forKey: "QaFixturePad") : "conformance" {
case "scroll": pad = ScrollPad.start()
case "key": pad = KeyPad.start()
case "drag": pad = DragPad.start()
case "conformance": pad = ConformancePad.start(entry: entry)
default: pad = IdlePad.start()
}
withExtendedLifetime(pad) { app.run() }
