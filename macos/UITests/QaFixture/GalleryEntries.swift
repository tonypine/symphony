import Foundation

// The fixture as a component gallery, the contract a Symphony gallery keeps (SymphonyGallery's
// GalleryLaunch): `--entries` prints the entries as JSON and exits; `--open <component> --variation
// <state>` opens one entry, which the conformance pad names.
enum GalleryEntries {
    struct Opened {
        let component: String
        let state: String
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

    // The entry the launch arguments open, or nil.
    static func opened(_ arguments: [String] = CommandLine.arguments) -> Opened? {
        func value(after flag: String) -> String? {
            guard let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1) else { return nil }
            return arguments[index + 1]
        }
        guard let component = value(after: "--open") else { return nil }
        return Opened(component: component, state: value(after: "--variation") ?? "default")
    }
}
