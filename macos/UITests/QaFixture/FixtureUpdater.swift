import AppKit

// The conformance pad's own updater, the shape of a Symphony app's (UpdateChecker, update helper), so the macOS
// adapter's update flow (install with a feed, update_feed, relaunch with follow_update) is checked on the fixture. It
// reads GitHub's `releases/latest` answer from QA_FIXTURE_UPDATE_URL when asked (the pad's `check-update` button):
//
//   403            Update: forbidden (a rate limit)
//   not newer      Update: up to date
//   newer          downloads the release's version.json and the zip it names, unzips the app over its own bundle,
//                  runs QA_FIXTURE_UPDATE_OPEN with its bundle's path (as the update helper runs `open`) and quits
//
// Anything else reads `Update: failed <why>`. Without QA_FIXTURE_UPDATE_URL the check reads `Update: no feed`.
final class FixtureUpdater {
    private let feedURL = ProcessInfo.processInfo.environment["QA_FIXTURE_UPDATE_URL"].flatMap(URL.init(string:))
    private let open = ProcessInfo.processInfo.environment["QA_FIXTURE_UPDATE_OPEN"]
    private let report: (String) -> Void

    init(report: @escaping (String) -> Void) { self.report = report }

    static var ownVersion: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0" }
    static var ownBuild: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0" }

    func check() {
        guard let feedURL else { return report("Update: no feed") }
        report("Update: checking")
        fetch(feedURL) { status, data in
            guard status != 403 else { return self.report("Update: forbidden") }
            guard status == 200, let release = data.flatMap({ try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }),
                let tag = release["tag_name"] as? String
            else { return self.report("Update: failed status \(status)") }
            let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
            guard Self.newer(version, than: Self.ownVersion) else { return self.report("Update: up to date") }
            let assets = Dictionary(
                ((release["assets"] as? [[String: Any]]) ?? []).compactMap { asset -> (String, URL)? in
                    guard let name = asset["name"] as? String, let url = (asset["browser_download_url"] as? String).flatMap(URL.init(string:)) else { return nil }
                    return (name, url)
                }, uniquingKeysWith: { first, _ in first })
            self.install(version, assets)
        }
    }

    private func install(_ version: String, _ assets: [String: URL]) {
        guard let manifest = assets["version.json"] else { return report("Update: failed no version.json") }
        report("Update: installing \(version)")
        fetch(manifest) { _, data in
            guard let info = data.flatMap({ try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }), let zip = info["zip"] as? String,
                let zipURL = assets[zip]
            else { return self.report("Update: failed no zip") }
            self.fetch(zipURL) { status, data in
                guard status == 200, let data else { return self.report("Update: failed zip status \(status)") }
                do {
                    try self.replaceBundle(with: data)
                } catch {
                    return self.report("Update: failed \(error)")
                }
                self.relaunch()
            }
        }
    }

    private func replaceBundle(with zip: Data) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("qa-fixture-update-\(getpid())")
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("update.zip")
        try zip.write(to: file)
        try run("/usr/bin/ditto", ["-x", "-k", file.path, folder.appendingPathComponent("unzipped").path])
        let unzipped = folder.appendingPathComponent("unzipped")
        guard let app = try FileManager.default.contentsOfDirectory(atPath: unzipped.path).first(where: { $0.hasSuffix(".app") }) else {
            throw NSError(domain: "FixtureUpdater", code: 1, userInfo: [NSLocalizedDescriptionKey: "the zip holds no app"])
        }
        let own = Bundle.main.bundlePath
        try run("/bin/rm", ["-rf", own])
        try run("/usr/bin/ditto", [unzipped.appendingPathComponent(app).path, own])
    }

    // As the update helper does: the stand-in for `open` starts the app again; this one quits.
    private func relaunch() {
        if let open, !open.isEmpty {
            try? run(open, [Bundle.main.bundlePath])
        }
        NSApp.terminate(nil)
    }

    private func fetch(_ url: URL, _ done: @escaping (Int, Data?) -> Void) {
        URLSession.shared.dataTask(with: url) { data, response, _ in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            DispatchQueue.main.async { done(status, data) }
        }.resume()
    }

    private func run(_ path: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NSError(domain: "FixtureUpdater", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: "\(path) exited \(process.terminationStatus)"])
        }
    }

    static func newer(_ version: String, than own: String) -> Bool {
        let parts = { (text: String) in text.split(separator: ".").map { Int($0) ?? 0 } }
        let (left, right) = (parts(version), parts(own))
        for index in 0..<max(left.count, right.count) {
            let (a, b) = (index < left.count ? left[index] : 0, index < right.count ? right[index] : 0)
            if a != b { return a > b }
        }
        return false
    }
}
