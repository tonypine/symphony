import XCTest
@testable import SymphonyBarCore

/// Settings › Infrastructure (SY-8), from the fixtures QA walks: `infrastructure` (the design's scenario, section 3.2 of
/// docs/design/infrastructure.md, with a Magalu host that never reported, and the control answers for a refused add, a
/// refused Remove and a minted enrolment token) and `infrastructure-empty` (the provider rows, and Owned with no
/// machine).
@MainActor
final class InfrastructurePageTests: XCTestCase {
    private static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/director-app", isDirectory: true)
    /// The fixtures' clock: 3 December 2026, 06:15 UTC.
    private let now = ISO8601DateFormatter().date(from: "2026-12-03T06:15:00Z")!

    private static func data(_ fixture: String, _ name: String) throws -> Data {
        try Data(contentsOf: fixtures.appendingPathComponent("\(fixture)/api/v1/infrastructure/\(name).json"))
    }

    /// The page as the fixture's two reads draw it, at the fixture's clock.
    private func page(_ fixture: String = "infrastructure") throws -> InfrastructurePage {
        let providers = try XCTUnwrap(InfrastructureProviders.decode(Self.data(fixture, "providers")))
        let hosts = try XCTUnwrap(InfrastructureHosts.decode(Self.data(fixture, "hosts")))
        return InfrastructurePage(providers: providers, hosts: hosts, now: now)
    }

    // MARK: - The lists (c1)

    func testHostsListsEveryHostAccountWithItsCheckAndDomainsEveryDomainAccountWithItsZones() throws {
        let page = try page()
        XCTAssertEqual(page.hostCards.map(\.title), ["Magalu · main", "Locaweb · tonypine", "Owned"])
        XCTAssertEqual(page.hostCards.map(\.fact), ["2 hosts", nil, "2 machines"])
        XCTAssertEqual(page.hostCards.map(\.statusLine), ["Checked 4 min ago", "Refused · 3 min ago", "Enrolled"])
        XCTAssertEqual(page.hostCards.map(\.status), [.done, .problem, .done])
        XCTAssertEqual(page.hostCards.map(\.kind), [.host, .host, .host])

        XCTAssertEqual(page.domainCards.map(\.title), ["Cloudflare · tonypine"])
        XCTAssertEqual(page.domainCards.map(\.fact), ["2 zones"])
        XCTAssertEqual(page.domainCards.map(\.statusLine), ["Checked 5 min ago"])
        XCTAssertEqual(page.domainCards.map(\.kind), [.domain])

        // A tailnet is a network, not a host: it has its own list, with its check and no fact.
        XCTAssertEqual(page.networkCards.map(\.title), ["Tailnet · tonypine"])
        XCTAssertEqual(page.networkCards.map(\.fact), [nil])
        XCTAssertEqual(page.networkCards.map(\.statusLine), ["Checked 4 min ago"])
        XCTAssertEqual(page.networkCards.map(\.kind), [.network])

        // The page opens on the first host account; the arrows walk Hosts, Networks, then Domains.
        XCTAssertEqual(page.selected(nil)?.id, "pac_01M8X6A")
        XCTAssertEqual(page.id(after: "pac_owned", step: 1), "pac_01M8X7T")
        XCTAssertEqual(page.id(after: "pac_01M8X7T", step: 1), "dpa_01M8X6E")
        XCTAssertNil(page.id(after: "dpa_01M8X6E", step: 1))
    }

    func testAHostAccountShowsItsProviderItsFieldsItsCheckAndItsHostsWithTheirHeartbeat() throws {
        let magalu = try XCTUnwrap(page().detail("pac_01M8X6A"))
        XCTAssertEqual(magalu.name, "Magalu · main")
        XCTAssertEqual(magalu.provider, "Magalu Cloud")
        XCTAssertFalse(magalu.owned)
        XCTAssertEqual(magalu.state.word, "Checked")
        XCTAssertEqual(magalu.state.status, .done)
        XCTAssertEqual(magalu.access.map(\.label), ["API key", "Default region"])
        XCTAssertEqual(magalu.access.map(\.value), [InfrastructurePage.storedCredential, "br-se1"])
        XCTAssertEqual(magalu.access.map(\.error), [nil, nil])
        XCTAssertEqual(magalu.lastCheck, "Checked 4 min ago")
        XCTAssertEqual(magalu.hosts.map(\.name), ["br-se1-a", "br-se1-b"])
        XCTAssertEqual(magalu.hosts.map(\.spec), ["2 vCPU · 4 GB · 50 GB", nil])
        XCTAssertEqual(magalu.hosts.map(\.repositories), ["mayor-profile", nil])
        // A host with a heartbeat and a host without one read differently.
        XCTAssertEqual(magalu.hosts.map(\.trail), ["R$ 103/mo · 30 s ago", "R$ 103/mo · No heartbeat"])
        XCTAssertEqual(magalu.hosts.map(\.reporting), [true, false])
        XCTAssertEqual(magalu.zones, [])
    }

    func testARefusedAccountShowsTheReasonOnItsCheckAndItsFirstField() throws {
        let locaweb = try XCTUnwrap(page().detail("pac_01M8X6C"))
        XCTAssertEqual(locaweb.state.status, .problem)
        XCTAssertEqual(locaweb.state.word, "Refused")
        XCTAssertEqual(locaweb.state.waits, "The API key was refused (401).")
        XCTAssertEqual(locaweb.access.map(\.label), ["API key", "Secret key", "Default region"])
        XCTAssertEqual(locaweb.access.map(\.error), ["The API key was refused (401).", nil, nil])
        XCTAssertEqual(locaweb.lastCheck, "Refused · 3 min ago")
        XCTAssertEqual(locaweb.hosts, [])
    }

    func testOwnedHasNoCredentialAndListsItsEnrolledMachines() throws {
        let owned = try XCTUnwrap(page().detail("pac_owned"))
        XCTAssertTrue(owned.owned)
        XCTAssertEqual(owned.provider, "Owned")
        XCTAssertEqual(owned.access, [])
        XCTAssertNil(owned.lastCheck)
        XCTAssertEqual(owned.state.word, "2 machines")
        XCTAssertEqual(owned.state.cause, "every one with a heartbeat")
        XCTAssertEqual(owned.hosts.map(\.name), ["windows-vm", "tony-pc", "symphony-host"])
        XCTAssertEqual(owned.hosts.map(\.spec), ["4 vCPU · 8 GB · 80 GB", "12 vCPU · 32 GB · 931 GB", "6 vCPU · 16 GB · 100 GB"])
        XCTAssertEqual(owned.hosts.first?.trail, "enrolled 4 h 34 min ago · 48 s ago")
        XCTAssertEqual(try page().ownedAccountID, "pac_owned")
    }

    func testAMachineShowsItsHostVMUnderItWithTheEnginesStatus() throws {
        let owned = try XCTUnwrap(page().detail("pac_owned"))
        let machine = try XCTUnwrap(owned.hosts.first { $0.name == "tony-pc" })
        let vm = try XCTUnwrap(owned.hosts.first { $0.name == "symphony-host" })
        XCTAssertFalse(machine.hostVM)
        XCTAssertEqual(machine.trail, "enrolled 12 h 13 min ago · VM running · 10 s ago")
        XCTAssertEqual(machine.dot, .done)
        XCTAssertTrue(vm.hostVM)
        XCTAssertEqual(vm.status, "Restarting host")
        XCTAssertEqual(vm.dot, .working)
        XCTAssertEqual(vm.trail, "enrolled 11 h 55 min ago · Restarting host · 5 min ago")

        let offline = InfrastructurePage.HostRow(
            id: "h", name: "symphony-host", spec: nil, repositories: nil, trail: "", reporting: true, status: InfrastructurePage.machineOffline
        )
        XCTAssertEqual(offline.dot, .problem)
        XCTAssertEqual(InfrastructurePage.HostRow(id: "h", name: "n", spec: nil, repositories: nil, trail: "", reporting: false).dot, .idle)

        // A host VM whose machine isn't in the read stays in its place.
        let orphan = InfrastructureHost(id: "v", name: "vm", accountID: "a", machineID: "gone")
        let host = InfrastructureHost(id: "h", name: "h", accountID: "a")
        XCTAssertEqual(InfrastructurePage.machinesFirst([orphan, host]).map(\.id), ["v", "h"])
    }

    func testRestartAndRecreateOnAHostVMGoThroughTheControlRoutesAndReadAgain() async throws {
        let settings = settings()
        await settings.read()
        await settings.restartHost("hst_01M8X7C")
        await settings.recreateHost("hst_01M8X7C")
        XCTAssertEqual(
            requests.filter { $0.hasPrefix("POST") },
            [
                "POST /api/v1/control/infrastructure/hosts/hst_01M8X7C/restart",
                "POST /api/v1/control/infrastructure/hosts/hst_01M8X7C/recreate",
            ]
        )
        XCTAssertEqual(requests.filter { $0.hasPrefix("GET ") }.count, 4 * 3)
        XCTAssertNil(settings.notice(for: "pac_owned"))
        XCTAssertEqual(InfrastructureControl.restartHost(hostID: "h").body.count, 0)
        XCTAssertEqual(InfrastructureControl.recreateHost(hostID: "h").failurePrefix, "Couldn't recreate the host")
        XCTAssertEqual(InfrastructureControl.restartHost(hostID: "h").failurePrefix, "Couldn't restart the host")
    }

    func testADomainAccountShowsItsFieldsItsCheckAndItsZones() throws {
        let cloudflare = try XCTUnwrap(page().detail("dpa_01M8X6E"))
        XCTAssertEqual(cloudflare.kind, .domain)
        XCTAssertEqual(cloudflare.provider, "Cloudflare")
        XCTAssertEqual(cloudflare.access.map(\.label), ["API token"])
        XCTAssertEqual(cloudflare.lastCheck, "Checked 5 min ago")
        XCTAssertEqual(cloudflare.zones, ["mayor.com.br", "cycle.app"])
        XCTAssertEqual(cloudflare.hosts, [])
    }

    func testANetworkAccountShowsItsProviderAndItsFieldsAndNoHosts() throws {
        let tailnet = try XCTUnwrap(page().detail("pac_01M8X7T"))
        XCTAssertEqual(tailnet.kind, .network)
        XCTAssertEqual(tailnet.provider, "Tailscale")
        XCTAssertFalse(tailnet.owned)
        XCTAssertEqual(tailnet.state.word, "Checked")
        XCTAssertEqual(tailnet.access.map(\.value), [InfrastructurePage.storedCredential, InfrastructurePage.storedCredential])
        XCTAssertEqual(tailnet.hosts, [])
        XCTAssertEqual(tailnet.zones, [])
    }

    func testAnEmptyPoolHasOnlyOwnedWithNoMachineAndNoDomain() throws {
        let page = try page("infrastructure-empty")
        XCTAssertEqual(page.hostCards.map(\.title), ["Owned"])
        XCTAssertEqual(page.hostCards.map(\.fact), [nil])
        XCTAssertEqual(page.hostCards.map(\.statusLine), ["No machine yet"])
        XCTAssertEqual(page.hostCards.map(\.status), [.idle])
        XCTAssertEqual(page.domainCards, [])
        XCTAssertEqual(page.networkCards, [])
        let owned = try XCTUnwrap(page.detail(nil))
        XCTAssertTrue(owned.owned)
        XCTAssertEqual(owned.hosts, [])
        XCTAssertEqual(owned.state.word, "No machine yet")
        XCTAssertEqual(owned.state.cause, "")
        // The rows are all there, so Add… still offers every provider.
        XCTAssertEqual(page.addChoices(.host).map(\.name), ["Magalu Cloud", "Locaweb Cloud"])
        XCTAssertEqual(page.addChoices(.network).map(\.name), ["Tailscale"])
        XCTAssertEqual(page.addChoices(.domain).map(\.name), ["Cloudflare"])
    }

    // MARK: - Add… (c2)

    func testAddOffersTheRowsProvidersWithTheirFieldsANameAndARegionOnlyWhereThereAreRegions() throws {
        let page = try page()
        var host = InfrastructureAddDraft(kind: .host, choices: page.addChoices(.host))
        XCTAssertEqual(host.choices.map(\.id), ["prv_magalu", "prv_locaweb"])
        XCTAssertEqual(host.title, "Add a host provider")
        XCTAssertEqual(host.providerID, "prv_magalu")
        XCTAssertEqual(host.name, "Magalu · main")
        XCTAssertEqual(host.fields.map(\.label), ["API key"])
        XCTAssertEqual(host.regions, ["br-se1", "br-ne1"])
        XCTAssertEqual(host.region, "br-se1")

        host.pick("prv_locaweb")
        XCTAssertEqual(host.name, "Locaweb · main")
        XCTAssertEqual(host.fields.map(\.label), ["API key", "Secret key"])
        XCTAssertEqual(host.regions, ["sao-paulo"])
        XCTAssertFalse(host.canSubmit)
        host.values = ["api_key": "lw-key", "secret_key": " lw-secret "]
        host.name = "Locaweb · tonypine"
        XCTAssertTrue(host.canSubmit)
        XCTAssertEqual(
            host.control,
            .addAccount(kind: .host, providerID: "prv_locaweb", name: "Locaweb · tonypine", region: "sao-paulo", credentials: ["api_key": "lw-key", "secret_key": "lw-secret"])
        )
        let body = host.control.body
        XCTAssertEqual(body["require_accepted_check"] as? Bool, true)
        XCTAssertEqual(body["default_region"] as? String, "sao-paulo")
        XCTAssertEqual(host.control.path, "api/v1/control/infrastructure/provider_accounts")

        let domain = InfrastructureAddDraft(kind: .domain, choices: page.addChoices(.domain))
        XCTAssertEqual(domain.title, "Add a domain provider")
        XCTAssertEqual(domain.choices.map(\.id), ["dpv_cloudflare"])
        XCTAssertEqual(domain.fields.map(\.label), ["API token"])
        XCTAssertEqual(domain.regions, [])
        XCTAssertNil(domain.control.body["default_region"])
        XCTAssertEqual(domain.control.body["kind"] as? String, "domain")

        // A network is added as a row of the host providers' table, with no region.
        let network = InfrastructureAddDraft(kind: .network, choices: page.addChoices(.network))
        XCTAssertEqual(network.title, "Add a network")
        XCTAssertEqual(network.choices.map(\.id), ["prv_tailscale"])
        XCTAssertEqual(network.regions, [])
        XCTAssertEqual(network.control.body["kind"] as? String, "host")
        XCTAssertNil(network.control.body["default_region"])
        XCTAssertEqual(InfrastructureControl.check(kind: .network, accountID: "pac_01M8X7T").body["kind"] as? String, "host")
    }

    func testACredentialFieldReadsAsWords() {
        XCTAssertEqual(InfrastructureCredentialField(name: "api_key").label, "API key")
        XCTAssertEqual(InfrastructureCredentialField(name: "secret_key").label, "Secret key")
        XCTAssertEqual(InfrastructureCredentialField(name: "api_token").label, "API token")
        XCTAssertEqual(InfrastructureCredentialField(name: "").label, "")
    }

    // MARK: - The page's reads and writes (c3, c4, c5, c6), through the fixtures QA walks

    /// Every request the page sent, as `METHOD path`.
    private var requests: [String] = []
    private var copied: [String] = []
    /// What the add sheet showed while its request was on its way.
    private var sheetWhileAdding: InfrastructureSheet??

    private func settings(_ fixture: String = "infrastructure", watch: (() -> InfrastructureSheet?)? = nil) -> InfrastructureSettings {
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("infrastructure-\(UUID().uuidString).jsonl")
        let fixtures = APIFixtures(directory: Self.fixtures.appendingPathComponent(fixture), requestLog: log, bundledBase: nil)
        var settings: InfrastructureSettings!
        let transport: ControlAPI.Transport = { [weak self] request in
            let line = "\(request.httpMethod ?? "GET") \(request.url?.path ?? "")"
            await MainActor.run {
                self?.requests.append(line)
                if line.hasSuffix("/provider_accounts"), self?.sheetWhileAdding == nil { self?.sheetWhileAdding = .some(settings.sheet) }
            }
            return try await fixtures.transport(request)
        }
        settings = InfrastructureSettings(
            api: InfrastructureAPI(endpoint: { InfrastructureEndpoint(base: APIFixtures.baseURL, token: APIFixtures.token) }, transport: transport),
            now: { APIFixtures.clockStart }, copy: { [weak self] in self?.copied.append($0) }
        )
        return settings
    }

    func testTheAddSheetShowsTheCheckWhileItRunsAndTheRefusalAfterItAndNothingJoins() async throws {
        let settings = settings()
        await settings.read()
        let before = try XCTUnwrap(settings.page).hostCards.map(\.id)

        settings.openAdd(.host)
        settings.editAdd { $0.pick("prv_locaweb") }
        settings.editAdd { $0.values = ["api_key": "lw-key", "secret_key": "lw-secret"] }
        await settings.submitAdd()

        guard case let .add(checking)?? = sheetWhileAdding else { return XCTFail("no add sheet while the add ran") }
        XCTAssertEqual(checking.phase, .checking)
        XCTAssertEqual(checking.title, "Checking Locaweb Cloud")
        XCTAssertEqual(checking.waitReason, "Checking the credential")

        guard case let .add(refused)? = settings.sheet else { return XCTFail("the sheet closed on a refusal") }
        XCTAssertEqual(refused.phase, .refused("The provider has no API address."))
        XCTAssertEqual(refused.refusal, "The provider has no API address.")
        XCTAssertEqual(refused.providerID, "prv_locaweb")
        XCTAssertEqual(try XCTUnwrap(settings.page).hostCards.map(\.id), before)

        // Editing again clears the refusal.
        settings.editAdd { $0.name = "Locaweb · two" }
        guard case let .add(edited)? = settings.sheet else { return XCTFail("no sheet") }
        XCTAssertEqual(edited.phase, .editing)

        await settings.closeSheet()
        XCTAssertNil(settings.sheet)
    }

    func testAnAccountTheEngineAddsClosesTheSheetAndIsPicked() async throws {
        let settings = settings("infrastructure-empty")
        await settings.read()
        settings.openAdd(.domain)
        settings.editAdd { $0.values = ["api_token": "cf-token"] }
        await settings.submitAdd()
        // The empty pool answers the add with the fixtures' default `{"ok":true}`: no account to pick, the sheet closes.
        XCTAssertNil(settings.sheet)
        XCTAssertEqual(InfrastructureSettings.accountID(Data(#"{"account":{"id":"dpa_new"}}"#.utf8)), "dpa_new")
    }

    func testRemoveIsRefusedWithTheReasonWhileHostsUseTheAccountAndCheckAgainReadsAgain() async throws {
        let settings = settings()
        await settings.read()
        await settings.remove("pac_01M8X6A", kind: .host)
        XCTAssertEqual(settings.notice(for: "pac_01M8X6A"), "br-se1-a, br-se1-b still use this account.")
        XCTAssertNil(settings.notice(for: "pac_01M8X6C"))
        XCTAssertEqual(try XCTUnwrap(settings.page).hostCards.count, 3)
        XCTAssertNil(settings.acting)

        await settings.check("pac_01M8X6A", kind: .host)
        XCTAssertNil(settings.notice)
        XCTAssertEqual(
            requests.filter { $0.hasPrefix("POST") },
            [
                "POST /api/v1/control/infrastructure/provider_accounts/pac_01M8X6A/remove",
                "POST /api/v1/control/infrastructure/provider_accounts/pac_01M8X6A/check",
            ]
        )
    }

    func testAddAMachineMintsATokenAndShowsItsUserDataWhichCopyPutsOnTheClipboard() async throws {
        let settings = settings()
        await settings.read()
        await settings.addMachine()
        guard case let .enrol(.minted(enrolment))? = settings.sheet else { return XCTFail("no token") }
        XCTAssertTrue(enrolment.token.hasPrefix("sec_01M8YQ2."))
        XCTAssertTrue(enrolment.userData.hasPrefix("#cloud-config\n"))
        XCTAssertTrue(enrolment.userData.contains("content: \(enrolment.token)\n"))
        XCTAssertEqual(InfrastructureEnrolmentSheet.shortToken(enrolment.token), "sec_01M8YQ2.…qE")
        XCTAssertEqual(InfrastructureEnrolmentSheet.expiry(enrolment.expiresAt, now: APIFixtures.clockStart), "one use, expires in 59 min")
        XCTAssertEqual(InfrastructureEnrolmentSheet.expiry(nil, now: now), "one use")

        // A Windows PC joins from the address with the pairing code, minted beside the token.
        let pairing = try XCTUnwrap(enrolment.pairing)
        XCTAssertEqual(pairing.code, "K7MP-2XQD")
        XCTAssertEqual(pairing.joinURL, "https://tony-mac.tailnet.ts.net/join")
        XCTAssertEqual(InfrastructureEnrolmentSheet.expiry(pairing.expiresAt, now: APIFixtures.clockStart), "one use, expires in 10 min")

        settings.copyUserData()
        XCTAssertEqual(copied, [enrolment.userData])
        settings.copyJoinAddress()
        XCTAssertEqual(copied, [enrolment.userData, "https://tony-mac.tailnet.ts.net/join"])
        copied.removeLast()
        XCTAssertEqual(
            Set(requests.filter { $0.hasPrefix("POST") }),
            ["POST /api/v1/control/infrastructure/hosts/enrolment_tokens", "POST /api/v1/control/infrastructure/pairing_codes"]
        )
        XCTAssertEqual(InfrastructureControl.mintPairingCode(ownerID: "pac_owned").body as? [String: String], ["owner_id": "pac_owned"])
        XCTAssertEqual(InfrastructureControl.mintPairingCode(ownerID: "o").failurePrefix, "Couldn't make a pairing code")

        await settings.closeSheet()
        XCTAssertNil(settings.sheet)
        settings.copyUserData()
        settings.copyJoinAddress()
        XCTAssertEqual(copied.count, 1)
    }

    func testASymphonyThatMintsNoPairingCodeShowsTheTokenAlone() async throws {
        let settings = InfrastructureSettings(
            api: InfrastructureAPI(
                endpoint: { InfrastructureEndpoint(base: APIFixtures.baseURL, token: "t") },
                transport: { request in
                    let path = request.url?.path ?? ""
                    let name = path.hasSuffix("providers") ? "providers" : path.hasSuffix("hosts") ? "hosts" : nil
                    let data: Data
                    if let name {
                        data = try Self.data("infrastructure", name)
                    } else {
                        data = Data(##"{"token":"sec_1.x","expires_at":null,"user_data":"#cloud-config\n"}"##.utf8)
                    }
                    let status = path.hasSuffix("pairing_codes") ? 404 : 200
                    return (data, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
                }
            ),
            copy: { _ in }
        )
        await settings.read()
        await settings.addMachine()
        guard case let .enrol(.minted(enrolment))? = settings.sheet else { return XCTFail("no token") }
        XCTAssertNil(enrolment.pairing)
        XCTAssertEqual(enrolment.token, "sec_1.x")
        XCTAssertNil(InfrastructurePairing.decode(Data("{}".utf8)))
        XCTAssertEqual(
            InfrastructurePairing.decode(Data(#"{"code":"AB12-CD34","expires_at":null,"join_url":null}"#.utf8)),
            InfrastructurePairing(code: "AB12-CD34", expiresAt: nil, joinURL: nil)
        )
    }

    // MARK: - A machine's host VM settings

    func testAMachineShowsItsVMSettingsAndChangesThemWithinItsLimits() async throws {
        let owned = try XCTUnwrap(page().detail("pac_owned"))
        let machine = try XCTUnwrap(owned.hosts.first { $0.name == "tony-pc" })
        XCTAssertEqual(machine.vmSettings, "VM 8 cores · 16 GB · 100 GB")
        XCTAssertTrue(machine.vmSettingsEditable)
        XCTAssertEqual(owned.hosts.filter(\.vmSettingsEditable).map(\.name), ["tony-pc"])

        let settings = settings()
        await settings.read()
        settings.openVMSettings("hst_01M8X6G")
        XCTAssertNil(settings.sheet, "a host is no machine")
        settings.openVMSettings("hst_01M8X7A")
        guard case let .vmSettings(draft)? = settings.sheet else { return XCTFail("no sheet") }
        XCTAssertEqual(draft.title, "Host VM · tony-pc")
        XCTAssertEqual(draft.chosen, InfrastructureVMSettings(cpuCores: 8, memoryGB: 16, diskGB: 100))
        XCTAssertEqual(draft.limits, InfrastructureVMSettingsLimits(cpuCores: 1...14, memoryGB: 4...28, diskGB: 100...480))
        XCTAssertEqual(draft.waitReason, "Nothing changed")

        settings.editVMSettings { $0.chosen.cpuCores = 15 }
        guard case let .vmSettings(tooMany)? = settings.sheet else { return XCTFail("no sheet") }
        XCTAssertEqual(tooMany.waitReason, "Outside what this machine allows")
        await settings.submitVMSettings()
        XCTAssertTrue(requests.filter { $0.hasPrefix("PUT") }.isEmpty)

        settings.editVMSettings { $0.chosen.cpuCores = 6 }
        await settings.submitVMSettings()
        XCTAssertNil(settings.sheet)
        XCTAssertEqual(requests.filter { $0.hasPrefix("PUT") }, ["PUT /api/v1/control/infrastructure/hosts/hst_01M8X7A/vm_settings"])
        let control = InfrastructureControl.changeVMSettings(hostID: "h", settings: InfrastructureVMSettings(cpuCores: 6, memoryGB: 16, diskGB: 100))
        XCTAssertEqual(control.method, "PUT")
        XCTAssertEqual(control.body as? [String: Int], ["cpu_cores": 6, "memory_gb": 16, "disk_gb": 100])
        XCTAssertEqual(control.failurePrefix, "Couldn't change the host VM's settings")
        XCTAssertEqual(InfrastructureControl.restartHost(hostID: "h").method, "POST")
    }

    func testAChangeWaitingShowsTheWantedSettingsAndARefusalKeepsTheSheet() async throws {
        var answers: [String] = []
        let limits = #"{"cpu_cores":{"min":1,"max":14},"memory_gb":{"min":4,"max":28},"disk_gb":{"min":120,"max":480}}"#
        let hosts = #"{"hosts":[{"id":"m","name":"tony-pc","provider_account_id":"pac_owned","kind":"machine","#
            + #""vm_settings":{"cpu_cores":8,"memory_gb":16,"disk_gb":120},"vm_settings_change":{"wanted":{"cpu_cores":4,"memory_gb":16,"disk_gb":120},"#
            + #""failed":"Resize-VHD failed","by":"machine_page"},"vm_settings_limits":\#(limits)},"#
            + #"{"id":"n","name":"new-pc","provider_account_id":"pac_owned","kind":"machine","vm_settings":null,"vm_settings_limits":\#(limits)}]}"#
        let settings = InfrastructureSettings(
            api: InfrastructureAPI(
                endpoint: { InfrastructureEndpoint(base: APIFixtures.baseURL, token: "t") },
                transport: { request in
                    let path = request.url?.path ?? ""
                    answers.append((request.httpMethod ?? "GET") + " " + path)
                    if path.hasSuffix("providers") {
                        return (try Self.data("infrastructure", "providers"), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
                    }
                    if path.hasSuffix("hosts") {
                        return (Data(hosts.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
                    }
                    let refusal = #"{"error":{"code":"settings_being_applied","message":"The host VM is applying its settings; change them once it has."}}"#
                    return (Data(refusal.utf8), HTTPURLResponse(url: request.url!, statusCode: 409, httpVersion: nil, headerFields: nil)!)
                }
            ),
            copy: { _ in }
        )
        await settings.read()
        let machine = try XCTUnwrap(settings.page?.hosts.hosts.first { $0.id == "m" })
        XCTAssertEqual(machine.vmSettingsWanted, InfrastructureVMSettings(cpuCores: 4, memoryGB: 16, diskGB: 120))
        XCTAssertEqual(machine.vmSettingsFailed, "Resize-VHD failed")
        XCTAssertEqual(try XCTUnwrap(settings.page?.detail("pac_owned")).hosts.first?.vmSettings, "VM 4 cores · 16 GB · 120 GB")

        // A machine whose VM has no settings yet starts from the least it allows.
        settings.openVMSettings("n")
        guard case let .vmSettings(fresh)? = settings.sheet else { return XCTFail("no sheet") }
        XCTAssertEqual(fresh.chosen, InfrastructureVMSettings(cpuCores: 1, memoryGB: 4, diskGB: 120))
        XCTAssertNil(fresh.waitReason)

        settings.openVMSettings("m")
        guard case let .vmSettings(draft)? = settings.sheet else { return XCTFail("no sheet") }
        XCTAssertEqual(draft.chosen.cpuCores, 4)
        settings.editVMSettings { $0.chosen.cpuCores = 2 }
        await settings.submitVMSettings()
        guard case let .vmSettings(refused)? = settings.sheet else { return XCTFail("the sheet stays") }
        XCTAssertEqual(refused.refusal, "The host VM is applying its settings; change them once it has.")
        settings.editVMSettings { $0.chosen.cpuCores = 3 }
        guard case let .vmSettings(edited)? = settings.sheet else { return XCTFail("no sheet") }
        XCTAssertNil(edited.refusal)
        XCTAssertEqual(answers.filter { $0.hasPrefix("PUT") }, ["PUT /api/v1/control/infrastructure/hosts/m/vm_settings"])
        await settings.closeSheet()
        XCTAssertNil(settings.sheet)
    }

    func testThePageReadsOnlyItsFourReadsActsOnlyThroughTheControlRoutesAndReadsAgainAfterEachAction() async throws {
        let settings = settings()
        await settings.read()
        await settings.check("pac_01M8X6C", kind: .host)
        await settings.remove("pac_01M8X6A", kind: .host)
        settings.openAdd(.host)
        settings.editAdd { $0.values = ["api_key": "k"] }
        await settings.submitAdd()
        await settings.closeSheet()

        let reads = Set([InfrastructureProviders.path, InfrastructureHosts.path, InfrastructureSettings.pullCredentialPath, ClaudeConnection.path].map { "GET /" + $0 })
        for request in requests {
            if request.hasPrefix("GET ") {
                XCTAssertTrue(reads.contains(request), request)
            } else {
                XCTAssertTrue(request.hasPrefix("POST /" + InfrastructureControl.prefix) || request.hasPrefix("PUT /" + InfrastructureControl.prefix), request)
            }
        }
        // Each action is followed by the four reads: the first read, then one per check, remove, add and closed sheet.
        XCTAssertEqual(requests.filter { $0.hasPrefix("GET ") }.count, 4 * 5)
        XCTAssertEqual(requests.filter { $0.hasPrefix("POST ") }.count, 3)
    }

    func testAPullCredentialGhcrRefusedReadsAsRefusedAndAnOlderSymphonysAsSetOrNot() {
        func state(_ json: String) -> PullCredentialState? { InfrastructureSettings.credentialState(Data(json.utf8)) }
        XCTAssertEqual(state(#"{"set":true,"refused":true}"#), .refused)
        XCTAssertEqual(state(#"{"set":true,"refused":false}"#), .set)
        XCTAssertEqual(state(#"{"set":false,"refused":false}"#), .notSet)
        XCTAssertEqual(state(#"{"set":true}"#), .set)
        XCTAssertNil(state(#"{}"#))
    }

    func testThePullCredentialShowsOnlyWhetherItIsSetAndSaveSendsItOnceAndReadsAgain() async throws {
        var set = false
        var sent: [[String: String]] = []
        let settings = InfrastructureSettings(
            api: InfrastructureAPI(
                endpoint: { InfrastructureEndpoint(base: APIFixtures.baseURL, token: "t") },
                transport: { request in
                    let path = request.url?.path ?? ""
                    let ok = { (data: Data) in (data, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!) }
                    if path.hasSuffix("providers") { return ok(try Self.data("infrastructure", "providers")) }
                    if path.hasSuffix("hosts") { return ok(try Self.data("infrastructure", "hosts")) }
                    if request.httpMethod == "POST" {
                        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: String])
                        sent.append(body)
                        if body["username"] == "refused" {
                            let refusal = #"{"error":{"code":"invalid","message":"The token is empty."}}"#
                            return (Data(refusal.utf8), HTTPURLResponse(url: request.url!, statusCode: 422, httpVersion: nil, headerFields: nil)!)
                        }
                        set = true
                        return ok(Data(#"{"set":true}"#.utf8))
                    }
                    return ok(Data(#"{"set":\#(set)}"#.utf8))
                }
            ),
            copy: { _ in }
        )
        await settings.read()
        XCTAssertEqual(settings.pullCredential, .notSet)
        XCTAssertEqual(InfrastructurePage.pullCredentialState(.notSet), "Not set")

        settings.openPullCredential()
        guard case let .pullCredential(empty)? = settings.sheet else { return XCTFail("no sheet") }
        XCTAssertEqual(empty.waitReason, "Enter a username and a token")
        await settings.submitPullCredential()
        XCTAssertTrue(sent.isEmpty)

        settings.editPullCredential { $0.username = "refused"; $0.token = "fake-token" }
        await settings.submitPullCredential()
        guard case let .pullCredential(refused)? = settings.sheet else { return XCTFail("the sheet stays") }
        XCTAssertEqual(refused.refusal, "The token is empty.")
        settings.editPullCredential { $0.username = " fake-user " }
        guard case let .pullCredential(edited)? = settings.sheet else { return XCTFail("no sheet") }
        XCTAssertNil(edited.refusal)

        await settings.submitPullCredential()
        XCTAssertNil(settings.sheet)
        XCTAssertEqual(sent.last, ["username": "fake-user", "token": "fake-token"])
        XCTAssertEqual(settings.pullCredential, .set)
        XCTAssertEqual(InfrastructurePage.pullCredentialState(.set), "Set")
        XCTAssertEqual(InfrastructurePage.pullCredentialState(.refused), "Refused")
        XCTAssertEqual(InfrastructureControl.setImagePullCredential(username: "u", token: "t").path, InfrastructureControl.prefix + "image_pull_credential")
        XCTAssertEqual(InfrastructureControl.setImagePullCredential(username: "u", token: "t").failurePrefix, "Couldn't set the pull credential")

        // Cancel closes the sheet.
        settings.openPullCredential()
        await settings.closeSheet()
        XCTAssertNil(settings.sheet)
    }

    func testClaudeConnectionReadsWhenItExpiresAndNeverATokenAndAnOlderSymphonysAsNone() throws {
        func connection(_ json: String) -> ClaudeConnection? { ClaudeConnection.decode(Data(json.utf8)) }
        let utc = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let connected = try XCTUnwrap(connection(#"{"connected":true,"expired":false,"set_at":"2026-12-08T10:00:00Z","expires_at":"2027-12-08T10:00:00Z"}"#))
        XCTAssertEqual(InfrastructurePage.claudeConnectionState(connected, timeZone: utc), "Connected · expires Dec 8, 2027")
        let expired = try XCTUnwrap(connection(#"{"connected":true,"expired":true,"expires_at":"2026-12-01T10:00:00Z"}"#))
        XCTAssertEqual(InfrastructurePage.claudeConnectionState(expired, timeZone: utc), "Expired Dec 1, 2026")
        XCTAssertEqual(InfrastructurePage.claudeConnectionState(ClaudeConnection(connected: true)), "Connected")
        XCTAssertEqual(InfrastructurePage.claudeConnectionState(ClaudeConnection(connected: true, expired: true)), "Expired")
        XCTAssertEqual(InfrastructurePage.claudeConnectionState(ClaudeConnection(connected: false)), "Not connected")
        XCTAssertEqual(connection(#"{"connected":false}"#), ClaudeConnection(connected: false))
        XCTAssertNil(connection(#"{}"#))

        // The fixtures hold a Claude not connected.
        let fixture = try Self.data("_base", "claude")
        XCTAssertEqual(ClaudeConnection.decode(fixture), ClaudeConnection(connected: false))
    }

    func testConnectClaudeOpensTheSignInPageFinishSendsTheCodeOnceAndDisconnectDeletesIt() async throws {
        var connected = false
        var opened: [URL] = []
        var sent: [(String, [String: String])] = []
        var refuseCode = true
        var refuseStart = false
        let settings = InfrastructureSettings(
            api: InfrastructureAPI(
                endpoint: { InfrastructureEndpoint(base: APIFixtures.baseURL, token: "t") },
                transport: { request in
                    let path = request.url?.path ?? ""
                    let answer = { (status: Int, json: String) in
                        (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
                    }
                    if path.hasSuffix("providers") { return answer(200, String(decoding: try Self.data("infrastructure", "providers"), as: UTF8.self)) }
                    if path.hasSuffix("hosts") { return answer(200, String(decoding: try Self.data("infrastructure", "hosts"), as: UTF8.self)) }
                    if path.hasSuffix("image_pull_credential") { return answer(200, #"{"set":false,"refused":false}"#) }
                    let connection = #"{"connected":\#(connected),"expired":false,"set_at":null,"expires_at":\#(connected ? #""2027-12-08T10:00:00Z""# : "null")}"#
                    guard request.httpMethod == "POST" else { return answer(200, connection) }
                    let body = try XCTUnwrap(JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: String])
                    sent.append((path, body))
                    if path.hasSuffix("/claude/login") {
                        if refuseStart { return answer(422, #"{"error":{"code":"claude_code_not_found","message":"Claude Code isn't installed."}}"#) }
                        return answer(200, #"{"login_id":"cl_1","url":"https://claude.ai/oauth/authorize?fake"}"#)
                    }
                    if path.hasSuffix("/code") {
                        if refuseCode {
                            refuseCode = false
                            return answer(422, #"{"error":{"code":"claude_login_failed","message":"That code wasn't accepted."}}"#)
                        }
                        connected = true
                        return answer(200, connection)
                    }
                    connected = false
                    return answer(200, #"{"connected":false,"expired":false,"set_at":null,"expires_at":null}"#)
                }
            ),
            copy: { _ in }, open: { opened.append($0) }
        )
        await settings.read()
        XCTAssertEqual(settings.claudeRow, ClaudeAccountRow(connection: ClaudeConnection(connected: false)))

        // Connect opens the sign-in page and the row shows the code field; Finish is off until a code is typed.
        await settings.connectClaude()
        XCTAssertEqual(opened, [URL(string: "https://claude.ai/oauth/authorize?fake")!])
        let login = try XCTUnwrap(settings.claudeLogin)
        XCTAssertEqual(login.loginID, "cl_1")
        XCTAssertEqual(settings.claudeRow?.finishWaitReason, "Enter the code the sign-in page showed")
        await settings.finishClaudeLogin()
        XCTAssertEqual(sent.count, 1)

        // A wrong code ends the login: the refusal shows under the row, and Connect starts again.
        settings.editClaudeCode(" wrong-code ")
        XCTAssertNil(settings.claudeRow?.finishWaitReason)
        await settings.finishClaudeLogin()
        XCTAssertEqual(sent.last?.0, "/" + InfrastructureControl.prefix + "claude/login/cl_1/code")
        XCTAssertEqual(sent.last?.1, ["code": "wrong-code"])
        XCTAssertNil(settings.claudeLogin)
        XCTAssertEqual(settings.claudeRefusal, "That code wasn't accepted.")
        XCTAssertFalse(try XCTUnwrap(settings.claudeConnection).connected)

        await settings.connectClaude()
        XCTAssertNil(settings.claudeRefusal)
        settings.editClaudeCode("good-code")
        await settings.finishClaudeLogin()
        XCTAssertNil(settings.claudeLogin)
        XCTAssertFalse(try XCTUnwrap(settings.claudeRow).acting)
        XCTAssertNil(settings.claudeRow?.actingReason)
        XCTAssertEqual(ClaudeAccountRow(connection: ClaudeConnection(connected: true), acting: true).actingReason, "Working")
        let connection = try XCTUnwrap(settings.claudeConnection)
        XCTAssertTrue(connection.connected)
        XCTAssertEqual(connection.expiresAt, ISO8601DateFormatter().date(from: "2027-12-08T10:00:00Z"))
        // Nothing typed after a login ended changes anything.
        settings.editClaudeCode("late")
        XCTAssertNil(settings.claudeLogin)

        await settings.disconnectClaude()
        XCTAssertEqual(sent.last?.0, "/" + InfrastructureControl.prefix + "claude/disconnect")
        XCTAssertFalse(try XCTUnwrap(settings.claudeConnection).connected)

        // A refused start says why and opens nothing.
        refuseStart = true
        await settings.connectClaude()
        XCTAssertEqual(settings.claudeRefusal, "Claude Code isn't installed.")
        XCTAssertNil(settings.claudeLogin)
        XCTAssertEqual(opened.count, 2)
    }

    func testClaudeControlsAndTheirFailureLines() {
        XCTAssertEqual(InfrastructureControl.startClaudeLogin.path, InfrastructureControl.prefix + "claude/login")
        XCTAssertEqual(InfrastructureControl.disconnectClaude.path, InfrastructureControl.prefix + "claude/disconnect")
        XCTAssertTrue(InfrastructureControl.startClaudeLogin.body.isEmpty)
        XCTAssertTrue(InfrastructureControl.disconnectClaude.body.isEmpty)
        XCTAssertEqual(InfrastructureControl.submitClaudeLoginCode(loginID: "cl_1", code: "c").body as? [String: String], ["code": "c"])
        XCTAssertEqual(InfrastructureControl.startClaudeLogin.failurePrefix, "Couldn't connect Claude")
        XCTAssertEqual(InfrastructureControl.submitClaudeLoginCode(loginID: "cl_1", code: "c").failurePrefix, "Couldn't finish connecting Claude")
        XCTAssertEqual(InfrastructureControl.disconnectClaude.failurePrefix, "Couldn't disconnect Claude")
        XCTAssertEqual(InfrastructureControl.disconnectClaude.method, "POST")
    }

    func testConnectAndFinishWaitLongerThanSymphonyWaitsForClaudeCode() async {
        // Symphony waits up to 30 s for the sign-in address and up to 120 s for the token.
        XCTAssertGreaterThan(InfrastructureControl.startClaudeLogin.timeout, 30)
        XCTAssertGreaterThan(InfrastructureControl.submitClaudeLoginCode(loginID: "cl_1", code: "c").timeout, 120)
        XCTAssertEqual(InfrastructureControl.disconnectClaude.timeout, InfrastructureAPI.timeout)

        var timeouts: [String: TimeInterval] = [:]
        let api = InfrastructureAPI(
            endpoint: { InfrastructureEndpoint(base: APIFixtures.baseURL, token: "t") },
            transport: { request in
                timeouts[request.url?.path ?? ""] = request.timeoutInterval
                return (Data("{}".utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        )
        _ = await api.send(.startClaudeLogin)
        _ = await api.send(.submitClaudeLoginCode(loginID: "cl_1", code: "c"))
        _ = await api.send(.disconnectClaude)
        XCTAssertEqual(timeouts["/" + InfrastructureControl.prefix + "claude/login"], 45)
        XCTAssertEqual(timeouts["/" + InfrastructureControl.prefix + "claude/login/cl_1/code"], 150)
        XCTAssertEqual(timeouts["/" + InfrastructureControl.prefix + "claude/disconnect"], InfrastructureAPI.timeout)
    }

    func testAStartAnswerThatIsNotALoginSaysSo() async {
        let settings = InfrastructureSettings(
            api: InfrastructureAPI(
                endpoint: { InfrastructureEndpoint(base: APIFixtures.baseURL, token: "t") },
                transport: { request in (Data("{}".utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!) }
            ),
            copy: { _ in }
        )
        await settings.connectClaude()
        XCTAssertNil(settings.claudeLogin)
        XCTAssertEqual(settings.claudeRefusal, "Couldn't connect Claude: Symphony's answer couldn't be read")
        // The read of `{}` is no connection: no Anthropic group.
        await settings.read()
        XCTAssertNil(settings.claudeRow)
    }

    func testAFailedReadDropsTheEarlierPageRatherThanShowItAgain() async throws {
        var answers = 0
        let settings = InfrastructureSettings(
            api: InfrastructureAPI(
                endpoint: { InfrastructureEndpoint(base: APIFixtures.baseURL, token: nil) },
                transport: { request in
                    let path = request.url?.path ?? ""
                    if path.hasSuffix("image_pull_credential") || path.hasSuffix("claude") {
                        return (Data(), HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!)
                    }
                    answers += 1
                    let fixture = path.hasSuffix("providers") ? "providers" : "hosts"
                    let status = answers <= 2 ? 200 : 404
                    let data = try Self.data("infrastructure", fixture)
                    return (data, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
                }
            ),
            copy: { _ in }
        )
        await settings.read()
        XCTAssertNotNil(settings.page)
        await settings.read()
        XCTAssertNil(settings.page)
        XCTAssertEqual(settings.readError, .unsupported)
        // No token: a write says so and sends nothing.
        await settings.check("pac_01M8X6A", kind: .host)
        XCTAssertEqual(settings.notice?.message, "Couldn't check the account: no control token")
    }

    func testAReadThatIsNotThePayloadOrNothingAnsweringSaysWhy() async throws {
        let garbage = InfrastructureSettings(
            api: InfrastructureAPI(
                endpoint: { InfrastructureEndpoint(base: APIFixtures.baseURL, token: "t") },
                transport: { request in (Data("{}".utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!) }
            ),
            copy: { _ in }
        )
        await garbage.read()
        XCTAssertEqual(garbage.readError, .failed("Symphony's infrastructure couldn't be read"))

        let silent = InfrastructureSettings(api: InfrastructureAPI(endpoint: { nil }, transport: { _ in throw URLError(.cannotConnectToHost) }), copy: { _ in })
        await silent.read()
        XCTAssertEqual(silent.readError, .unreachable)
        XCTAssertNil(silent.page)
    }
}
