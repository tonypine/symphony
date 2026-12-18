import AppKit
import SwiftUI
import XCTest
@testable import SymphonyBarCore
@testable import SymphonyBarUI

/// Settings › Symphony › Address as it draws: a row per field and per address, each one line, a failure's sentence
/// under its own row, and no "Webhooks arrive at" or "Hosts enrol at" row while Symphony has no address.
@MainActor
final class SymphonyAddressBlockViewTests: XCTestCase {
    private let tailnet = SymphonyAddressChoice(via: "tailscale", accountID: "pac_t", label: "Tailscale · main", hostname: "mac.tail1234.ts.net")
    private let cloudflare = SymphonyAddressChoice(via: "cloudflare", accountID: "dpa_c", label: "Cloudflare · main", zones: ["example.net"])

    private func height(_ view: some View) -> Double {
        let host = NSHostingView(rootView: view.frame(width: 640))
        host.layoutSubtreeIfNeeded()
        return Double(host.fittingSize.height)
    }

    private func block(_ read: SymphonyAddressRead, _ draft: SymphonyAddressDraft) -> some View {
        SymphonyAddressBlockView(block: SymphonyAddressBlock(read: read, draft: draft), actions: .none)
    }

    func testACloudflareChoiceAddsItsZoneAndSubdomainRowsAndAFailureOnlyItsSentence() {
        let tailscale = height(block(SymphonyAddressRead(choices: [tailnet, cloudflare]), SymphonyAddressDraft(choiceID: tailnet.id)))
        let domain = height(
            block(SymphonyAddressRead(choices: [tailnet, cloudflare]), SymphonyAddressDraft(choiceID: cloudflare.id, zone: "example.net", subdomain: "symphony"))
        )
        XCTAssertGreaterThan(domain, tailscale, "Domain and Subdomain take the Limits row's place, and one more")

        let up = SymphonyAddress(id: "pad_1", via: "tailscale", accountID: "pac_t", hostname: "mac.tail1234.ts.net", state: .active, checks: ["funnel": true, "reachable": true])
        var down = up
        down.reason = "Funnel isn't allowed for this Mac: allow it in the tailnet's policy, in Tailscale's admin console."
        let draft = SymphonyAddressDraft(choiceID: tailnet.id)
        let healthy = height(block(SymphonyAddressRead(active: up, choices: [tailnet]), draft))
        let failing = height(block(SymphonyAddressRead(active: down, choices: [tailnet]), draft))
        XCTAssertGreaterThan(failing, healthy, "the sentence shows under the address's row")
        XCTAssertLessThan(failing - healthy, 3 * DesignTokens.SettingsRow.verticalPadding + 40, "and nothing else grows")
    }

    func testNoAccountOffersInfrastructuresAddAndNoAddressDrawsNoConsumerRow() {
        var opened = 0
        let view = SymphonyAddressBlockView(
            block: SymphonyAddressBlock(read: SymphonyAddressRead(), draft: SymphonyAddressDraft()), actions: SymphonyAddressActions(openInfrastructure: { opened += 1 })
        )
        XCTAssertGreaterThan(height(view), 0)
        view.actions.openInfrastructure()
        XCTAssertEqual(opened, 1)

        XCTAssertEqual(height(SymphonyAddressConsumerRow(SymphonyAddressBlock.webhooksLabel, url: nil)), 0)
        XCTAssertGreaterThan(height(SymphonyAddressConsumerRow(SymphonyAddressBlock.webhooksLabel, url: "https://symphony.example.net")), 0)
    }
}
