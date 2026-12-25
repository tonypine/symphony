import SwiftUI
import SymphonyBarCore

// A repository's environments, each on a card as wide as the page: what is live on it, where, and what it uses. A click
// opens the environment (`EnvironmentPage`).

struct EnvironmentCards: View {
    let cards: [RepoInfrastructure.EnvironmentCard]
    let actions: RepoInfrastructureActions

    var body: some View {
        VStack(spacing: DesignTokens.RepoInfrastructure.environmentGap) {
            ForEach(cards) { EnvironmentCardView(card: $0, actions: actions) }
        }
    }
}

private struct EnvironmentCardView: View {
    let card: RepoInfrastructure.EnvironmentCard
    let actions: RepoInfrastructureActions
    @State private var hovered = false
    @Environment(\.repoInfrastructureStill) private var still

    var body: some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        let shape = RoundedRectangle(cornerRadius: tokens.radius, style: .continuous)
        VStack(alignment: .leading, spacing: DesignTokens.Space.s2) {
            HStack(spacing: DesignTokens.Space.s3) {
                BareButton { actions.openEnvironment(card.id) } label: {
                    HStack(spacing: DesignTokens.Space.s3) {
                        StatusDot(card.status)
                        Text(card.name)
                            .textStyle(.sentence)
                            .foregroundStyle(DesignTokens.TextColor.primary.color)
                            .lineLimit(1)
                    }
                }
                .layoutPriority(1)
                Spacer(minLength: DesignTokens.Space.s3)
                if let flag = card.flag { StateWord(status: flag.status, word: flag.text).help(flag.text) }
                EnvironmentMenuButton(card: card, actions: actions)
            }
            HStack(alignment: .top, spacing: tokens.environmentColumnGap) {
                facts.frame(maxWidth: .infinity, alignment: .topLeading)
                if card.cpu != nil || card.memory != nil {
                    HStack(alignment: .top, spacing: tokens.environmentColumnGap) {
                        if let cpu = card.cpu { UsageChart(title: "CPU", usage: cpu, name: "\(card.name) CPU", showsHighest: false, headHeight: tokens.environmentFactHeight) }
                        if let memory = card.memory { UsageChart(title: "Memory", usage: memory, name: "\(card.name) memory", showsHighest: false, headHeight: tokens.environmentFactHeight) }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            // The first line of the facts and of the charts is where a card's padding would put it.
            .padding(.trailing, tokens.leadingPadding - tokens.trailingPadding)
        }
        .padding(.top, tokens.cardPadding)
        .padding(.bottom, tokens.leadingPadding)
        .padding(.leading, tokens.leadingPadding)
        .padding(.trailing, tokens.trailingPadding)
        .background((hovered || still.hoveredEnvironment == card.name ? DesignTokens.Surface.raised : DesignTokens.Surface.content).color)
        .clipShape(shape)
        .edgeHighlight(shape)
        .elevation(.level2, in: shape)
        .contentShape(shape)
        .onTapGesture { actions.openEnvironment(card.id) }
        .onHover { hovered = $0 }
        .buttonPointer(enabled: true)
        .accessibilityElement(children: .contain)
        .qaName(QAElementNames.infrastructureEnvironment(card.name))
    }

    private var facts: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !card.hostnames.isEmpty {
                fact("Address") {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(card.hostnames, id: \.self) { EnvironmentAddressView(hostname: $0, opens: card.opens, actions: actions) }
                    }
                }
                RowSeparator()
            }
            fact("Live version") { EnvironmentServingView(serving: card.serving) }
            if let host = card.host {
                RowSeparator()
                fact("Host") { HostLabelView(host, setsLineHeight: false) }
            }
            if !card.services.isEmpty {
                RowSeparator()
                fact("Services") {
                    FlowLayout(spacing: DesignTokens.Space.s3, lineSpacing: DesignTokens.Space.s1) {
                        ForEach(card.services) { service in
                            HStack(spacing: DesignTokens.RepoInfrastructure.stateGap) {
                                StatusDot(service.status)
                                CellText(service.name)
                            }
                            .help(service.health ?? "")
                            .accessibilityElement(children: .combine)
                            .accessibilityValue(service.health ?? "health not known")
                        }
                    }
                }
            }
        }
    }

    private func fact(_ label: String, @ViewBuilder _ value: () -> some View) -> some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        return HStack(spacing: DesignTokens.Space.s3) {
            CellText(label, quiet: true).frame(width: tokens.environmentLabelWidth, alignment: .leading)
            value().frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, DesignTokens.Space.s1)
        .frame(minHeight: tokens.environmentFactHeight)
    }
}

/// An address of an environment, which opens in the browser while it answers.
struct EnvironmentAddressView: View {
    let hostname: String
    let opens: Bool
    let actions: RepoInfrastructureActions

    var body: some View {
        HStack(spacing: DesignTokens.Space.s2) {
            Text(hostname)
                .lineStyle(.mono)
                .foregroundStyle(DesignTokens.TextColor.primary.color)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
            if opens, let url = URL(string: "https://\(hostname)") {
                IconButton("arrow.up.right.square", help: "Open \(hostname)", size: .small) { actions.openURL(url) }
            }
        }
    }
}

/// What serves: the version with where it stands, or why there is none.
struct EnvironmentServingView: View {
    let serving: RepoInfrastructure.EnvironmentCard.Serving

    var body: some View {
        switch serving {
        case let .word(word): CellText(word, quiet: true)
        case let .version(hash, behind):
            HStack(spacing: DesignTokens.Space.s2) {
                Text(hash).lineStyle(.mono).foregroundStyle(DesignTokens.TextColor.primary.color).textSelection(.enabled)
                if let behind {
                    Text(RepoInfrastructure.standing(behind))
                        .lineStyle(.body)
                        .fontWeight(behind > 0 ? .semibold : nil)
                        .foregroundStyle(behind > 0 ? DesignTokens.Status.you.text : DesignTokens.TextColor.secondary.color)
                }
            }
            .lineLimit(1)
        }
    }
}

/// A state in a word, with its glyph and its colour.
struct StateWord: View {
    let status: DesignTokens.Status
    let word: String
    /// What follows the word and is never cut.
    var ending: String?

    var body: some View {
        let tokens = DesignTokens.RepoInfrastructure.self
        HStack(spacing: tokens.stateGap) {
            StatusMark(status: status, size: tokens.stateGlyph)
            HStack(spacing: DesignTokens.Space.s1) {
                Text(word)
                if let ending { Text(ending).fixedSize() }
            }
            .lineStyle(.body).fontWeight(.semibold).foregroundStyle(status.text)
        }
        .lineLimit(1)
    }
}

/// An environment's menu: Edit…, Move… while there is a host it can go to, and Remove….
struct EnvironmentMenuButton: View {
    let card: RepoInfrastructure.EnvironmentCard
    let actions: RepoInfrastructureActions
    @Environment(\.repoInfrastructureStill) private var still
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let width = DesignTokens.RepoInfrastructure.environmentMenuWidth
        let label = "More for \(card.name)"
        let open = still.openMenu == .environment(card.name)
        MenuTrigger(
            content: .menu(title: label, glyph: nil), size: .small, quiet: true, alignment: .trailing, label: label, drawnOpen: open,
            face: { state, open in
                var state = state
                state.hovered = state.hovered || open
                return AnyView(IconButtonFace("ellipsis", size: .small, state: state, reduceMotion: reduceMotion))
            },
            menuMinWidth: width
        ) { (items, nil) }
        .help(label)
        .floating(open, .underTrailing) { MenuList(items: items, minWidth: width) }
        .qaPart("menu")
    }

    private var items: [MenuItem] {
        let move = card.movable ? [MenuItem(InfrastructureMoveSheet.openTitle) { actions.openMove(card.id) }] : []
        return [MenuItem(RepoInfrastructure.editTitle, disabledReason: card.editReason) { actions.openEditForm(card.id) }] + move + [
            .separator,
            MenuItem(RepoInfrastructure.removeTitle, destructive: true, disabledReason: card.removeReason) { actions.openRemoval(card.id) },
        ]
    }
}
