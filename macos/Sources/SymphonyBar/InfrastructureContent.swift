import SwiftUI
import SymphonyBarCore
import SymphonyBarUI

// Settings › Infrastructure (SY-8) in the window: the page is drawn from what `InfrastructureSettings` read last, read
// each time the section shows; its writes go to `/api/v1/control/infrastructure/*` and are followed by a fresh read.
// Anthropic's Claude row opens the sign-in page in the default browser and takes the code back in the row.
// The sheets (add a host or a domain provider, Add a machine…, a machine's VM settings…, the run image's pull credential) open over the window.

/// The page, its sheets, or why there is no page.
struct InfrastructureContent: View {
    @ObservedObject var settings: InfrastructureSettings

    var body: some View {
        Group {
            if let page = settings.page {
                InfrastructurePageView(
                    page: page, selection: settings.selection, acting: settings.acting, notice: settings.notice,
                    actions: Self.actions(settings), pullCredential: settings.pullCredential,
                    claude: settings.claudeRow
                )
            } else if let error = settings.readError {
                EmptyState(title: Self.title(error), symbol: error == .unsupported ? EndpointPlaceholder.updateSymbol : "exclamationmark.triangle")
            } else {
                Color.clear
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task { await settings.read() }
        .sheet(isPresented: Binding(get: { settings.sheet != nil }, set: { shown in if !shown { close() } })) {
            Group {
                switch settings.sheet {
                case let .add(draft)?:
                    InfrastructureAddSheet(
                        draft: draft, edit: { settings.editAdd($0) }, submit: { Task { await settings.submitAdd() } }, cancel: close
                    )
                case let .enrol(sheet)?:
                    InfrastructureEnrolmentSheetView(
                        sheet: sheet, now: settings.now, copy: settings.copyUserData, copyAddress: settings.copyJoinAddress, close: close
                    )
                case let .vmSettings(draft)?:
                    InfrastructureVMSettingsSheet(
                        draft: draft, edit: { settings.editVMSettings($0) }, submit: { Task { await settings.submitVMSettings() } }, cancel: close
                    )
                case let .pullCredential(draft)?:
                    InfrastructurePullCredentialSheet(
                        draft: draft, edit: { settings.editPullCredential($0) }, submit: { Task { await settings.submitPullCredential() } },
                        cancel: close
                    )
                case nil:
                    EmptyView()
                }
            }
            .pointerButtons()
        }
    }

    private func close() {
        Task { await settings.closeSheet() }
    }

    /// What the page's controls do.
    static func actions(_ settings: InfrastructureSettings) -> InfrastructurePageActions {
        InfrastructurePageActions(
            select: { [weak settings] in settings?.selection = $0 },
            add: { [weak settings] in settings?.openAdd($0) },
            check: { [weak settings] id, kind in Task { await settings?.check(id, kind: kind) } },
            remove: { [weak settings] id, kind in Task { await settings?.remove(id, kind: kind) } },
            addMachine: { [weak settings] in Task { await settings?.addMachine() } },
            restartHost: { [weak settings] id in Task { await settings?.restartHost(id) } },
            recreateHost: { [weak settings] id in Task { await settings?.recreateHost(id) } },
            vmSettings: { [weak settings] id in settings?.openVMSettings(id) },
            setPullCredential: { [weak settings] in settings?.openPullCredential() },
            connectClaude: { [weak settings] in Task { await settings?.connectClaude() } },
            editClaudeCode: { [weak settings] code in settings?.editClaudeCode(code) },
            finishClaudeLogin: { [weak settings] in Task { await settings?.finishClaudeLogin() } },
            disconnectClaude: { [weak settings] in Task { await settings?.disconnectClaude() } }
        )
    }

    /// Why the page can't be drawn.
    static func title(_ error: InfrastructureReadError) -> String {
        switch error {
        case .unsupported: EndpointPlaceholder.updateSymphony
        case .unreachable: "Symphony isn't answering."
        case let .failed(message): message
        }
    }
}
