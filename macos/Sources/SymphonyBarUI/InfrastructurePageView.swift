import SwiftUI
import SymphonyBarCore

// Settings › Infrastructure (SY-8), as the prototype draws it (`docs/design/prototypes/repos-infrastructure`, Page =
// Settings): the Hosts and Domains lists of List cards with their Add… under each, and beside them the picked
// account: its name over its provider, its check as a Situation line and Remove…, then its Access group (the credential
// fields, the default region, the last check with Check again), its hosts (Owned: Machines, with Add a machine…) or
// its zones, each block drawn only when it has content. The sheets: add a host or a domain provider, and Add a
// machine…. Built from the shared List card, Settings group and row, Button, Text field and Pop-up.

/// What the page asks of whoever holds it.
public struct InfrastructurePageActions {
    public var select: (String) -> Void
    public var add: (InfrastructureKind) -> Void
    public var check: (String, InfrastructureKind) -> Void
    public var remove: (String, InfrastructureKind) -> Void
    public var addMachine: () -> Void
    /// Restart and Recreate on a machine's host VM, by the host's id.
    public var restartHost: (String) -> Void
    public var recreateHost: (String, _ confirmed: String) -> Void
    /// Replace… on a host VM, with the digest of what its confirmation showed.
    public var replaceHost: (String, _ confirmed: String) -> Void
    /// Stop on a host VM, with the digest of what its confirmation showed (nil when nothing goes offline), and Start on one
    /// that is stopped.
    public var stopHost: (String, _ confirmed: String?) -> Void
    public var startHost: (String) -> Void
    /// VM settings… on a host VM, or on a machine before its first is made, by its id.
    public var vmSettings: (String) -> Void
    /// Limits… on a host VM, by its id.
    public var workLimits: (String) -> Void
    /// Add a VM… on a machine, by its id.
    public var addVM: (String) -> Void
    /// Set… or Replace… beside the run image's pull credential.
    public var setPullCredential: () -> Void
    /// Edit… on a Mac's CI jobs VM or Job VM… in its machine's More, and Install the network fence… on this Mac's, by the machine's id.
    public var jobVM: (String) -> Void = { _ in }
    public var installFence: (String) -> Void = { _ in }
    /// Edit… on a Mac's Ticket VMs, by the machine's id.
    public var ticketVM: (String) -> Void = { _ in }
    /// Delete… on a host VM, by its id, and on a VM a Mac made, each with the digest of what its confirmation showed.
    public var deleteHost: (String, _ confirmed: String) -> Void = { _, _ in }
    public var deleteMacVM: (InfrastructurePage.MacVMRow, _ confirmed: String) -> Void = { _, _ in }
    /// Rename… on a machine or a host VM, by its id.
    public var rename: (String) -> Void = { _ in }
    /// The tab picked, and the Runs tab's filter.
    public var selectTab: (InfrastructurePage.Tab) -> Void = { _ in }
    public var filterRuns: (InfrastructureRuns.Filter) -> Void = { _ in }
    /// What the Runs tab's controls do.
    public var runs = InfrastructureRunsActions()

    public init(
        select: @escaping (String) -> Void, add: @escaping (InfrastructureKind) -> Void,
        check: @escaping (String, InfrastructureKind) -> Void, remove: @escaping (String, InfrastructureKind) -> Void,
        addMachine: @escaping () -> Void, restartHost: @escaping (String) -> Void = { _ in },
        recreateHost: @escaping (String, _ confirmed: String) -> Void = { _, _ in },
        replaceHost: @escaping (String, _ confirmed: String) -> Void = { _, _ in },
        stopHost: @escaping (String, _ confirmed: String?) -> Void = { _, _ in }, startHost: @escaping (String) -> Void = { _ in },
        vmSettings: @escaping (String) -> Void = { _ in }, workLimits: @escaping (String) -> Void = { _ in },
        addVM: @escaping (String) -> Void = { _ in },
        setPullCredential: @escaping () -> Void = {}
    ) {
        self.select = select
        self.add = add
        self.check = check
        self.remove = remove
        self.addMachine = addMachine
        self.restartHost = restartHost
        self.recreateHost = recreateHost
        self.replaceHost = replaceHost
        self.stopHost = stopHost
        self.startHost = startHost
        self.vmSettings = vmSettings
        self.workLimits = workLimits
        self.addVM = addVM
        self.setPullCredential = setPullCredential
    }

    /// Actions that do nothing, for a still picture.
    public static var none: InfrastructurePageActions {
        InfrastructurePageActions(select: { _ in }, add: { _ in }, check: { _, _ in }, remove: { _, _ in }, addMachine: {})
    }
}

/// The page: the two lists and the picked account, each scrolling on its own.
public struct InfrastructurePageView: View {
    let page: InfrastructurePage
    let selection: String?
    /// The account a Check again or Remove is on its way for.
    let acting: String?
    /// The host VM a Restart or Recreate is on its way for.
    let actingHost: String?
    /// The engine's refusal of the last Check again or Remove.
    let notice: InfrastructureNotice?
    let actions: InfrastructurePageActions
    /// Where the run image's pull credential stands; nil draws no Run image group (a Symphony older than it).
    let pullCredential: PullCredentialState?
    /// Where hosts enrol: Symphony's public address, drawn under the hosts; nil draws no row.
    let enrolAddress: String?
    /// Snapshots draw both columns unscrolled, at their whole height: a picture renderer draws a scroll view empty.
    let scrolls: Bool
    let tab: InfrastructurePage.Tab
    let runFilter: InfrastructureRuns.Filter
    let openRun: String?

    public init(
        page: InfrastructurePage, selection: String?, acting: String? = nil, actingHost: String? = nil, notice: InfrastructureNotice? = nil,
        actions: InfrastructurePageActions, pullCredential: PullCredentialState? = nil, enrolAddress: String? = nil, scrolls: Bool = true,
        tab: InfrastructurePage.Tab = .machines, runFilter: InfrastructureRuns.Filter = .all, openRun: String? = nil
    ) {
        self.tab = tab
        self.runFilter = runFilter
        self.openRun = openRun
        self.page = page
        self.pullCredential = pullCredential
        self.enrolAddress = enrolAddress
        self.selection = selection
        self.acting = acting
        self.actingHost = actingHost
        self.notice = notice
        self.actions = actions
        self.scrolls = scrolls
    }

    public var body: some View {
        if let runs = page.runs {
            VStack(alignment: .leading, spacing: DesignTokens.Space.s4) {
                tabBar
                if tab == .runs {
                    column {
                        InfrastructureRunsView(page: page, runs: runs.filtered(runFilter), openRun: openRun, actions: actions.runs, ticking: scrolls)
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                } else {
                    machines
                }
            }
            .padding(.top, DesignTokens.ReposPage.top)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else {
            machines.padding(.top, DesignTokens.ReposPage.top)
        }
    }

    /// Runs or Machines, and on the Runs tab which runs it shows.
    private var tabBar: some View {
        HStack(spacing: DesignTokens.Space.s3) {
            SegmentedControl(
                SettingsSection.infrastructure.title,
                selection: Binding(get: { tab }, set: actions.selectTab),
                segments: InfrastructurePage.Tab.allCases.map { Segment($0, $0.title) }
            )
            .fixedSize()
            .qaName("infrastructure-tab")
            Spacer(minLength: 0)
            if tab == .runs, openRun == nil {
                SegmentedControl(
                    InfrastructureRuns.tabTitle,
                    selection: Binding(get: { runFilter }, set: actions.filterRuns),
                    segments: InfrastructureRuns.Filter.allCases.map { Segment($0, $0.title) }
                )
                .fixedSize()
                .qaName("infrastructure-runs-filter")
            }
        }
    }

    private var machines: some View {
        let tokens = DesignTokens.ReposPage.self
        return HStack(alignment: .top, spacing: tokens.columnGap) {
            column { lists }
                .frame(width: tokens.listWidth)
            column {
                if let detail = page.detail(selection) {
                    InfrastructureDetailView(
                        detail: detail, acting: acting == detail.id, now: page.now, ticking: scrolls, actingHost: actingHost,
                        notice: notice.flatMap { $0.accountID == detail.id ? $0.message : nil }, actions: actions
                    )
                    .frame(maxWidth: tokens.contentMaxWidth, alignment: .leading)
                    .id(detail.id)
                }
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder
    private func column<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        let padded = content().padding(.bottom, DesignTokens.ReposPage.bottom)
        if scrolls {
            ScrollView { padded.frame(maxWidth: .infinity, alignment: .topLeading) }
                .scrollClipDisabled()
        } else {
            padded
        }
    }

    private var lists: some View {
        VStack(alignment: .leading, spacing: DesignTokens.ProvidersPage.groupGap) {
            list(InfrastructurePage.hostsTitle, cards: page.hostCards, add: InfrastructurePage.addHostProviderTitle, kind: .host)
            if enrolAddress != nil {
                SettingsGroup { SymphonyAddressConsumerRow(SymphonyAddressBlock.hostsLabel, url: enrolAddress) }
            }
            list(InfrastructurePage.networksTitle, cards: page.networkCards, add: InfrastructurePage.addNetworkTitle, kind: .network)
            list(InfrastructurePage.domainsTitle, cards: page.domainCards, add: InfrastructurePage.addDomainProviderTitle, kind: .domain)
            if let pullCredential {
                runImage(pullCredential)
            }
        }
        .onMoveCommand { direction in
            let step = direction == .up ? -1 : direction == .down ? 1 : 0
            guard step != 0, let id = page.id(after: selection, step: step) else { return }
            actions.select(id)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(SettingsSection.infrastructure.title)
    }

    /// The run image's pull credential: set, not set or refused, never its value, with Set… or Replace….
    private func runImage(_ state: PullCredentialState) -> some View {
        VStack(alignment: .leading, spacing: ZoneTitle.gap) {
            ZoneTitle(InfrastructurePage.runImageTitle)
            SettingsGroup {
                SettingsRow(InfrastructurePage.pullCredentialLabel) {
                    HStack(spacing: DesignTokens.Space.s3) {
                        // A refused credential holds the runs that pull: it reads as a problem.
                        Text(InfrastructurePage.pullCredentialState(state))
                            .textStyle(.body)
                            .foregroundStyle(state == .refused ? DesignTokens.Status.problem.tint : DesignTokens.TextColor.secondary.color)
                        Button(state == .notSet ? InfrastructurePage.setTitle : InfrastructurePage.replaceTitle, action: actions.setPullCredential)
                            .directorButton(.quiet, size: DesignTokens.ReposPage.rowControl)
                            .fixedSize()
                            .qaName("infrastructure-pull-credential-set")
                    }
                }
            }
        }
    }

    /// A list's title, its cards when it has any, and its Add….
    private func list(_ title: String, cards: [InfrastructurePage.Card], add: String, kind: InfrastructureKind) -> some View {
        let tokens = DesignTokens.ReposPage.self
        let picked = page.selected(selection)?.id
        return VStack(alignment: .leading, spacing: ZoneTitle.gap) {
            ZoneTitle(title)
            VStack(alignment: .leading, spacing: tokens.addTop) {
                if !cards.isEmpty {
                    VStack(alignment: .leading, spacing: tokens.cardGap) {
                        ForEach(cards) { card in
                            ListCard(
                                ListCardContent(
                                    title: card.title, fact: card.fact, status: card.status, statusLine: card.statusLine, live: card.live
                                ),
                                selected: card.id == picked,
                                action: { actions.select(card.id) }
                            )
                            .qaName(QAElementNames.infrastructureCard(card.id), selected: card.id == picked)
                        }
                    }
                }
                Button(add) { actions.add(kind) }
                    .directorButton(.secondary, size: tokens.rowControl, glyph: "plus")
                    .fixedSize()
            }
        }
    }
}

/// The picked account: its head, then Access, then its hosts, machines or zones.
struct InfrastructureDetailView: View {
    let detail: InfrastructurePage.Detail
    let acting: Bool
    /// When the page was read, and whether its times go on from then.
    let now: Date
    let ticking: Bool
    /// The host VM an action is on its way for: its row shows the working mark.
    var actingHost: String? = nil
    let notice: String?
    let actions: InfrastructurePageActions
    @State private var confirmingRemove = false

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.ReposPage.sectionGap) {
            head
            if !detail.access.isEmpty || detail.lastCheck != nil {
                SettingsGroup(InfrastructurePage.accessTitle) {
                    ForEach(detail.access) { row in
                        SettingsRow(row.label, error: row.error) {
                            Text(row.value)
                                .textStyle(row.mono ? .mono : .body)
                                .foregroundStyle(DesignTokens.TextColor.secondary.color)
                                .textSelection(.enabled)
                        }
                    }
                    if let lastCheck = detail.lastCheck {
                        SettingsRow(InfrastructurePage.lastCheckLabel) {
                            HStack(spacing: DesignTokens.Space.s3) {
                                Text(lastCheck)
                                    .textStyle(.body)
                                    .foregroundStyle(DesignTokens.TextColor.secondary.color)
                                if acting {
                                    InfrastructureWorkingMark()
                                }
                                Button(InfrastructurePage.checkAgainTitle) { actions.check(detail.id, detail.kind) }
                                    .directorButton(.quiet, size: DesignTokens.ReposPage.rowControl)
                                    .fixedSize()
                            }
                        }
                    }
                }
            }
            if detail.owned {
                machines
            } else if !detail.hosts.isEmpty {
                SettingsGroup(InfrastructurePage.hostsTitle) {
                    hostLines
                }
            }
            if !detail.zones.isEmpty {
                SettingsGroup(InfrastructurePage.zonesTitle) {
                    ForEach(detail.zones, id: \.self) { zone in
                        SettingsLine {
                            Label(zone, systemImage: "globe")
                                .textStyle(.rowTitle)
                                .foregroundStyle(DesignTokens.TextColor.primary.color)
                        }
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(detail.name)
    }

    private var head: some View {
        VStack(alignment: .leading, spacing: DesignTokens.ReposPage.headGap) {
            Text(detail.provider)
                .textStyle(.secondary)
                .foregroundStyle(DesignTokens.TextColor.secondary.color)
                .qaPart("provider")
            HStack(alignment: .center, spacing: DesignTokens.Space.s3) {
                Text(detail.name)
                    .textStyle(.title)
                    .foregroundStyle(DesignTokens.TextColor.primary.color)
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                    .qaPart("name")
                Spacer(minLength: DesignTokens.Space.s2)
                if !detail.owned {
                    Button(InfrastructurePage.removeTitle) { confirmingRemove = true }
                        .directorButton(.destructive, size: DesignTokens.ReposPage.rowControl)
                        .fixedSize()
                        .accessibilityLabel("Remove \(detail.name)")
                        .qaPart("remove")
                        .confirmationDialog("Remove \(detail.name)?", isPresented: $confirmingRemove) {
                            Button("Remove", role: .destructive) { actions.remove(detail.id, detail.kind) }
                                .directorButton(.destructiveFilled)
                        }
                }
            }
            .frame(minHeight: DesignTokens.ReposPage.control.height)
            ProviderSituationLine(state: detail.state)
                .qaPart("situation")
            if let notice {
                FieldFootnote(footnote: .error(notice))
                    .textSelection(.enabled)
                    .qaPart("notice")
            }
        }
        .qaSection(QAElementNames.infrastructureHead)
    }

    /// Owned's machines, with Add a machine… beside their title; the card only when a machine enrolled.
    /// Each host with the sites live on it under it.
    private var hostLines: some View {
        ForEach(detail.hosts) { host in
            VStack(alignment: .leading, spacing: 0) {
                InfrastructureHostLine(host: host, acting: actingHost == host.id, actions: actions)
                if let failure = host.failure { InfrastructureFailureLine(hostID: host.id, why: failure, inVM: host.hostVM, hasIcon: host.label.system != nil) }
                if host.usage != nil || !host.usageWarnings.isEmpty {
                    InfrastructureUsageLines(name: host.id, usage: host.usage, warnings: host.usageWarnings) {
                        InfrastructureHostLead(inVM: host.hostVM, hasIcon: host.label.system != nil)
                    }
                    .underHostLine()
                }
                if let desktop = host.desktop {
                    InfrastructureHostDetailLine(glyph: "display", name: InfrastructurePage.desktopTitle, value: desktop, inVM: host.hostVM)
                        .qaName("infrastructure-desktop-" + QAElementNames.slug(host.id))
                }
                ForEach(host.sites) { site in
                    InfrastructureHostDetailLine(glyph: "globe", name: site.name, value: site.uses, inVM: host.hostVM)
                        .qaName("infrastructure-site-" + QAElementNames.slug(site.name))
                }
            }
            if let macVMs = host.macVMs {
                InfrastructureMacVMRows(host: host, macVMs: macVMs, now: now, ticking: ticking, acting: actingHost, actions: actions)
            }
        }
    }

    private var machines: some View {
        VStack(alignment: .leading, spacing: DesignTokens.SettingsRow.groupGap) {
            HStack {
                ZoneTitle(InfrastructurePage.machinesTitle)
                Spacer(minLength: 0)
                Button(InfrastructurePage.addMachineTitle, action: actions.addMachine)
                    .directorButton(.secondary, size: DesignTokens.ReposPage.rowControl, glyph: "plus")
                    .fixedSize()
                    .qaPart("add-machine")
            }
            if !detail.hosts.isEmpty {
                SettingsGroup {
                    hostLines
                }
            }
        }
    }
}

/// Why a host's last step, settings or check failed, under it: its whole text on hover when it is long.
struct InfrastructureFailureLine: View {
    let hostID: String
    let why: String
    let inVM: Bool
    /// The host's name has its system's icon before it.
    let hasIcon: Bool

    var body: some View {
        InfrastructureFailureText(why: why, inVM: inVM, hasIcon: hasIcon)
            .underHostLine()
            .qaName("infrastructure-failure-" + QAElementNames.slug(hostID))
    }
}

private extension View {
    /// Its place in the group right under a host's line, which ends with its own padding: as close under it as under a live
    /// VM's.
    func underHostLine() -> some View {
        padding(.horizontal, DesignTokens.SettingsRow.horizontalPadding)
            .padding(.bottom, DesignTokens.SettingsRow.verticalPadding)
            .padding(.top, DesignTokens.Space.s1 - DesignTokens.SettingsRow.verticalPadding)
    }
}

/// What a host has, under it: a site live on it, with the memory it is given and how much its data holds, or its
/// desktop, with whose turn it is.
struct InfrastructureHostDetailLine: View {
    let glyph: String
    let name: String
    let value: String
    let inVM: Bool

    var body: some View {
        SettingsLine {
            HStack(spacing: DesignTokens.Space.s3) {
                Image(systemName: glyph)
                    .foregroundStyle(DesignTokens.TextColor.secondary.color)
                    .accessibilityHidden(true)
                    .padding(.leading, DesignTokens.ProvidersPage.hostIndent(inVM: inVM))
                Text(name)
                    .foregroundStyle(DesignTokens.TextColor.primary.color)
                    .layoutPriority(1)
                Spacer(minLength: DesignTokens.Space.s2)
                Text(value)
                    .foregroundStyle(DesignTokens.TextColor.secondary.color)
            }
            .textStyle(.body)
            .lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }
}

/// A host on one line: its heartbeat dot (live while it reports), its name, what the machine is and the repositories
/// on it, then its price or when it enrolled, the engine's status, and its heartbeat or that it has none. A machine
/// shows the memory its host VMs have; each VM is drawn under it, indented, with its size, then Restart and Stop (confirmed
/// when something more than sandboxes goes offline), or Start once it is stopped, and More: VM settings…, Replace… (confirmed:
/// its tickets' work is saved and it is made again; off, with why, while a site is on it) and Recreate… (confirmed: its
/// sandboxes are lost, and what else the engine says lives on it), and Delete… (confirmed: the VM and its disk go).
struct InfrastructureHostLine: View {
    let host: InfrastructurePage.HostRow
    /// A Restart or Recreate is on its way for it.
    var acting = false
    var actions: InfrastructurePageActions = .none
    @State private var confirmingRecreate = false
    @State private var confirmingStop = false
    @State private var confirmingReplace = false
    @State private var confirmingDelete = false

    var body: some View {
        SettingsLine {
            HStack(spacing: DesignTokens.Space.s3) {
                if host.hostVM {
                    Image(systemName: "arrow.turn.down.right")
                        .foregroundStyle(DesignTokens.TextColor.secondary.color)
                        .accessibilityHidden(true)
                }
                StatusDot(host.dot, live: host.reporting)
                // Its machine is the row above it.
                HostLabelView(HostLabel(host.name, system: host.label.system), style: .rowTitle)
                    .layoutPriority(1)
                if let spec = host.spec {
                    // Whole, or cut to what a long name leaves, or not at all: a Text offered less than its "…" draws over
                    // its neighbours.
                    ViewThatFits(in: .horizontal) {
                        Text(spec)
                        Text(spec).frame(idealWidth: DesignTokens.ProvidersPage.hostSpecMinWidth, maxWidth: .infinity, alignment: .leading)
                        Color.clear.frame(width: 0, height: 0)
                    }
                    .textStyle(.body)
                    .foregroundStyle(DesignTokens.TextColor.primary.color)
                    .lineLimit(1)
                    .layoutPriority(0.5)
                }
                if let repositories = host.repositories {
                    Text(repositories)
                        .textStyle(.body)
                        .foregroundStyle(DesignTokens.TextColor.secondary.color)
                        .lineLimit(1)
                }
                Spacer(minLength: DesignTokens.Space.s2)
                // When the row is narrow, the trail's start (when it enrolled) gives way first, then what the machine is; its
                // status and heartbeat are always whole. The two halves read as one line: the rest sits right after the start.
                if !host.trailLead.isEmpty {
                    // Whole or not at all: a Text offered less than its "…" draws over its neighbours.
                    ViewThatFits(in: .horizontal) {
                        Text(host.trailLead)
                            .textStyle(.secondary)
                            .foregroundStyle(DesignTokens.TextColor.secondary.color)
                            .lineLimit(1)
                        Color.clear.frame(width: 0, height: 0)
                    }
                    .layoutPriority(-1)
                }
                Text(host.trailRest)
                    .textStyle(.secondary)
                    .foregroundStyle(DesignTokens.TextColor.secondary.color)
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.leading, host.trailLead.isEmpty ? 0 : -DesignTokens.Space.s3)
                if let settings = host.vmSettings {
                    Text(settings)
                        .textStyle(.secondary)
                        .foregroundStyle(DesignTokens.TextColor.secondary.color)
                        .lineLimit(1)
                        .fixedSize()
                        .qaPart("vm-settings")
                }
                if host.vmSettingsEditable, !host.hostVM {
                    Button(InfrastructurePage.vmSettingsTitle) { actions.vmSettings(host.id) }
                        .directorButton(.quiet, size: DesignTokens.ReposPage.rowControl)
                        .fixedSize()
                        .accessibilityLabel("VM settings of \(host.name)")
                        .qaPart("edit-vm-settings")
                }
                if host.fenceInstallable, acting, !host.hostVM, host.recreate == nil {
                    InfrastructureWorkingMark()
                }
                // A machine with no room for another VM shows none: its trail says what its VMs take of it.
                if let newVM = host.newVM, newVM.refusal == nil {
                    Button(InfrastructurePage.addVMTitle) { actions.addVM(host.id) }
                        .directorButton(.quiet, size: DesignTokens.ReposPage.rowControl)
                        .fixedSize()
                        .accessibilityLabel("Add a VM to \(host.name)")
                        .qaPart("add-vm")
                }
                if host.hostVM || host.recreate != nil, acting {
                    InfrastructureWorkingMark()
                }
                // A machine's More: Rename…, and on a Mac's Install the network fence… and Job VM…, as Limits… is in a VM's.
                if !host.hostVM, !machineItems.isEmpty {
                    MenuButton(
                        InfrastructurePage.moreTitle, glyph: "ellipsis", size: DesignTokens.ReposPage.rowControl, quiet: true, alignment: .trailing,
                        accessibilityLabel: "\(InfrastructurePage.moreTitle), \(host.name)"
                    ) { machineItems }
                        .qaPart("more")
                }
                if host.hostVM {
                    vmActions
                } else if host.recreate != nil {
                    Button(InfrastructurePage.recreateHostTitle) { confirmingRecreate = true }
                        .directorButton(.quiet, size: DesignTokens.ReposPage.rowControl)
                        .fixedSize()
                        .accessibilityLabel("Recreate \(host.name)")
                        .qaPart("recreate")
                }
            }
            // As high with no button as with them, and its words end where a button's do.
            .frame(minHeight: DesignTokens.ReposPage.rowControl.height)
            .padding(.trailing, hasAction ? 0 : DesignTokens.ReposPage.rowControl.padding)
        }
        .modifier(VMConfirmation(erasure: host.recreate, action: host.recreate?.action ?? "", isPresented: $confirmingRecreate) {
            actions.recreateHost(host.id, $0.digest)
        })
        .modifier(VMConfirmation(erasure: host.stop, action: InfrastructurePage.stopHostTitle, isPresented: $confirmingStop) {
            actions.stopHost(host.id, $0.digest)
        })
        .modifier(VMConfirmation(erasure: host.replace, action: "Replace", isPresented: $confirmingReplace) {
            actions.replaceHost(host.id, $0.digest)
        })
        .modifier(VMConfirmation(erasure: host.delete, action: InfrastructurePage.deleteAction, isPresented: $confirmingDelete) {
            actions.deleteHost(host.id, $0.digest)
        })
        .opacity(host.deleting ? DesignTokens.ProvidersPage.deletingOpacity : 1)
        .accessibilityElement(
            children: host.hostVM || host.recreate != nil || host.newVM != nil || host.vmSettingsEditable || host.renameable
                || host.jobVMEditable || host.fenceInstallable
                ? .contain : .combine
        )
        .qaName("infrastructure-host-" + QAElementNames.slug(host.id))
    }

    /// A button is at the row's end.
    private var hasAction: Bool {
        if host.hostVM { return host.isStopped || host.recreate != nil || host.stop != nil || !moreItems.isEmpty }
        return host.vmSettingsEditable || host.newVM.map { $0.refusal == nil } == true || host.recreate != nil || !machineItems.isEmpty
    }

    @ViewBuilder private var vmActions: some View {
        if host.isStopped {
            vmButton(InfrastructurePage.startHostTitle, part: "start") { actions.startHost(host.id) }
        } else {
            // Neither is there for a VM not made yet.
            if host.recreate != nil {
                vmButton(InfrastructurePage.restartHostTitle, part: "restart") { actions.restartHost(host.id) }
            }
            if host.stop != nil {
                vmButton(InfrastructurePage.stopHostTitle, part: "stop") {
                    if host.stopAsks { confirmingStop = true } else { actions.stopHost(host.id, nil) }
                }
            }
        }
        if !moreItems.isEmpty {
            MenuButton(
                InfrastructurePage.moreTitle, glyph: "ellipsis", size: DesignTokens.ReposPage.rowControl, quiet: true, alignment: .trailing,
                accessibilityLabel: "\(InfrastructurePage.moreTitle), \(host.name)"
            ) { moreItems }
                .qaPart("more")
        }
    }

    private func vmButton(_ title: String, part: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .directorButton(.quiet, size: DesignTokens.ReposPage.rowControl)
            .fixedSize()
            .accessibilityLabel("\(title) \(host.name)")
            .qaPart(part)
    }

    /// A machine's More: Rename…, and on a Mac's Install the network fence… while this Mac's fetched fence waits for it, and Job VM….
    private var machineItems: [MenuItem] {
        var items = renameItems
        if host.fenceInstallable { items.append(MenuItem(InfrastructureFenceInstall.title) { actions.installFence(host.id) }) }
        if host.jobVMEditable { items.append(MenuItem(InfrastructurePage.jobVMTitle) { actions.jobVM(host.id) }) }
        return items
    }

    private var renameItems: [MenuItem] {
        host.renameable ? [MenuItem(InfrastructurePage.renameTitle) { actions.rename(host.id) }] : []
    }

    private var moreItems: [MenuItem] {
        var items = renameItems
        if host.vmSettingsEditable { items.append(MenuItem(InfrastructurePage.vmSettingsTitle) { actions.vmSettings(host.id) }) }
        if host.workLimitsEditable { items.append(MenuItem(InfrastructurePage.workLimitsTitle) { actions.workLimits(host.id) }) }
        let offersDelete = host.delete != nil || host.deleteRefusal != nil
        if host.recreate != nil || host.replace != nil || host.replaceRefusal != nil || offersDelete {
            if !items.isEmpty { items.append(.separator) }
        }
        if host.replace != nil || host.replaceRefusal != nil {
            items.append(MenuItem(InfrastructurePage.replaceHostTitle, destructive: true, disabledReason: host.replaceRefusal) { confirmingReplace = true })
        }
        if host.recreate != nil {
            items.append(MenuItem(InfrastructurePage.recreateHostTitle, destructive: true) { confirmingRecreate = true })
        }
        if offersDelete {
            items.append(MenuItem(InfrastructurePage.deleteTitle, destructive: true, disabledReason: host.deleteRefusal) { confirmingDelete = true })
        }
        return items
    }
}

/// Asks before a VM's Recreate, Replace, Stop or Delete, in the engine's words: what goes, and the button that does it.
struct VMConfirmation: ViewModifier {
    let erasure: InfrastructureErasure?
    let action: String
    @Binding var isPresented: Bool
    let confirm: (InfrastructureErasure) -> Void

    func body(content: Content) -> some View {
        content.confirmationDialog(erasure?.title ?? "", isPresented: $isPresented, titleVisibility: .visible, presenting: erasure) { erasure in
            Button(action, role: .destructive) { confirm(erasure) }
                .directorButton(.destructiveFilled)
            // Return never erases, deletes nor stops.
            Button("Cancel", role: .cancel) {}
                .directorButton(.quiet)
                .keyboardShortcut(.defaultAction)
        } message: { erasure in
            if !erasure.message.isEmpty { Text(erasure.message) }
        }
    }
}

// MARK: - The sheets

/// Add a host provider or a domain provider: the providers the list offers, the name, the credential fields the picked
/// provider's row declares and its default region when it has regions; Check and Add sends it, the sheet shows the check
/// while it runs, and the engine's refusal on the first credential field when it fails.
public struct InfrastructureAddSheet: View {
    let draft: InfrastructureAddDraft
    let edit: ((inout InfrastructureAddDraft) -> Void) -> Void
    let submit: () -> Void
    let cancel: () -> Void

    public static let width: CGFloat = 560

    public init(
        draft: InfrastructureAddDraft, edit: @escaping ((inout InfrastructureAddDraft) -> Void) -> Void, submit: @escaping () -> Void,
        cancel: @escaping () -> Void
    ) {
        self.draft = draft
        self.edit = edit
        self.submit = submit
        self.cancel = cancel
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.s5) {
            Text(draft.title)
                .textStyle(.sentence)
                .foregroundStyle(DesignTokens.TextColor.primary.color)
                .accessibilityAddTraits(.isHeader)
            if draft.phase == .checking {
                SettingsGroup {
                    SettingsLine {
                        HStack(spacing: DesignTokens.Space.s2) {
                            InfrastructureWorkingMark()
                            Text("\(Text(InfrastructureAddDraft.credentialLabel).fontWeight(.semibold)) · \(InfrastructureAddDraft.checkingLine)")
                                .textStyle(.body)
                        }
                    }
                }
                .qaName("infrastructure-add-checking")
            } else {
                choices
                SettingsGroup {
                    SettingsRow(InfrastructureAddDraft.nameLabel) {
                        DirectorTextField(nil, text: binding(\.name), size: .small)
                            .frame(width: DesignTokens.SettingsRow.fieldWidth)
                    }
                    ForEach(Array(draft.fields.enumerated()), id: \.element.name) { index, field in
                        SettingsRow(field.label, error: index == 0 ? draft.refusal : nil) {
                            DirectorTextField(
                                nil, text: Binding(get: { draft.values[field.name] ?? "" }, set: { value in edit { $0.values[field.name] = value } }),
                                placeholder: "Pasted here, kept in Symphony’s store", size: .small, mono: true, secure: field.secret
                            )
                            .frame(width: DesignTokens.SettingsRow.fieldWidth)
                        }
                    }
                    if !draft.regions.isEmpty {
                        SettingsRow(InfrastructurePage.defaultRegionLabel) {
                            PopUp(
                                nil, selection: Binding(get: { draft.region ?? "" }, set: { value in edit { $0.region = value } }),
                                choices: draft.regions.map { PopUpChoice($0, $0) }, size: .small,
                                accessibilityLabel: InfrastructurePage.defaultRegionLabel
                            )
                            .fixedSize()
                        }
                    }
                }
            }
            HStack(spacing: DesignTokens.Space.s3) {
                Spacer()
                Button("Cancel", action: cancel)
                    .keyboardShortcut(.cancelAction)
                    .directorButton(.quiet)
                Button(draft.phase == .checking ? InfrastructureAddDraft.addTitle : InfrastructureAddDraft.submitTitle, action: submit)
                    .keyboardShortcut(.defaultAction)
                    .directorButton(.primary, disabledReason: draft.waitReason)
                    .qaName("infrastructure-add-submit")
            }
        }
        .padding(DesignTokens.Space.s6)
        .frame(width: Self.width, alignment: .leading)
        .qaName("infrastructure-add-sheet")
    }

    /// The providers the list offers, as List cards: each one's name and its driver.
    private var choices: some View {
        HStack(alignment: .top, spacing: DesignTokens.Space.s3) {
            ForEach(draft.choices) { provider in
                let on = provider.id == draft.providerID
                ListCard(
                    ListCardContent(title: provider.name, status: on ? .done : .idle, statusLine: "driver \(provider.driver)"), selected: on,
                    action: { edit { $0.pick(provider.id) } }
                )
                .qaName("infrastructure-add-provider-" + QAElementNames.slug(provider.name), selected: on)
            }
        }
    }

    private func binding(_ path: WritableKeyPath<InfrastructureAddDraft, String>) -> Binding<String> {
        Binding(get: { draft[keyPath: path] }, set: { value in edit { $0[keyPath: path] = value } })
    }
}

/// Owned's Add a machine…: for a Windows PC, the join address (Copy address) and the pairing code with its expiry; for a
/// Linux machine, the enrolment token with its expiry and the cloud-init user-data to boot an Ubuntu cloud image with;
/// the wait for the machine, and Copy user-data.
public struct InfrastructureEnrolmentSheetView: View {
    let sheet: InfrastructureEnrolmentSheet
    let now: Date
    let copy: () -> Void
    let copyAddress: () -> Void
    let close: () -> Void

    public static let width: CGFloat = 560

    public init(
        sheet: InfrastructureEnrolmentSheet, now: Date, copy: @escaping () -> Void, copyAddress: @escaping () -> Void = {},
        close: @escaping () -> Void
    ) {
        self.sheet = sheet
        self.now = now
        self.copy = copy
        self.copyAddress = copyAddress
        self.close = close
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.s5) {
            Text(InfrastructureEnrolmentSheet.title)
                .textStyle(.sentence)
                .foregroundStyle(DesignTokens.TextColor.primary.color)
                .accessibilityAddTraits(.isHeader)
            switch sheet {
            case .minting:
                InfrastructureWorkingMark()
            case let .refused(message):
                FieldFootnote(footnote: .error(message))
                    .textSelection(.enabled)
            case let .minted(enrolment):
                if let pairing = enrolment.pairing {
                    pairingGroup(pairing)
                } else if let refusal = enrolment.pairingRefusal {
                    VStack(alignment: .leading, spacing: ZoneTitle.gap) {
                        ZoneTitle(InfrastructureEnrolmentSheet.windowsTitle)
                        FieldFootnote(footnote: .error(refusal))
                            .textSelection(.enabled)
                            .qaName("infrastructure-pairing-refusal")
                    }
                }
                SettingsGroup {
                    SettingsRow(InfrastructureEnrolmentSheet.tokenLabel) {
                        HStack(spacing: DesignTokens.Space.s2) {
                            Text(InfrastructureEnrolmentSheet.shortToken(enrolment.token))
                                .textStyle(.mono)
                                .foregroundStyle(DesignTokens.TextColor.primary.color)
                                .lineLimit(1)
                            Text(InfrastructureEnrolmentSheet.expiry(enrolment.expiresAt, now: now))
                                .textStyle(.secondary)
                                .foregroundStyle(DesignTokens.TextColor.secondary.color)
                                .lineLimit(1)
                        }
                        // One line at its own width: the label beside it gives way, the expiry never wraps.
                        .fixedSize(horizontal: true, vertical: false)
                    }
                }
                VStack(alignment: .leading, spacing: ZoneTitle.gap) {
                    ZoneTitle(InfrastructureEnrolmentSheet.userDataTitle)
                    Text(enrolment.userData)
                        .textStyle(.mono)
                        .foregroundStyle(DesignTokens.TextColor.primary.color)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(DesignTokens.Space.s3)
                        .background(
                            DesignTokens.Surface.content.color,
                            in: RoundedRectangle(cornerRadius: DesignTokens.SettingsRow.radius, style: .continuous)
                        )
                        .qaName("infrastructure-user-data")
                }
                SettingsGroup {
                    SettingsLine {
                        HStack(spacing: DesignTokens.Space.s2) {
                            StatusDot(.working, live: true)
                            Text(InfrastructureEnrolmentSheet.waitingLine)
                                .textStyle(.body)
                                .foregroundStyle(DesignTokens.TextColor.primary.color)
                        }
                    }
                }
            }
            HStack(spacing: DesignTokens.Space.s3) {
                Spacer()
                Button(InfrastructureEnrolmentSheet.closeTitle, action: close)
                    .keyboardShortcut(.cancelAction)
                    .directorButton(.quiet)
                if case .minted = sheet {
                    Button(InfrastructureEnrolmentSheet.copyTitle, action: copy)
                        .keyboardShortcut(.defaultAction)
                        .directorButton(.primary, glyph: "doc.on.doc")
                        .qaName("infrastructure-copy-user-data")
                }
            }
        }
        .padding(DesignTokens.Space.s6)
        .frame(width: Self.width, alignment: .leading)
        .qaName("infrastructure-enrolment-sheet")
    }

    /// The Windows PC's way in: the join address with Copy address (or why there is none) and the pairing code.
    private func pairingGroup(_ pairing: InfrastructurePairing) -> some View {
        VStack(alignment: .leading, spacing: ZoneTitle.gap) {
            ZoneTitle(InfrastructureEnrolmentSheet.windowsTitle)
            SettingsGroup {
                SettingsRow(InfrastructureEnrolmentSheet.joinLabel) {
                    HStack(spacing: DesignTokens.Space.s2) {
                        if let address = pairing.joinURL {
                            Text(address)
                                .textStyle(.mono)
                                .foregroundStyle(DesignTokens.TextColor.primary.color)
                                .textSelection(.enabled)
                                .lineLimit(1)
                                .qaName("infrastructure-join-address")
                            Button(InfrastructureEnrolmentSheet.copyAddressTitle, action: copyAddress)
                                .directorButton(.secondary, size: DesignTokens.ReposPage.rowControl, glyph: "doc.on.doc")
                                .fixedSize()
                                .qaName("infrastructure-copy-join-address")
                        } else {
                            Text(InfrastructureEnrolmentSheet.noJoinAddress)
                                .textStyle(.secondary)
                                .foregroundStyle(DesignTokens.TextColor.secondary.color)
                                .lineLimit(1)
                        }
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }
                if let fingerprint = pairing.certificateFingerprint {
                    SettingsRow(InfrastructureEnrolmentSheet.certificateLabel) {
                        Text(fingerprint)
                            .textStyle(.mono)
                            .foregroundStyle(DesignTokens.TextColor.secondary.color)
                            .textSelection(.enabled)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(fingerprint)
                            .qaName("infrastructure-certificate-fingerprint")
                    }
                }
                SettingsRow(InfrastructureEnrolmentSheet.pairingLabel) {
                    HStack(spacing: DesignTokens.Space.s2) {
                        Text(pairing.code)
                            .textStyle(.mono)
                            .foregroundStyle(DesignTokens.TextColor.primary.color)
                            .textSelection(.enabled)
                            .lineLimit(1)
                            .qaName("infrastructure-pairing-code")
                        Text(InfrastructureEnrolmentSheet.expiry(pairing.expiresAt, now: now))
                            .textStyle(.secondary)
                            .foregroundStyle(DesignTokens.TextColor.secondary.color)
                            .lineLimit(1)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }
            }
        }
    }
}

/// VM settings… on a machine: its host VM's cores, memory and disk, each a number field within what the machine allows
/// (the disk only grows), the engine's refusal, and Save.
public struct InfrastructureVMSettingsSheet: View {
    let draft: InfrastructureVMSettingsDraft
    let edit: ((inout InfrastructureVMSettingsDraft) -> Void) -> Void
    let submit: () -> Void
    let cancel: () -> Void

    public static let width: CGFloat = 480

    public init(
        draft: InfrastructureVMSettingsDraft, edit: @escaping ((inout InfrastructureVMSettingsDraft) -> Void) -> Void,
        submit: @escaping () -> Void, cancel: @escaping () -> Void
    ) {
        self.draft = draft
        self.edit = edit
        self.submit = submit
        self.cancel = cancel
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.s5) {
            Text(draft.title)
                .textStyle(.sentence)
                .foregroundStyle(DesignTokens.TextColor.primary.color)
                .accessibilityAddTraits(.isHeader)
            SettingsGroup {
                InfrastructureVMSizeRows(
                    size: Binding(get: { draft.chosen }, set: { size in edit { $0.chosen = size } }), limits: draft.limits, refusal: draft.refusal
                )
            }
            SheetButtons(
                draft.phase == .saving ? InfrastructureVMSettingsDraft.savingTitle : InfrastructureVMSettingsDraft.saveTitle,
                waitReason: draft.waitReason, saveName: "infrastructure-vm-settings-save", save: submit, cancel: cancel
            )
        }
        .padding(DesignTokens.Space.s6)
        .frame(width: Self.width, alignment: .leading)
        .qaName("infrastructure-vm-settings-sheet")
    }
}

/// Job VM… on a Mac's machine: how many GitHub jobs its job VM runs at once, its cores and its memory, each a number field
/// within what the Mac has, the engine's refusal, and Save.
public struct InfrastructureJobVMSheet: View {
    let draft: InfrastructureJobVMDraft
    let edit: ((inout InfrastructureJobVMDraft) -> Void) -> Void
    let submit: () -> Void
    let cancel: () -> Void

    public static let width: CGFloat = 480

    public init(
        draft: InfrastructureJobVMDraft, edit: @escaping ((inout InfrastructureJobVMDraft) -> Void) -> Void,
        submit: @escaping () -> Void, cancel: @escaping () -> Void
    ) {
        self.draft = draft
        self.edit = edit
        self.submit = submit
        self.cancel = cancel
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.s5) {
            Text(draft.title)
                .textStyle(.sentence)
                .foregroundStyle(DesignTokens.TextColor.primary.color)
                .accessibilityAddTraits(.isHeader)
            SettingsGroup {
                SettingsRow(InfrastructureJobVMDraft.slotsLabel) {
                    NumberField(value: binding(\.slots), in: InfrastructureJobVMSettings.slotsRange, unitRoom: "GB", size: .small)
                        .controlLabel(InfrastructureJobVMDraft.slotsLabel)
                }
                SettingsRow(InfrastructureJobVMDraft.cpuLabel) {
                    NumberField(value: binding(\.cpu), in: draft.cpuRange, unitRoom: "GB", size: .small)
                        .controlLabel("Cores")
                }
                SettingsRow(InfrastructureJobVMDraft.memoryLabel, error: draft.refusal) {
                    NumberField(
                        value: Binding(get: { draft.chosen.memoryGB }, set: { gigabytes in edit { $0.chosen = $0.chosen.setting(memoryGB: gigabytes) } }),
                        in: draft.memoryGBRange, unit: "GB", size: .small
                    )
                    .controlLabel("Memory in GB")
                }
            }
            SheetButtons(
                draft.phase == .saving ? InfrastructureJobVMDraft.savingTitle : InfrastructureJobVMDraft.saveTitle,
                waitReason: draft.waitReason, saveName: "infrastructure-job-vm-save", save: submit, cancel: cancel
            )
        }
        .padding(DesignTokens.Space.s6)
        .frame(width: Self.width, alignment: .leading)
        .qaName("infrastructure-job-vm-sheet")
    }

    private func binding(_ setting: WritableKeyPath<InfrastructureJobVMSettings, Int>) -> Binding<Int> {
        Binding(get: { draft.chosen[keyPath: setting] }, set: { value in edit { $0.chosen[keyPath: setting] = value } })
    }
}

/// A host VM's cores, memory and disk, a row each, within what its machine allows; `refusal`, the engine's, under the last.
struct InfrastructureVMSizeRows: View {
    @Binding var size: InfrastructureVMSettings
    let limits: InfrastructureVMSettingsLimits
    var refusal: String?

    var body: some View {
        SettingsRow(InfrastructureVMSettingsDraft.cpuLabel) {
            NumberField(value: $size.cpuCores, in: limits.cpuCores, unitRoom: "GB", size: .small)
                .controlLabel("Cores")
        }
        SettingsRow(InfrastructureVMSettingsDraft.memoryLabel) {
            NumberField(value: $size.memoryGB, in: limits.memoryGB, unit: "GB", size: .small)
                .controlLabel("Memory in GB")
        }
        SettingsRow(InfrastructureVMSettingsDraft.diskLabel, error: refusal) {
            NumberField(value: $size.diskGB, in: limits.diskGB, step: 10, unit: "GB", size: .small)
                .controlLabel("Disk in GB")
        }
    }
}

/// Add a VM… on a machine: its name and size, and how much work it takes, in two columns so that the sheet fits the
/// smallest window; then Add.
public struct InfrastructureNewVMSheet: View {
    let draft: InfrastructureNewVMDraft
    let edit: ((inout InfrastructureNewVMDraft) -> Void) -> Void
    let submit: () -> Void
    let cancel: () -> Void

    public static let columnWidth: CGFloat = 432

    public init(
        draft: InfrastructureNewVMDraft, edit: @escaping ((inout InfrastructureNewVMDraft) -> Void) -> Void,
        submit: @escaping () -> Void, cancel: @escaping () -> Void
    ) {
        self.draft = draft
        self.edit = edit
        self.submit = submit
        self.cancel = cancel
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.s5) {
            Text(draft.title)
                .textStyle(.sentence)
                .foregroundStyle(DesignTokens.TextColor.primary.color)
                .accessibilityAddTraits(.isHeader)
            HStack(alignment: .top, spacing: DesignTokens.Space.s5) {
                SettingsGroup("VM") {
                    SettingsRow(InfrastructureNewVMDraft.nameLabel, error: draft.nameError ?? (draft.refused == nil ? draft.refusal : nil)) {
                        DirectorTextField(nil, text: Binding(get: { draft.name }, set: { name in edit { $0.name = name } }), size: .small)
                            .frame(width: DesignTokens.SettingsRow.fieldWidth)
                    }
                    InfrastructureVMSizeRows(size: Binding(get: { draft.size }, set: { size in edit { $0.size = size } }), limits: draft.limits)
                }
                .frame(width: Self.columnWidth)
                VStack(alignment: .leading, spacing: DesignTokens.Space.s5) {
                    InfrastructureWorkLimitsGroups(
                        limits: Binding(get: { draft.work }, set: { work in edit { $0.work = work } }), showsMemory: draft.holdsMemoryPerPlace,
                        vmMemoryGB: draft.size.memoryGB, refusal: draft.refusal,
                        refused: draft.refused
                    )
                }
                .frame(width: Self.columnWidth)
            }
            SheetButtons(
                draft.phase == .saving ? InfrastructureNewVMDraft.addingTitle : InfrastructureNewVMDraft.addTitle,
                waitReason: draft.waitReason, saveName: "infrastructure-new-vm-add", save: submit, cancel: cancel
            )
        }
        .padding(DesignTokens.Space.s6)
        .fixedSize()
        .qaName("infrastructure-new-vm-sheet")
    }
}

/// Limits… on a host VM: how much work it takes at once, the memory of each on a VM that holds its runs to it, and Save.
public struct InfrastructureWorkLimitsSheet: View {
    let draft: InfrastructureWorkLimitsDraft
    let edit: ((inout InfrastructureWorkLimitsDraft) -> Void) -> Void
    let submit: () -> Void
    let cancel: () -> Void

    public static let width: CGFloat = 480

    public init(
        draft: InfrastructureWorkLimitsDraft, edit: @escaping ((inout InfrastructureWorkLimitsDraft) -> Void) -> Void,
        submit: @escaping () -> Void, cancel: @escaping () -> Void
    ) {
        self.draft = draft
        self.edit = edit
        self.submit = submit
        self.cancel = cancel
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.s5) {
            Text(draft.title)
                .textStyle(.sentence)
                .foregroundStyle(DesignTokens.TextColor.primary.color)
                .accessibilityAddTraits(.isHeader)
            InfrastructureWorkLimitsGroups(
                limits: Binding(get: { draft.chosen }, set: { limits in edit { $0.chosen = limits } }), showsMemory: draft.holdsMemoryPerPlace,
                vmMemoryGB: draft.vmMemoryGB, refusal: draft.refusal,
                refused: InfrastructureWorkLimits.changedRow(draft.chosen, from: draft.current, memory: draft.holdsMemoryPerPlace)
            )
            SheetButtons(
                draft.phase == .saving ? InfrastructureWorkLimitsDraft.savingTitle : InfrastructureWorkLimitsDraft.saveTitle,
                waitReason: draft.waitReason, saveName: "infrastructure-work-limits-save", save: submit, cancel: cancel
            )
        }
        .padding(DesignTokens.Space.s6)
        .frame(width: Self.width, alignment: .leading)
        .qaName("infrastructure-work-limits-sheet")
    }
}

/// The limits of a host VM's work, a row each: what it takes at once and, on a VM that holds its runs to a memory of their
/// own (a Linux VM), the memory of each with what they need together of what the VM has. Any other VM, a Mac's, takes
/// tickets only. `refusal`, the engine's, goes under the row `refused`.
struct InfrastructureWorkLimitsGroups: View {
    @Binding var limits: InfrastructureWorkLimits
    let showsMemory: Bool
    let vmMemoryGB: Int?
    var refusal: String?
    var refused: InfrastructureWorkLimits.Row?

    var body: some View {
        SettingsGroup(InfrastructureWorkLimits.countsTitle) {
            ForEach(InfrastructureWorkLimits.counts(ticketsOnly: !showsMemory)) { row in
                SettingsRow(row.label, error: error(row)) {
                    NumberField(
                        value: Binding(get: { limits[keyPath: row.value] }, set: { limits = limits.setting(row.value, to: $0, ticketsOnly: !showsMemory) }),
                        in: row.range, unitRoom: showsMemory ? "GB" : nil, size: .small
                    )
                    .controlLabel(row.label)
                }
            }
        }
        if showsMemory {
            SettingsGroup(InfrastructureWorkLimits.memoryTitle) {
                ForEach(InfrastructureWorkLimits.memory) { row in
                    SettingsRow(row.label, error: error(row)) {
                        NumberField(
                            value: Binding(get: { limits.gigabytes(row.value) }, set: { limits = limits.setting(row.value, toGigabytes: $0) }),
                            in: row.range, unit: "GB", size: .small
                        )
                        .controlLabel("\(row.label) in GB")
                    }
                }
                SettingsRow(InfrastructureWorkLimits.memorySumLabel, error: limits.missingMemory(ofVM: vmMemoryGB)) {
                    Text(limits.memorySum(ofVM: vmMemoryGB))
                        .textStyle(.secondary)
                        .foregroundStyle(DesignTokens.TextColor.secondary.color)
                        .monospacedDigit()
                        .lineLimit(1)
                        .fixedSize()
                        .qaName("infrastructure-work-limits-memory")
                }
            }
        }
    }

    private func error(_ row: InfrastructureWorkLimits.Row) -> String? {
        row.id == refused?.id ? refusal : nil
    }
}

/// The rename sheet of a machine or a host VM: the name typed, and why Symphony refused one.
public struct InfrastructureRenameSheet: View {
    let draft: InfrastructureRenameDraft
    let edit: ((inout InfrastructureRenameDraft) -> Void) -> Void
    let submit: () -> Void
    let cancel: () -> Void

    public static let width: CGFloat = 480

    public init(
        draft: InfrastructureRenameDraft, edit: @escaping ((inout InfrastructureRenameDraft) -> Void) -> Void,
        submit: @escaping () -> Void, cancel: @escaping () -> Void
    ) {
        self.draft = draft
        self.edit = edit
        self.submit = submit
        self.cancel = cancel
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.s5) {
            Text(draft.title)
                .textStyle(.sentence)
                .foregroundStyle(DesignTokens.TextColor.primary.color)
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            SettingsGroup {
                SettingsRow(InfrastructureRenameDraft.nameLabel) {
                    DirectorTextField(
                        nil, text: Binding(get: { draft.name }, set: { name in edit { $0.name = name } }), error: draft.refusal, size: .small
                    )
                    .frame(width: DesignTokens.SettingsRow.fieldWidth)
                }
            }
            SheetButtons(
                draft.phase == .saving ? InfrastructureRenameDraft.savingTitle : InfrastructureRenameDraft.saveTitle,
                waitReason: draft.waitReason, saveName: "infrastructure-rename-save", save: submit, cancel: cancel
            )
        }
        .padding(DesignTokens.Space.s6)
        .frame(width: Self.width, alignment: .leading)
        .qaName("infrastructure-rename-sheet")
    }
}

/// The run image's pull credential sheet: a username and a token, sent once to Symphony's store and never shown again.
public struct InfrastructurePullCredentialSheet: View {
    let draft: InfrastructurePullCredentialDraft
    let edit: ((inout InfrastructurePullCredentialDraft) -> Void) -> Void
    let submit: () -> Void
    let cancel: () -> Void

    public static let width: CGFloat = 480

    public init(
        draft: InfrastructurePullCredentialDraft, edit: @escaping ((inout InfrastructurePullCredentialDraft) -> Void) -> Void,
        submit: @escaping () -> Void, cancel: @escaping () -> Void
    ) {
        self.draft = draft
        self.edit = edit
        self.submit = submit
        self.cancel = cancel
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.s5) {
            Text(InfrastructurePullCredentialDraft.title)
                .textStyle(.sentence)
                .foregroundStyle(DesignTokens.TextColor.primary.color)
                .accessibilityAddTraits(.isHeader)
            SettingsGroup {
                SettingsRow(InfrastructurePullCredentialDraft.usernameLabel) {
                    DirectorTextField(nil, text: binding(\.username), size: .small)
                        .frame(width: DesignTokens.SettingsRow.fieldWidth)
                }
                SettingsRow(InfrastructurePullCredentialDraft.tokenLabel, error: draft.refusal) {
                    DirectorTextField(
                        nil, text: binding(\.token), placeholder: "Pasted here, kept in Symphony’s store", size: .small, mono: true, secure: true
                    )
                    .frame(width: DesignTokens.SettingsRow.fieldWidth)
                }
            }
            SheetButtons(
                draft.phase == .saving ? InfrastructurePullCredentialDraft.savingTitle : InfrastructurePullCredentialDraft.saveTitle,
                waitReason: draft.waitReason, saveName: "infrastructure-pull-credential-save", save: submit, cancel: cancel
            )
        }
        .padding(DesignTokens.Space.s6)
        .frame(width: Self.width, alignment: .leading)
        .qaName("infrastructure-pull-credential-sheet")
    }

    private func binding(_ path: WritableKeyPath<InfrastructurePullCredentialDraft, String>) -> Binding<String> {
        Binding(get: { draft[keyPath: path] }, set: { value in edit { $0[keyPath: path] = value } })
    }
}

/// The working mark beside a running action: the live spinner in the app, and a still working dot when the view renders
/// offscreen (`ImageRenderer` can't draw the AppKit-backed spinner and draws a placeholder glyph instead).
struct InfrastructureWorkingMark: View {
    @Environment(\.offscreenSnapshot) private var offscreenSnapshot

    var body: some View {
        if offscreenSnapshot {
            StatusDot(.working)
        } else {
            ProgressView().controlSize(.small)
        }
    }
}
