import SwiftUI
import SymphonyBarCore
import SymphonyBarUI

// Settings › Infrastructure (SY-8), from the fixtures QA walks: `infrastructure` (the design's scenario: Magalu checked
// with br-se1-a reporting and br-se1-b with no heartbeat, Locaweb refused, Owned with the Windows VM enrolled,
// Cloudflare with two zones, and the control answers for a refused add, a refused Remove and a minted enrolment token)
// and `infrastructure-empty` (the provider rows, and Owned with no machine). Each story is one state of the prototype's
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
    return InfrastructurePage(providers: providers, hosts: hosts, now: infrastructureNow)
}

/// The fixture's minted enrolment token, as Add a machine… shows it.
@MainActor
func galleryEnrolment() -> InfrastructureEnrolment {
    let file = here.appendingPathComponent(
        "../Tests/Fixtures/director-app/infrastructure/api/v1/control/infrastructure/hosts/enrolment_tokens.json"
    ).standardizedFileURL
    let payload = try! JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
    return InfrastructureEnrolment(
        token: payload["token"] as! String, expiresAt: ISO8601DateFormatter().date(from: payload["expires_at"] as! String),
        userData: payload["user_data"] as! String
    )
}

/// The page in a window `window` pt wide, beside the sidebar and the Settings section list, drawn unscrolled at its
/// whole height.
@MainActor
func infrastructureScreen(
    _ page: InfrastructurePage, selection: String? = nil, notice: InfrastructureNotice? = nil, window: CGFloat
) -> some View {
    InfrastructurePageView(page: page, selection: selection, notice: notice, actions: .none, scrolls: false)
        .environment(\.offscreenSnapshot, true)
        .frame(width: window - DesignTokens.Layout.sidebarWidth, alignment: .top)
        .fixedSize(horizontal: false, vertical: true)
        .background(DesignTokens.Surface.window.color)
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
    ("infrastructure-page-domain", galleryInfrastructurePage(), "dpa_01M8X6E", nil),
    (
        "infrastructure-page-remove-refused", galleryInfrastructurePage(), "pac_01M8X6A",
        InfrastructureNotice(accountID: "pac_01M8X6A", message: "br-se1-a, br-se1-b still use this account.")
    ),
    ("infrastructure-page-empty", galleryInfrastructurePage("infrastructure-empty"), nil, nil),
]
