import XCTest
@testable import SymphonyBarCore

/// The page that makes an environment or edits one: what its fields fill, what its switches and its hosts say, and when
/// its button is on. Every fact about a name, an address or memory is Symphony's answer.
final class EnvironmentFormTests: XCTestCase {
    private func form(_ setup: String, edits: Bool = false) throws -> EnvironmentForm {
        EnvironmentForm(
            repositoryID: "shop", environmentID: edits ? "env_01M8X6R" : nil, environmentName: edits ? "production" : nil,
            setup: try XCTUnwrap(EnvironmentSetup.decode(RepoInfrastructureTests.data("setup/\(setup)")))
        )
    }

    private func check(_ name: String) throws -> EnvironmentCheck { try XCTUnwrap(EnvironmentCheck.decode(RepoInfrastructureTests.data("check/\(name)"))) }

    func testTheNameFillsTheSubdomainUntilASubdomainIsWritten() throws {
        var form = try form("new")
        XCTAssertEqual(form.title, "New environment")
        XCTAssertEqual(form.saveTitle, "Create Environment")
        form.write(name: "staging")
        XCTAssertEqual(form.addresses["site"]?.subdomain, "staging")
        form.write(subdomain: "next", of: "site")
        form.write(name: "beta")
        XCTAssertEqual(form.name, "beta")
        XCTAssertEqual(form.addresses["site"]?.subdomain, "next")
    }

    func testEachWebAppThatIsOnHasAnAddress() throws {
        var form = try form("two-web-apps")
        XCTAssertEqual(form.servedWebApps.map { form.addressLabel($0.name) }, ["Address of site", "Address of admin"])
        form.toggle(webApp: "admin")
        XCTAssertEqual(form.servedWebApps.map { form.addressLabel($0.name) }, ["Address"])
        let draft = try XCTUnwrap(form.draft)
        XCTAssertEqual(Set(draft.memoryLimitsMB.keys), ["site", "api", "worker", "postgres", "redis"])
        XCTAssertEqual(Set(draft.addresses.keys), ["site"])
        form.toggle(webApp: "site")
        XCTAssertEqual(form.servedWebApps.map(\.name), ["site"], "at least one web app stays")
    }

    func testASwitchThatCannotMoveSaysWhy() throws {
        var form = try form("new")
        XCTAssertEqual(form.switchReason("site"), "The only web app")
        XCTAssertEqual(form.switchReason("api"), "site depends on it")
        XCTAssertEqual(form.switchReason("postgres"), "api depends on it")
        XCTAssertEqual(form.switchReason("worker"), "Always deployed")
        form = try self.form("two-web-apps")
        XCTAssertNil(form.switchReason("admin"))
        XCTAssertEqual(form.switchReason("api"), "site and admin depend on it")
        form.toggle(webApp: "admin")
        XCTAssertNil(form.switchReason("admin"), "it can be turned on again")
        XCTAssertEqual(form.switchReason("site"), "At least one web app")
    }

    /// Whether data runs is Symphony's word from its check of the draft; a limit picked for what is off is kept.
    func testADataServiceOnlyAnOffWebAppNeedsIsOffAsSymphonyChecksIt() throws {
        var form = try form("data-of-one-web-app")
        let on = { (form: EnvironmentForm) in form.services.filter(form.isOn).map(\.name) }
        XCTAssertEqual(on(form), ["site", "admin", "api", "postgres", "redis"])
        XCTAssertEqual(form.switchReason("redis"), "admin depends on it")
        form.choose(memoryMB: 1024, of: "redis")
        form.choose(memoryMB: 512, of: "admin")
        form.toggle(webApp: "admin")
        let draft = try XCTUnwrap(form.draft)
        XCTAssertEqual(Set(draft.memoryLimitsMB.keys), ["site", "api", "postgres", "redis"], "Symphony reads only the limits of what runs")
        let answer = try check("data-of-one-web-app")
        form.answered(answer, about: draft)
        XCTAssertEqual(on(form), ["site", "api", "postgres"])
        XCTAssertEqual(answer.serviceCount, on(form).count)
        XCTAssertEqual(form.switchReason("redis"), "Only admin uses it, and admin is off")

        // Switched back on, admin and its data have the limits picked for them.
        form.toggle(webApp: "admin")
        XCTAssertEqual(form.draft?.memoryLimitsMB["admin"], 512)
        XCTAssertEqual(form.draft?.memoryLimitsMB["redis"], 1024)
    }

    private func fileStorageForm(appliedStorageLimitsMB: [String: Int] = [:]) throws -> EnvironmentForm {
        EnvironmentForm(
            repositoryID: "shop", environmentID: "env_01M8X6R", environmentName: "production", appliedStorageLimitsMB: appliedStorageLimitsMB,
            setup: try XCTUnwrap(EnvironmentSetup.decode(RepoInfrastructureTests.data("setup/file-storage")))
        )
    }

    func testAStorageLimitIsPickedAndSentBesideTheMemoryLimit() throws {
        var form = try fileStorageForm()
        XCTAssertEqual(form.storageLimitsMB, ["file-storage": 5120], "nothing else has one")
        form.choose(storageLimitMB: 10_240, of: "file-storage")
        let services = try XCTUnwrap(form.draft?.body["services"] as? [String: [String: Int]])
        XCTAssertEqual(services["file-storage"], ["memory_mb": 256, "storage_limit_mb": 10_240])
        XCTAssertEqual(services["postgres"], ["memory_mb": 1024])
    }

    func testAStorageLimitCanOnlyGrowOnceApplied() throws {
        XCTAssertEqual(try fileStorageForm().storageLimitStepsMB(of: "file-storage"), [1024, 2048, 5120, 10_240, 20_480, 51_200, 102_400])
        var form = try fileStorageForm(appliedStorageLimitsMB: ["file-storage": 5120])
        XCTAssertEqual(form.storageLimitStepsMB(of: "file-storage"), [5120, 10_240, 20_480, 51_200, 102_400])
        form.choose(storageLimitMB: 20_480, of: "file-storage")
        XCTAssertEqual(form.storageLimitStepsMB(of: "file-storage").first, 5120, "a limit picked and not applied can still go down")
        form.choose(storageLimitMB: 8192, of: "file-storage")
        XCTAssertEqual(form.storageLimitStepsMB(of: "file-storage"), [5120, 8192, 10_240, 20_480, 51_200, 102_400], "the one it has is among them")
        XCTAssertEqual(form.storageLimitStepsMB(of: "postgres"), [])
    }

    func testFileStorageRunsAsSymphonyChecksIt() throws {
        var form = try fileStorageForm()
        let fileStorage = try XCTUnwrap(form.services.last)
        XCTAssertTrue(form.isOn(fileStorage), "as it was saved")
        var answer = try check("file-storage")
        form.answered(answer, about: try XCTUnwrap(form.draft))
        XCTAssertTrue(form.isOn(fileStorage))
        answer.running?.remove("file-storage")
        form.answered(answer, about: try XCTUnwrap(form.draft))
        XCTAssertFalse(form.isOn(fileStorage))
    }

    func testDataThatRunsThoughNoWebAppNeedsItIsAlwaysDeployed() throws {
        var form = try form("data-of-one-web-app")
        form.toggle(webApp: "admin")
        var answer = try check("data-of-one-web-app")
        answer.running?.insert("redis")
        form.answered(answer, about: try XCTUnwrap(form.draft))
        XCTAssertEqual(form.switchReason("redis"), "Always deployed")
    }

    func testAServicesKinAreWhatItNeedsAndWhatNeedsIt() throws {
        let form = try form("new")
        XCTAssertEqual(form.kin(of: "api"), ["site", "postgres"])
        XCTAssertEqual(form.kin(of: "redis"), ["worker"])
    }

    func testTheButtonIsOnOnlyForAnAnswerAboutTheDraftShown() throws {
        var form = try form("new")
        XCTAssertFalse(form.canSave, "nothing is answered yet")
        form.answered(try check("new"), about: try XCTUnwrap(form.draft))
        XCTAssertTrue(form.canSave)
        XCTAssertEqual(form.verdicts.map(\.sentence), ["Name is free", "Address is free", "Fits on sites"])
        form.choose(memoryMB: 1024, of: "api")
        XCTAssertFalse(form.canSave, "the answer is of the draft before")
        form.choose(memoryMB: 512, of: "api")
        XCTAssertTrue(form.canSave)
        form.saving = true
        XCTAssertFalse(form.canSave)
    }

    func testARefusedAnswerIsSaidBesideItsFieldAndInTheSummary() throws {
        var form = try form("new")
        form.answered(try check("name-taken"), about: try XCTUnwrap(form.draft))
        XCTAssertEqual(form.nameProblem, "Already used")
        XCTAssertEqual(form.verdicts.map(\.settled), [false, true, true])
        XCTAssertEqual(form.verdicts[0].sentence, "Name: already used")
        XCTAssertFalse(form.canSave)
        form.answered(try check("address-taken"), about: try XCTUnwrap(form.draft))
        XCTAssertEqual(form.addressProblem("site"), "Used by production")
        XCTAssertEqual(form.verdicts[1].sentence, "Address: used by production")
        form.answered(try check("not-enough-room"), about: try XCTUnwrap(form.draft))
        XCTAssertEqual(form.verdicts[2].sentence, "sites is 0.4 GB short")
        XCTAssertFalse(form.canSave)
    }

    func testAHostsCardSaysWhoseItsMemoryIs() throws {
        let hosts = try check("new").hosts
        XCTAssertEqual(hosts.map(\.name), ["sites", "apps"])
        XCTAssertEqual(hosts[0].parts.map(\.label), ["This environment", "Left to spare"], "no ticket runs there")
        XCTAssertEqual(hosts[1].parts.map(\.label), ["shop, production", "This environment", "Tickets, 3 at once instead of 4", "Left to spare"])
        XCTAssertEqual(hosts[1].parts.map(\.amount), ["3.4 GB", "2.9 GB", "12.0 GB", "1.2 GB of 19.5 GB"])
        XCTAssertTrue(hosts[1].parts[2].fewerTickets)
        XCTAssertEqual(hosts[0].share(hosts[0].parts[0]), 2944.0 / 4096, accuracy: 0.001)
        let short = try check("not-enough-room").hosts[0]
        XCTAssertFalse(short.fits)
        XCTAssertEqual(short.parts.map(\.label), ["This environment", "Missing"])
        XCTAssertEqual(short.parts.last?.amount, "0.4 GB")
    }

    func testTheChosenHostSaysItsMachineOnlyWhileAnotherHasItsName() throws {
        var form = try form("new")
        XCTAssertNil(form.hostLabel, "no answer yet")
        var check = try check("new")
        form.answered(check, about: try XCTUnwrap(form.draft))
        let host = try XCTUnwrap(form.host)
        XCTAssertEqual(form.hostLabel, HostLabel("sites", system: .linux))
        for index in check.hosts.indices { check.hosts[index].name = "symphony-host" }
        form.answered(check, about: try XCTUnwrap(form.draft))
        XCTAssertEqual(form.hostLabel, HostLabel("symphony-host", system: .linux, machine: host.machine))
        XCTAssertNotNil(host.machine)
    }

    func testEditKeepsTheNameTheHostAndALimitThatCannotChange() throws {
        var form = try form("edit", edits: true)
        XCTAssertEqual(form.title, "Edit production")
        XCTAssertEqual(form.saveTitle, "Save")
        form.write(name: "other")
        form.choose(host: "hst_other")
        XCTAssertEqual(form.name, "production")
        XCTAssertEqual(form.hostID, "hst_01M8X6M")
        XCTAssertNotNil(form.services.first { $0.name == "postgres" }?.memoryFixedReason)
        XCTAssertEqual(form.draft?.body["environment_id"] as? String, "env_01M8X6R")
    }

    func testMemoryReadsInTheUnitItIsWrittenIn() {
        XCTAssertEqual([128, 512, 1024, 1536, 4096].map(MemoryText.limit), ["128 MB", "512 MB", "1 GB", "1.5 GB", "4 GB"])
        XCTAssertEqual([2944, 19968].map(MemoryText.gigabytes), ["2.9 GB", "19.5 GB"])
        XCTAssertEqual(MemoryText.used(1229, of: 2048), "1.2 GB of 2 GB")
    }
}
