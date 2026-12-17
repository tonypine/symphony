import XCTest
@testable import SymphonyBarCore

/// The Repos page's Infrastructure section (SY-9), from the fixtures QA walks and the Gallery draws:
/// `repos-infrastructure` (mayor-profile with production on a PC's own VM, linux-vm, and staging on br-se1-a, both live; docs-site and billing-api with no environment; and the
/// Save's answer with the read after it), `repos-infrastructure-provisioning` (production mid-deploy, with its steps),
/// `repos-infrastructure-failed` (production's deploy failed, with its cause) and `infrastructure-empty` (the provider
/// rows, Owned with no machine).
@MainActor
final class RepoInfrastructureTests: XCTestCase {
    private static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/director-app", isDirectory: true)
    /// The fixtures' clock: 3 December 2026, 06:15 UTC.
    private let now = ISO8601DateFormatter().date(from: "2026-12-03T06:15:00Z")!

    private static func data(_ fixture: String, _ name: String) throws -> Data {
        let own = fixtures.appendingPathComponent("\(fixture)/api/v1/infrastructure/\(name).json")
        let base = fixtures.appendingPathComponent("_base/api/v1/infrastructure/\(name).json")
        return try Data(contentsOf: FileManager.default.fileExists(atPath: own.path) ? own : base)
    }

    /// The section as the fixture's three reads draw it, at the fixtures' clock.
    static func section(_ fixture: String = "repos-infrastructure", now: Date) throws -> RepoInfrastructure {
        RepoInfrastructure(
            providers: try XCTUnwrap(InfrastructureProviders.decode(data(fixture, "providers"))),
            hosts: try XCTUnwrap(InfrastructureHosts.decode(data(fixture, "hosts"))),
            environments: try XCTUnwrap(InfrastructureEnvironments.decode(data(fixture, "environments"))),
            now: now
        )
    }

    private func section(_ fixture: String = "repos-infrastructure") throws -> RepoInfrastructure {
        try Self.section(fixture, now: now)
    }

    // MARK: - c1: the section menu

    func testInfrastructureIsTheSectionMenusLastEntryAfterReview() {
        XCTAssertEqual(RepoSection.allCases.map(\.title), ["Source", "Linear", "Workflow", "Review", "Infrastructure"])
        XCTAssertEqual(RepoSection.infrastructure.symbol, "cloud")
        // It is edited in place on the page, never through the repo's Edit sheet, and holds no settings group.
        XCTAssertNil(RepoSection.infrastructure.edit)
    }

    // MARK: - c2: the provider and the host

    func testTheFirstStepOffersThePoolsAccountsAndARefusedOneCannotBeChosen() throws {
        let section = try section()
        let cards = section.accountCards
        XCTAssertEqual(cards.map(\.title), ["Magalu · main", "Locaweb · tonypine", "Owned"])
        XCTAssertEqual(cards.map(\.line), ["br-se1", "Refused · 3 min ago", "1 machine enrolled"])
        XCTAssertEqual(cards.map(\.from), ["from R$ 103/mo", nil, nil])
        XCTAssertEqual(cards.map(\.hosts), ["1 host", "No host yet", "1 host"])
        XCTAssertEqual(cards.map(\.driver), ["driver magalu", "driver cloudstack", "cloud-init you boot"])
        XCTAssertEqual(cards.map(\.disabledReason), [nil, "The API key was refused (401).", nil])
        XCTAssertEqual(section.firstChoosableAccount, "pac_01M8X6A")
        XCTAssertNil(section.chooseHostReason("pac_01M8X6A"))
        XCTAssertEqual(section.chooseHostReason("pac_01M8X6C"), "The API key was refused (401).")
        XCTAssertEqual(section.chooseHostReason(nil), "Pick a host provider account.")
    }

    func testAnEmptyPoolOffersNoAccountToChooseOnlyTheWayToSettings() throws {
        let section = try section("infrastructure-empty")
        XCTAssertEqual(section.accountCards.map(\.title), ["Owned"])
        XCTAssertEqual(section.accountCards.map(\.disabledReason), ["No machine enrolled"])
        XCTAssertEqual(section.accountCards.map(\.line), ["No machine enrolled"])
        XCTAssertNil(section.firstChoosableAccount)
        XCTAssertEqual(section.chooseHostReason("pac_owned"), "No machine enrolled")
        XCTAssertEqual(RepoInfrastructure.addProviderTitle, "Add a provider")
        XCTAssertEqual(RepoInfrastructure.settingsPath, "Settings › Infrastructure")
    }

    /// A machine's agent owns its host VM and applies no manifest: the VM is offered, the machine never is, and Owned
    /// counts the machine once, not its VM as another.
    func testOwnedOffersAMachinesHostVMNotTheMachine() throws {
        let base = try section("infrastructure-empty")
        let hosts = #"{"hosts":[{"id":"m","name":"tony-pc","provider_account_id":"pac_owned","kind":"machine"},"#
            + #"{"id":"v","name":"symphony-host","provider_account_id":"pac_owned","kind":"host","machine_id":"m"},"#
            + #"{"id":"w","name":"bare-pc","provider_account_id":"pac_owned","kind":"machine"}]}"#
        let section = RepoInfrastructure(
            providers: base.providers, hosts: try XCTUnwrap(InfrastructureHosts.decode(Data(hosts.utf8))), environments: base.environments, now: now
        )
        XCTAssertEqual(section.hostCards("pac_owned").map(\.name), ["symphony-host"])
        XCTAssertEqual(section.accountCards.map(\.line), ["2 machines enrolled"])
        XCTAssertEqual(section.accountCards.map(\.hosts), ["1 host"])
        XCTAssertEqual(section.chooseHostReason("pac_owned"), nil)

        // A machine whose host VM hasn't joined yet offers nothing to run on.
        let bare = #"{"hosts":[{"id":"w","name":"bare-pc","provider_account_id":"pac_owned","kind":"machine"}]}"#
        let waiting = RepoInfrastructure(
            providers: base.providers, hosts: try XCTUnwrap(InfrastructureHosts.decode(Data(bare.utf8))), environments: base.environments, now: now
        )
        XCTAssertEqual(waiting.hostCards("pac_owned").map(\.name), [])
        XCTAssertEqual(waiting.accountCards.map(\.line), ["1 machine enrolled"])
        XCTAssertEqual(waiting.chooseHostReason("pac_owned"), "No host yet")
    }

    func testAnExistingHostShowsItsNameSizeAndWhatElseRunsOnItComputedFromTheEnvironments() throws {
        let section = try section()
        let magalu = section.hostCards("pac_01M8X6A")
        XCTAssertEqual(magalu.map(\.name), ["br-se1-a"])
        XCTAssertEqual(magalu.map(\.line), ["2 vCPU · 4 GB · 50 GB · mayor-profile"])
        XCTAssertEqual(magalu.map(\.price), ["R$ 103/mo"])
        XCTAssertEqual(magalu.map(\.heartbeat), ["agent 0.1.4 · 30 s ago"])
        XCTAssertEqual(magalu.map(\.memory), [36])
        XCTAssertEqual(magalu.map(\.disk), [18])

        // What runs on a host is a query over the environments, never the host's own field.
        var hosts = section.hosts
        hosts.hosts = hosts.hosts.map { var host = $0; host.repositories = ["stale"]; return host }
        let queried = RepoInfrastructure(providers: section.providers, hosts: hosts, environments: section.environments, now: now)
        XCTAssertEqual(queried.hostCards("pac_01M8X6A").map(\.line), ["2 vCPU · 4 GB · 50 GB · mayor-profile"])
        XCTAssertEqual(queried.repositories(on: "hst_01M8X6M"), ["mayor-profile"])
        let empty = RepoInfrastructure(providers: section.providers, hosts: hosts, environments: .init(environments: []), now: now)
        XCTAssertEqual(empty.hostCards("pac_01M8X6A").map(\.line), ["2 vCPU · 4 GB · 50 GB · nothing yet"])
    }

    func testANewHostTakesARegionAndASizeFromTheProviderRowWithItsDatedMonthlyPrice() throws {
        let section = try section()
        let new = try XCTUnwrap(section.newHost("pac_01M8X6A"))
        XCTAssertEqual(new.title, "New host on Magalu · main")
        XCTAssertEqual(new.regions, ["br-se1", "br-ne1"])
        XCTAssertEqual(new.defaultRegion, "br-se1")
        XCTAssertEqual(new.sizes, [.init(id: "cloud-bs1.small", spec: "2 vCPU · 4 GB · 50 GB", price: "R$ 103/mo")])
        XCTAssertEqual(new.line, "list price on 2026-12-03 · the agent installed by cloud-init on first boot")
        // Owned has no new host: its machines enrol on their own.
        XCTAssertNil(section.newHost("pac_owned"))
        XCTAssertTrue(section.isOwned("pac_owned"))

        var draft = InfrastructureDraft(repositoryID: "docs-site", name: "production", accountID: "pac_01M8X6A")
        XCTAssertEqual(section.describeReason(draft), "Pick a host.")
        draft.host = .new(region: "br-se1", sizeID: nil)
        XCTAssertEqual(section.describeReason(draft), "Pick a size.")
        draft.host = .new(region: "br-se1", sizeID: "cloud-bs1.small")
        XCTAssertNil(section.describeReason(draft))
        XCTAssertEqual(section.cost(draft), .init(host: "a new cloud-bs1.small host on Magalu · main", cost: "R$ 103/mo · list price on 2026-12-03"))
        // Nothing creates a host before the apply ticket: Save says so.
        XCTAssertEqual(section.saveReason(draft), RepoInfrastructure.newHostReason)
    }

    func testTheWalkGoesProviderHostEnvironmentAndBack() async throws {
        let model = model()
        await model.read()
        model.add("docs-site")
        var flow = try XCTUnwrap(model.flow(for: "docs-site"))
        XCTAssertNil(model.flow(for: "billing-api"))
        XCTAssertEqual(flow.step, .provider)
        XCTAssertEqual(flow.draft.accountID, "pac_01M8X6A")
        XCTAssertEqual(flow.draft.name, "production")

        // The refused account can't be picked.
        model.choose(account: "pac_01M8X6C")
        XCTAssertEqual(model.flow?.draft.accountID, "pac_01M8X6A")
        model.next()
        XCTAssertEqual(model.flow?.step, .host)
        // Describe the Environment waits for a host.
        model.next()
        XCTAssertEqual(model.flow?.step, .host)
        model.chooseNewHost()
        XCTAssertEqual(model.flow?.draft.host, .new(region: "br-se1", sizeID: "cloud-bs1.small"))
        model.chooseNewHost(region: "br-ne1")
        XCTAssertEqual(model.flow?.draft.host, .new(region: "br-ne1", sizeID: "cloud-bs1.small"))
        model.choose(host: "hst_01M8X6G")
        model.next()
        flow = try XCTUnwrap(model.flow)
        XCTAssertEqual(flow.step, .environment)
        XCTAssertEqual(flow.draft.host, .existing("hst_01M8X6G"))
        model.back()
        XCTAssertEqual(model.flow?.step, .host)
        model.back()
        XCTAssertEqual(model.flow?.step, .provider)
        // Picking another account drops the host picked on the first.
        model.next()
        model.choose(host: "hst_01M8X6G")
        model.back()
        model.choose(account: "pac_owned")
        XCTAssertNil(model.flow?.draft.host)
        model.back()
        XCTAssertNil(model.flow)
    }

    // MARK: - c3: the environment

    func testTheEnvironmentStepOffersTheCatalogueWithRedisOffAndTheDomainProxiedAndTheRollout() throws {
        let section = try section()
        XCTAssertEqual(InfrastructureCatalogue.allCases.map(\.title), ["Site", "API", "Worker", "Postgres", "Redis"])
        let draft = InfrastructureDraft(repositoryID: "docs-site", name: section.newName(for: "docs-site"), domainAccountID: "dpa_01M8X6E")
        XCTAssertEqual(draft.onServices, [.site, .api, .postgres])
        XCTAssertEqual(draft.services[.redis]?.on, false)
        XCTAssertEqual(draft.services[.site]?.size, "s")
        XCTAssertEqual(draft.services[.postgres]?.diskGB, 20)
        XCTAssertTrue(draft.proxied)
        XCTAssertEqual(draft.healthPath, "/health")
        XCTAssertEqual(draft.drainSeconds, "15")
        XCTAssertEqual(InfrastructureCatalogue.sizes.map(\.title), ["Small", "Medium", "Large"])
        XCTAssertTrue(InfrastructureCatalogue.site.sized)
        XCTAssertFalse(InfrastructureCatalogue.redis.sized)
        // The domain's provider account, with its check.
        XCTAssertEqual(section.domainAccounts.map(\.name), ["Cloudflare · tonypine"])
        XCTAssertEqual(section.domainCheck("dpa_01M8X6E")?.line, "Checked 5 min ago")
        XCTAssertNil(section.domainCheck(nil))
        // A repository with production gets staging next, and the step offers only the names it hasn't.
        XCTAssertEqual(section.newName(for: "mayor-profile"), "environment-3")
        XCTAssertEqual(section.names(for: "docs-site"), ["production", "staging"])
        XCTAssertEqual(section.names(for: "mayor-profile"), ["environment-3"])
    }

    func testARevisionsBodyHoldsOnlyTheServicesThatAreOn() throws {
        var draft = InfrastructureDraft(repositoryID: "docs-site", name: "production", domainAccountID: "dpa_01M8X6E")
        draft.host = .existing("hst_01M8X6G")
        draft.services[.api]?.publicCache = true
        draft.services[.api]?.size = "m"
        let body = draft.body(savedBy: "tony")
        XCTAssertEqual(body["repository_id"] as? String, "docs-site")
        XCTAssertEqual(body["name"] as? String, "production")
        XCTAssertEqual(body["host_id"] as? String, "hst_01M8X6G")
        XCTAssertEqual(body["saved_by"] as? String, "tony")
        let services = try XCTUnwrap(body["services"] as? [String: [String: Any]])
        XCTAssertEqual(Set(services.keys), ["site", "api", "postgres"])
        XCTAssertEqual(services["api"]?["size"] as? String, "m")
        XCTAssertEqual(services["api"]?["public_cache"] as? Bool, true)
        XCTAssertEqual(services["postgres"]?["disk_gb"] as? Int, 20)
        XCTAssertNil(services["site"]?["public_cache"])
        XCTAssertEqual((body["rollout"] as? [String: Any])?["drain_seconds"] as? Int, 15)
        // No domain name, no domain.
        XCTAssertNil(body["domain"])
        draft.domainName = "docs.mayor.com.br"
        let domain = try XCTUnwrap(draft.body(savedBy: "tony")["domain"] as? [String: Any])
        XCTAssertEqual(domain["name"] as? String, "docs.mayor.com.br")
        XCTAssertEqual(domain["domain_provider_account_id"] as? String, "dpa_01M8X6E")
        XCTAssertEqual(domain["proxied"] as? Bool, true)
    }

    // MARK: - c4: Save

    /// Every request the section sent, as `METHOD path`, and the bodies of its writes.
    private var requests: [String] = []
    private var bodies: [[String: Any]] = []

    private func model(_ fixture: String = "repos-infrastructure") -> RepoInfrastructureModel {
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("repo-infrastructure-\(UUID().uuidString).jsonl")
        let fixtures = APIFixtures(directory: Self.fixtures.appendingPathComponent(fixture), requestLog: log, bundledBase: nil)
        let transport: ControlAPI.Transport = { [weak self] request in
            let line = "\(request.httpMethod ?? "GET") \(request.url?.path ?? "")"
            let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            await MainActor.run {
                self?.requests.append(line)
                if let body { self?.bodies.append(body) }
            }
            return try await fixtures.transport(request)
        }
        return RepoInfrastructureModel(
            api: InfrastructureAPI(endpoint: { InfrastructureEndpoint(base: APIFixtures.baseURL, token: APIFixtures.token) }, transport: transport),
            now: { APIFixtures.clockStart }, person: { "tony" }
        )
    }

    func testSaveSendsOneRevisionAndNoOtherWriteThenShowsItNotAppliedYet() async throws {
        let model = model()
        await model.read()
        XCTAssertNil(try XCTUnwrap(model.section).situation("docs-site"))
        model.add("docs-site")
        model.next()
        model.choose(host: "hst_01M8X6G")
        model.next()
        model.update { $0.domainName = "docs.mayor.com.br" }
        await model.save()

        XCTAssertNil(model.flow)
        XCTAssertNil(model.saveError)
        XCTAssertEqual(requests.filter { !$0.hasPrefix("GET ") }, ["POST /api/v1/control/infrastructure/environments"])
        let reads = Set([InfrastructureProviders.path, InfrastructureHosts.path, InfrastructureEnvironments.path].map { "GET /" + $0 })
        XCTAssertTrue(requests.filter { $0.hasPrefix("GET ") }.allSatisfy(reads.contains))
        let body = try XCTUnwrap(bodies.first)
        XCTAssertEqual(body["repository_id"] as? String, "docs-site")
        XCTAssertEqual(body["host_id"] as? String, "hst_01M8X6G")
        XCTAssertEqual(body["saved_by"] as? String, "tony")
        XCTAssertEqual(Set(((body["services"] as? [String: Any]) ?? [:]).keys), ["site", "api", "postgres"])

        // The read after the Save says once that nothing is deployed, where its button is.
        let section = try XCTUnwrap(model.section)
        XCTAssertNil(section.situation("docs-site"))
        let row = try XCTUnwrap(section.rows("docs-site").first)
        XCTAssertEqual([row.state, row.versionedState], ["Not deployed yet", "Not deployed yet"])
        XCTAssertEqual(row.status, .you)
        XCTAssertEqual(row.notes, [])
        XCTAssertTrue(row.deployFirst)
    }

    func testAnEngineRefusalStaysOnTheDraftUnderSave() async throws {
        let model = RepoInfrastructureModel(
            api: InfrastructureAPI(
                endpoint: { InfrastructureEndpoint(base: APIFixtures.baseURL, token: APIFixtures.token) },
                transport: { request in
                    let status = request.httpMethod == "POST" ? 422 : 200
                    let path = request.url?.path ?? ""
                    let body: Data = if request.httpMethod == "POST" {
                        Data(#"{"error":{"code":"unknown_host","message":"No host hst_x."}}"#.utf8)
                    } else {
                        try Self.data("repos-infrastructure", (path as NSString).lastPathComponent)
                    }
                    return (body, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
                }
            ),
            now: { self.now }, person: { "tony" }
        )
        await model.read()
        model.add("docs-site")
        model.next()
        model.choose(host: "hst_01M8X6G")
        model.next()
        await model.save()
        XCTAssertEqual(model.saveError, "No host hst_x.")
        XCTAssertEqual(model.flow?.step, .environment)
        // Editing the draft clears it; Cancel drops the walk.
        model.update { $0.domainName = "x" }
        XCTAssertNil(model.saveError)
        model.cancel()
        XCTAssertNil(model.flow)
    }

    func testSaveWaitsForAHostANameAndADrain() throws {
        let section = try section()
        var draft = InfrastructureDraft(repositoryID: "docs-site", name: "production")
        XCTAssertEqual(section.saveReason(draft), "Pick a host.")
        draft.host = .existing("hst_01M8X6G")
        XCTAssertNil(section.saveReason(draft))
        draft.drainSeconds = "soon"
        XCTAssertEqual(section.saveReason(draft), "The drain is a number of seconds.")
        draft.drainSeconds = "15"
        draft.name = " "
        XCTAssertEqual(section.saveReason(draft), "Name the environment.")
    }

    // MARK: - c5: the environments

    func testARepositoryWithEnvironmentsShowsEachWithItsHostItsVersionAndItsStatus() throws {
        let section = try section()
        let rows = section.rows("mayor-profile")
        XCTAssertEqual(rows.map(\.name), ["production", "staging"])
        XCTAssertEqual(rows.map(\.host), ["linux-vm", "br-se1-a"])
        XCTAssertEqual(rows.map(\.domain), ["mayor.com.br", "staging.mayor.com.br"])
        XCTAssertEqual(rows.map(\.state), ["Live · 2 min ago", "Live · 4 h ago"])
        XCTAssertEqual(rows.map(\.versionedState), ["Live · 3f9c1d7 · 2 min ago", "Live · 3f9c1d7 · 4 h ago"])
        XCTAssertEqual(rows.map(\.status), [.done, .done])
        XCTAssertEqual(rows.map(\.deployTitle), ["Deploy…", "Deploy…"])
        XCTAssertEqual(rows.map(\.deployFirst), [false, false])
        XCTAssertEqual(rows.map(\.notes), [[], []])
        let situation = try XCTUnwrap(section.situation("mayor-profile"))
        XCTAssertEqual(situation.word, "Live")
        XCTAssertEqual(situation.cause, "production and staging")
        XCTAssertNil(situation.age, "each has its own")
        var production = section.environments
        production.environments.removeLast()
        let alone = try XCTUnwrap(self.section(of: production).situation("mayor-profile"))
        XCTAssertEqual([alone.cause, alone.age], ["production on linux-vm", "2 min ago"])
        // A repository with none shows the empty block.
        XCTAssertEqual(section.rows("docs-site"), [])
        XCTAssertNil(section.situation("docs-site"))
    }

    // MARK: - c6: deploying, live, failed

    func testTheLiveStateShowsTheURLAndEachServicesHealthAsItsHostLastSaidIt() throws {
        let section = try section()
        let production = try XCTUnwrap(section.featured("mayor-profile"))
        XCTAssertEqual(production.name, "production")
        XCTAssertEqual(section.url(production)?.absoluteString, "https://mayor.com.br")
        let health = section.health(production)
        XCTAssertEqual(health.map(\.service), [.site, .api, .worker, .postgres, .redis])
        XCTAssertEqual(health.map(\.health), ["healthy", "healthy", "running", "healthy", "healthy"])
        XCTAssertEqual(health.map(\.status), [.done, .done, .done, .done, .done])
        let rows = section.whereRows(production)
        XCTAssertEqual(rows.map(\.label), ["Version", "Host", "Agent", "Domain", "Rollout"], "a machine of one's own has no provider")
        XCTAssertEqual(rows.map(\.value), ["Show the mayor's agenda by week · 3f9c1d7", "linux-vm", "0.1.4 · heartbeat 48 s ago", "https://mayor.com.br", "health /healthz · drain 15 s"])
        XCTAssertEqual(rows.compactMap(\.url).map(\.absoluteString), ["https://mayor.com.br"])
        XCTAssertEqual(rows.first { $0.label == "Domain" }?.detail, "Cloudflare · tonypine, proxied")
        XCTAssertEqual(rows.first { $0.label == "Host" }?.detail, "4 vCPU · 8 GB · 80 GB")
        let staging = try XCTUnwrap(section.environments(of: "mayor-profile").last)
        XCTAssertEqual(section.whereRows(staging).first { $0.label == "Provider" }?.value, "Magalu · main")
    }

    func testARunningDeployShowsItsStepsUnderItsEnvironmentWhichIsStillLive() throws {
        let section = try section("repos-infrastructure-provisioning")
        let rows = section.rows("mayor-profile")
        XCTAssertEqual(rows.map(\.state), ["Live · 1 day ago", "Live · 4 h ago"])
        XCTAssertEqual(rows.map(\.status), [.done, .done])
        XCTAssertEqual(rows.map(\.deployTitle), [nil, "Deploy…"])
        guard case let .deploying(title, steps)? = rows[0].notes.first else { return XCTFail("notes \(rows[0].notes)") }
        XCTAssertEqual(rows.map(\.notes.count), [1, 0])
        XCTAssertEqual(title, "Deploying Publish decrees from the API · b81e6f2")
        XCTAssertEqual(steps.map(\.state), [.done, .done, .done, .current, .pending, .pending])
        XCTAssertEqual(steps.map(\.seconds), [0, 12, 1, nil, nil, nil])
        XCTAssertEqual(steps.first?.title, "Make the host reachable")
        XCTAssertEqual(section.featured("mayor-profile")?.live?.commit.prefix(7), "3f9c1d7")
        XCTAssertEqual(section.situation("mayor-profile")?.word, "Live")
    }

    func testAFailedDeployIsSaidUnderItsEnvironmentWhichIsStillLive() throws {
        let section = try section("repos-infrastructure-failed")
        let rows = section.rows("mayor-profile")
        XCTAssertEqual(rows.map(\.deployTitle), ["Try Again…", "Deploy…"])
        XCTAssertEqual(rows.map(\.state), ["Live · 1 day ago", "Live · 4 h ago"])
        XCTAssertEqual(rows.map(\.status), [.done, .done])
        guard case let .failed(title, age, steps, cause, output)? = rows[0].notes.first else { return XCTFail("notes \(rows[0].notes)") }
        XCTAssertEqual(title, "Publish decrees from the API · b81e6f2 was not deployed")
        XCTAssertEqual(age, "24 min ago")
        XCTAssertEqual(steps.map(\.state), [.done, .done, .done, .failed], "what never began is not said")
        XCTAssertEqual(steps.last?.title, "Update the database")
        XCTAssertEqual(cause, "The migration ended with status 1.")
        XCTAssertTrue(try XCTUnwrap(output).hasPrefix("Applying 0007_decrees.sql\nerror:"))
        XCTAssertEqual(section.situation("mayor-profile")?.status, .done)
    }

    private func production(_ change: (inout InfrastructureEnvironment) -> Void) throws -> (section: RepoInfrastructure, environment: InfrastructureEnvironment) {
        var environment = try section().environments.environments[0]
        change(&environment)
        return (try section(of: InfrastructureEnvironments(environments: [environment])), environment)
    }

    func testWhatRunsIsTheLiveVersionsOwnWhateverWasSavedSince() throws {
        let (section, environment) = try production {
            $0.revision?.domain?.name = "new.example.com"
            $0.revision?.services["redis"] = nil
            $0.live?.services.removeAll { $0 == "worker" }
            $0.appliedRevisionID = "enr_before"
        }
        XCTAssertEqual(section.rows("mayor-profile").first?.domain, "mayor.com.br")
        XCTAssertEqual(section.url(environment)?.absoluteString, "https://mayor.com.br")
        let rows = section.whereRows(environment)
        XCTAssertEqual(rows.first { $0.label == "Domain" }?.value, "https://mayor.com.br")
        XCTAssertNil(rows.first { $0.label == "Domain" }?.detail, "its account is the saved domain's")
        XCTAssertNil(rows.first { $0.label == "Rollout" }, "the one saved is not the one that runs")
        XCTAssertEqual(Set(section.health(environment).map(\.service.rawValue)), ["site", "api", "postgres", "redis"], "Worker is saved, Redis still runs")
        XCTAssertEqual(section.rows("mayor-profile").first?.notes.count, 1, "what is saved is said as not deployed")
    }

    func testItIsLiveInGreenOnlyWhileItsAddressAnswersAndItsHostIsHeardAndSaysEveryServiceIsWell() throws {
        let unwell = try production { $0.health["api"] = "unhealthy" }
        let row = try XCTUnwrap(unwell.section.rows("mayor-profile").first)
        XCTAssertEqual([row.state, row.versionedState], ["API unhealthy", "API unhealthy · 3f9c1d7"])
        XCTAssertEqual(row.status, .problem)
        XCTAssertFalse(row.live)
        XCTAssertEqual(unwell.section.situation("mayor-profile")?.word, "API unhealthy")
        XCTAssertEqual(unwell.section.situation("mayor-profile")?.cause, "production on linux-vm")

        let several = try production { ($0.health["api"], $0.health["site"]) = ("unhealthy", "missing") }
        XCTAssertEqual(several.section.rows("mayor-profile").first?.state, "2 services not healthy")

        let silent = try production { $0.hostSilent = true }
        XCTAssertEqual(silent.section.rows("mayor-profile").first?.state, "Host silent")
        XCTAssertEqual(silent.section.situation("mayor-profile")?.status, .you)
        XCTAssertEqual(Set(silent.section.health(silent.environment).map(\.said)), ["not reported"], "what it said before is not how it is")

        // The visitors' side first: it is known, whatever the host says or no longer says.
        let unanswered = try production { ($0.addressUnanswered, $0.hostSilent, $0.cause) = (true, true, "mayor.com.br answers 502 from outside.") }
        let down = try XCTUnwrap(unanswered.section.rows("mayor-profile").first)
        XCTAssertEqual(down.state, "Not answering")
        XCTAssertEqual(down.status, .problem)
        XCTAssertFalse(down.live)
        XCTAssertEqual(down.notes, [.attention("mayor.com.br answers 502 from outside.")])
        XCTAssertEqual(unanswered.section.situation("mayor-profile")?.word, "Not answering")
        let said = #"{"environments":[{"id":"e","repository_id":"shop","name":"production","host_id":"h","status":"live","steps":null,"address_unanswered":true}]}"#
        XCTAssertEqual(InfrastructureEnvironments.decode(Data(said.utf8))?.environments.first?.addressUnanswered, true)

        let starting = try production { $0.health["api"] = "starting" }
        XCTAssertEqual(starting.section.situation("mayor-profile")?.word, "Live")
        XCTAssertEqual(starting.section.health(starting.environment).first { $0.service == .api }?.status, .working)
        XCTAssertEqual(starting.section.health(starting.environment).first { $0.service == .site }?.said, "healthy on its host")

        // A migration that ended is not a service: neither shown nor wrong.
        let migrated = try production { $0.health["migrate"] = "finished" }
        XCTAssertEqual(migrated.section.situation("mayor-profile")?.word, "Live")
        XCTAssertEqual(migrated.section.health(migrated.environment), starting.section.health(try production { _ in }.environment))

        // What is still to be done after a deploy is said under one that is live.
        let cause = try production { $0.cause = "The address is elsewhere." }
        XCTAssertEqual(cause.section.rows("mayor-profile").first?.notes, [.attention("The address is elsewhere.")])
    }

    func testOnlyWhatTheFailedStepPrintedIsShownUnderIt() throws {
        let said = { (output: String) in
            #"{"environments":[{"id":"e","repository_id":"shop","name":"production","host_id":"h","status":"failed","cause":"It does not answer.","steps":[],"live":null,"deploy":{"id":"d","commit":"b81e6f2","state":"failed","output":\#(output),"migration_output":"1 migration ran"}}]}"#
        }
        for (output, shown) in [("null", nil), (#""exit 1""#, "exit 1")] as [(String, String?)] {
            let environment = try XCTUnwrap(InfrastructureEnvironments.decode(Data(said(output).utf8))?.environments.first)
            XCTAssertEqual(environment.deploy?.output, shown)
        }
    }

    /// Red is for an environment nothing serves.
    func testAnEnvironmentIsRedOnlyWhenNothingServes() throws {
        var environments = try section("repos-infrastructure-failed").environments
        environments.environments = [environments.environments[0]]
        environments.environments[0].live = nil
        let down = try section(of: environments)
        XCTAssertEqual(down.rows("mayor-profile").map(\.status), [.problem])
        XCTAssertEqual(down.rows("mayor-profile").map(\.state), ["Not live"])
        XCTAssertEqual(down.situation("mayor-profile")?.word, "Not live")
        XCTAssertNil(down.featured("mayor-profile"))
        environments.environments[0].status = "applying"
        let first = try section(of: environments)
        XCTAssertEqual(first.rows("mayor-profile").map(\.status), [.working])
        XCTAssertEqual(first.situation("mayor-profile")?.word, "Deploying")
    }

    func testWhatIsNotDoneYetIsSaidUnderALiveEnvironment() throws {
        var environments = try section().environments
        environments.environments[0].cause = "The old address is not removed yet: Cloudflare did not answer. Symphony tries again by itself."
        environments.environments[0].appliedRevisionID = "enr_before"
        let row = try XCTUnwrap(section(of: environments).rows("mayor-profile").first)
        XCTAssertEqual(row.status, .done)
        XCTAssertEqual(row.notes, [
            .attention("The old address is not removed yet: Cloudflare did not answer. Symphony tries again by itself."),
            .attention("Changes saved 2 min ago are not deployed yet."),
        ])
    }

    private func section(of environments: InfrastructureEnvironments) throws -> RepoInfrastructure {
        let read = try section()
        return RepoInfrastructure(providers: read.providers, hosts: read.hosts, environments: environments, now: now)
    }

    // MARK: - c7: a Save that loses data

    func testASaveThatLosesDataNamesItInTheSaveSheetAndSendsNothingBeforeTheConfirmation() async throws {
        let model = model()
        await model.read()
        let production = try XCTUnwrap(model.section?.environments(of: "mayor-profile").first)
        model.edit(production)
        let flow = try XCTUnwrap(model.flow)
        XCTAssertEqual(flow.step, .environment)
        XCTAssertTrue(flow.draft.editing)
        XCTAssertEqual(flow.draft.onServices, [.site, .api, .worker, .postgres, .redis])
        XCTAssertEqual(flow.draft.host, .existing("hst_01M8X6M"))
        XCTAssertEqual(flow.draft.drainSeconds, "15")

        model.update { draft in
            draft.services[.redis]?.on = false
            draft.services[.postgres]?.diskGB = 10
        }
        await model.save()
        XCTAssertEqual(
            model.dataLoss,
            InfrastructureDataLoss(environment: "production", lines: ["Postgres's disk shrinks from 20 GB to 10 GB.", "Redis and its data are removed."])
        )
        XCTAssertEqual(model.dataLoss?.title, "Save production?")
        XCTAssertTrue(requests.allSatisfy { $0.hasPrefix("GET ") })

        // Cancel keeps the draft and sends nothing; the confirmation sends the revision, and nothing else.
        model.dismissDataLoss()
        XCTAssertNil(model.dataLoss)
        XCTAssertNotNil(model.flow)
        XCTAssertTrue(requests.allSatisfy { $0.hasPrefix("GET ") })
        await model.save()
        await model.confirmDataLoss()
        XCTAssertNil(model.dataLoss)
        XCTAssertEqual(requests.filter { !$0.hasPrefix("GET ") }, ["POST /api/v1/control/infrastructure/environments"])
        XCTAssertFalse(requests.contains { $0.contains("inbox") || $0.contains("question") || $0.contains("decide") })
        XCTAssertEqual(Set(((bodies.first?["services"] as? [String: Any]) ?? [:]).keys), ["site", "api", "worker", "postgres"])
    }

    func testRemovingPostgresLosesItsDataAndAddingAServiceLosesNothing() {
        let revision = InfrastructureRevision(
            id: "enr", number: 2, services: ["site": .init(size: "s"), "postgres": .init(diskGB: 20)]
        )
        var draft = InfrastructureDraft(repositoryID: "r", name: "production")
        draft.services[.postgres]?.on = false
        XCTAssertEqual(draft.dataLoss(from: revision), ["Postgres and its data are removed."])
        draft.services[.postgres]?.on = true
        draft.services[.postgres]?.diskGB = 40
        draft.services[.redis]?.on = true
        XCTAssertEqual(draft.dataLoss(from: revision), [])
        XCTAssertEqual(draft.dataLoss(from: nil), [])
    }

    // MARK: - c8: the Gallery's states come from the fixtures the app draws

    func testEachStateTheGalleryDrawsComesFromTheFixturesTheAppDraws() throws {
        // none, provider, host, environment: a repository with no environment, and the walk on it.
        let live = try section()
        XCTAssertTrue(live.environments(of: "docs-site").isEmpty)
        XCTAssertFalse(live.accountCards.isEmpty)
        XCTAssertFalse(live.hostCards("pac_01M8X6A").isEmpty)
        XCTAssertNotNil(live.newHost("pac_01M8X6A"))
        // provisioning, live, failed.
        XCTAssertEqual(try section("repos-infrastructure-provisioning").rows("mayor-profile").first?.notes.count, 1)
        XCTAssertEqual(live.situation("mayor-profile")?.word, "Live")
        XCTAssertEqual(try section("repos-infrastructure-failed").rows("mayor-profile").first?.notes.count, 1)
        // Every one of them serves the repos the page lists.
        for fixture in ["repos-infrastructure", "repos-infrastructure-provisioning", "repos-infrastructure-failed"] {
            let repos = try Data(contentsOf: Self.fixtures.appendingPathComponent("\(fixture)/api/v1/repos.json"))
            let keys = (try JSONSerialization.jsonObject(with: repos) as? [String: Any])?["repos"] as? [[String: Any]]
            XCTAssertEqual(keys?.compactMap { $0["key"] as? String }, ["mayor-profile", "docs-site", "billing-api"], fixture)
        }
    }

    // MARK: - The read

    func testAFailedReadSaysWhyAndShowsNoEarlierRead() async throws {
        let fail = Flag()
        let model = RepoInfrastructureModel(
            api: InfrastructureAPI(
                endpoint: { InfrastructureEndpoint(base: APIFixtures.baseURL, token: APIFixtures.token) },
                transport: { request in
                    let path = request.url?.path ?? ""
                    let status = fail.on && path.hasSuffix("environments") ? 404 : 200
                    let body: Data = fail.on && path.hasSuffix("hosts") ? Data("{}".utf8) : try Self.data("repos-infrastructure", (path as NSString).lastPathComponent)
                    return (body, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
                }
            ),
            now: { self.now }, person: { "tony" }
        )
        await model.read()
        XCTAssertNotNil(model.section)
        fail.on = true
        await model.read()
        XCTAssertNil(model.section)
        XCTAssertEqual(model.readError, .unsupported)

        XCTAssertNil(InfrastructureEnvironments.decode(Data("{}".utf8)))
        let unreadable = RepoInfrastructureModel(
            api: InfrastructureAPI(
                endpoint: { InfrastructureEndpoint(base: APIFixtures.baseURL, token: nil) },
                transport: { request in (Data("{}".utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!) }
            )
        )
        await unreadable.read()
        XCTAssertEqual(unreadable.readError, .failed("Symphony's infrastructure couldn't be read"))
        XCTAssertEqual(InfrastructureControl.saveEnvironment(.init(draft: .init(repositoryID: "r", name: "n"), savedBy: "t")).failurePrefix, "Couldn't save the environment")
    }
}

/// A switch a transport reads while a test flips it.
private final class Flag: @unchecked Sendable {
    var on = false
}
