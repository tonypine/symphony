import Combine
import Foundation

/// The Infrastructure section's reads and writes: the environments and the one that is open, with its variables, the
/// page that makes or edits one, and the sheets that deploy, move and remove.
@MainActor
public final class RepoInfrastructureModel: ObservableObject {
    /// How long the page waits after the last change before it asks Symphony about the draft.
    public static let checkDelay: Duration = .milliseconds(250)

    @Published public private(set) var section: RepoInfrastructure?
    @Published public private(set) var readError: InfrastructureReadError?
    /// Each environment as last read, kept after its page closes: it opens on what is known and reads again.
    @Published private var details: [String: EnvironmentDetail] = [:]
    @Published public private(set) var detailError: InfrastructureReadError?
    /// The New environment page, or Edit; nil while the environments show.
    @Published public private(set) var form: EnvironmentForm?
    @Published public private(set) var deploySheet: InfrastructureDeploySheet?
    @Published public private(set) var removalSheet: EnvironmentRemovalSheet?
    /// The move being considered, nil when none is.
    @Published public private(set) var moveSheet: InfrastructureMoveSheet?
    /// The old copy whose removal is being confirmed.
    @Published public private(set) var oldCopySheet: InfrastructureOldCopySheet?
    /// Why a move could not be stopped.
    @Published public private(set) var stopRefusal: String?
    /// A Try Again on its way to Symphony, by its environment.
    @Published public private(set) var retrying: String?
    /// What stood in the way of the last Try Again, by its environment.
    @Published public private(set) var retryProblems: [String: [InfrastructureProblem]] = [:]
    /// The version whose build is being asked for again, and why each could not be, by commit.
    @Published public private(set) var rerunning: String?
    @Published public private(set) var rerunProblems: [String: String] = [:]
    /// The repository shown.
    @Published public private(set) var repository: String?
    /// The environment whose page shows; nil while the repository's environments do.
    @Published private var openedID: String?
    /// The part of its page that shows.
    @Published public private(set) var tab = EnvironmentTab.releases
    /// The values being typed for its variables that nobody has set, by name.
    @Published public private(set) var variableDrafts: [String: EnvironmentVariableDraft] = [:]
    /// The variable being given another value.
    @Published public private(set) var variableSheet: EnvironmentVariableSheet?

    /// Each is bumped by a question asked or given up, so an answer to an earlier one changes nothing.
    private var readGeneration = 0
    private var detailGeneration = 0
    private var planGeneration = 0
    private var formGeneration = 0
    private var checkGeneration = 0
    private var checkTask: Task<Void, Never>?
    /// The environment's last deploy when Deploy was pressed: another one after it is the one that started.
    private var deployBefore: String?
    /// The environment's last move when Move was pressed: another one after it is the one that started.
    private var moveBefore: String?
    private var moveGeneration = 0
    private lazy var liveReads = InfrastructureLiveReads { [weak self] in await self?.read() }

    private let api: InfrastructureAPI
    private let clock: () -> Date
    private let person: () -> String
    private let copy: (String) -> Void
    private let sleep: (Duration) async throws -> Void

    /// `person` names who starts a deploy or a removal; `copy` puts a generated secret on the pasteboard.
    public init(
        api: InfrastructureAPI, now: @escaping () -> Date = Date.init, person: @escaping () -> String = { NSUserName() },
        copy: @escaping (String) -> Void = { _ in },
        sleep: @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.api = api
        clock = now
        self.person = person
        self.copy = copy
        self.sleep = sleep
    }

    // MARK: Reads

    /// Shows `repository`: its environments. A page open on another repository closes.
    public func show(repository: String?) async {
        guard repository != self.repository else { return }
        self.repository = repository
        if let form, form.repositoryID != repository { closeForm() }
        closeEnvironment()
    }

    /// The environment that is open.
    public var environment: InfrastructureEnvironment? {
        guard let openedID, let repository else { return nil }
        return section?.environments(of: repository).first { $0.id == openedID }
    }

    /// The page of the one that is open, as last read.
    public var detail: EnvironmentDetail? { environment.flatMap { details[$0.id] } }

    /// An environment's card: its page, on what it needs first.
    public func openEnvironment(_ environmentID: String) async {
        guard let environment = section?.environment(environmentID) else { return }
        closeEnvironment()
        openedID = environmentID
        tab = .first(of: environment)
        await readDetail()
    }

    /// Back to the repository's environments: what was typed and not saved is forgotten.
    public func closeEnvironment() {
        detailGeneration += 1
        openedID = nil
        detailError = nil
        forgetVariableValues()
    }

    /// What was typed or generated and not saved is held no longer than its page shows.
    private func forgetVariableValues() {
        variableDrafts = [:]
        variableSheet = nil
    }

    public func show(tab: EnvironmentTab) { self.tab = tab }

    /// Reads the environments and the one that is open again; a failed read shows why, and no earlier read.
    public func read() async {
        readGeneration += 1
        let generation = readGeneration
        async let environments = api.read(InfrastructureEnvironments.path)
        async let hosts = api.read(InfrastructureHosts.path)
        let (environmentsRead, hostsRead) = await (environments, hosts)
        guard generation == readGeneration else { return }
        switch (environmentsRead, hostsRead) {
        case let (.success(environmentsData), .success(hostsData)):
            guard let environments = InfrastructureEnvironments.decode(environmentsData), let hosts = InfrastructureHosts.decode(hostsData) else {
                section = nil
                readError = .failed("Symphony's infrastructure couldn't be read")
                return
            }
            section = RepoInfrastructure(environments: environments, hosts: hosts, now: clock())
            readError = nil
            // It was removed.
            if openedID != nil, repository != nil, environment == nil { closeEnvironment() }
            settleDeploy()
            settleMove()
        case let (.failure(error), _), let (_, .failure(error)):
            section = nil
            readError = error
            return
        }
        // What the page was told may have changed with it, or was never told.
        await askAgain()
        await readDetail()
        await readOthers()
    }

    /// Reads the pages of the repository's environments nobody opened yet, so that each opens on its rows.
    private func readOthers() async {
        guard let section, let repository else { return }
        for id in section.environments(of: repository).map(\.id) where details[id] == nil && id != openedID {
            if case let .success(data) = await api.read(EnvironmentDetail.path(id)), details[id] == nil { details[id] = EnvironmentDetail.decode(data) }
        }
    }

    private func readDetail() async {
        detailGeneration += 1
        let generation = detailGeneration
        guard let environment else {
            detailError = nil
            return
        }
        let answer = await api.read(EnvironmentDetail.path(environment.id))
        guard generation == detailGeneration else { return }
        switch answer {
        case let .success(data):
            details[environment.id] = EnvironmentDetail.decode(data)
            detailError = details[environment.id] == nil ? .failed("\(environment.name) couldn't be read") : nil
        case let .failure(error):
            details[environment.id] = nil
            detailError = error
        }
    }

    /// The section came on screen: it reads, and Symphony's notices read it again until it leaves.
    public func appeared() async { await liveReads.appeared() }

    public func disappeared() {
        liveReads.disappeared()
        forgetVariableValues()
    }

    public func listen(to stream: EventStream) { liveReads.listen(to: stream) }

    @discardableResult
    func noticed(_ notice: EventStreamNotice) -> Task<Void, Never>? { liveReads.noticed(notice) }

    @discardableResult
    func channelChanged(_ state: EventStreamState) -> Task<Void, Never>? { liveReads.channelChanged(state) }

    // MARK: Deploy and roll back

    /// Deploy…, Roll Back… and Deploy Latest…: the sheet opens on the version and Symphony works out what it would do.
    public func openDeploy(_ environmentID: String, commit: String) async {
        guard let section, let environment = section.environment(environmentID) else { return }
        let versions = detail?.environmentID == environmentID ? detail?.versions ?? [] : []
        let choices = versions.filter { $0.action != nil || $0.commit == commit }
        let version = versions.first { $0.commit == commit }.map(VersionSummary.init) ?? VersionSummary(commit: commit)
        let live = environment.live.map { live in
            InfrastructureDeployPlan.Live(
                id: live.id,
                version: live.commit.isEmpty ? nil : versions.first { $0.commit == live.commit }.map(VersionSummary.init) ?? VersionSummary(commit: live.commit, title: live.title)
            )
        }
        deploySheet = InfrastructureDeploySheet(environmentID: environmentID, name: environment.name, live: live, choices: choices, version: version)
        await plan()
    }

    /// Another version on the sheet.
    public func chooseVersion(_ commit: String) async {
        guard let version = deploySheet?.choices.first(where: { $0.commit == commit }), commit != deploySheet?.version.commit else { return }
        deploySheet?.version = VersionSummary(version)
        deploySheet?.undoMigrations = false
        await plan()
    }

    /// Also undo migrations.
    public func chooseUndo(_ undo: Bool) async {
        guard let sheet = deploySheet, case let .ready(plan) = sheet.phase, plan.undo?.available == true, sheet.undoMigrations != undo else { return }
        deploySheet?.undoMigrations = undo
        await self.plan()
    }

    /// Asks Symphony for the sheet's plan, again after a refusal.
    public func plan() async {
        guard let sheet = deploySheet else { return }
        planGeneration += 1
        let generation = planGeneration
        deploySheet?.phase = .reading
        deploySheet?.askedAt = clock()
        let answer = await api.sendDeploy(
            .planDeploy(environmentID: sheet.environmentID, commit: sheet.version.commit, undoMigrations: sheet.undoMigrations)
        )
        guard generation == planGeneration else { return }
        deploySheet?.phase = switch answer {
        case let .success(data): InfrastructureDeployPlan.decode(data).map { .ready($0) } ?? .refused([InfrastructureProblem("Symphony's plan couldn't be read")])
        case let .failure(refusal): .refused(refusal.problems)
        }
    }

    /// Deploy or Roll Back on the sheet: the plan it showed. Its steps show on the section once Symphony took it.
    public func confirmDeploy() async {
        guard let sheet = deploySheet, case let .ready(plan) = sheet.phase else { return }
        let generation = planGeneration
        deployBefore = section?.environment(sheet.environmentID)?.deploy?.id
        deploySheet?.phase = .starting(plan)
        deploySheet?.askedAt = clock()
        let order = DeployOrder(commit: plan.version.commit, revisionID: plan.revisionID, liveID: plan.live?.id, undoMigrations: sheet.undoMigrations)
        let answer = await api.sendDeploy(.deploy(environmentID: sheet.environmentID, order: order, by: person()))
        if generation == planGeneration {
            switch answer {
            case .success:
                deploySheet = nil
                tab = .releases
                retryProblems[sheet.environmentID] = nil
            case let .failure(refusal) where refusal.unanswered: deploySheet?.phase = .unanswered(plan)
            case let .failure(refusal): deploySheet?.phase = .refused(refusal.problems)
            }
        }
        await read()
    }

    /// An unanswered Deploy that did start shows on its environment's line: its sheet has no more to say.
    private func settleDeploy() {
        guard let sheet = deploySheet, case .unanswered = sheet.phase, let deploy = section?.environment(sheet.environmentID)?.deploy,
            deploy.id != deployBefore
        else { return }
        tab = .releases
        dismissDeploy()
    }

    /// Cancel and Close.
    public func dismissDeploy() {
        planGeneration += 1
        deploySheet = nil
    }

    /// Try Again: the deploy that failed, once more, with the same choice about migrations.
    public func retryDeploy(_ environmentID: String) async {
        guard retrying == nil, let environment = section?.environment(environmentID), let failed = environment.deploy, failed.state == "failed" else { return }
        retrying = environmentID
        retryProblems[environmentID] = nil
        let order = DeployOrder(
            commit: failed.commit, revisionID: environment.currentRevisionID, liveID: environment.live?.id, undoMigrations: failed.undoMigrations
        )
        let answer = await api.sendDeploy(.deploy(environmentID: environmentID, order: order, by: person()))
        if case let .failure(refusal) = answer { retryProblems[environmentID] = refusal.problems }
        await read()
        retrying = nil
    }

    /// End as Not Undone: the undo its host is late with, so that deploys and a removal go on.
    public func endUndo(_ environmentID: String) async {
        guard retrying == nil else { return }
        retrying = environmentID
        retryProblems[environmentID] = nil
        switch await api.send(.endUndo(environmentID: environmentID, by: person())) {
        case .done: break
        case let .refused(message), let .failed(message): retryProblems[environmentID] = [InfrastructureProblem(message)]
        }
        await read()
        retrying = nil
    }

    /// Try Again on a version whose build failed: GitHub runs what failed again.
    public func rerunVersion(_ commit: String) async {
        guard rerunning == nil, let environment else { return }
        rerunning = commit
        rerunProblems[commit] = nil
        switch await api.send(.rerunVersion(environmentID: environment.id, commit: commit, by: person())) {
        case .done: break
        case let .refused(message), let .failed(message): rerunProblems[commit] = message
        }
        await readDetail()
        rerunning = nil
    }

    // MARK: Move

    /// Move…: the sheet opens on the first host it can go to, and Symphony works out what that would do.
    public func openMove(_ environmentID: String) async {
        guard let section, let environment = section.environment(environmentID), let first = section.moveTargets(environment).first else { return }
        moveSheet = InfrastructureMoveSheet(environmentID: environmentID, name: environment.name, targets: section.moveTargets(environment), targetID: first.id)
        await readMove()
    }

    /// Another host on the sheet: what moving there would do.
    public func chooseMoveTarget(_ hostID: String) async {
        guard moveSheet?.targets.contains(where: { $0.id == hostID }) == true else { return }
        moveSheet?.targetID = hostID
        await readMove()
    }

    /// Reads what the move on the sheet would do, again on Check Again.
    public func readMove() async {
        guard let sheet = moveSheet else { return }
        moveGeneration += 1
        let generation = moveGeneration
        moveSheet?.phase = .reading
        let answer = await api.sendDeploy(.planMove(environmentID: sheet.environmentID, hostID: sheet.targetID))
        guard generation == moveGeneration else { return }
        moveSheet?.phase = switch answer {
        case let .success(data):
            InfrastructureMovePlan.decode(data).map { $0.blocked.isEmpty ? .ready($0) : .refused($0.blocked) } ?? .refused(["Symphony's plan couldn't be read."])
        case let .failure(refusal): .refused(refusal.problems.map(\.message))
        }
    }

    /// Move on the sheet, as it was read. Its steps show on the section once Symphony took it.
    public func confirmMove() async {
        guard let sheet = moveSheet, case let .ready(plan) = sheet.phase else { return }
        let generation = moveGeneration
        moveBefore = section?.environment(sheet.environmentID)?.move?.id
        stopRefusal = nil
        moveSheet?.phase = .starting(plan)
        let answer = await api.sendDeploy(.move(environmentID: sheet.environmentID, hostID: sheet.targetID, confirmed: plan.digest, by: person()))
        if generation == moveGeneration {
            switch answer {
            case .success:
                moveSheet = nil
                tab = .releases
            case let .failure(refusal) where refusal.unanswered: moveSheet?.phase = .unanswered
            case let .failure(refusal): moveSheet?.phase = .refused(refusal.problems.map(\.message))
            }
        }
        await read()
    }

    private func settleMove() {
        if section?.environments.environments.contains(where: { $0.runningMove?.canStop == true }) != true { stopRefusal = nil }
        guard let sheet = moveSheet, sheet.phase == .unanswered, let move = section?.environment(sheet.environmentID)?.move, move.id != moveBefore else { return }
        dismissMove()
    }

    public func dismissMove() {
        moveGeneration += 1
        moveSheet = nil
    }

    /// Stop the Move: the site stays on its old host, and saves there again.
    public func stopMove(_ moveID: String) async {
        let answer = await api.send(.stopMove(moveID: moveID, by: person()))
        await read()
        stopRefusal = switch answer {
        case .done: nil
        case let .refused(message), let .failed(message): message
        }
    }

    /// Remove… on the old copy of the data: asks first.
    public func askRemoveOldCopy(_ environmentID: String) {
        guard let environment = section?.environment(environmentID), let move = environment.move, move.oldCopy == .kept else { return }
        oldCopySheet = InfrastructureOldCopySheet(moveID: move.id, site: "\(environment.repositoryID) \(environment.name)", host: move.from)
    }

    public func confirmRemoveOldCopy() async {
        guard let sheet = oldCopySheet, sheet.phase != .sending else { return }
        oldCopySheet?.phase = .sending
        switch await api.send(.removeOldCopy(moveID: sheet.moveID, confirmed: sheet.site, by: person())) {
        case .done: oldCopySheet = nil
        case let .refused(message), let .failed(message): oldCopySheet?.phase = .refused(message)
        }
        await read()
    }

    public func dismissRemoveOldCopy() {
        guard oldCopySheet?.phase != .sending else { return }
        oldCopySheet = nil
    }

    // MARK: Variables

    private func variable(_ name: String) -> EnvironmentVariables.SetByPerson? { detail?.variables.setByPerson.first { $0.name == name } }

    /// Typing in the field of a variable nobody has set.
    public func writeVariable(_ name: String, _ value: String) { variableDrafts[name, default: EnvironmentVariableDraft()].write(value) }

    /// Generate, beside that field: the value shows, and is on the pasteboard.
    public func generateVariable(_ name: String) {
        guard let variable = variable(name) else { return }
        variableDrafts[name] = generated(variable.minLength)
    }

    private func generated(_ minLength: Int) -> EnvironmentVariableDraft {
        let draft = EnvironmentVariableDraft.generate(minLength: minLength)
        copy(draft.value)
        return draft
    }

    /// Save, on a variable nobody has set.
    public func saveVariable(_ name: String) async {
        guard let variable = variable(name), let environmentID = environment?.id, let draft = variableDrafts[name], draft.offReason(minLength: variable.minLength) == nil
        else { return }
        variableDrafts[name]?.saving = true
        let problem = await set(name, to: draft.saved, in: environmentID)
        if openedID == environmentID {
            if let problem {
                variableDrafts[name]?.saving = false
                variableDrafts[name]?.problem = problem
            } else {
                variableDrafts[name] = nil
            }
        }
    }

    /// Replace…: the sheet, on the variable it is of.
    public func openVariableSheet(_ name: String) {
        guard let variable = variable(name), let environment else { return }
        variableSheet = EnvironmentVariableSheet(environmentID: environment.id, variable: variable)
    }

    public func writeReplacement(_ value: String) { variableSheet?.draft.write(value) }

    public func generateReplacement() {
        guard let sheet = variableSheet else { return }
        variableSheet?.draft = generated(sheet.minLength)
    }

    /// Save and Restart…: the services that read it start again with it.
    public func saveReplacement() async {
        guard let sheet = variableSheet, sheet.draft.offReason(minLength: sheet.minLength) == nil else { return }
        variableSheet?.draft.saving = true
        let problem = await set(sheet.name, to: sheet.draft.saved, in: sheet.environmentID)
        guard variableSheet?.id == sheet.id else { return }
        if let problem {
            variableSheet?.draft.saving = false
            variableSheet?.draft.problem = problem
        } else {
            variableSheet = nil
        }
    }

    public func dismissVariableSheet() {
        guard variableSheet?.draft.saving != true else { return }
        variableSheet = nil
    }

    /// Why Symphony did not take it, nil when it did; what it changed is read before the answer is used.
    private func set(_ name: String, to value: String, in environmentID: String) async -> String? {
        let answer = await api.send(.setVariable(environmentID: environmentID, name: name, value: value))
        await read()
        return switch answer {
        case .done: nil
        case let .refused(message), let .failed(message): message
        }
    }

    // MARK: Remove

    /// Remove…: the sheet, on the environment it is about.
    public func openRemoval(_ environmentID: String) {
        guard let section, let environment = section.environment(environmentID) else { return }
        removalSheet = EnvironmentRemovalSheet(
            environmentID: environmentID, name: environment.name, dataServices: environment.services.filter(\.kind.keepsData).map(\.name),
            hostnames: environment.serves ? environment.hostnames : [],
            hostName: section.hostLabel(environment)?.phrase, freedMB: environment.memoryMB
        )
    }

    public func typeRemovalName(_ name: String) { removalSheet?.typedName = name }

    public func confirmRemoval() async {
        guard let sheet = removalSheet, sheet.canRemove else { return }
        removalSheet?.removing = true
        removalSheet?.problem = nil
        let answer = await api.send(.removeEnvironment(environmentID: sheet.environmentID, name: sheet.typedName, by: person()))
        if removalSheet?.environmentID == sheet.environmentID {
            switch answer {
            case .done:
                removalSheet = nil
                tab = .releases
            case let .refused(message), let .failed(message):
                removalSheet?.removing = false
                removalSheet?.problem = message
            }
        }
        await read()
    }

    public func dismissRemoval() { removalSheet = nil }

    // MARK: The page that makes or edits one

    /// Add an Environment….
    public func openNewForm(in repository: String) async { await open(EnvironmentForm(repositoryID: repository)) }

    /// Edit….
    public func openEditForm(_ environmentID: String) async {
        guard let environment = section?.environment(environmentID) else { return }
        await open(EnvironmentForm(
            repositoryID: environment.repositoryID, environmentID: environment.id, environmentName: environment.name,
            appliedStorageLimitsMB: environment.appliedStorageLimitsMB
        ))
    }

    private func open(_ form: EnvironmentForm) async {
        closeForm()
        self.form = form
        await setUp(form)
    }

    private func setUp(_ form: EnvironmentForm) async {
        let generation = formGeneration
        let answer = await api.send(.setUpEnvironment(repositoryID: form.repositoryID, environmentID: form.environmentID))
        guard generation == formGeneration, self.form?.setup == nil else { return }
        switch answer {
        case let .done(data):
            if let setup = EnvironmentSetup.decode(data) {
                self.form?.start(with: setup)
                ask(after: .zero)
            } else {
                self.form?.setupFailed("The repository's services couldn't be read")
            }
        case let .refused(message), let .failed(message):
            self.form?.setupFailed(message)
        }
    }

    /// Cancel and Back.
    public func closeForm() {
        formGeneration += 1
        checkGeneration += 1
        checkTask?.cancel()
        form = nil
    }

    /// A change made on the page: Symphony is asked about it once the person stops.
    public func changeForm(_ change: (inout EnvironmentForm) -> Void) {
        guard var changed = form, !changed.saving else { return }
        change(&changed)
        changed.saveProblem = nil
        let asked = changed.draft != form?.draft
        form = changed
        if asked { ask(after: Self.checkDelay) }
    }

    /// Check Again: what Symphony did not answer, asked again.
    public func askAgain() async {
        guard let form else { return }
        if form.setup == nil { await setUp(form) } else { ask(after: .zero) }
    }

    private func ask(after delay: Duration) {
        checkGeneration += 1
        let generation = checkGeneration
        checkTask?.cancel()
        checkTask = Task { [weak self] in
            if delay > .zero { try? await self?.sleep(delay) }
            guard !Task.isCancelled, let self, generation == self.checkGeneration, let draft = self.form?.draft else { return }
            let answer = await self.api.send(.checkEnvironment(draft))
            guard generation == self.checkGeneration else { return }
            switch answer {
            case let .done(data):
                if let check = EnvironmentCheck.decode(data) {
                    self.form?.answered(check, about: draft)
                } else {
                    self.form?.unanswered("Symphony's answer couldn't be read")
                }
            case let .refused(message), let .failed(message):
                self.form?.unanswered(message)
            }
        }
    }

    /// The last question asked about the draft, answered or given up.
    func settleCheck() async { await checkTask?.value }

    /// Create Environment, or Save: the environment opens.
    public func saveForm() async {
        guard let form, form.canSave, let draft = form.draft else { return }
        let generation = formGeneration
        self.form?.saving = true
        self.form?.saveProblem = nil
        var savedID: String?
        let answer = await api.send(.saveEnvironment(draft))
        if generation == formGeneration {
            self.form?.saving = false
            switch answer {
            case let .done(data):
                closeForm()
                savedID = Self.savedEnvironmentID(data)
            case let .refused(message), let .failed(message):
                self.form?.saveRefused(message)
            }
        }
        await read()
        if let savedID, repository == draft.repositoryID, self.form == nil { await openEnvironment(savedID) }
    }

    private static func savedEnvironmentID(_ data: Data) -> String? {
        struct Payload: Decodable {
            struct Environment: Decodable {
                let id: String
            }

            let environment: Environment
        }
        return try? JSONDecoder().decode(Payload.self, from: data).environment.id
    }
}
