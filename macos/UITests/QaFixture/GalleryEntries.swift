import AppKit

// The fixture as a component gallery, the contract a Symphony gallery keeps (the protocol's `catalog`,
// priv/ui_driver/protocol.schema.json): `--entries` prints the entries as JSON and exits; `--follow <file>` shows the
// entry the file names, each time it changes, which the conformance pad names;
// `--shot-list <file>` draws the entries the file lists with no window, each into its own folder's
// <component>-<state>-<appearance>.png, answers a line of JSON for each, and exits.
enum GalleryEntries {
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

    // MARK: - The entries opened in the app that runs

    // What a request file asks for, {id, component, state, width, height, appearance}: the app has the system's
    // appearance already, as whoever asks switches it first.
    private struct Request: Decodable {
        let id: Int
        let component, state, appearance: String
    }

    private static var watched: DispatchSourceFileSystemObject?
    private static var answered: Int?

    // Shows each entry the file the launch arguments name (`--follow <file>`) asks for, with `show`, and answers in
    // <file>.shown once the app is in the appearance it names.
    static func follow(_ arguments: [String] = CommandLine.arguments, show: @escaping (_ entry: String) -> Void) {
        guard let flag = arguments.firstIndex(of: "--follow"), arguments.indices.contains(flag + 1) else { return }
        let file = URL(fileURLWithPath: arguments[flag + 1])
        let folder = open(file.deletingLastPathComponent().path, O_EVTONLY)
        guard folder >= 0 else { fail("--follow could not watch the folder of \(file.path)") }
        let changes = DispatchSource.makeFileSystemObjectSource(fileDescriptor: folder, eventMask: .write, queue: .main)
        changes.setEventHandler { answerRequest(in: file, show: show) }
        changes.resume()
        watched = changes
        answerRequest(in: file, show: show)
    }

    private static func answerRequest(in file: URL, show: @escaping (String) -> Void) {
        guard let data = try? Data(contentsOf: file), let request = try? JSONDecoder().decode(Request.self, from: data), request.id != answered else { return }
        var answer: [String: Any] = ["id": request.id, "shown": true]
        if let entry = entries.first(where: { $0["id"] as? String == request.component }), (entry["variations"] as? [String] ?? []).contains(request.state) {
            let asked: NSAppearance.Name = request.appearance == "dark" ? .darkAqua : .aqua
            guard NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == asked else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { answerRequest(in: file, show: show) }
                return
            }
            show("\(request.component) \(request.state)")
        } else {
            answer = ["id": request.id, "not_found": "no entry \(request.component) in \(request.state)"]
        }
        answered = request.id
        try? JSONSerialization.data(withJSONObject: answer).write(to: URL(fileURLWithPath: file.path + ".shown"), options: .atomic)
    }
}
