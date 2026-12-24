import XCTest
@testable import SymphonyBarCore

/// Infrastructure › Runs (R8), from the `infrastructure-vms` fixture: three of Symphony's runs and three GitHub jobs running on
/// tony-pc's VMs and on studio-mac, a ticket and a GitHub job waiting.
@MainActor
final class InfrastructureRunsTests: XCTestCase {
    private static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/director-app", isDirectory: true)

    private static func data(_ fixture: String, _ name: String) throws -> Data {
        try Data(contentsOf: fixtures.appendingPathComponent("\(fixture)/api/v1/infrastructure/\(name).json"))
    }

    private func page(runs: InfrastructureRuns?) throws -> InfrastructurePage {
        InfrastructurePage(
            providers: try XCTUnwrap(InfrastructureProviders.decode(Self.data("infrastructure-vms", "providers"))),
            hosts: try XCTUnwrap(InfrastructureHosts.decode(Self.data("infrastructure-vms", "hosts"))), now: Date(), runs: runs
        )
    }

    private func runs() throws -> InfrastructureRuns {
        try XCTUnwrap(InfrastructureRuns.decode(Self.data("infrastructure-vms", "runs")))
    }

    func testTheReadGivesEachRunItsStepBesideItsUsualTimeAndEachWaitWhyAndBehindWhom() throws {
        let runs = try runs()
        XCTAssertEqual(runs.running.map(\.id), ["SY-61-qa-1", "SY-58-coding-2", "job-9001", "job-9003", "job-9004", "SY-64-coding-1"])
        let qa = runs.running[0]
        XCTAssertEqual(InfrastructureRuns.heading(qa), "SY-61 QA")
        XCTAssertEqual(qa.step, "Walk the story")
        XCTAssertEqual(qa.stepSeconds, 252)
        XCTAssertEqual(qa.usualSeconds, 160)
        XCTAssertTrue(qa.slow)
        XCTAssertFalse(qa.isGitHub)
        XCTAssertEqual(qa.steps.map(\.state), [.done, .done, .now, .next])
        XCTAssertNil(qa.steps[3].seconds)
        XCTAssertTrue(runs.running[2].isGitHub)
        XCTAssertEqual(runs.running[2].url, "https://github.com/example/symphony/actions/runs/1/job/9001")

        XCTAssertEqual(runs.waiting.map(\.name), ["SY-62", "macos checks (app)"])
        XCTAssertEqual(runs.waiting[0].behind, "SY-61")
        XCTAssertEqual(runs.waiting[0].why, "Every place on the Linux VMs is in use")
        XCTAssertNil(runs.waiting[1].behind)

        XCTAssertNil(InfrastructureRuns.decode(Data("{}".utf8)), "an answer without the two lists is no read")
    }

    func testTheFilterKeepsSymphonysOrGitHubsRunsAndWaits() throws {
        let runs = try runs()
        XCTAssertEqual(runs.filtered(.all), runs)
        XCTAssertEqual(runs.filtered(.symphony).running.map(\.name), ["SY-61", "SY-58", "SY-64"])
        XCTAssertEqual(runs.filtered(.symphony).waiting.map(\.name), ["SY-62"])
        XCTAssertEqual(runs.filtered(.github).running.map(\.name), ["elixir checks", "macos checks (app)", "macos checks (package)"])
        XCTAssertEqual(runs.filtered(.github).waiting.map(\.name), ["macos checks (app)"])
        XCTAssertEqual(InfrastructureRuns.Filter.allCases.map(\.title), ["All", "Symphony", "GitHub"])
    }

    func testTimesReadAsMinutesAndSecondsAndHoursPastAnHour() {
        XCTAssertEqual(InfrastructureRuns.clock(0), "0:00")
        XCTAssertEqual(InfrastructureRuns.clock(252), "4:12")
        XCTAssertEqual(InfrastructureRuns.clock(3725), "1:02:05")
        XCTAssertEqual(InfrastructureRuns.clock(-5), "0:00")
        XCTAssertEqual(InfrastructureRuns.usually(160), "usually 2:40")
        XCTAssertEqual(InfrastructureRuns.usually(nil), "")
    }

    func testEachVMSaysWhatRunsOnItOfWhatItTakesAndItsState() throws {
        let page = try page(runs: try runs())
        let vms = page.runsVMs
        XCTAssertEqual(vms.map(\.label), [
            HostLabel("symphony-host", system: .linux, machine: "tony-pc"), HostLabel("android", system: .linux), HostLabel("web", system: .linux),
            HostLabel("studio-mac", system: .macos), HostLabel("symphony-host", system: .macos, machine: "studio-mac"),
        ], "the VMs and the Mac that takes runs itself, never a machine that takes none or a provider's host")
        XCTAssertEqual(vms.map(\.symphonyRuns), ["2 of 4", "0 of 4", "0 of 0", "1 of 2", "0 of 0"])
        XCTAssertEqual(vms.map(\.githubJobs), ["0 of 2", "1 of 2", "Off", "2", "Off"])
        XCTAssertEqual(vms.map(\.state), ["Ready", "Ready", "Stopped by tonypine", "Ready", "Stopped by tonypine"])
        XCTAssertEqual(vms.map(\.dot), [.done, .done, .idle, .done, .idle])
        XCTAssertEqual(InfrastructurePage.Tab.allCases.map(\.title), ["Runs", "Machines"])
        XCTAssertEqual(HostSystem.allCases.map(\.word), ["macOS", "Windows", "Linux"])
    }

    /// Every run says the system of the VM it is in: a VM on a machine, a job VM, and a Mac's VM of one ticket. Only a VM
    /// whose name another host has says its machine.
    func testEachRunNamesItsVMWithItsSystem() throws {
        let page = try page(runs: try runs())
        XCTAssertEqual(try runs().running.map(page.hosts.label), [
            HostLabel("symphony-host", system: .linux, machine: "tony-pc"), HostLabel("symphony-host", system: .linux, machine: "tony-pc"),
            HostLabel("android", system: .linux), HostLabel("symphony-job-symphony", system: .macos),
            HostLabel("symphony-job-symphony", system: .macos), HostLabel("studio-mac", system: .macos),
        ])
        // A system this app does not know, or one not known yet, has no icon.
        let run = InfrastructureRuns.Run(
            id: "r", by: "symphony", name: "SY-1", what: "Coding", title: nil, repository: nil, hostId: "gone", vm: "old-vm", step: "", stepSeconds: 0,
            usualSeconds: nil, slow: false, totalSeconds: 0, steps: [], system: "haiku"
        )
        XCTAssertEqual(page.hosts.label(of: run), HostLabel("old-vm"))
    }

    func testAHostSaysItsMachineOnlyWhileAnotherHasItsName() {
        var hosts = InfrastructureHosts(hosts: [
            InfrastructureHost(id: "pc", name: "tony-pc", accountID: "a", kind: "machine", system: .windows),
            InfrastructureHost(id: "vm", name: "symphony-host", accountID: "a", machineID: "pc", system: .linux),
            InfrastructureHost(id: "other", name: "Symphony-Host", accountID: "a"),
        ])
        XCTAssertEqual(hosts.hosts.map(hosts.label).map(\.phrase), ["tony-pc", "symphony-host on tony-pc", "Symphony-Host"])
        XCTAssertEqual(hosts.label(of: hosts.hosts[1]).text, "symphony-host tony-pc")
        hosts.hosts[2].name = "sites"
        XCTAssertEqual(hosts.label(of: hosts.hosts[1]), HostLabel("symphony-host", system: .linux))
    }

    func testAVMWithoutLimitsCountsItsRunsAloneAndAProblemOrAStepShowsItsDot() throws {
        var hosts = try XCTUnwrap(InfrastructureHosts.decode(Self.data("infrastructure-vms", "hosts")))
        let vm = try XCTUnwrap(hosts.hosts.firstIndex { $0.name == "symphony-host" })
        hosts.hosts[vm].workLimits = nil
        hosts.hosts[vm].status = InfrastructurePage.recreateFailed
        let android = try XCTUnwrap(hosts.hosts.firstIndex { $0.name == "android" })
        hosts.hosts[android].status = "Restarting host"
        hosts.hosts[android].lastReportedAt = nil
        let page = InfrastructurePage(providers: try page(runs: nil).providers, hosts: hosts, now: Date(), runs: try runs())
        let row = try XCTUnwrap(page.runsVMs.first { $0.label.name == "symphony-host" })
        XCTAssertEqual(row.symphonyRuns, "2")
        XCTAssertEqual(row.githubJobs, "0")
        XCTAssertEqual(row.dot, .problem)
        XCTAssertEqual(page.runsVMs.first { $0.label.name == "android" }?.dot, .working)

        hosts.hosts[android].status = nil
        let silent = InfrastructurePage(providers: page.providers, hosts: hosts, now: Date(), runs: nil)
        let quiet = try XCTUnwrap(silent.runsVMs.first { $0.label.name == "android" })
        XCTAssertEqual(quiet.state, InfrastructurePage.noHeartbeat)
        XCTAssertEqual(quiet.dot, .idle)
        XCTAssertEqual(quiet.githubJobs, "0 of 2", "without a read of runs, nothing runs")
    }

    func testThePageReadsItsRunsAndAnOlderSymphonyGivesNoRunsTab() async throws {
        for older in [false, true] {
            let log = FileManager.default.temporaryDirectory.appendingPathComponent("runs-\(UUID().uuidString).jsonl")
            let fixtures = APIFixtures(directory: Self.fixtures.appendingPathComponent("infrastructure-vms"), requestLog: log, bundledBase: nil)
            let settings = InfrastructureSettings(
                api: InfrastructureAPI(
                    endpoint: { InfrastructureEndpoint(base: APIFixtures.baseURL, token: APIFixtures.token) },
                    transport: { request in
                        guard older, request.url?.path.hasSuffix(InfrastructureRuns.path) == true else { return try await fixtures.transport(request) }
                        return (Data(), HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!)
                    }
                ),
                now: { APIFixtures.clockStart }, copy: { _ in }
            )
            await settings.read()
            let page = try XCTUnwrap(settings.page)
            XCTAssertEqual(page.runs == nil, older, "a Symphony older than run records has no Runs tab")
        }
    }

    func testPickingATabOpensTheRunsListAndATicketsNoticeReadsOnlyWhileTheRunsTabShows() async throws {
        var reads = 0
        let fixtures = APIFixtures(
            directory: Self.fixtures.appendingPathComponent("infrastructure-vms"),
            requestLog: FileManager.default.temporaryDirectory.appendingPathComponent("runs-\(UUID().uuidString).jsonl"), bundledBase: nil
        )
        let settings = InfrastructureSettings(
            api: InfrastructureAPI(
                endpoint: { InfrastructureEndpoint(base: APIFixtures.baseURL, token: APIFixtures.token) },
                transport: { request in
                    await MainActor.run { reads += 1 }
                    return try await fixtures.transport(request)
                }
            ),
            now: { APIFixtures.clockStart }, copy: { _ in }
        )
        await settings.appeared()
        XCTAssertEqual(reads, 4)
        let notice = EventStreamNotice(repoKey: nil, issueId: "issue-61", issueIdentifier: "SY-61", eventId: "ev-1", type: "step.started", at: nil)
        settings.noticed(notice)
        XCTAssertEqual(reads, 4, "on the Machines tab a ticket's notice is not the page's")

        settings.openRun = "SY-61-qa-1"
        settings.showTab(.runs)
        XCTAssertNil(settings.openRun, "a tab opens on every run")
        XCTAssertEqual(settings.tab, .runs)
        settings.noticed(notice)
        for _ in 0..<200 where reads < 8 { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(reads, 8, "on the Runs tab a step of any run reads it again")
    }
}
