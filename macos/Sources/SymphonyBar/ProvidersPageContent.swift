import SwiftUI
import SymphonyBarCore
import SymphonyBarUI

// Factory › Providers (TP-1534) in the window: the page is drawn from the state's `providers`, Pause and Resume go to
// the control API, and the state read after the answer is what the page shows next. The Key blocks (TP-1540) read and
// write the provider keys and the enabled set in the app's secrets; a change to what Symphony is launched with restarts
// it, as Settings does, since Symphony reads its secrets only at start. "Stop new runs at" (TP-1535) writes the provider's
// reserve to `symphony.yml` once `symphony check` passes on the whole file, or, with no symphony.yml named in Settings,
// sends it to the connected Symphony (TP-1719); the page shows the saved reserve until Symphony's state says the same.
// Anthropic's Claude block reads Symphony's Claude connection each time the page shows; Connect opens the sign-in page
// in the default browser and takes the code back in the block.

extension SymphonyWindowModel {
    /// The page from the last state Symphony served, on Symphony's clock, with the app's provider keys.
    var providersPage: ProvidersPage {
        ProvidersPage(
            providers: overviewState?.snapshot.providers, now: overviewState?.generatedAt ?? Date(), keys: providerKeys,
            keyEditor: providerKeyEditor, savedReserves: savedProviderReserves, savingReserve: savingProviderReserve,
            claude: claudeConnection.row, endpointDrafts: providerEndpointDrafts, savedEndpoints: savedProviderEndpoints,
            savingEndpoint: savingProviderEndpoint
        )
    }

    var providersActions: ProvidersPageActions {
        ProvidersPageActions(
            select: { [weak self] in self?.providerSelection = $0 },
            send: { [weak self] in self?.send($0) },
            editKey: { [weak self] id, text in self?.editProviderKey(id, text) },
            testKey: { [weak self] in self?.testProviderKey($0) },
            setEnabled: { [weak self] id, on in self?.setProviderEnabled(id, on) },
            removeKey: { [weak self] in self?.removeProviderKey($0) },
            setReserve: { [weak self] id, percent in self?.saveProviderReserve(id, percent) },
            connectClaude: { [weak self] in Task { await self?.claudeConnection.connect() } },
            editClaudeCode: { [weak self] code in self?.claudeConnection.editCode(code) },
            finishClaudeLogin: { [weak self] in Task { await self?.claudeConnection.finish() } },
            cancelClaudeLogin: { [weak self] in self?.claudeConnection.cancelLogin() },
            disconnectClaude: { [weak self] in Task { await self?.claudeConnection.disconnect() } },
            editEndpoint: { [weak self] id, text in self?.providerEndpointDrafts[id] = text },
            saveEndpoint: { [weak self] in self?.saveProviderEndpoint($0) }
        )
    }

    /// "Stop new runs at": with a symphony.yml named in Settings, writes the reserve there once `symphony check` passes;
    /// with none, sends it to the connected Symphony, which writes its own (TP-1719). A refused save leaves the reserve in
    /// force and says why; a choice is never dropped. The pop-up takes no choice while one is saving.
    func saveProviderReserve(_ id: String, _ percent: Int?) {
        guard savingProviderReserve == nil else { return }
        savingProviderReserve = id
        let file = runsFile, check = onCheckConfig, control = onControl
        Task {
            defer { savingProviderReserve = nil }
            switch await ProviderReserveSave.save(percent, of: id, file: file, checkingWith: check, send: control) {
            case .saved(let percent):
                savedProviderReserves[id] = .some(percent)
                if file == nil { client.refresh() }
            case .refused(let message):
                SymphonyRunner.showAlert(title: ProvidersPage.reserveRefusedTitle, body: message)
            }
        }
    }

    /// "Model endpoint" Save: with a symphony.yml named in Settings, writes the endpoint there once `symphony check` passes;
    /// with none, sends it to the connected Symphony, which writes its own. A refused save keeps the text typed and says why.
    func saveProviderEndpoint(_ id: String) {
        guard savingProviderEndpoint == nil, let text = providerEndpointDrafts[id] else { return }
        savingProviderEndpoint = id
        let file = runsFile, check = onCheckConfig, control = onControl
        Task {
            defer { savingProviderEndpoint = nil }
            switch await ProviderBaseURLSave.save(text, of: id, file: file, checkingWith: check, send: control) {
            case .saved(let url):
                savedProviderEndpoints[id] = .some(url)
                providerEndpointDrafts[id] = nil
                if file == nil { client.refresh() }
            case .refused(let message):
                SymphonyRunner.showAlert(title: ProvidersPage.endpointRefusedTitle, body: message)
            }
        }
    }

    /// Drops each saved endpoint Symphony's state now says too.
    func settleProviderEndpoints(_ providers: [StateSnapshot.Provider]?) {
        let settled = ProvidersPage.settledEndpoints(savedProviderEndpoints, providers: providers)
        if settled != savedProviderEndpoints { savedProviderEndpoints = settled }
    }

    /// Drops each saved reserve Symphony's state now says too, so the page reads Symphony's word again.
    func settleProviderReserves(_ providers: [StateSnapshot.Provider]?) {
        let settled = ProvidersPage.settledReserves(savedProviderReserves, providers: providers)
        if settled != savedProviderReserves { savedProviderReserves = settled }
    }

    /// Reads the provider keys off the main thread with the app's secrets reader, so a Keychain prompt while the
    /// secrets move can't freeze the window.
    func loadProviderKeys(with reader: SecretsReader?) {
        let reader = reader ?? SecretsReader(load: AppStores.current.settingsStore().loadSecrets)
        reader.read { [weak self] result in
            switch result {
            case .success(let secrets): self?.providerKeys = secrets.providers
            case .failure(let error): SymphonyRunner.showAlert(title: "Could not read the provider keys", body: "\(error)")
            }
        }
    }

    func editProviderKey(_ id: String, _ text: String) {
        guard let keys = providerKeys else { return }
        providerKeyEditor.edit(id, to: text, keys: keys)
    }

    /// Test connection: a pass keeps the key; the enabled set doesn't change.
    func testProviderKey(_ id: String) {
        guard let keys = providerKeys, let key = providerKeyEditor.beginTest(id, keys: keys) else { return }
        Task {
            let check = ProviderKeyCheck(
                openRouter: OpenRouterClient(baseURL: AppStores.current.openRouterBaseURL),
                openCodeGo: OpenCodeGoClient(baseURL: AppStores.current.openCodeGoBaseURL)
            )
            let result = await check.test(key, provider: id)
            guard let current = providerKeys else { return }
            if let kept = providerKeyEditor.finishTest(id, key: key, result: result, keys: current) { storeProviderKeys(kept) }
        }
    }

    func setProviderEnabled(_ id: String, _ on: Bool) {
        guard let keys = providerKeys else { return }
        if on, !providerKeyEditor.canEnable(id, keys: keys) { return }
        storeProviderKeys(keys.enabling(id, on))
    }

    func removeProviderKey(_ id: String) {
        guard let keys = providerKeys else { return }
        storeProviderKeys(providerKeyEditor.removeKey(id, keys: keys))
    }

    /// Writes `keys` over those read and shows them; restarts Symphony when what it is launched with changed.
    private func storeProviderKeys(_ keys: ProviderKeys) {
        guard let old = providerKeys else { return }
        do {
            try AppStores.current.settingsStore().saveProviderKeys(keys, over: old)
        } catch {
            SymphonyRunner.showAlert(title: "Could not save the provider keys", body: "\(error)")
            return
        }
        providerKeys = keys
        if keys.environment != old.environment { onRestartSymphony() }
    }
}

/// The page, or why there is none.
struct ProvidersContent: View {
    @ObservedObject var model: SymphonyWindowModel
    /// Observed so the Claude block redraws as its login moves.
    @ObservedObject var claude: ClaudeConnectionModel

    var body: some View {
        let page = model.providersPage
        if page.providers == nil {
            EmptyState(title: EndpointPlaceholder.updateSymphony, symbol: EndpointPlaceholder.updateSymbol)
        } else if page.ordered.isEmpty {
            EmptyState(title: ProvidersPage.emptyTitle, symbol: SymphonyView.providers.symbol)
        } else {
            ProvidersPageView(
                page: page, selection: model.providerSelection, actions: model.providersActions, sending: model.controlInFlight != nil
            )
            .onChange(of: model.overviewState?.snapshot.providers) { _, providers in
                model.settleProviderReserves(providers)
                model.settleProviderEndpoints(providers)
            }
            .task { await claude.read() }
        }
    }
}
