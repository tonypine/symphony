// `SymphonyGallery --follow <file>`: a gallery that stays open and shows what the file names, each time the file is
// replaced: {"id", "component", "state", "width", "height", "appearance"}, an entry's id, one of its variations, the
// window's size in points and `light` or `dark`. QA opens every entry in one gallery this way, with no start in between.
//
// The answer replaces `<file>.shown`: {"id", "shown": true} once the entry is laid out and drawn, {"id", "not_found":
// <why>} for an entry or a variation the gallery does not have, or {"id", "error": <why>}. `id` is the request's.
//
// The gallery follows the system's appearance, which whoever asks switches; `appearance` says which one the entry is
// to be seen in, so the answer waits until the gallery has it. The file may be there before the gallery starts.
import AppKit
import SwiftUI
import SymphonyBarCore

private struct EntryRequest: Decodable {
    enum Appearance: String, Decodable { case light, dark }

    let id: Int
    let component: String
    let state: String
    let width: Double
    let height: Double
    let appearance: Appearance
}

private struct EntryAnswer: Encodable {
    let id: Int
    var shown: Bool?
    var not_found: String?
    var error: String?
}

/// How long the system's appearance has to reach the gallery. Whoever asks switched it before asking.
private let appearanceWithin: TimeInterval = 10

@MainActor
final class RequestFollower {
    private let file: URL
    private let show: (GalleryEntry, GalleryVariation, NSSize) -> NSWindow
    private var folderChanges: DispatchSourceFileSystemObject?
    private var appearanceChanges: NSKeyValueObservation?
    private var last: Int?

    /// `show` opens a window of that size on that entry, in place of the one open before, and answers it.
    init(file: URL, show: @escaping (GalleryEntry, GalleryVariation, NSSize) -> NSWindow) {
        self.file = file
        self.show = show
    }

    func start() {
        // The folder is watched, not the file: a file replaced whole is another file.
        let folder = open(file.deletingLastPathComponent().path, O_EVTONLY)
        guard folder >= 0 else { refuse("--follow could not watch the folder of \(file.path): \(String(cString: strerror(errno)))") }
        let changes = DispatchSource.makeFileSystemObjectSource(fileDescriptor: folder, eventMask: .write, queue: .main)
        changes.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.readRequest() } }
        changes.setCancelHandler { close(folder) }
        changes.resume()
        folderChanges = changes
        readRequest()
    }

    private func readRequest() {
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            let request = try JSONDecoder().decode(EntryRequest.self, from: Data(contentsOf: file))
            guard request.id != last else { return }
            last = request.id
            openEntry(of: request)
        } catch {
            FileHandle.standardError.write(Data("--follow could not read \(file.path): \(error)\n".utf8))
        }
    }

    private func openEntry(of request: EntryRequest) {
        let entry: GalleryEntry
        let variation: GalleryVariation
        do {
            entry = try findEntry(request.component).get()
            variation = try findVariation(request.state, of: entry).get()
        } catch {
            return answer(EntryAnswer(id: request.id, not_found: error.reason))
        }
        let window = show(entry, variation, NSSize(width: request.width, height: request.height))
        answerOnceDrawn(request, in: window)
    }

    private func answerOnceDrawn(_ request: EntryRequest, in window: NSWindow) {
        let asked: NSAppearance.Name = request.appearance == .dark ? .darkAqua : .aqua
        // Told of the appearance it has now, then of each it changes to.
        appearanceChanges = window.observe(\.effectiveAppearance, options: [.initial, .new]) { [weak self] window, _ in
            MainActor.assumeIsolated {
                guard let self, self.last == request.id, window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == asked else { return }
                // After this turn, in which SwiftUI takes the appearance in.
                DispatchQueue.main.async { self.draw(request, in: window) }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + appearanceWithin) { [weak self] in
            guard let self, self.last == request.id, self.appearanceChanges != nil else { return }
            self.appearanceChanges = nil
            self.answer(EntryAnswer(id: request.id, error: "the gallery was not in the \(request.appearance.rawValue) appearance \(Int(appearanceWithin)) s after it was asked: the system's is still the other"))
        }
    }

    private func draw(_ request: EntryRequest, in window: NSWindow) {
        guard last == request.id, appearanceChanges != nil else { return }
        appearanceChanges = nil
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        CATransaction.flush()
        answer(EntryAnswer(id: request.id, shown: true))
    }

    private func answer(_ answer: EntryAnswer) {
        let shown = URL(fileURLWithPath: file.path + ".shown")
        do {
            try JSONEncoder().encode(answer).write(to: shown, options: .atomic)
        } catch {
            refuse("--follow could not write \(shown.path): \(error)")
        }
    }
}
