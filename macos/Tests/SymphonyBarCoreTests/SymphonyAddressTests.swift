import XCTest
@testable import SymphonyBarCore

/// Settings › Symphony › Address: the read as `SymphonyAddressRead` decodes it, the block's rows in each state, and a
/// switch through the control route against fake answers and the director-app fixtures.
@MainActor
final class SymphonyAddressTests: XCTestCase {
    private static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/director-app", isDirectory: true)

    private let tailnet = SymphonyAddressChoice(via: "tailscale", accountID: "pac_t", label: "Tailscale · main", hostname: "mac.tail1234.ts.net")
    private let cloudflare = SymphonyAddressChoice(via: "cloudflare", accountID: "dpa_c", label: "Cloudflare · main", zones: ["example.net", "cycle.app"])

    private func active(_ hostname: String = "mac.tail1234.ts.net", via: String = "tailscale", reason: String? = nil) -> SymphonyAddress {
        SymphonyAddress(
            id: "pad_1", via: via, accountID: via == "tailscale" ? "pac_t" : "dpa_c", hostname: hostname,
            zone: via == "tailscale" ? nil : "example.net", subdomain: via == "tailscale" ? nil : "symphony", state: .active, reason: reason,
            checks: via == "tailscale" ? ["funnel": true, "reachable": true] : ["tunnel": true, "dns": true, "reachable": true]
        )
    }

    func testTheFixtureReadsAsAnActiveTailscaleAddressWithBothChoices() throws {
        let data = try Data(contentsOf: Self.fixtures.appendingPathComponent("_base/api/v1/infrastructure/address.json"))
        let read = try XCTUnwrap(SymphonyAddressRead.decode(data))
        XCTAssertEqual(read.publicURL, "https://studio-mac.tail1234.ts.net")
        XCTAssertEqual(read.active?.state, .active)
        XCTAssertEqual(read.active?.consumers["github"], SymphonyAddress.Consumer(result: "moved"))
        XCTAssertEqual(read.choices.map(\.id), ["tailscale:pac_01M8X7T", "cloudflare:dpa_01M8X6E"])
        XCTAssertEqual(read.choices.last?.zones, ["example.com", "cycle.app"])
        XCTAssertEqual(read.funnelPorts, [443, 8443, 10000])
        XCTAssertNil(read.pending)

        let empty = try Data(contentsOf: Self.fixtures.appendingPathComponent("infrastructure-empty/api/v1/infrastructure/address.json"))
        XCTAssertEqual(SymphonyAddressRead.decode(empty), SymphonyAddressRead(funnelPorts: [443, 8443, 10000]))
        XCTAssertNil(SymphonyAddressRead.decode(Data("[]".utf8)))
        // A state this app doesn't know reads as no address, not as a wrong one.
        let unknown = #"{"active":{"id":"pad_1","via":"tailscale","hostname":"h","state":"paused"}}"#
        XCTAssertEqual(SymphonyAddressRead.decode(Data(unknown.utf8)), SymphonyAddressRead(funnelPorts: []))
    }

    func testASwitchNamesItsStepAndAFailureWhatItLeftForSymphonyToDelete() throws {
        let json = #"""
        {"active":{"id":"pad_1","via":"cloudflare","hostname":"symphony.example.net","state":"active",
          "consumers":{"hosts":{"result":"moved","skipped":[{"id":"hst_1","name":"tp-linux","why":"gone"},
                                                          {"id":"hst_2","name":"tp-windows","why":"declined: unknown command"}]}}},
         "pending":{"id":"pad_2","via":"cloudflare","hostname":"s.example.net","state":"bringing_up","step":"Creating the tunnel",
          "left_behind":[],"cleanup_error":null,"cleanup_stopped":false}}
        """#
        let read = try XCTUnwrap(SymphonyAddressRead.decode(Data(json.utf8)))
        let pending = try XCTUnwrap(read.pending)
        XCTAssertEqual(pending.step, "Creating the tunnel")
        XCTAssertEqual(SymphonyAddressBlock.stateRow(pending).value, "Creating the tunnel")
        XCTAssertEqual(SymphonyAddressBlock.stateRow(pending).status, .working)

        var failed = pending
        failed.state = .failed
        failed.step = nil
        failed.reason = "Tunnel not connected"
        XCTAssertEqual(SymphonyAddressBlock.stateRow(failed).value, "Tunnel not connected")
        failed.leftBehind = ["the tunnel"]
        XCTAssertEqual(SymphonyAddressBlock.stateRow(failed).value, "Tunnel not connected · Left the tunnel; Symphony deletes it")
        failed.leftBehind = ["the DNS record of s.example.net", "the tunnel"]
        XCTAssertEqual(
            SymphonyAddressBlock.stateRow(failed).value, "Tunnel not connected · Left the DNS record of s.example.net, the tunnel; Symphony deletes them"
        )
        failed.leftBehind = ["the tunnel"]
        failed.cleanupError = "The API token may not delete the tunnel (403)."
        XCTAssertEqual(
            SymphonyAddressBlock.stateRow(failed).value,
            "Tunnel not connected · Left the tunnel (The API token may not delete the tunnel (403)); Symphony deletes it"
        )
        failed.cleanupStopped = true
        XCTAssertEqual(
            SymphonyAddressBlock.stateRow(failed).value,
            "Tunnel not connected · Couldn't delete the tunnel: The API token may not delete the tunnel (403); delete it in Cloudflare"
        )
        failed.step = "Cleaning up"
        XCTAssertEqual(SymphonyAddressBlock.stateRow(failed).value, "Tunnel not connected · Cleaning up")

        let block = SymphonyAddressBlock(read: read, draft: SymphonyAddressDraft())
        XCTAssertEqual(
            block.consumerRows,
            [.init(id: "skipped", label: "Hosts not moved", reason: "tp-linux (silent 7 days), tp-windows (declined: unknown command)")]
        )
    }

    func testTheStateRowsSayWhatIsUpInOneLineAndAFailureItsCauseInItsPlace() {
        let up = SymphonyAddressBlock.stateRow(active())
        XCTAssertEqual(up.value, "Funnel on · reachable from outside")
        XCTAssertEqual(up.status, .done)
        XCTAssertFalse(up.isProblem)

        let tunnel = SymphonyAddressBlock.stateRow(active("symphony.example.net", via: "cloudflare"))
        XCTAssertEqual(tunnel.value, "Tunnel connected · DNS record set · reachable from outside")

        let down = SymphonyAddressBlock.stateRow(active(reason: "Funnel off"))
        XCTAssertEqual(down.value, "Funnel off")
        XCTAssertEqual(down.status, .problem)
        XCTAssertTrue(down.isProblem)

        var coming = active("symphony.example.net", via: "cloudflare")
        coming.state = .bringingUp
        coming.checks = [:]
        XCTAssertEqual(SymphonyAddressBlock.stateRow(coming).value, "Bringing it up")
        XCTAssertTrue(SymphonyAddressBlock.stateRow(coming).live)
        coming.checks = ["tunnel": true, "dns": true]
        XCTAssertEqual(SymphonyAddressBlock.stateRow(coming).value, "Tunnel connected · DNS record set · checking from outside")

        var failed = coming
        failed.state = .failed
        failed.reason = "DNS points elsewhere"
        XCTAssertEqual(SymphonyAddressBlock.stateRow(failed).value, "DNS points elsewhere")
        XCTAssertTrue(SymphonyAddressBlock.stateRow(failed).isProblem)
        failed.reason = nil
        XCTAssertEqual(SymphonyAddressBlock.stateRow(failed).value, "Failed")
        failed.reason = "DNS points elsewhere"

        var retiring = active()
        retiring.state = .retiring
        XCTAssertEqual(SymphonyAddressBlock.stateRow(retiring).status, .idle)
        XCTAssertEqual(SymphonyAddressBlock.stateRow(retiring).value, "Still up")
        retiring.reason = "Not taken down: Tailscale refused to change Funnel."
        XCTAssertEqual(SymphonyAddressBlock.stateRow(retiring).status, .problem)
        XCTAssertEqual(SymphonyAddressBlock.stateRow(retiring).value, "Not taken down: Tailscale refused to change Funnel.")
        retiring.state = .retired
        XCTAssertEqual(SymphonyAddressBlock.stateRow(retiring).value, "Taken down")

        // The rows: the active one, then the pending one, then those still up.
        let block = SymphonyAddressBlock(read: SymphonyAddressRead(active: active(), pending: failed, retiring: [retiring]), draft: SymphonyAddressDraft())
        XCTAssertEqual(block.stateRows.map(\.hostname), ["mac.tail1234.ts.net", "symphony.example.net", "mac.tail1234.ts.net"])
    }

    func testAConsumerThatDidntMoveHasItsOwnRow() {
        var address = active()
        address.consumers = [
            "github": .init(result: "moved"), "linear": .init(result: "failed", reason: "Linear refused to move its webhook."),
            "hosts": .init(result: "failed"),
        ]
        let block = SymphonyAddressBlock(read: SymphonyAddressRead(active: address), draft: SymphonyAddressDraft())
        XCTAssertEqual(block.consumerRows.map(\.label), ["Linear webhooks", "Hosts"])
        XCTAssertEqual(block.consumerRows.map(\.reason), ["Linear refused to move its webhook.", "Not moved"])
        XCTAssertEqual(SymphonyAddressBlock(read: SymphonyAddressRead(), draft: SymphonyAddressDraft()).consumerRows, [])
    }

    func testTheOldAddressNamesTheHostsThatKeepItUp() {
        var address = active("symphony.example.net", via: "cloudflare")
        var old = active()
        old.state = .retiring
        address.consumers = ["hosts": .init(result: "moving", waiting: ["tp-linux-1", "tp-windows"])]
        var block = SymphonyAddressBlock(read: SymphonyAddressRead(active: address, retiring: [old]), draft: SymphonyAddressDraft())
        XCTAssertEqual(block.stateRows.last?.value, "Up until tp-linux-1, tp-windows moves")
        XCTAssertEqual(block.stateRows.last?.status, .working)

        address.consumers = ["hosts": .init(result: "failed", reason: "tp-linux-1 hasn't moved", waiting: ["tp-linux-1"])]
        block = SymphonyAddressBlock(read: SymphonyAddressRead(active: address, retiring: [old]), draft: SymphonyAddressDraft())
        XCTAssertEqual(block.stateRows.last?.value, "Kept up: tp-linux-1 hasn't moved")
        XCTAssertTrue(block.stateRows.last?.isProblem ?? false)
        // Named on the address it keeps up, not again as a consumer.
        XCTAssertEqual(block.consumerRows, [])

        address.consumers = ["hosts": .init(result: "failed", waiting: ["tp-linux-1"])]
        block = SymphonyAddressBlock(read: SymphonyAddressRead(active: address, retiring: [old]), draft: SymphonyAddressDraft())
        XCTAssertEqual(block.stateRows.last?.value, "Kept up: tp-linux-1")

        // Runs that started on the old address keep it up until each ends; a host still waited for is named first.
        address.consumers = ["hosts": .init(result: "moved"), "runs": .init(result: "moving", waiting: ["TP-1", "TP-2"])]
        block = SymphonyAddressBlock(read: SymphonyAddressRead(active: address, retiring: [old]), draft: SymphonyAddressDraft())
        XCTAssertEqual(block.stateRows.last?.value, "Kept up: 2 runs still on it")
        XCTAssertFalse(block.stateRows.last?.isProblem ?? true)
        address.consumers["runs"] = .init(result: "moving", waiting: ["TP-1"])
        block = SymphonyAddressBlock(read: SymphonyAddressRead(active: address, retiring: [old]), draft: SymphonyAddressDraft())
        XCTAssertEqual(block.stateRows.last?.value, "Kept up: 1 run still on it")
        address.consumers["hosts"] = .init(result: "moving", waiting: ["tp-linux-1"])
        block = SymphonyAddressBlock(read: SymphonyAddressRead(active: address, retiring: [old]), draft: SymphonyAddressDraft())
        XCTAssertEqual(block.stateRows.last?.value, "Up until tp-linux-1 moves")

        let decoded = SymphonyAddressRead.decode(
            Data(#"{"active":{"id":"pad_1","via":"cloudflare","hostname":"s.example.net","state":"active","consumers":{"hosts":{"result":"moving","waiting":[{"id":"hst_1","name":"tp-linux-1"}]}}}}"#.utf8))
        XCTAssertEqual(decoded?.active?.consumers["hosts"], .init(result: "moving", waiting: ["tp-linux-1"]))
    }

    func testTheFieldsMakeTheNameAndTheButtonSaysWhatItDoes() {
        let choices = [tailnet, cloudflare]
        // No address: the first account, Turn on.
        var draft = SymphonyAddressDraft.from(nil, choices: choices)
        XCTAssertEqual(draft, SymphonyAddressDraft(choiceID: "tailscale:pac_t", zone: nil, subdomain: ""))
        var block = SymphonyAddressBlock(read: SymphonyAddressRead(choices: choices), draft: draft)
        XCTAssertEqual(block.hostname, "mac.tail1234.ts.net")
        XCTAssertEqual(block.actionTitle, "Turn on")
        XCTAssertNil(block.actionWaitReason)
        XCTAssertEqual(block.control, .switchAddress(via: "tailscale", accountID: "pac_t", zone: nil, subdomain: nil))
        XCTAssertEqual(block.limits, "Ports 443, 8443, 10000 · Tailscale running on this Mac")

        // The active address: nothing to do while it is up, Check again when it isn't.
        let read = SymphonyAddressRead(active: active(), choices: choices)
        block = SymphonyAddressBlock(read: read, draft: SymphonyAddressDraft.from(read.active, choices: choices))
        XCTAssertNil(block.actionTitle)
        block.read.active = active(reason: "Funnel off")
        XCTAssertEqual(block.actionTitle, "Check again")

        // Cloudflare: the subdomain under the zone, lowercased; a name Cloudflare won't take says why.
        draft = SymphonyAddressDraft(choiceID: "cloudflare:dpa_c", zone: "cycle.app", subdomain: " Symphony ")
        block = SymphonyAddressBlock(read: read, draft: draft)
        XCTAssertEqual(block.hostname, "symphony.cycle.app")
        XCTAssertEqual(block.actionTitle, "Switch")
        XCTAssertEqual(block.control, .switchAddress(via: "cloudflare", accountID: "dpa_c", zone: "cycle.app", subdomain: "symphony"))
        block.draft.subdomain = "a.b"
        XCTAssertEqual(block.nameError, "Use letters, digits and hyphens, without a dot.")
        XCTAssertNil(block.control)
        XCTAssertEqual(block.actionWaitReason, "Choose a domain and type a subdomain")
        block.draft.subdomain = "-x"
        XCTAssertNotNil(block.nameError)
        block.draft.subdomain = String(repeating: "a", count: 64)
        XCTAssertNotNil(block.nameError)
        block.draft.subdomain = ""
        XCTAssertNil(block.nameError)
        XCTAssertNil(block.hostname)
        XCTAssertEqual(block.actionTitle, "Switch")
        block.draft.zone = "example.com"
        block.draft.subdomain = "s"
        XCTAssertNil(block.hostname)

        // A Mac that isn't on the tailnet: Tailscale's reason under the name.
        let offline = SymphonyAddressChoice(via: "tailscale", accountID: "pac_t", label: "Tailscale · main", reason: "Tailscale isn't running on this Mac.")
        block = SymphonyAddressBlock(read: SymphonyAddressRead(choices: [offline]), draft: SymphonyAddressDraft(choiceID: offline.id))
        XCTAssertEqual(block.nameError, "Tailscale isn't running on this Mac.")
        XCTAssertEqual(block.actionWaitReason, "Choose how to reach Symphony")
        XCTAssertNil(SymphonyAddressBlock(read: SymphonyAddressRead(choices: choices), draft: SymphonyAddressDraft()).nameError)

        // While a switch runs, nothing else starts.
        var coming = active("symphony.example.net", via: "cloudflare")
        coming.state = .bringingUp
        block = SymphonyAddressBlock(read: SymphonyAddressRead(pending: coming, choices: choices), draft: draft)
        XCTAssertEqual(block.actionWaitReason, "Symphony is switching its address")

        // An address whose account is gone: the first account.
        var orphan = active()
        orphan.accountID = "pac_gone"
        XCTAssertEqual(SymphonyAddressDraft.from(orphan, choices: choices).choiceID, "tailscale:pac_t")
        XCTAssertEqual(SymphonyAddressDraft.from(nil, choices: []), SymphonyAddressDraft())
        XCTAssertEqual(SymphonyAddressDraft.from(nil, choices: [cloudflare]), SymphonyAddressDraft(choiceID: cloudflare.id, zone: "example.net", subdomain: "symphony"))
    }

    func testTheSwitchIsSentOnceAndEachStepShowsAsItsNoticeArrives() async throws {
        var sent: [[String: String]] = []
        var state = #"{"active":null,"pending":null,"retiring":[],"choices":[{"via":"cloudflare","account_id":"dpa_c","label":"Cloudflare · main","zones":["example.net"]}],"funnel_ports":[443]}"#
        var refuse = true
        let model = SymphonyAddressModel(
            api: InfrastructureAPI(
                endpoint: { InfrastructureEndpoint(base: APIFixtures.baseURL, token: "t") },
                transport: { request in
                    let answer = { (status: Int, json: String) in
                        (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
                    }
                    XCTAssertTrue(request.url?.path.hasSuffix("infrastructure/address") == true)
                    guard request.httpMethod == "POST" else { return answer(200, state) }
                    sent.append(try XCTUnwrap(JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: String]))
                    if refuse {
                        refuse = false
                        return answer(422, #"{"error":{"code":"address_refused","message":"Symphony's web server isn't listening yet."}}"#)
                    }
                    state = state.replacingOccurrences(
                        of: #""pending":null"#, with: #""pending":{"id":"pad_2","via":"cloudflare","account_id":"dpa_c","hostname":"symphony.example.net","state":"bringing_up"}"#
                    )
                    return answer(200, state)
                }
            )
        )
        XCTAssertNil(model.block)
        await model.appeared()
        XCTAssertTrue(model.isShown)
        XCTAssertEqual(model.draft, SymphonyAddressDraft(choiceID: "cloudflare:dpa_c", zone: "example.net", subdomain: "symphony"))
        XCTAssertNil(model.publicURL)

        model.editSubdomain("bad.name")
        await model.switchAddress()
        XCTAssertTrue(sent.isEmpty, "a name Cloudflare won't take isn't sent")

        model.editSubdomain("symphony")
        await model.switchAddress()
        XCTAssertEqual(model.refusal, "Symphony's web server isn't listening yet.")
        model.chooseZone("example.net")
        XCTAssertNil(model.refusal)

        await model.switchAddress()
        XCTAssertEqual(sent.last, ["via": "cloudflare", "account_id": "dpa_c", "zone": "example.net", "subdomain": "symphony"])
        XCTAssertEqual(model.block?.stateRows.map(\.value), ["Bringing it up"])
        XCTAssertEqual(model.block?.actionWaitReason, "Symphony is switching its address")
        await model.switchAddress()
        XCTAssertEqual(sent.count, 2, "nothing more starts while it switches")

        // The address comes up: the notice of its step reads it again.
        state = #"{"active":{"id":"pad_2","via":"cloudflare","account_id":"dpa_c","hostname":"symphony.example.net","zone":"example.net","subdomain":"symphony","state":"active","checks":{"tunnel":true,"dns":true,"reachable":true}},"pending":null,"retiring":[],"choices":[{"via":"cloudflare","account_id":"dpa_c","label":"Cloudflare · main","zones":["example.net"]}],"funnel_ports":[443]}"#
        let notice = EventStreamNotice(repoKey: nil, issueId: "infrastructure", issueIdentifier: nil, eventId: "e1", type: "infrastructure.address_activated", at: nil)
        await model.noticed(notice)?.value
        XCTAssertEqual(model.publicURL, "https://symphony.example.net")
        XCTAssertEqual(model.block?.stateRows.map(\.value), ["Tunnel connected · DNS record set · reachable from outside"])
        XCTAssertNil(model.block?.actionTitle)

        // Another ticket's notice, and any notice while no section shows it, read nothing.
        XCTAssertNil(model.noticed(EventStreamNotice(repoKey: nil, issueId: "SY-1", issueIdentifier: nil, eventId: "e2", type: "x", at: nil)))
        model.disappeared()
        XCTAssertNil(model.noticed(notice))
        XCTAssertNil(model.channelChanged(.connected))
        await model.appeared()
        XCTAssertNil(model.channelChanged(.connected), "already connected")
        model.channelChanged(.stopped)
        let reconnected = try XCTUnwrap(model.channelChanged(.connected))
        await reconnected.value
    }

    func testFieldsEditedByHandStayWhileTheReadComesAgainAndAFailedReadDrawsNoBlock() async {
        var answers = true
        let body = #"{"active":null,"pending":null,"retiring":[],"choices":[{"via":"tailscale","account_id":"pac_t","label":"Tailscale · main","hostname":"mac.ts.net"},{"via":"cloudflare","account_id":"dpa_c","label":"Cloudflare · main","zones":["example.net","cycle.app"]}],"funnel_ports":[443]}"#
        let model = SymphonyAddressModel(
            api: InfrastructureAPI(
                endpoint: { InfrastructureEndpoint(base: APIFixtures.baseURL, token: "t") },
                transport: { request in
                    guard answers else { throw URLError(.cannotConnectToHost) }
                    return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
                }
            )
        )
        await model.read()
        XCTAssertEqual(model.draft.choiceID, "tailscale:pac_t")
        model.choose("cloudflare:dpa_c")
        model.choose("cloudflare:dpa_c")
        model.choose("nowhere")
        model.chooseZone("cycle.app")
        await model.read()
        XCTAssertEqual(model.draft, SymphonyAddressDraft(choiceID: "cloudflare:dpa_c", zone: "cycle.app", subdomain: "symphony"))

        answers = false
        await model.read()
        XCTAssertNil(model.block)
        await model.switchAddress()
    }

    func testTheControlRouteAndItsWords() {
        let control = InfrastructureControl.switchAddress(via: "tailscale", accountID: "pac_t", zone: nil, subdomain: nil)
        XCTAssertEqual(control.path, "api/v1/control/infrastructure/address")
        XCTAssertEqual(control.body as? [String: String], ["via": "tailscale", "account_id": "pac_t"])
        XCTAssertEqual(control.method, "POST")
        XCTAssertEqual(control.failurePrefix, "Couldn't switch Symphony's address")
    }
}
