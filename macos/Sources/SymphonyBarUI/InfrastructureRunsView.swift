import SwiftUI
import SymphonyBarCore

// Infrastructure › Runs, as the approved prototype draws it (`runsTab`, `runDetail`): what runs on the VMs, each run's
// step with its time beside its usual time (slow at 1.5 times, in the waiting-on-you colour), what waits for a VM and
// why, and the VMs with what runs on them; a run's page lists its steps, each with its time and "usually".

/// What the Runs tab's controls do.
public struct InfrastructureRunsActions {
    /// Opens a run's page; nil goes back to every run.
    public var openRun: (String?) -> Void
    /// Watch on a run, by the run.
    public var watch: (InfrastructureRuns.Run) -> Void
    /// Shell on a VM, by its host's id.
    public var shell: (InfrastructureRuns.Run) -> Void
    /// Open Ticket or Open on GitHub.
    public var openOwner: (InfrastructureRuns.Run) -> Void

    public init(
        openRun: @escaping (String?) -> Void = { _ in }, watch: @escaping (InfrastructureRuns.Run) -> Void = { _ in },
        shell: @escaping (InfrastructureRuns.Run) -> Void = { _ in }, openOwner: @escaping (InfrastructureRuns.Run) -> Void = { _ in }
    ) {
        self.openRun = openRun
        self.watch = watch
        self.shell = shell
        self.openOwner = openOwner
    }
}

/// The Runs tab: Running, Waiting and VMs, or one run's page.
public struct InfrastructureRunsView: View {
    let page: InfrastructurePage
    let runs: InfrastructureRuns
    let openRun: String?
    let actions: InfrastructureRunsActions
    /// The clocks count on from the read while the page shows; a still picture draws the read as it is.
    let ticking: Bool

    public init(page: InfrastructurePage, runs: InfrastructureRuns, openRun: String?, actions: InfrastructureRunsActions, ticking: Bool = true) {
        self.page = page
        self.runs = runs
        self.openRun = openRun
        self.actions = actions
        self.ticking = ticking
    }

    public var body: some View {
        if ticking {
            TimelineView(.periodic(from: page.now, by: 1)) { context in
                content(elapsed: max(0, Int(context.date.timeIntervalSince(page.now))))
            }
        } else {
            content(elapsed: 0)
        }
    }

    @ViewBuilder
    private func content(elapsed: Int) -> some View {
        if let openRun, let run = runs.running.first(where: { $0.id == openRun }) {
            InfrastructureRunPageView(run: run, vm: page.hosts.label(of: run), elapsed: elapsed, actions: actions)
        } else {
            VStack(alignment: .leading, spacing: DesignTokens.ProvidersPage.groupGap) {
                if !runs.running.isEmpty { running(elapsed) }
                if !runs.waiting.isEmpty { waiting(elapsed) }
                vms
            }
        }
    }

    private func running(_ elapsed: Int) -> some View {
        let columns: [DataTableColumn<InfrastructureRuns.Run>] = [
            DataTableColumn(InfrastructureRuns.runColumn, width: .share(1.6), sortable: false, measuredAs: .rowTitle, text: { "\($0.name) \($0.what)" }) { run in
                HStack(spacing: DesignTokens.Space.s2) {
                    Text(run.name).textStyle(.rowTitle).lineLimit(1)
                    DataTableText(run.what, secondary: true)
                }
            },
            DataTableColumn(InfrastructureRuns.forColumn, width: .share(2), sortable: false) { $0.title ?? "" },
            DataTableColumn(InfrastructureRuns.stepColumn, width: .share(1.8), sortable: false) { $0.step },
            DataTableColumn(
                InfrastructureRuns.vmColumn, sortable: false, fitExtra: Self.labelExtra(runs.running.map(page.hosts.label)),
                fitLimit: DesignTokens.HostLabel.columnLimit, text: { page.hosts.label(of: $0).text }
            ) { HostLabelView(page.hosts.label(of: $0)) },
            DataTableColumn(InfrastructureRuns.onItColumn, alignment: .number, sortable: false, fitExtra: DesignTokens.Space.s2, text: { InfrastructureRuns.clock($0.stepSeconds + elapsed) }) { run in
                clock(run.stepSeconds + elapsed, slow: run.slow || isSlow(run.stepSeconds + elapsed, usual: run.usualSeconds))
            },
            DataTableColumn(InfrastructureRuns.usuallyColumn, alignment: .number, sortable: false) { $0.usualSeconds.map(InfrastructureRuns.clock) ?? "" },
            DataTableColumn(InfrastructureRuns.totalColumn, alignment: .number, sortable: false) { InfrastructureRuns.clock($0.totalSeconds + elapsed) },
            DataTableColumn("", id: "watch", sortable: false, fitExtra: DesignTokens.Control.small.height, text: { _ in "" }) { run in
                if Self.watchable(run) {
                    IconButton("play.display", help: InfrastructureRuns.watchTitle, size: .small) { actions.watch(run) }
                        .qaName("infrastructure-run-watch-\(run.id)")
                } else {
                    // An empty cell still takes its column's width: the row's band reaches the table's end.
                    Color.clear
                }
            },
        ]
        return group(InfrastructureRuns.runningTitle, rows: runs.running.count) {
            DataTable(
                InfrastructureRuns.runningTitle, columns: columns, rows: runs.running, open: { actions.openRun($0.id) },
                qaRowName: { "infrastructure-run-\($0.id)" }
            )
        }
    }

    private func waiting(_ elapsed: Int) -> some View {
        let columns: [DataTableColumn<InfrastructureRuns.Waiting>] = [
            DataTableColumn(InfrastructureRuns.runColumn, width: .share(1.2), sortable: false, measuredAs: .rowTitle, text: { "\($0.name) \($0.what)" }) { item in
                HStack(spacing: DesignTokens.Space.s2) {
                    Text(item.name).textStyle(.rowTitle).lineLimit(1)
                    DataTableText(item.what, secondary: true)
                }
            },
            DataTableColumn(InfrastructureRuns.forColumn, width: .share(2), sortable: false) { $0.title ?? "" },
            DataTableColumn(InfrastructureRuns.waitsForColumn, width: .share(2.4), sortable: false, text: { $0.why }) { item in
                HStack(spacing: DesignTokens.Space.s2) {
                    Image(systemName: "clock").foregroundStyle(DesignTokens.TextColor.secondary.color)
                    DataTableText(item.why)
                }
            },
            DataTableColumn(InfrastructureRuns.behindColumn, sortable: false) { $0.behind ?? "" },
            DataTableColumn(InfrastructureRuns.waitingColumn, alignment: .number, sortable: false) { InfrastructureRuns.clock($0.waitingSeconds + elapsed) },
        ]
        return group(InfrastructureRuns.waitingTitle, rows: runs.waiting.count) {
            DataTable(InfrastructureRuns.waitingTitle, columns: columns, rows: runs.waiting, qaRowName: { "infrastructure-waiting-\($0.id)" })
        }
    }

    private var vms: some View {
        let vms = page.runsVMs
        let columns: [DataTableColumn<InfrastructurePage.RunsVM>] = [
            DataTableColumn(InfrastructureRuns.nameColumn, width: .share(1.2), sortable: false, measuredAs: .rowTitle, text: { $0.label.text }) { vm in
                HostLabelView(vm.label, style: .rowTitle)
            },
            DataTableColumn(InfrastructurePage.systemColumn, sortable: false) { $0.label.system?.word ?? "" },
            DataTableColumn(InfrastructureRuns.symphonyRunsColumn, sortable: false) { $0.symphonyRuns },
            DataTableColumn(InfrastructureRuns.githubJobsColumn, sortable: false) { $0.githubJobs },
            DataTableColumn(InfrastructureRuns.stateColumn, width: .share(1.6), sortable: false, text: { $0.state }) { vm in
                HStack(spacing: DesignTokens.Space.s2) {
                    StatusDot(vm.dot)
                    DataTableText(vm.state)
                }
            },
        ]
        return group(InfrastructureRuns.vmsTitle, rows: vms.count) {
            DataTable(InfrastructureRuns.vmsTitle, columns: columns, rows: vms, qaRowName: { "infrastructure-runs-vm-\($0.id)" })
        }
    }

    /// What a fitted column of hosts takes beyond their words.
    private static func labelExtra(_ labels: [HostLabel]) -> Double {
        labels.contains { $0.system != nil } ? HostLabelView.iconExtra(.body) : 0
    }

    /// A titled table, as tall as its rows: the page scrolls, not the table.
    private func group<Table: View>(_ title: String, rows: Int, @ViewBuilder table: () -> Table) -> some View {
        VStack(alignment: .leading, spacing: ZoneTitle.gap) {
            ZoneTitle(title)
            table()
                .frame(height: DesignTokens.Table.headerHeight + Double(rows) * DesignTokens.Table.rowHeight)
                .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous))
        }
    }

    /// A QA pass shows a screen to watch.
    static func watchable(_ run: InfrastructureRuns.Run) -> Bool { run.what == "QA" && run.hasShell }

    private func isSlow(_ seconds: Int, usual: Int?) -> Bool { usual.map { Double(seconds) > Double($0) * 1.5 } ?? false }

    private func clock(_ seconds: Int, slow: Bool) -> some View {
        Text(InfrastructureRuns.clock(seconds))
            .textStyle(.body)
            .fontWeight(slow ? .semibold : .regular)
            .monospacedDigit()
            .foregroundStyle(slow ? DesignTokens.Status.you.textColor.color : DesignTokens.TextColor.primary.color)
    }
}

/// One run's page: its head (back to every run, its name, Working or Slow and its step, Watch, Shell and where it comes
/// from), its steps each with its time beside its usual time, and its VM.
struct InfrastructureRunPageView: View {
    let run: InfrastructureRuns.Run
    let vm: HostLabel
    let elapsed: Int
    let actions: InfrastructureRunsActions

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.ProvidersPage.groupGap) {
            head
            HStack(alignment: .top, spacing: DesignTokens.ReposPage.columnGap) {
                VStack(alignment: .leading, spacing: ZoneTitle.gap) {
                    ZoneTitle(InfrastructureRuns.stepsTitle)
                    SettingsGroup {
                        ForEach(Array(run.steps.enumerated()), id: \.offset) { _, step in
                            stepRow(step)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                SettingsGroup {
                    SettingsRow(InfrastructureRuns.vmColumn, labelMinWidth: DesignTokens.HostLabel.rowLabelWidth) { HostLabelView(vm) }
                    if let repository = run.repository {
                        SettingsRow(InfrastructureRuns.repositoryLabel) { Text(repository).textStyle(.body) }
                    }
                }
                .frame(width: DesignTokens.ReposPage.listWidth)
            }
        }
    }

    private var slow: Bool { run.slow }

    private var head: some View {
        HStack(spacing: DesignTokens.Space.s3) {
            Button(InfrastructureRuns.backTitle) { actions.openRun(nil) }
                .directorButton(.quiet, size: .medium, glyph: "chevron.left")
                .fixedSize()
                .qaName("infrastructure-run-back")
            Text(InfrastructureRuns.heading(run)).textStyle(.heading).lineLimit(1)
            StatusDot(slow ? .you : .working, live: !slow)
            Text(slow ? InfrastructureRuns.slowWord : InfrastructureRuns.workingWord)
                .textStyle(.body)
                .foregroundStyle((slow ? DesignTokens.Status.you : DesignTokens.Status.working).textColor.color)
            Text(run.step).textStyle(.body).foregroundStyle(DesignTokens.TextColor.secondary.color).lineLimit(1)
            Spacer(minLength: DesignTokens.Space.s3)
            if InfrastructureRunsView.watchable(run) {
                Button(InfrastructureRuns.watchTitle) { actions.watch(run) }
                    .directorButton(.secondary, size: .medium, glyph: "play.display").fixedSize()
                    .qaName("infrastructure-run-page-watch")
            }
            if run.hasShell {
                Button(InfrastructureRuns.shellTitle) { actions.shell(run) }
                    .directorButton(.secondary, size: .medium, glyph: "terminal").fixedSize()
                    .qaName("infrastructure-run-page-shell")
            }
            Button(run.isGitHub ? InfrastructureRuns.openOnGitHubTitle : InfrastructureRuns.openTicketTitle) { actions.openOwner(run) }
                .directorButton(.secondary, size: .medium, glyph: "arrow.up.forward.square").fixedSize()
        }
    }

    /// A step: its mark, its title, a bar of its time against its usual time, its time and "usually".
    private func stepRow(_ step: InfrastructureRuns.Step) -> some View {
        let seconds = step.seconds.map { $0 + (step.state == .now ? elapsed : 0) }
        let late = step.slow || (seconds.flatMap { seconds in step.usualSeconds.map { Double(seconds) > Double($0) * 1.5 } } ?? false)
        return HStack(spacing: DesignTokens.Space.s3) {
            mark(step.state, late: late)
            Text(step.title).textStyle(.body).lineLimit(1)
                .foregroundStyle(step.state == .next ? DesignTokens.TextColor.secondary.color : DesignTokens.TextColor.primary.color)
            Spacer(minLength: DesignTokens.Space.s3)
            Text(seconds.map(InfrastructureRuns.clock) ?? "")
                .textStyle(.body).monospacedDigit()
                .fontWeight(late ? .semibold : .regular)
                .foregroundStyle(late ? DesignTokens.Status.you.textColor.color : DesignTokens.TextColor.primary.color)
            Text(InfrastructureRuns.usually(step.usualSeconds))
                .textStyle(.secondary).monospacedDigit()
                .foregroundStyle(DesignTokens.TextColor.secondary.color)
                .frame(minWidth: 96, alignment: .trailing)
        }
        .frame(minHeight: DesignTokens.Table.rowHeight)
        .padding(.horizontal, DesignTokens.Space.s3)
    }

    @ViewBuilder
    private func mark(_ state: InfrastructureRuns.Step.State, late: Bool) -> some View {
        switch state {
        case .done: Image(systemName: DesignTokens.Status.done.symbol).foregroundStyle(DesignTokens.Status.done.color.color)
        case .now: Image(systemName: DesignTokens.Status.working.symbol).foregroundStyle((late ? DesignTokens.Status.you : .working).color.color)
        case .next: Image(systemName: "circle").foregroundStyle(DesignTokens.TextColor.secondary.color)
        }
    }
}
