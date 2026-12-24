import AppKit
import SwiftUI
import SymphonyBarCore
import SymphonyBarUI

// A VM's Shell and Watch windows (R8), as the infrastructure prototype draws them: a shell, and one that ended; a Mac's
// desktop watched, before its first picture, held by the person while a run waits for it, and refused; a Linux VM's
// QA pictures.

/// What a shell on a Linux VM shows after a few commands.
private let shellSample = """
    Linux linux-1 6.8.0-49-generic #49-Ubuntu SMP aarch64

    symphony@linux-1:~$ uptime\r
     12:04:11 up 3 days,  2:17,  1 user,  load average: 0.42, 0.37, 0.31\r
    symphony@linux-1:~$ ls /srv/symphony/runs\r
    SY-58-coding-2  SY-61-qa-1\r
    symphony@linux-1:~$ df -h /\r
    Filesystem      Size  Used Avail Use% Mounted on\r
    /dev/vda1       118G   41G   72G  37% /\r
    symphony@linux-1:~$ \r
    """.replacingOccurrences(of: "\n", with: "\r\n")

/// The run a Watch window was opened from, as its bar names it.
private let watchedRun = "SY-61 QA · Walk the story"

/// The size the windows open at.
private let shellWindow = CGSize(width: 820, height: 520)
private let watchWindow = CGSize(width: 1100, height: 760)

/// A picture of a VM's desktop: the Symphony app on it, as a QA pass sees it, drawn by the gallery's own screen.
@MainActor
private func desktopPicture(appWindow: Bool = false) -> Data {
    let app = infrastructureScreen(galleryInfrastructurePage("infrastructure-vms"), selection: "pac_owned", tab: .runs, window: 1100)
        .frame(width: 1100, height: 700, alignment: .top)
    let desktop = ZStack(alignment: .top) {
        LinearGradient(colors: [Color(red: 0.16, green: 0.24, blue: 0.42), Color(red: 0.42, green: 0.30, blue: 0.52)], startPoint: .top, endPoint: .bottom)
        app.clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.row)).padding(.top, DesignTokens.Space.s8)
    }
    .frame(width: 1440, height: 900)
    let shown = appWindow ? AnyView(app) : AnyView(desktop)
    let renderer = ImageRenderer(content: shown.environment(\.colorScheme, .light).environment(\.offscreenSnapshot, true))
    renderer.scale = 1
    guard let image = renderer.cgImage else { return Data() }
    return NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.8]) ?? Data()
}

@MainActor
private func sized(_ view: some View, _ size: CGSize) -> some View {
    view.environment(\.offscreenSnapshot, true).frame(width: size.width, height: size.height)
}

/// The windows' states, by name.
@MainActor
func vmSessionStories() -> [(name: String, view: AnyView)] {
    let open = VmSessionModel.State.open
    return [
        ("vm-shell", AnyView(sized(VmShellWindowView(model: .showing(vm: HostLabel("linux-1", system: .linux), kind: .shell, state: open), sample: shellSample), shellWindow))),
        (
            "vm-shell-ended",
            AnyView(sized(VmShellWindowView(model: .showing(vm: HostLabel("linux-1", system: .linux), kind: .shell, state: .ended("The shell ended with status 130.")), sample: shellSample), shellWindow))
        ),
        ("vm-watch-opening", AnyView(sized(VmWatchWindowView(model: .showing(vm: HostLabel("macos-1", system: .macos), kind: .watch, state: open), detail: watchedRun), watchWindow))),
        (
            "vm-watch",
            AnyView(sized(VmWatchWindowView(model: .showing(vm: HostLabel("macos-1", system: .macos), kind: .watch, state: open, picture: desktopPicture()), detail: watchedRun), watchWindow))
        ),
        (
            "vm-watch-app-window",
            AnyView(sized(
                VmWatchWindowView(model: .showing(vm: HostLabel("macos-1", system: .macos), kind: .watch, state: open, picture: desktopPicture(appWindow: true), view: .app), detail: watchedRun),
                watchWindow
            ))
        ),
        (
            "vm-watch-controlled-run-waiting",
            AnyView(sized(
                VmWatchWindowView(
                    model: .showing(vm: HostLabel("macos-1", system: .macos), kind: .watch, state: open, picture: desktopPicture(), desktop: VmDesktopState(runWaiting: true, controlled: true)),
                    detail: watchedRun
                ),
                watchWindow
            ))
        ),
        (
            "vm-watch-control-refused",
            AnyView(sized(
                VmWatchWindowView(
                    model: .showing(
                        vm: HostLabel("macos-1", system: .macos), kind: .watch, state: open, picture: desktopPicture(),
                        desktop: VmDesktopState(refusal: "This VM has no input helper yet: recreate it to control its desktop.")
                    ),
                    detail: watchedRun
                ),
                watchWindow
            ))
        ),
        (
            "vm-watch-refused",
            AnyView(sized(
                VmWatchWindowView(model: .showing(vm: HostLabel("macos-1", system: .macos), kind: .watch, state: .refused("macos-1's agent is not connected to Symphony.")), detail: watchedRun),
                watchWindow
            ))
        ),
        (
            "vm-watch-linux",
            AnyView(sized(RunPictureWindowView(model: .showing(vm: HostLabel("linux-1", system: .linux), runID: "SY-63-qa-1", picture: desktopPicture(appWindow: true), notice: nil), detail: "SY-63 QA · Walk the story"), watchWindow))
        ),
        (
            "vm-watch-linux-none",
            AnyView(sized(RunPictureWindowView(model: .showing(vm: HostLabel("linux-1", system: .linux), runID: "SY-63-qa-1", picture: nil, notice: RunPictureModel.noPictureText), detail: "SY-63 QA · Start the app"), watchWindow))
        ),
    ]
}
