import SwiftUI
import SymphonyBarCore

// The Repos page's Infrastructure section (SY-9), as the prototype draws it (`docs/design/prototypes/repos-infrastructure`,
// Page = Repos, Section = Infrastructure): with no environment, the empty block and Add an Environment; then the three
// steps (the pool's accounts as List cards, the account's hosts or a new one with its region and size, the environment
// with its service tiles, its domain, its rollout and what it costs), each replacing the last; with environments, the
// head's Situation line, what an apply left (its steps, or its failure's cause), the environments one a line, and where
// production runs with its services' health. Built from the shared List card, Settings group, row and line, Button,
// Switch, Pop-up, Text field and Status dot. `RepoInfrastructure` (SymphonyBarCore) says what each holds.

/// What the section asks of whoever holds it.
public struct RepoInfrastructureActions {
    public var add: () -> Void
    public var edit: (InfrastructureEnvironment) -> Void
    public var cancel: () -> Void
    public var back: () -> Void
    public var next: () -> Void
    public var chooseAccount: (String) -> Void
    public var chooseHost: (String) -> Void
    public var chooseNewHost: (_ region: String?, _ size: String?) -> Void
    public var update: ((inout InfrastructureDraft) -> Void) -> Void
    public var save: () -> Void
    public var confirmDataLoss: () -> Void
    public var dismissDataLoss: () -> Void
    /// Settings › Infrastructure, where accounts and machines are added.
    public var openSettings: () -> Void
    /// Deploy… and Try Again… on an environment, by its id: the plan's sheet.
    public var openDeploy: (String) -> Void = { _ in }
    public var confirmDeploy: () -> Void = {}
    public var dismissDeploy: () -> Void = {}
    /// Move… on an environment, by its id: the move's sheet, on the first host it can go to.
    public var openMove: (String) -> Void = { _ in }
    public var chooseMoveTarget: (String) -> Void = { _ in }
    public var readMove: () -> Void = {}
    public var confirmMove: () -> Void = {}
    public var dismissMove: () -> Void = {}
    /// Stop the Move, by the move's id.
    public var stopMove: (String) -> Void = { _ in }
    /// Remove… on the old copy of an environment's data, by the environment's id: asks first.
    public var askRemoveOldCopy: (String) -> Void = { _ in }
    public var confirmRemoveOldCopy: () -> Void = {}
    public var dismissRemoveOldCopy: () -> Void = {}
    /// The live version's address, in the browser.
    public var openURL: (URL) -> Void = { _ in }

    public init(
        add: @escaping () -> Void = {}, edit: @escaping (InfrastructureEnvironment) -> Void = { _ in }, cancel: @escaping () -> Void = {},
        back: @escaping () -> Void = {}, next: @escaping () -> Void = {}, chooseAccount: @escaping (String) -> Void = { _ in },
        chooseHost: @escaping (String) -> Void = { _ in }, chooseNewHost: @escaping (String?, String?) -> Void = { _, _ in },
        update: @escaping ((inout InfrastructureDraft) -> Void) -> Void = { _ in }, save: @escaping () -> Void = {},
        confirmDataLoss: @escaping () -> Void = {}, dismissDataLoss: @escaping () -> Void = {}, openSettings: @escaping () -> Void = {}
    ) {
        self.add = add
        self.edit = edit
        self.cancel = cancel
        self.back = back
        self.next = next
        self.chooseAccount = chooseAccount
        self.chooseHost = chooseHost
        self.chooseNewHost = chooseNewHost
        self.update = update
        self.save = save
        self.confirmDataLoss = confirmDataLoss
        self.dismissDataLoss = dismissDataLoss
        self.openSettings = openSettings
    }

    /// Actions that do nothing, for a still picture.
    public static var none: RepoInfrastructureActions { RepoInfrastructureActions() }
}

/// What the section draws for one repository: the last read, the walk under way, and the last Save's state.
public struct RepoInfrastructureContent: Equatable {
    public var repository: String
    public var section: RepoInfrastructure?
    public var readError: InfrastructureReadError?
    public var flow: InfrastructureFlow?
    public var saving: Bool
    public var saveError: String?
    public var dataLoss: InfrastructureDataLoss?
    public var deploySheet: InfrastructureDeploySheet?
    public var moveSheet: InfrastructureMoveSheet?
    public var oldCopySheet: InfrastructureOldCopySheet?
    /// Why a move could not be stopped.
    public var stopRefusal: String?

    public init(
        repository: String, section: RepoInfrastructure?, readError: InfrastructureReadError? = nil, flow: InfrastructureFlow? = nil,
        saving: Bool = false, saveError: String? = nil, dataLoss: InfrastructureDataLoss? = nil, deploySheet: InfrastructureDeploySheet? = nil
    ) {
        self.repository = repository
        self.section = section
        self.readError = readError
        self.flow = flow
        self.saving = saving
        self.saveError = saveError
        self.dataLoss = dataLoss
        self.deploySheet = deploySheet
    }

    /// The same content, with the sheets of a move and of the old copy it left, and why a move could not be stopped.
    public func moving(_ sheet: InfrastructureMoveSheet?, oldCopy: InfrastructureOldCopySheet? = nil, stopRefusal: String? = nil) -> RepoInfrastructureContent {
        var content = self
        (content.moveSheet, content.oldCopySheet, content.stopRefusal) = (sheet, oldCopy, stopRefusal)
        return content
    }

    /// The same content, for the repository `key`.
    public func on(_ key: String) -> RepoInfrastructureContent {
        var content = self
        content.repository = key
        return content
    }
}

/// The section: the walk while one is under way, else the environments, else the empty block.
public struct RepoInfrastructureView: View {
    let content: RepoInfrastructureContent
    let actions: RepoInfrastructureActions

    public init(content: RepoInfrastructureContent, actions: RepoInfrastructureActions) {
        self.content = content
        self.actions = actions
    }

    public var body: some View {
        Group {
            if let section = content.section {
                if let flow = content.flow, flow.repository == content.repository {
                    InfrastructureWalkView(section: section, flow: flow, content: content, actions: actions)
                } else if section.environments(of: content.repository).isEmpty {
                    InfrastructureNoneView(add: actions.add)
                } else {
                    InfrastructureEnvironmentsView(section: section, repository: content.repository, stopRefusal: content.stopRefusal, actions: actions)
                }
            } else if let error = content.readError {
                SettingsGroup {
                    SettingsLine {
                        Text(Self.title(error))
                            .textStyle(.body)
                            .foregroundStyle(DesignTokens.TextColor.secondary.color)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .qaSection(QAElementNames.repoInfrastructure)
        .sheet(item: Binding(get: { content.dataLoss }, set: { if $0 == nil { actions.dismissDataLoss() } })) { loss in
            InfrastructureDataLossSheet(loss: loss, confirm: actions.confirmDataLoss, cancel: actions.dismissDataLoss)
                .pointerButtons()
        }
        .sheet(item: Binding(get: { content.deploySheet }, set: { if $0 == nil { actions.dismissDeploy() } })) { sheet in
            InfrastructureDeploySheetView(
                sheet: sheet, confirm: actions.confirmDeploy, cancel: actions.dismissDeploy, fix: { fix($0, of: sheet.environmentID) },
                checkAgain: { actions.openDeploy(sheet.environmentID) }
            )
                .pointerButtons()
        }
        .sheet(item: Binding(get: { content.moveSheet }, set: { if $0 == nil { actions.dismissMove() } })) { sheet in
            InfrastructureMoveSheetView(
                sheet: sheet, choose: actions.chooseMoveTarget, confirm: actions.confirmMove, cancel: actions.dismissMove, checkAgain: actions.readMove
            )
            .pointerButtons()
        }
        .sheet(item: Binding(get: { content.oldCopySheet }, set: { if $0 == nil { actions.dismissRemoveOldCopy() } })) { sheet in
            InfrastructureOldCopySheetView(sheet: sheet, confirm: actions.confirmRemoveOldCopy, cancel: actions.dismissRemoveOldCopy)
                .pointerButtons()
        }
    }

    /// Leaves the sheet for where a problem of the deploy is put right.
    private func fix(_ fix: InfrastructureProblem.Fix, of environmentID: String) {
        actions.dismissDeploy()
        switch fix {
        case .settings: actions.openSettings()
        case .environment:
            if let environment = content.section?.environments.environments.first(where: { $0.id == environmentID }) { actions.edit(environment) }
        }
    }

    /// Why the section can't be drawn.
    static func title(_ error: InfrastructureReadError) -> String {
        switch error {
        case .unsupported: EndpointPlaceholder.updateSymphony
        case .unreachable: "Symphony isn't answering."
        case let .failed(message): message
        }
    }
}

// MARK: - No environment

/// The empty block: the cloud, "No environment", what Add an Environment starts.
struct InfrastructureNoneView: View {
    let add: () -> Void

    var body: some View {
        VStack(spacing: DesignTokens.Space.s3) {
            Image(systemName: "cloud")
                .textStyle(.title)
                .foregroundStyle(DesignTokens.TextColor.secondary.color)
                .accessibilityHidden(true)
            Text(RepoInfrastructure.noEnvironmentTitle)
                .textStyle(.sentence)
                .foregroundStyle(DesignTokens.TextColor.primary.color)
                .accessibilityAddTraits(.isHeader)
            Text(RepoInfrastructure.noEnvironmentLine)
                .textStyle(.body)
                .foregroundStyle(DesignTokens.TextColor.secondary.color)
                .multilineTextAlignment(.center)
                .frame(maxWidth: DesignTokens.Measure.reading)
                .fixedSize(horizontal: false, vertical: true)
            Button(RepoInfrastructure.addEnvironmentTitle, action: add)
                .directorButton(.primary, glyph: "plus")
                .fixedSize()
                .qaPart("add-environment")
        }
        .padding(DesignTokens.RepoInfrastructure.emptyPadding)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: DesignTokens.RepoInfrastructure.tileRadius, style: .continuous)
                .strokeBorder(
                    DesignTokens.Surface.separator.color,
                    style: StrokeStyle(lineWidth: DesignTokens.RepoInfrastructure.edge, dash: DesignTokens.RepoInfrastructure.dash)
                )
        )
    }
}

// MARK: - The walk

/// The three steps, each replacing the last, under the stepper.
struct InfrastructureWalkView: View {
    let section: RepoInfrastructure
    let flow: InfrastructureFlow
    let content: RepoInfrastructureContent
    let actions: RepoInfrastructureActions

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.SettingsRow.groupsGap) {
            if !flow.draft.editing {
                InfrastructureStepper(current: flow.step)
            }
            switch flow.step {
            case .provider: provider
            case .host: host
            case .environment: environment
            }
        }
    }

    /// The accounts' and the hosts' cards (`.pgrid`, `.hgrid`): as many columns as fit cards 290 pt wide.
    private var cardGrid: InfrastructureCardGrid { InfrastructureCardGrid(minWidth: DesignTokens.RepoInfrastructure.cardMinWidth) }

    // MARK: Provider

    private var provider: some View {
        VStack(alignment: .leading, spacing: DesignTokens.SettingsRow.groupsGap) {
            VStack(alignment: .leading, spacing: ZoneTitle.gap) {
                ZoneTitle(RepoInfrastructure.hostsTitle)
                cardGrid {
                    ForEach(section.accountCards) { card in
                        ListCard(
                            ListCardContent(title: card.title, fact: card.from, status: card.status, statusLine: card.line, live: card.live),
                            selected: card.id == flow.draft.accountID,
                            wraps: true,
                            action: { actions.chooseAccount(card.id) }
                        )
                        .help(card.disabledReason == nil ? "\(card.hosts) · \(card.driver)" : "")
                        .disabledReason(card.disabledReason)
                        .qaName(QAElementNames.infrastructureAccount(card.id), selected: card.id == flow.draft.accountID)
                    }
                    ListCard(
                        ListCardContent(
                            title: RepoInfrastructure.addProviderTitle, status: .idle, statusLine: RepoInfrastructure.settingsPath
                        ),
                        wraps: true,
                        action: actions.openSettings
                    )
                    .qaName(QAElementNames.infrastructureAccount("add"))
                }
            }
            foot(back: nil) {
                Button(RepoInfrastructure.chooseHostTitle, action: actions.next)
                    .directorButton(.primary, disabledReason: section.chooseHostReason(flow.draft.accountID))
                    .fixedSize()
                    .qaPart("next")
            }
        }
    }

    // MARK: Host

    private var host: some View {
        let accountID = flow.draft.accountID ?? ""
        let account = section.account(accountID)?.account.name ?? ""
        let newHost = section.newHost(accountID)
        let isNew: Bool = if case .new? = flow.draft.host { true } else { false }
        return VStack(alignment: .leading, spacing: DesignTokens.SettingsRow.groupsGap) {
            VStack(alignment: .leading, spacing: ZoneTitle.gap) {
                ZoneTitle("Hosts on \(account)")
                cardGrid {
                    ForEach(section.hostCards(accountID)) { card in
                        ListCard(
                            ListCardContent(
                                title: card.name, fact: card.price, status: card.reporting ? .done : .idle, statusLine: card.line, live: card.reporting
                            ),
                            selected: flow.draft.existingHostID == card.id,
                            wraps: true,
                            action: { actions.chooseHost(card.id) }
                        )
                        .help(card.heartbeat)
                        .qaName(QAElementNames.infrastructureHost(card.id), selected: flow.draft.existingHostID == card.id)
                    }
                    if let newHost {
                        ListCard(
                            ListCardContent(title: newHost.title, fact: newPrice(newHost), status: .idle, statusLine: newHost.line),
                            selected: isNew,
                            wraps: true,
                            action: { actions.chooseNewHost(nil, nil) }
                        )
                        .qaName(QAElementNames.infrastructureHost("new"), selected: isNew)
                    } else {
                        ListCard(
                            ListCardContent(
                                title: RepoInfrastructure.addMachineTitle, status: .idle, statusLine: RepoInfrastructure.ownedSettingsPath
                            ),
                            wraps: true,
                            action: actions.openSettings
                        )
                        .qaName(QAElementNames.infrastructureHost("add-machine"))
                    }
                }
            }
            if let newHost, case let .new(region, size)? = flow.draft.host {
                SettingsGroup(newHost.title) {
                    if !newHost.regions.isEmpty {
                        SettingsRow("Region") {
                            PopUp(
                                nil, selection: Binding(get: { region ?? newHost.defaultRegion ?? "" }, set: { actions.chooseNewHost($0, size) }),
                                choices: newHost.regions.map { PopUpChoice($0, $0) }, size: .small, accessibilityLabel: "Region"
                            )
                            .fixedSize()
                        }
                    }
                    if !newHost.sizes.isEmpty {
                        SettingsRow("Size", help: newHost.sizes.first { $0.id == size }.flatMap(\.spec)) {
                            PopUp(
                                nil, selection: Binding(get: { size ?? "" }, set: { actions.chooseNewHost(region, $0) }),
                                choices: newHost.sizes.map { PopUpChoice($0.id, [$0.id, $0.price].compactMap { $0 }.joined(separator: " · ")) },
                                size: .small, accessibilityLabel: "Size"
                            )
                            .fixedSize()
                        }
                    }
                    SettingsLine {
                        Text(newHost.line)
                            .textStyle(.secondary)
                            .foregroundStyle(DesignTokens.TextColor.secondary.color)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            foot(back: RepoInfrastructure.backTitle) {
                Button(RepoInfrastructure.describeTitle, action: actions.next)
                    .directorButton(.primary, disabledReason: section.describeReason(flow.draft))
                    .fixedSize()
                    .qaPart("next")
            }
        }
    }

    /// The new host's price: the size picked, else the cheapest.
    private func newPrice(_ newHost: RepoInfrastructure.NewHost) -> String? {
        if case let .new(_, size?)? = flow.draft.host { return newHost.sizes.first { $0.id == size }?.price }
        return newHost.sizes.compactMap(\.price).first.map { "from \($0)" }
    }

    // MARK: Environment

    private var environment: some View {
        let draft = flow.draft
        return VStack(alignment: .leading, spacing: DesignTokens.SettingsRow.groupsGap) {
            SettingsGroup("Environment") {
                SettingsRow("Name") {
                    if draft.editing {
                        Text(draft.name)
                            .textStyle(.body)
                            .foregroundStyle(DesignTokens.TextColor.secondary.color)
                    } else {
                        PopUp(
                            nil, selection: binding(\.name), choices: section.names(for: flow.repository).map { PopUpChoice($0, $0) }, size: .small,
                            accessibilityLabel: "Name"
                        )
                        .fixedSize()
                    }
                }
            }
            VStack(alignment: .leading, spacing: ZoneTitle.gap) {
                ZoneTitle(RepoInfrastructure.servicesTitle)
                InfrastructureCardGrid(minWidth: DesignTokens.RepoInfrastructure.tileMinWidth) {
                    ForEach(InfrastructureCatalogue.allCases) { service in
                        InfrastructureServiceTile(service: service, draft: draft.services[service] ?? .init(on: false)) { change in
                            actions.update { draft in
                                var tile = draft.services[service] ?? .init(on: false)
                                change(&tile)
                                draft.services[service] = tile
                            }
                        }
                    }
                }
            }
            domain(draft)
            SettingsGroup("Rollout") {
                SettingsRow("Health path") {
                    DirectorTextField(nil, text: binding(\.healthPath), size: .small, mono: true)
                        .frame(width: DesignTokens.RepoInfrastructure.fieldWidth)
                }
                SettingsRow("Drain", help: RepoInfrastructure.drainLine) {
                    HStack(spacing: DesignTokens.Space.s2) {
                        DirectorTextField(nil, text: binding(\.drainSeconds), size: .small, mono: true)
                            .frame(width: DesignTokens.RepoInfrastructure.shortFieldWidth)
                        Text("s")
                            .textStyle(.body)
                            .foregroundStyle(DesignTokens.TextColor.secondary.color)
                    }
                }
            }
            if let cost = section.cost(draft) {
                SettingsGroup {
                    SettingsLine { InfrastructureCostLine(cost: cost) }
                }
                .qaName(QAElementNames.infrastructureCost)
            }
            foot(back: RepoInfrastructure.backTitle) {
                Button(RepoInfrastructure.saveTitle, action: actions.save)
                    .directorButton(.primary, disabledReason: content.saving ? "Saving…" : section.saveReason(draft))
                    .fixedSize()
                    .qaPart("save")
            }
            if let error = content.saveError {
                FieldFootnote(footnote: .error(error))
                    .textSelection(.enabled)
                    .qaPart("save-error")
            }
        }
    }

    private func domain(_ draft: InfrastructureDraft) -> some View {
        SettingsGroup("Domain") {
            SettingsRow("Domain") {
                DirectorTextField(
                    nil, text: binding(\.domainName), placeholder: section.domainAccount(draft.domainAccountID)?.zones.first ?? "", size: .small
                )
                .frame(width: DesignTokens.RepoInfrastructure.domainWidth)
            }
            if !section.domainAccounts.isEmpty {
                SettingsRow("Domain provider") {
                    InfrastructureDomainProvider(
                        check: section.domainCheck(draft.domainAccountID),
                        selection: Binding(get: { draft.domainAccountID ?? "" }, set: { id in actions.update { $0.domainAccountID = id } }),
                        choices: section.domainAccounts.map { PopUpChoice($0.id, $0.name) }
                    )
                }
            }
            SettingsRow("Proxied", help: draft.proxied ? RepoInfrastructure.proxiedOn : RepoInfrastructure.proxiedOff) {
                DirectorSwitch(isOn: Binding(get: { draft.proxied }, set: { on in actions.update { $0.proxied = on } }))
            }
        }
    }

    private func binding(_ path: WritableKeyPath<InfrastructureDraft, String>) -> Binding<String> {
        Binding(get: { flow.draft[keyPath: path] }, set: { value in actions.update { $0[keyPath: path] = value } })
    }

    /// Back (Cancel on the first step and on an edit), then the step's own button at the end.
    private func foot<Next: View>(back: String?, @ViewBuilder next: () -> Next) -> some View {
        HStack(spacing: DesignTokens.Space.s3) {
            if let back, !flow.draft.editing {
                Button(back, action: actions.back)
                    .directorButton(.quiet)
                    .fixedSize()
                    .qaPart("back")
            } else {
                Button(RepoInfrastructure.cancelTitle, action: actions.cancel)
                    .directorButton(.quiet)
                    .fixedSize()
                    .keyboardShortcut(.cancelAction)
                    .qaPart("cancel")
            }
            Spacer(minLength: 0)
            next()
        }
    }
}

/// The domain provider's pop-up, then its check's dot and line (`Checked 5 min ago`), drawn whole: the row's label
/// gives way before the line is cut.
struct InfrastructureDomainProvider: View {
    let check: (status: DesignTokens.Status, line: String)?
    let selection: Binding<String>
    let choices: [PopUpChoice<String>]

    var body: some View {
        HStack(spacing: DesignTokens.Space.s2) {
            PopUp(nil, selection: selection, choices: choices, size: .small, accessibilityLabel: "Domain provider")
                .fixedSize()
            if let check {
                StatusDot(check.status)
                Text(check.line)
                    .textStyle(.secondary)
                    .foregroundStyle(DesignTokens.TextColor.secondary.color)
                    .lineLimit(1)
                    .fixedSize()
            }
        }
    }
}

/// The cards or the tiles of a step in rows (`repeat(auto-fill, minmax(min, 1fr))`): as many columns as fit cells
/// `minWidth` wide, the columns sharing the width, and every cell of a row as tall as the row's tallest, so the
/// bottom edges line up.
struct InfrastructureCardGrid: Layout {
    var minWidth: Double
    var spacing: Double = DesignTokens.Space.s3

    /// How many columns, and how wide each, for `width`.
    func columns(_ width: Double) -> (count: Int, width: Double) {
        let count = max(1, Int(((width + spacing) / (minWidth + spacing)).rounded(.down)))
        return (count, max(0, (width - spacing * Double(count - 1)) / Double(count)))
    }

    private func rows(_ subviews: Subviews, width: Double) -> (columns: (count: Int, width: Double), heights: [Double]) {
        let columns = columns(width)
        let heights = stride(from: 0, to: subviews.count, by: columns.count).map { start in
            subviews[start ..< min(start + columns.count, subviews.count)]
                .map { Double($0.sizeThatFits(ProposedViewSize(width: columns.width, height: nil)).height) }
                .max() ?? 0
        }
        return (columns, heights)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        let width = Double(proposal.width ?? (minWidth * 2 + spacing))
        let heights = rows(subviews, width: width).heights
        let height = heights.reduce(0, +) + spacing * Double(max(0, heights.count - 1))
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        let (columns, heights) = rows(subviews, width: Double(bounds.width))
        var y = Double(bounds.minY)
        for (row, height) in heights.enumerated() {
            for column in 0 ..< columns.count {
                let index = row * columns.count + column
                guard index < subviews.count else { break }
                let x = Double(bounds.minX) + Double(column) * (columns.width + spacing)
                subviews[index].place(
                    at: CGPoint(x: x, y: y), anchor: .topLeading, proposal: ProposedViewSize(width: columns.width, height: height)
                )
            }
            y += height + spacing
        }
    }
}

/// Provider, Host, Environment: the steps passed, the one now and those next.
struct InfrastructureStepper: View {
    let current: InfrastructureStep

    var body: some View {
        let index = InfrastructureStep.allCases.firstIndex(of: current) ?? 0
        HStack(alignment: .top, spacing: DesignTokens.Space.s3) {
            ForEach(Array(InfrastructureStep.allCases.enumerated()), id: \.offset) { position, step in
                let state: (DesignTokens.Status?, String) = position < index ? (.done, "Chosen") : position == index ? (.working, "Now") : (nil, "Next")
                VStack(alignment: .leading, spacing: DesignTokens.Space.s1) {
                    HStack(spacing: DesignTokens.Space.s1) {
                        if position < index {
                            Image(systemName: "checkmark")
                                .foregroundStyle(DesignTokens.Status.done.tint)
                                .accessibilityHidden(true)
                        }
                        Text(step.title)
                            .textStyle(.rowTitle)
                            .foregroundStyle(position > index ? DesignTokens.TextColor.secondary.color : DesignTokens.TextColor.primary.color)
                    }
                    Capsule()
                        .fill(state.0?.tint ?? DesignTokens.Surface.separator.color)
                        .frame(height: DesignTokens.RepoInfrastructure.stepBar)
                    Text(state.1)
                        .textStyle(.secondary)
                        .foregroundStyle(DesignTokens.TextColor.secondary.color)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(step.title), \(state.1)")
            }
        }
        .qaName(QAElementNames.infrastructureStepper)
    }
}

/// A service of the catalogue as a tile: its glyph, its name and what it is with its switch, then its settings while it
/// is on.
struct InfrastructureServiceTile: View {
    let service: InfrastructureCatalogue
    let draft: InfrastructureDraft.ServiceDraft
    let change: ((inout InfrastructureDraft.ServiceDraft) -> Void) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.s3) {
            HStack(alignment: .top, spacing: DesignTokens.Space.s3) {
                Image(systemName: service.symbol)
                    .textStyle(.sentence)
                    .foregroundStyle(draft.on ? DesignTokens.ColorToken.accent.color : DesignTokens.TextColor.secondary.color)
                    .frame(width: DesignTokens.RepoInfrastructure.tileGlyph)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: DesignTokens.Space.s1) {
                    Text(service.title)
                        .textStyle(.rowTitle)
                        .foregroundStyle(DesignTokens.TextColor.primary.color)
                    Text(service.what)
                        .textStyle(.secondary)
                        .foregroundStyle(DesignTokens.TextColor.secondary.color)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: DesignTokens.Space.s2)
                DirectorSwitch(service.title, isOn: Binding(get: { draft.on }, set: { on in change { $0.on = on } }))
            }
            if draft.on, service.sized || service.hasDisk || service == .api {
                HStack(spacing: DesignTokens.Space.s3) {
                    if service.sized {
                        PopUp(
                            "Size", selection: Binding(get: { draft.size }, set: { size in change { $0.size = size } }),
                            choices: InfrastructureCatalogue.sizes.map { PopUpChoice($0.id, $0.title) }, size: .small,
                            accessibilityLabel: "\(service.title) size"
                        )
                        .fixedSize()
                    }
                    if service == .api {
                        HStack(spacing: DesignTokens.Space.s2) {
                            Text("Public cache")
                                .textStyle(.secondary)
                                .foregroundStyle(DesignTokens.TextColor.secondary.color)
                                .fixedSize()
                            DirectorSwitch("Public cache", isOn: Binding(get: { draft.publicCache }, set: { on in change { $0.publicCache = on } }))
                        }
                    }
                    if service.hasDisk {
                        HStack(spacing: DesignTokens.Space.s2) {
                            Text("Disk")
                                .textStyle(.secondary)
                                .foregroundStyle(DesignTokens.TextColor.secondary.color)
                                .fixedSize()
                            DirectorTextField(
                                nil,
                                text: Binding(get: { String(draft.diskGB) }, set: { text in if let gb = Int(text) { change { $0.diskGB = gb } } }),
                                size: .small, mono: true
                            )
                            .frame(width: DesignTokens.RepoInfrastructure.shortFieldWidth)
                            Text("GB")
                                .textStyle(.secondary)
                                .foregroundStyle(DesignTokens.TextColor.secondary.color)
                                .fixedSize()
                        }
                    }
                }
            }
        }
        .padding(DesignTokens.RepoInfrastructure.tilePadding)
        .frame(maxWidth: .infinity, minHeight: DesignTokens.RepoInfrastructure.tileMinHeight, maxHeight: .infinity, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: DesignTokens.RepoInfrastructure.tileRadius, style: .continuous)
                .fill(DesignTokens.Surface.content.color)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.RepoInfrastructure.tileRadius, style: .continuous)
                .strokeBorder(
                    draft.on ? DesignTokens.ColorToken.accent.color : DesignTokens.Surface.separator.color,
                    lineWidth: draft.on ? DesignTokens.RepoInfrastructure.onEdge : DesignTokens.RepoInfrastructure.edge
                )
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel(service.title)
        .qaName(QAElementNames.infrastructureTile(service.rawValue), selected: draft.on)
    }
}

// MARK: - The environments

/// The head's line with Edit… and Add an Environment…, the environments, each with what its last deploy came to, and
/// where production runs.
struct InfrastructureEnvironmentsView: View {
    let section: RepoInfrastructure
    let repository: String
    var stopRefusal: String? = nil
    let actions: RepoInfrastructureActions

    var body: some View {
        let featured = section.featured(repository)
        VStack(alignment: .leading, spacing: DesignTokens.SettingsRow.groupsGap) {
            InfrastructureHeadLine(
                situation: section.situation(repository), editable: featured ?? section.environments(of: repository).first,
                actions: actions
            )
            let rows = section.rows(repository)
            SettingsGroup(RepoInfrastructure.environmentsTitle) {
                ForEach(rows) { row in
                    VStack(alignment: .leading, spacing: 0) {
                        InfrastructureEnvironmentLine(row: row, rows: rows, deploy: { actions.openDeploy(row.id) })
                        ForEach(Array(row.notes.enumerated()), id: \.offset) { _, note in
                            InfrastructureNoteView(
                                note: note, stopRefusal: stopRefusal, stopMove: actions.stopMove, removeOldCopy: { actions.askRemoveOldCopy(row.id) }
                            )
                        }
                    }
                }
            }
            if let featured {
                SettingsGroup("Where \(featured.name) runs") {
                    ForEach(section.whereRows(featured)) { row in
                        SettingsRow(row.label, help: row.detail, labelMinWidth: DesignTokens.RepoInfrastructure.planLabelWidth) {
                            HStack(spacing: DesignTokens.Space.s2) {
                                if let status = row.status { StatusDot(status) }
                                if let url = row.url {
                                    Text(AttributedString(row.value, attributes: AttributeContainer().link(url)))
                                        .font(DesignTokens.TypeStyle.mono.font)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    .environment(\.openURL, OpenURLAction { url in
                                        actions.openURL(url)
                                        return .handled
                                    })
                                    .buttonPointer()
                                    .tint(DesignTokens.ColorToken.accent.color)
                                    .qaPart("open-address")
                                } else {
                                    Text(row.value)
                                        .font((row.mono ? DesignTokens.TypeStyle.mono : DesignTokens.TypeStyle.body).font)
                                        .foregroundStyle(DesignTokens.TextColor.secondary.color)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .textSelection(.enabled)
                                }
                                if row.movable {
                                    Button(InfrastructureMoveSheet.openTitle) { actions.openMove(featured.id) }
                                        .directorButton(.secondary, size: DesignTokens.ReposPage.rowControl)
                                        .fixedSize()
                                        .accessibilityLabel("Move \(featured.name) to another host")
                                        .qaPart("move")
                                }
                            }
                        }
                    }
                    let health = section.health(featured)
                    if !health.isEmpty {
                        SettingsRow("Services", labelMinWidth: DesignTokens.RepoInfrastructure.servicesLabelWidth) {
                            InfrastructureServicesLine(health: health)
                        }
                    }
                }
                .qaName(QAElementNames.infrastructureWhere)
            }
        }
    }
}

/// The head: where the environments stand, then Edit… and Add an Environment…. One layout whatever the situation
/// says: beside the buttons, cut short where it is long, or above them where the page is too narrow for both.
struct InfrastructureHeadLine: View {
    let situation: RepoInfrastructure.Situation?
    let editable: InfrastructureEnvironment?
    let actions: RepoInfrastructureActions

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: DesignTokens.Space.s3) {
                line.frame(idealWidth: DesignTokens.RepoInfrastructure.situationWidth, maxWidth: .infinity, alignment: .leading)
                buttons
            }
            VStack(alignment: .leading, spacing: DesignTokens.Space.s3) {
                line
                HStack(spacing: DesignTokens.Space.s3) {
                    Spacer(minLength: 0)
                    buttons
                }
            }
        }
    }

    private var line: some View {
        ZStack {
            if let situation {
                InfrastructureSituationLine(situation: situation)
                    .qaPart("situation")
            }
        }
    }

    @ViewBuilder private var buttons: some View {
        if let editable {
            Button(RepoInfrastructure.editTitle) { actions.edit(editable) }
                .directorButton(.secondary, size: DesignTokens.ReposPage.rowControl)
                .fixedSize()
                .help("Edit \(editable.name)")
                .accessibilityLabel("Edit \(editable.name)")
                .qaPart("edit-environment")
        }
        Button(RepoInfrastructure.addAnotherTitle, action: actions.add)
            .directorButton(.secondary, size: DesignTokens.ReposPage.rowControl, glyph: "plus")
            .fixedSize()
            .qaPart("add-environment")
    }
}

/// The situation on one line: its glyph and word, where (cut short first when the line is narrow), then who and when,
/// which always show.
struct InfrastructureSituationLine: View {
    let situation: RepoInfrastructure.Situation

    var body: some View {
        let tokens = DesignTokens.ProvidersPage.self
        let state = situation.state
        HStack(alignment: .firstTextBaseline, spacing: tokens.situationGap) {
            Image(systemName: state.status.symbol)
                .resizable()
                .scaledToFit()
                .frame(width: tokens.glyph, height: tokens.glyph)
                .foregroundStyle(state.status.tint)
                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + tokens.glyph / 4 }
            Text(state.word)
                .fontWeight(.semibold)
                .foregroundStyle(state.status.text)
                .fixedSize()
            if let cause = situation.cause, !cause.isEmpty {
                Text(cause)
                    .foregroundStyle(DesignTokens.TextColor.primary.color)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            if let age = situation.age {
                Text(age)
                    .foregroundStyle(DesignTokens.TextColor.secondary.color)
                    .fixedSize()
                    .layoutPriority(1)
            }
        }
        .textStyle(.body)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(state.spoken)
    }
}

/// The services of the live state on one line, each a whole chip: its glyph, its name and its health dot. Where the
/// line is too narrow for the names, each chip keeps its glyph and its dot, its name in its help and its spoken label;
/// a name never breaks.
struct InfrastructureServicesLine: View {
    let health: [RepoInfrastructure.ServiceHealth]

    var body: some View {
        ViewThatFits(in: .horizontal) {
            chips(named: true)
            chips(named: false)
        }
    }

    private func chips(named: Bool) -> some View {
        HStack(spacing: DesignTokens.RepoInfrastructure.servicesGap) {
            ForEach(health) { service in
                InfrastructureServiceChip(service: service, named: named)
            }
        }
        .fixedSize()
    }
}

/// One service of the live state (`.svc`): a raised capsule with the service's glyph, its name and its health dot.
struct InfrastructureServiceChip: View {
    let service: RepoInfrastructure.ServiceHealth
    var named = true

    var body: some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        HStack(spacing: tokens.serviceGap) {
            Image(systemName: service.service.symbol)
                .textStyle(.label)
                .foregroundStyle(DesignTokens.TextColor.secondary.color)
                .accessibilityHidden(true)
            if named {
                Text(service.service.title)
                    .textStyle(.label)
                    .foregroundStyle(DesignTokens.TextColor.primary.color)
                    .lineLimit(1)
            }
            StatusDot(service.status)
        }
        .padding(.leading, tokens.serviceLeading)
        .padding(.trailing, tokens.serviceTrailing)
        .frame(height: tokens.serviceHeight)
        .background(DesignTokens.Surface.raised.color, in: Capsule())
        .overlay(Capsule().strokeBorder(DesignTokens.Surface.separator.color, lineWidth: tokens.edge))
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(service.service.title), \(service.said)")
        .help(named ? service.said : "\(service.service.title): \(service.said)")
        .qaName(QAElementNames.infrastructureService(service.service.rawValue))
    }
}

/// What is said under an environment's line: a deploy's steps while it runs, what a failed one left, or what is not
/// done yet.
struct InfrastructureNoteView: View {
    let note: RepoInfrastructure.EnvironmentNote
    var stopRefusal: String? = nil
    var stopMove: (String) -> Void = { _ in }
    var removeOldCopy: () -> Void = {}

    @Environment(\.offscreenSnapshot) private var offscreenSnapshot

    var body: some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        VStack(alignment: .leading, spacing: DesignTokens.Space.s2) {
            switch note {
            case let .deploying(title, steps):
                head(title) { StatusDot(.working, live: true) }
                list(steps)
            case let .failed(title, age, steps, cause, output):
                head(title, age: age) { failureMark }
                list(steps)
                causeText(cause)
                if let output { outputText(output) }
            case let .moving(move):
                HStack(spacing: DesignTokens.Space.s3) {
                    head(move.title) { StatusDot(.working, live: true) }
                    if move.canStop { button(InfrastructureMove.stopTitle, part: "stop-move") { stopMove(move.id) } }
                }
                list(move.steps)
                if let stopRefusal { InfrastructureAttention(sentence: stopRefusal) }
            case let .oldCopy(sentence, removable):
                HStack(spacing: DesignTokens.Space.s3) {
                    head(sentence) {
                        if removable {
                            Image(systemName: "cylinder").foregroundStyle(DesignTokens.TextColor.secondary.color).accessibilityHidden(true)
                        } else {
                            InfrastructureWorkingMark()
                        }
                    }
                    if removable { button(InfrastructureOldCopySheet.openTitle, part: "remove-old-copy", removeOldCopy) }
                }
            case let .attention(sentence):
                InfrastructureAttention(sentence: sentence)
            }
        }
        .padding(.leading, DesignTokens.SettingsRow.horizontalPadding + tokens.noteInset)
        .padding(.trailing, DesignTokens.SettingsRow.horizontalPadding)
        .padding(.bottom, DesignTokens.SettingsRow.verticalPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .qaName(qaName)
    }

    private var qaName: String {
        switch note {
        case .deploying, .moving: QAElementNames.infrastructureSteps
        case .oldCopy: QAElementNames.infrastructureOldCopy
        case .failed, .attention: QAElementNames.infrastructureFailure
        }
    }

    private func button(_ title: String, part: String, _ action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .directorButton(.secondary, size: DesignTokens.ReposPage.rowControl)
            .fixedSize()
            .qaPart(part)
    }

    private func head(_ title: String, age: String? = nil, @ViewBuilder mark: () -> some View) -> some View {
        HStack(spacing: DesignTokens.Space.s2) {
            mark().frame(width: DesignTokens.RepoInfrastructure.stepMark)
            Text(title)
                .foregroundStyle(DesignTokens.TextColor.primary.color)
                .truncationMode(.middle)
            Spacer(minLength: DesignTokens.Space.s2)
            if let age { Text(age).foregroundStyle(DesignTokens.TextColor.secondary.color).fixedSize() }
        }
        .font(DesignTokens.TypeStyle.body.font)
        .lineLimit(1)
    }

    private func list(_ steps: [InfrastructureEnvironment.Step]) -> some View {
        ForEach(Array(steps.enumerated()), id: \.offset) { _, step in InfrastructureApplyStep(step: step) }
    }

    private var failureMark: some View {
        Image(systemName: DesignTokens.Status.problem.symbol)
            .foregroundStyle(DesignTokens.Status.problem.tint)
            .accessibilityHidden(true)
    }

    private func causeText(_ sentence: String) -> some View {
        Text(sentence)
            .textStyle(.body)
            .foregroundStyle(DesignTokens.TextColor.primary.color)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
    }

    /// What the step printed, its end first: what failed is said last. A long one scrolls.
    @ViewBuilder private func outputText(_ output: String) -> some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        let text = Text(output)
            .textStyle(.mono)
            .foregroundStyle(DesignTokens.TextColor.secondary.color)
            .frame(maxWidth: .infinity, alignment: .leading)
        if output.split(separator: "\n", omittingEmptySubsequences: false).count <= tokens.outputLines {
            text.fixedSize(horizontal: false, vertical: true).textSelection(.enabled).qaPart("output")
        } else if offscreenSnapshot {
            text.lineLimit(tokens.outputLines).truncationMode(.head)
        } else {
            ScrollView { text.textSelection(.enabled) }
                .defaultScrollAnchor(.bottom)
                .frame(height: tokens.outputMaxHeight)
                .qaPart("output")
        }
    }
}

/// What a person should know, behind the amber triangle.
struct InfrastructureAttention: View {
    let sentence: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Space.s2) {
            Image(systemName: DesignTokens.Status.problem.symbol)
                .foregroundStyle(DesignTokens.Status.you.tint)
                .accessibilityHidden(true)
                .frame(width: DesignTokens.RepoInfrastructure.stepMark)
            Text(sentence)
                .textStyle(.body)
                .foregroundStyle(DesignTokens.TextColor.primary.color)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
    }
}

/// A step of a deploy on one line: done with its time, the one now, the one that failed, or one to come. One that
/// says what it waits for takes the lines it needs.
struct InfrastructureApplyStep: View {
    let step: InfrastructureEnvironment.Step

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Space.s2) {
            Group {
                switch step.state {
                case .done:
                    Image(systemName: "checkmark").foregroundStyle(DesignTokens.Status.done.tint)
                case .failed:
                    Image(systemName: "xmark").foregroundStyle(DesignTokens.Status.problem.tint)
                case .current:
                    StatusDot(.working)
                case .pending:
                    StatusDot(.idle)
                }
            }
            .accessibilityHidden(true)
            .frame(width: DesignTokens.RepoInfrastructure.stepMark)
            .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + DesignTokens.RepoInfrastructure.stepMark / 4 }
            Text(step.title)
                .foregroundStyle(step.state == .current || step.state == .failed ? DesignTokens.TextColor.primary.color : DesignTokens.TextColor.secondary.color)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: DesignTokens.Space.s2)
            Text(step.state == .current ? "now" : step.seconds.map { "\($0) s" } ?? "")
                .foregroundStyle(DesignTokens.TextColor.secondary.color)
                .monospacedDigit()
                .fixedSize()
        }
        .font(DesignTokens.TypeStyle.secondary.font)
        .accessibilityElement(children: .combine)
        .accessibilityValue(step.state.rawValue)
    }
}

/// An environment on one line: its dot and name, its domain, its host, what serves, and Deploy…, or Try Again… after
/// a failed deploy; neither while one runs. The columns of `rows`, the lines it is among, start at one edge each, the
/// button's as wide in every state; a domain alone is cut short, in its middle, when the line is too narrow. The
/// version that serves is said where there is room.
struct InfrastructureEnvironmentLine: View {
    let row: RepoInfrastructure.EnvironmentRow
    let rows: [RepoInfrastructure.EnvironmentRow]
    var deploy: () -> Void = {}

    var body: some View {
        SettingsLine {
            ViewThatFits(in: .horizontal) {
                cells(\.versionedState)
                cells(\.state)
                cells(\.state, gap: DesignTokens.Space.s2)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(row.name)
        .qaName(QAElementNames.infrastructureEnvironment(row.name))
    }

    /// `content` as wide as the widest of `texts`, which it is one of.
    private func column(_ texts: [String], _ style: DesignTokens.TypeStyle, @ViewBuilder content: () -> some View) -> some View {
        ZStack(alignment: .leading) {
            ForEach(Array(Set(texts)).sorted(), id: \.self) { Text($0).textStyle(style).hidden().accessibilityHidden(true) }
            content()
        }
    }

    private func button(_ title: String, _ action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .directorButton(row.deployFirst ? .primary : .secondary, size: DesignTokens.ReposPage.rowControl)
            .fixedSize()
    }

    /// The cells `gap` apart, and the state at least `gap` from the host.
    func cells(_ state: KeyPath<RepoInfrastructure.EnvironmentRow, String>, gap: Double = DesignTokens.Space.s3) -> some View {
        HStack(spacing: gap) {
            HStack(spacing: DesignTokens.Space.s2) {
                StatusDot(row.status, live: row.live)
                column(rows.map(\.name), .rowTitle) {
                    Text(row.name).textStyle(.rowTitle).foregroundStyle(DesignTokens.TextColor.primary.color)
                }
                .fixedSize()
            }
            if rows.contains(where: { $0.domain != nil }) {
                column(rows.compactMap(\.domain), .mono) {
                    Text(row.domain ?? "").textStyle(.mono).foregroundStyle(DesignTokens.TextColor.secondary.color)
                }
                .truncationMode(.middle)
            }
            column(rows.map(\.host), .body) {
                Text(row.host).textStyle(.body).foregroundStyle(DesignTokens.TextColor.primary.color)
            }
            .fixedSize()
            .layoutPriority(1)
            Spacer(minLength: gap == DesignTokens.Space.s3 ? DesignTokens.Space.s2 : 0)
            ZStack(alignment: .trailing) {
                ForEach(Array(Set(rows.map { $0[keyPath: state] })).sorted(), id: \.self) { Text($0).hidden().accessibilityHidden(true) }
                Text(row[keyPath: state])
                    .foregroundStyle(row.status == .problem ? DesignTokens.Status.problem.text : DesignTokens.TextColor.secondary.color)
            }
            .textStyle(.body)
            .fixedSize()
            .layoutPriority(1)
            ZStack(alignment: .trailing) {
                button(RepoInfrastructure.tryAgainTitle, {}).hidden().accessibilityHidden(true)
                if let title = row.deployTitle { button(title, deploy).qaPart("deploy") }
            }
        }
        .lineLimit(1)
    }
}

// MARK: - The deploy's sheet

/// What a deploy would change, then Deploy or Cancel; or why it can't be deployed. Nothing changes before Deploy.
public struct InfrastructureDeploySheetView: View {
    let sheet: InfrastructureDeploySheet
    let confirm: () -> Void
    let cancel: () -> Void
    let fix: (InfrastructureProblem.Fix) -> Void
    let checkAgain: () -> Void

    public init(
        sheet: InfrastructureDeploySheet, confirm: @escaping () -> Void, cancel: @escaping () -> Void,
        fix: @escaping (InfrastructureProblem.Fix) -> Void = { _ in }, checkAgain: @escaping () -> Void = {}
    ) {
        self.sheet = sheet
        self.confirm = confirm
        self.cancel = cancel
        self.fix = fix
        self.checkAgain = checkAgain
    }

    public var body: some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        VStack(alignment: .leading, spacing: DesignTokens.Space.s5) {
            Text(sheet.title)
                .textStyle(.sentence)
                .foregroundStyle(DesignTokens.TextColor.primary.color)
                .accessibilityAddTraits(.isHeader)
            switch sheet.phase {
            case .reading:
                SettingsGroup {
                    SettingsLine {
                        HStack(spacing: DesignTokens.Space.s2) {
                            InfrastructureWorkingMark()
                            Text("Reading the repository and the images")
                                .textStyle(.body)
                                .foregroundStyle(DesignTokens.TextColor.secondary.color)
                        }
                    }
                }
            case .unanswered:
                SettingsGroup {
                    SettingsLine {
                        InfrastructureAttention(sentence: InfrastructureDeploySheet.unansweredSentence)
                    }
                }
            case let .ready(plan), let .starting(plan):
                if let unread = plan.unread {
                    InfrastructureAttention(sentence: unread.sentence(now: sheet.readAt))
                }
                SettingsGroup {
                    ForEach(plan.lines) { line in
                        SettingsRow(line.label, labelMinWidth: tokens.planLabelWidth) {
                            Text(line.value)
                                .font(DesignTokens.TypeStyle.body.font)
                                .foregroundStyle(DesignTokens.TextColor.secondary.color)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(line.value)
                                .textSelection(.enabled)
                        }
                    }
                }
                if !plan.commitLines.isEmpty {
                    SettingsGroup(InfrastructureDeployPlan.commitsTitle) {
                        ForEach(Array(plan.commitLines.enumerated()), id: \.offset) { _, title in
                            SettingsLine {
                                Text(title)
                                    .font(DesignTokens.TypeStyle.body.font)
                                    .foregroundStyle(DesignTokens.TextColor.secondary.color)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .help(title)
                            }
                        }
                    }
                }
            case let .refused(problems):
                SettingsGroup {
                    ForEach(Array(problems.enumerated()), id: \.offset) { _, problem in
                        SettingsLine {
                            HStack(spacing: DesignTokens.Space.s3) {
                                Image(systemName: DesignTokens.Status.problem.symbol)
                                    .foregroundStyle(DesignTokens.Status.problem.tint)
                                    .accessibilityHidden(true)
                                Text(problem.message)
                                    .textStyle(.body)
                                    .foregroundStyle(DesignTokens.TextColor.primary.color)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                if let place = problem.fix {
                                    Button(place.title) { fix(place) }
                                        .directorButton(.secondary, size: DesignTokens.ReposPage.rowControl)
                                        .fixedSize()
                                        .qaPart("fix-\(place.rawValue)")
                                }
                            }
                        }
                    }
                }
            }
            HStack(alignment: .top, spacing: DesignTokens.Space.s3) {
                Spacer(minLength: 0)
                // Once Deploy is pressed there is nothing left to cancel.
                if !starting {
                    Button(refused || unanswered ? InfrastructureDeploySheet.closeTitle : InfrastructureDeploySheet.cancelTitle, action: cancel)
                        .directorButton(.secondary)
                        .keyboardShortcut(.cancelAction)
                        .fixedSize()
                }
                if refused {
                    Button(InfrastructureDeploySheet.checkAgainTitle, action: checkAgain)
                        .directorButton(.primary)
                        .keyboardShortcut(.defaultAction)
                        .fixedSize()
                        .qaPart("check-again")
                } else if sheet.plan != nil, !unanswered {
                    // Return never presses it: one pressed again on Check Again would deploy a plan nobody read.
                    Button(InfrastructureDeploySheet.confirmTitle, action: confirm)
                        .directorButton(.primary, disabledReason: starting ? InfrastructureDeploySheet.startingReason : nil)
                        .fixedSize()
                        .qaPart("confirm-deploy")
                }
            }
        }
        .padding(tokens.sheetPadding)
        .frame(width: tokens.planWidth)
        .interactiveDismissDisabled(starting)
        .qaSection(QAElementNames.infrastructureDeploy)
    }

    private var refused: Bool { if case .refused = sheet.phase { true } else { false } }
    private var unanswered: Bool { if case .unanswered = sheet.phase { true } else { false } }
    private var starting: Bool { if case .starting = sheet.phase { true } else { false } }
}

// MARK: - The Save sheet

/// Save on a revision that loses data: the data named, then Save and Remove the Data or Cancel. Nothing is sent before
/// the confirmation.
public struct InfrastructureDataLossSheet: View {
    let loss: InfrastructureDataLoss
    let confirm: () -> Void
    let cancel: () -> Void

    public init(loss: InfrastructureDataLoss, confirm: @escaping () -> Void, cancel: @escaping () -> Void) {
        self.loss = loss
        self.confirm = confirm
        self.cancel = cancel
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.s5) {
            Text(loss.title)
                .textStyle(.sentence)
                .foregroundStyle(DesignTokens.TextColor.primary.color)
                .accessibilityAddTraits(.isHeader)
            SettingsGroup {
                ForEach(loss.lines, id: \.self) { line in
                    SettingsLine {
                        HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Space.s2) {
                            Image(systemName: DesignTokens.Status.problem.symbol)
                                .foregroundStyle(DesignTokens.Status.problem.tint)
                                .accessibilityHidden(true)
                            Text(line)
                                .textStyle(.body)
                                .foregroundStyle(DesignTokens.TextColor.primary.color)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            HStack(spacing: DesignTokens.Space.s3) {
                Spacer(minLength: 0)
                Button(InfrastructureDataLoss.cancelTitle, action: cancel)
                    .directorButton(.secondary)
                    .keyboardShortcut(.cancelAction)
                    .fixedSize()
                Button(InfrastructureDataLoss.confirmTitle, action: confirm)
                    .directorButton(.destructiveFilled)
                    .fixedSize()
                    .qaPart("confirm-data-loss")
            }
        }
        .padding(DesignTokens.RepoInfrastructure.sheetPadding)
        .frame(width: DesignTokens.RepoInfrastructure.sheetWidth)
        .qaSection(QAElementNames.infrastructureDataLoss)
    }
}

/// What the environment costs, under its rollout: "On a new cloud-bs1.small host on Magalu · main" with the price
/// and its date at the end, on one line as the prototype's shape state has it. Each part is drawn whole: where the
/// content is too narrow for both, the price goes under the host, whole (QA saw "· main" break onto a second line).
/// The glyph is 15 pt wide as the prototype's, and the gaps are set once (no stack spacing around the spacer), so the
/// line fits the laptop's content width.
struct InfrastructureCostLine: View {
    let cost: RepoInfrastructure.CostLine

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) {
                glyph
                    .padding(.trailing, DesignTokens.Space.s2)
                host
                Spacer(minLength: DesignTokens.Space.s3)
                price
            }
            VStack(alignment: .leading, spacing: DesignTokens.Space.s1) {
                HStack(spacing: DesignTokens.Space.s2) {
                    glyph
                    host
                }
                price
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var glyph: some View {
        Image(systemName: "server.rack")
            .textStyle(.label)
            .foregroundStyle(DesignTokens.TextColor.secondary.color)
            .accessibilityHidden(true)
    }

    private var host: some View {
        Text("On \(Text(cost.host).fontWeight(.semibold))")
            .textStyle(.body)
            .foregroundStyle(DesignTokens.TextColor.primary.color)
            .lineLimit(1)
            .fixedSize()
    }

    private var price: some View {
        Text(cost.cost)
            .textStyle(.secondary)
            .monospacedDigit()
            .foregroundStyle(DesignTokens.TextColor.secondary.color)
            .lineLimit(1)
            .fixedSize()
    }
}
