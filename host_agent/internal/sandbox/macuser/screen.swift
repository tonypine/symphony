import CoreGraphics
import Foundation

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
