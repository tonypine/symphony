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
        XCTAssertEqual(page.hostCards.map(\.title), ["Magalu · main", "Locaweb · acme", "Owned"])
        XCTAssertEqual(page.hostCards.map(\.fact), ["2 hosts", nil, "2 machines"])
        XCTAssertEqual(page.hostCards.map(\.statusLine), ["Checked 4 min ago", "Refused · 3 min ago", "Enrolled"])
        XCTAssertEqual(page.hostCards.map(\.status), [.done, .problem, .done])
        XCTAssertEqual(page.hostCards.map(\.kind), [.host, .host, .host])

        XCTAssertEqual(page.domainCards.map(\.title), ["Cloudflare · acme"])
        XCTAssertEqual(page.domainCards.map(\.fact), ["2 zones"])
        XCTAssertEqual(page.domainCards.map(\.statusLine), ["Checked 5 min ago"])
        XCTAssertEqual(page.domainCards.map(\.kind), [.domain])

        // A tailnet is a network, not a host: it has its own list, with its check and no fact.
        XCTAssertEqual(page.networkCards.map(\.title), ["Tailnet · acme"])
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
        XCTAssertEqual(magalu.hosts.map(\.repositories), ["shop", nil])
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
        XCTAssertEqual(owned.hosts.map(\.spec), ["4 vCPU · 8 GB · 80 GB", "12 vCPU · 32 GB · 931 GB", "8 cores · 16 GB · 100 GB"])
        XCTAssertEqual(owned.hosts.first?.trail, "enrolled 4 h 34 min ago · 48 s ago")
        XCTAssertEqual(try page().ownedAccountID, "pac_owned")
    }

    func testAMachineShowsItsHostVMUnderItWithTheEnginesStatus() throws {
        let owned = try XCTUnwrap(page().detail("pac_owned"))
        let machine = try XCTUnwrap(owned.hosts.first { $0.name == "tony-pc" })
        let vm = try XCTUnwrap(owned.hosts.first { $0.name == "symphony-host" })
        XCTAssertFalse(machine.hostVM)
        XCTAssertEqual(machine.trail, "enrolled 12 h 13 min ago · 10 s ago")
        XCTAssertEqual(machine.dot, .done)
        XCTAssertTrue(vm.hostVM)
        XCTAssertEqual(vm.status, "Restarting host")
        XCTAssertEqual(vm.dot, .working)
        XCTAssertEqual(vm.trail, "Restarting host · 5 min ago")
        XCTAssertEqual(machine.vmSettings, "VM 16 of 28 GB")
        XCTAssertFalse(machine.vmSettingsEditable)
        XCTAssertTrue(vm.vmSettingsEditable)
        XCTAssertNil(vm.vmSettings)

        let offline = InfrastructurePage.HostRow(
            id: "h", label: HostLabel("symphony-host"), spec: nil, repositories: nil, trail: "", reporting: true, status: "Machine offline", isSilent: true
        )
        XCTAssertEqual(offline.dot, .problem)
        // A step that failed will not proceed: a problem, never a step under way.
        for failed in [InfrastructurePage.restartFailed, InfrastructurePage.recreateFailed, InfrastructurePage.settingsFailed, InfrastructurePage.silentAfterRestart, InfrastructurePage.stopFailed, InfrastructurePage.startFailed] {
            let row = InfrastructurePage.HostRow(id: "h", label: HostLabel("symphony-host"), spec: nil, repositories: nil, trail: "", reporting: true, status: failed)
            XCTAssertEqual(row.dot, .problem, failed)
        }
        XCTAssertEqual(["Restart failed", "Recreate failed", "Settings failed"], [
            InfrastructurePage.restartFailed, InfrastructurePage.recreateFailed, InfrastructurePage.settingsFailed,
        ])
        for working in ["Restarting host", "Stopping host", "Starting host", "Recreating host", "Applying settings", "Applying settings · waiting for 1 run"] {
            let row = InfrastructurePage.HostRow(id: "h", label: HostLabel("symphony-host"), spec: nil, repositories: nil, trail: "", reporting: true, status: working)
            XCTAssertEqual(row.dot, .working, working)
        }
        XCTAssertEqual(InfrastructurePage.HostRow(id: "h", label: HostLabel("n"), spec: nil, repositories: nil, trail: "", reporting: false).dot, .idle)
        // Recreate… asks in the engine's words, and its button says Erase unless the VM is known to hold nothing.
        XCTAssertEqual(vm.recreate?.title, "Erase symphony-host on tony-pc?")
        XCTAssertEqual(
            vm.recreate?.message,
            "Everything on this VM is deleted, data included:\ncycle-dev: 2 containers, 1 volume\n\nSandboxes of tickets are deleted too."
        )
        let actions = ["something", "unknown", "nothing"].map { InfrastructureErasure(holds: $0, title: "", message: "", digest: "").action }
        XCTAssertEqual(actions, ["Erase and Recreate", "Erase and Recreate", "Recreate"])

        // A host VM whose machine isn't in the read stays in its place.
        let orphan = InfrastructureHost(id: "v", name: "vm", accountID: "a", machineID: "gone")
        let host = InfrastructureHost(id: "h", name: "h", accountID: "a")
        XCTAssertEqual(InfrastructurePage.machinesFirst([orphan, host]).map(\.id), ["v", "h"])
    }

    /// A machine with three host VMs: its line says what memory each has of what they may have together, and each VM is a row
    /// of its own, with its own size and its own moves.
    func testASilentMachineIsAProblemByItsStateAndNamesItsVMsThatStillReport() throws {
        func machineRow(_ silence: String, status: String) throws -> InfrastructurePage.HostRow {
            let json = """
                {"hosts":[{"id":"hst_1","name":"tony-pc","kind":"machine","provider_account_id":"pac_owned","last_reported_at":"2026-12-03T04:14:30Z",
                "status":"\(status)","silence":\(silence)}]}
                """
            let hosts = try XCTUnwrap(InfrastructureHosts.decode(Data(json.utf8)))
            let page = InfrastructurePage(providers: try page().providers, hosts: hosts, now: now)
            let owned = try XCTUnwrap(page.detail("pac_owned"))
            XCTAssertEqual(owned.state.cause, silence == "null" ? "every one with a heartbeat" : "")
            return try XCTUnwrap(owned.hosts.first)
        }
        let agent = try machineRow(#"{"state":"agent_not_reporting","reporting_vms":["android","web"]}"#, status: "Agent not reporting")
        XCTAssertEqual(agent.status, "Agent not reporting")
        XCTAssertEqual(agent.failure, "Its VMs still report: android, web")
        XCTAssertEqual(agent.dot, .problem)

        let offline = try machineRow(#"{"state":"machine_offline","reporting_vms":[]}"#, status: "Machine offline")
        XCTAssertNil(offline.failure)
        XCTAssertEqual(offline.dot, .problem)
        // The words do not decide it, whatever the engine comes to call it; one that is heard is no problem by them.
        XCTAssertEqual(try machineRow(#"{"state":"machine_offline","reporting_vms":[]}"#, status: "Not heard").dot, .problem)
        XCTAssertEqual(try machineRow("null", status: "Restarting host").dot, .working)
    }

    func testAMachineShowsEachOfItsVMs() throws {
        let page = try page("infrastructure-vms")
        let rows = try XCTUnwrap(page.detail("pac_owned")).hosts
        XCTAssertEqual(rows.map(\.name), ["windows-vm", "tony-pc", "symphony-host", "android", "web", "studio-mac", "symphony-host"])
        XCTAssertEqual(rows.map(\.hostVM), [false, false, true, true, true, false, true])
        XCTAssertEqual(rows.map(\.label.system), [.linux, .windows, .linux, .linux, .linux, .macos, .macos])
        XCTAssertEqual(rows[1].vmSettings, "VMs 11 + 11 + 4 of 27 GB")
        XCTAssertNil(rows[5].vmSettings, "a Mac's host VMs are only a part of the VMs on it")
        XCTAssertEqual(rows[2...4].map(\.spec), [
            "6 cores · 11 GB · 100 GB · 5 at once", "6 cores · 11 GB · 100 GB · 5 at once", "4 cores · 4 GB · 100 GB",
        ])
        // Stop asks where something more than sandboxes goes offline.
        XCTAssertEqual(rows[2...4].map(\.stopAsks), [true, false, false])
        XCTAssertEqual(rows[2].stop?.message, "These go offline until it starts again:\ncycle-dev: 2 containers, 1 volume")
        // A stopped VM is started, and nothing else is done to it.
        let stopped = rows[4]
        XCTAssertTrue(stopped.isStopped)
        XCTAssertEqual(stopped.trail, "Stopped by tonypine")
        XCTAssertEqual(stopped.dot, .idle)
        XCTAssertFalse(stopped.reporting)
        XCTAssertFalse(stopped.vmSettingsEditable)
        XCTAssertNil(stopped.recreate)
        XCTAssertNil(stopped.stop)
        XCTAssertEqual(page.hostCards.first { $0.id == "pac_owned" }?.fact, "3 machines")
        // The size of each alone, when the machine did not say what it has.
        let unlimited = page.hosts.hosts.filter { $0.machineID == "hst_01M8X7A" }.map { vm in
            var vm = vm
            vm.vmSettingsLimits = nil
            return vm
        }
        XCTAssertEqual(InfrastructurePage.memoryLine(unlimited), "VMs 11 + 11 + 4 GB")
        XCTAssertNil(InfrastructurePage.memoryLine([]))
        // A Mac whose agent does not say its tickets' and jobs' VMs keeps the line.
        var hosts = page.hosts
        hosts.hosts[try XCTUnwrap(hosts.hosts.firstIndex { $0.id == "hst_01M8X8A" })].macosVMs = nil
        let older = InfrastructurePage(providers: page.providers, hosts: hosts, now: page.now)
        XCTAssertEqual(older.detail("pac_owned")?.hosts.first { $0.id == "hst_01M8X8A" }?.vmSettings, "VM 4 of 28 GB")
    }

    /// What a host and each VM its Mac made used over the last day is on a line under it, as high as what it has, with the
    /// warnings that stand; one nothing was read of has neither.
    func testAHostAndAMacsVMsShowTheirDayAndTheirWarnings() throws {
        let page = try page("infrastructure-vms")
        let rows = try XCTUnwrap(page.detail("pac_owned")).hosts
        let mac = try XCTUnwrap(rows.first { $0.name == "studio-mac" })
        let cpu = try XCTUnwrap(mac.usage?.cpu)
        XCTAssertEqual(cpu.nowText, "3.1 of 12 cores")
        XCTAssertEqual(cpu.peakHelp, "Highest 9.6 cores, 14 h 15 min ago")
        XCTAssertEqual(try XCTUnwrap(cpu.line.map(\.y).max()), 0.8, accuracy: 0.001)
        XCTAssertEqual(mac.usage?.memory?.nowText, "21 GB of 32 GB")
        XCTAssertEqual(mac.usageWarnings, [], "its job VM's warning is the VM's")

        let job = try XCTUnwrap(mac.macVMs?.ciJobsVM?.vms.first)
        XCTAssertEqual(job.usage?.cpu?.nowText, "6.9 of 8 cores")
        XCTAssertEqual(job.usageWarnings, [InfrastructurePage.UsageWarningRow(sentence: "1.4 cores used beside the work, most by mds_stores", since: "6 min ago")])
        XCTAssertEqual(mac.macVMs?.ticketVMs.vms.first?.usageWarnings, [])

        let unread = try XCTUnwrap(rows.first { $0.name == "android" })
        XCTAssertNil(unread.usage)
        XCTAssertEqual(unread.usageWarnings, [])

        // A silent host's day stays, with nothing for now; a VM of which only the memory was read has that alone.
        var hosts = page.hosts
        let index = try XCTUnwrap(hosts.hosts.firstIndex { $0.name == "android" })
        hosts.hosts[index].usage = [InfrastructureUsage(cores: 1, memoryMB: 512, cpu: nil, memory: ServiceUsage(now: nil, highest: 300))]
        let read = try XCTUnwrap(InfrastructurePage(providers: page.providers, hosts: hosts, now: page.now).detail("pac_owned")?.hosts.first { $0.name == "android" })
        XCTAssertNil(read.usage?.cpu)
        XCTAssertNil(read.usage?.memory?.nowText)
        XCTAssertEqual(read.usage?.memory?.peakHelp, "Highest 300 MB")
        hosts.hosts[index].usage = [InfrastructureUsage(cores: 1, memoryMB: 512, cpu: nil, memory: nil)]
        XCTAssertNil(InfrastructurePage(providers: page.providers, hosts: hosts, now: page.now).detail("pac_owned")?.hosts.first { $0.name == "android" }?.usage)
    }

    /// Watch and Shell open their windows on the run's VM by its name, a Mac's watched live.
    func testWatchAndShellOpenTheirWindowsOnTheRunsVM() async throws {
        let settings = settings("infrastructure-vms")
        var watched: [(String, HostLabel, String?)] = []
        var shells: [String] = []
        settings.openWatchWindow = { watched.append(($0, $1, $2?.id)) }
        settings.openShellWindow = { shells.append("\($0) \($1.text) \($2.id)") }
        let run = try XCTUnwrap(InfrastructureRuns.decode(Data(contentsOf: Self.fixtures.appendingPathComponent("infrastructure-vms/api/v1/infrastructure/runs.json")))).running[0]
        settings.watch(run)
        settings.shell(run)
        XCTAssertTrue(watched.isEmpty && shells.isEmpty, "nothing opens before the page is read")

        await settings.read()
        settings.watch(run)
        settings.shell(run)
        settings.shell(Self.run(on: "hst_none"))
        let vm = try XCTUnwrap(settings.page?.runsVMs.first { $0.id == run.hostId })
        XCTAssertEqual(watched.map(\.0), [run.hostId])
        XCTAssertEqual(watched.map(\.1), [vm.label])
        XCTAssertEqual(vm.label, HostLabel("symphony-host", system: .linux, machine: "tony-pc"))
        XCTAssertEqual(watched.map(\.2), [run.id])
        XCTAssertEqual(shells, ["\(run.hostId) symphony-host tony-pc \(run.id)"])
    }

    private static func run(on hostID: String) -> InfrastructureRuns.Run {
        InfrastructureRuns.Run(
            id: "run-1", by: "symphony", name: "WEB-7", what: "QA", title: nil, repository: nil, hostId: hostID, vm: nil, step: "QA", stepSeconds: 1,
            usualSeconds: nil, slow: false, totalSeconds: 1, steps: []
        )
    }

    /// A Mac that gives each ticket a VM of its own takes work itself: it is listed with the VMs, and the windows name the
    /// ticket. One whose agent reports it takes no runs is a machine alone.
    func testAMacThatGivesEachTicketAVMIsWatchedByTheTicketsName() async throws {
        func machine(_ id: String, _ report: String) -> String {
            #"{"id":"\#(id)","name":"\#(id)","provider_account_id":"pac_owned","kind":"machine","last_reported_at":"2026-12-03T06:14:00Z","last_report":\#(report)}"#
        }
        let json = "{\"hosts\":[" + machine("tony-mac", #"{"capacity":{"host_kind":"macos"}}"#) + "," + machine("tony-pc", "{}") + "]}"
        let hosts = try XCTUnwrap(InfrastructureHosts.decode(Data(json.utf8)))
        let runs = InfrastructureRuns(running: [Self.run(on: "tony-mac")], waiting: [])
        let page = InfrastructurePage(providers: try self.page("infrastructure").providers, hosts: hosts, now: Date(), runs: runs)
        XCTAssertEqual(page.runsVMs.map(\.id), ["tony-mac"])
        XCTAssertEqual(page.runsVMs.map(\.label), [HostLabel("tony-mac", system: .macos)], "a Symphony older than `system` says it in the capacity")
        XCTAssertEqual(page.runsVMs.map(\.symphonyRuns), ["1"])
        XCTAssertEqual(InfrastructureSettings.vmLabel(of: Self.run(on: "tony-mac"), on: hosts.hosts[0], among: hosts), HostLabel("WEB-7 on tony-mac", system: .macos))
    }

    /// Stop and Start of a VM go to that VM, with who asked, and VM settings… sends its id.
    func testStopStartAndVMSettingsNameTheVM() async throws {
        let settings = settings("infrastructure-vms")
        await settings.read()
        await settings.stopHost("hst_01M8X7C", confirmed: "2b7d")
        await settings.startHost("hst_01M8X7G")
        XCTAssertEqual(
            requests.filter { $0.hasPrefix("POST") },
            ["POST /api/v1/control/infrastructure/hosts/hst_01M8X7C/stop", "POST /api/v1/control/infrastructure/hosts/hst_01M8X7G/start"]
        )
        let stop = InfrastructureControl.stopHost(hostID: "h", by: "pat", confirmed: "2b7d")
        XCTAssertEqual(stop.body as? [String: String], ["by": "pat", "confirmed": "2b7d"])
        XCTAssertEqual(InfrastructureControl.stopHost(hostID: "h", by: "pat", confirmed: nil).body as? [String: String], ["by": "pat"])
        XCTAssertEqual(stop.failurePrefix, "Couldn't stop the host")
        let start = InfrastructureControl.startHost(hostID: "h", by: "pat")
        XCTAssertEqual(start.body as? [String: String], ["by": "pat"])
        XCTAssertEqual(start.failurePrefix, "Couldn't start the host")

        settings.openVMSettings("hst_01M8X7E")
        guard case let .vmSettings(draft)? = settings.sheet else { return XCTFail("no sheet") }
        XCTAssertEqual(draft.title, "android · tony-pc")
        XCTAssertEqual(draft.limits.memoryGB, 4...12)
        settings.editVMSettings { $0.chosen.memoryGB = 12 }
        await settings.submitVMSettings()
        XCTAssertEqual(requests.last { $0.hasPrefix("PUT") }, "PUT /api/v1/control/infrastructure/hosts/hst_01M8X7E/vm_settings")
    }

    /// The Mac Symphony runs on is a machine Symphony enrolled itself, with a host VM in tart: it reads as a Windows
    /// PC's does, the same row, its VM under it, the same settings.
    func testTheMacSymphonyRunsOnIsAMachineLikeAWindowsPC() throws {
        let providers = try XCTUnwrap(InfrastructureProviders.decode(Self.data("infrastructure-empty", "providers")))
        let hosts = #"{"hosts":[{"id":"m","name":"tony-mac","provider_account_id":"pac_owned","kind":"machine","created_by":"symphony","#
            + #""enrolled_at":"2026-12-03T06:00:00Z","last_reported_at":"2026-12-03T06:14:50Z","#
            + #""last_report":{"vcpu":12,"ram_gb":36,"host_vm":{"state":"Running","guest_reachable":true,"address":"192.168.64.7"}},"#
            + #""vm_settings":{"cpu_cores":4,"memory_gb":8,"disk_gb":120},"#
            + #""vm_settings_limits":{"cpu_cores":{"min":1,"max":10},"memory_gb":{"min":4,"max":32},"disk_gb":{"min":120,"max":400}}},"#
            + #"{"id":"v","name":"symphony-host","provider_account_id":"pac_owned","kind":"host","machine_id":"m","created_by":"symphony","#
            + #""enrolled_at":"2026-12-03T06:05:00Z","last_reported_at":"2026-12-03T06:14:00Z","last_report":{"vcpu":4,"ram_gb":8},"#
            + #""vm_size":{"cpu_cores":4,"memory_gb":8,"disk_gb":120},"#
            + #""vm_settings_limits":{"cpu_cores":{"min":1,"max":10},"memory_gb":{"min":4,"max":32},"disk_gb":{"min":120,"max":400}}}]}"#
        let page = InfrastructurePage(providers: providers, hosts: try XCTUnwrap(InfrastructureHosts.decode(Data(hosts.utf8))), now: now)
        let owned = try XCTUnwrap(page.detail("pac_owned"))

        XCTAssertEqual(owned.hosts.map(\.name), ["tony-mac", "symphony-host"])
        let machine = owned.hosts[0]
        XCTAssertFalse(machine.hostVM)
        XCTAssertEqual(machine.trail, "enrolled 15 min ago · 10 s ago")
        XCTAssertEqual(machine.dot, .done)
        XCTAssertEqual(machine.vmSettings, "VM 8 of 32 GB")
        XCTAssertFalse(machine.vmSettingsEditable)
        // The disk control starts from the image's disk, the least Symphony allows: tart only grows one.
        let host = try XCTUnwrap(page.hosts.hosts.first { $0.id == "v" })
        XCTAssertEqual(host.vmSettingsLimits?.diskGB, 120...400)
        XCTAssertTrue(owned.hosts[1].hostVM)
        XCTAssertTrue(owned.hosts[1].vmSettingsEditable)

        // Before its VM is made, the machine's line says what it makes it with, and has its settings.
        let alone = InfrastructurePage(providers: providers, hosts: InfrastructureHosts(hosts: page.hosts.hosts.filter { $0.id == "m" }), now: now)
        let row = try XCTUnwrap(alone.detail("pac_owned")?.hosts.first)
        XCTAssertEqual(row.trail, "enrolled 15 min ago · VM running · 10 s ago")
        XCTAssertEqual(row.vmSettings, "VM 4 cores · 8 GB · 120 GB")
        XCTAssertTrue(row.vmSettingsEditable)
    }

    /// Delete… is on every host VM, off with why; one being deleted takes nothing else, and one whose deletion failed only
    /// another Delete….
    func testDeleteOnAHostVMIsConfirmedOrOffWithWhyAndLeavesNothingElseWhileItGoes() async throws {
        let page = try page("infrastructure-vms")
        let rows = try XCTUnwrap(page.detail("pac_owned")).hosts
        XCTAssertEqual(rows.map { $0.delete != nil || $0.deleteRefusal != nil }, rows.map(\.hostVM))
        XCTAssertEqual(rows.first { $0.name == "web" }?.delete?.title, "Delete web on tony-pc?")
        let busy = try XCTUnwrap(rows.first { $0.id == "hst_01M8X7C" })
        XCTAssertNil(busy.delete)
        XCTAssertEqual(busy.deleteRefusal, "symphony-host has 2 runs on it: delete it once they ended.")

        let rowSaying = { (status: String, why: String?) in
            var hosts = page.hosts.hosts
            let index = try XCTUnwrap(hosts.firstIndex { $0.name == "web" })
            (hosts[index].status, hosts[index].stepFailed) = (status, why)
            let changed = InfrastructurePage(providers: page.providers, hosts: InfrastructureHosts(hosts: hosts), now: page.now)
            return try XCTUnwrap(changed.detail("pac_owned")?.hosts.first { $0.name == "web" })
        }
        let deleting = try rowSaying("Deleting VM", nil)
        XCTAssertTrue(deleting.deleting)
        XCTAssertEqual(deleting.trail, "Deleting")
        XCTAssertEqual(deleting.dot, .working)
        XCTAssertNil(deleting.delete)
        XCTAssertFalse(deleting.renameable || deleting.vmSettingsEditable || deleting.workLimitsEditable || deleting.isStopped)
        let failed = try rowSaying("Delete failed", "Its disk is in use.")
        XCTAssertFalse(failed.deleting)
        XCTAssertEqual(failed.trail, "Delete failed")
        XCTAssertEqual(failed.failure, "Its disk is in use.")
        XCTAssertEqual(failed.dot, .problem)
        XCTAssertNotNil(failed.delete)
        XCTAssertFalse(failed.renameable || failed.vmSettingsEditable || failed.workLimitsEditable || failed.isStopped)
        XCTAssertTrue(failed.recreate == nil && failed.stop == nil && failed.replace == nil)

        let settings = settings("infrastructure-vms")
        await settings.read()
        await settings.deleteHost("hst_01M8X7G", confirmed: "4be1")
        XCTAssertEqual(requests.filter { $0.hasPrefix("DELETE") }, ["DELETE /api/v1/control/infrastructure/hosts/hst_01M8X7G"])
        let delete = InfrastructureControl.deleteHost(hostID: "h", by: "pat", confirmed: "4be1")
        XCTAssertEqual(delete.body as? [String: String], ["by": "pat", "confirmed": "4be1"])
        XCTAssertEqual(delete.failurePrefix, "Couldn't delete the VM")
    }

    /// A machine whose first VM was deleted has none, and none on its way: no settings of it, and no state.
    func testAMachineWhoseFirstVMWasDeletedSaysNothingOfOne() throws {
        let page = try page("infrastructure-vms")
        var machine = try XCTUnwrap(page.hosts.hosts.first { $0.id == "hst_01M8X7A" })
        let row = { (machine: InfrastructureHost) in
            try XCTUnwrap(InfrastructurePage(providers: page.providers, hosts: InfrastructureHosts(hosts: [machine]), now: page.now).detail("pac_owned")?.hosts.first)
        }
        XCTAssertTrue(try row(machine).trail.contains("VM running"))
        XCTAssertTrue(try row(machine).vmSettingsEditable)
        machine.firstVMDeleted = true
        XCTAssertFalse(try row(machine).trail.contains("VM"))
        XCTAssertNil(try row(machine).vmSettings)
        XCTAssertFalse(try row(machine).vmSettingsEditable)
        let read = try XCTUnwrap(InfrastructureHosts.decode(Data(
            #"{"hosts":[{"id":"m","name":"pc","provider_account_id":"pac_owned","kind":"machine","first_vm_deleted_at":"2026-12-03T06:00:00Z"}]}"#.utf8)))
        XCTAssertTrue(read.hosts[0].firstVMDeleted)
    }

    /// Replace… is offered as the engine says: open with what it does, off with why, and sent with who asked.
    func testReplaceOnAHostVMIsConfirmedOrOffWithWhyAndNamesTheVM() async throws {
        let rows = try XCTUnwrap(page("infrastructure-vms").detail("pac_owned")).hosts
        let vm = try XCTUnwrap(rows.first { $0.id == "hst_01M8X7C" })
        XCTAssertEqual(vm.replace?.title, "Replace symphony-host?")
        XCTAssertEqual(vm.replace?.digest, "7e2a")
        XCTAssertNil(vm.replaceRefusal)
        let android = try XCTUnwrap(rows.first { $0.id == "hst_01M8X7E" })
        XCTAssertNil(android.replace)
        XCTAssertEqual(android.replaceRefusal, "A site or its data is on it. Move it first.")
        XCTAssertNil(try XCTUnwrap(rows.first { $0.id == "hst_01M8X7G" }).replace)

        let settings = settings("infrastructure-vms")
        await settings.read()
        await settings.replaceHost("hst_01M8X7C", confirmed: "7e2a")
        XCTAssertEqual(requests.filter { $0.hasPrefix("POST") }, ["POST /api/v1/control/infrastructure/hosts/hst_01M8X7C/replace"])
        let replace = InfrastructureControl.replaceHost(hostID: "h", by: "pat", confirmed: "7e2a")
        XCTAssertEqual(replace.body as? [String: String], ["by": "pat", "confirmed": "7e2a"])
        XCTAssertEqual(replace.failurePrefix, "Couldn't replace the host")

        // A replace that stopped reads short on the row, its why as the failure.
        var stopped = InfrastructureHost(id: "h", name: "vm", accountID: "pac_owned", machineID: "m", status: "Replace stopped: A site is on it.")
        XCTAssertEqual(InfrastructurePage.shortStatus(stopped), "Replace stopped")
        XCTAssertEqual(InfrastructurePage.failure(of: stopped), "A site is on it.")
        XCTAssertTrue(InfrastructurePage.isProblem(stopped.status!))
        stopped.status = "Replacing: saving work"
        XCTAssertEqual(InfrastructurePage.shortStatus(stopped), "Replacing: saving work")

        // Its row offers no Restart, Stop or Recreate while it is replaced.
        let page = try page("infrastructure-vms")
        var hosts = page.hosts.hosts
        let index = try XCTUnwrap(hosts.firstIndex { $0.id == "hst_01M8X7C" })
        hosts[index].status = "Replacing: copying"
        let replacing = InfrastructurePage(providers: page.providers, hosts: InfrastructureHosts(hosts: hosts), now: page.now)
        let row = try XCTUnwrap(replacing.detail("pac_owned")?.hosts.first { $0.id == "hst_01M8X7C" })
        XCTAssertNil(row.recreate)
        XCTAssertNil(row.stop)
    }

    func testRestartAndRecreateOnAHostVMGoThroughTheControlRoutesAndReadAgain() async throws {
        var actingWhileSent: [String?] = []
        let settings = settings()
        await settings.read()
        let watch = settings.$actingHost.dropFirst().sink { actingWhileSent.append($0) }
        await settings.restartHost("hst_01M8X7C")
        // The row shows the working mark from the press until the read after it.
        XCTAssertEqual(actingWhileSent, ["hst_01M8X7C", nil])
        XCTAssertNil(settings.actingHost)
        watch.cancel()
        await settings.recreateHost("hst_01M8X7C", confirmed: "5c1f")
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
        XCTAssertEqual(InfrastructureControl.recreateHost(hostID: "h", confirmed: "5c1f").body["confirmed"] as? String, "5c1f")
        XCTAssertEqual(InfrastructureControl.recreateHost(hostID: "h", confirmed: "5c1f").failurePrefix, "Couldn't recreate the host")
        XCTAssertEqual(InfrastructureControl.restartHost(hostID: "h").failurePrefix, "Couldn't restart the host")
    }

    func testADomainAccountShowsItsFieldsItsCheckAndItsZones() throws {
        let cloudflare = try XCTUnwrap(page().detail("dpa_01M8X6E"))
        XCTAssertEqual(cloudflare.kind, .domain)
        XCTAssertEqual(cloudflare.provider, "Cloudflare")
        XCTAssertEqual(cloudflare.access.map(\.label), ["API token"])
        XCTAssertEqual(cloudflare.lastCheck, "Checked 5 min ago")
        XCTAssertEqual(cloudflare.zones, ["example.com", "cycle.app"])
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
        host.name = "Locaweb · acme"
        XCTAssertTrue(host.canSubmit)
        XCTAssertEqual(
            host.control,
            .addAccount(kind: .host, providerID: "prv_locaweb", name: "Locaweb · acme", region: "sao-paulo", credentials: ["api_key": "lw-key", "secret_key": "lw-secret"])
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
        XCTAssertNil(enrolment.pairingRefusal, "an older Symphony's missing route is no refusal")
        XCTAssertEqual(InfrastructureEnrolmentSheet.noJoinAddress, "No address")
        XCTAssertEqual(enrolment.token, "sec_1.x")
        XCTAssertNil(InfrastructurePairing.decode(Data("{}".utf8)))
        XCTAssertEqual(
            InfrastructurePairing.decode(Data(#"{"code":"AB12-CD34","expires_at":null,"join_url":null}"#.utf8)),
            InfrastructurePairing(code: "AB12-CD34", expiresAt: nil, joinURL: nil)
        )
        XCTAssertEqual(
            InfrastructurePairing.decode(Data(#"{"code":"AB12-CD34","expires_at":null,"join_url":"https://192.168.1.5:4443/join","ca_sha256":"AB:CD"}"#.utf8))?.certificateFingerprint,
            "AB:CD"
        )
    }

    func testAPairingCodeTheEngineRefusesShowsWhyBesideTheToken() async throws {
        let settings = InfrastructureSettings(
            api: InfrastructureAPI(
                endpoint: { InfrastructureEndpoint(base: APIFixtures.baseURL, token: "t") },
                transport: { request in
                    let path = request.url?.path ?? ""
                    let name = path.hasSuffix("providers") ? "providers" : path.hasSuffix("hosts") ? "hosts" : nil
                    let refused = path.hasSuffix("pairing_codes")
                    let data: Data
                    if let name {
                        data = try Self.data("infrastructure", name)
                    } else if refused {
                        data = Data(#"{"error":{"code":"no_join_address","message":"Symphony has no address a machine can reach."}}"#.utf8)
                    } else {
                        data = Data(##"{"token":"sec_1.x","expires_at":null,"user_data":"#cloud-config\n"}"##.utf8)
                    }
                    return (data, HTTPURLResponse(url: request.url!, statusCode: refused ? 422 : 200, httpVersion: nil, headerFields: nil)!)
                }
            ),
            copy: { _ in }
        )
        await settings.read()
        await settings.addMachine()
        guard case let .enrol(.minted(enrolment))? = settings.sheet else { return XCTFail("no token") }
        XCTAssertNil(enrolment.pairing)
        XCTAssertEqual(enrolment.pairingRefusal, "Symphony has no address a machine can reach.")
        XCTAssertEqual(enrolment.token, "sec_1.x")
    }

    // MARK: - A machine's host VM settings

    func testAHostVMShowsItsSettingsAndChangesThemWithinItsMachinesLimits() async throws {
        let owned = try XCTUnwrap(page().detail("pac_owned"))
        XCTAssertEqual(owned.hosts.filter(\.vmSettingsEditable).map(\.name), ["symphony-host"])

        let settings = settings()
        await settings.read()
        settings.openVMSettings("hst_01M8X6G")
        XCTAssertNil(settings.sheet, "a host on no machine has none")
        settings.openVMSettings("hst_01M8X7C")
        guard case let .vmSettings(draft)? = settings.sheet else { return XCTFail("no sheet") }
        XCTAssertEqual(draft.title, "symphony-host · tony-pc")
        XCTAssertEqual(draft.chosen, InfrastructureVMSettings(cpuCores: 8, memoryGB: 16, diskGB: 100))
        XCTAssertEqual(draft.limits, InfrastructureVMSettingsLimits(cpuCores: 1...10, memoryGB: 4...28, diskGB: 100...480))
        XCTAssertEqual(draft.waitReason, "Nothing changed")

        settings.editVMSettings { $0.chosen.cpuCores = 15 }
        guard case let .vmSettings(tooMany)? = settings.sheet else { return XCTFail("no sheet") }
        XCTAssertEqual(tooMany.waitReason, "Outside what this machine allows")
        await settings.submitVMSettings()
        XCTAssertTrue(requests.filter { $0.hasPrefix("PUT") }.isEmpty)

        settings.editVMSettings { $0.chosen.cpuCores = 6 }
        await settings.submitVMSettings()
        XCTAssertNil(settings.sheet)
        XCTAssertEqual(requests.filter { $0.hasPrefix("PUT") }, ["PUT /api/v1/control/infrastructure/hosts/hst_01M8X7C/vm_settings"])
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
        // The machine line says what the VM has, never the settings that failed.
        XCTAssertEqual(try XCTUnwrap(settings.page?.detail("pac_owned")).hosts.first?.vmSettings, "VM 8 cores · 16 GB · 120 GB")

        // A machine whose VM has no settings yet starts from the least it allows.
        settings.openVMSettings("n")
        guard case let .vmSettings(fresh)? = settings.sheet else { return XCTFail("no sheet") }
        XCTAssertEqual(fresh.title, "Host VM · new-pc")
        XCTAssertEqual(fresh.chosen, InfrastructureVMSettings(cpuCores: 1, memoryGB: 4, diskGB: 120))
        XCTAssertNil(fresh.waitReason)

        // The change that failed opens with its settings and why the machine's agent couldn't apply them.
        settings.openVMSettings("m")
        guard case let .vmSettings(draft)? = settings.sheet else { return XCTFail("no sheet") }
        XCTAssertEqual(draft.chosen.cpuCores, 4)
        XCTAssertEqual(draft.refusal, "Resize-VHD failed")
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

    func testAFailedSettingsChangeShowsWhyOnTheHostVMAndTheMachineKeepsWhatItsVMHas() throws {
        let providers = try XCTUnwrap(InfrastructureProviders.decode(Self.data("infrastructure-empty", "providers")))
        let hosts = #"{"hosts":[{"id":"m","name":"tony-pc","provider_account_id":"pac_owned","kind":"machine","#
            + #""vm_settings":{"cpu_cores":8,"memory_gb":16,"disk_gb":120},"#
            + #""vm_settings_change":{"wanted":{"cpu_cores":8,"memory_gb":32,"disk_gb":120},"failed":"Hyper-V refused 32 GB"}},"#
            + #"{"id":"v","name":"symphony-host","provider_account_id":"pac_owned","kind":"host","machine_id":"m","status":"Settings failed","#
            + #""vm_size":{"cpu_cores":8,"memory_gb":16,"disk_gb":120},"#
            + #""vm_size_change":{"wanted":{"cpu_cores":8,"memory_gb":32,"disk_gb":120},"failed":"Hyper-V refused 32 GB"}}]}"#
        let page = InfrastructurePage(providers: providers, hosts: try XCTUnwrap(InfrastructureHosts.decode(Data(hosts.utf8))), now: now)
        let rows = try XCTUnwrap(page.detail("pac_owned")).hosts
        XCTAssertEqual(rows[0].vmSettings, "VM 16 GB")
        XCTAssertEqual(rows[1].spec, "8 cores · 16 GB · 120 GB")
        XCTAssertEqual(rows[1].trail, "Settings failed · No heartbeat")
        XCTAssertEqual(rows[1].failure, "Hyper-V refused 32 GB")
        XCTAssertEqual(rows[1].dot, .problem)
    }

    func testAMachineTooSmallForAVMHasNoSettingsToChange() throws {
        let hosts = #"{"hosts":[{"id":"m","name":"small-pc","provider_account_id":"pac_owned","kind":"machine","#
            + #""vm_settings_limits":{"cpu_cores":{"min":1,"max":0},"memory_gb":{"min":4,"max":2},"disk_gb":{"min":120,"max":80}}}]}"#
        let host = try XCTUnwrap(InfrastructureHosts.decode(Data(hosts.utf8))?.hosts.first)
        XCTAssertNil(host.vmSettingsLimits)
        let providers = try XCTUnwrap(InfrastructureProviders.decode(Self.data("infrastructure-empty", "providers")))
        let page = InfrastructurePage(providers: providers, hosts: InfrastructureHosts(hosts: [host]), now: now)
        XCTAssertEqual(try XCTUnwrap(page.detail("pac_owned")).hosts.first?.vmSettingsEditable, false)
    }

    // MARK: - What a host VM takes

    func testAVMIsAddedToAMachineThatHasRoom() async throws {
        let rows = try XCTUnwrap(page("infrastructure").detail("pac_owned")).hosts
        XCTAssertEqual(rows.map { $0.newVM != nil }, [false, true, false], "only a machine takes another VM")

        let settings = settings("infrastructure")
        await settings.read()
        settings.openNewVM("hst_01M8X7B")
        XCTAssertNil(settings.sheet)
        settings.editNewVM { $0.name = "web" }
        await settings.submitNewVM()
        settings.openNewVM("hst_01M8X7A")
        guard case let .newVM(opened)? = settings.sheet else { return XCTFail("no sheet") }
        XCTAssertEqual(opened.title, "New VM · tony-pc")
        XCTAssertEqual(opened.size, InfrastructureVMSettings(cpuCores: 6, memoryGB: 12, diskGB: 100))
        XCTAssertEqual(opened.work.places, 5)
        XCTAssertTrue(opened.holdsMemoryPerPlace)
        XCTAssertEqual(opened.waitReason, "Enter a name")
        XCTAssertNil(opened.nameError)
        XCTAssertFalse(opened.ticketsOnly, "a Linux VM takes tickets and GitHub jobs")

        var draft = opened
        for name in ["Web", "-web", "web-", "web 1", "wéb", String(repeating: "a", count: 41)] {
            draft.name = name
            XCTAssertEqual(draft.nameError, "Only a-z, 0-9 and -.", name)
        }
        draft.name = "symphony-host"
        XCTAssertEqual(draft.nameError, "Already used.")
        XCTAssertEqual(draft.waitReason, "Choose another name")
        draft.name = "web"
        XCTAssertNil(draft.waitReason)
        draft.size.memoryGB = 8
        XCTAssertEqual(draft.waitReason, "Too much memory", "five at once no longer fit")
        draft.size.memoryGB = 13
        XCTAssertEqual(draft.waitReason, "Outside what this machine allows")

        settings.editNewVM {
            $0.name = "web"
            $0.size.memoryGB = 4
            $0.work = $0.work.setting(\.places, to: 1)
        }
        guard case let .newVM(named)? = settings.sheet else { return XCTFail("no sheet") }
        XCTAssertEqual(named.refused?.label, "Tickets and GitHub jobs at once")
        XCTAssertEqual(named.control.body["name"] as? String, "web")
        XCTAssertEqual(named.control.body["size"] as? [String: Int], ["cpu_cores": 6, "memory_gb": 4, "disk_gb": 100])
        XCTAssertEqual((named.control.body["limits"] as? [String: Int])?["places"], 1)
        XCTAssertEqual((named.control.body["limits"] as? [String: Int])?.count, 8)
        XCTAssertEqual(named.control.failurePrefix, "Couldn't add the VM")
        await settings.submitNewVM()
        XCTAssertEqual(requests.last { $0.hasPrefix("POST") }, "POST /api/v1/control/infrastructure/hosts/hst_01M8X7A/vms")
        XCTAssertNil(settings.sheet)
    }

    func testARefusedVMKeepsTheSheetUntilItIsChanged() async throws {
        let hosts = try Self.data("infrastructure", "hosts")
        let settings = InfrastructureSettings(
            api: InfrastructureAPI(
                endpoint: { InfrastructureEndpoint(base: APIFixtures.baseURL, token: "t") },
                transport: { request in
                    let refused = request.httpMethod == "POST"
                    let data = refused ? Data(#"{"error":{"code":"two_macos_vms","message":"macOS runs two VMs at once."}}"#.utf8)
                        : request.url?.path.hasSuffix("hosts") == true ? hosts : try Self.data("infrastructure", (request.url!.path as NSString).lastPathComponent)
                    return (data, HTTPURLResponse(url: request.url!, statusCode: refused ? 422 : 200, httpVersion: nil, headerFields: nil)!)
                }
            ),
            now: { APIFixtures.clockStart }, copy: { _ in }
        )
        await settings.read()
        settings.openNewVM("hst_01M8X7A")
        settings.editNewVM { $0.name = "web" }
        await settings.submitNewVM()
        guard case let .newVM(refused)? = settings.sheet else { return XCTFail("no sheet") }
        XCTAssertTrue(refused.refusal?.contains("macOS runs two VMs at once.") ?? false)
        XCTAssertNil(refused.refused, "no limit was changed: the refusal goes under the name")
        settings.editNewVM { $0.size.memoryGB = 12 }
        guard case let .newVM(edited)? = settings.sheet else { return XCTFail("no sheet") }
        XCTAssertNil(edited.refusal)
    }

    /// A VM renamed still has its own name on its machine: a new VM can't take it, and can take the one it was given.
    func testAddAVMTakesNoNameAVMHasOnItsMachine() async throws {
        let settings = InfrastructureSettings(
            api: InfrastructureAPI(
                endpoint: { InfrastructureEndpoint(base: APIFixtures.baseURL, token: APIFixtures.token) },
                transport: { request in
                    let file = Self.fixtures.appendingPathComponent("infrastructure" + request.url!.path + ".json")
                    let text = String(decoding: try Data(contentsOf: file), as: UTF8.self)
                        .replacingOccurrences(of: #""name": "symphony-host""#, with: #""name": "tickets""#)
                    return (Data(text.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
                }
            ),
            now: { APIFixtures.clockStart }, copy: { _ in }
        )
        await settings.read()
        XCTAssertEqual(settings.page?.hosts.hosts.first { $0.id == "hst_01M8X7C" }?.name, "tickets")
        settings.openNewVM("hst_01M8X7A")
        settings.editNewVM { $0.name = "symphony-host" }
        guard case let .newVM(taken)? = settings.sheet else { return XCTFail("no sheet") }
        XCTAssertEqual(taken.nameError, "Already used.")
        settings.editNewVM { $0.name = "tickets" }
        guard case let .newVM(free)? = settings.sheet else { return XCTFail("no sheet") }
        XCTAssertNil(free.nameError)
    }

    /// Rename… on a machine or a VM: the name goes to that host by its id, with who gave it, and a refusal stays under
    /// the field until the name changes.
    func testRenameSendsTheNameToItsHostAndKeepsARefusalUnderTheField() async throws {
        var sent: [(path: String, body: [String: String])] = []
        let settings = InfrastructureSettings(
            api: InfrastructureAPI(
                endpoint: { InfrastructureEndpoint(base: APIFixtures.baseURL, token: APIFixtures.token) },
                transport: { request in
                    let answer = { (status: Int, data: Data) in
                        (data, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
                    }
                    guard request.httpMethod == "PUT" else {
                        return answer(200, try Data(contentsOf: Self.fixtures.appendingPathComponent("infrastructure-vms" + request.url!.path + ".json")))
                    }
                    let body = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: String] ?? [:]
                    sent.append((request.url!.path, body))
                    guard body["name"] == "tony-pc" else { return answer(200, Data(#"{"host":{}}"#.utf8)) }
                    return answer(422, Data(#"{"error":{"code":"host_name_refused","message":"Another host is called tony-pc."}}"#.utf8))
                }
            ),
            now: { APIFixtures.clockStart }, person: { "pat" }, copy: { _ in }
        )
        settings.openRename("hst_01M8X7C")
        XCTAssertNil(settings.sheet, "nothing opens before the page is read")
        await settings.read()
        XCTAssertEqual(settings.page?.detail("pac_owned")?.hosts.allSatisfy(\.renameable), true, "every machine and every VM")
        XCTAssertEqual(settings.page?.detail("pac_01M8X6A")?.hosts.contains(where: \.renameable), false)

        settings.openRename("hst_01M8X7A")
        guard case let .rename(machine)? = settings.sheet else { return XCTFail("no sheet") }
        XCTAssertEqual(machine.title, "Rename tony-pc")
        settings.openRename("hst_01M8X7C")
        guard case let .rename(opened)? = settings.sheet else { return XCTFail("no sheet") }
        XCTAssertEqual(opened.title, "Rename symphony-host on tony-pc", "another host has its name")
        XCTAssertEqual(opened.name, "symphony-host")
        XCTAssertTrue(opened.canSubmit)

        settings.editRename { $0.name = "  " }
        guard case let .rename(empty)? = settings.sheet else { return XCTFail("no sheet") }
        XCTAssertEqual(empty.waitReason, "Enter a name")
        await settings.submitRename()
        XCTAssertTrue(sent.isEmpty)

        settings.editRename { $0.name = "tony-pc" }
        await settings.submitRename()
        guard case let .rename(refused)? = settings.sheet else { return XCTFail("the sheet closed on a refusal") }
        XCTAssertEqual(refused.refusal, "Another host is called tony-pc.")
        settings.editRename { $0.name = " Tickets " }
        guard case let .rename(edited)? = settings.sheet else { return XCTFail("no sheet") }
        XCTAssertNil(edited.refusal)

        await settings.submitRename()
        XCTAssertNil(settings.sheet)
        XCTAssertEqual(sent.map(\.path), Array(repeating: "/api/v1/control/infrastructure/hosts/hst_01M8X7C/name", count: 2))
        XCTAssertEqual(sent.last?.body, ["name": "Tickets", "by": "pat"])
        XCTAssertEqual(InfrastructureControl.renameHost(hostID: "h", name: "n", by: "pat").failurePrefix, "Couldn't rename the host")
        var saving = opened
        saving.phase = .saving
        XCTAssertEqual(saving.waitReason, "Renaming")
        XCTAssertFalse(saving.canSubmit)
    }

    func testAFullMachineSaysWhyItTakesNoVM() async throws {
        let machine = try XCTUnwrap(page("infrastructure-vms").detail("pac_owned")?.hosts.first { $0.name == "tony-pc" })
        XCTAssertEqual(machine.newVM?.refusal, "1 GB is left beside the machine's other VMs, and a VM takes at least 4.")
        let settings = settings("infrastructure-vms")
        await settings.read()
        settings.openNewVM("hst_01M8X7A")
        XCTAssertNil(settings.sheet)
    }

    func testAVMBeingMadeSaysSoAndWhyItFailed() throws {
        let read = { (recovery: String, status: String) in
            try XCTUnwrap(InfrastructureHosts.decode(Data(#"{"hosts":[{"id":"v","name":"web","provider_account_id":"pac_owned","kind":"host","#.utf8)
                + Data(#""machine_id":"m","status":"\#(status)","recovery":\#(recovery)}]}"#.utf8)))
        }
        let row = { (hosts: InfrastructureHosts) in
            try XCTUnwrap(InfrastructurePage(providers: self.page("infrastructure").providers, hosts: hosts, now: Date()).detail("pac_owned")?.hosts.first)
        }
        let making = try row(read(#"{"step":"create"}"#, "Making VM"))
        XCTAssertEqual(making.dot, .working)
        XCTAssertNil(making.recreate, "there is no VM to act on yet")
        let failed = try row(read(#"{"step":"create","failed":"the disk is full"}"#, "Making failed"))
        XCTAssertEqual(failed.dot, .problem)
        XCTAssertEqual(failed.trail, "Making failed")
        XCTAssertEqual(failed.failure, "the disk is full")
        let recreated = try row(read(#"{"step":"recreate","failed":"no Xcode"}"#, "Recreate failed"))
        XCTAssertEqual(recreated.trail, "Recreate failed · No heartbeat")
        XCTAssertEqual(recreated.failure, "no Xcode")
        XCTAssertEqual(try row(read(#"{"step":"recreate"}"#, "Recreating host")).dot, .working)

        let checked = try row(read("null", "Check failed: A container can't be started"))
        XCTAssertEqual(checked.dot, .problem)
        XCTAssertEqual(checked.trail, "Check failed · No heartbeat")
        XCTAssertEqual(checked.failure, "A container can't be started")
        XCTAssertNil(making.failure)
        XCTAssertEqual(try row(read("null", "Checking VM")).dot, .working)
    }

    func testAMacVMThatTakesNoWorkSaysSoOnItsRowAndIsNoVMThatTakesWork() throws {
        let words = "Takes no work: Stop it so this Mac can make a job VM."
        let limits = { (places: Int) in #"{"places":\#(places),"tickets":\#(places),"github_jobs":0,"kept_for_github":0,"heavy_steps":2,"place_reserve_mb":2048,"place_max_mb":4096,"free_memory_floor_mb":1024}"# }
        let vm = { (id: String, status: String, places: Int) in
            #"{"id":"\#(id)","name":"\#(id)","provider_account_id":"pac_owned","kind":"host","machine_id":"m","last_reported_at":"2026-12-03T06:14:00Z","#
                + #""status":\#(status),"vm_limits":\#(limits(places))}"#
        }
        let json = #"{"hosts":[{"id":"m","name":"tony-mac","provider_account_id":"pac_owned","kind":"machine"},"#
            + vm("mac-1", "null", 2) + "," + vm("mac-2", "\"\(words)\"", 0) + "]}"
        let hosts = try XCTUnwrap(InfrastructureHosts.decode(Data(json.utf8)))
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-03T06:15:00Z"))
        let page = InfrastructurePage(providers: try self.page("infrastructure").providers, hosts: hosts, now: now)
        let rows = try XCTUnwrap(page.detail("pac_owned")?.hosts)
        let row = try XCTUnwrap(rows.first { $0.id == "mac-2" })

        // The status reads short on the row, what to do about it under it; the VM runs and nothing failed, so its dot is idle.
        XCTAssertEqual(row.status, words)
        XCTAssertEqual(row.trail, "Takes no work · 1 min ago")
        XCTAssertEqual(row.failure, "Stop it so this Mac can make a job VM.")
        XCTAssertEqual(row.dot, .idle)
        XCTAssertFalse(InfrastructurePage.isProblem(words))
        XCTAssertNil(row.spec, "it takes none at once")
        XCTAssertEqual(InfrastructurePage.takesNoWork, "Takes no work")

        // The Runs tab lists each VM that takes work: this one is on the Machines tab alone.
        XCTAssertEqual(page.runsVMs.map(\.id), ["mac-1"])
        XCTAssertEqual(rows.map(\.id), ["m", "mac-1", "mac-2"])
        let other = try XCTUnwrap(rows.first { $0.id == "mac-1" })
        XCTAssertEqual(other.trail, "1 min ago")
        XCTAssertEqual(other.spec, "2 at once")
        XCTAssertNil(other.failure)
    }

    func testTheDesktopSaysWhoseTurnItIsAndWhatComesNext() throws {
        func line(_ desktop: String) throws -> String? {
            let host = #"{"id": "hst_2", "name": "mac", "provider_account_id": "pac_owned", "machine_id": "hst_1", "desktop": \#(desktop)}"#
            let hosts = try XCTUnwrap(InfrastructureHosts.decode(Data(#"{"hosts": [\#(host)]}"#.utf8)))
            return try hosts.hosts[0].desktop.flatMap(InfrastructurePage.desktopLine)
        }
        XCTAssertNil(try line("null"))
        XCTAssertEqual(try line(#"{"holder": {"kind": "qa", "name": "SY-61 QA", "since": null}, "waiting": []}"#), "SY-61 QA")
        let waiting = #"[{"name": "SY-62 end-to-end test"}, {"name": "macos checks (app)"}]"#
        XCTAssertEqual(try line(#"{"holder": {"name": "SY-61 QA"}, "waiting": \#(waiting)}"#), "SY-61 QA, then SY-62 end-to-end test, macos checks (app)")
        XCTAssertEqual(try line(#"{"holder": null, "waiting": \#(waiting)}"#), "Next SY-62 end-to-end test, macos checks (app)")
        XCTAssertNil(InfrastructurePage.desktopLine(InfrastructureDesktop(holder: nil)))
    }

    func testAMacVMTakesTicketsOnlyALinuxVMTakesBoth() {
        // What was a Mac VM's rule (tickets or GitHub jobs, not both) is gone: a Mac VM takes no GitHub job at all, and is
        // offered none; a Linux VM takes both, and is offered both.
        let both = InfrastructureWorkLimits(
            places: 3, tickets: 2, githubJobs: 1, keptForGithub: 0, heavySteps: 2, placeReserveMb: 2_048, placeMaxMb: 4_096, freeMemoryFloorMb: 1_024
        )
        let ticketsOnly = both.setting(\.githubJobs, to: 0)
        let mac = InfrastructureWorkLimitsDraft(hostID: "hst_1", machineName: "tony-mac", vmName: "mac-1", holdsMemoryPerPlace: false, current: ticketsOnly)
        XCTAssertTrue(mac.ticketsOnly)
        XCTAssertFalse(InfrastructureWorkLimits.counts(ticketsOnly: mac.ticketsOnly).contains { $0.value == \.githubJobs || $0.value == \.keptForGithub })
        XCTAssertEqual(mac.waitReason, "Nothing changed")

        var linux = InfrastructureWorkLimitsDraft(hostID: "hst_2", machineName: "tony-pc", vmName: "linux-1", holdsMemoryPerPlace: true, current: ticketsOnly)
        XCTAssertTrue(InfrastructureWorkLimits.counts(ticketsOnly: linux.ticketsOnly).contains { $0.value == \.githubJobs })
        linux.chosen = both
        XCTAssertNil(linux.waitReason)
    }

    func testLimitsChangesOnlyTheOnesChosen() async throws {
        let rows = try XCTUnwrap(page("infrastructure-vms").detail("pac_owned")).hosts
        XCTAssertEqual(rows.map(\.workLimitsEditable), [false, false, true, true, true, false, true])

        let settings = settings("infrastructure-vms")
        await settings.read()
        settings.openWorkLimits("hst_01M8X7A")
        XCTAssertNil(settings.sheet, "a machine takes no work itself")
        settings.editWorkLimits { $0.chosen.places = 1 }
        await settings.submitWorkLimits()
        settings.openWorkLimits("hst_01M8X7E")
        guard case let .workLimits(draft)? = settings.sheet else { return XCTFail("no sheet") }
        XCTAssertEqual(draft.title, "android · tony-pc")
        XCTAssertTrue(draft.holdsMemoryPerPlace)
        XCTAssertEqual(draft.waitReason, "Nothing changed")
        XCTAssertEqual(draft.vmMemoryGB, 11)
        XCTAssertEqual(InfrastructureWorkLimits.memory.map { draft.chosen.gigabytes($0.value) }, [2, 4, 1])
        XCTAssertNil(InfrastructureWorkLimits.changedRow(draft.chosen, from: draft.current, memory: true))

        settings.editWorkLimits {
            $0.chosen = $0.chosen.setting(\.placeReserveMb, toGigabytes: 3).setting(\.placeMaxMb, toGigabytes: 4)
        }
        // Five of 3 GB are more than the VM has: Save is off and the row says by how much.
        guard case let .workLimits(tooMuch)? = settings.sheet else { return XCTFail("no sheet") }
        XCTAssertEqual(tooMuch.waitReason, "Too much memory")
        XCTAssertEqual(tooMuch.chosen.memorySum(ofVM: 11), "5 × 3 GB + 1 GB free = 16 of 11 GB")
        XCTAssertEqual(tooMuch.chosen.missingMemory(ofVM: 11), "5 GB more than the VM has.")
        XCTAssertEqual(InfrastructureWorkLimits.changedRow(tooMuch.chosen, from: tooMuch.current, memory: true)?.label, "Reserved for each")
        XCTAssertNil(InfrastructureWorkLimits.changedRow(tooMuch.chosen, from: tooMuch.current, memory: false))
        await settings.submitWorkLimits()
        XCTAssertTrue(requests.filter { $0.hasPrefix("PUT") }.isEmpty)
        settings.editWorkLimits { $0.chosen = $0.chosen.setting(\.places, to: 3) }
        guard case let .workLimits(edited)? = settings.sheet else { return XCTFail("no sheet") }
        XCTAssertEqual(edited.control, .changeWorkLimits(hostID: "hst_01M8X7E", changes: ["places": 3, "tickets": 3, "place_reserve_mb": 3_072]))
        XCTAssertEqual(edited.control.body as? [String: Int], ["places": 3, "tickets": 3, "place_reserve_mb": 3_072])
        XCTAssertEqual(edited.control.failurePrefix, "Couldn't change what the host takes")
        await settings.submitWorkLimits()
        XCTAssertNil(settings.sheet)
        XCTAssertEqual(requests.last { $0.hasPrefix("PUT") }, "PUT /api/v1/control/infrastructure/hosts/hst_01M8X7E/limits")
    }

    func testARefusedLimitKeepsTheSheetUntilItIsChanged() async throws {
        var draft = InfrastructureWorkLimitsDraft(
            hostID: "v", machineName: "tony-mac", vmName: "mac-1", holdsMemoryPerPlace: false,
            current: InfrastructureWorkLimits(
                places: 3, tickets: 2, githubJobs: 2, keptForGithub: 1, heavySteps: 2, placeReserveMb: 1_536, placeMaxMb: 4_096, freeMemoryFloorMb: 1_024
            )
        )
        // A limit that is a part of a gigabyte stays as it is while its field says the same.
        XCTAssertEqual(draft.chosen.gigabytes(\.placeReserveMb), 2)
        draft.chosen = draft.chosen.setting(\.placeReserveMb, toGigabytes: 2)
        XCTAssertEqual(draft.chosen, draft.current)
        XCTAssertEqual(draft.chosen.memorySum(ofVM: 12), "3 × 1.5 GB + 1 GB free = 5.5 of 12 GB")
        XCTAssertEqual(draft.chosen.memorySum(ofVM: nil), "3 × 1.5 GB + 1 GB free = 5.5 GB")
        XCTAssertNil(draft.chosen.missingMemory(ofVM: nil))
        draft.phase = .saving
        XCTAssertEqual(draft.waitReason, "Saving")
        // A VM that takes none, as one that only serves sites, needs no memory for them, and raising it again raises nothing else.
        let none = draft.chosen.setting(\.places, to: 0)
        XCTAssertEqual([none.tickets, none.githubJobs, none.keptForGithub, none.heavySteps], [0, 0, 0, 0])
        XCTAssertEqual(none.memorySum(ofVM: 4), "0 of 4 GB")
        XCTAssertEqual(none.setting(\.places, to: 2).tickets, 0)

        let vm = #"{"hosts":[{"id":"m","name":"tony-mac","provider_account_id":"pac_owned","kind":"machine"},{"id":"v","name":"mac-1","#
            + #""provider_account_id":"pac_owned","kind":"host","machine_id":"m","last_report":{"capacity":{"host_kind":"macos"}},"#
            + #""vm_limits":{"places":1,"tickets":1,"github_jobs":0,"kept_for_github":0,"heavy_steps":1,"place_reserve_mb":2048,"#
            + #""place_max_mb":4096,"free_memory_floor_mb":1024}}]}"#
        let settings = InfrastructureSettings(
            api: InfrastructureAPI(
                endpoint: { InfrastructureEndpoint(base: APIFixtures.baseURL, token: "t") },
                transport: { request in
                    let path = request.url?.path ?? ""
                    let refused = request.httpMethod == "PUT"
                    let data = refused ? Data(#"{"error":{"code":"invalid_settings","message":"Tickets can't be more than what runs at once."}}"#.utf8)
                        : path.hasSuffix("hosts") ? Data(vm.utf8)
                        : try Self.data("infrastructure-empty", (path as NSString).lastPathComponent)
                    return (data, HTTPURLResponse(url: request.url!, statusCode: refused ? 422 : 200, httpVersion: nil, headerFields: nil)!)
                }
            ),
            copy: { _ in }
        )
        await settings.read()
        XCTAssertEqual(try XCTUnwrap(settings.page?.detail("pac_owned")).hosts.last?.spec, "1 at once")
        settings.openWorkLimits("v")
        guard case let .workLimits(opened)? = settings.sheet else { return XCTFail("no sheet") }
        XCTAssertFalse(opened.holdsMemoryPerPlace)
        XCTAssertNil(opened.refusal)
        settings.editWorkLimits { $0.chosen.tickets = 2 }
        await settings.submitWorkLimits()
        guard case let .workLimits(refused)? = settings.sheet else { return XCTFail("the sheet stays") }
        XCTAssertEqual(refused.refusal, "Tickets can't be more than what runs at once.")
        settings.editWorkLimits { $0.chosen.places = 2 }
        guard case let .workLimits(edited)? = settings.sheet else { return XCTFail("no sheet") }
        XCTAssertEqual(edited.phase, .editing)
    }

    func testAWaitingChangeIsWithdrawnByChoosingTheSettingsTheVMHas() {
        let limits = InfrastructureVMSettingsLimits(cpuCores: 1...14, memoryGB: 4...28, diskGB: 100...480)
        let current = InfrastructureVMSettings(cpuCores: 8, memoryGB: 16, diskGB: 100)
        let wanted = InfrastructureVMSettings(cpuCores: 4, memoryGB: 16, diskGB: 100)
        var draft = InfrastructureVMSettingsDraft(hostID: "m", machineName: "tony-pc", current: current, waiting: wanted, limits: limits, chosen: wanted)
        XCTAssertEqual(draft.waitReason, "Nothing changed")
        draft.chosen = current
        XCTAssertNil(draft.waitReason, "the VM's own settings withdraw the change waiting")
        XCTAssertEqual(draft.control, .changeVMSettings(hostID: "m", settings: current))

        // With nothing waiting, the VM's settings are what nothing changed means.
        let idle = InfrastructureVMSettingsDraft(hostID: "m", machineName: "tony-pc", current: current, limits: limits, chosen: current)
        XCTAssertEqual(idle.waitReason, "Nothing changed")
    }

    // MARK: - The live channel

    private func infrastructureNotice(_ issueID: String = InfrastructureSettings.streamIssueID) -> EventStreamNotice {
        EventStreamNotice(repoKey: nil, issueId: issueID, issueIdentifier: nil, eventId: "ev-1", type: "infrastructure.host_vm_recovery", at: nil)
    }

    private var reads: Int { requests.filter { $0.hasPrefix("GET ") }.count }

    /// Waits until the page has made `count` reads (each of four requests), at most a second.
    private func waitForReads(_ count: Int) async throws {
        for _ in 0..<200 where reads < count * 4 { try await Task.sleep(nanoseconds: 5_000_000) }
    }

    func testANoticeOfAnInfrastructureWriteReadsThePageAgainOnlyWhileItShows() async throws {
        let settings = settings()
        // Not shown: a notice reads nothing.
        XCTAssertNil(settings.refresh())
        settings.noticed(infrastructureNotice())
        XCTAssertEqual(reads, 0)

        await settings.appeared()
        XCTAssertEqual(reads, 4)
        // A ticket's notice is not the page's.
        settings.noticed(infrastructureNotice("i-410"))
        XCTAssertEqual(reads, 4)
        settings.noticed(infrastructureNotice())
        try await waitForReads(2)
        XCTAssertEqual(reads, 4 * 2)

        // The channel connecting again reads what was written while it was down; staying connected reads nothing.
        settings.channelChanged(.connecting)
        settings.channelChanged(.connected)
        try await waitForReads(3)
        settings.channelChanged(.connected)
        try await waitForReads(4)
        XCTAssertEqual(reads, 4 * 3)

        settings.disappeared()
        settings.noticed(infrastructureNotice())
        XCTAssertNil(settings.refresh())
        XCTAssertEqual(reads, 4 * 3)
    }

    func testNoticesDuringARefreshReadOnceMoreAfterIt() async throws {
        // The hosts read of the refresh waits until the test lets it answer.
        var held: CheckedContinuation<Void, Never>?
        var holding = false
        var count = 0
        let fixtures = APIFixtures(
            directory: Self.fixtures.appendingPathComponent("infrastructure"),
            requestLog: FileManager.default.temporaryDirectory.appendingPathComponent("infrastructure-\(UUID().uuidString).jsonl"), bundledBase: nil
        )
        let settings = InfrastructureSettings(
            api: InfrastructureAPI(
                endpoint: { InfrastructureEndpoint(base: APIFixtures.baseURL, token: APIFixtures.token) },
                transport: { request in
                    let hold = await MainActor.run { () -> Bool in
                        count += 1
                        return holding && request.url?.path.hasSuffix("hosts") == true
                    }
                    if hold { await withCheckedContinuation { continuation in Task { @MainActor in held = continuation } } }
                    return try await fixtures.transport(request)
                }
            ),
            now: { APIFixtures.clockStart }, copy: { _ in }
        )
        await settings.appeared()
        holding = true
        let first = try XCTUnwrap(settings.refresh())
        for _ in 0..<200 where held == nil { try await Task.sleep(nanoseconds: 5_000_000) }
        holding = false
        XCTAssertNil(settings.refresh(), "a refresh on its way takes the next notice")
        settings.noticed(infrastructureNotice())
        held?.resume()
        await first.value
        XCTAssertEqual(count, 4 * 3, "the first read, the refresh, and once more for both notices that came during it")
    }

    func testThePageListensToTheLiveChannel() async throws {
        let settings = settings()
        await settings.appeared()
        var body: AsyncThrowingStream<Data, Error>.Continuation?
        let stream = EventStream(
            base: { URL(string: "http://127.0.0.1:4000") },
            connect: { _ in
                let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
                body = continuation
                return EventStream.Response(statusCode: 200, body: stream)
            }
        )
        settings.listen(to: stream)
        stream.start()
        for _ in 0..<200 where reads < 8 { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(reads, 8, "connecting reads again")
        body?.yield(Data(#"event: ticket\#ndata: {"issue_id":"infrastructure","event_id":"ev-2","type":"infrastructure.host_reported"}\#n\#n"#.utf8))
        for _ in 0..<200 where reads < 12 { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(reads, 12, "an infrastructure notice reads again")
        stream.stop()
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

        let reads = Set([InfrastructureProviders.path, InfrastructureHosts.path, InfrastructureSettings.pullCredentialPath, InfrastructureRuns.path].map { "GET /" + $0 })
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

    func testAFailedReadDropsTheEarlierPageRatherThanShowItAgain() async throws {
        var answers = 0
        let settings = InfrastructureSettings(
            api: InfrastructureAPI(
                endpoint: { InfrastructureEndpoint(base: APIFixtures.baseURL, token: nil) },
                transport: { request in
                    let path = request.url?.path ?? ""
                    if path.hasSuffix("image_pull_credential") || path.hasSuffix("runs") {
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
