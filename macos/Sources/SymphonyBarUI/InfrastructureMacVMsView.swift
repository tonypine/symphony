import SwiftUI
import SymphonyBarCore

// A Mac's VMs under its machine on Owned (`InfrastructurePage.MacVMs`): Ticket VMs and CI jobs VM, each with what it is made
// with, Edit… and the VMs there now under it, and Base image. And the sheet of Ticket VMs' Edit….

/// The rows of a Mac's VMs, each a row of the machines' group.
struct InfrastructureMacVMRows: View {
    let host: InfrastructurePage.HostRow
    let macVMs: InfrastructurePage.MacVMs
    /// When the page was read, and whether its times go on from then.
    let now: Date
    let ticking: Bool
    /// The row an action is on its way for.
    let acting: String?
    let actions: InfrastructurePageActions

    var body: some View {
        template(macVMs.ticketVMs, part: "ticket-vms") { actions.ticketVM(host.id) }
        if let jobVM = macVMs.ciJobsVM {
            template(jobVM, part: "ci-jobs-vm") { actions.jobVM(host.id) }
        }
        if let image = macVMs.baseImage {
            InfrastructureMacLine(title: InfrastructurePage.baseImageTitle, spec: image.spec, hasAction: false) {
                if let progress = image.progress { InfrastructureTrailText(progress) }
                if let failure = image.failure {
                    Text(failure)
                        .textStyle(.secondary)
                        .foregroundStyle(DesignTokens.Status.problem.text)
                        .lineLimit(1)
                        .capCentered(.secondary)
                        .help(failure)
                }
            }
            .accessibilityElement(children: .combine)
            .qaName("infrastructure-base-image-" + QAElementNames.slug(host.id))
        }
    }

    @ViewBuilder
    private func template(_ row: InfrastructurePage.VMTemplateRow, part: String, edit: @escaping () -> Void) -> some View {
        InfrastructureMacLine(title: row.title, spec: row.spec, hasAction: true) {
            if let trail = row.trail { InfrastructureTrailText(trail) }
            Button(InfrastructurePage.editTitle, action: edit)
                .directorButton(.quiet, size: DesignTokens.ReposPage.rowControl)
                .fixedSize()
                .accessibilityLabel("Edit \(row.title) of \(host.name)")
                .qaPart("edit")
        }
        .accessibilityElement(children: .contain)
        .qaName("infrastructure-\(part)-" + QAElementNames.slug(host.id))
        ForEach(row.vms) { vm in
            InfrastructureMacVMLine(vm: vm, now: now, ticking: ticking, acting: acting == vm.id, actions: actions)
        }
    }
}

/// A quiet word at a row's end, always whole.
private struct InfrastructureTrailText: View {
    let words: String

    init(_ words: String) { self.words = words }

    var body: some View {
        Text(words)
            .textStyle(.secondary)
            .foregroundStyle(DesignTokens.TextColor.secondary.color)
            .monospacedDigit()
            .lineLimit(1)
            .fixedSize()
            .capCentered(.secondary)
    }
}

/// What stands before a host VM's name in its row (the arrow, the dot, the system's icon), kept empty where a row has none, so
/// that the names of a level are on one edge.
private struct InfrastructureVMLead: View {
    /// Shown on a row right under the machine; hidden on one a level deeper.
    var arrow = true

    var body: some View {
        Image(systemName: "arrow.turn.down.right")
            .foregroundStyle(DesignTokens.TextColor.secondary.color)
            .opacity(arrow ? 1 : 0)
            .accessibilityHidden(true)
        InfrastructureEmptyDot()
    }
}

/// What stands before a host's name in its row, kept empty on a line under it, so that the line starts where the name does.
struct InfrastructureHostLead: View {
    let inVM: Bool
    let hasIcon: Bool

    var body: some View {
        if inVM { InfrastructureVMLead(arrow: false) } else { InfrastructureEmptyDot() }
        if hasIcon { Color.clear.frame(width: HostLabelView.iconExtra(.rowTitle) - DesignTokens.Space.s3, height: 0) }
    }
}

/// Why a step on a host failed, from where the host's name starts.
struct InfrastructureFailureText: View {
    let why: String
    let inVM: Bool
    let hasIcon: Bool

    var body: some View {
        HStack(alignment: .top, spacing: DesignTokens.Space.s3) {
            InfrastructureHostLead(inVM: inVM, hasIcon: hasIcon)
            InfrastructureFailureWords(why: why)
        }
    }
}

/// Why a step failed: its whole text on hover when it is long.
private struct InfrastructureFailureWords: View {
    let why: String

    var body: some View {
        FieldFootnote(footnote: .error(why))
            .lineLimit(3)
            .textSelection(.enabled)
            .help(why)
    }
}

/// The room of a row's dot.
private struct InfrastructureEmptyDot: View {
    var body: some View {
        let side = DesignTokens.StatusDot.Size.regular.diameter
        Color.clear.frame(width: side, height: side)
    }
}

/// What a Mac makes VMs with, or from, on one line: its name with the system they run, what it is, and `trailing` at its end.
private struct InfrastructureMacLine<Trailing: View>: View {
    let title: String
    let spec: String
    /// A button is at the row's end.
    let hasAction: Bool
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        SettingsLine {
            HStack(alignment: .capCenter, spacing: DesignTokens.Space.s3) {
                InfrastructureVMLead()
                HostLabelView(HostLabel(title, system: .macos), style: .rowTitle)
                    .fixedSize()
                Text(spec)
                    .textStyle(.body)
                    .foregroundStyle(DesignTokens.TextColor.primary.color)
                    .lineLimit(1)
                    .capCentered(.body)
                    .layoutPriority(1)
                Spacer(minLength: DesignTokens.Space.s2)
                trailing()
            }
            .frame(minHeight: DesignTokens.ReposPage.rowControl.height)
            // Words with no button after them end where a button's do.
            .padding(.trailing, hasAction ? 0 : DesignTokens.ReposPage.rowControl.padding)
        }
    }
}

/// A VM a Mac made, a level under what it was made with: its dot, its ticket with the title, or its repository, its size when it
/// isn't the one a new VM gets, its state, Watch while a run in it shows a screen, and More with Delete…. Why its last step
/// failed is on the line under it.
private struct InfrastructureMacVMLine: View {
    let vm: InfrastructurePage.MacVMRow
    let now: Date
    let ticking: Bool
    let acting: Bool
    let actions: InfrastructurePageActions
    @State private var confirmingDelete = false

    var body: some View {
        SettingsLine {
            VStack(alignment: .leading, spacing: DesignTokens.Space.s1) {
                HStack(alignment: .capCenter, spacing: DesignTokens.Space.s3) {
                    lead
                    StatusDot(vm.dot, live: vm.onSince != nil)
                    Text(vm.name)
                        .textStyle(.rowTitle)
                        .foregroundStyle(DesignTokens.TextColor.primary.color)
                        .lineLimit(1)
                        .capCentered(.rowTitle)
                        .layoutPriority(1)
                    if let title = vm.title {
                        Text(title)
                            .textStyle(.body)
                            .foregroundStyle(DesignTokens.TextColor.secondary.color)
                            .lineLimit(1)
                            .capCentered(.body)
                            .help(title)
                    }
                    if let size = vm.size {
                        Text(size)
                            .textStyle(.body)
                            .foregroundStyle(DesignTokens.TextColor.primary.color)
                            .lineLimit(1)
                            .fixedSize()
                            .capCentered(.body)
                    }
                    Spacer(minLength: DesignTokens.Space.s2)
                    trail
                    if acting { InfrastructureWorkingMark() }
                    if let run = vm.watch {
                        Button(InfrastructureRuns.watchTitle) { actions.runs.watch(run) }
                            .directorButton(.quiet, size: DesignTokens.ReposPage.rowControl)
                            .fixedSize()
                            .accessibilityLabel("\(InfrastructureRuns.watchTitle) \(vm.name)")
                            .qaPart("watch")
                    }
                    if hasMore {
                        MenuButton(
                            InfrastructurePage.moreTitle, glyph: "ellipsis", size: DesignTokens.ReposPage.rowControl, quiet: true, alignment: .trailing,
                            accessibilityLabel: "\(InfrastructurePage.moreTitle), \(vm.name)"
                        ) {
                            [MenuItem(InfrastructurePage.deleteTitle, destructive: true, disabledReason: vm.deleteRefusal) { confirmingDelete = true }]
                        }
                        .qaPart("more")
                    }
                }
                .frame(minHeight: DesignTokens.ReposPage.rowControl.height)
                .padding(.trailing, vm.watch != nil || hasMore ? 0 : DesignTokens.ReposPage.rowControl.padding)
                if let failure = vm.failure {
                    HStack(alignment: .top, spacing: DesignTokens.Space.s3) {
                        lead
                        InfrastructureEmptyDot()
                        InfrastructureFailureWords(why: failure)
                    }
                }
                if vm.usage != nil || !vm.usageWarnings.isEmpty {
                    InfrastructureUsageLines(name: vm.vmName, usage: vm.usage, warnings: vm.usageWarnings) {
                        lead
                        InfrastructureEmptyDot()
                    }
                }
            }
        }
        .opacity(vm.deleting ? DesignTokens.ProvidersPage.deletingOpacity : 1)
        .modifier(VMConfirmation(erasure: vm.delete, action: InfrastructurePage.deleteAction, isPresented: $confirmingDelete) {
            actions.deleteMacVM(vm, $0.digest)
        })
        .accessibilityElement(children: .contain)
        .qaName("infrastructure-mac-vm-" + QAElementNames.slug(vm.vmName))
    }

    private var hasMore: Bool { vm.delete != nil || vm.deleteRefusal != nil }

    /// Everything before the name of the row it is under.
    @ViewBuilder private var lead: some View {
        InfrastructureVMLead(arrow: false)
        Color.clear.frame(width: HostLabelView.iconExtra(.rowTitle) - DesignTokens.Space.s3, height: 0)
    }

    /// The time it has been on goes on while the page shows.
    @ViewBuilder private var trail: some View {
        if ticking, vm.onSince != nil {
            TimelineView(.periodic(from: now, by: 1)) { context in InfrastructureTrailText(vm.trail(now: max(now, context.date))) }
        } else {
            InfrastructureTrailText(vm.trail(now: now))
        }
    }
}

/// Edit… on a Mac's Ticket VMs: their cores and memory, and how many run at once, each refusal of the engine's under the field
/// it is about, and Save.
public struct InfrastructureTicketVMSheet: View {
    let draft: InfrastructureTicketVMDraft
    let edit: ((inout InfrastructureTicketVMDraft) -> Void) -> Void
    let submit: () -> Void
    let cancel: () -> Void

    public static let width: CGFloat = 480

    public init(
        draft: InfrastructureTicketVMDraft, edit: @escaping ((inout InfrastructureTicketVMDraft) -> Void) -> Void,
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
                SettingsRow(InfrastructureTicketVMDraft.cpuLabel, error: draft.refusal(of: .cores)) {
                    NumberField(
                        value: Binding(get: { draft.chosen.cpu }, set: { cores in edit { $0.chosen.cpu = cores } }), in: draft.cpuRange, unitRoom: "GB",
                        size: .small
                    )
                    .controlLabel("Cores")
                }
                SettingsRow(InfrastructureTicketVMDraft.memoryLabel, error: draft.refusal(of: .memory)) {
                    NumberField(
                        value: Binding(get: { draft.chosen.memoryGB }, set: { gigabytes in edit { $0.chosen = $0.chosen.setting(memoryGB: gigabytes) } }),
                        in: draft.memoryGBRange, unit: "GB", size: .small
                    )
                    .controlLabel("Memory in GB")
                }
                if let atOnce = draft.atOnce {
                    SettingsRow(InfrastructureTicketVMDraft.atOnceLabel, error: draft.refusal(of: .atOnce)) {
                        NumberField(
                            value: Binding(get: { atOnce }, set: { count in edit { $0.atOnce = count } }), in: draft.atOnceRange, unitRoom: "GB",
                            size: .small
                        )
                        .controlLabel(InfrastructureTicketVMDraft.atOnceLabel)
                    }
                }
            }
            SheetButtons(
                draft.phase == .saving ? InfrastructureTicketVMDraft.savingTitle : InfrastructureTicketVMDraft.saveTitle,
                waitReason: draft.waitReason, saveName: "infrastructure-ticket-vm-save", save: submit, cancel: cancel
            )
        }
        .padding(DesignTokens.Space.s6)
        .frame(width: Self.width, alignment: .leading)
        .qaName("infrastructure-ticket-vm-sheet")
    }
}
