import AppKit
import SwiftTerm
import SwiftUI
import SymphonyBarCore

// A VM's Shell and Watch windows, as the infrastructure prototype draws them: a bar with the VM's name, what the window
// shows and its controls, over a terminal (SwiftTerm) or the VM's picture. Their sessions live in `VmSessionModel` and
// `RunPictureModel`; the app opens the windows (`VmSessionWindows`).

/// The bar over a session's window, as tall as the window bar: after the window's buttons, the VM, what the window
/// shows, and its controls at the right.
struct VmSessionBar<Controls: View>: View {
    let title: String
    let detail: String?
    @ViewBuilder let controls: Controls

    var body: some View {
        HStack(spacing: DesignTokens.Space.s3) {
            Text(title)
                .textStyle(.rowTitle)
                .lineLimit(1)
                .fixedSize()
                .accessibilityAddTraits(.isHeader)
            if let detail {
                Text(detail)
                    .textStyle(.body)
                    .foregroundStyle(DesignTokens.TextColor.secondary.color)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: DesignTokens.Space.s2)
            controls
        }
        .padding(.leading, DesignTokens.WindowBar.windowButtonsEnd + DesignTokens.Space.s3)
        .padding(.trailing, DesignTokens.Space.s3)
        .frame(height: DesignTokens.WindowBar.height)
    }
}

/// What a session's window says when it holds nothing more: why it ended, or why it did not open.
struct VmSessionNotice: View {
    let text: String

    var body: some View {
        Text(text)
            .textStyle(.secondary)
            .foregroundStyle(DesignTokens.TextColor.secondary.color)
            .multilineTextAlignment(.center)
            .padding(DesignTokens.Space.s4)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

extension View {
    /// What shows a VM's screen (its terminal, its desktop) is dark in either appearance, as the screen it shows is.
    func inDarkAppearance() -> some View { environment(\.colorScheme, .dark) }
}

extension VmSessionModel.State {
    /// The sentence the window shows instead of the session, nil while it is open.
    var notice: String? {
        switch self {
        case .opening, .open: nil
        case let .ended(text), let .refused(text): text
        }
    }
}

/// Full screen, on while the window fills the screen.
struct FullScreenButton: View {
    let isFullScreen: Bool
    let toggle: () -> Void

    var body: some View {
        IconButton(
            "arrow.up.left.and.arrow.down.right", help: VmSessionModel.fullScreenTitle, size: .small,
            isOn: Binding(get: { isFullScreen }, set: { _ in toggle() })
        )
    }
}

// MARK: - Shell

/// A VM's Shell window: a login shell on the VM in a terminal, sized as the window. Closing the window ends it.
public struct VmShellWindowView: View {
    public var componentName = "vm-shell-window-view"

    @ObservedObject var model: VmSessionModel
    /// What the terminal shows before any session (the gallery): it then opens none.
    let sample: String?

    public init(model: VmSessionModel, sample: String? = nil) {
        self.model = model
        self.sample = sample
    }

    public var body: some View { componentBody.componentElement(named: componentName) }

    @ViewBuilder private var componentBody: some View {
        VStack(spacing: 0) {
            VmSessionBar(title: model.vm, detail: VmSessionModel.shellWord) { EmptyView() }
            HairlineDivider()
            ZStack(alignment: .bottom) {
                ShellTerminal(model: model, sample: sample)
                    .padding(DesignTokens.Space.s2)
                if let notice = model.state.notice {
                    Text(notice)
                        .textStyle(.secondary)
                        .padding(.horizontal, DesignTokens.Space.s3)
                        .padding(.vertical, DesignTokens.Space.s2)
                        .glassBackground(in: Capsule())
                        .padding(DesignTokens.Space.s4)
                }
            }
            .background(DesignTokens.Surface.sunken.color)
            .inDarkAppearance()
        }
        .background(DesignTokens.Surface.window.color)
        .accessibilityElement(children: .contain)
    }
}

extension VmShellWindowView: NamedComponent {}

/// SwiftTerm's terminal view: what the shell prints goes in, what is typed and each new size go out. The session opens
/// at the terminal's first size, so the shell starts as wide as the window.
struct ShellTerminal: View {
    @ObservedObject var model: VmSessionModel
    let sample: String?
    @Environment(\.offscreenSnapshot) private var offscreenSnapshot

    var body: some View {
        if offscreenSnapshot, let sample {
            // A picture drawn offscreen holds no AppKit view: SwiftTerm's terminal reads the sample, and its screen is
            // drawn as text in the terminal's font and colours.
            Text(LiveShellTerminal.screenLines(of: sample).joined(separator: "\n"))
                .font(Font(DesignTokens.TypeStyle.mono.nsFont as CTFont))
                .foregroundStyle(DesignTokens.TextColor.primary.color)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else {
            LiveShellTerminal(model: model, sample: sample)
        }
    }
}

/// SwiftTerm's view, live.
struct LiveShellTerminal: NSViewRepresentable {
    @ObservedObject var model: VmSessionModel
    let sample: String?

    /// The terminal, dark in either appearance as the VM's screen is.
    static func terminal() -> TerminalView {
        let terminal = TerminalView(frame: .zero)
        let dark = NSAppearance(named: .darkAqua)
        terminal.appearance = dark
        terminal.font = DesignTokens.TypeStyle.mono.nsFont
        dark?.performAsCurrentDrawingAppearance {
            terminal.nativeForegroundColor = DesignTokens.TextColor.primary.nsColor.usingColorSpace(.sRGB) ?? .textColor
            terminal.nativeBackgroundColor = DesignTokens.Surface.sunken.nsColor.usingColorSpace(.sRGB) ?? .textBackgroundColor
        }
        return terminal
    }

    /// The lines a terminal shows once it has read `text`, to its last line with something on it.
    static func screenLines(of text: String) -> [String] {
        let terminal = Terminal(delegate: Headless.shared)
        terminal.feed(text: text)
        let lines = (0..<terminal.rows).map { terminal.getLine(row: $0)?.translateToString(trimRight: true) ?? "" }
        return Array(lines.prefix((lines.lastIndex { !$0.isEmpty } ?? -1) + 1))
    }

    /// A terminal with no one to answer: what it would send is dropped.
    private final class Headless: TerminalDelegate {
        static let shared = Headless()
        func send(source: Terminal, data: ArraySlice<UInt8>) {}
    }

    func makeCoordinator() -> Coordinator { Coordinator(model: model, opens: sample == nil) }

    func makeNSView(context: Context) -> TerminalView {
        let terminal = Self.terminal()
        terminal.terminalDelegate = context.coordinator
        if let sample {
            terminal.feed(text: sample)
        } else {
            model.output = { [weak terminal] data in terminal?.feed(byteArray: ArraySlice(data)) }
        }
        return terminal
    }

    func updateNSView(_ terminal: TerminalView, context: Context) {}

    @MainActor
    final class Coordinator: NSObject, TerminalViewDelegate {
        let model: VmSessionModel
        private var opens: Bool

        init(model: VmSessionModel, opens: Bool) {
            self.model = model
            self.opens = opens
        }

        nonisolated func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            MainActor.assumeIsolated {
                guard newCols > 0, newRows > 0 else { return }
                if opens {
                    opens = false
                    Task { await model.open(cols: newCols, rows: newRows) }
                } else {
                    model.resize(cols: newCols, rows: newRows)
                }
            }
        }

        nonisolated func send(source: TerminalView, data: ArraySlice<UInt8>) {
            let typed = Data(data)
            MainActor.assumeIsolated { model.type(typed) }
        }

        nonisolated func setTerminalTitle(source: TerminalView, title: String) {}
        nonisolated func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        nonisolated func scrolled(source: TerminalView, position: Double) {}
        nonisolated func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }
}

// MARK: - Watch

/// What a Watch window's controls do beyond its session: keep the picture shown, and fill the screen.
public struct VmWatchActions {
    public var keepScreenshot: (Data) -> Void
    public var toggleFullScreen: () -> Void

    public init(keepScreenshot: @escaping (Data) -> Void = { _ in }, toggleFullScreen: @escaping () -> Void = {}) {
        self.keepScreenshot = keepScreenshot
        self.toggleFullScreen = toggleFullScreen
    }
}

/// A Mac VM's Watch window: its desktop, or the front app's window, about once a second while the window is open. With
/// "Control it yourself", confirmed, the person's pointer and keys go to the VM until they give it back or close the
/// window; meanwhile a run that needs the desktop waits, and the window says so.
public struct VmWatchWindowView: View {
    public var componentName = "vm-watch-window-view"

    @ObservedObject var model: VmSessionModel
    /// The run the window was opened from: "SY-61 QA · Walk the steps".
    let detail: String?
    let isFullScreen: Bool
    let actions: VmWatchActions
    @State private var confirming = false
    @Environment(\.offscreenSnapshot) private var offscreenSnapshot

    public init(model: VmSessionModel, detail: String?, isFullScreen: Bool = false, actions: VmWatchActions = VmWatchActions()) {
        self.model = model
        self.detail = detail
        self.isFullScreen = isFullScreen
        self.actions = actions
    }

    public var body: some View { componentBody.componentElement(named: componentName) }

    @ViewBuilder private var componentBody: some View {
        VStack(spacing: 0) {
            VmSessionBar(title: model.vm, detail: detail) { controls }
            HairlineDivider()
            canvas
        }
        .background(DesignTokens.Surface.window.color)
        .accessibilityElement(children: .contain)
        .confirmationDialog(VmSessionModel.confirmTitle, isPresented: $confirming, titleVisibility: .visible) {
            Button(VmSessionModel.confirmButton) { model.takeControl() }
                .directorButton(.primary)
            Button("Cancel", role: .cancel) {}
                .directorButton(.quiet)
                .keyboardShortcut(.defaultAction)
        } message: {
            Text(VmSessionModel.confirmMessage)
        }
    }

    private var open: Bool { model.state == .open }

    @ViewBuilder private var controls: some View {
        if open {
            // While the person holds the desktop all of it shows: their pointer is placed on it.
            if !model.desktop.controlled {
                SegmentedControl(
                    VmSessionModel.viewTitle, selection: Binding(get: { model.view }, set: model.show),
                    segments: VmWatchView.allCases.map { Segment($0, $0.title) }, size: .small
                )
                .qaName("vm-watch-view")
            }
            if let picture = model.picture {
                IconButton("camera", help: VmSessionModel.screenshotTitle, size: .small) { actions.keepScreenshot(picture) }
                    .qaName("vm-watch-screenshot")
            }
            IconButton(
                "hand.raised", help: model.desktop.controlled ? VmSessionModel.controlRelease : VmSessionModel.controlTitle, size: .small,
                isOn: Binding(get: { model.desktop.controlled }, set: { take in take ? (confirming = true) : model.releaseControl() })
            )
            .qaName("vm-watch-control")
        }
        FullScreenButton(isFullScreen: isFullScreen, toggle: actions.toggleFullScreen)
            .qaName("vm-watch-full-screen")
    }

    @ViewBuilder private var canvas: some View {
        ZStack(alignment: .top) {
            DesignTokens.Surface.sunken.color
            if let notice = model.state.notice {
                VmSessionNotice(text: notice)
            } else if let picture = model.picture, let image = NSImage(data: picture) {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .overlay {
                        if model.desktop.controlled, !offscreenSnapshot {
                            DesktopHands(send: model.send)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityLabel("The desktop of \(model.vm)")
            } else {
                VmSessionNotice(text: VmSessionModel.noPictureYet)
            }
            if let floatingNote = floatingNote {
                HStack(spacing: DesignTokens.Space.s2) {
                    StatusDot(.you)
                    Text(floatingNote)
                        .textStyle(.secondary)
                }
                .padding(.horizontal, DesignTokens.Space.s3)
                .padding(.vertical, DesignTokens.Space.s2)
                .glassBackground(in: Capsule())
                .padding(DesignTokens.Space.s3)
                .accessibilityElement(children: .combine)
            }
        }
        .clipped()
        .inDarkAppearance()
    }

    /// What floats over the picture: a run waiting for the desktop the person holds, why control was not given, the
    /// agent's notice, or a send the VM did not take.
    private var floatingNote: String? {
        guard open else { return nil }
        if model.desktop.controlled, model.desktop.runWaiting { return VmSessionModel.runWaitingText }
        return model.desktop.note ?? model.failure
    }
}

extension VmWatchWindowView: NamedComponent {}

/// Over the picture while the person holds the desktop: their pointer, scroll and keys, as fractions of the picture.
struct DesktopHands: NSViewRepresentable {
    let send: (VmDesktopEvent) -> Void

    func makeNSView(context: Context) -> HandsView {
        let view = HandsView()
        view.send = send
        DispatchQueue.main.async { view.window?.makeFirstResponder(view) }
        return view
    }

    func updateNSView(_ view: HandsView, context: Context) {
        view.send = send
    }

    final class HandsView: NSView {
        var send: (VmDesktopEvent) -> Void = { _ in }
        /// A move goes at most this often: each is a request.
        static let moveEvery: TimeInterval = 0.05
        private var lastMove = Date.distantPast

        override var isFlipped: Bool { true }
        override var acceptsFirstResponder: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self))
        }

        private func at(_ event: NSEvent) -> (x: Double, y: Double) {
            let point = convert(event.locationInWindow, from: nil)
            return (Double(point.x / max(bounds.width, 1)), Double(point.y / max(bounds.height, 1)))
        }

        private func pointer(_ kind: VmDesktopEvent.Kind, _ event: NSEvent, right: Bool = false) {
            let (x, y) = at(event)
            let clicks = kind == .move ? nil : event.clickCount
            send(.pointer(kind, x: x, y: y, rightButton: right, clicks: clicks))
        }

        override func mouseDown(with event: NSEvent) {
            window?.makeFirstResponder(self)
            pointer(.down, event)
        }

        override func mouseUp(with event: NSEvent) { pointer(.up, event) }
        override func rightMouseDown(with event: NSEvent) { pointer(.down, event, right: true) }
        override func rightMouseUp(with event: NSEvent) { pointer(.up, event, right: true) }
        override func mouseDragged(with event: NSEvent) { move(event) }
        override func rightMouseDragged(with event: NSEvent) { move(event) }
        override func mouseMoved(with event: NSEvent) { move(event) }

        private func move(_ event: NSEvent) {
            guard Date().timeIntervalSince(lastMove) >= Self.moveEvery else { return }
            lastMove = Date()
            pointer(.move, event)
        }

        override func scrollWheel(with event: NSEvent) {
            send(.scroll(dx: Double(event.scrollingDeltaX), dy: Double(event.scrollingDeltaY)))
        }

        /// Command keys go to the VM too, never to this app's menu, while the person holds the desktop: Command-W
        /// closes the VM's window. Closing this one takes its close button.
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard window?.firstResponder === self else { return false }
            key(event, down: event.type == .keyDown)
            return true
        }

        override func keyDown(with event: NSEvent) { key(event, down: true) }
        override func keyUp(with event: NSEvent) { key(event, down: false) }

        private func key(_ event: NSEvent, down: Bool) {
            send(.key(code: Int(event.keyCode), down: down, modifiers: Self.modifiers(event.modifierFlags)))
        }

        static func modifiers(_ flags: NSEvent.ModifierFlags) -> [String] {
            [(NSEvent.ModifierFlags.command, "command"), (.shift, "shift"), (.option, "option"), (.control, "control")]
                .compactMap { flags.contains($0.0) ? $0.1 : nil }
        }
    }
}

// MARK: - A Linux VM's Watch

/// A Linux VM's Watch window: the newest picture the run's QA pass kept, read again while the window is open. The VM
/// has no desktop to watch live nor to take.
public struct RunPictureWindowView: View {
    public var componentName = "run-picture-window-view"

    @ObservedObject var model: RunPictureModel
    let detail: String?
    let isFullScreen: Bool
    let actions: VmWatchActions

    public init(model: RunPictureModel, detail: String?, isFullScreen: Bool = false, actions: VmWatchActions = VmWatchActions()) {
        self.model = model
        self.detail = detail
        self.isFullScreen = isFullScreen
        self.actions = actions
    }

    public var body: some View { componentBody.componentElement(named: componentName) }

    @ViewBuilder private var componentBody: some View {
        VStack(spacing: 0) {
            VmSessionBar(title: model.vm, detail: detail) {
                if let picture = model.picture {
                    IconButton("camera", help: VmSessionModel.screenshotTitle, size: .small) { actions.keepScreenshot(picture) }
                        .qaName("run-picture-screenshot")
                }
                FullScreenButton(isFullScreen: isFullScreen, toggle: actions.toggleFullScreen)
                    .qaName("run-picture-full-screen")
            }
            HairlineDivider()
            ZStack {
                DesignTokens.Surface.sunken.color
                if let picture = model.picture, let image = NSImage(data: picture) {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .accessibilityLabel("The run's newest picture on \(model.vm)")
                } else if let notice = model.notice {
                    VmSessionNotice(text: notice)
                }
            }
            .clipped()
            .inDarkAppearance()
        }
        .background(DesignTokens.Surface.window.color)
        .accessibilityElement(children: .contain)
    }
}

extension RunPictureWindowView: NamedComponent {}
