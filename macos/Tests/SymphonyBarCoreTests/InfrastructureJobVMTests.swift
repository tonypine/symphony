import XCTest
@testable import SymphonyBarCore

/// A Mac's job VMs in Settings › Infrastructure: what the hosts read says of them (`job_vm`, `job_vm_fence`), Job VM…,
/// Install the network fence… and the script its one administrator prompt runs, a Mac VM that takes tickets only, and a
/// GitHub job in a job VM on the Runs tab.
@MainActor
final class InfrastructureJobVMTests: XCTestCase {
    private let now = ISO8601DateFormatter().date(from: "2026-12-03T06:15:00Z")!
    private static let digest = String(repeating: "2", count: 64)
    private static let source = "/Users/tony/Library/Application Support/Symphony/machine-agent/vm/softnet/0.26.0/softnet"

    /// A hosts read with one Mac's machine: `createdBy`, its `job_vm` and its report's `job_vm_fence` as JSON.
    private static func hostsJSON(createdBy: String = "symphony", jobVM: String = "null", fence: String?) -> String {
        let report = fence.map { #"{"vcpu":12,"ram_gb":32,"disk_gb":460,"job_vm_fence":\#($0)}"# } ?? #"{"vcpu":12,"ram_gb":32,"disk_gb":460}"#
        return #"{"hosts":[{"id":"hst_mac","name":"tony-mac","provider_account_id":"pac_owned","kind":"machine","created_by":"\#(createdBy)","#
            + #""enrolled_at":"2026-12-03T05:15:00Z","last_reported_at":"2026-12-03T06:14:30Z","job_vm":\#(jobVM),"last_report":\#(report)}]}"#
    }

    private static func fence(_ state: String, extra: String = "") -> String {
        #"{"state":"\#(state)","version":"0.26.0","sha256":"\#(digest)"\#(extra)}"#
    }

    private static let ready = fence("ready_to_install", extra: #","source":"\#(source)""#)

    /// The providers read of the `infrastructure-empty` fixture: Owned among them.
    private static let providers = try! Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/director-app/infrastructure-empty/api/v1/infrastructure/providers.json"))

    private func mac(_ json: String) throws -> InfrastructureHost {
        try XCTUnwrap(InfrastructureHosts.decode(Data(json.utf8))?.hosts.first)
    }

    private func page(_ json: String) throws -> InfrastructurePage {
        let providers = try XCTUnwrap(InfrastructureProviders.decode(Self.providers))
        return InfrastructurePage(providers: providers, hosts: try XCTUnwrap(InfrastructureHosts.decode(Data(json.utf8))), now: now)
    }

    private func row(_ json: String) throws -> InfrastructurePage.HostRow {
        try XCTUnwrap(page(json).detail("pac_owned")?.hosts.first)
    }

    // MARK: - The hosts read

    func testTheHostsReadCarriesTheJobVMSettingsAndWhereTheFenceStands() throws {
        let unset = try mac(Self.hostsJSON(fence: Self.ready))
        XCTAssertNil(unset.jobVM, "null: nobody set them, the engine's defaults hold")
        XCTAssertEqual(unset.jobVMFence, InfrastructureJobVMFence(state: .readyToInstall, source: Self.source, version: "0.26.0", sha256: Self.digest))
        XCTAssertTrue(unset.runsJobVMs)
        XCTAssertTrue(unset.isThisMac)

        let stored = try mac(Self.hostsJSON(jobVM: #"{"cpu":4,"memory_mb":8192,"slots":2}"#, fence: Self.fence("installed")))
        XCTAssertEqual(stored.jobVM, InfrastructureJobVMSettings(cpu: 4, memoryMb: 8_192, slots: 2))
        XCTAssertEqual(stored.jobVMFence?.state, .installed)
        XCTAssertNil(stored.jobVMFence?.source)

        XCTAssertEqual(try mac(Self.hostsJSON(fence: Self.fence("fetching"))).jobVMFence?.state, .fetching)
        let failed = try mac(Self.hostsJSON(fence: Self.fence("failed", extra: #","problem":"No network.""#))).jobVMFence
        XCTAssertEqual(failed?.state, .failed)
        XCTAssertEqual(failed?.problem, "No network.")

        // A state this app does not know is no fence at all, and the read still holds.
        let newer = try mac(Self.hostsJSON(fence: Self.fence("melted")))
        XCTAssertNil(newer.jobVMFence)
        XCTAssertFalse(newer.runsJobVMs)
        // A machine whose agent says nothing of a fence (a Windows PC, an older Mac agent) runs no job VMs.
        XCTAssertFalse(try mac(Self.hostsJSON(fence: nil)).runsJobVMs)
        // A Mac a person paired is not the Mac the app runs on.
        XCTAssertFalse(try mac(Self.hostsJSON(createdBy: "person", fence: Self.ready)).isThisMac)
    }

    // MARK: - The machine's row

    func testTheMachinesRowSaysWhereTheFenceStandsAndOffersItsInstallOnThisMacAlone() throws {
        let ready = try row(Self.hostsJSON(fence: Self.ready))
        XCTAssertTrue(ready.fenceInstallable)
        XCTAssertTrue(ready.jobVMEditable)
        XCTAssertEqual(ready.status, InfrastructurePage.fenceNotInstalled, "no macOS job runs until it is installed")
        XCTAssertTrue(ready.trail.contains("Fence not installed"))
        // When the row is narrow, when it enrolled gives way, never the status.
        XCTAssertTrue(ready.trailLead.hasPrefix("enrolled "))
        XCTAssertEqual(ready.trailRest, "Fence not installed · 30 s ago")
        XCTAssertEqual(ready.trailLead + ready.trailRest, ready.trail)
        XCTAssertEqual(ready.dot, .done, "the machine itself is fine: its dot is its heartbeat's")
        XCTAssertNil(ready.failure)

        let elsewhere = try row(Self.hostsJSON(createdBy: "person", fence: Self.ready))
        XCTAssertFalse(elsewhere.fenceInstallable, "the prompt installs on the Mac the app runs on")
        XCTAssertEqual(elsewhere.status, InfrastructurePage.fenceNotInstalled)
        XCTAssertEqual(elsewhere.dot, .done)
        XCTAssertTrue(elsewhere.trail.contains("Fence not installed"))

        let fetching = try row(Self.hostsJSON(fence: Self.fence("fetching")))
        XCTAssertEqual(fetching.status, InfrastructurePage.fetchingFence)
        XCTAssertEqual(fetching.dot, .working)
        XCTAssertFalse(fetching.fenceInstallable)

        let failed = try row(Self.hostsJSON(fence: Self.fence("failed", extra: #","problem":"No network.""#)))
        XCTAssertEqual(failed.status, InfrastructurePage.fenceFailed)
        XCTAssertEqual(failed.dot, .problem)
        XCTAssertEqual(failed.failure, "No network.")

        let installed = try row(Self.hostsJSON(fence: Self.fence("installed")))
        XCTAssertNil(installed.status)
        XCTAssertNil(installed.failure)
        XCTAssertFalse(installed.fenceInstallable)
        XCTAssertTrue(installed.jobVMEditable)

        // A ready fence with no path or digest to install from offers nothing.
        let partial = try row(Self.hostsJSON(fence: Self.fence("ready_to_install")))
        XCTAssertFalse(partial.fenceInstallable)
        XCTAssertEqual(partial.status, InfrastructurePage.fenceNotInstalled)
        // Silent, its dot is idle as any silent machine's.
        let silent = try row(Self.hostsJSON(fence: Self.ready).replacingOccurrences(of: #""last_reported_at":"2026-12-03T06:14:30Z","#, with: ""))
        XCTAssertEqual(silent.dot, .idle)

        // The engine's own status comes first.
        var offline = try mac(Self.hostsJSON(fence: Self.fence("fetching")))
        offline.status = InfrastructurePage.machineOffline
        XCTAssertNil(InfrastructurePage.fenceStatus(of: InfrastructureHost(id: "h", name: "pc", accountID: "pac_owned", kind: "machine")))
        let rows = InfrastructurePage(providers: try page(Self.hostsJSON(fence: nil)).providers, hosts: InfrastructureHosts(hosts: [offline]), now: now)
        XCTAssertEqual(rows.detail("pac_owned")?.hosts.first?.status, InfrastructurePage.machineOffline)

        XCTAssertFalse(try row(Self.hostsJSON(fence: nil)).jobVMEditable, "a machine that runs no job VMs has no Job VM…")
    }

    func testAMacThatCanMakeNoJobVMSaysWhyOnItsOwnRowInTheEnginesWords() throws {
        let words = "Takes no macOS job: This Mac already runs two macOS VMs."
        var machine = try mac(Self.hostsJSON(fence: Self.fence("installed")))
        machine.status = words
        let providers = try page(Self.hostsJSON(fence: nil)).providers
        let rowOf = { (host: InfrastructureHost) in
            try XCTUnwrap(InfrastructurePage(providers: providers, hosts: InfrastructureHosts(hosts: [host]), now: self.now).detail("pac_owned")?.hosts.first)
        }
        let said = try rowOf(machine)

        // The status reads short on the row, as the fence's does, with why under it; the Mac itself is fine, so its dot is
        // its heartbeat's.
        XCTAssertEqual(said.status, words)
        XCTAssertEqual(said.trailRest, "Takes no macOS job · 30 s ago")
        XCTAssertEqual(said.failure, "This Mac already runs two macOS VMs.")
        XCTAssertEqual(said.dot, .done)
        XCTAssertFalse(InfrastructurePage.isProblem(words))
        XCTAssertEqual(InfrastructurePage.takesNoMacOSJob, "Takes no macOS job")
        XCTAssertTrue(said.jobVMEditable, "Job VM… stays in its More")
        machine.lastReportedAt = nil
        XCTAssertEqual(try rowOf(machine).dot, .idle)

        // While the fence is the reason the engine says nothing, and the row says the fence's own status.
        var fenced = try mac(Self.hostsJSON(fence: Self.ready))
        XCTAssertNil(fenced.status)
        XCTAssertEqual(try rowOf(fenced).status, InfrastructurePage.fenceNotInstalled)
        // The engine's words, were it to say them, come first.
        fenced.status = words
        XCTAssertEqual(try rowOf(fenced).status, words)
    }

    // MARK: - Job VM…

    func testTheJobVMDraftStartsFromWhatIsSetOrTheDefaultsWithinWhatTheMacHas() throws {
        var draft = InfrastructureJobVMDraft(machine: try mac(Self.hostsJSON(fence: Self.ready)))
        XCTAssertEqual(draft.title, "CI jobs VM · tony-mac")
        XCTAssertEqual(draft.current, InfrastructureJobVMSettings(cpu: 8, memoryMb: 6_144, slots: 1))
        XCTAssertEqual(draft.chosen.memoryGB, 6)
        XCTAssertEqual(draft.cpuRange, 1...12)
        // Of the Mac's 32 GB, 4 stay the Mac's: its agent refuses to make a job VM with more than the rest.
        XCTAssertEqual(draft.memoryGBRange, 4...28)
        XCTAssertEqual(draft.waitReason, "Nothing changed")
        draft.chosen = draft.chosen.setting(memoryGB: 29)
        XCTAssertEqual(draft.waitReason, "Outside what this machine allows")
        draft.chosen = draft.chosen.setting(memoryGB: 28)
        XCTAssertNil(draft.waitReason)
        draft.chosen = draft.current

        draft.chosen.slots = 5
        XCTAssertEqual(draft.waitReason, "Outside what this machine allows")
        draft.chosen.slots = 0
        XCTAssertEqual(draft.waitReason, "Outside what this machine allows")
        draft.chosen.slots = 2
        draft.chosen.cpu = 13
        XCTAssertEqual(draft.waitReason, "Outside what this machine allows")
        draft.chosen.cpu = 8
        draft.chosen = draft.chosen.setting(memoryGB: 3)
        XCTAssertEqual(draft.waitReason, "Outside what this machine allows")
        draft.chosen = draft.chosen.setting(memoryGB: 8)
        XCTAssertEqual(draft.chosen.memoryMb, 8_192, "GB in the sheet, MB on the wire")
        XCTAssertNil(draft.waitReason)

        // Only what changed goes, by the control API's names.
        XCTAssertEqual(draft.control, .changeJobVM(hostID: "hst_mac", changes: ["memory_mb": 8_192, "slots": 2]))
        XCTAssertEqual(draft.control.body as? [String: Int], ["memory_mb": 8_192, "slots": 2])
        XCTAssertEqual(draft.control.path, "api/v1/control/infrastructure/hosts/hst_mac/job_vm")
        XCTAssertEqual(draft.control.method, "PUT")
        XCTAssertEqual(draft.control.failurePrefix, "Couldn't change the job VM")
        draft.phase = .saving
        XCTAssertEqual(draft.waitReason, "Saving")

        // A memory set to a part of a gigabyte elsewhere stays while its field says the same.
        let stored = InfrastructureJobVMDraft(machine: try mac(Self.hostsJSON(jobVM: #"{"cpu":4,"memory_mb":6500,"slots":1}"#, fence: Self.ready)))
        XCTAssertEqual(stored.current.memoryGB, 6)
        XCTAssertEqual(stored.current.setting(memoryGB: 6).memoryMb, 6_500)

        // A Mac that never said what it has is held to the most a job VM may have, not to nothing.
        let unknown = InfrastructureJobVMDraft(machine: InfrastructureHost(id: "m", name: "lab-mac", accountID: "pac_owned", kind: "machine"))
        XCTAssertEqual(unknown.cpuRange, 1...64)
        XCTAssertEqual(unknown.memoryGBRange, 4...256)
    }

    /// Settings over a hosts read of `json`, whose writes answer `answer` and are kept in `writes`.
    private func settings(_ json: String, answer: @escaping (URLRequest) -> (Int, String) = { _ in (200, #"{"host":{}}"#) }) -> InfrastructureSettings {
        InfrastructureSettings(
            api: InfrastructureAPI(
                endpoint: { InfrastructureEndpoint(base: APIFixtures.baseURL, token: "t") },
                transport: { [weak self] request in
                    let path = request.url?.path ?? ""
                    var status = 200, body = "{}"
                    if request.httpMethod != "GET" {
                        await MainActor.run { self?.writes.append("\(request.httpMethod ?? "") \(path) \(String(data: request.httpBody ?? Data(), encoding: .utf8) ?? "")") }
                        (status, body) = answer(request)
                    } else if path.hasSuffix("hosts") {
                        body = json
                    } else if path.hasSuffix("providers") {
                        return (Self.providers, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
                    }
                    return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
                }
            ),
            copy: { _ in }
        )
    }

    private var writes: [String] = []

    func testJobVMSavesWhatChangedAndARefusalKeepsTheSheet() async throws {
        let refusing = settings(Self.hostsJSON(fence: Self.ready)) { _ in
            (422, #"{"error":{"code":"invalid_settings","message":"A job VM needs 4 GB of memory at least."}}"#)
        }
        refusing.openJobVM("hst_mac")
        XCTAssertNil(refusing.sheet, "nothing opens before the page is read")
        await refusing.read()
        refusing.openJobVM("hst_none")
        XCTAssertNil(refusing.sheet)
        refusing.openJobVM("hst_mac")
        guard case .jobVM? = refusing.sheet else { return XCTFail("no sheet") }
        await refusing.submitJobVM()
        XCTAssertTrue(writes.isEmpty, "nothing changed: nothing is sent")
        refusing.editJobVM { $0.chosen.slots = 3 }
        await refusing.submitJobVM()
        XCTAssertEqual(writes, [#"PUT /api/v1/control/infrastructure/hosts/hst_mac/job_vm {"slots":3}"#])
        guard case let .jobVM(refused)? = refusing.sheet else { return XCTFail("the sheet stays") }
        XCTAssertEqual(refused.refusal, "A job VM needs 4 GB of memory at least.")
        refusing.editJobVM { $0.chosen.cpu = 6 }
        guard case let .jobVM(edited)? = refusing.sheet else { return XCTFail("no sheet") }
        XCTAssertEqual(edited.phase, .editing)

        let saving = settings(Self.hostsJSON(fence: Self.ready))
        await saving.read()
        saving.openJobVM("hst_mac")
        saving.editJobVM { $0.chosen.cpu = 6 }
        await saving.submitJobVM()
        XCTAssertNil(saving.sheet)

        // A machine that runs no job VMs opens none.
        let pc = settings(Self.hostsJSON(fence: nil))
        await pc.read()
        pc.openJobVM("hst_mac")
        XCTAssertNil(pc.sheet)
    }

    // MARK: - A Mac's VMs

    /// A hosts read with a Mac's machine whose agent says its VMs: `vms` and its other fields as JSON.
    private static func macJSON(_ vms: String, atOnce: Int = 2, extra: String = "") -> String {
        let limits = #"{"places":\#(atOnce),"tickets":\#(atOnce),"github_jobs":0,"kept_for_github":0,"heavy_steps":2,"#
            + #""place_reserve_mb":4096,"place_max_mb":4096,"free_memory_floor_mb":0}"#
        return hostsJSON(jobVM: #"{"cpu":8,"memory_mb":6144,"slots":2}"#, fence: fence("installed")).replacingOccurrences(
            of: #""kind":"machine","#,
            with: #""kind":"machine","ticket_vm":{"cpu":6,"memory_mb":8192},"macos_vms":\#(vms),"vm_limits":\#(limits),\#(extra)"#
        )
    }

    private static func vm(_ name: String, kind: String = "ticket", state: String, extra: String = "") -> String {
        #"{"name":"\#(name)","kind":"\#(kind)","key":"key-\#(name)","state":"\#(state)","since":"2026-12-03T05:51:00Z","cpu":6,"memory_mb":8192\#(extra)}"#
    }

    func testAMacsRowsSayWhatItMakesItsVMsWithAndTheOnesThereNow() throws {
        let image = #""macos_image":{"reference":"r","macos_version":"26.2","xcode_version":"26.6","disk_gb":73,"copy":{"state":"ready","failed":null}},"#
        let rows = try XCTUnwrap(row(Self.macJSON("[]", extra: image)).macVMs)
        XCTAssertEqual(rows.ticketVMs, InfrastructurePage.VMTemplateRow(title: "Ticket VMs", spec: "6 cores · 8 GB · 2 at once", trail: nil, vms: []))
        XCTAssertEqual(rows.ciJobsVM, InfrastructurePage.VMTemplateRow(title: "CI jobs VM", spec: "8 cores · 6 GB · 2 jobs at once", trail: nil, vms: []))
        XCTAssertEqual(rows.baseImage, InfrastructurePage.BaseImageRow(spec: "macOS 26.2 · Xcode 26.6 · 73 GB", progress: nil, failure: nil))
        XCTAssertFalse(try row(Self.macJSON("[]")).jobVMEditable, "Edit… on the CI jobs VM is in its place")

        // What isn't known of the image is left out; only a copy that isn't ready says where it stands.
        let imageRow = { (copy: String) in
            try XCTUnwrap(self.row(Self.macJSON("[]", extra: #""macos_image":{"macos_version":null,"xcode_version":"26.6","copy":\#(copy)},"#)).macVMs?.baseImage)
        }
        XCTAssertEqual(try imageRow(#"{"state":"making"}"#), InfrastructurePage.BaseImageRow(spec: "Xcode 26.6", progress: "Making a copy", failure: nil))
        XCTAssertEqual(try imageRow(#"{"state":"failed","failed":"503"}"#).failure, "503")
        XCTAssertEqual(try imageRow(#"{"state":"failed"}"#).failure, "Making a copy failed")
        XCTAssertEqual(try imageRow(#"{"state":"missing"}"#), InfrastructurePage.BaseImageRow(spec: "Xcode 26.6", progress: nil, failure: nil))

        // An agent, or a Symphony, older than the rows has none, and Job VM… stays in the machine's More.
        let older = try row(Self.macJSON("null"))
        XCTAssertNil(older.macVMs)
        XCTAssertTrue(older.jobVMEditable)
        XCTAssertNil(try row(Self.hostsJSON(fence: Self.ready)).macVMs)
    }

    func testEachVMOfAMacSaysWhoseItIsItsStateAndWhatCanBeDoneToIt() throws {
        let ticket = #","ticket":{"issue_id":"i-1","identifier":"SY-131","title":"Attach files to tickets"}"#
        let delete = #","delete":{"title":"Delete it?","message":"","digest":"8f0c","refused":null}"#
        let refused = #","delete":{"title":"It can't be deleted","message":"","digest":"","refused":"A run of SY-131 is in it: delete it once the run ended."}"#
        let vms = [
            Self.vm("on", state: "on", extra: ticket + refused),
            Self.vm("making", state: "making", extra: #","ticket":{"issue_id":"i-2","identifier":null,"title":null}"#),
            Self.vm("starting", state: "starting"),
            Self.vm("off", state: "off", extra: #","failed":"It has no address.""# + delete).replacingOccurrences(of: "8192", with: "12288"),
            Self.vm("asked", state: "on", extra: #","deleting":{"by":"Tony","at":"2026-12-03T06:14:00Z"}"# + refused),
            Self.vm("stuck", state: "deleting", extra: #","failed":"Its disk is in use.""# + delete),
            Self.vm("newer", state: "melting"),
            Self.vm("job", kind: "job", state: "on", extra: #","repository":"symphony""#),
        ]
        let macVMs = try XCTUnwrap(row(Self.macJSON("[" + vms.joined(separator: ",") + "]")).macVMs)
        let rows = macVMs.ticketVMs.vms
        XCTAssertEqual(macVMs.ticketVMs.trail, "1 on", "not one on its way there, or being deleted")
        XCTAssertEqual(rows.map(\.name), ["SY-131", "key-making", "key-starting", "key-off", "key-asked", "key-stuck"], "a state this app does not know has no row")
        XCTAssertEqual(rows.map { $0.trail(now: now) }, ["on for 24 min", "Making", "Starting", "Off", "Deleting", "Delete failed"])
        XCTAssertEqual(rows[0].trail(now: now.addingTimeInterval(120)), "on for 26 min")
        XCTAssertEqual(rows[0].title, "Attach files to tickets")
        XCTAssertEqual(rows.map(\.size), [nil, nil, nil, "6 cores · 12 GB", nil, nil], "only one a new VM would not have")
        XCTAssertEqual(rows.map(\.dot), [.done, .working, .working, .problem, .working, .problem])
        XCTAssertEqual(rows.map(\.deleting), [false, false, false, false, true, false])
        XCTAssertEqual(rows.map(\.failure), [nil, nil, nil, "It has no address.", nil, "Its disk is in use."])
        XCTAssertEqual(rows.map { $0.delete?.digest }, [nil, nil, nil, "8f0c", nil, "8f0c"], "one that could not be deleted can be asked again")
        XCTAssertEqual(rows.map(\.deleteRefusal), ["A run of SY-131 is in it: delete it once the run ended.", nil, nil, nil, nil, nil])

        let job = try XCTUnwrap(macVMs.ciJobsVM?.vms.first)
        XCTAssertEqual(job.name, "symphony")
        XCTAssertEqual(job.size, "6 cores · 8 GB")
        XCTAssertNil(job.title)
    }

    func testATicketsVMIsWatchedWhileItsRunShowsAScreen() throws {
        let vm = Self.vm("on", state: "on", extra: #","ticket":{"issue_id":"i-1","identifier":"SY-131","title":null}"#)
        let hosts = try XCTUnwrap(InfrastructureHosts.decode(Data(Self.macJSON("[\(vm)]").utf8)))
        let providers = try XCTUnwrap(InfrastructureProviders.decode(Self.providers))
        let watched = { (what: String, issue: String) in
            let run = InfrastructureRuns.Run(
                id: "run-1", by: "symphony", name: "SY-131", what: what, title: nil, repository: nil, hostId: "hst_mac", vm: nil, step: "QA", stepSeconds: 1,
                usualSeconds: nil, slow: false, totalSeconds: 1, steps: [], issueId: issue
            )
            let page = InfrastructurePage(providers: providers, hosts: hosts, now: self.now, runs: InfrastructureRuns(running: [run], waiting: []))
            return page.detail("pac_owned")?.hosts.first?.macVMs?.ticketVMs.vms.first?.watch?.id
        }
        XCTAssertEqual(watched("QA", "i-1"), "run-1")
        XCTAssertNil(watched("Coding", "i-1"))
        XCTAssertNil(watched("QA", "i-2"))
    }

    // MARK: - Edit… on Ticket VMs

    func testTheTicketVMsDraftSendsWhatChangedInTheOrderTheEngineTakes() throws {
        XCTAssertNil(InfrastructureTicketVMDraft(machine: InfrastructureHost(id: "pc", name: "pc", accountID: "pac_owned", kind: "machine")))
        var draft = try XCTUnwrap(InfrastructureTicketVMDraft(machine: try mac(Self.macJSON("[]"))))
        XCTAssertEqual(draft.title, "Ticket VMs · tony-mac")
        XCTAssertEqual(draft.cpuRange, 1...12)
        XCTAssertEqual(draft.memoryGBRange, 4...28)
        XCTAssertEqual(draft.atOnceRange, 0...2)
        XCTAssertEqual(draft.waitReason, "Nothing changed")
        draft.chosen.cpu = 13
        XCTAssertEqual(draft.waitReason, "Outside what this machine allows")

        draft.chosen.cpu = 8
        XCTAssertNil(draft.waitReason)
        XCTAssertEqual(draft.controls, [.changeTicketVM(hostID: "hst_mac", changes: ["cpu": 8])])
        XCTAssertEqual(draft.field(of: draft.controls[0]), .cores)
        draft.chosen = draft.chosen.setting(memoryGB: 20)
        XCTAssertEqual(draft.field(of: draft.controls[0]), .memory)
        // Fewer at once goes first, more at once last.
        let size = InfrastructureControl.changeTicketVM(hostID: "hst_mac", changes: ["cpu": 8, "memory_mb": 20_480])
        draft.atOnce = 1
        XCTAssertEqual(draft.controls, [.changeWorkLimits(hostID: "hst_mac", changes: ["tickets": 1, "places": 1]), size])
        var single = try XCTUnwrap(InfrastructureTicketVMDraft(machine: try mac(Self.macJSON("[]", atOnce: 1))))
        single.chosen = draft.chosen
        single.atOnce = 2
        XCTAssertEqual(single.controls, [size, .changeWorkLimits(hostID: "hst_mac", changes: ["tickets": 2, "places": 2])])
        single.atOnce = 3
        XCTAssertEqual(single.waitReason, "Outside what this machine allows")

        XCTAssertEqual(size.path, "api/v1/control/infrastructure/hosts/hst_mac/ticket_vm")
        XCTAssertEqual(size.method, "PUT")
        XCTAssertEqual(size.body as? [String: Int], ["cpu": 8, "memory_mb": 20_480])
        XCTAssertEqual(size.failurePrefix, "Couldn't change the ticket VMs")
        draft.phase = .saving
        XCTAssertEqual(draft.waitReason, "Saving")
    }

    func testARefusalOfTheTicketVMsIsUnderItsFieldAndAnotherSaveSendsTheRest() async throws {
        let refusal = "A ticket VM can have 28 GB of memory at most: the Mac keeps 4 GB of its 32 GB."
        var refuses = true
        let settings = settings(Self.macJSON("[]")) { request in
            refuses && request.url?.path.hasSuffix("ticket_vm") == true
                ? (422, #"{"error":{"code":"invalid_settings","message":"\#(refusal)"}}"#) : (200, #"{"host":{}}"#)
        }
        settings.openTicketVM("hst_mac")
        XCTAssertNil(settings.sheet, "nothing opens before the page is read")
        await settings.read()
        settings.openTicketVM("hst_mac")
        await settings.submitTicketVM()
        XCTAssertTrue(writes.isEmpty, "nothing changed: nothing is sent")
        settings.editTicketVM {
            $0.chosen = $0.chosen.setting(memoryGB: 20)
            $0.atOnce = 1
        }
        await settings.submitTicketVM()
        guard case let .ticketVM(refused)? = settings.sheet else { return XCTFail("the sheet stays") }
        XCTAssertEqual(refused.refusal(of: .memory), refusal)
        XCTAssertNil(refused.refusal(of: .cores))
        XCTAssertNil(refused.refusal(of: .atOnce))
        XCTAssertEqual(writes.map { $0.components(separatedBy: " ")[1].components(separatedBy: "/").last }, ["limits", "ticket_vm"])

        refuses = false
        writes = []
        settings.editTicketVM { $0.chosen = $0.chosen.setting(memoryGB: 16) }
        await settings.submitTicketVM()
        XCTAssertEqual(writes, [#"PUT /api/v1/control/infrastructure/hosts/hst_mac/ticket_vm {"memory_mb":16384}"#], "the limits were kept by the first save")
        XCTAssertNil(settings.sheet)

        // Edit… on the CI jobs VM opens the job VM's sheet, on a Mac with no word of its fence too.
        let unfenced = self.settings(Self.macJSON("[]").replacingOccurrences(of: #","job_vm_fence":\#(Self.fence("installed"))"#, with: ""))
        await unfenced.read()
        unfenced.openJobVM("hst_mac")
        guard case .jobVM? = unfenced.sheet else { return XCTFail("no sheet") }
    }

    // MARK: - Delete…

    func testDeleteOnAMacsVMNamesItAndARefusalIsShown() async throws {
        let vm = Self.vm("symphony-job-symphony", kind: "job", state: "off", extra: #","repository":"symphony","delete":{"title":"Delete it?","message":"","digest":"9a1b","refused":null}"#)
        let refusal = "What Delete does changed: Delete it?"
        let settings = settings(Self.macJSON("[\(vm)]")) { _ in (409, #"{"error":{"code":"delete_changed","message":"\#(refusal)"}}"#) }
        await settings.read()
        let row = try XCTUnwrap(settings.page?.detail("pac_owned")?.hosts.first?.macVMs?.ciJobsVM?.vms.first)
        await settings.deleteMacVM(row, confirmed: try XCTUnwrap(row.delete?.digest))
        let sent = try XCTUnwrap(writes.first)
        XCTAssertTrue(sent.hasPrefix("DELETE /api/v1/control/infrastructure/hosts/hst_mac/macos_vms/symphony-job-symphony {"), sent)
        XCTAssertTrue(sent.contains(#""confirmed":"9a1b""#), sent)
        XCTAssertEqual(settings.notice, InfrastructureNotice(accountID: "pac_owned", message: refusal))
        XCTAssertNil(settings.actingHost)
    }

    // MARK: - Install the network fence…

    func testInstallingTheFenceRunsOnePromptAndShowsWhyItFailedButNotACancel() async throws {
        let settings = settings(Self.hostsJSON(fence: Self.ready))
        var scripts: [String] = []
        var answer: (number: Int, message: String)?
        settings.runAppleScript = { script in
            scripts.append(script)
            return answer
        }
        await settings.installFence("hst_mac")
        XCTAssertTrue(scripts.isEmpty, "nothing runs before the page is read")
        await settings.read()

        await settings.installFence("hst_mac")
        XCTAssertEqual(scripts, [try InfrastructureFenceInstall.appleScript(source: Self.source, sha256: Self.digest)])
        XCTAssertNil(settings.notice)
        XCTAssertNil(settings.actingHost)

        answer = (InfrastructureFenceInstall.cancelled, "User canceled.")
        await settings.installFence("hst_mac")
        XCTAssertNil(settings.notice, "a Cancel in the prompt is no failure")

        answer = (1, "The copied fence is not the one the agent checked.")
        await settings.installFence("hst_mac")
        XCTAssertEqual(settings.notice, InfrastructureNotice(accountID: "pac_owned", message: "Couldn't install the network fence: The copied fence is not the one the agent checked."))
        XCTAssertEqual(scripts.count, 3)
        XCTAssertTrue(writes.isEmpty, "the prompt runs on this Mac: nothing goes to Symphony")

        // A path the agent's report gives that could break out of its quotes is refused before any prompt.
        let unsafe = self.settings(Self.hostsJSON(fence: Self.fence("ready_to_install", extra: #","source":"/tmp/a'b""#)))
        var ran = false
        unsafe.runAppleScript = { _ in ran = true; return nil }
        await unsafe.read()
        await unsafe.installFence("hst_mac")
        XCTAssertFalse(ran)
        XCTAssertEqual(unsafe.notice?.message, "Couldn't install the network fence: \(InfrastructureFenceInstall.Refusal.unsafeCharacter.message)")

        // On a Mac other than this one, nothing runs.
        let elsewhere = self.settings(Self.hostsJSON(createdBy: "person", fence: Self.ready))
        elsewhere.runAppleScript = { _ in ran = true; return nil }
        await elsewhere.read()
        await elsewhere.installFence("hst_mac")
        XCTAssertFalse(ran)
    }

    func testTheInstallScriptChecksTheCopyBeforeItSetsTheBit() throws {
        let script = try InfrastructureFenceInstall.shellScript(source: Self.source, sha256: Self.digest)
        let lines = script.components(separatedBy: "\n")
        XCTAssertEqual(lines.first, "set -eu")
        XCTAssertTrue(lines.contains("[ -d '/Library/Application Support/Symphony/bin' ] || /bin/mkdir '/Library/Application Support/Symphony/bin' || { echo 'The folder /Library/Application Support/Symphony/bin could not be made.' >&2; exit 1; }"))
        XCTAssertTrue(lines.contains("/bin/cp '\(Self.source)' '/Library/Application Support/Symphony/bin/.softnet.installing'"))
        let check = try XCTUnwrap(lines.firstIndex { $0.hasPrefix("if [ \"$sum\" != '\(Self.digest)' ]; then /bin/rm -f") })
        let owner = try XCTUnwrap(lines.firstIndex { $0 == "/usr/sbin/chown -h root:wheel '/Library/Application Support/Symphony/bin/.softnet.installing'" })
        let bit = try XCTUnwrap(lines.firstIndex { $0.hasPrefix("/bin/chmod 4755 ") })
        let move = try XCTUnwrap(lines.firstIndex { $0 == "/bin/mv -f '/Library/Application Support/Symphony/bin/.softnet.installing' '/Library/Application Support/Symphony/bin/softnet'" })
        XCTAssertTrue(owner < check && check < bit && bit < move, "root's, then checked, then the bit, then in place")
        XCTAssertTrue(lines[check].contains("exit 1"))
    }

    func testTheInstallScriptRefusesALinkedFolderOrProgramBeforeItCopiesAnything() throws {
        let parent = "/Library/Application Support/Symphony"
        let lines = try InfrastructureFenceInstall.shellScript(source: Self.source, sha256: Self.digest).components(separatedBy: "\n")
        func index(_ line: String) throws -> Int { try XCTUnwrap(lines.firstIndex(of: line), line) }

        // In this order, for the parent and then for `bin` (which nobody but root can change by then): a link at its name
        // refused, only then the folder made, checked and made root's; then the program's place and the copy's name; only
        // after them the first copy and the first bit.
        let order = [
            try index("set -eu"),
            try index(InfrastructureFenceInstall.refusalUnlessFolderOrAbsent(parent)),
            try index(InfrastructureFenceInstall.makingFolder(parent)),
            try index(InfrastructureFenceInstall.refusalUnlessFolder(parent)),
            try index("/usr/sbin/chown -h root:wheel '\(parent)'"),
            try index("/bin/chmod -h 755 '\(parent)'"),
            try index(InfrastructureFenceInstall.refusalUnlessFolderOrAbsent(parent + "/bin")),
            try index(InfrastructureFenceInstall.makingFolder(parent + "/bin")),
            try index(InfrastructureFenceInstall.refusalUnlessFolder(parent + "/bin")),
            try index("/usr/sbin/chown -h root:wheel '\(parent)/bin'"),
            try index("/bin/chmod -h 755 '\(parent)/bin'"),
            try index(InfrastructureFenceInstall.refusalUnlessFileOrAbsent(parent + "/bin/softnet")),
            try index(InfrastructureFenceInstall.refusalIfFolder(parent + "/bin/.softnet.installing")),
            try index("/bin/rm -f '\(parent)/bin/.softnet.installing'"),
            try XCTUnwrap(lines.firstIndex { $0.hasPrefix("/bin/cp ") }),
            try XCTUnwrap(lines.firstIndex { $0.hasPrefix("/bin/chmod 4755 ") }),
            try XCTUnwrap(lines.firstIndex { $0.hasPrefix("/bin/mv -f ") }),
        ]
        XCTAssertEqual(order.first, 0)
        // Nothing is made anywhere else, and no folder is made through its parents (`mkdir -p` follows a linked one).
        XCTAssertEqual(lines.filter { $0.contains("mkdir") }, [parent, parent + "/bin"].map(InfrastructureFenceInstall.makingFolder))
        XCTAssertFalse(lines.contains { $0.contains("mkdir -p") })
        XCTAssertEqual(order, order.sorted(), lines.joined(separator: "\n"))
        XCTAssertEqual(Set(order).count, order.count)
        // No owner is ever changed through a link.
        XCTAssertFalse(lines.contains { $0.hasPrefix("/usr/sbin/chown ") && !$0.hasPrefix("/usr/sbin/chown -h ") })
    }

    /// Runs `step` with `sh` as the install script does (`set -eu`), followed by a line that says it went on: its exit
    /// status and what it wrote to standard error and output.
    private func run(_ step: String) throws -> (status: Int32, error: String, wentOn: Bool) {
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-c", "set -eu\n\(step)\necho went-on"]
        let (output, error) = (Pipe(), Pipe())
        shell.standardOutput = output
        shell.standardError = error
        try shell.run()
        shell.waitUntilExit()
        let said = { (pipe: Pipe) in String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
        return (shell.terminationStatus, said(error), said(output) == "went-on")
    }

    func testAFolderIsMadeOnlyWhereNoLinkIsAndNothingIsLeftInALinksTarget() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("fence folders \(UUID().uuidString)").path
        defer { try? files.removeItem(atPath: root) }
        try files.createDirectory(atPath: root + "/someone elses", withIntermediateDirectories: true)
        try files.createSymbolicLink(atPath: root + "/Symphony", withDestinationPath: root + "/someone elses")
        // The steps of a folder that need no root, in the script's own order: the refusal, the making, the check.
        func steps(_ path: String) -> String { InfrastructureFenceInstall.rootsFolder(path).prefix(3).joined(separator: "\n") }
        XCTAssertEqual(InfrastructureFenceInstall.rootsFolder("/a").prefix(3), [
            InfrastructureFenceInstall.refusalUnlessFolderOrAbsent("/a"), InfrastructureFenceInstall.makingFolder("/a"),
            InfrastructureFenceInstall.refusalUnlessFolder("/a"),
        ])

        // The parent is a link to a folder of someone else's: the install ends at it, and nothing is made in that folder.
        let linked = try run(steps(root + "/Symphony") + "\n" + steps(root + "/Symphony/bin"))
        XCTAssertEqual(linked.status, 1)
        XCTAssertEqual(linked.error, "\(root)/Symphony is a link or not a folder, so the network fence is not installed into it: remove it and install again.")
        XCTAssertEqual(try files.contentsOfDirectory(atPath: root + "/someone elses"), [])

        // `bin` is the link: the same, with the parent made.
        try files.removeItem(atPath: root + "/Symphony")
        try files.createDirectory(atPath: root + "/Symphony", withIntermediateDirectories: false)
        try files.createSymbolicLink(atPath: root + "/Symphony/bin", withDestinationPath: root + "/someone elses")
        let linkedBin = try run(steps(root + "/Symphony") + "\n" + steps(root + "/Symphony/bin"))
        XCTAssertEqual(linkedBin.status, 1)
        XCTAssertEqual(linkedBin.error, "\(root)/Symphony/bin is a link or not a folder, so the network fence is not installed into it: remove it and install again.")
        XCTAssertEqual(try files.contentsOfDirectory(atPath: root + "/someone elses"), [])

        // Neither is there: both are made, and a second install finds them.
        try files.removeItem(atPath: root + "/Symphony")
        for _ in 1...2 {
            let made = try run(steps(root + "/Symphony") + "\n" + steps(root + "/Symphony/bin"))
            XCTAssertEqual(made.status, 0)
            XCTAssertTrue(made.wentOn)
            XCTAssertEqual(made.error, "")
        }
        var isFolder: ObjCBool = false
        XCTAssertTrue(files.fileExists(atPath: root + "/Symphony/bin", isDirectory: &isFolder) && isFolder.boolValue)

        // A folder that can't be made ends the install with a sentence.
        let unmade = try run(InfrastructureFenceInstall.makingFolder(root + "/absent/bin"))
        XCTAssertEqual(unmade.status, 1)
        XCTAssertFalse(unmade.wentOn)
        XCTAssertTrue(unmade.error.hasSuffix("The folder \(root)/absent/bin could not be made."), unmade.error)
    }

    func testEachRefusalOfTheInstallScriptEndsItWithItsSentence() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("fence install \(UUID().uuidString)").path
        defer { try? files.removeItem(atPath: root) }
        try files.createDirectory(atPath: root + "/folder", withIntermediateDirectories: true)
        XCTAssertTrue(files.createFile(atPath: root + "/file", contents: Data("softnet".utf8)))
        try files.createSymbolicLink(atPath: root + "/link to folder", withDestinationPath: root + "/folder")
        try files.createSymbolicLink(atPath: root + "/link to file", withDestinationPath: root + "/file")
        try files.createSymbolicLink(atPath: root + "/link to nothing", withDestinationPath: root + "/nothing")

        // A folder goes on; a link to one, a file, a link that leads nowhere and nothing at all end the install.
        let folder = try run(InfrastructureFenceInstall.refusalUnlessFolder(root + "/folder"))
        XCTAssertEqual(folder.status, 0)
        XCTAssertTrue(folder.wentOn)
        XCTAssertEqual(folder.error, "")
        for name in ["link to folder", "file", "link to file", "link to nothing", "nothing"] {
            let refused = try run(InfrastructureFenceInstall.refusalUnlessFolder(root + "/" + name))
            XCTAssertEqual(refused.status, 1, name)
            XCTAssertFalse(refused.wentOn, name)
            XCTAssertEqual(refused.error, "\(root)/\(name) is a link or not a folder, so the network fence is not installed into it: remove it and install again.", name)
        }

        // Before a folder is made: a folder or nothing goes on; a link, to a folder too, and a file end the install.
        for name in ["folder", "nothing"] {
            let went = try run(InfrastructureFenceInstall.refusalUnlessFolderOrAbsent(root + "/" + name))
            XCTAssertEqual(went.status, 0, name)
            XCTAssertTrue(went.wentOn, name)
            XCTAssertEqual(went.error, "", name)
        }
        for name in ["link to folder", "file", "link to file", "link to nothing"] {
            let refused = try run(InfrastructureFenceInstall.refusalUnlessFolderOrAbsent(root + "/" + name))
            XCTAssertEqual(refused.status, 1, name)
            XCTAssertFalse(refused.wentOn, name)
            XCTAssertEqual(refused.error, "\(root)/\(name) is a link or not a folder, so the network fence is not installed into it: remove it and install again.", name)
        }

        // The name the copy takes: a folder there ends the install with a sentence, where `rm -f` would end it with its
        // own error; a file or a link is `rm -f`'s to remove.
        let held = try run(InfrastructureFenceInstall.refusalIfFolder(root + "/folder"))
        XCTAssertEqual(held.status, 1)
        XCTAssertFalse(held.wentOn)
        XCTAssertEqual(held.error, "\(root)/folder is a folder, so the network fence is not installed: remove it and install again.")
        for name in ["file", "nothing", "link to folder", "link to file", "link to nothing"] {
            let went = try run(InfrastructureFenceInstall.refusalIfFolder(root + "/" + name))
            XCTAssertEqual(went.status, 0, name)
            XCTAssertTrue(went.wentOn, name)
            XCTAssertEqual(went.error, "", name)
        }

        // The program's place: a file (the fence installed before) or nothing goes on; a link or a folder ends it.
        for name in ["file", "nothing"] {
            let went = try run(InfrastructureFenceInstall.refusalUnlessFileOrAbsent(root + "/" + name))
            XCTAssertEqual(went.status, 0, name)
            XCTAssertTrue(went.wentOn, name)
            XCTAssertEqual(went.error, "", name)
        }
        for name in ["link to file", "link to folder", "link to nothing", "folder"] {
            let refused = try run(InfrastructureFenceInstall.refusalUnlessFileOrAbsent(root + "/" + name))
            XCTAssertEqual(refused.status, 1, name)
            XCTAssertFalse(refused.wentOn, name)
            XCTAssertEqual(refused.error, "\(root)/\(name) is a link or not a file, so the network fence is not installed over it: remove it and install again.", name)
        }
    }

    func testTheInstallScriptRefusesAPathOrDigestItCannotTrust() {
        for (source, refusal) in [
            ("softnet", InfrastructureFenceInstall.Refusal.notAbsolute),
            ("~/softnet", .notAbsolute),
            ("/tmp/a'b", .unsafeCharacter),
            ("/tmp/a\"b", .unsafeCharacter),
            ("/tmp/a\\b", .unsafeCharacter),
            ("/tmp/a`id`", .unsafeCharacter),
            ("/tmp/a\nb", .unsafeCharacter),
            ("/tmp/a\rb", .unsafeCharacter),
            ("/tmp/a\u{0}b", .unsafeCharacter),
        ] {
            XCTAssertThrowsError(try InfrastructureFenceInstall.appleScript(source: source, sha256: Self.digest), source) {
                XCTAssertEqual($0 as? InfrastructureFenceInstall.Refusal, refusal, source)
            }
        }
        for digest in ["", "abc", String(repeating: "A", count: 64), String(repeating: "g", count: 64), Self.digest + "'"] {
            XCTAssertThrowsError(try InfrastructureFenceInstall.shellScript(source: Self.source, sha256: digest), digest) {
                XCTAssertEqual($0 as? InfrastructureFenceInstall.Refusal, .notADigest)
            }
        }
        // A path with spaces and $ is quoted, never expanded.
        XCTAssertNoThrow(try InfrastructureFenceInstall.shellScript(source: "/Users/a b/$HOME/softnet", sha256: Self.digest))
        XCTAssertTrue((try? InfrastructureFenceInstall.shellScript(source: "/Users/a b/$HOME/softnet", sha256: Self.digest))?.contains("'/Users/a b/$HOME/softnet'") == true)
    }

    func testTheAppleScriptIsOnePromptWithTheShellScriptEscaped() throws {
        let apple = try InfrastructureFenceInstall.appleScript(source: Self.source, sha256: Self.digest)
        XCTAssertTrue(apple.hasPrefix("do shell script \"set -eu\\nif [ -L '/Library/Application Support/Symphony' ]"))
        XCTAssertTrue(apple.hasSuffix("with prompt \"Symphony wants to install the network fence for its job VMs.\" with administrator privileges"))
        XCTAssertFalse(apple.contains("\n"), "line ends are escaped inside the string")
        XCTAssertTrue(apple.contains(#"if [ \"$sum\" != "#), "the shell's quotes are escaped for AppleScript")
        XCTAssertEqual(InfrastructureFenceInstall.appleScriptString(#"a\b"c"#), #""a\\b\"c""#)
        XCTAssertEqual(InfrastructureFenceInstall.quoted("it's"), #"'it'\''s'"#)
    }

    // MARK: - A Mac VM takes tickets only

    func testAMacVMIsOfferedTicketsOnlyAndALinuxVMTicketsAndGitHubJobs() {
        let limits = InfrastructureWorkLimits(
            places: 3, tickets: 2, githubJobs: 0, keptForGithub: 0, heavySteps: 2, placeReserveMb: 2_048, placeMaxMb: 4_096, freeMemoryFloorMb: 1_024
        )
        XCTAssertEqual(InfrastructureWorkLimits.counts(ticketsOnly: true).map(\.label), ["Tickets at once", "Builds and test steps at once"])
        XCTAssertEqual(
            InfrastructureWorkLimits.counts(ticketsOnly: false).map(\.label),
            ["Tickets and GitHub jobs at once", "Tickets at most", "GitHub jobs at most", "Always kept for GitHub jobs", "Builds and test steps at once"]
        )
        // A Mac VM's tickets are what runs on it at once: setting them sets both.
        let more = limits.setting(\.tickets, to: 4, ticketsOnly: true)
        XCTAssertEqual([more.places, more.tickets, more.githubJobs], [4, 4, 0])
        let fewer = limits.setting(\.tickets, to: 1, ticketsOnly: true)
        XCTAssertEqual([fewer.places, fewer.tickets, fewer.heavySteps], [1, 1, 1])
        XCTAssertEqual(limits.setting(\.tickets, to: 1, ticketsOnly: false).places, 3, "on a Linux VM tickets are one limit among others")

        var mac = InfrastructureWorkLimitsDraft(hostID: "hst_1", machineName: "tony-mac", vmName: "mac-1", holdsMemoryPerPlace: false, current: limits)
        XCTAssertTrue(mac.ticketsOnly)
        mac.chosen = mac.chosen.setting(\.tickets, to: 3, ticketsOnly: true)
        XCTAssertNil(mac.waitReason)
        XCTAssertEqual(mac.control, .changeWorkLimits(hostID: "hst_1", changes: ["tickets": 3]))
        XCTAssertEqual(InfrastructureWorkLimits.changedRow(mac.chosen, from: mac.current, memory: false)?.label, "Tickets at once")

        let linux = InfrastructureWorkLimitsDraft(hostID: "hst_2", machineName: "tony-pc", vmName: "linux-1", holdsMemoryPerPlace: true, current: limits)
        XCTAssertFalse(linux.ticketsOnly)
        XCTAssertEqual(InfrastructureWorkLimits.changedRow(limits.setting(\.githubJobs, to: 1), from: limits, memory: true)?.label, "GitHub jobs at most")
    }

    // MARK: - The Runs tab

    func testAGitHubJobInAJobVMNamesItAndOpensNoShell() throws {
        let json = #"{"running":[{"id":"job-1","by":"github","name":"macos checks","what":"Job","title":"main","repository":"symphony","#
            + #""host_id":"hst_mac","vm":"symphony-job-symphony","job_vm":true,"step":"tests","step_seconds":5,"usual_seconds":null,"slow":false,"#
            + #""total_seconds":5,"steps":[],"issue_id":null,"url":null},{"id":"job-2","by":"github","name":"linux checks","what":"Job","#
            + #""title":"main","repository":"symphony","host_id":"hst_vm","vm":"android","job_vm":false,"step":"tests","step_seconds":5,"#
            + #""usual_seconds":null,"slow":false,"total_seconds":5,"steps":[],"issue_id":null,"url":null}],"waiting":[]}"#
        let runs = try XCTUnwrap(InfrastructureRuns.decode(Data(json.utf8))).running
        XCTAssertEqual(runs.map(\.vm), ["symphony-job-symphony", "android"])
        XCTAssertEqual(runs.map(\.hasShell), [false, true])
        // From a Symphony older than job VMs, every run has its shell.
        let older = json.replacingOccurrences(of: #""job_vm":true,"#, with: "")
        XCTAssertEqual(try XCTUnwrap(InfrastructureRuns.decode(Data(older.utf8))).running.map(\.hasShell), [true, true])
    }
}
