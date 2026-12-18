// The Component Gallery: the app's shared components and screens, drawn by the app's own views from made-up inputs
// or a committed fixture. It is the app's counterpart of the HTML catalog: the same isolation, the real views, and
// live, so controls can be hovered, pressed and reached with Tab. The entries are in Entries.swift; their variations
// in main.swift and *Stories.swift.
//
// A component shows every variation together, on one board. A screen shows one variation at a time, alone on the
// stage: its variations are listed under it, and the picked one is drawn as the app draws it in a window of the width
// picked in the bar (the app's smallest, the one it was opened at, or as wide as the stage), at its true size: nothing is ever scaled.
//
//   SymphonyGallery                       the window: the entries on the left, the picked one on the right
//   SymphonyGallery --open <entry> [--variation <name>] --width <points> --height <points> --appearance light|dark
//                                         a window of that size, in the middle of the screen, on that entry in that
//                                         appearance (a screen: on that variation, the first when none is named,
//                                         drawn for a window that wide)
//   SymphonyGallery --follow <file>       stays open and shows the entry the file names, each time the file changes
//                                         (FollowRequests.swift): what QA opens entries with
//   SymphonyGallery --entries             the entries, as JSON: id, title, kind, variations, the files each shows
//   SymphonyGallery --shot <entry> [--variation <name>] --width <points> --appearance light|dark --out <dir>
//                                         draws the entry to files, without a window. A component: its board, as
//                                         `<dir>/<entry>-<n>-<light|dark>.png`, one picture or a few when it is tall.
//                                         A screen: each variation, or the named one, for a window `--width` wide, as
//                                         `<dir>/<variation>-<width>-<light|dark>.png`; a variation of one size (a
//                                         sheet) as `<dir>/<variation>-<light|dark>.png`. A picture it cannot draw or
//                                         write is named on standard error with why (`Could not write <file>: <why>`),
//                                         the others still drawn, and the run exits 1
//   SymphonyGallery --shot-list <file>    draws every picture the file lists, in one run (DrawingList.swift): what QA
//                                         draws with, since starting the gallery takes longer than most pictures
//   SymphonyGallery --shot-all --width <points> --appearance light|dark --out <dir>
//                                         every entry, in one run, into one folder, as `--shot` draws each (same
//                                         file names). Its pictures are the same from one run to the next for the
//                                         same build
//
// Nothing here picks a size or an appearance for whoever asks for one: each is named, in numbers of points. The names
// sizes go by (`minimum`, `desktop`) are the app's own, in .symphony/manifest.yml, and QA's tools turn them into these.
//
// QA drives it as an app of its own (`make gallery-app`: SymphonyGallery.app, with its own bundle id), so it can be
// open beside the app.
// No picture is committed: one is drawn when somebody needs to look.
import AppKit
import ImageIO
import SwiftUI
import SymphonyBarCore
import SymphonyBarUI
import UniformTypeIdentifiers

/// One variation of an entry: its name (`button-primary-hover`) and the view it draws. A screen's variation that
/// follows its window's width has `sized`, which draws it for a window that wide; `view` is then the smallest's.
struct GalleryVariation: Identifiable {
    let id: String
    let view: AnyView
    var sized: (@MainActor (CGFloat) -> AnyView)?
    /// The height a screen is drawn at when the window's 16:10 would cut what is looked at.
    var height: CGFloat?
}

/// The window widths a screen is looked at in.
enum GalleryWidth {
    /// The app's smallest window.
    static let least = CGFloat(DesignTokens.Layout.minWindowWidth)

    /// The height of the window `points` wide: the width's 16:10.
    static func height(_ points: CGFloat) -> CGFloat { (points * 10 / 16).rounded() }
}

/// A screen as a window `height` tall shows it: its own width, laid out in the window's height and cut there from the
/// top, so a screen whose content runs longer (a long queue) is drawn as far as the window shows, never at its whole
/// content's height. Without a height, the screen's own size.
@MainActor
func bounded(_ view: AnyView, height: CGFloat?) -> AnyView {
    guard let height else { return AnyView(view.fixedSize()) }
    return AnyView(view.fixedSize(horizontal: true, vertical: false).frame(height: height, alignment: .top).clipped())
}

@MainActor var galleryVariations: [GalleryVariation] = []

/// Names one variation. They are listed once per appearance, as they were when each was a picture; the gallery keeps
/// the first listing and draws either appearance itself.
@MainActor
func render(_ view: some View, _ scheme: ColorScheme, to name: String) {
    guard scheme == .light else { return }
    galleryVariations.append(GalleryVariation(id: name.replacingOccurrences(of: "-light.png", with: ""), view: AnyView(view)))
}

/// Names one variation of a screen that follows its window's width: `draw` draws it for a window that wide.
@MainActor
func renderScreen<Content: View>(_ scheme: ColorScheme, to name: String, height: CGFloat? = nil, _ draw: @escaping @MainActor (CGFloat) -> Content) {
    guard scheme == .light else { return }
    galleryVariations.append(GalleryVariation(id: name, view: AnyView(draw(GalleryWidth.least)), sized: { AnyView(draw($0)) }, height: height))
}

@MainActor
func variations(of entry: GalleryEntry) -> [GalleryVariation] { galleryVariations.filter { entry.owns($0.id) } }

private func json(_ value: Any) -> String {
    let data = try! JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys])
    return String(data: data, encoding: .utf8)!
}

/// An entry, or a variation of one, that the gallery does not have: the name asked, and the names there are.
struct GalleryNameNotFound: Error { let reason: String }

@MainActor
func findEntry(_ id: String) -> Result<GalleryEntry, GalleryNameNotFound> {
    if let found = galleryEntries.first(where: { $0.id == id }) { return .success(found) }
    return .failure(GalleryNameNotFound(reason: "No entry is named \(id). The entries: \(galleryEntries.map(\.id).joined(separator: ", "))"))
}

@MainActor
func findVariation(_ name: String, of entry: GalleryEntry) -> Result<GalleryVariation, GalleryNameNotFound> {
    let own = variations(of: entry)
    if let found = own.first(where: { $0.id == name }) { return .success(found) }
    return .failure(GalleryNameNotFound(reason: "\(entry.id) has no variation named \(name). Its variations: \(own.map(\.id).joined(separator: ", "))"))
}

func refuse(_ message: String) -> Never {
    FileHandle.standardError.write("\(message)\n".data(using: .utf8)!)
    exit(2)
}

@MainActor
func runGallery() {
    let arguments = Array(CommandLine.arguments.dropFirst())
    func value(after flag: String) -> String? {
        arguments.firstIndex(of: flag).flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
    }
    func foundOrRefused<Found>(_ result: Result<Found, GalleryNameNotFound>) -> Found {
        switch result {
        case let .success(found): return found
        case let .failure(notFound): refuse(notFound.reason)
        }
    }
    func entry(_ id: String) -> GalleryEntry { foundOrRefused(findEntry(id)) }
    func variation(_ name: String, of entry: GalleryEntry) -> GalleryVariation { foundOrRefused(findVariation(name, of: entry)) }
    func points(_ flag: String, for use: String) -> CGFloat {
        guard let word = value(after: flag) else { refuse("\(use) needs \(flag) <points>") }
        guard let points = Double(word), points > 0 else { refuse("\(flag) takes a number of points, not \(word)") }
        return CGFloat(points)
    }
    func appearance(for use: String) -> ColorScheme {
        switch value(after: "--appearance") {
        case "light": return .light
        case "dark": return .dark
        case let word: refuse("\(use) needs --appearance light or dark\(word.map { ", not \($0)" } ?? "")")
        }
    }
    if arguments.contains("--entries") {
        print(json([
            "entries": galleryEntries.map { entry in
                [
                    "id": entry.id, "title": entry.title, "kind": entry.kind.rawValue, "variations": variations(of: entry).map(\.id),
                    "follow_width": variations(of: entry).filter { $0.sized != nil }.map(\.id), "files": entry.files,
                ]
            },
            "foundation": galleryFoundation,
            // Where the fixtures were read from: the checkout, or the copy a build carries (Files.swift).
            "root": galleryRoot.path,
        ]))
        return
    }
    func needOut(_ flag: String) -> URL {
        guard let out = value(after: "--out") else { refuse("\(flag) needs --out <dir>") }
        return URL(fileURLWithPath: out)
    }
    if arguments.contains(where: { $0.hasPrefix("--shot") }) { drawWithFinalShadersOnly() }
    if arguments.contains("--shot-list") {
        guard let file = value(after: "--shot-list") else { refuse("--shot-list needs a file") }
        drawList(at: URL(fileURLWithPath: file))
        return
    }
    if arguments.contains("--shot-all") {
        let (width, scheme, out) = (points("--width", for: "--shot-all"), appearance(for: "--shot-all"), needOut("--shot-all"))
        var written = true
        for entry in galleryEntries { written = report(shoot(entry, width: width, appearance: scheme, into: out)) && written }
        if !written { exit(1) }
        return
    }
    if let id = value(after: "--shot") {
        let written = report(shoot(
            entry(id), only: value(after: "--variation").map { variation($0, of: entry(id)).id }, width: points("--width", for: "--shot"),
            appearance: appearance(for: "--shot"), scale: value(after: "--scale").map { _ in points("--scale", for: "--shot") }, into: needOut("--shot")
        ))
        if !written { exit(1) }
        return
    }
    let first = value(after: "--open").map { entry($0).id }
    let firstVariation = first.flatMap { id in value(after: "--variation").map { variation($0, of: entry(id)).id } }
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    // Opened on an entry, the window has the size and the appearance asked; opened by a person to look around, the
    // app's smallest window, in the system's appearance.
    let width = first.map { _ in points("--width", for: "--open") }
    let size = NSSize(
        width: width ?? GalleryWidth.least, height: first.map { _ in points("--height", for: "--open") } ?? CGFloat(DesignTokens.Layout.minWindowHeight)
    )
    var window = openWindow(GalleryView(first: first, variation: firstVariation, width: width, theme: first.map { _ in appearance(for: "--open") }), size: size)
    guard arguments.contains("--follow") else { return app.run() }
    guard let file = value(after: "--follow") else { refuse("--follow needs a file") }
    let follower = RequestFollower(file: URL(fileURLWithPath: file)) { entry, variation, size in
        // A window of its own for each entry: what the one before left open (a menu, a sheet, a hover) goes with it.
        let before = window
        window = openWindow(GalleryView(first: entry.id, variation: variation.id, width: size.width), size: size)
        before.close()
        return window
    }
    follower.start()
    withExtendedLifetime(follower) { app.run() }
}

/// A window of that size, its title bar included, as QA's tools measure the app's, in the middle of the screen.
@MainActor
private func openWindow(_ view: GalleryView, size: NSSize) -> NSWindow {
    let window = NSWindow(
        contentRect: NSRect(origin: .zero, size: size),
        styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false
    )
    window.isReleasedWhenClosed = false
    window.title = "Component Gallery"
    window.contentView = NSHostingView(rootView: view)
    window.setFrame(NSRect(origin: .zero, size: size), display: true)
    window.center()
    window.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
    return window
}

/// Cells packed as a pinboard packs its cards: each at its own size, in the lowest place it fits, the leftmost of
/// those. Narrow cells sit beside each other and under shorter ones, so a board uses its width whatever its cells'
/// sizes. A cell wider than `width` (a screen) takes a line to itself.
struct PinboardLayout: Layout {
    let width: CGFloat
    let spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (index, point) in arrange(subviews).points.enumerated() {
            subviews[index].place(at: CGPoint(x: bounds.minX + point.x, y: bounds.minY + point.y), proposal: .unspecified)
        }
    }

    private func arrange(_ subviews: Subviews) -> (size: CGSize, points: [CGPoint]) {
        Self.pack(subviews.map { $0.sizeThatFits(.unspecified) }, width: width, spacing: spacing)
    }

    /// The skyline: the top edge of what is placed, as steps from left to right. A cell goes where a run of steps as
    /// wide as it is lies lowest.
    static func pack(_ sizes: [CGSize], width: CGFloat, spacing: CGFloat) -> (size: CGSize, points: [CGPoint]) {
        var skyline: [(x: CGFloat, width: CGFloat, y: CGFloat)] = [(0, max(width, 1), 0)]
        var points: [CGPoint] = []
        var extent = CGSize.zero
        for size in sizes {
            let needed = min(size.width + spacing, max(width, 1))
            var best: (x: CGFloat, y: CGFloat)?
            for (index, step) in skyline.enumerated() where step.x + needed <= max(width, 1) + spacing {
                var y = step.y
                var covered: CGFloat = 0
                var next = index
                while covered < needed, next < skyline.count {
                    y = max(y, skyline[next].y)
                    covered += skyline[next].width
                    next += 1
                }
                if covered >= needed || next == skyline.count, best == nil || y < best!.y { best = (step.x, y) }
            }
            let place = best ?? (0, skyline.map(\.y).max() ?? 0)
            points.append(CGPoint(x: place.x, y: place.y))
            let top = place.y + size.height + spacing
            let right = place.x + needed
            var raised: [(x: CGFloat, width: CGFloat, y: CGFloat)] = []
            for step in skyline {
                let end = step.x + step.width
                if end <= place.x || step.x >= right { raised.append(step); continue }
                if step.x < place.x { raised.append((step.x, place.x - step.x, step.y)) }
                if end > right { raised.append((right, end - right, step.y)) }
            }
            raised.append((place.x, needed, top))
            skyline = raised.sorted { $0.x < $1.x }
            extent.width = max(extent.width, place.x + size.width)
            extent.height = max(extent.height, place.y + size.height)
        }
        return (extent, points)
    }
}

/// A component's board: every variation in a cell under its name, the cells packed into `width`.
struct GalleryBoard: View {
    let entry: GalleryEntry
    let variations: [GalleryVariation]
    let width: CGFloat

    var body: some View {
        PinboardLayout(width: width, spacing: DesignTokens.Space.s5) {
            ForEach(variations) { variation in
                VStack(alignment: .leading, spacing: DesignTokens.Space.s2) {
                    Text(name(variation))
                        .textStyle(.label)
                        .foregroundStyle(DesignTokens.TextColor.tertiary.color)
                    variation.view
                }
                .padding(DesignTokens.Space.s4)
                .background(DesignTokens.Surface.content.color, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous).strokeBorder(DesignTokens.Surface.separator.color))
                .accessibilityElement(children: .contain)
                .accessibilityLabel(name(variation))
            }
        }
        .padding(DesignTokens.Space.s8)
    }

    private func name(_ variation: GalleryVariation) -> String { shortName(variation, in: entry) }
}

/// The variation's name without its entry's prefix: `button-primary-hover` reads "primary hover".
func shortName(_ variation: GalleryVariation, in entry: GalleryEntry) -> String {
    let prefix = entry.prefixes.filter { variation.id.hasPrefix($0) }.max { $0.count < $1.count } ?? ""
    let rest = variation.id.dropFirst(prefix.count).replacingOccurrences(of: "-", with: " ").trimmingCharacters(in: .whitespaces)
    return rest.isEmpty ? variation.id.replacingOccurrences(of: "-", with: " ") : rest
}

/// Has every picture drawn with its final shaders. SwiftUI's renderer (RenderBox) draws with a general shader while it
/// compiles the final ones in the background, and the two round some colours a level apart: a picture would depend on how
/// many were drawn before it, and how fast. With this it waits for the final ones. RenderBox reads it at its first draw;
/// `drawList` checks that it still holds. A value the caller set is kept.
func drawWithFinalShadersOnly() { setenv("RB_UBER_SHADER", "0", 0) }

/// The most pixels a picture may have on a side. A story whose picture grows past it (a screen laid out at its whole
/// content's height, say) is reported by name, before ImageIO fails to write it.
let galleryPictureLimit = 16_384

/// Why a picture could not be drawn or written.
struct GalleryPictureFailure: Error, CustomStringConvertible {
    let name: String
    let reason: String
    var description: String { "Could not write \(name): \(reason)" }
}

/// Draws `view` and encodes it as a PNG, or says why it cannot: nothing drawn, a side past `galleryPictureLimit`, or
/// ImageIO refusing to encode it.
@MainActor
func png(_ view: some View, scheme: ColorScheme, scale: CGFloat, name: String) -> Result<Data, GalleryPictureFailure> {
    autoreleasepool {
        let shown = view.background(DesignTokens.Surface.window.color).environment(\.colorScheme, scheme).environment(\.offscreenSnapshot, true)
        let renderer = ImageRenderer(content: shown)
        renderer.scale = scale
        guard let image = renderer.cgImage else { return .failure(GalleryPictureFailure(name: name, reason: "the view drew no image")) }
        let size = "\(image.width)×\(image.height) pixels"
        guard image.width <= galleryPictureLimit, image.height <= galleryPictureLimit else {
            return .failure(GalleryPictureFailure(
                name: name, reason: "it is \(size), past the \(galleryPictureLimit) a picture may have on a side: its story must bound its size"
            ))
        }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data as CFMutableData, UTType.png.identifier as CFString, 1, nil) else {
            return .failure(GalleryPictureFailure(name: name, reason: "ImageIO could not start a PNG (\(size))"))
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            return .failure(GalleryPictureFailure(name: name, reason: "ImageIO could not encode it as a PNG (\(size))"))
        }
        return .success(data as Data)
    }
}

/// Each picture is drawn and written in its own autorelease pool, so a run that draws many (`--shot-all`,
/// `--shot-list`) frees each picture's buffers before it draws the next. A picture that cannot be drawn or written
/// answers why, and the run goes on to the next. It never traps, so a caller reads the reason instead of a crash.
@MainActor
func write(_ view: some View, scheme: ColorScheme, scale: CGFloat, to url: URL) -> Result<URL, GalleryPictureFailure> {
    png(view, scheme: scheme, scale: scale, name: url.lastPathComponent).flatMap { data in
        Result {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
            return url
        }.mapError { error in
            GalleryPictureFailure(name: url.lastPathComponent, reason: "\(url.path): \(error.localizedDescription)")
        }
    }
}

/// Prints the path of each picture written and names each one that was not, with why, on standard error: whether all were
/// written, so the caller exits 1 when one was not.
func report(_ pictures: [Result<URL, GalleryPictureFailure>]) -> Bool {
    var written = true
    for picture in pictures {
        switch picture {
        case let .success(url): print(url.path)
        case let .failure(failure):
            FileHandle.standardError.write("\(failure)\n".data(using: .utf8)!)
            written = false
        }
    }
    return written
}

/// Draws the entry to files: still, in `appearance`. A component's
/// board is drawn at twice its size, and cut between cells into a few pictures when it is taller than a picture is
/// worth reading. A screen's variations are drawn one to a picture (`only`: that one), each at its true size: one that
/// follows its window's width at `width`, as a window that wide shows it, cut at the window's height from the top.
/// `scale` is the pixels a point is drawn with; without one, twice its size while it is narrow.
@MainActor
func shoot(
    _ entry: GalleryEntry, only: String? = nil, width: CGFloat, appearance: ColorScheme, scale: CGFloat? = nil, into folder: URL
) -> [Result<URL, GalleryPictureFailure>] {
    let suffix = appearance == .dark ? "dark" : "light"
    let own = variations(of: entry).filter { only == nil || $0.id == only }
    if entry.kind == .screen {
        return own.map { variation in
            let name = variation.sized == nil ? variation.id : "\(variation.id)-\(Int(width))"
            let view = variation.sized?(width) ?? variation.view
            // A wide screen is already a large picture: twice the size only when it is narrow.
            let scale: CGFloat = scale ?? autoreleasepool { NSHostingView(rootView: view).fittingSize.width } > 1600 ? 1 : 2
            let shown = bounded(view, height: variation.sized == nil ? nil : variation.height ?? GalleryWidth.height(width))
            return write(shown, scheme: appearance, scale: scale, to: folder.appendingPathComponent("\(name)-\(suffix).png"))
        }
    }
    let limit = CGSize(width: 1600, height: 2000)
    let spacing = DesignTokens.Space.s5
    let sizes = own.map { variation -> CGSize in
        var size = autoreleasepool { NSHostingView(rootView: variation.view).fittingSize }
        size.width += 2 * DesignTokens.Space.s4
        size.height += 2 * DesignTokens.Space.s4 + 22
        return size
    }
    // Cells go on a page while the page, packed, stays within the limit.
    var pages: [[Int]] = []
    for index in own.indices {
        if let last = pages.last, PinboardLayout.pack((last + [index]).map { sizes[$0] }, width: limit.width, spacing: spacing).size.height <= limit.height {
            pages[pages.count - 1].append(index)
        } else {
            pages.append([index])
        }
    }
    return pages.enumerated().map { index, page in
        write(GalleryBoard(entry: entry, variations: page.map { own[$0] }, width: limit.width), scheme: appearance, scale: 2,
              to: folder.appendingPathComponent("\(entry.id)-\(index + 1)-\(suffix).png"))
    }
}

/// One variation of a screen, alone, at its true size: as a window `window` wide draws it when it follows its
/// window's width, else at its own size. Narrower than the stage it sits in the middle; wider, the stage scrolls.
struct GalleryScreen: View {
    let variation: GalleryVariation
    let window: CGFloat
    let stage: CGFloat
    /// Told the width it drew at, so the stage scrolls sideways only for a screen wider than it.
    let drawn: (CGFloat) -> Void

    var body: some View {
        (variation.sized?(window) ?? variation.view)
            .fixedSize()
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { drawn($0) }
            .frame(minWidth: stage, alignment: .top)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(variation.id)
    }
}

/// The window, laid out as the design catalog is: the entries in a panel on the left, a bar with the appearance on
/// top, and the picked entry's board on the stage.
struct GalleryView: View {
    @State private var picked: String?
    /// The theme picked in the bar, or the one it was opened in (`--open`); nil for the system's, followed as it changes.
    @State private var theme: ColorScheme?
    @Environment(\.colorScheme) private var appearance
    /// The list of entries. Opened on one entry (`--open`), the gallery starts with the list folded away, so a
    /// picture of the screen is the board and nothing beside it.
    @State private var showsEntries: Bool

    /// The variation shown, when the picked entry is a screen.
    @State private var variation: String?

    /// How wide the screen shown drew.
    @State private var drawn: CGFloat = 0
    /// The window a screen is drawn for: a width, or nil for one whose page is as wide as the stage.
    @State private var window: CGFloat?
    /// The width the gallery was opened at (`--open`), one of the bar's choices.
    private let opened: CGFloat?

    init(first: String?, variation: String? = nil, width: CGFloat? = nil, theme: ColorScheme? = nil) {
        _theme = State(initialValue: theme)
        _window = State(initialValue: width)
        opened = width
        let picked = first ?? galleryEntries.first?.id
        _picked = State(initialValue: picked)
        _variation = State(initialValue: variation ?? galleryEntries.first { $0.id == picked && $0.kind == .screen }.flatMap { variations(of: $0).first?.id })
        _showsEntries = State(initialValue: first == nil)
    }

    private var entry: GalleryEntry? { galleryEntries.first { $0.id == picked } }
    private var shown: GalleryVariation? { entry.flatMap { entry in variations(of: entry).first { $0.id == variation } } }

    private func pick(_ entry: GalleryEntry) {
        picked = entry.id
        variation = entry.kind == .screen ? variations(of: entry).first?.id : nil
    }

    /// The variation before (`-1`) or after (`1`) the one shown, around the ends.
    private func step(_ by: Int) {
        guard let entry, let at = variations(of: entry).firstIndex(where: { $0.id == variation }) else { return }
        let own = variations(of: entry)
        variation = own[(at + by + own.count) % own.count].id
    }
    private var panel: RoundedRectangle { RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous) }

    var body: some View {
        // A screen's stage runs from edge to edge, so a screen as wide as the window fits it whole.
        HStack(spacing: 0) {
            if showsEntries { sidebar.padding(.leading, DesignTokens.Space.s3) }
            VStack(spacing: DesignTokens.Space.s3) {
                bar.padding(.horizontal, DesignTokens.Space.s3)
                stage.padding(.horizontal, shown == nil ? DesignTokens.Space.s3 : 0)
            }
        }
        .padding(.vertical, DesignTokens.Space.s3)
        .background(DesignTokens.Surface.window.color)
        .environment(\.colorScheme, theme ?? appearance)
        .onChange(of: theme, initial: true) { _, theme in
            // AppKit-backed pieces (menus, text views, the focus ring) follow the app's appearance, not the environment.
            NSApp.appearance = theme.flatMap { NSAppearance(named: $0 == .dark ? .darkAqua : .aqua) }
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: DesignTokens.Space.s3) {
                RoundedRectangle(cornerRadius: DesignTokens.Radius.row, style: .continuous)
                    .fill(LinearGradient(colors: [DesignTokens.StateSurface.selected.color.color, DesignTokens.Surface.strong.color], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 32, height: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Director gallery").textStyle(.heading).foregroundStyle(DesignTokens.TextColor.primary.color)
                    Text("Components and screens, every variation on one board")
                        .textStyle(.secondary)
                        .foregroundStyle(DesignTokens.TextColor.secondary.color)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(DesignTokens.Space.s4)
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach([GalleryEntry.Kind.component, .screen], id: \.self) { kind in
                        Text(kind == .component ? "COMPONENTS" : "SCREENS")
                            .textStyle(.label)
                            .foregroundStyle(DesignTokens.TextColor.tertiary.color)
                            .padding(.horizontal, DesignTokens.Space.s3)
                            .padding(.top, DesignTokens.Space.s4)
                            .padding(.bottom, DesignTokens.Space.s1)
                        ForEach(galleryEntries.filter { $0.kind == kind }, id: \.id) { entry in
                            Button { pick(entry) } label: {
                                HStack {
                                    Text(entry.title).textStyle(.body).foregroundStyle(DesignTokens.TextColor.primary.color)
                                    Spacer(minLength: DesignTokens.Space.s2)
                                    Text("\(variations(of: entry).count)").textStyle(.label).foregroundStyle(DesignTokens.TextColor.tertiary.color)
                                }
                                .padding(.horizontal, DesignTokens.Space.s3)
                                .padding(.vertical, 6)
                                .background(
                                    picked == entry.id ? DesignTokens.StateSurface.selected.color.color : .clear,
                                    in: RoundedRectangle(cornerRadius: DesignTokens.Radius.row, style: .continuous)
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plainPointer)
                            .accessibilityLabel(entry.title)
                            .accessibilityIdentifier("gallery.entry.\(entry.id)")
                            .accessibilityAddTraits(picked == entry.id ? .isSelected : [])
                            if entry.kind == .screen, picked == entry.id {
                                ForEach(variations(of: entry)) { own in
                                    Button { variation = own.id } label: {
                                        Text(shortName(own, in: entry))
                                            .textStyle(.secondary)
                                            .foregroundStyle((variation == own.id ? DesignTokens.TextColor.primary : DesignTokens.TextColor.secondary).color)
                                            .lineLimit(1)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .padding(.leading, DesignTokens.Space.s6)
                                            .padding(.trailing, DesignTokens.Space.s3)
                                            .padding(.vertical, 4)
                                            .background(
                                                variation == own.id ? DesignTokens.Surface.raised.color : .clear,
                                                in: RoundedRectangle(cornerRadius: DesignTokens.Radius.row, style: .continuous)
                                            )
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plainPointer)
                                    .accessibilityLabel(own.id)
                                    .accessibilityIdentifier("gallery.variation.\(own.id)")
                                    .accessibilityAddTraits(variation == own.id ? .isSelected : [])
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, DesignTokens.Space.s2)
                .padding(.bottom, DesignTokens.Space.s3)
            }
        }
        .frame(width: 300)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(DesignTokens.Surface.content.color, in: panel)
        .overlay(panel.strokeBorder(DesignTokens.Surface.separator.color))
    }

    private var bar: some View {
        HStack(spacing: DesignTokens.Space.s3) {
            Button { showsEntries.toggle() } label: {
                Image(systemName: "sidebar.left")
                    .foregroundStyle(DesignTokens.TextColor.secondary.color)
                    .padding(DesignTokens.Space.s1)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plainPointer)
            .accessibilityLabel(showsEntries ? "Hide the entries" : "Show the entries")
            Text(entry.map { $0.kind == .component ? "Components" : "Screens" } ?? "")
                .textStyle(.body)
                .foregroundStyle(DesignTokens.TextColor.secondary.color)
            Text("/").textStyle(.body).foregroundStyle(DesignTokens.TextColor.tertiary.color)
            Text(entry?.title ?? "No entry picked")
                .textStyle(.heading)
                .foregroundStyle(DesignTokens.TextColor.primary.color)
                .accessibilityIdentifier("gallery.entry")
            if let entry, let shown {
                let own = variations(of: entry)
                Text("/").textStyle(.body).foregroundStyle(DesignTokens.TextColor.tertiary.color)
                Text(shortName(shown, in: entry))
                    .textStyle(.heading)
                    .foregroundStyle(DesignTokens.TextColor.primary.color)
                    .accessibilityIdentifier("gallery.variation")
                Text("\((own.firstIndex { $0.id == shown.id } ?? 0) + 1) of \(own.count)").textStyle(.secondary).foregroundStyle(DesignTokens.TextColor.tertiary.color)
                ForEach([(-1, "chevron.left", "Previous variation"), (1, "chevron.right", "Next variation")], id: \.0) { by, glyph, label in
                    Button { step(by) } label: {
                        Image(systemName: glyph)
                            .foregroundStyle(DesignTokens.TextColor.secondary.color)
                            .padding(DesignTokens.Space.s1)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plainPointer)
                    .accessibilityLabel(label)
                }
            } else if let entry {
                Text("\(variations(of: entry).count) variations").textStyle(.secondary).foregroundStyle(DesignTokens.TextColor.tertiary.color)
            }
            Spacer()
            if shown?.sized != nil {
                Text("Window").textStyle(.label).foregroundStyle(DesignTokens.TextColor.secondary.color)
                let widths = [GalleryWidth.least] + [opened].compactMap { $0 }.filter { $0 != GalleryWidth.least }
                segments(widths.map { (Optional($0), "\(Int($0))", "Window \(Int($0)) points wide") } + [(nil, "Fill", "Window that fills the stage")], picked: window) { window = $0 }
            }
            Text("Theme").textStyle(.label).foregroundStyle(DesignTokens.TextColor.secondary.color)
            segments([(ColorScheme.light, "Light", "Light theme"), (.dark, "Dark", "Dark theme")], picked: theme ?? appearance) { theme = $0 }
        }
        .padding(.horizontal, DesignTokens.Space.s4)
        .padding(.vertical, DesignTokens.Space.s2)
        .background(DesignTokens.Surface.content.color, in: panel)
        .overlay(panel.strokeBorder(DesignTokens.Surface.separator.color))
    }

    /// A row of choices, one picked: the theme, a screen's window.
    private func segments<Value: Hashable>(_ choices: [(Value, String, String)], picked: Value, pick: @escaping (Value) -> Void) -> some View {
        HStack(spacing: 2) {
            ForEach(choices, id: \.0) { value, title, label in
                Button { pick(value) } label: {
                    Text(title)
                        .textStyle(.rowTitle)
                        .foregroundStyle(DesignTokens.TextColor.primary.color)
                        .padding(.horizontal, DesignTokens.Space.s3)
                        .padding(.vertical, 5)
                        .background(picked == value ? DesignTokens.Surface.raised.color : .clear, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plainPointer)
                .accessibilityLabel(label)
                .accessibilityAddTraits(picked == value ? .isSelected : [])
            }
        }
        .padding(3)
        .background(DesignTokens.Surface.sunken.color, in: Capsule())
    }

    private var stage: some View {
        GeometryReader { geometry in
            // A board packs into the stage's width and scrolls down. A screen scrolls sideways too, while it is wider
            // than the stage.
            ScrollView(shown != nil && drawn > geometry.size.width + 0.5 ? [.horizontal, .vertical] : .vertical) {
                if let shown {
                    GalleryScreen(variation: shown, window: window ?? geometry.size.width + DesignTokens.Layout.sidebarWidth, stage: geometry.size.width) { drawn = $0 }
                        .id(shown.id)
                } else if let entry {
                    GalleryBoard(entry: entry, variations: variations(of: entry), width: max(geometry.size.width - 2 * DesignTokens.Space.s8, 320))
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                        .id(entry.id)
                }
            }
            // A screen's stage has no bar on its side: one that is always drawn (no trackpad) would take its width from
            // the screen, and a window that fills the stage would no longer fit it. The bar along the bottom is there
            // only while the screen is wider than the stage.
            .scrollIndicators(shown == nil ? .automatic : .never, axes: .vertical)
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
        }
        .accessibilityLabel("Stage")
    }
}
