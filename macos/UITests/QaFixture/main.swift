import AppKit

// The window tests' host app. Its launch argument picks what it shows:
//
//   -QaFixturePad scroll   a ScrollView that loads pages at its end, and a List (QaScrollTests)
//   -QaFixturePad key      the Director's menus and a SwiftUI pane of controls (QaKeyTests)
//   -QaFixturePad drag     a pad that counts the mouse events it gets (QaDragTests)
//   --appearance-probe     finishes launching, prints its appearance and whether
//                          DYLD_INSERT_LIBRARIES is still set, and exits (QaAppearanceTests)
//
// Each pad is the fixture the Python test it replaces built, unchanged.

if CommandLine.arguments.contains("--appearance-probe") {
    AppearanceProbe.run()
}

let app = NSApplication.shared
let pad: AnyObject?
switch UserDefaults.standard.string(forKey: "QaFixturePad") {
case "scroll": pad = ScrollPad.start()
case "key": pad = KeyPad.start()
case "drag": pad = DragPad.start()
default: pad = IdlePad.start()
}
withExtendedLifetime(pad) { app.run() }
