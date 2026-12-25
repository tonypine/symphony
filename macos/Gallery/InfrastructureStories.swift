import SwiftUI
import SymphonyBarCore
import SymphonyBarUI

// Settings › Infrastructure (SY-8), from the fixtures QA walks: `infrastructure` (the design's scenario: Magalu checked
// with br-se1-a reporting and br-se1-b with no heartbeat, Locaweb refused, Owned with the Windows VM enrolled,
// Cloudflare with two zones, and the control answers for a refused add, a refused Remove and a minted enrolment token)
// `infrastructure-vms` (tony-pc with three host VMs, one of them stopped) and `infrastructure-empty` (the provider rows, and Owned with no machine). Each story is one state of the prototype's
// Settings page (`docs/design/prototypes/repos-infrastructure`, Page = Settings).

/// The fixtures' clock: Thursday 3 December 2026, 06:15 UTC.
private let infrastructureNow = ISO8601DateFormatter().date(from: "2026-12-03T06:15:00Z")!

/// The page the fixture `name`'s two reads draw, at the fixtures' clock.
@MainActor
func galleryInfrastructurePage(_ name: String = "infrastructure") -> InfrastructurePage {
    let api = here.appendingPathComponent("../Tests/Fixtures/director-app/\(name)/api/v1").standardizedFileURL
    let read = { (file: String) in try! Data(contentsOf: api.appendingPathComponent("infrastructure/\(file).json")) }
    guard let providers = InfrastructureProviders.decode(read("providers")), let hosts = InfrastructureHosts.decode(read("hosts")) else {
        fatalError("the \(name) fixture doesn't read as the infrastructure reads")
    }
    // A fixture without runs is a Symphony older than run records: the page has no Runs tab.
    let runs = (try? Data(contentsOf: api.appendingPathComponent("infrastructure/runs.json"))).flatMap(InfrastructureRuns.decode)
    return InfrastructurePage(providers: providers, hosts: hosts, now: infrastructureNow, runs: name == "infrastructure-vms" ? runs : nil)
}

/// The fixture's minted enrolment token and pairing code, as Add a machine… shows them.
@MainActor
func galleryEnrolment() -> InfrastructureEnrolment {
    let control = here.appendingPathComponent("../Tests/Fixtures/director-app/infrastructure/api/v1/control/infrastructure").standardizedFileURL
    let read = { (file: String) in try! JSONSerialization.jsonObject(with: Data(contentsOf: control.appendingPathComponent(file))) as! [String: Any] }
    let payload = read("hosts/enrolment_tokens.json")
    let code = read("pairing_codes.json")
    return InfrastructureEnrolment(
        token: payload["token"] as! String, expiresAt: ISO8601DateFormatter().date(from: payload["expires_at"] as! String),
        userData: payload["user_data"] as! String,
        pairing: InfrastructurePairing(
            code: code["code"] as! String, expiresAt: ISO8601DateFormatter().date(from: code["expires_at"] as! String),
            joinURL: code["join_url"] as? String
        )
    )
}

/// VM settings… on the fixture's host VM (symphony-host on tony-pc), its cores raised, or refused while a change is applied.
@MainActor
func infrastructureVMSettingsSheet(refused: String? = nil) -> some View {
    let vm = galleryInfrastructurePage().hosts.hosts.first { $0.name == "symphony-host" }!
    var draft = InfrastructureVMSettingsDraft(
        hostID: vm.id, machineName: "tony-pc", vmName: vm.name, current: vm.vmSettings, limits: vm.vmSettingsLimits!, chosen: vm.vmSettings!
    )
    draft.chosen.cpuCores = 10
    if let refused { draft.phase = .refused(refused) }
    return InfrastructureVMSettingsSheet(draft: draft, edit: { _ in }, submit: {}, cancel: {})
        .background(DesignTokens.Surface.window.color)
}

/// Limits… on the fixture's android VM (Linux, 5 at once) or on a Mac's VM, which takes tickets only; with more than its
/// memory holds, or refused.
@MainActor
func infrastructureWorkLimitsSheet(macOS: Bool = false, atOnce: Int? = nil, refused: String? = nil) -> some View {
    let vm = galleryInfrastructurePage("infrastructure-vms").hosts.hosts.first { $0.name == "android" }!
    var draft = InfrastructureWorkLimitsDraft(
        hostID: vm.id, machineName: macOS ? "tony-mac" : "tony-pc", vmName: macOS ? "mac-1" : vm.name, holdsMemoryPerPlace: !macOS,
        vmMemoryGB: vm.vmSettings?.memoryGB, current: vm.workLimits!
    )
    if macOS {
        draft.chosen = draft.chosen.setting(\.tickets, to: 2, ticketsOnly: true).setting(\.githubJobs, to: 0).setting(\.keptForGithub, to: 0)
    }
    if let atOnce { draft.chosen = draft.chosen.setting(\.places, to: atOnce) }
    if let refused {
        draft.chosen.keptForGithub = 3
        draft.phase = .refused(refused)
    }
    return InfrastructureWorkLimitsSheet(draft: draft, edit: { _ in }, submit: {}, cancel: {})
        .background(DesignTokens.Surface.window.color)
}

/// Add a VM… on the fixture's tony-pc, as it opens, named, or with a name its machine has; or on a Mac, whose VM takes
/// tickets only.
@MainActor
func infrastructureNewVMSheet(name: String, macOS: Bool = false) -> some View {
    let hosts = galleryInfrastructurePage().hosts.hosts
    var machine = hosts.first { $0.isMachine }!
    if macOS, case let .open(_, limits, suggested, work)? = machine.newVM {
        machine.name = "tony-mac"
        let tickets = work.setting(\.tickets, to: 2, ticketsOnly: true).setting(\.githubJobs, to: 0).setting(\.keptForGithub, to: 0)
        machine.newVM = .open(system: "macos", limits: limits, suggested: suggested, workLimits: tickets)
    }
    var draft = InfrastructureNewVMDraft(machine: machine, takenNames: ["symphony-host"])!
    draft.name = name
    return InfrastructureNewVMSheet(draft: draft, edit: { _ in }, submit: {}, cancel: {})
        .environment(\.offscreenSnapshot, true)
        .background(DesignTokens.Surface.window.color)
}

/// The fixture's page with a VM its machine makes, or could not.
@MainActor
func infrastructureMakingPage(failed: String? = nil) -> InfrastructurePage {
    let page = galleryInfrastructurePage()
    var hosts = page.hosts
    let machine = hosts.hosts.first { $0.isMachine }!
    hosts.hosts.append(InfrastructureHost(
        id: "hst_web", name: "web", accountID: machine.accountID, createdBy: "person", machineID: machine.id,
        status: failed == nil ? InfrastructurePage.makingVM : InfrastructurePage.makingFailed,
        vmSettings: InfrastructureVMSettings(cpuCores: 4, memoryGB: 4, diskGB: 100), stepFailed: failed
    ))
    return InfrastructurePage(providers: page.providers, hosts: hosts, now: infrastructureNow)
}

/// The page with three host VMs, the one for sites started and serving one.
@MainActor
func infrastructureSitesPage() -> InfrastructurePage {
    let page = galleryInfrastructurePage("infrastructure-vms")
    var hosts = page.hosts
    let sites = hosts.hosts.firstIndex { $0.name == "web" }!
    let running = hosts.hosts.first { $0.name == "symphony-host" }!
    (hosts.hosts[sites].name, hosts.hosts[sites].status, hosts.hosts[sites].isStopped) = ("sites-1", nil, false)
    (hosts.hosts[sites].lastReportedAt, hosts.hosts[sites].recreate, hosts.hosts[sites].stop) = (running.lastReportedAt, running.recreate, running.stop)
    hosts.hosts[sites].repositories = ["mayor-profile"]
    hosts.hosts[sites].sites = [InfrastructureSite(name: "mayor-profile production", memoryMB: 2432, dataBytes: 50_331_648)]
    return InfrastructurePage(providers: page.providers, hosts: hosts, now: infrastructureNow)
}

/// The page with a Mac's VM whose desktop a QA pass has, an end-to-end test and a GitHub job waiting.
@MainActor
func infrastructureDesktopPage() -> InfrastructurePage {
    let page = galleryInfrastructurePage()
    var hosts = page.hosts
    let vm = hosts.hosts.firstIndex { $0.machineID != nil }!
    let machine = hosts.hosts.firstIndex { $0.id == hosts.hosts[vm].machineID }!
    hosts.hosts[machine].name = "tony-mac"
    hosts.hosts[vm].status = nil
    hosts.hosts[vm].desktop = InfrastructureDesktop(holder: "SY-61 QA", waiting: ["SY-62 end-to-end test", "macos checks (app)"])
    return InfrastructurePage(providers: page.providers, hosts: hosts, now: infrastructureNow)
}

/// The page with a machine whose agent is not heard while two of its VMs report, or with nothing on it heard.
@MainActor
func infrastructureSilentMachinePage(reportingVMs: [String]) -> InfrastructurePage {
    let page = galleryInfrastructurePage("infrastructure-vms")
    var hosts = page.hosts
    let machine = hosts.hosts.firstIndex { $0.isMachine }!
    hosts.hosts[machine].status = reportingVMs.isEmpty ? "Machine offline" : "Agent not reporting"
    hosts.hosts[machine].silence = InfrastructureHost.Silence(reportingVMs: reportingVMs)
    let machineID = hosts.hosts[machine].id
    let silentVMs = hosts.hosts.indices.filter { hosts.hosts[$0].machineID == machineID && !hosts.hosts[$0].isStopped && reportingVMs.isEmpty }
    for index in silentVMs {
        hosts.hosts[index].status = "Machine offline"
        hosts.hosts[index].silence = InfrastructureHost.Silence()
    }
    for index in silentVMs + [machine] { hosts.hosts[index].lastReportedAt = infrastructureNow.addingTimeInterval(-7_380) }
    return InfrastructurePage(providers: page.providers, hosts: hosts, now: page.now, runs: page.runs)
}

/// The hosts with names as long as one may be, one of them of a system not known yet.
@MainActor
func infrastructureLongNamesPage() -> InfrastructurePage {
    let page = galleryInfrastructurePage("infrastructure-vms")
    var hosts = page.hosts
    let names = [
        "tony-pc": "The Windows computer in the garage, left", "symphony-host": "Tickets and end-to-end tests of Symphony",
        "android": "Android builds and emulators, 12 GB only",
    ]
    for place in hosts.hosts.indices { hosts.hosts[place].name = names[hosts.hosts[place].name] ?? hosts.hosts[place].name }
    if let android = hosts.hosts.firstIndex(where: { $0.name == names["android"] }) { hosts.hosts[android].system = nil }
    let runs = page.runs.map { runs in
        InfrastructureRuns(running: runs.running.map { $0.on(vm: $0.vm.flatMap { names[$0] } ?? $0.vm) }, waiting: runs.waiting)
    }
    return InfrastructurePage(providers: page.providers, hosts: hosts, now: page.now, runs: runs)
}

private extension InfrastructureRuns.Run {
    /// The same run, in a VM of another name.
    func on(vm: String?) -> InfrastructureRuns.Run {
        InfrastructureRuns.Run(
            id: id, by: by, name: name, what: what, title: title, repository: repository, hostId: hostId, vm: vm, step: step, stepSeconds: stepSeconds,
            usualSeconds: usualSeconds, slow: slow, totalSeconds: totalSeconds, steps: steps, url: url, jobVm: jobVm, system: system
        )
    }
}

/// Rename… on one of the fixture's hosts: as it opens (its name shared with another VM or not), typed, or refused.
@MainActor
func infrastructureRenameSheet(_ hostID: String = "hst_01M8X7C", name: String? = nil, refused: String? = nil) -> some View {
    let hosts = galleryInfrastructurePage("infrastructure-vms").hosts
    var draft = InfrastructureRenameDraft(hostID: hostID, current: hosts.label(of: hosts.hosts.first { $0.id == hostID }!))
    if let name { draft.name = name }
    if let refused { draft.phase = .refused(refused) }
    return InfrastructureRenameSheet(draft: draft, edit: { _ in }, submit: {}, cancel: {})
        .background(DesignTokens.Surface.window.color)
}

/// The fixture's page with its machine as this Mac (Symphony's own, `created_by` `symphony`), or another Mac, whose agent
/// runs GitHub's macOS jobs in job VMs and says where its network fence stands.
@MainActor
func infrastructureFencePage(_ fence: InfrastructureJobVMFence, thisMac: Bool = true) -> InfrastructurePage {
    let page = galleryInfrastructurePage()
    var hosts = page.hosts
    let machine = hosts.hosts.firstIndex { $0.isMachine }!
    hosts.hosts[machine].name = thisMac ? "tony-mac" : "lab-mac"
    hosts.hosts[machine].createdBy = thisMac ? "symphony" : "person"
    hosts.hosts[machine].jobVMFence = fence
    return InfrastructurePage(providers: page.providers, hosts: hosts, now: infrastructureNow)
}

/// This Mac with its fence installed and no job VM it can make, as the engine says it in the words of the Mac's own agent
/// (`HostVm.no_macos_job_prefix/0`): two macOS VMs run on it already.
@MainActor
func infrastructureNoMacOSJobPage() -> InfrastructurePage {
    let page = infrastructureFencePage(InfrastructureJobVMFence(state: .installed, version: "0.26.0", sha256: galleryFenceDigest))
    var hosts = page.hosts
    let machine = hosts.hosts.firstIndex { $0.isMachine }!
    hosts.hosts[machine].status = "Takes no macOS job: This Mac already runs two macOS VMs."
    return InfrastructurePage(providers: page.providers, hosts: hosts, now: page.now)
}

/// The fence's states as the fixture's Mac reports them.
let galleryFenceSource = "/Users/tony/Library/Application Support/Symphony/machine-agent/vm/softnet/0.26.0/softnet"
let galleryFenceDigest = "2ea5572268f814317bc3944d1352032f1f4dafe00bfe453eefc64e9dc32627a3"
let galleryFenceReady = InfrastructureJobVMFence(state: .readyToInstall, source: galleryFenceSource, version: "0.26.0", sha256: galleryFenceDigest)

/// Job VM… on this Mac: as it opens with the engine's defaults, changed, or refused.
@MainActor
func infrastructureJobVMSheet(changed: Bool = false, refused: String? = nil) -> some View {
    let machine = infrastructureFencePage(InfrastructureJobVMFence(state: .installed, version: "0.26.0", sha256: galleryFenceDigest))
        .hosts.hosts.first { $0.isMachine }!
    var draft = InfrastructureJobVMDraft(machine: machine)
    if changed { draft.chosen = draft.chosen.setting(memoryGB: 8) }
    if changed { draft.chosen.slots = 2 }
    if let refused { draft.phase = .refused(refused) }
    return InfrastructureJobVMSheet(draft: draft, edit: { _ in }, submit: {}, cancel: {})
        .background(DesignTokens.Surface.window.color)
}

/// Owned with `change` made to the Mac of the `infrastructure-vms` fixture, its ticket's run a QA pass to watch when `watched`.
@MainActor
func infrastructureMacPage(watched: Bool = false, _ change: (inout InfrastructureHost) -> Void = { _ in }) -> InfrastructurePage {
    let page = galleryInfrastructurePage("infrastructure-vms")
    var hosts = page.hosts
    let mac = hosts.hosts.firstIndex { $0.macosVMs != nil }!
    change(&hosts.hosts[mac])
    let runs = page.runs.map { runs in
        InfrastructureRuns(
            running: runs.running.map { run in
                guard watched, run.hostId == hosts.hosts[mac].id, let ticket = run.issueId else { return run }
                return InfrastructureRuns.Run(
                    id: "SY-64-qa-1", by: run.by, name: run.name, what: "QA", title: run.title, repository: run.repository, hostId: run.hostId,
                    vm: run.vm, step: "QA", stepSeconds: run.stepSeconds, usualSeconds: nil, slow: false, totalSeconds: run.totalSeconds, steps: run.steps,
                    issueId: ticket, system: run.system
                )
            },
            waiting: runs.waiting
        )
    }
    return InfrastructurePage(providers: page.providers, hosts: hosts, now: page.now, runs: runs)
}

/// Its story, taller than a window: every row is in the picture.
let infrastructureMacVMsChanging = "infrastructure-page-mac-vms-changing"

/// The Mac's VMs in every state but on, one with a size of its own, one that did not start and one that could not be deleted,
/// while the Mac makes a copy of its image; and a host VM being deleted, and one whose deletion failed.
@MainActor
func infrastructureMacVMsChangingPage() -> InfrastructurePage {
    let ticketVM = { (ticket: String, title: String, state: InfrastructureMacVM.State, failed: String?) in
        InfrastructureMacVM(
            name: "symphony-ticket-\(ticket)", kind: .ticket, key: "symphony-\(ticket)", state: state, since: infrastructureNow, cpu: 6, memoryMb: 8_192,
            failed: failed, repository: "symphony", ticket: InfrastructureMacVM.Ticket(issueId: ticket, identifier: ticket, title: title),
            delete: InfrastructureErasure(holds: "unknown", title: "Delete \(ticket)'s VM on studio-mac?", message: "", digest: "d")
        )
    }
    var larger = ticketVM("SY-70", "Attach files to tickets", .off, nil)
    (larger.cpu, larger.memoryMb) = (8, 12_288)
    let page = infrastructureMacPage { mac in
        mac.macosVMs = [
            ticketVM("SY-66", "A run's steps beside their usual time", .making, nil), ticketVM("SY-68", "Sort the queue by age", .starting, nil), larger,
            ticketVM("SY-71", "Watch a VM's screen while a run uses it, in its own window beside the page", .deleting, nil),
            ticketVM("SY-73", "Keep a stopped run's workspace", .off, "The VM did not start: it has no address after 5 minutes."),
            ticketVM("SY-74", "Rename a host", .deleting, "The VM could not be deleted: its disk is in use."),
            InfrastructureMacVM(
                name: "symphony-job-symphony", kind: .job, key: "symphony", state: .starting, cpu: 8, memoryMb: 6_144, repository: "symphony",
                deleteRefusal: "A GitHub runner waits in it for its job: delete it once it ended."
            ),
        ]
        mac.macosImage?.copy = InfrastructureMacImage.Copy(state: "making")
    }
    var hosts = page.hosts.hosts.filter { $0.system == .macos }
    hosts[1].status = InfrastructurePage.deleteFailed
    hosts[1].stepFailed = "The VM could not be deleted: its disk is in use."
    var second = hosts[1]
    (second.id, second.name, second.status, second.stepFailed) = ("hst_01M8X8G", "macos-2", InfrastructurePage.deletingVM, nil)
    return InfrastructurePage(providers: page.providers, hosts: InfrastructureHosts(hosts: hosts + [second]), now: page.now, runs: page.runs)
}

/// The Mac once its first VM was deleted, with nothing on it, and its image's copy failed.
@MainActor
func infrastructureFirstVMDeletedPage() -> InfrastructurePage {
    let page = infrastructureMacPage { mac in
        mac.firstVMDeleted = true
        mac.macosVMs = []
        mac.macosImage?.copy = InfrastructureMacImage.Copy(state: "failed", failed: "The image could not be fetched: 503 Service Unavailable")
    }
    let hosts = InfrastructureHosts(hosts: page.hosts.hosts.filter { $0.machineID == nil || $0.system != .macos })
    return InfrastructurePage(providers: page.providers, hosts: hosts, now: page.now, runs: page.runs)
}

/// The Mac while its agent is older than its VMs' rows: Job VM… is in its machine's More.
@MainActor
func infrastructureOlderAgentPage() -> InfrastructurePage {
    infrastructureMacPage { mac in
        (mac.macosVMs, mac.macosImage) = (nil, nil)
        mac.jobVMFence = InfrastructureJobVMFence(state: .installed, version: "0.26.0", sha256: galleryFenceDigest)
    }
}

/// Edit… on the Mac's Ticket VMs, as it opens, or refused for the memory chosen.
@MainActor
func infrastructureTicketVMSheet(memoryGB: Int? = nil, refused: String? = nil) -> some View {
    var draft = InfrastructureTicketVMDraft(machine: infrastructureMacPage().hosts.hosts.first { $0.macosVMs != nil }!)!
    if let memoryGB { draft.chosen = draft.chosen.setting(memoryGB: memoryGB) }
    if let refused { draft.phase = .refused(refused, .memory) }
    return InfrastructureTicketVMSheet(draft: draft, edit: { _ in }, submit: {}, cancel: {})
        .background(DesignTokens.Surface.window.color)
}

/// A host VM's More, open on Delete…, and one where it is off.
@MainActor
func infrastructureVMMore() -> some View {
    let more = { (highlighted: Int, refusal: String?) in
        VStack(alignment: .trailing, spacing: DesignTokens.Menu.gap) {
            MenuControlFace(.menu(title: InfrastructurePage.moreTitle, glyph: "ellipsis"), state: .rest, open: true, reduceMotion: false).fixedSize()
            MenuList(
                items: [
                    MenuItem(InfrastructurePage.renameTitle) {}, MenuItem(InfrastructurePage.vmSettingsTitle) {},
                    MenuItem(InfrastructurePage.workLimitsTitle) {}, .separator,
                    MenuItem(InfrastructurePage.replaceHostTitle, destructive: true) {},
                    MenuItem(InfrastructurePage.recreateHostTitle, destructive: true) {},
                    MenuItem(InfrastructurePage.deleteTitle, destructive: true, disabledReason: refusal) {},
                ],
                highlighted: highlighted
            )
        }
    }
    return HStack(alignment: .top, spacing: DesignTokens.Space.s6) {
        more(6, nil)
        more(0, "symphony-host has a run on it: delete it once the run ended.")
    }
    .padding(DesignTokens.Space.s6)
    .background(DesignTokens.Surface.window.color)
}

/// What the system's confirmation of Delete… holds: for a host VM, for a ticket's VM, and for one with nothing to add.
@MainActor
func infrastructureDeleteConfirmations() -> some View {
    let vm = galleryInfrastructurePage("infrastructure-vms").hosts.hosts.first { $0.name == "web" }!.delete!
    let ticket = InfrastructureErasure(
        holds: "unknown", title: "Delete SY-64's VM on studio-mac?", message: "What SY-64 did in it and never pushed is deleted with it.", digest: "8f0c")
    let job = InfrastructureErasure(holds: "unknown", title: "Delete symphony's job VM on studio-mac?", message: "", digest: "9a1b")
    return HStack(alignment: .top, spacing: DesignTokens.Space.s5) {
        ForEach([vm, ticket, job], id: \.digest) { erasure in
            VStack(alignment: .leading, spacing: DesignTokens.Space.s3) {
                Text(erasure.title).textStyle(.sentence)
                if !erasure.message.isEmpty { Text(erasure.message).textStyle(.body) }
                HStack(spacing: DesignTokens.Space.s2) {
                    Spacer()
                    Button("Cancel") {}.directorButton(.quiet)
                    Button(InfrastructurePage.deleteAction) {}.directorButton(.destructiveFilled)
                }
            }
            .foregroundStyle(DesignTokens.TextColor.primary.color)
            .padding(DesignTokens.Space.s5)
            .frame(width: 320, alignment: .leading)
        }
    }
    .padding(DesignTokens.Space.s6)
    .background(DesignTokens.Surface.window.color)
}

/// This Mac's machine's More, open: Rename…, Install the network fence… while its fetched fence waits, and Job VM….
@MainActor
func infrastructureMachineMore(fenceReady: Bool = true) -> some View {
    var items = [MenuItem(InfrastructurePage.renameTitle) {}]
    if fenceReady { items.append(MenuItem(InfrastructureFenceInstall.title) {}) }
    items.append(MenuItem(InfrastructurePage.jobVMTitle) {})
    return VStack(alignment: .trailing, spacing: DesignTokens.Menu.gap) {
        MenuControlFace(.menu(title: InfrastructurePage.moreTitle, glyph: "ellipsis"), state: .rest, open: true, reduceMotion: false).fixedSize()
        MenuList(items: items, highlighted: 0)
    }
    .padding(DesignTokens.Space.s6)
    .background(DesignTokens.Surface.window.color)
}

/// The VMs' runs with a GitHub job this Mac runs in the job VM of its repository.
@MainActor
func infrastructureJobVMRunsPage() -> InfrastructurePage {
    let page = infrastructureFencePage(InfrastructureJobVMFence(state: .installed, version: "0.26.0", sha256: galleryFenceDigest))
    let vms = galleryInfrastructurePage("infrastructure-vms")
    let mac = page.hosts.hosts.first { $0.isMachine }!
    let seconds = 252
    let job = InfrastructureRuns.Run(
        id: "job-9002", by: "github", name: "macos checks", what: "Job", title: "main", repository: "symphony", hostId: mac.id,
        vm: "symphony-job-symphony", step: "app tests", stepSeconds: seconds, usualSeconds: 300, slow: false, totalSeconds: seconds,
        steps: [InfrastructureRuns.Step(title: "app tests", seconds: seconds, usualSeconds: 300, state: .now)],
        url: "https://github.com/tonypine/symphony/actions/runs/2/job/9002", jobVm: true
    )
    let runs = vms.runs ?? InfrastructureRuns(running: [], waiting: [])
    return InfrastructurePage(
        providers: vms.providers, hosts: InfrastructureHosts(hosts: vms.hosts.hosts + [mac]), now: vms.now,
        runs: InfrastructureRuns(running: runs.running + [job], waiting: runs.waiting)
    )
}

/// The page in a window `window` pt wide, beside the sidebar and the Settings section list, drawn unscrolled at its
/// whole height.
@MainActor
func infrastructureScreen(
    _ page: InfrastructurePage, selection: String? = nil, notice: InfrastructureNotice? = nil, tab: InfrastructurePage.Tab = .machines,
    runFilter: InfrastructureRuns.Filter = .all, openRun: String? = nil, window: CGFloat
) -> some View {
    InfrastructurePageView(
        page: page, selection: selection, notice: notice, actions: .none, scrolls: false, tab: tab, runFilter: runFilter, openRun: openRun
    )
        .inPageContainer()
        .environment(\.offscreenSnapshot, true)
        .frame(width: window - DesignTokens.Layout.sidebarWidth, alignment: .top)
        .fixedSize(horizontal: false, vertical: true)
        .background(DesignTokens.Surface.window.color)
}

/// Owned with `status` on its Mac's VM, and why the step failed.
@MainActor
private func infrastructureVMStatusPage(_ status: String, why: String? = nil) -> InfrastructurePage {
    let page = galleryInfrastructurePage("infrastructure-vms")
    var hosts = page.hosts.hosts
    if let vm = hosts.firstIndex(where: { $0.machineID != nil && $0.system == .macos }) ?? hosts.firstIndex(where: { $0.machineID != nil }) {
        hosts[vm].status = status
        hosts[vm].stepFailed = why
    }
    return InfrastructurePage(providers: page.providers, hosts: InfrastructureHosts(hosts: hosts), now: page.now)
}

/// A Mac with its tickets VM and a second VM whose limits have it take no work, as the engine says it of one that took
/// GitHub jobs alone before the Mac ran them in a job VM (`HostVm.no_work_status/0`): its row says what to do.
@MainActor
func infrastructureTakesNoWorkPage() -> InfrastructurePage {
    let page = galleryInfrastructurePage("infrastructure-vms")
    var hosts = page.hosts.hosts
    let machine = hosts.firstIndex { $0.isMachine }!
    let second = hosts.firstIndex { $0.name == "android" }!
    hosts[machine].name = "tony-mac"
    hosts[second].name = "mac-2"
    hosts[second].status = "Takes no work: Stop it so this Mac can make a job VM."
    hosts[second].workLimits?.places = 0
    hosts[second].workLimits?.tickets = 0
    hosts[second].workLimits?.githubJobs = 0
    hosts[second].workLimits?.keptForGithub = 0
    hosts.removeAll { $0.name == "web" }
    // Nothing runs on a VM that takes no work.
    let idle = hosts[second].id
    let runs = page.runs.map { InfrastructureRuns(running: $0.running.filter { $0.hostId != idle }, waiting: $0.waiting) }
    return InfrastructurePage(providers: page.providers, hosts: InfrastructureHosts(hosts: hosts), now: page.now, runs: runs)
}

/// The add sheet for `kind`, on the provider `provider`, in `phase`, its credential fields filled.
@MainActor
func infrastructureAddSheet(_ kind: InfrastructureKind, provider: String, phase: InfrastructureAddDraft.Phase = .editing) -> some View {
    var draft = InfrastructureAddDraft(kind: kind, choices: galleryInfrastructurePage().addChoices(kind))
    draft.pick(provider)
    if phase != .editing {
        draft.values = Dictionary(uniqueKeysWithValues: draft.fields.map { ($0.name, "pasted-key") })
    }
    draft.phase = phase
    return InfrastructureAddSheet(draft: draft, edit: { _ in }, submit: {}, cancel: {})
        .background(DesignTokens.Surface.window.color)
}

/// The page's states, by name: a healthy account with a host reporting and one with no heartbeat, the account whose
/// check was refused, Owned with its machine, the domain account, a Remove refused, and the empty pool.
@MainActor
let infrastructureStates: [(name: String, page: InfrastructurePage, selection: String?, notice: InfrastructureNotice?)] = [
    ("infrastructure-page-healthy", galleryInfrastructurePage(), "pac_01M8X6A", nil),
    ("infrastructure-page-check-refused", galleryInfrastructurePage(), "pac_01M8X6C", nil),
    ("infrastructure-page-owned", galleryInfrastructurePage(), "pac_owned", nil),
    ("infrastructure-page-owned-vms", galleryInfrastructurePage("infrastructure-vms"), "pac_owned", nil),
    ("infrastructure-page-mac-vms-none", infrastructureMacPage { $0.macosVMs = [] }, "pac_owned", nil),
    ("infrastructure-page-mac-vms-on", infrastructureMacPage(watched: true), "pac_owned", nil),
    (infrastructureMacVMsChanging, infrastructureMacVMsChangingPage(), "pac_owned", nil),
    ("infrastructure-page-mac-first-vm-deleted", infrastructureFirstVMDeletedPage(), "pac_owned", nil),
    ("infrastructure-page-mac-older-agent", infrastructureOlderAgentPage(), "pac_owned", nil),
    ("infrastructure-page-agent-not-reporting", infrastructureSilentMachinePage(reportingVMs: ["android", "symphony-host"]), "pac_owned", nil),
    ("infrastructure-page-machine-offline", infrastructureSilentMachinePage(reportingVMs: []), "pac_owned", nil),
    ("infrastructure-page-long-names", infrastructureLongNamesPage(), "pac_owned", nil),
    ("infrastructure-page-sites-vm", infrastructureSitesPage(), "pac_owned", nil),
    ("infrastructure-page-desktop", infrastructureDesktopPage(), "pac_owned", nil),
    ("infrastructure-page-making-vm", infrastructureMakingPage(), "pac_owned", nil),
    ("infrastructure-page-making-vm-failed", infrastructureMakingPage(failed: "the disk is full"), "pac_owned", nil),
    (
        "infrastructure-page-xcode-missing",
        infrastructureVMStatusPage(
            InfrastructurePage.recreateFailed,
            why: "Xcode_26.6_Apple_silicon.xip is not in ~/Library/Application Support/Symphony/images: download it from developer.apple.com/download/all"),
        "pac_owned", nil
    ),
    ("infrastructure-page-checking-vm", infrastructureVMStatusPage("Checking VM"), "pac_owned", nil),
    ("infrastructure-page-check-failed", infrastructureVMStatusPage("Check failed: An app can't be opened, clicked and pictured"), "pac_owned", nil),
    ("infrastructure-page-replacing", infrastructureVMStatusPage("Replacing: 2 runs or jobs left"), "pac_owned", nil),
    ("infrastructure-page-replacing-copy", infrastructureVMStatusPage("Replacing: copying"), "pac_owned", nil),
    ("infrastructure-page-replace-stopped", infrastructureVMStatusPage("Replace stopped: A site or its data is on it. Move it first."), "pac_owned", nil),
    ("infrastructure-page-takes-no-work", infrastructureTakesNoWorkPage(), "pac_owned", nil),
    ("infrastructure-page-no-macos-job", infrastructureNoMacOSJobPage(), "pac_owned", nil),
    ("infrastructure-page-fence-ready", infrastructureFencePage(galleryFenceReady), "pac_owned", nil),
    (
        "infrastructure-page-fence-fetching",
        infrastructureFencePage(InfrastructureJobVMFence(state: .fetching, version: "0.26.0", sha256: galleryFenceDigest)), "pac_owned", nil
    ),
    (
        "infrastructure-page-fence-failed",
        infrastructureFencePage(InfrastructureJobVMFence(
            state: .failed, version: "0.26.0", sha256: galleryFenceDigest,
            problem: "This Mac could not fetch the network fence for job VMs, and tries again at 06:25: downloading softnet 0.26.0 for darwin-arm64: GET https://github.com/openai/softnet/releases/download/0.26.0/softnet.tar.gz: 503 Service Unavailable"
        )), "pac_owned", nil
    ),
    (
        "infrastructure-page-fence-installed",
        infrastructureFencePage(InfrastructureJobVMFence(state: .installed, version: "0.26.0", sha256: galleryFenceDigest)), "pac_owned", nil
    ),
    ("infrastructure-page-fence-other-mac", infrastructureFencePage(galleryFenceReady, thisMac: false), "pac_owned", nil),
    (
        "infrastructure-page-fence-refused", infrastructureFencePage(galleryFenceReady), "pac_owned",
        InfrastructureNotice(accountID: "pac_owned", message: "Couldn't install the network fence: The copied fence is not the one the agent checked.")
    ),
    ("infrastructure-page-domain", galleryInfrastructurePage(), "dpa_01M8X6E", nil),
    (
        "infrastructure-page-remove-refused", galleryInfrastructurePage(), "pac_01M8X6A",
        InfrastructureNotice(accountID: "pac_01M8X6A", message: "br-se1-a, br-se1-b still use this account.")
    ),
    ("infrastructure-page-empty", galleryInfrastructurePage("infrastructure-empty"), nil, nil),
]

/// The Runs tab (R8): every run, Symphony's only, GitHub's only, nothing running, and one run's page; and the
/// Machines tab beside it.
@MainActor
let infrastructureRunsStates: [(name: String, page: InfrastructurePage, tab: InfrastructurePage.Tab, filter: InfrastructureRuns.Filter, run: String?)] = [
    ("infrastructure-runs", galleryInfrastructurePage("infrastructure-vms"), .runs, .all, nil),
    ("infrastructure-runs-long-names", infrastructureLongNamesPage(), .runs, .all, nil),
    ("infrastructure-runs-symphony", galleryInfrastructurePage("infrastructure-vms"), .runs, .symphony, nil),
    ("infrastructure-runs-github", galleryInfrastructurePage("infrastructure-vms"), .runs, .github, nil),
    ("infrastructure-runs-none", infrastructureRunsNonePage(), .runs, .all, nil),
    ("infrastructure-runs-page", galleryInfrastructurePage("infrastructure-vms"), .runs, .all, "SY-61-qa-1"),
    ("infrastructure-runs-page-coding", galleryInfrastructurePage("infrastructure-vms"), .runs, .all, "SY-58-coding-2"),
    ("infrastructure-runs-machines", galleryInfrastructurePage("infrastructure-vms"), .machines, .all, nil),
    ("infrastructure-runs-takes-no-work", infrastructureTakesNoWorkPage(), .runs, .all, nil),
    ("infrastructure-runs-job-vm", infrastructureJobVMRunsPage(), .runs, .github, nil),
    ("infrastructure-runs-page-job-vm", infrastructureJobVMRunsPage(), .runs, .all, "job-9002"),
]

/// The VMs with nothing running and nothing waiting.
@MainActor
private func infrastructureRunsNonePage() -> InfrastructurePage {
    let page = galleryInfrastructurePage("infrastructure-vms")
    return InfrastructurePage(providers: page.providers, hosts: page.hosts, now: page.now, runs: InfrastructureRuns(running: [], waiting: []))
}
