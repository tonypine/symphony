import AppKit

// The fixture as a component gallery, the contract a Symphony gallery keeps (SymphonyGallery's
// GalleryLaunch): `--entries` prints the entries as JSON and exits; `--open <component> --variation
// <state> --appearance light|dark` opens one entry, which the conformance pad names, in that appearance;
// `--shot-list <file>` draws the entries the file lists with no window, each into its own folder's
// <component>-<state>-<appearance>.png, answers a line of JSON for each, and exits.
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

    private struct ListedPicture: Decodable {
        let component, state, appearance, out: String
        let width: Double
    }

    static func drawList(_ arguments: [String] = CommandLine.arguments) -> Never {
        guard let flag = arguments.firstIndex(of: "--shot-list"), arguments.indices.contains(flag + 1) else { fail("--shot-list needs a file") }
        let listed: [ListedPicture]
        do {
            listed = try JSONDecoder().decode([ListedPicture].self, from: Data(contentsOf: URL(fileURLWithPath: arguments[flag + 1])))
        } catch {
            fail("\(error)")
        }
        _ = NSApplication.shared
        for picture in listed {
            let answer = (try? JSONSerialization.data(withJSONObject: draw(picture))) ?? Data()
            FileHandle.standardOutput.write(answer + Data("\n".utf8))
        }
        exit(0)
    }

    private static func draw(_ picture: ListedPicture) -> [String: Any] {
        guard let entry = entries.first(where: { $0["id"] as? String == picture.component }),
              (entry["variations"] as? [String] ?? []).contains(picture.state)
        else { return ["not_found": "no entry \(picture.component) in \(picture.state)"] }
        let view = NSView(frame: NSRect(x: 0, y: 0, width: picture.width, height: 80))
        view.appearance = NSAppearance(named: picture.appearance == "dark" ? .darkAqua : .aqua)
        view.wantsLayer = true
        let label = NSTextField(labelWithString: "\(picture.component) \(picture.state)")
        label.frame = NSRect(x: 16, y: 30, width: picture.width - 32, height: 20)
        view.addSubview(label)
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return ["error": "no bitmap"] }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else { return ["error": "no PNG"] }
        let file = URL(fileURLWithPath: picture.out).appendingPathComponent("\(picture.component)-\(picture.state)-\(picture.appearance).png")
        do {
            try FileManager.default.createDirectory(atPath: picture.out, withIntermediateDirectories: true)
            try png.write(to: file)
        } catch {
            return ["error": "\(error)"]
        }
        return ["pictures": [file.path]]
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
