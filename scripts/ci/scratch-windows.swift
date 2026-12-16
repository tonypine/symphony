import AppKit
// Every 200 ms, the windows on the screen of the app and its Gallery, printed when they change.
setvbuf(stdout, nil, _IOLBF, 0)
var last = ""
while true {
    let all = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
    let ours = all.compactMap { window -> String? in
        guard let owner = window[kCGWindowOwnerName as String] as? String, owner.contains("Symphony") else { return nil }
        let bounds = window[kCGWindowBounds as String] as? [String: Double] ?? [:]
        return "\(owner)#\(window[kCGWindowOwnerPID as String] ?? 0) layer \(window[kCGWindowLayer as String] ?? 0) \(Int(bounds["Width"] ?? 0))x\(Int(bounds["Height"] ?? 0))"
    }.sorted().joined(separator: "; ")
    if ours != last { print(ISO8601DateFormatter().string(from: Date()), ours.isEmpty ? "none" : ours); last = ours }
    usleep(200_000)
}
