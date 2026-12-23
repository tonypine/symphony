import AppKit
import CoreGraphics
import Foundation

// First, what covers the desktop: the lock screen, Setup Assistant or a system dialog over a quarter
// of the screen or more, or in front. A test finds nothing of the app under it: exit 3 says so.
let covering: Set<String> = ["loginwindow", "Setup Assistant", "SecurityAgent", "UserNotificationCenter", "CoreServicesUIAgent", "Software Update"]
let bounds = CGDisplayBounds(CGMainDisplayID())
let shown = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
// A question macOS asks in a dialog of its own, of any size (UserNotificationCenter): nothing else covering
// the desktop, exit 5 says it, and the agent takes it down (screen.go).
var question = false
for window in shown {
    guard let owner = window[kCGWindowOwnerName as String] as? String, covering.contains(owner),
          let frame = window[kCGWindowBounds as String] as? NSDictionary,
          let rect = CGRect(dictionaryRepresentation: frame) else { continue }
    if owner == "UserNotificationCenter", (window[kCGWindowAlpha as String] as? Double ?? 1) > 0 {
        question = true
        continue
    }
    let over = rect.intersection(bounds)
    if (window[kCGWindowAlpha as String] as? Double ?? 1) > 0, over.width * over.height >= bounds.width * bounds.height / 4 {
        print("the desktop is covered by \(owner)")
        exit(3)
    }
}
if let front = NSWorkspace.shared.frontmostApplication?.localizedName, covering.contains(front) {
    if front == "UserNotificationCenter" {
        question = true
    } else {
        print("\(front) is in front of the desktop")
        exit(3)
    }
}
if question {
    print("macOS asks a question over the desktop")
    exit(5)
}
if ProcessInfo.processInfo.environment["SYMPHONY_DESKTOP_CHECK_ONLY"] != nil { exit(0) }

// Then its size: an app is tested, and its pictures taken, at any window size up to it.
let wanted = CGSize(width: 2560, height: 1440)
if bounds.width < wanted.width || bounds.height < wanted.height {
    print("\(Int(bounds.width))x\(Int(bounds.height)), smaller than \(Int(wanted.width))x\(Int(wanted.height)): recreate the host's VM")
    exit(4)
}
