import SwiftUI
import SymphonyBarCore

// The page that makes an environment, or edits one: its name and its addresses, a card for each service with its memory
// limit, a card for each host with what the environment leaves on it, and beside them the summary with its checks and
// the button. Symphony answers the checks; `EnvironmentForm` (SymphonyBarCore) says what each line holds.

struct EnvironmentFormView: View {
    let form: EnvironmentForm
    let actions: RepoInfrastructureActions
    let scrolls: Bool
    @State private var hoveredService: String?
    @Environment(\.repoInfrastructureStill) private var still

    var body: some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        VStack(alignment: .leading, spacing: tokens.pageGap) {
            InfrastructurePageHead(title: form.title) {
                InfrastructureButton("Cancel", kind: .quiet, action: actions.closeForm)
            }
            if let problem = form.setupProblem {
                InfrastructureCard { InfrastructureProblemRow(message: problem, button: (InfrastructureDeploySheet.checkAgainTitle, "check-again", actions.askAgain)) }
            } else if form.setup != nil {
                HStack(alignment: .top, spacing: tokens.formGap) {
                    InfrastructureColumn(scrolls: scrolls) {
                        VStack(alignment: .leading, spacing: tokens.formGap) {
                            identity
                            services
                            hosts
                        }
                    }
                    EnvironmentSummary(form: form, actions: actions)
                        .frame(width: tokens.summaryWidth)
                }
                .held(form.saving)
            }
        }
        .qaSection(QAElementNames.environmentForm)
    }

    // MARK: Name and addresses

    private var identity: some View {
        InfrastructureCard {
            FieldRow("Name", problem: form.nameProblem) {
                DirectorTextField(
                    nil, text: Binding(get: { form.name }, set: { name in actions.changeForm { $0.write(name: name) } }), size: .small,
                    disabledReason: form.setup?.nameFixed == true ? "An environment keeps its name" : nil, drawsFootnote: false,
                    invalid: form.nameProblem != nil
                )
                .controlLabel("Name")
                .frame(width: DesignTokens.RepoInfrastructure.nameWidth)
                .qaPart("name")
            }
            ForEach(form.servedWebApps) { service in
                RowSeparator()
                FieldRow(form.addressLabel(service.name), problem: form.addressProblem(service.name)) { address(service.name) }
            }
        }
    }

    private func address(_ service: String) -> some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        let address = form.addresses[service]
        let domain = address?.domain ?? ""
        return HStack(spacing: tokens.addressGap) {
            DirectorTextField(
                nil, text: Binding(get: { address?.subdomain ?? "" }, set: { subdomain in actions.changeForm { $0.write(subdomain: subdomain, of: service) } }),
                size: .small, joined: true, drawsFootnote: false, invalid: form.addressProblem(service) != nil
            )
            .controlLabel("Subdomain of \(service)")
            .frame(width: tokens.subdomainWidth)
            .qaPart("subdomain-\(service)")
            ChoicePopUp(
                label: "Domain of \(service)", prefix: ".", value: domain, joined: true, drawnOpen: still.openMenu == .domain(service),
                items: (form.setup?.domains ?? []).map { option in
                    MenuItem(option.name, checked: option.name == domain) { actions.changeForm { $0.choose(domain: option.name, of: service) } }
                }
            )
        }
    }

    // MARK: Services

    private var services: some View {
        let hovered = still.hoveredService ?? hoveredService
        let kin = hovered.map(form.kin) ?? []
        return FormSection("Services") {
            CardGrid(minWidth: DesignTokens.RepoInfrastructure.cardMinWidth, spacing: DesignTokens.RepoInfrastructure.cardGap) {
                ForEach(form.services) { service in
                    ServiceCard(form: form, service: service, kin: kin.contains(service.name), actions: actions)
                        .onHover { inside in
                            if inside { hoveredService = service.name } else if hoveredService == service.name { hoveredService = nil }
                        }
                }
            }
        }
    }

    // MARK: Hosts

    @ViewBuilder private var hosts: some View {
        if let check = form.check {
            FormSection("Host") {
                if check.hosts.isEmpty {
                    InfrastructureCard {
                        InfrastructureProblemRow(
                            message: "No host can run an environment", status: .you,
                            button: (InfrastructureProblem.Fix.settings.title, "fix-settings", actions.openSettings)
                        )
                    }
                } else {
                    CardGrid(minWidth: DesignTokens.RepoInfrastructure.cardMinWidth, spacing: DesignTokens.RepoInfrastructure.cardGap) {
                        ForEach(check.hosts) { host in
                            HostCard(
                                host: host, chosen: host.id == form.hostID,
                                choose: host.selectable && form.setup?.hostFixed != true ? { actions.changeForm { $0.choose(host: host.id) } } : nil
                            )
                        }
                    }
                }
            }
        }
    }
}

/// A part of the form: its title over its cards.
private struct FormSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        VStack(alignment: .leading, spacing: tokens.sectionGap - tokens.titleTop) {
            Text(title)
                .textStyle(.heading)
                .padding(.top, tokens.titleTop)
                .foregroundStyle(DesignTokens.TextColor.primary.color)
                .padding(.horizontal, tokens.sectionInset)
                .accessibilityAddTraits(.isHeader)
            content
        }
    }
}

/// A row's label, and at the right what is wrong with the field, then the field.
private struct FieldRow<Field: View>: View {
    let label: String
    let problem: String?
    @ViewBuilder let field: Field

    init(_ label: String, problem: String?, @ViewBuilder field: () -> Field) {
        self.label = label
        self.problem = problem
        self.field = field()
    }

    var body: some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        HStack(spacing: tokens.fieldRowGap) {
            RowLabel(label)
            Spacer(minLength: 0)
            HStack(spacing: DesignTokens.Space.s2) {
                if let problem {
                    Text(problem)
                        .lineStyle(.secondary)
                        .foregroundStyle(DesignTokens.Status.problem.text)
                        .lineLimit(1)
                }
                field
            }
        }
        .padding(.horizontal, tokens.leadingPadding)
        .frame(minHeight: tokens.fieldRowHeight)
    }
}

/// A row's label in the form and on the sheets.
struct RowLabel: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        Text(text)
            .font(DesignTokens.TypeStyle.font(size: DesignTokens.TypeStyle.body.size, weight: tokens.labelWeight))
            .foregroundStyle(DesignTokens.TextColor.primary.color)
            .lineLimit(1)
    }
}

/// A small pop-up at the end of a row.
private struct ChoicePopUp: View {
    let label: String
    /// Before the value, in the quiet colour.
    var prefix: String?
    let value: String
    var joined = false
    var offReason: String?
    let drawnOpen: Bool
    let items: [MenuItem]

    var body: some View {
        let width = DesignTokens.RepoInfrastructure.limitMenuWidth
        MenuTrigger(
            content: .popUp(label: prefix, value: value), size: .small, quiet: false, alignment: .trailing, label: label, drawnOpen: drawnOpen,
            role: .popUpButton, spokenValue: value, reason: offReason, menuMinWidth: width, joined: joined
        ) { (items, items.firstIndex { $0.checked == true }) }
        .reasonTip(offReason)
        .floating(drawnOpen, .underTrailing) { MenuList(items: items, minWidth: width) }
    }
}

// MARK: - A service

private struct ServiceCard: View {
    let form: EnvironmentForm
    let service: EnvironmentSetup.Service
    /// The service under the pointer depends on it, or it depends on that one.
    let kin: Bool
    let actions: RepoInfrastructureActions
    @Environment(\.repoInfrastructureStill) private var still

    var body: some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        let on = form.isOn(service)
        let name = service.name
        let shape = RoundedRectangle(cornerRadius: tokens.radius, style: .continuous)
        let users = form.users(of: name)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: DesignTokens.Space.s2) {
                CardGlyph(service.kind.symbol, color: on ? DesignTokens.ColorToken.accentText.color : DesignTokens.TextColor.tertiary.color)
                Text(name)
                    .lineStyle(.heading)
                    .foregroundStyle((on ? DesignTokens.TextColor.primary : DesignTokens.TextColor.tertiary).color)
                    .lineLimit(1)
                Spacer(minLength: 0)
                DirectorSwitch(name, isOn: Binding(get: { on }, set: { _ in actions.changeForm { $0.toggle(webApp: name) } }))
                    .reasonTip(form.switchReason(name), drawnShown: still.reasonTip == name)
            }
            .padding([.horizontal, .top], tokens.cardPadding)
            .padding(.bottom, DesignTokens.Space.s3)
            VStack(spacing: 0) {
                if !service.stack.isEmpty { fact("Stack") { tags(service.stack) } }
                if !service.needs.isEmpty { fact("Depends on") { tags(service.needs, withGlyphs: true) } }
                if !users.isEmpty { fact("Used by") { tags(users, withGlyphs: true) } }
                if on {
                    fact("Memory limit") {
                        ChoicePopUp(
                            label: "\(name) memory limit", value: MemoryText.limit(limit), offReason: service.memoryFixedReason,
                            drawnOpen: still.openMenu == .memoryLimit(name), items: limitItems
                        )
                    }
                    if let storageLimit = form.storageLimitsMB[name] {
                        fact("Size limit") {
                            ChoicePopUp(
                                label: "\(name) size limit", value: MemoryText.limit(storageLimit), drawnOpen: still.openMenu == .storageLimit(name),
                                items: storageLimitItems(storageLimit)
                            )
                        }
                    }
                }
            }
            .padding(.horizontal, tokens.cardPadding)
            .padding(.bottom, DesignTokens.Space.s2)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(shape.fill(DesignTokens.Surface.content.color))
        .edgeHighlight(shape)
        .outerRing(kin ? DesignTokens.ColorToken.accent.color : .clear, width: tokens.kinRing, shape: shape)
        .elevation(.level1, in: shape)
        .accessibilityElement(children: .contain)
        .qaName(QAElementNames.infrastructureService(name))
    }

    private var limit: Int { form.memoryLimitsMB[service.name] ?? service.memoryMB }

    /// The limits Symphony offers, and the one it has when it is none of them.
    private var limitItems: [MenuItem] {
        let steps = form.setup?.memoryStepsMB ?? []
        return (steps.contains(limit) ? steps : (steps + [limit]).sorted()).map { step in
            MenuItem(MemoryText.limit(step), checked: step == limit) { actions.changeForm { $0.choose(memoryMB: step, of: service.name) } }
        }
    }

    private func storageLimitItems(_ limit: Int) -> [MenuItem] {
        form.storageLimitStepsMB(of: service.name).map { step in
            MenuItem(MemoryText.limit(step), checked: step == limit) { actions.changeForm { $0.choose(storageLimitMB: step, of: service.name) } }
        }
    }

    private func fact<Value: View>(_ label: String, @ViewBuilder value: () -> Value) -> some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        return HStack(spacing: 0) {
            Text(label)
                .lineStyle(.secondary)
                .foregroundStyle((form.isOn(service) ? DesignTokens.TextColor.secondary : DesignTokens.TextColor.tertiary).color)
                .frame(width: tokens.factLabelWidth, alignment: .leading)
            value().frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.top, HairlineDivider.thickness)
        .frame(minHeight: tokens.factHeight)
        .overlay(alignment: .top) { HairlineDivider() }
    }

    private func tags(_ names: [String], withGlyphs: Bool = false) -> some View {
        TrailingFlow(spacing: DesignTokens.RepoInfrastructure.tagGap) {
            ForEach(names, id: \.self) { name in
                ServiceTag(
                    name: name, symbol: withGlyphs ? (form.services.first { $0.name == name }?.kind ?? .service).symbol : nil, off: !form.isOn(service)
                )
            }
        }
    }
}

private struct ServiceTag: View {
    let name: String
    let symbol: String?
    let off: Bool

    var body: some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        let shape = RoundedRectangle(cornerRadius: tokens.tagRadius, style: .continuous)
        HStack(spacing: tokens.tagGap) {
            if let symbol {
                Image(systemName: symbol)
                    .resizable()
                    .scaledToFit()
                    .frame(width: tokens.tagGlyph, height: tokens.tagGlyph)
                    .foregroundStyle(DesignTokens.TextColor.secondary.color)
                    .accessibilityHidden(true)
            }
            Text(name)
                .font(DesignTokens.TypeStyle.font(size: DesignTokens.TypeStyle.secondary.size, weight: tokens.tagWeight))
                .foregroundStyle((off ? DesignTokens.TextColor.tertiary : DesignTokens.TextColor.primary).color)
                .lineLimit(1)
        }
        .padding(.horizontal, tokens.tagPadding)
        .frame(height: tokens.tagHeight)
        .background(shape.fill(DesignTokens.Surface.raised.color))
        .overlay(shape.strokeBorder(DesignTokens.Surface.separator.color, lineWidth: HairlineDivider.thickness))
        .fixedSize()
    }
}

/// A card's glyph, in its box.
private struct CardGlyph: View {
    let symbol: String
    let color: Color

    init(_ symbol: String, color: Color) {
        self.symbol = symbol
        self.color = color
    }

    var body: some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        Image(systemName: symbol)
            .resizable()
            .scaledToFit()
            .frame(width: tokens.cardGlyphDrawn, height: tokens.cardGlyphDrawn)
            .frame(width: tokens.cardGlyph, height: tokens.cardGlyph)
            .foregroundStyle(color)
            .accessibilityHidden(true)
    }
}

// MARK: - A host

private struct HostCard: View {
    let host: EnvironmentHostRoom
    let chosen: Bool
    /// Nil when it can't be chosen.
    let choose: (() -> Void)?
    @State private var hovered = false
    @Environment(\.repoInfrastructureStill) private var still

    var body: some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        let shape = RoundedRectangle(cornerRadius: tokens.radius, style: .continuous)
        let lit = choose != nil && (hovered || still.hoveredHost == host.name)
        BareButton { choose?() } label: {
            VStack(alignment: .leading, spacing: DesignTokens.Space.s3) {
                head
                MemoryBar(host: host)
                VStack(spacing: 0) {
                    ForEach(Array(host.parts.enumerated()), id: \.offset) { _, part in HostPartRow(part: part) }
                }
            }
            .padding(tokens.cardPadding)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(shape.fill((lit ? DesignTokens.Surface.raised : DesignTokens.Surface.content).color))
            .modifier(HostCardEdge(chosen: chosen, shape: shape))
            .contentShape(shape)
        }
        .allowsHitTesting(choose != nil)
        .onHover { hovered = $0 }
        .accessibilityLabel(([host.name, host.machine, host.spec].compactMap { $0 } + host.parts.map { "\($0.label), \($0.amount)" }).joined(separator: ", "))
        .accessibilityAddTraits(chosen ? .isSelected : [])
        .accessibilityHint(choose == nil && !chosen ? "It can't be chosen" : "")
        .qaName(QAElementNames.infrastructureHost(host.name), selected: chosen)
    }

    private var head: some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        return VStack(alignment: .leading, spacing: tokens.hostLineGap) {
            HStack(spacing: DesignTokens.Space.s2) {
                HostLabelView(HostLabel(host.name, system: host.system), style: .heading)
                Spacer(minLength: 0)
                if chosen {
                    Image(systemName: DesignTokens.Status.done.symbol)
                        .resizable()
                        .scaledToFit()
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(DesignTokens.ColorToken.textOnAccent.color, DesignTokens.ColorToken.accent.color)
                        .frame(width: tokens.cardGlyphDrawn, height: tokens.cardGlyphDrawn)
                        .frame(width: tokens.cardGlyph, height: tokens.cardGlyph)
                        .accessibilityHidden(true)
                }
            }
            HStack(spacing: DesignTokens.HostLabel.gap) {
                if let machine = host.machine {
                    if let system = host.machineSystem { HostSystemIcon(system, textSize: DesignTokens.TypeStyle.secondary.size) }
                    Text(machine)
                }
                if let spec = host.spec {
                    Text(spec)
                        .foregroundStyle(DesignTokens.TextColor.tertiary.color)
                        .padding(.leading, host.machine == nil ? 0 : tokens.specLeading)
                }
            }
            .textStyle(.secondary)
            .foregroundStyle(DesignTokens.TextColor.secondary.color)
            .lineLimit(1)
        }
    }
}

/// A host's card at rest, or chosen: the accent's ring with its halo in place of the card's own edge.
private struct HostCardEdge: ViewModifier {
    let chosen: Bool
    let shape: RoundedRectangle

    func body(content: Content) -> some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        if chosen {
            content
                .outerRing(DesignTokens.ColorToken.accent.color, width: tokens.selectionRing, shape: shape)
                .outerRing(DesignTokens.ColorToken.accentTint.color, width: tokens.selectionHalo, gap: tokens.selectionRing, shape: shape)
        } else {
            content.edgeHighlight(shape).elevation(.level1, in: shape)
        }
    }
}

/// The host's memory from one end to the other, a part of its colour each.
private struct MemoryBar: View {
    let host: EnvironmentHostRoom

    var body: some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        let parts = host.parts.filter { ![.left, .missing].contains($0.owner) && $0.megabytes > 0 }
        let shape = RoundedRectangle(cornerRadius: tokens.barRadius, style: .continuous)
        ZStack(alignment: .leading) {
            shape.fill(DesignTokens.Surface.sunken.color)
            shape.strokeBorder(DesignTokens.Surface.separator.color, lineWidth: HairlineDivider.thickness)
            GeometryReader { geometry in
                let wanted = parts.map { host.share($0) * geometry.size.width }
                let room = geometry.size.width - tokens.barGap * Double(max(0, parts.count - 1))
                let scale = min(1, room / max(1, wanted.reduce(0, +)))
                HStack(spacing: tokens.barGap) {
                    ForEach(Array(zip(parts, wanted).enumerated()), id: \.offset) { _, part in
                        part.0.owner.fill(fits: host.fits).frame(width: part.1 * scale)
                    }
                }
            }
        }
        .frame(height: tokens.barHeight)
        .clipShape(shape)
        .accessibilityHidden(true)
    }
}

extension EnvironmentHostRoom.Part.Owner {
    /// What it is drawn in, in the bar and beside its words.
    @MainActor func fill(fits: Bool) -> Color {
        switch self {
        case .environment: DesignTokens.ChartSeries.series4.color
        case .thisEnvironment: (fits ? DesignTokens.ColorToken.accent : .statusProblem).color
        case .tickets: DesignTokens.RepoInfrastructure.ticketsFill.color
        case .left, .missing: DesignTokens.Surface.sunken.color
        }
    }
}

/// A line under the bar: whose memory, and how much.
private struct HostPartRow: View {
    let part: EnvironmentHostRoom.Part

    var body: some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        let total = part.owner == .left || part.owner == .missing
        let swatch = RoundedRectangle(cornerRadius: tokens.partSwatchRadius, style: .continuous)
        HStack(spacing: DesignTokens.Space.s2) {
            if part.owner != .missing {
                swatch.fill(part.owner.fill(fits: true))
                    .overlay { if part.owner == .left { swatch.strokeBorder(DesignTokens.Surface.strong.color, lineWidth: HairlineDivider.thickness) } }
                    .frame(width: tokens.partSwatch, height: tokens.partSwatch)
            }
            Text(part.label)
                .foregroundStyle(labelColor)
                .fontWeight(total ? .semibold : nil)
                .lineLimit(1)
            Spacer(minLength: 0)
            Text(part.amount)
                .foregroundStyle(part.owner == .missing ? DesignTokens.Status.problem.text : DesignTokens.TextColor.primary.color)
                .fontWeight(total ? .semibold : .medium)
                .monospacedDigit()
                .fixedSize()
        }
        .lineStyle(.body)
        .padding(.top, total ? tokens.totalGap : 0)
        .frame(minHeight: tokens.partHeight)
        .overlay(alignment: .top) { if total { HairlineDivider() } }
        .padding(.top, total ? tokens.totalGap : 0)
    }

    private var labelColor: Color {
        switch part.owner {
        case .missing: DesignTokens.Status.problem.text
        case .left: DesignTokens.TextColor.primary.color
        case .tickets where part.fewerTickets: DesignTokens.Status.you.text
        default: DesignTokens.TextColor.secondary.color
        }
    }
}

// MARK: - The summary

private struct EnvironmentSummary: View {
    let form: EnvironmentForm
    let actions: RepoInfrastructureActions

    var body: some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        let shape = RoundedRectangle(cornerRadius: tokens.radius, style: .continuous)
        VStack(spacing: 0) {
            if let check = form.check {
                line("Services", "\(check.serviceCount)")
                line("Memory", MemoryText.gigabytes(check.memoryMB))
                line("Host") { if let host = form.hostLabel { HostLabelView(host, setsLineHeight: false) } }
                if !form.verdicts.isEmpty {
                    VStack(spacing: 0) {
                        ForEach(Array(form.verdicts.enumerated()), id: \.offset) { _, verdict in
                            InfrastructureStepRow(mark: .settled(verdict.settled), title: verdict.sentence, padding: tokens.summaryPadding)
                        }
                    }
                    .padding(.vertical, tokens.stepsPadding)
                    .padding(.top, HairlineDivider.thickness)
                    .background(DesignTokens.Surface.raised.color.opacity(tokens.checksFill))
                    HairlineDivider()
                }
            }
            if let problem = form.saveProblem {
                InfrastructureProblemRow(message: problem, padding: tokens.summaryPadding)
                HairlineDivider()
            } else if let problem = form.checkProblem {
                InfrastructureProblemRow(
                    message: problem, padding: tokens.summaryPadding, button: (InfrastructureDeploySheet.checkAgainTitle, "check-again", actions.askAgain)
                )
                HairlineDivider()
            }
            InfrastructureButton(
                form.saveTitle, kind: .primary, size: .large, fillsWidth: true, offReason: offReason, action: actions.saveForm
            )
            .qaPart("save-environment")
            .padding(tokens.summaryPadding)
        }
        .background(DesignTokens.Surface.content.color)
        .clipShape(shape)
        .edgeHighlight(shape)
        .elevation(.level2, in: shape)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Summary")
        .qaSection(QAElementNames.environmentSummary)
    }

    private var offReason: String? {
        if form.canSave { return nil }
        if form.saving { return "Symphony is saving it" }
        return form.verdicts.first { !$0.settled }?.sentence ?? "Symphony is checking it"
    }

    private func line(_ label: String, _ value: String) -> some View {
        line(label) { Text(value).foregroundStyle(DesignTokens.TextColor.primary.color).lineLimit(1).truncationMode(.tail) }
    }

    private func line(_ label: String, @ViewBuilder value: () -> some View) -> some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        return HStack(spacing: DesignTokens.Space.s4) {
            Text(label).foregroundStyle(DesignTokens.TextColor.secondary.color)
            Spacer(minLength: 0)
            value()
        }
        .lineStyle(.body)
        .padding(.horizontal, tokens.summaryPadding)
        .frame(height: tokens.summaryRowHeight)
        .overlay(alignment: .bottom) { HairlineDivider() }
        .accessibilityElement(children: .combine)
    }
}
