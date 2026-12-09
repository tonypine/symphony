import XCTest
@testable import SymphonyBarCore

/// `SettingsUIManifest` lists exactly the `symphony.yml` keys the line editors write, so
/// `mix settings.ui_coverage` neither misses a key the app edits nor counts one it doesn't.
final class SettingsUIManifestTests: XCTestCase {
    private let config = """
        # Symphony operator config.
        code_review:
          enabled: true
        repositories:
          - key: web
            workflow: WORKFLOW.md
        workspaces:
          root: ~/work

        """

    private let fullEntry = RepositoryEntry(
        key: "api",
        isDefault: true,
        baseBranch: "main",
        workflow: "api/WORKFLOW.md",
        route: RepositoryRoute(team: "ENG", projects: ["api"], labels: ["backend"], assignee: "me"),
        workspace: RepositoryWorkspace(strategy: "worktree", repo: "~/api", fetchBeforeDispatch: true)
    )

    func testTheListIsSortedAndHoldsEachKeyOnce() {
        XCTAssertEqual(SettingsUIManifest.keyPaths, SettingsUIManifest.keyPaths.sorted())
        XCTAssertEqual(Set(SettingsUIManifest.keyPaths).count, SettingsUIManifest.keyPaths.count)
    }

    func testEveryKeyTheEditorsWriteIsListedAndEveryListedKeyIsWritten() throws {
        var written = Set<String>()

        func record(_ name: String, _ edit: (String) throws -> String, from before: String) throws -> String {
            let after = try edit(before)
            let paths = writtenPaths(from: before, to: after)
            XCTAssertFalse(paths.isEmpty, "\(name) wrote nothing")
            for path in paths where !covers(path) {
                XCTFail("\(name) writes `\(path)`, which SettingsUIManifest.keyPaths doesn't list")
            }
            written.formUnion(paths)
            return after
        }

        var yaml = try record("adding a repository", { try RepositoriesConfig.adding(fullEntry, to: $0) }, from: config)
        var changed = fullEntry
        changed.isDefault = false
        changed.baseBranch = "develop"
        changed.workflow = "WORKFLOW.md"
        changed.route = RepositoryRoute(team: "OPS", projects: ["ops"], labels: ["infra"], assignee: "you")
        changed.workspace = RepositoryWorkspace(source: "acme/api", fetchBeforeDispatch: false)
        changed.manualReview = "on"
        changed.internetAccess = "open"
        changed.ticketPatternsBuiltIn = false
        changed.prefix = "API"
        yaml = try record("updating a repository", { try RepositoriesConfig.updating("api", to: changed, in: $0) }, from: yaml)

        let every = RunProfile(model: "claude-opus-5-5", effort: "max", provider: "anthropic", harness: "claude", smallModel: "x/y")
        var kind = every
        kind.command = "claude --verbose"
        let profiles = RunProfiles(defaults: every, kinds: Dictionary(uniqueKeysWithValues: RunKind.allCases.map { ($0, kind) }))
        let harnesses = Dictionary(uniqueKeysWithValues: Harness.allCases.map { harness in
            (harness, HarnessSettings(
                command: harness.rawValue,
                smallModels: Dictionary(uniqueKeysWithValues: harness.providers.map { ($0, "x/y") })
            ))
        })
        let old = try RunProfilesConfig.scopedProfiles(in: yaml)
        let new = ScopedRunProfiles(global: profiles, repositories: ["web": profiles, "api": profiles], harnesses: harnesses)
        yaml = try record("saving models", { try RunProfilesConfig.updating($0, from: old, to: new) }, from: yaml)
        yaml = try record("clearing models", { try RunProfilesConfig.updating($0, from: new, to: ScopedRunProfiles()) }, from: yaml)

        yaml = try record("setting max concurrent agents", { try MaxConcurrentAgents.setting(3, in: $0) }, from: yaml)
        let limits = TokenLimits(perDay: .tokens(1_000), perIssue: .off)
        yaml = try record("setting token limits", { try TokenLimits.updating($0, from: TokenLimits(), to: limits) }, from: yaml)
        let timeouts = OperationTimeouts(gitNetworkMs: 120_000, mcpToolMs: 1_200_000, pendingToolReportMs: 120_000, signInAskAfterMs: 600_000)
        yaml = try record("setting timeouts", { try OperationTimeouts.updating($0, from: OperationTimeouts(), to: timeouts) }, from: yaml)
        let updates = GitHubUpdates(fallbackPollMs: 600_000, silenceAlertMinutes: 20)
        yaml = try record("setting the GitHub updates", { try GitHubUpdates.updating($0, from: GitHubUpdates(), to: updates) }, from: yaml)
        let webhooks = LinearWebhookSettings(enabled: true, secret: .environment("SYMPHONY_LINEAR_WEBHOOK_SECRET"))
        yaml = try record("setting the Linear webhooks", {
            try LinearWebhookSettings.updating($0, from: LinearWebhookSettings(), to: webhooks)
        }, from: yaml)
        let loopLimits = DispatchLoopLimits(runs: 3, windowMs: 300_000, longRuns: 6, longWindowMs: 7_200_000)
        yaml = try record("setting the dispatch-loop limits", {
            try DispatchLoopLimits.updating($0, from: DispatchLoopLimits(), to: loopLimits)
        }, from: yaml)
        yaml = try record("setting the shadow window and the reconcile interval", {
            try DispatchSettings.updating(
                $0,
                from: DispatchSettings(),
                to: DispatchSettings(shadowWindow: 50, reconcileIntervalMs: 600_000)
            )
        }, from: yaml)
        yaml = try record("setting the ledger's artifact size cap and its history summary", {
            try LedgerSettings.updating(
                $0,
                from: LedgerSettings(),
                to: LedgerSettings(maxBytes: 52_428_800, briefEnabled: false, briefMaxTokens: 80_000)
            )
        }, from: yaml)
        yaml = try record("setting the status report's model, cadence and triggers", {
            let flipped = Dictionary(uniqueKeysWithValues: ReportTrigger.allCases.map { ($0, !$0.defaultOn) })
            return try ReportSettings.updating(
                $0,
                from: ReportSettings(),
                to: ReportSettings(model: "claude-sonnet-5-5", cadence: .hourly, triggers: flipped)
            )
        }, from: yaml)
        yaml = try record("setting the Conductor, its junctions, its time limits, its ticket filing, its final check rounds and its watch", {
            try ConductorSettings.updating(
                $0,
                from: ConductorSettings(),
                to: ConductorSettings(
                    enabled: true, junctions: [.afterQAFail], timeoutMs: 60_000, fileTickets: false, maxFiledTickets: 3,
                    watch: ConductorWatchSettings(
                        enabled: true, runMinutes: 20, runTokens: 1_000_000, minIntervalMinutes: 5, maxTurnsPerRun: 2, allowStop: true),
                    groomingTimeoutMs: 300_000, finalCheckRounds: 2
                )
            )
        }, from: yaml)
        yaml = try record("setting Anthropic's reserve", { try ProviderReserve.setting(85, of: "anthropic", in: $0) }, from: yaml)
        yaml = try record("setting OpenCode Go's reserve", { try ProviderReserve.setting(90, of: "opencode-go", in: $0) }, from: yaml)
        yaml = try record("setting allowed ticket priorities", {
            try TicketPriorities.updating($0, from: TicketPriorities(), to: TicketPriorities(priorities: [.urgent, .high]))
        }, from: yaml)
        yaml = try record("setting the board states", {
            try WorkflowStates.updating(
                $0,
                from: WorkflowStates(),
                to: WorkflowStates(codeReview: "Review", qa: "Quality", epicReview: "Epic", ciFix: "Fixing")
            )
        }, from: yaml)
        yaml = try record("turning off the built-in ticket patterns", { try BuiltInTicketPatterns.setting(false, in: $0) }, from: yaml)
        let asking = RiskRuleSettings(
            onMatch: Dictionary(uniqueKeysWithValues: RiskRule.allCases.map { ($0, RiskRuleMatch.ask) }),
            sizeCounts: .added
        )
        yaml = try record("setting the risk rules", { try RiskRuleSettings.updating($0, from: RiskRuleSettings(), to: asking) }, from: yaml)
        yaml = try record("setting the QA host tools", {
            try QAHostTools.updating($0, from: QAHostTools(), to: QAHostTools(tools: ["go", "pg_ctl"]))
        }, from: yaml)
        let macAppQA = MacAppQAPlaybook(
            projectServer: ProjectServerSettings(
                buildCmd: "make build", startCmd: "make serve", healthCheckURL: "http://127.0.0.1:8091/health",
                healthTimeoutMs: 60_000, stopSignal: .int, stopTimeoutMs: 5_000, runs: .liveQAPass
            ),
            devServerPort: 8091,
            launchEnv: [LaunchVariable(name: "HUB_OWNER_TOKEN", value: "abc")],
            windowWidth: 1440,
            windowHeight: 900,
            appearance: "light"
        )
        yaml = try record("setting the macOS app QA settings and the project server", {
            try MacAppQAPlaybook.updating($0, from: MacAppQAPlaybook(), to: macAppQA)
        }, from: yaml)
        var phases = PhaseSettings()
        for kind in PhaseKind.allCases {
            phases[kind] = PhaseSteps(steps: [PhaseStep(stepID: "work", mode: .delegated)], isDefault: false)
        }
        yaml = try record("setting every kind's step list", { try PhaseSettings.updating($0, from: PhaseSettings(), to: phases) }, from: yaml)
        yaml = try record("resetting a step list to its default", {
            var reset = phases
            reset[.qa] = .defaults(for: .qa)
            return try PhaseSettings.updating($0, from: phases, to: reset)
        }, from: yaml)
        var steppedQA = try PhaseSettings.values(in: yaml)
        steppedQA.qaStepped = true
        steppedQA[.qaPlaybook(.cli)] = PhaseSteps(steps: [PhaseStep(stepID: "work", mode: .delegated, model: "small")], isDefault: false)
        yaml = try record("turning stepped QA passes on and setting a QA playbook's step list", {
            try PhaseSettings.updating($0, from: PhaseSettings.values(in: $0), to: steppedQA)
        }, from: yaml)
        _ = try record("removing a repository", { try RepositoriesConfig.removing("api", from: $0) }, from: yaml)

        // The acceptance gate's retired mode keys still load, with a deprecation warning, until the schema drops
        // them after the deprecation window; no control writes them any more (TP-827).
        let retired: Set = ["auto_review.acceptance_gate.mode", "repositories[].acceptance_gate.mode"]
        // Setup's GitHub updates card changes these through Symphony, which writes them (TP-953).
        XCTAssertTrue(SettingsUIManifest.writtenBySymphony.isSubset(of: SettingsUIManifest.keyPaths))
        for key in SettingsUIManifest.keyPaths
        where !retired.contains(key) && !SettingsUIManifest.writtenBySymphony.contains(key)
            && !written.contains(where: { $0 == key || $0.hasPrefix(key + ".") }) {
            XCTFail("SettingsUIManifest.keyPaths lists `\(key)`, which no editor writes")
        }
    }

    func testReadsKeyPathsOfBlockMappingsListsAndFlowValues() {
        let yaml = """
            runs:  # comment
              qa: { model: x }
              landing:
                effort: low
            repositories:
            - key: web
              route:
                labels:
                  - backend
            """
        XCTAssertEqual(keyLines(yaml).map(\.path), [
            "runs", "runs.qa", "runs.landing", "runs.landing.effort",
            "repositories", "repositories[].key", "repositories[].route", "repositories[].route.labels",
            "repositories[].route.labels",
        ])
    }

    // MARK: Helpers

    /// Whether `path` is a listed key, a key under a listed free-form map (`runs.qa`) or in an item of
    /// a listed list (`phases.qa.steps[].id`), or a section holding a listed key (`execution.limits`).
    private func covers(_ path: String) -> Bool {
        SettingsUIManifest.keyPaths.contains {
            $0 == path || path.hasPrefix($0 + ".") || path.hasPrefix($0 + "[]") || $0.hasPrefix(path + ".")
        }
    }

    /// The key paths of the lines `after` adds, removes or changes compared to `before`.
    private func writtenPaths(from before: String, to after: String) -> Set<String> {
        let old = keyLines(before).map { $0.path + "\t" + $0.line }
        let new = keyLines(after).map { $0.path + "\t" + $0.line }
        var paths = Set<String>()
        for (lines, others) in [(old, new), (new, old)] {
            var remaining = others
            for line in lines {
                if let index = remaining.firstIndex(of: line) {
                    remaining.remove(at: index)
                } else {
                    paths.insert(String(line.prefix { $0 != "\t" }))
                }
            }
        }
        return paths
    }

    /// Each key or list item line of block-style YAML with its dotted key path; a list item adds `[]` to its
    /// list's path, and a scalar item reads as its list's key.
    private func keyLines(_ yaml: String) -> [(path: String, line: String)] {
        var parents: [(indent: Int, path: String)] = []
        var result: [(path: String, line: String)] = []
        for raw in yaml.components(separatedBy: "\n") {
            var content = Substring(raw.trimmingCharacters(in: .whitespaces))
            guard !content.isEmpty, !content.hasPrefix("#") else { continue }
            var indent = raw.prefix { $0 == " " }.count
            if content.hasPrefix("- ") {
                parents.removeAll { $0.indent > indent || ($0.indent == indent && $0.path.hasSuffix("[]")) }
                let item = (parents.last?.path ?? "") + "[]"
                content = content.dropFirst(2).drop { $0 == " " }
                guard let colon = content.firstIndex(of: ":"), content[colon...].hasPrefix(": ") || content.hasSuffix(":") else {
                    result.append((parents.last?.path ?? "", raw))
                    continue
                }
                parents.append((indent, item))
                indent = raw.count - content.count
            }
            guard let colon = content.firstIndex(of: ":") else { continue }
            parents.removeAll { $0.indent >= indent }
            let name = String(content[..<colon])
            let path = parents.last.map { $0.path + "." + name } ?? name
            result.append((path, raw))
            parents.append((indent, path))
        }
        return result
    }
}
