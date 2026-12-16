// `SymphonyGallery --shot-list <file>`: every picture the file lists, drawn in one run. The file is a JSON list, one
// object per picture: {"component", "state", "width", "appearance", "out"}, an entry's id, one of its variations, the
// points and `light` or `dark` that `--shot` takes, and the folder its picture goes to.
//
// The answer is one line of JSON on standard output per picture, in the file's order, each written as soon as its
// picture is done: {"pictures": [<path>]}, {"not_found": <why>} for an entry or a variation the gallery does not have,
// or {"error": <why>} for one it could not draw or write. The others are drawn whatever one answers, and the run exits
// 0: it fails only for a file it cannot read, or when its first picture, drawn again at the end, is not the same bytes
// (its pictures could then not be compared with another run's). So when the gallery itself ends early, the lines it wrote tell which
// picture it was on: the next of the list.
import Foundation
import SwiftUI

private struct ListedPicture: Decodable {
    enum Appearance: String, Decodable { case light, dark }

    let component: String
    let state: String
    let width: Double
    let appearance: Appearance
    let out: String
}

private struct PictureAnswer: Encodable {
    var pictures: [String]?
    var not_found: String?
    var error: String?
}

@MainActor
func drawList(at file: URL) {
    let listed: [ListedPicture]
    do {
        listed = try JSONDecoder().decode([ListedPicture].self, from: Data(contentsOf: file))
    } catch {
        refuse("--shot-list could not read \(file.path): \(error)")
    }
    let encoder = JSONEncoder()
    encoder.outputFormatting = .withoutEscapingSlashes
    var first: (picture: ListedPicture, files: [Data])?
    for picture in listed {
        let answer = draw(picture)
        if first == nil, let pictures = answer.pictures { first = (picture, contents(of: pictures)) }
        // Written at once, not buffered as `print` is: what is answered is known even when the next picture crashes.
        FileHandle.standardOutput.write(try! encoder.encode(answer) + Data("\n".utf8))
    }
    if let first, contents(of: draw(first.picture).pictures ?? []) != first.files {
        refuse("\(first.picture.component)/\(first.picture.state) was drawn twice in this run and came out different, so no picture of it can be compared")
    }
}

private func contents(of paths: [String]) -> [Data] { paths.compactMap { FileManager.default.contents(atPath: $0) } }

@MainActor
private func draw(_ picture: ListedPicture) -> PictureAnswer {
    let entry: GalleryEntry
    let variation: GalleryVariation
    do {
        entry = try findEntry(picture.component).get()
        variation = try findVariation(picture.state, of: entry).get()
    } catch {
        return PictureAnswer(not_found: error.reason)
    }
    let drawn = shoot(
        entry, only: variation.id, width: CGFloat(picture.width), appearance: picture.appearance == .dark ? .dark : .light,
        into: URL(fileURLWithPath: picture.out)
    )
    do {
        return PictureAnswer(pictures: try drawn.map { try $0.get().path })
    } catch {
        return PictureAnswer(error: "\(error)")
    }
}
