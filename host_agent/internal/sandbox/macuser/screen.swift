import AppKit
import CoreGraphics
import Foundation

// First, what covers the desktop: the lock screen, Setup Assistant or a system dialog over a quarter
// of the screen or more, or in front. A test finds nothing of the app under it: exit 3 says so.
let covering: Set<String> = ["loginwindow", "Setup Assistant", "SecurityAgent", "UserNotificationCenter", "CoreServicesUIAgent", "Software Update"]
let bounds = CGDisplayBounds(CGMainDisplayID())
let shown = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
for window in shown {
    guard let owner = window[kCGWindowOwnerName as String] as? String, covering.contains(owner),
          let frame = window[kCGWindowBounds as String] as? NSDictionary,
          let rect = CGRect(dictionaryRepresentation: frame) else { continue }
    let over = rect.intersection(bounds)
    if (window[kCGWindowAlpha as String] as? Double ?? 1) > 0, over.width * over.height >= bounds.width * bounds.height / 4 {
        print("the desktop is covered by \(owner)")
        exit(3)
    }
}
if let front = NSWorkspace.shared.frontmostApplication?.localizedName, covering.contains(front) {
    print("\(front) is in front of the desktop")
    exit(3)
}
if ProcessInfo.processInfo.environment["SYMPHONY_DESKTOP_CHECK_ONLY"] != nil { exit(0) }

// The Symphony app's window opens at 1440x900; the rest is the menu bar's and the window's shadow.
let enough = CGSize(width: 1600, height: 1000)
let wanted = CGSize(width: 2560, height: 1440)

let display = CGMainDisplayID()
let now = CGDisplayBounds(display).size
if now.width >= enough.width && now.height >= enough.height { exit(0) }

let options = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
let modes = (CGDisplayCopyAllDisplayModes(display, options) as? [CGDisplayMode] ?? [])
    .filter { CGFloat($0.width) >= enough.width && CGFloat($0.height) >= enough.height }
    .filter { CGFloat($0.width) <= wanted.width && CGFloat($0.height) <= wanted.height }
// The largest, at the most pixels a point.
guard let mode = modes.max(by: { ($0.width * $0.height, $0.pixelWidth) < ($1.width * $1.height, $1.pixelWidth) }) else {
    print("\(Int(now.width))x\(Int(now.height)), and the display offers no larger mode")
    exit(1)
}
// For the login session only: the display's saved setting stays as it is.
var change: CGDisplayConfigRef?
CGBeginDisplayConfiguration(&change)
CGConfigureDisplayWithDisplayMode(change, display, mode, nil)
let result = CGCompleteDisplayConfiguration(change, .forSession)
guard result == .success else {
    print("\(Int(now.width))x\(Int(now.height)), and macOS refused \(mode.width)x\(mode.height) (\(result.rawValue))")
    exit(1)
}
print("\(Int(now.width))x\(Int(now.height)) is now \(mode.width)x\(mode.height)")
