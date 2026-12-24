// How a host is named wherever the app names one: its system's icon, its name, and its machine's name when another host has
// the same one; and a pop-up of hosts, at rest and open.
import SwiftUI
import SymphonyBarCore
import SymphonyBarUI

private let galleryHosts = [
    HostLabel("studio-mac", system: .macos), HostLabel("tony-pc", system: .windows), HostLabel("sites", system: .linux),
    HostLabel("symphony-host", system: .linux, machine: "tony-pc"), HostLabel("symphony-host", system: .macos, machine: "studio-mac"),
    HostLabel("br-se1-b"),
]

/// Each of the hosts on a line of its own, in `style`.
@MainActor
private func hostLines(_ style: DesignTokens.TypeStyle) -> AnyView {
    AnyView(
        VStack(alignment: .leading, spacing: DesignTokens.Space.s2) {
            ForEach(Array(galleryHosts.enumerated()), id: \.offset) { _, host in HostLabelView(host, style: style) }
        }
    )
}

@MainActor
private func hostPopUp(open: Bool) -> AnyView {
    AnyView(
        PopUp(
            nil, selection: .constant(3), choices: galleryHosts.enumerated().map { PopUpChoice($0, host: $1) }, size: .small, accessibilityLabel: "Host",
            drawnOpen: open
        )
        .fixedSize()
    )
}

@MainActor
let hostLabelStories: [ComponentStory] = [
    ComponentStory(component: "host-label", id: "body", title: "Host label", width: 260, height: 170, draw: { hostLines(.body) }),
    ComponentStory(component: "host-label", id: "row-title", title: "Host label", width: 260, height: 170, draw: { hostLines(.rowTitle) }),
    ComponentStory(component: "host-label", id: "heading", title: "Host label", width: 280, height: 180, draw: { hostLines(.heading) }),
    ComponentStory(component: "host-label", id: "no-room", title: "Host label", width: 160, height: 24, draw: {
        AnyView(HostLabelView(HostLabel("Android builds and emulators", system: .linux, machine: "tony-pc")).frame(width: 150, alignment: .leading))
    }),
    ComponentStory(component: "host-label", id: "pop-up", title: "Host label", width: 260, height: 40, draw: { hostPopUp(open: false) }),
    ComponentStory(component: "host-label", id: "pop-up-open", title: "Host label", width: 280, height: 240, draw: { hostPopUp(open: true) }),
]
