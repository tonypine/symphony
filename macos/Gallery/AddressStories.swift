import SwiftUI
import SymphonyBarCore
import SymphonyBarUI

// Settings › Symphony › Address: Symphony's public address, as the block draws it. Tailscale up; Cloudflare picked
// while Tailscale is up (Switch); a switch bringing a Cloudflare name up, getting cloudflared, then creating the tunnel;
// a switch that failed and left the tunnel for Symphony to delete; hosts Symphony didn't wait for; that name failing its
// check from outside, the
// Tailscale address still up; Cloudflare up with the old address kept up while two hosts move, then for one that
// didn't, then for two runs still reporting to it; Cloudflare up with Linear's webhook not moved; the active address down (Check again); no network or domain
// account yet. Then the rows the GitHub and Linear blocks and the
// Infrastructure page draw from it.

private let addressTailnet = SymphonyAddressChoice(
    via: "tailscale", accountID: "pac_01M8X7T", label: "Tailscale · tonypine", hostname: "tonys-mac.tail1234.ts.net"
)
private let addressCloudflare = SymphonyAddressChoice(
    via: "cloudflare", accountID: "dpa_01M8X6E", label: "Cloudflare · tonypine", zones: ["tp.dev.br", "mayor.com.br"]
)
private let addressChoices = [addressTailnet, addressCloudflare]

private func funnelAddress(state: SymphonyAddress.State = .active, reason: String? = nil) -> SymphonyAddress {
    SymphonyAddress(
        id: "pad_1", via: "tailscale", accountID: addressTailnet.accountID, hostname: "tonys-mac.tail1234.ts.net", state: state, reason: reason,
        checks: ["funnel": true, "reachable": reason == nil]
    )
}

private func tunnelAddress(
    state: SymphonyAddress.State, checks: [String: Bool], reason: String? = nil, step: String? = nil, leftBehind: [String] = [],
    cleanupError: String? = nil, cleanupStopped: Bool = false
) -> SymphonyAddress {
    SymphonyAddress(
        id: "pad_2", via: "cloudflare", accountID: addressCloudflare.accountID, hostname: "symphony.tp.dev.br", zone: "tp.dev.br",
        subdomain: "symphony", state: state, reason: reason, step: step, leftBehind: leftBehind, cleanupError: cleanupError,
        cleanupStopped: cleanupStopped, checks: checks
    )
}

private let cloudflareDraft = SymphonyAddressDraft(choiceID: addressCloudflare.id, zone: "tp.dev.br", subdomain: "symphony")
private let tailnetDraft = SymphonyAddressDraft(choiceID: addressTailnet.id)

/// The block's states, by name.
let addressStates: [(name: String, block: SymphonyAddressBlock)] = {
    let connected = ["tunnel": true, "dns": true, "reachable": true]
    var notMoved = tunnelAddress(state: .active, checks: connected)
    notMoved.consumers = [
        "github": .init(result: "moved"), "hosts": .init(result: "moved"),
        "linear": .init(result: "failed", reason: "Linear's API key needs a workspace admin"),
    ]
    var hostsMoving = tunnelAddress(state: .active, checks: connected)
    hostsMoving.consumers = [
        "github": .init(result: "moved"), "linear": .init(result: "moved"), "hosts": .init(result: "moving", waiting: ["tp-linux-1", "tp-windows"]),
    ]
    var hostLate = hostsMoving
    hostLate.consumers["hosts"] = .init(result: "failed", reason: "tp-windows hasn't moved", waiting: ["tp-windows"])
    var hostsSkipped = tunnelAddress(state: .active, checks: connected)
    hostsSkipped.consumers = [
        "github": .init(result: "moved"), "linear": .init(result: "moved"),
        "hosts": .init(result: "moved", skipped: [.init(name: "tp-linux-2", why: "gone")]),
    ]
    var runsGoing = hostsMoving
    runsGoing.consumers["hosts"] = .init(result: "moved")
    runsGoing.consumers["runs"] = .init(result: "moving", waiting: ["TP-1530", "TP-1531"])
    return [
        ("tailscale-up", SymphonyAddressBlock(read: SymphonyAddressRead(active: funnelAddress(), choices: addressChoices), draft: tailnetDraft)),
        ("cloudflare-picked", SymphonyAddressBlock(read: SymphonyAddressRead(active: funnelAddress(), choices: addressChoices), draft: cloudflareDraft)),
        (
            "switching",
            SymphonyAddressBlock(
                read: SymphonyAddressRead(
                    active: funnelAddress(), pending: tunnelAddress(state: .bringingUp, checks: ["tunnel": true, "dns": true]), choices: addressChoices
                ),
                draft: cloudflareDraft
            )
        ),
        (
            "getting-cloudflared",
            SymphonyAddressBlock(
                read: SymphonyAddressRead(
                    active: funnelAddress(), pending: tunnelAddress(state: .bringingUp, checks: [:], step: "Getting cloudflared"), choices: addressChoices
                ),
                draft: cloudflareDraft
            )
        ),
        (
            "creating-tunnel",
            SymphonyAddressBlock(
                read: SymphonyAddressRead(
                    active: funnelAddress(), pending: tunnelAddress(state: .bringingUp, checks: [:], step: "Creating the tunnel"), choices: addressChoices
                ),
                draft: cloudflareDraft
            )
        ),
        (
            "failed-left-behind",
            SymphonyAddressBlock(
                read: SymphonyAddressRead(
                    active: funnelAddress(),
                    pending: tunnelAddress(state: .failed, checks: [:], reason: "Tunnel not connected", leftBehind: ["the tunnel"]),
                    choices: addressChoices
                ),
                draft: cloudflareDraft
            )
        ),
        (
            "failed-cleanup-stopped",
            SymphonyAddressBlock(
                read: SymphonyAddressRead(
                    active: funnelAddress(),
                    pending: tunnelAddress(
                        state: .failed, checks: [:], reason: "Tunnel not connected", leftBehind: ["the tunnel"],
                        cleanupError: "The API token may not delete the tunnel (403).", cleanupStopped: true
                    ),
                    choices: addressChoices
                ),
                draft: cloudflareDraft
            )
        ),
        (
            "hosts-skipped",
            SymphonyAddressBlock(read: SymphonyAddressRead(active: hostsSkipped, choices: addressChoices), draft: cloudflareDraft)
        ),
        (
            "check-failed",
            SymphonyAddressBlock(
                read: SymphonyAddressRead(
                    active: funnelAddress(),
                    pending: tunnelAddress(
                        state: .failed, checks: ["tunnel": true, "dns": true, "reachable": false],
                        reason: "DNS points elsewhere"
                    ),
                    choices: addressChoices
                ),
                draft: cloudflareDraft
            )
        ),
        (
            "hosts-moving",
            SymphonyAddressBlock(
                read: SymphonyAddressRead(active: hostsMoving, retiring: [funnelAddress(state: .retiring)], choices: addressChoices), draft: cloudflareDraft
            )
        ),
        (
            "host-not-moved",
            SymphonyAddressBlock(
                read: SymphonyAddressRead(active: hostLate, retiring: [funnelAddress(state: .retiring)], choices: addressChoices), draft: cloudflareDraft
            )
        ),
        (
            "runs-going",
            SymphonyAddressBlock(
                read: SymphonyAddressRead(active: runsGoing, retiring: [funnelAddress(state: .retiring)], choices: addressChoices), draft: cloudflareDraft
            )
        ),
        (
            "webhook-not-moved",
            SymphonyAddressBlock(
                read: SymphonyAddressRead(active: notMoved, choices: addressChoices), draft: cloudflareDraft
            )
        ),
        (
            "down",
            SymphonyAddressBlock(
                read: SymphonyAddressRead(
                    active: funnelAddress(reason: "Funnel off"),
                    choices: addressChoices
                ),
                draft: tailnetDraft
            )
        ),
        ("refused", SymphonyAddressBlock(read: SymphonyAddressRead(choices: addressChoices), draft: tailnetDraft, refusal: "Tailscale isn't running on this Mac.")),
        ("no-account", SymphonyAddressBlock(read: SymphonyAddressRead(), draft: SymphonyAddressDraft())),
    ]
}()

/// The block as Settings draws it, at the page's widest.
@MainActor
func addressSettings(_ block: SymphonyAddressBlock) -> some View {
    SymphonyAddressBlockView(block: block, actions: .none)
        .padding(DesignTokens.SettingsRow.pageInset)
        .frame(width: CGFloat(DesignTokens.SettingsRow.pageMaxWidth + 2 * DesignTokens.SettingsRow.pageInset), alignment: .leading)
        .background(DesignTokens.Surface.window.color)
}

/// "Webhooks arrive at" in a GitHub updates group, and "Hosts enrol at" in its own, as their pages draw them.
@MainActor
func addressConsumers() -> some View {
    VStack(alignment: .leading, spacing: CGFloat(DesignTokens.SettingsRow.groupsGap)) {
        SettingsGroup("GitHub updates") {
            SettingsRow("Safety-net check every") { Text("5 min").textStyle(.body) }
            SymphonyAddressConsumerRow(SymphonyAddressBlock.webhooksLabel, url: "https://symphony.tp.dev.br")
        }
        SettingsGroup { SymphonyAddressConsumerRow(SymphonyAddressBlock.hostsLabel, url: "https://symphony.tp.dev.br") }
    }
    .padding(DesignTokens.SettingsRow.pageInset)
    .frame(width: CGFloat(DesignTokens.SettingsRow.pageMaxWidth + 2 * DesignTokens.SettingsRow.pageInset), alignment: .leading)
    .background(DesignTokens.Surface.window.color)
}
