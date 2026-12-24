import SwiftUI
import SymphonyBarCore
import SymphonyBarUI

// Settings › Infrastructure (SY-8) in the window: the page is drawn from what `InfrastructureSettings` read last, read
// each time the section shows and again on each notice of an infrastructure write while it shows; its writes go to `/api/v1/control/infrastructure/*` and are followed by a fresh read.
// The sheets (add a host or a domain provider, Add a machine…, a host's Rename…, a machine's VM settings…, the run image's pull credential) open over the window.

/// The page, its sheets, or why there is no page.
struct InfrastructureContent: View {
    @ObservedObject var settings: InfrastructureSettings
    /// Where hosts enrol: Symphony's public address.
    var address: SymphonyAddressModel?

    var body: some View {
        Group {
            if let page = settings.page {
                AddressReader(address: address) { url in
                    InfrastructurePageView(
                        page: page, selection: settings.selection, acting: settings.acting, actingHost: settings.actingHost, notice: settings.notice,
                        actions: Self.actions(settings), pullCredential: settings.pullCredential, enrolAddress: url,
                        tab: settings.tab, runFilter: settings.runFilter, openRun: settings.openRun
                    )
                }
            } else if let error = settings.readError {
                EmptyState(title: Self.title(error), symbol: error == .unsupported ? EndpointPlaceholder.updateSymbol : "exclamationmark.triangle")
            } else {
                Color.clear
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // Read each time the section shows; while it shows, Symphony's notices of infrastructure writes read it again.
        .task { await settings.appeared() }
        .onDisappear { settings.disappeared() }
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
                case let .workLimits(draft)?:
                    InfrastructureWorkLimitsSheet(
                        draft: draft, edit: { settings.editWorkLimits($0) }, submit: { Task { await settings.submitWorkLimits() } }, cancel: close
                    )
                case let .jobVM(draft)?:
                    InfrastructureJobVMSheet(
                        draft: draft, edit: { settings.editJobVM($0) }, submit: { Task { await settings.submitJobVM() } }, cancel: close
                    )
                case let .ticketVM(draft)?:
                    InfrastructureTicketVMSheet(
                        draft: draft, edit: { settings.editTicketVM($0) }, submit: { Task { await settings.submitTicketVM() } }, cancel: close
                    )
                case let .rename(draft)?:
                    InfrastructureRenameSheet(
                        draft: draft, edit: { settings.editRename($0) }, submit: { Task { await settings.submitRename() } }, cancel: close
                    )
                case let .newVM(draft)?:
                    InfrastructureNewVMSheet(
                        draft: draft, edit: { settings.editNewVM($0) }, submit: { Task { await settings.submitNewVM() } }, cancel: close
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
        var actions = InfrastructurePageActions(
            select: { [weak settings] in settings?.selection = $0 },
            add: { [weak settings] in settings?.openAdd($0) },
            check: { [weak settings] id, kind in Task { await settings?.check(id, kind: kind) } },
            remove: { [weak settings] id, kind in Task { await settings?.remove(id, kind: kind) } },
            addMachine: { [weak settings] in Task { await settings?.addMachine() } },
            restartHost: { [weak settings] id in Task { await settings?.restartHost(id) } },
            recreateHost: { [weak settings] id, confirmed in Task { await settings?.recreateHost(id, confirmed: confirmed) } },
            replaceHost: { [weak settings] id, confirmed in Task { await settings?.replaceHost(id, confirmed: confirmed) } },
            stopHost: { [weak settings] id, confirmed in Task { await settings?.stopHost(id, confirmed: confirmed) } },
            startHost: { [weak settings] id in Task { await settings?.startHost(id) } },
            vmSettings: { [weak settings] id in settings?.openVMSettings(id) },
            workLimits: { [weak settings] id in settings?.openWorkLimits(id) },
            addVM: { [weak settings] id in settings?.openNewVM(id) },
            setPullCredential: { [weak settings] in settings?.openPullCredential() }
        )
        actions.selectTab = { [weak settings] in settings?.showTab($0) }
        actions.rename = { [weak settings] in settings?.openRename($0) }
        actions.jobVM = { [weak settings] in settings?.openJobVM($0) }
        actions.ticketVM = { [weak settings] in settings?.openTicketVM($0) }
        actions.deleteHost = { [weak settings] id, confirmed in Task { await settings?.deleteHost(id, confirmed: confirmed) } }
        actions.deleteMacVM = { [weak settings] vm, confirmed in Task { await settings?.deleteMacVM(vm, confirmed: confirmed) } }
        actions.installFence = { [weak settings] id in Task { await settings?.installFence(id) } }
        actions.filterRuns = { [weak settings] in settings?.runFilter = $0 }
        actions.runs = InfrastructureRunsActions(
            openRun: { [weak settings] in settings?.openRun = $0 }, watch: { [weak settings] in settings?.watch($0) },
            shell: { [weak settings] in settings?.shell($0) }, openOwner: { [weak settings] run in openOwner(run, settings: settings) }
        )
        return actions
    }

    /// A ticket's run opens its ticket's page; a GitHub job its page on GitHub.
    private static func openOwner(_ run: InfrastructureRuns.Run, settings: InfrastructureSettings?) {
        if run.isGitHub {
            if let link = run.url.flatMap(URL.init(string:)) { NSWorkspace.shared.open(link) }
        } else {
            settings?.openTicket(run.name)
        }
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
