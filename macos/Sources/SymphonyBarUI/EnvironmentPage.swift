import SwiftUI
import SymphonyBarCore

// One environment: its name over where it runs and what is live, what needs attention, and in tabs its releases, its
// variables and what its services use.

struct EnvironmentPage: View {
    let section: RepoInfrastructure
    let environment: InfrastructureEnvironment
    let content: RepoInfrastructureContent
    let actions: RepoInfrastructureActions
    let scrolls: Bool
    let fix: (InfrastructureProblem.Fix) -> Void

    private var detail: EnvironmentDetail? { content.detail.flatMap { $0.environmentID == environment.id ? $0 : nil } }

    var body: some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        let card = section.card(environment)
        VStack(alignment: .leading, spacing: tokens.pageGap) {
            VStack(alignment: .leading, spacing: tokens.headFactsGap) {
                head(card)
                facts(card)
            }
            InfrastructureColumn(scrolls: scrolls) {
                VStack(alignment: .leading, spacing: tokens.pageGap) {
                    attention
                    // One that is being removed has nothing else left to do on it.
                    if environment.removal == nil { tabs(card) }
                    switch environment.removal == nil ? content.tab : .releases {
                    case .releases: releases
                    case .variables:
                        read { EnvironmentVariablesView(section: section, detail: $0, drafts: content.variableDrafts, actions: actions) }
                    case .metrics:
                        read { EnvironmentMetrics(rows: section.serviceRows($0.services, of: environment)) }
                    }
                }
            }
        }
    }

    private func head(_ card: RepoInfrastructure.EnvironmentCard) -> some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        return HStack(spacing: DesignTokens.Space.s3) {
            StatusDot(card.status, diameter: tokens.headDot)
            Text(card.name)
                .textStyle(.title)
                .foregroundStyle(DesignTokens.TextColor.primary.color)
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            EnvironmentMenuButton(card: card, actions: actions)
            if let latest = section.latestOffer(environment, detail: detail) {
                InfrastructureButton(
                    RepoInfrastructure.deployLatestTitle(latest.commit), kind: latest.primary ? .primary : .secondary, offReason: section.deployOffReason(environment)
                ) { actions.openDeploy(environment.id, latest.commit) }
                    .qaPart("deploy-latest")
            }
        }
        .frame(height: tokens.headHeight)
    }

    private func facts(_ card: RepoInfrastructure.EnvironmentCard) -> some View {
        FlowLayout(spacing: DesignTokens.Space.s8, lineSpacing: DesignTokens.Space.s1) {
            ForEach(card.hostnames, id: \.self) { EnvironmentAddressView(hostname: $0, opens: card.opens, actions: actions).frame(height: DesignTokens.RepoInfrastructure.factLineHeight) }
            if let host = card.host { HostLabelView(host, setsLineHeight: false).frame(height: DesignTokens.RepoInfrastructure.factLineHeight) }
            EnvironmentServingView(serving: card.serving).frame(height: DesignTokens.RepoInfrastructure.factLineHeight)
        }
    }

    private func tabs(_ card: RepoInfrastructure.EnvironmentCard) -> some View {
        SegmentedControl(
            environment.name, selection: Binding(get: { content.tab }, set: { actions.showTab($0) }),
            segments: EnvironmentTab.allCases.map { tab in
                Segment(tab, tab.title, count: tab == .variables ? card.missingVariables : 0, spokenCount: "\(card.missingVariables) missing")
            },
            width: DesignTokens.RepoInfrastructure.tabsWidth
        )
        .qaPart("tabs")
    }

    @ViewBuilder private var attention: some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        let attention = section.attention(environment)
        if !attention.isEmpty {
            InfrastructureBlock(title: RepoInfrastructure.attentionTitle) {
                ForEach(Array(attention.enumerated()), id: \.offset) { index, item in
                    if index > 0 { RowSeparator() }
                    InfrastructureProblemRow(
                        message: item.sentence, status: item.status,
                        button: item.removesOldCopy ? (InfrastructureOldCopySheet.openTitle, "remove-old-copy", { actions.askRemoveOldCopy(environment.id) }) : nil
                    )
                    if let output = item.output {
                        RowSeparator()
                        CommandOutput(output: output, leading: tokens.leadingPadding + tokens.stepMarkWidth + tokens.stepGap)
                    }
                }
            }
            .qaSection(QAElementNames.infrastructureAttention)
        }
    }

    /// What stood in the way of the last Try Again, or of stopping the move.
    private var problems: [InfrastructureProblem] {
        let refused = environment.runningMove == nil ? nil : content.stopRefusal
        return (content.retryProblems[environment.id] ?? []) + (refused.map { [InfrastructureProblem($0)] } ?? [])
    }

    @ViewBuilder private var releases: some View {
        if let progress = section.progress(environment, detail: detail) {
            ProgressBlock(
                progress: progress, problems: problems, retrying: content.retrying == environment.id, retry: {
                    switch progress.retry {
                    case .deployAgain?: actions.retryDeploy(environment.id)
                    case .removeAgain?: actions.openRemoval(environment.id)
                    case .endUndo?: actions.endUndo(environment.id)
                    case .stopMove?: environment.runningMove.map { actions.stopMove($0.id) }
                    case nil: break
                    }
                }, fix: fix
            )
        }
        if environment.removal == nil {
            read { detail in
                VersionsTable(
                    environmentID: environment.id, rows: section.versionRows(detail, of: environment, rerunProblems: content.rerunProblems),
                    problem: detail.versionsProblem, offReason: section.deployOffReason(environment), rerunning: content.rerunning, actions: actions
                )
            }
        }
    }

    /// What is drawn of the environment once it is read, or why it could not be.
    @ViewBuilder private func read(@ViewBuilder _ drawn: (EnvironmentDetail) -> some View) -> some View {
        if let detail {
            drawn(detail)
        } else if let error = content.detailError {
            InfrastructureCard { InfrastructureProblemRow(message: RepoInfrastructureView.sentence(error)) }
        } else {
            EmptyState(title: content.tab.readingTitle, symbol: content.tab.symbol, showsSpinner: true).frame(maxWidth: .infinity)
        }
    }
}

// MARK: - The releases

/// A deploy, a rollback, a move or a removal, step by step, or where it stopped with what its step printed.
private struct ProgressBlock: View {
    let progress: RepoInfrastructure.Progress
    let problems: [InfrastructureProblem]
    let retrying: Bool
    let retry: () -> Void
    let fix: (InfrastructureProblem.Fix) -> Void

    var body: some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        InfrastructureBlock(title: progress.title) {
            switch progress.retry {
            case .deployAgain?:
                InfrastructureButton(
                    RepoInfrastructure.tryAgainTitle, kind: .primary, size: .small, offReason: retrying ? RepoInfrastructure.deployingReason : progress.retryOffReason, action: retry
                )
                .qaPart("try-again")
            case .removeAgain?:
                InfrastructureButton(RepoInfrastructure.removeTitle, kind: .destructive, size: .small, offReason: progress.retryOffReason, action: retry)
                    .qaPart("remove-again")
            case .endUndo?:
                InfrastructureButton(RepoInfrastructure.endUndoTitle, kind: .secondary, size: .small, offReason: retrying ? RepoInfrastructure.deployingReason : nil, action: retry)
                    .qaPart("end-undo")
            case .stopMove?:
                InfrastructureButton(InfrastructureMove.stopTitle, size: .small, action: retry).qaPart("stop-move")
            case nil: EmptyView()
            }
        } content: {
            if !problems.isEmpty {
                InfrastructureProblemRows(problems: problems, fix: fix)
                RowSeparator()
            }
            if !progress.steps.isEmpty {
                VStack(spacing: 0) {
                    ForEach(Array(progress.steps.enumerated()), id: \.offset) { _, step in
                        InfrastructureStepRow(mark: Self.mark(step.state), title: step.title, time: step.state == .done ? step.seconds.map { "\($0) s" } : nil)
                    }
                }
                .padding(.vertical, tokens.stepsPadding)
            }
            if let cause = progress.cause {
                if !progress.steps.isEmpty { RowSeparator() }
                Text(cause)
                    .textStyle(.body)
                    .foregroundStyle(DesignTokens.TextColor.primary.color)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .padding(.vertical, DesignTokens.Space.s3)
                    .padding(.horizontal, tokens.leadingPadding)
            }
            if let output = progress.output {
                RowSeparator()
                CommandOutput(output: output)
            }
        }
        .qaSection(QAElementNames.infrastructureSteps)
    }

    private static func mark(_ state: InfrastructureEnvironment.Step.State) -> InfrastructureMark.Kind {
        switch state {
        case .done: .settled(true)
        case .failed: .settled(false)
        case .current: .now
        case .pending: .toCome
        }
    }
}

private struct VersionsTable: View {
    let environmentID: String
    let rows: [RepoInfrastructure.VersionRow]
    let problem: String?
    /// Why none of its buttons can be pressed.
    let offReason: String?
    /// The version whose build is being asked for again.
    let rerunning: String?
    let actions: RepoInfrastructureActions

    var body: some View {
        let columns = DesignTokens.RepoInfrastructure.versionColumns
        InfrastructureCard {
            ColumnsHeader(["Version", "Merged", "Migration", "", ""], columns: columns)
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                if index > 0 { RowSeparator() }
                ColumnsRow(columns: columns) {
                    VersionLine(hash: row.hash, title: row.title)
                    CellText(row.merged, quiet: true)
                    Text(row.migrations.first.map { row.migrations.count > 1 ? "\($0) +\(row.migrations.count - 1)" : $0 } ?? "")
                        .lineStyle(.mono)
                        .foregroundStyle(DesignTokens.TextColor.secondary.color)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(row.migrations.joined(separator: "\n"))
                    VersionStanding(row: row, actions: actions)
                    Group {
                        if let action = row.action {
                            InfrastructureButton(action == .deploy ? RepoInfrastructure.deployTitle : RepoInfrastructure.rollBackTitle, size: .small, offReason: offReason) {
                                actions.openDeploy(environmentID, row.commit)
                            }
                            .accessibilityLabel(action == .deploy ? "Deploy \(row.hash)…" : "Roll back to \(row.hash)…")
                        } else if row.reruns {
                            InfrastructureButton(
                                RepoInfrastructure.tryAgainTitle, size: .small, offReason: rerunning == row.commit ? RepoInfrastructure.askingGitHubReason : nil
                            ) { actions.rerunVersion(row.commit) }
                                .accessibilityLabel("Build \(row.hash) again")
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .trailing)
                }
                .qaName(QAElementNames.infrastructureVersion(row.hash))
                if let refusal = row.refusal { InfrastructureProblemRow(message: refusal) }
            }
            if let problem {
                RowSeparator()
                InfrastructureProblemRow(message: problem)
            }
        }
    }
}

/// Where a version stands, since when, and the run at GitHub that says so.
private struct VersionStanding: View {
    let row: RepoInfrastructure.VersionRow
    let actions: RepoInfrastructureActions

    var body: some View {
        HStack(spacing: DesignTokens.Space.s2) {
            word
                .help(row.explanation ?? "")
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(row.spoken)
            if let since = row.since { CellText(since, quiet: true).fixedSize() }
            if let url = row.url {
                Spacer(minLength: 0)
                IconButton("arrow.up.right.square", help: "Open the run of \(row.hash)", size: .small) { actions.openURL(url) }
            }
        }
    }

    @ViewBuilder private var word: some View {
        switch row.standing {
        case let .state(status, word): StateWord(status: status, word: word)
        case let .failed(check): StateWord(status: .problem, word: check, ending: "failed")
        case let .word(word): CellText(word)
        case let .quiet(word): CellText(word, quiet: true)
        // As wide as the other rows' glyphs, so its middle is theirs.
        case .reading: SpinnerMark().frame(width: DesignTokens.RepoInfrastructure.stateGlyph)
        }
    }
}

/// A version in a line: its hash and its title, cut to what is left.
struct VersionLine: View {
    let hash: String
    let title: String
    var day: String?

    var body: some View {
        HStack(spacing: DesignTokens.Space.s2) {
            Text(hash)
                .lineStyle(.mono)
                .foregroundStyle(DesignTokens.TextColor.primary.color)
                .fixedSize()
                .textSelection(.enabled)
            Text(title)
                .lineStyle(.body)
                .foregroundStyle(DesignTokens.TextColor.primary.color)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(title)
            if let day {
                Spacer(minLength: 0)
                Text(day)
                    .lineStyle(.body)
                    .foregroundStyle(DesignTokens.TextColor.secondary.color)
                    .monospacedDigit()
                    .fixedSize()
                    .padding(.leading, DesignTokens.Space.s2)
            }
        }
    }
}

// MARK: - What its services use

/// Each service on a card: its processor and its memory over the last day.
private struct EnvironmentMetrics: View {
    let rows: [RepoInfrastructure.ServiceRow]

    var body: some View {
        if rows.isEmpty {
            InfrastructureCard { InfrastructureQuietRow(text: RepoInfrastructure.notDeployedTitle) }
        } else {
            VStack(spacing: DesignTokens.RepoInfrastructure.cardGap) {
                ForEach(rows) { ServiceMetrics(row: $0) }
            }
        }
    }
}

private struct ServiceMetrics: View {
    let row: RepoInfrastructure.ServiceRow

    var body: some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        InfrastructureCard {
            HStack(alignment: .top, spacing: tokens.environmentColumnGap) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: tokens.dotGap) {
                        StatusDot(row.status)
                        Text(row.name).textStyle(.heading).foregroundStyle(DesignTokens.TextColor.primary.color).lineLimit(1)
                    }
                    .frame(minHeight: tokens.chartHeadHeight)
                    .help(row.health ?? "")
                    .accessibilityElement(children: .combine)
                    .accessibilityValue(row.health ?? "health not known")
                    if let storage = row.storage {
                        CellText("\(storage) stored", quiet: true).padding(.leading, DesignTokens.StatusDot.Size.regular.diameter + tokens.dotGap)
                    }
                }
                .frame(width: tokens.metricsNameWidth, alignment: .leading)
                if let cpu = row.cpu { UsageChart(title: "CPU", usage: cpu, name: "\(row.name) CPU") }
                if let memory = row.memory { UsageChart(title: "Memory", usage: memory, name: "\(row.name) memory") }
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, tokens.leadingPadding)
            .padding(.top, DesignTokens.Space.s3)
            .padding(.bottom, tokens.cardPadding)
        }
        .qaName(QAElementNames.infrastructureService(row.name))
    }
}
