import SwiftUI
import SymphonyBarCore

/// What the Address block does: pick the account, the domain, type the subdomain, switch, and open Infrastructure when
/// there is no account to pick.
public struct SymphonyAddressActions {
    public var choose: (String) -> Void
    public var chooseZone: (String) -> Void
    public var editSubdomain: (String) -> Void
    public var switchAddress: () -> Void
    public var openInfrastructure: () -> Void

    public init(
        choose: @escaping (String) -> Void = { _ in }, chooseZone: @escaping (String) -> Void = { _ in },
        editSubdomain: @escaping (String) -> Void = { _ in }, switchAddress: @escaping () -> Void = {}, openInfrastructure: @escaping () -> Void = {}
    ) {
        self.choose = choose
        self.chooseZone = chooseZone
        self.editSubdomain = editSubdomain
        self.switchAddress = switchAddress
        self.openInfrastructure = openInfrastructure
    }

    public static let none = SymphonyAddressActions()
}

/// Settings › Symphony › Address: "Reach Symphony through" (a Tailscale network or a Cloudflare account); for Tailscale
/// this Mac's fixed name and Funnel's limits, for Cloudflare the domain and the subdomain; the name with Turn on, Switch
/// or Check again; then each address's state on one row (a failure's cause in its place), the consumers that didn't
/// move, and a refused switch.
public struct SymphonyAddressBlockView: View {
    let block: SymphonyAddressBlock
    let actions: SymphonyAddressActions

    public init(block: SymphonyAddressBlock, actions: SymphonyAddressActions) {
        self.block = block
        self.actions = actions
    }

    /// The width an address's name keeps beside its state.
    static let nameMinWidth = 160.0

    public var body: some View {
        SettingsGroup(SymphonyAddressBlock.title) {
            through
            if let choice = block.choice {
                if choice.isTailscale {
                    SettingsRow(SymphonyAddressBlock.limitsLabel) { value(block.limits) }
                } else {
                    SettingsRow(SymphonyAddressBlock.domainLabel) {
                        PopUp(
                            nil, selection: Binding(get: { block.draft.zone ?? "" }, set: actions.chooseZone),
                            choices: choice.zones.map { PopUpChoice($0, $0) }, accessibilityLabel: SymphonyAddressBlock.domainLabel
                        )
                        .fixedSize()
                    }
                    SettingsRow(SymphonyAddressBlock.subdomainLabel) {
                        DirectorTextField(
                            nil, text: Binding(get: { block.draft.subdomain }, set: actions.editSubdomain),
                            placeholder: SymphonyAddressBlock.subdomainPlaceholder, mono: true, onSubmit: actions.switchAddress
                        )
                        .frame(width: 200)
                        .qaName("address-subdomain")
                    }
                }
                name
            }
            ForEach(block.stateRows) { row in
                // The state takes its width first; a long name gives way.
                SettingsRow(row.hostname, labelMinWidth: Self.nameMinWidth) {
                    HStack(spacing: DesignTokens.Space.s2) {
                        StatusDot(row.status, live: row.live)
                        value(row.value, problem: row.isProblem)
                    }
                    .fixedSize()
                    .accessibilityElement(children: .combine)
                    .qaName("address-state-\(row.hostname)")
                }
            }
            ForEach(block.consumerRows) { row in
                SettingsRow(row.label) {
                    HStack(spacing: DesignTokens.Space.s2) {
                        StatusDot(.problem)
                        value(row.reason, problem: true)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            if let refusal = block.refusal {
                SettingsLine(refusal, error: true)
            }
        }
        .qaName("settings-address")
    }

    /// The account picker, or Infrastructure's Add when there is no network or domain account yet.
    @ViewBuilder private var through: some View {
        SettingsRow(SymphonyAddressBlock.throughLabel) {
            if block.choices.isEmpty {
                Button(SymphonyAddressBlock.addAccountTitle, action: actions.openInfrastructure)
                    .directorButton(.secondary)
                    .fixedSize()
            } else {
                PopUp(
                    nil, selection: Binding(get: { block.draft.choiceID ?? "" }, set: actions.choose),
                    choices: block.choices.map { PopUpChoice($0.id, $0.label) }, accessibilityLabel: SymphonyAddressBlock.throughLabel
                )
                .fixedSize()
            }
        }
    }

    /// The name the fields make, fixed, with the button that brings it up.
    private var name: some View {
        SettingsRow(SymphonyAddressBlock.nameLabel, error: block.nameError) {
            HStack(spacing: DesignTokens.Space.s3) {
                if let hostname = block.hostname {
                    Text(hostname)
                        .textStyle(.mono)
                        .foregroundStyle(DesignTokens.TextColor.primary.color)
                        .lineLimit(1)
                        .textSelection(.enabled)
                        .qaName("address-name")
                }
                // While a switch runs, its state row says so: no button until it ends.
                if let title = block.actionTitle, !block.switching {
                    Button(title, action: actions.switchAddress)
                        .directorButton(.primary, disabledReason: block.actionWaitReason)
                        .fixedSize()
                        .qaName("address-switch")
                }
            }
        }
    }

    private func value(_ text: String, problem: Bool = false) -> some View {
        Text(text)
            .textStyle(.body)
            .foregroundStyle((problem ? DesignTokens.ColorToken.statusProblemText : DesignTokens.TextColor.secondary).color)
            .lineLimit(1)
    }
}

/// "Webhooks arrive at <address>" in the GitHub and Linear blocks, "Hosts enrol at <address>" on the Infrastructure
/// page: the address Symphony's switch set, one row. Nothing is drawn while there is none.
public struct SymphonyAddressConsumerRow: View {
    let label: String
    let url: String?

    public init(_ label: String, url: String?) {
        self.label = label
        self.url = url
    }

    public var body: some View {
        if let url {
            SettingsRow(label) {
                Text(url)
                    .textStyle(.mono)
                    .foregroundStyle(DesignTokens.TextColor.secondary.color)
                    .lineLimit(1)
                    .textSelection(.enabled)
            }
            .qaName("address-consumer-\(label)")
        }
    }
}
