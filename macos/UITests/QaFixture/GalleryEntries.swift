import AppKit

// The fixture as a component gallery, the contract a Symphony gallery keeps (SymphonyGallery's
// GalleryLaunch): `--entries` prints the entries as JSON and exits; `--open <component> --variation
// <state> --appearance light|dark` opens one entry, which the conformance pad names, in that appearance; `--shot <component> --variation <state>
// [--width <points>] [--appearance light|dark] --out <folder>` draws one entry with no window into
// <folder>/<component>-<state>-<appearance>.png and exits, failing on an entry it does not have.
enum GalleryEntries {
    struct Opened {
        let component: String
        let state: String
        let appearance: NSAppearance?
    }

    static let entries: [[String: Any]] = [
        ["id": "Button", "title": "Button", "kind": "component", "variations": ["default", "pressed"], "follow_width": false, "files": [String]()],
        ["id": "Field", "title": "Field", "kind": "component", "variations": ["empty", "filled"], "follow_width": true, "files": [String]()],
    ]

    static func printEntries() -> Never {
        let listed: [String: Any] = ["entries": entries, "widths": [320, 640]]
        let data = (try? JSONSerialization.data(withJSONObject: listed, options: [.sortedKeys])) ?? Data("{}".utf8)
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data("\n".utf8))
        exit(0)
    }

    static func drawShot(_ arguments: [String] = CommandLine.arguments) -> Never {
        func value(after flag: String) -> String? {
            guard let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1) else { return nil }
            return arguments[index + 1]
        }
        guard let component = value(after: "--shot"), let out = value(after: "--out") else { fail("--shot needs a component and --out") }
        let state = value(after: "--variation") ?? "default"
        guard let entry = entries.first(where: { $0["id"] as? String == component }), (entry["variations"] as? [String] ?? []).contains(state) else {
            fail("no entry \(component) in \(state)")
        }
        let width = value(after: "--width").flatMap(Double.init) ?? 320
        let appearanceName = value(after: "--appearance") ?? "light"
        _ = NSApplication.shared
        let view = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 80))
        view.appearance = NSAppearance(named: appearanceName == "dark" ? .darkAqua : .aqua)
        view.wantsLayer = true
        let label = NSTextField(labelWithString: "\(component) \(state)")
        label.frame = NSRect(x: 16, y: 30, width: width - 32, height: 20)
        view.addSubview(label)
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { fail("no bitmap") }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else { fail("no PNG") }
        let file = URL(fileURLWithPath: out).appendingPathComponent("\(component)-\(state)-\(appearanceName).png")
        do {
            try FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
            try png.write(to: file)
        } catch {
            fail("\(error)")
        }
        exit(0)
    }

    private static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data("\(message)\n".utf8))
        exit(1)
    }

    // The entry the launch arguments open, or nil.
    static func opened(_ arguments: [String] = CommandLine.arguments) -> Opened? {
        func value(after flag: String) -> String? {
            guard let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1) else { return nil }
            return arguments[index + 1]
        }
        guard let component = value(after: "--open") else { return nil }
        return Opened(
            component: component, state: value(after: "--variation") ?? "default",
            appearance: value(after: "--appearance").flatMap { NSAppearance(named: $0 == "dark" ? .darkAqua : .aqua) }
        )
    }
}
