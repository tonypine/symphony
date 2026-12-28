import Foundation

// A run as the Run group and the Step list draw it (`docs/design/director-ticket-page.md` §1 facts 4, 8 and 13, §4):
// one run of an agent folded into its steps, each step into what the agent said, each tool it called and what came
// back. Built from the ticket's events feed (`run.started`, `run.ended`, `step.started`, `step.completed` with the
// `transcript` artifact each completed step carries) and, for the run now, the ticket read's `running.current_step`
// and `running.recent_lines`.

/// One line of a step's transcript: what the agent said (`say`), a tool it called with its arguments in short
/// (`tool`), or what the tool returned (`result`), with how long it took and whether it failed.
public struct TranscriptLine: Equatable, Hashable, Decodable {
    public enum Kind: String, Decodable, Equatable, Hashable {
        case say, tool, result
    }

    public var kind: Kind
    public var text: String
    /// When it happened, as Symphony wrote it; nil when the source gave no time.
    public var at: String? { didSet { date = at.flatMap(TicketPage.date) } }
    /// `at` read once, when the line is made or its `at` changes.
    public private(set) var date: Date?
    /// How long the tool took, on a result.
    public var durationMs: Int?
    /// True on a result whose tool failed.
    public var failed: Bool
    /// On a tool call, the tool's name as Symphony gave it ("Bash", "Edit"); nil on a line saved before it did.
    public var tool: String?
    /// On a tool call, the file its input names (the file it reads, writes or edits).
    public var file: String?
    /// On a tool call, its row's phrase, as Symphony designed it ("Read lib/app.ex", "Ran the tests"); nil on a line
    /// saved before Symphony gave one.
    public var phrase: String?
    /// On a call to one of Symphony's own tools, its row's SF Symbol.
    public var icon: String?
    /// The call is to one of Symphony's own tools: its row reads as Symphony doing it.
    public var symphony: Bool
    /// On a result, what came back at a glance ("12 passed", "#1204 · open").
    public var summary: String?
    /// On a failed result, why, in one sentence ("No pull request for this branch yet.", "Exited with code 1.").
    public var reason: String?
    /// On a Symphony tool's result, what a person may unfold under its row, one line each (the tests that failed).
    public var details: [String]

    enum CodingKeys: String, CodingKey { case kind, text, at, durationMs, failed, tool, file, phrase, icon, symphony, summary, reason, details }

    public init(
        kind: Kind, text: String, at: String? = nil, durationMs: Int? = nil, failed: Bool = false, tool: String? = nil, file: String? = nil,
        phrase: String? = nil, icon: String? = nil, symphony: Bool = false, summary: String? = nil, reason: String? = nil,
        details: [String] = []
    ) {
        self.kind = kind
        self.text = text
        self.at = at
        self.date = at.flatMap(TicketPage.date)
        self.durationMs = durationMs
        self.failed = failed
        self.tool = tool
        self.file = file
        self.phrase = phrase
        self.icon = icon
        self.symphony = symphony
        self.summary = summary
        self.reason = reason
        self.details = details
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        kind = try container.decode(Kind.self, forKey: .kind)
        text = try container.decode(String.self, forKey: .text)
        at = try? container.decodeIfPresent(String.self, forKey: .at)
        date = at.flatMap(TicketPage.date)
        durationMs = try? container.decodeIfPresent(Int.self, forKey: .durationMs)
        failed = (try? container.decodeIfPresent(Bool.self, forKey: .failed)) == true
        tool = (try? container.decodeIfPresent(String.self, forKey: .tool))?.trimmingWhitespace().nonEmpty
        file = (try? container.decodeIfPresent(String.self, forKey: .file))?.trimmingWhitespace().nonEmpty
        phrase = (try? container.decodeIfPresent(String.self, forKey: .phrase))?.trimmingWhitespace().nonEmpty
        icon = (try? container.decodeIfPresent(String.self, forKey: .icon))?.trimmingWhitespace().nonEmpty
        symphony = (try? container.decodeIfPresent(Bool.self, forKey: .symphony)) == true
        summary = (try? container.decodeIfPresent(String.self, forKey: .summary))?.trimmingWhitespace().nonEmpty
        reason = (try? container.decodeIfPresent(String.self, forKey: .reason))?.trimmingWhitespace().nonEmpty
        details = (try? container.decodeIfPresent([String].self, forKey: .details)) ?? []
    }

    /// The lines of a `transcript` artifact: one JSON object a line. A line that isn't one, or of a kind the app
    /// doesn't know, is skipped.
    public static func lines(_ data: Data) -> [TranscriptLine] {
        String(decoding: data, as: UTF8.self)
            .split(whereSeparator: \.isNewline)
            .compactMap { try? decoder.decode(TranscriptLine.self, from: Data($0.utf8)) }
    }

    /// A tool call's tool, as its row names it: the line's `tool`, or for a line saved before Symphony gave one, "Bash"
    /// of "Bash: mix test". Nil on another kind, or a call with neither. Only the row's drawing reads the text; what a
    /// step did is counted from `tool` alone (`ActionGist`).
    public var toolName: String? {
        guard kind == .tool else { return nil }
        if let tool { return tool }
        guard let colon = text.range(of: ": ") else { return nil }
        let name = text[..<colon.lowerBound]
        return name.isEmpty || name.contains(" ") ? nil : String(name)
    }

    /// A tool call's arguments in short, "mix test" of "Bash: mix test"; any other line's text, and a call's whose text
    /// is only its tool's name.
    public var body: String {
        guard let name = toolName else { return text }
        return text.hasPrefix(name + ": ") ? String(text.dropFirst(name.count + 2)) : (text == name ? "" : text)
    }

    /// "840 ms", "1.2 s", "2 min 4 s": how long a result's tool took.
    public var durationText: String? { durationMs.map(Self.duration) }

    static func duration(_ ms: Int) -> String {
        let ms = max(ms, 0)
        switch ms {
        case ..<1_000: return "\(ms) ms"
        case ..<10_000: return String(format: "%.1f s", Double(ms) / 1_000)
        case ..<60_000: return "\(ms / 1_000) s"
        default:
            let seconds = ms / 1_000
            return seconds % 60 == 0 ? "\(seconds / 60) min" : "\(seconds / 60) min \(seconds % 60) s"
        }
    }

    /// VoiceOver's word for the line: "The agent said: …", "Tool call Bash: mix test", "Result, failed, 1.2 s: …".
    public var accessibilityLabel: String {
        switch kind {
        case .say: return "The agent said: \(text)"
        case .tool: return "Tool call \(text)"
        case .result:
            let lead = (["Result"] + (failed ? ["failed"] : []) + [durationText].compactMap { $0 }).joined(separator: ", ")
            return "\(lead): \(text)"
        }
    }

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }()
}

/// What the ticket read says of the run now: the step it is on (nil between steps) and that step's newest lines.
public struct RunNow: Equatable {
    public struct CurrentStep: Equatable, Decodable {
        public var id: String
        public var title: String?
        public var startedAt: String? { didSet { startedDate = startedAt.flatMap(TicketPage.date) } }
        /// `startedAt` read once, when the step is made or its `startedAt` changes.
        public private(set) var startedDate: Date?

        enum CodingKeys: String, CodingKey { case id, title, startedAt }

        public init(id: String, title: String? = nil, startedAt: String? = nil) {
            self.id = id
            self.title = title
            self.startedAt = startedAt
            self.startedDate = startedAt.flatMap(TicketPage.date)
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.init(
                id: try container.decode(String.self, forKey: .id),
                title: try container.decodeIfPresent(String.self, forKey: .title),
                startedAt: try container.decodeIfPresent(String.self, forKey: .startedAt)
            )
        }
    }

    /// The setup step a host run is on while it sets up its sandbox (`running.setup_step`), with an image pull's bytes.
    public struct SetupStep: Equatable, Decodable {
        public var step: String
        public var bytesDone: Int64?
        public var bytesTotal: Int64?

        public init(step: String, bytesDone: Int64? = nil, bytesTotal: Int64? = nil) {
            self.step = step
            self.bytesDone = bytesDone
            self.bytesTotal = bytesTotal
        }

        /// "Pull the run image · 1.2 of 3.4 GB": the step, and how far it got when it tells.
        public var line: String {
            guard let done = bytesDone, let total = bytesTotal, total > 0 else { return step }
            return step + RunGroupModel.metaSeparator + Self.bytes(done, of: total)
        }

        /// "1.2 of 3.4 GB", "120 of 800 MB": both in the unit of the total.
        static func bytes(_ done: Int64, of total: Int64) -> String {
            let (unit, size): (String, Double) = total >= 1_000_000_000 ? ("GB", 1e9) : total >= 1_000_000 ? ("MB", 1e6) : ("KB", 1e3)
            func figure(_ bytes: Int64) -> String {
                let value = Double(bytes) / size
                return value >= 100 ? String(format: "%.0f", value) : String(format: "%.1f", value)
            }
            return "\(figure(done)) of \(figure(total)) \(unit)"
        }
    }

    public var currentStep: CurrentStep?
    public var lines: [TranscriptLine]
    /// The run these are of, nil when the read doesn't say: only that run's block shows them.
    public var runID: String?
    /// The run's phase as Symphony holds it: `setting_up` while a host run sets up its sandbox, else `running`.
    public var phase: String?
    public var setupStep: SetupStep?

    public init(currentStep: CurrentStep?, lines: [TranscriptLine], runID: String? = nil, phase: String? = nil, setupStep: SetupStep? = nil) {
        self.currentStep = currentStep
        self.lines = lines
        self.runID = runID
        self.phase = phase
        self.setupStep = setupStep
    }

    /// The run sets up its sandbox: nothing of its agent works yet.
    public var isSettingUp: Bool { phase == Self.settingUp }
    public static let settingUp = "setting_up"
    /// The badge's word while the run sets up (Tony, 2026-12-08).
    public static let settingUpWord = "Setting up sandbox"

    /// The ticket read's `running`, nil when no run is working on the ticket or the read doesn't say.
    public static func decode(issue data: Data) -> RunNow? {
        struct Running: Decodable {
            let runId: String?
            let currentStep: CurrentStep?
            let recentLines: [Lossy]?
            let phase: String?
            let setupStep: SetupStep?
        }
        struct Issue: Decodable {
            let running: Running?
        }
        guard let running = (try? TranscriptLine.decoder.decode(Issue.self, from: data))?.running else { return nil }
        return RunNow(
            currentStep: running.currentStep, lines: (running.recentLines ?? []).compactMap(\.line), runID: running.runId,
            phase: running.phase, setupStep: running.setupStep
        )
    }

    /// A line, or nothing when it doesn't decode, so one odd line doesn't lose the others.
    private struct Lossy: Decodable {
        let line: TranscriptLine?
        init(from decoder: Decoder) throws { line = try? TranscriptLine(from: decoder) }
    }
}

/// One step of a run, as the Step list's row shows it.
public struct RunStep: Equatable, Identifiable {
    public enum State: String, Equatable {
        /// `blocked`: a QA check that could not judge (`StepAnswer.Result.judgement`).
        case done, current, failed, paused, skipped, blocked

        /// The row's word.
        public var word: String {
            switch self {
            case .done: "Done"
            case .current: "Working"
            case .failed: "Failed"
            case .paused: "Asked a question"
            case .skipped: "Skipped"
            case .blocked: "Blocked"
            }
        }

        /// The status its mark and tint take.
        public var status: DesignTokens.Status {
            switch self {
            case .done: .done
            case .current: .working
            case .failed: .problem
            case .paused: .you
            case .skipped: .idle
            // Blocked waits on nothing the person does: the idle grey, so amber stays for what waits on them.
            case .blocked: .idle
            }
        }

        /// The mark's symbol; the current step draws a live dot instead.
        public var symbol: String {
            switch self {
            case .done: "checkmark.circle.fill"
            case .current: "circle.dotted.circle"
            case .failed: "xmark.circle.fill"
            case .paused: "questionmark.circle.fill"
            case .skipped: "arrow.uturn.forward.circle"
            case .blocked: "circle.slash"
            }
        }

        /// The glyph inside the step's round mark (the catalog's `.sl-mark`, which draws the circle itself).
        public var markSymbol: String {
            switch self {
            case .done: "checkmark"
            case .current: "circle.dotted"
            case .failed: "xmark"
            case .paused: "questionmark"
            case .skipped: "arrow.uturn.forward"
            case .blocked: "circle.slash"
            }
        }
    }

    /// Unique in its run: the step's id, numbered from its second time in the run ("code#2").
    public var id: String
    /// The step's id in the step list: "code", "tests".
    public var stepID: String
    /// "Write the code", "Tests".
    public var title: String
    public var state: State
    /// Why it was skipped, where a failed one sends the run, what a paused one waits on.
    public var reason: String?
    public var durationSeconds: Int?
    /// The step's transcript artifact, once it completed with one.
    public var transcript: TicketOutput?
    /// The newest lines of the run now's current step.
    public var liveLines: [TranscriptLine] = []
    /// The screenshots the run recorded while it was in this step.
    public var screenshots: [TicketScreenshot] = []
    /// The facts the run recorded while it was in this step, oldest first: drawn in its conversation where recorded.
    public var facts: [RunFact] = []
    /// A step of the central list the repository's manifest leaves empty (`outcome` `empty`): it ran nothing.
    public var ranNothing = false
    /// Not a step but Symphony refusing the run's push between two steps (`git.push_failed`): a failed row that stops
    /// nothing, since the run goes on to its next step.
    public var isPushRefusal = false

    public init(
        id: String, stepID: String, title: String, state: State, reason: String? = nil, durationSeconds: Int? = nil,
        transcript: TicketOutput? = nil, liveLines: [TranscriptLine] = [], screenshots: [TicketScreenshot] = [], answer: StepAnswer? = nil
    ) {
        self.id = id
        self.stepID = stepID
        self.title = title
        self.state = state
        self.reason = reason
        self.durationSeconds = durationSeconds
        self.transcript = transcript
        self.liveLines = liveLines
        self.screenshots = screenshots
        self.answer = answer
    }

    /// What the step answered, when Symphony recorded it on the step: shown above its lines.
    public var answer: StepAnswer?
    /// Why the step ended as it did, whole, as Symphony recorded it; the row shows it in one line and the opened step in full.
    public var reasonDetail: String?

    /// What stands behind the step's one-line reason, whatever its end: the failing tests, the findings, or the reason
    /// whole when it was cut. Raw, as Symphony recorded it; shown when the step unfolds.
    public var reasonOutput: String?

    /// The reason is longer than the row shows: more than a line's worth, or on several lines.
    public var hasLongReason: Bool { reasonDetail.map { $0.count > Self.rowReasonLimit || $0.contains("\n") } ?? false }
    static let rowReasonLimit = 80

    public var isLive: Bool { state == .current }

    /// A step the run stopped at: one that failed to run (not a QA check that judged the change failed), or asked.
    public var stopsTheRun: Bool {
        state == .paused || (state == .failed && answer?.judgement != .failed && !isPushRefusal)
    }

    /// Whether the step has lines to unfold into: a transcript, or the run now's lines. The step the run now is on
    /// unfolds before its first line comes, so that line fades in where the person sees it.
    public var canUnfold: Bool { isLive || transcript != nil || !liveLines.isEmpty || answer != nil || hasLongReason || reasonOutput != nil || !facts.isEmpty }

    /// What the pointer shows on a step that can't unfold.
    public var cannotUnfoldReason: String? { canUnfold ? nil : Self.nothingYet }
    public static let nothingYet = "Nothing happened in this step yet"

    /// Unfolded by default: the step it is on, and one that failed or asked a question.
    public var opensByDefault: Bool { canUnfold && [.current, .failed, .paused].contains(state) }

    public var duration: String? { durationSeconds.map(Overview.duration) }

    /// The step's row for VoiceOver: "Tests, failed, 2 minutes, back to Write the code".
    public var accessibilityLabel: String {
        ([title, state.word.lowercased(), durationSeconds.map(Overview.spokenDuration), reason].compactMap { $0 }).joined(separator: ", ")
    }

    /// The fold's button: "Expand Tests, failed", "Collapse Tests, failed".
    public func foldAccessibilityLabel(folded: Bool) -> String {
        (folded ? "Expand " : "Collapse ") + title + ", " + state.word.lowercased()
    }
}

/// One run of an agent, as the Run group shows it: its header and its steps.
/// What a person folded or unfolded by hand, over what opens by default. Only their own folds are kept, so a step
/// that comes to open by default (a step just started, the run now's step gaining its first line, one that just
/// failed) opens as the ticket read brings it, and a fold the person made stays as they left it.
public struct FoldState: Equatable {
    public private(set) var overrides: [String: Bool]

    public init(overrides: [String: Bool] = [:]) {
        self.overrides = overrides
    }

    /// Every one of `ids` pinned open when `unfolded` names it, folded otherwise.
    public init(ids: [String], unfolded: Set<String>) {
        self.init(overrides: Dictionary(ids.map { ($0, unfolded.contains($0)) }, uniquingKeysWith: { first, _ in first }))
    }

    public func isUnfolded(_ id: String, byDefault: Bool) -> Bool { overrides[id] ?? byDefault }

    public mutating func toggle(_ id: String, byDefault: Bool) {
        overrides[id] = !isUnfolded(id, byDefault: byDefault)
    }

    /// A step is open when it can unfold and the person opened it, or left it and it opens by default.
    public func isUnfolded(_ step: RunStep) -> Bool {
        step.canUnfold && isUnfolded(step.id, byDefault: step.opensByDefault)
    }

    public mutating func toggle(_ step: RunStep) {
        overrides[step.id] = !isUnfolded(step)
    }
}

public struct RunGroupModel: Equatable, Identifiable {
    public enum State: String, Equatable {
        /// `sentBack`: a review that sent the work back (the prototype's Sent back: amber, the return arrow).
        /// `blocked`: a review that could not go on; it waits on nothing the person does, so it reads idle.
        case running, passed, failed, stopped, sentBack, blocked

        public var status: DesignTokens.Status {
            switch self {
            case .running: .working
            case .passed: .done
            case .failed: .problem
            case .stopped, .blocked: .idle
            case .sentBack: .you
            }
        }

        /// The header mark's symbol; the running one draws a live dot instead.
        public var symbol: String {
            switch self {
            case .running: "circle.dotted.circle"
            case .passed: "checkmark.circle.fill"
            case .failed: "exclamationmark.triangle.fill"
            case .stopped: "stop.circle"
            case .sentBack: "arrow.uturn.backward.circle.fill"
            case .blocked: "circle.slash"
            }
        }

        /// The glyph inside the run's round mark (the catalog's `.run-head .mark`, which draws the circle itself).
        public var markSymbol: String {
            switch self {
            case .running: "circle.dotted"
            case .passed: "checkmark"
            case .failed: "exclamationmark"
            case .stopped: "stop.fill"
            case .sentBack: "arrow.uturn.backward"
            case .blocked: "circle.slash"
            }
        }

        /// The glyph of the run's badge when it is not its status's own: the return arrow of a send-back, the struck
        /// circle of a block.
        public var badgeSymbol: String? {
            switch self {
            case .sentBack: "arrow.uturn.backward"
            case .blocked: "circle.slash"
            case .running, .passed, .failed, .stopped: nil
            }
        }

        /// The state a review's verdict gives its run, from the verdict's kind and outcome as Symphony records them;
        /// nil for a verdict that keeps the run's own state (an approve, a QA pass or fail).
        public static func verdict(kind: String?, outcome: String?) -> (State, String)? {
            switch (kind?.lowercased(), outcome?.trimmingWhitespace().lowercased()) {
            case ("code_review"?, "request_changes"?), ("code_review"?, "rework"?): (.sentBack, RunGroupModel.requestChanges)
            case (_, "block"?), (_, "blocked"?): (.blocked, RunStep.State.blocked.word)
            default: nil
            }
        }
    }

    /// The word of a Code Review run whose verdict sent the work back.
    public static let requestChanges = "Request changes"

    /// The run's id.
    public var id: String
    /// "Code #2".
    public var title: String
    public var state: State
    /// "Running", "Passed", "Sent back", "Handoff".
    public var word: String
    public var durationSeconds: Int?
    public var tokens: Int?
    /// The model as a person reads it, "Claude Opus 5.5"; nil when Symphony didn't say.
    public var model: String?
    /// The effort the run profile resolved, "high"; kept apart from the model's name.
    public var effort: String?
    /// How it came out, the meta line's last words: "Asked you a question"; nil while it runs.
    public var outcome: String?
    /// Why the run ended as it did, and what it answered, when Symphony put them on its `run.ended` and no step held them.
    public var endReason: String?
    public var endAnswer: StepAnswer?
    public var steps: [RunStep]
    /// One of its events is newer than the person's last look (TP-1451): an ended run's header carries the new dot.
    public var isNew = false
    /// The run now's newest lines while it is on no step: a run that walks no steps (a QA or Code Review run), or
    /// one between two steps. Drawn under the run.
    public var liveLines: [TranscriptLine] = []
    /// The run's whole session as lines, once it ended with a transcript: what the session reader reads for a run
    /// that walks no steps.
    public var transcript: TicketOutput?
    /// The screenshots the run recorded outside its steps, oldest first.
    public var screenshots: [TicketScreenshot] = []
    /// The facts the run recorded outside its steps, oldest first: drawn in its conversation where recorded, or after
    /// its steps.
    public var facts: [RunFact] = []
    /// While the run sets up its sandbox, the step it is on (`RunNow.SetupStep.line`): the line under its head says it
    /// instead of its model and time.
    public var setupLine: String?
    /// The Conductor's turn (run kind `conductor`): the timeline folds it behind "Show all events", where its update
    /// stands on its own.
    public var isMechanical = false
    /// What the Conductor said while it watched the run (`conductor.update` with a `watch` of this run), oldest first,
    /// each with the step it comes after.
    public var conductorMessages: [RunConductorMessage] = []

    public init(
        id: String, title: String, state: State, word: String, durationSeconds: Int? = nil, tokens: Int? = nil,
        model: String? = nil, effort: String? = nil, outcome: String? = nil, steps: [RunStep] = []
    ) {
        self.id = id
        self.title = title
        self.state = state
        self.word = word
        self.durationSeconds = durationSeconds
        self.tokens = tokens
        self.model = model
        self.effort = effort
        self.outcome = outcome
        self.steps = steps
    }

    public var isLive: Bool { state == .running }

    /// The new dot on its header: an ended run with something new; the run now says it is live instead.
    public var showsNewDot: Bool { isNew && !isLive }

    /// Unfolded by default while it runs; folded once it ended.
    public var opensByDefault: Bool { isLive }

    /// The saved conversation of a run that walks no steps (a QA or Code Review run), once it ended: its session's
    /// lines, which its body draws as it drew them while it ran.
    public var savedConversation: TicketOutput? { steps.isEmpty && !isLive ? transcript : nil }

    /// A run that walks no steps and has a conversation to draw: its newest lines while it runs, its saved session once
    /// it ended. Its meta line carries "Show all events", as a step's header does for a step.
    public var hasConversation: Bool { steps.isEmpty && (isLive ? !liveLines.isEmpty : transcript != nil) }

    /// "42 min so far" while it runs, "22 min" once it ended.
    public var duration: String? {
        durationSeconds.map { Overview.duration($0) + (isLive ? " so far" : "") }
    }

    public var tokensText: String? { tokens.flatMap { $0 > 0 ? Overview.tokens($0) + " tokens" : nil } }

    /// The line under the run's head (the prototype's `.run-meta`): "Claude Opus 5.5 · 12 min · 600K tokens · Asked
    /// you a question", the time so far while it runs. Nil when it has none of them.
    public var meta: String? {
        if let setupLine { return setupLine }
        let reason = endReason.map { $0.split(whereSeparator: \.isNewline).joined(separator: " ") }
        // The run's time is the header's, at its end: said once (Tony, 2026-12-09).
        let parts: [String] = [model, tokensText, outcome, reason].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: Self.metaSeparator)
    }

    public static let metaSeparator = " · "

    /// The step the folded line names: the one it is on, else the one it stopped at (failed or asked), else its last.
    /// A QA check that judged the change failed did not stop the run, so it is not where it stopped.
    public var stoppedAt: RunStep? {
        steps.last { $0.state == .current } ?? steps.last(where: \.stopsTheRun) ?? steps.last
    }

    /// The folded line's "on Tests", "stopped at Checks", "ended after Handoff".
    public var whereText: String? {
        guard let step = stoppedAt else { return nil }
        if step.state == .current { return "on \(step.title)" }
        if step.stopsTheRun { return "stopped at \(step.title)" }
        return isLive ? "after \(step.title)" : "ended after \(step.title)"
    }

    /// The header for VoiceOver: "Code #2, running, on Tests, 42 minutes, 1.2M tokens".
    public var accessibilityLabel: String {
        let spoken = durationSeconds.map(Overview.spokenDuration)
        let new = showsNewDot ? TimelineEntry.newWords : nil
        return ([title, word.lowercased(), whereText, spoken, tokensText, model, new].compactMap { $0 }).joined(separator: ", ")
    }

    /// The fold's button: "Expand Code #1, failed".
    public func foldAccessibilityLabel(folded: Bool) -> String {
        (folded ? "Expand " : "Collapse ") + title + ", " + word.lowercased()
    }

    // MARK: - Building

    /// The run kind of the Conductor's turn.
    static let conductorKind = "conductor"

    /// Every run the history holds, oldest first; the live run with `runNow`'s current step and lines and
    /// `liveTokens`, and every running one with its duration so far against `reference`. The live run is the one
    /// `runNow` names, else the newest that reads running: a run whose end the history doesn't hold yet never takes
    /// another run's step, lines or tokens (SY-15).
    public static func groups(
        _ history: TicketEventsPayload, runNow: RunNow? = nil, liveTokens: Int? = nil, reference: Date
    ) -> [RunGroupModel] {
        let byRun = Dictionary(grouping: history.events.filter { $0.runID != nil }, by: { $0.runID! })
        let watching = Dictionary(grouping: history.events.compactMap { event -> ConductorMessage? in
            let ownRun = event.runID.flatMap { history.runs[$0] }
            return ConductorMessage(event: event, runTitle: ownRun.map { TicketEventsPayload.runTitle(kind: $0.runKind, number: $0.runNumber) })
        }.filter { $0.watchedRunID != nil }, by: { $0.watchedRunID! })
        let runs = history.runs.values
            .map { run in (run, byRun[run.runID] ?? []) }
            .sorted { lhs, rhs in
                let left = lhs.0.startedAt ?? lhs.1.first?.at ?? "", right = rhs.0.startedAt ?? rhs.1.first?.at ?? ""
                return left == right ? lhs.0.runID < rhs.0.runID : left < right
            }
        let liveRunID = runNow?.runID ?? runs.last { $0.0.status?.lowercased() == "running" }?.0.runID
        return runs
            .map { run, events in
                let live = run.runID == liveRunID && run.status?.lowercased() == "running"
                return group(
                    run, events: events, runNow: live ? runNow : nil, liveTokens: live ? liveTokens : nil, reference: reference,
                    conductorMessages: watching[run.runID] ?? []
                )
            }
    }

    /// The run `run` from its events, in the order Symphony wrote them.
    public static func group(
        _ run: TicketEventsPayload.Run, events: [TicketEventsPayload.Event], runNow: RunNow? = nil, liveTokens: Int? = nil,
        reference: Date, conductorMessages: [ConductorMessage] = []
    ) -> RunGroupModel {
        let (result, runWord) = TicketEventsPayload.runState(run)
        var state: State = switch result {
        case .current: .running
        case .done: .passed
        case .failed: .failed
        case .stopped: .stopped
        }
        var word = runWord
        // A review that sent the work back or was blocked reads so, from its verdict's kind and outcome.
        if let verdict = run.verdict, let picked = State.verdict(kind: verdict.kind, outcome: verdict.outcome) {
            (state, word) = picked
        }
        let started = events.first { $0.type == "run.started" }
        let ended = events.last { $0.type == "run.ended" }
        let startedAt = run.startedDate ?? started?.date
        let endedAt = run.endedDate ?? ended?.date
        let duration: Int? = if let ms = ended?.payload.durationMs {
            ms / 1_000
        } else if let startedAt, let end = endedAt ?? (state == .running ? reference : nil) {
            max(Int(end.timeIntervalSince(startedAt)), 0)
        } else {
            nil
        }
        let modelID = (run.model ?? started?.payload.model)?.trimmingWhitespace().nonEmpty.flatMap(Self.namedModel)
        let model = run.modelName?.trimmingWhitespace().nonEmpty.flatMap(Self.namedModel) ?? modelID.map(ModelName.display)
        let effort = (run.effort ?? started?.payload.effort)?.trimmingWhitespace().nonEmpty
        let live = state == .running
        var (steps, spans) = stepsAndSpans(events, live: live, runNow: runNow, reference: reference)
        let outside = placeScreenshots(events, in: &steps, spans: spans)
        let outsideFacts = placeFacts(events, in: &steps, spans: spans, runKind: run.runKind)
        var group = RunGroupModel(
            id: run.runID,
            title: TicketEventsPayload.runTitle(kind: run.runKind, number: run.runNumber),
            state: state,
            word: word.prefix(1).uppercased() + word.dropFirst(),
            durationSeconds: duration,
            tokens: ended?.payload.tokens ?? liveTokens,
            model: model,
            effort: effort,
            outcome: state == .running ? nil : run.outcome?.trimmingWhitespace().nonEmpty,
            steps: steps
        )
        // A run on no step (one that walks none, a QA or Code Review run, or one between steps) has its newest lines
        // under the run itself.
        if live, let runNow, runNow.currentStep == nil { group.liveLines = runNow.lines }
        // A host run setting up its sandbox says so, and the step it is on, until its agent works.
        if live, let runNow, runNow.isSettingUp {
            group.word = RunNow.settingUpWord
            group.setupLine = runNow.setupStep?.line
        }
        // The badge reads the outcome alone; why the run ended goes on its meta line.
        group.endReason = ended?.payload.reason?.trimmingWhitespace().nonEmpty
            ?? (live ? nil : TicketEventsPayload.exitReason(run.exit ?? ended?.payload.exit))
        group.endAnswer = ended?.payload.answer.flatMap { $0.entries.isEmpty ? nil : $0 }
        group.transcript = ended?.artifacts.first { $0.kind == "transcript" }?.sessionLines
        group.screenshots = outside
        group.facts = outsideFacts
        group.isMechanical = run.runKind == conductorKind
        // The Conductor's words, each steer folded into the message that sent it, stand once in time order: inside
        // the step that ran when it spoke, among the agent's lines; between the steps otherwise; in the conversation
        // of a run that walks none.
        var between: [ConductorMessage] = []
        for message in Self.steered(conductorMessages, steers: events.compactMap(RunSteer.init(event:))) {
            let fact = RunFact(id: message.id, date: message.at, kind: .conductor(message))
            if steps.isEmpty {
                group.facts.append(fact)
            } else if let at = message.at, let index = steps.indices.last(where: { spans[$0]?.contains(at) == true }) {
                group.steps[index].facts.append(fact)
            } else {
                between.append(message)
            }
        }
        group.conductorMessages = between.map { RunConductorMessage(message: $0, afterStep: afterStep($0.at, steps: steps, spans: spans)) }
        return group
    }

    /// `messages` with each of `steers` folded into the message that sent it: the newest that steered the run, written
    /// at most `steerPairing` before the steer, and sent none yet. A steer that says the message's own words adds
    /// nothing to it. A steer no message sent is a message of its own. Oldest first.
    static func steered(_ messages: [ConductorMessage], steers: [RunSteer]) -> [ConductorMessage] {
        var messages = messages
        var sent: Set<Int> = []
        for steer in steers.sorted(by: { ($0.at ?? .distantFuture) < ($1.at ?? .distantFuture) }) {
            let at = steer.at ?? .distantFuture
            let sender = messages.indices.filter { index in
                guard messages[index].watch?.steered == true, !sent.contains(index), let written = messages[index].at else { return false }
                return written <= at && at.timeIntervalSince(written) <= Self.steerPairing
            }.max { (messages[$0].at ?? .distantPast) < (messages[$1].at ?? .distantPast) }
            if let sender {
                sent.insert(sender)
                if steer.text != messages[sender].text { messages[sender].steer = steer.text }
            } else {
                sent.insert(messages.count)
                messages.append(ConductorMessage(id: steer.id, at: steer.at, text: "", watch: ConductorWatch(steered: true), steer: steer.text))
            }
        }
        return messages.sorted { ($0.at ?? .distantFuture) < ($1.at ?? .distantFuture) }
    }

    /// How far apart a steer and the message that sent it can be recorded.
    static let steerPairing: TimeInterval = 5 * 60

    /// A model Symphony names, not "none": a run with no model says nothing of it.
    static func namedModel(_ model: String) -> String? { model.lowercased() == "none" ? nil : model }

    /// The step a message written at `at` comes after: the last that started before it. Nil puts it before the first step.
    /// A message with no time, or in a run whose steps carry no times, comes after the last.
    static func afterStep(_ at: Date?, steps: [RunStep], spans: [Int: StepSpan]) -> Int? {
        guard let at, !spans.isEmpty else { return steps.indices.last }
        return spans.filter { $0.value.start <= at }.keys.max()
    }

    /// The run's steps top to bottom: each `step.started` opens one, unless that step is open already; its `step.completed` ends it; a step completed
    /// without a start (skipped) is one of its own. A step a run that ended left open failed in it.
    static func steps(_ events: [TicketEventsPayload.Event], live: Bool, runNow: RunNow?, reference: Date) -> [RunStep] {
        stepsAndSpans(events, live: live, runNow: runNow, reference: reference).steps
    }

    /// When a step ran: from its start to its end, open while it has none (the step the run is on, or the one a run
    /// ended in).
    struct StepSpan: Equatable {
        var start: Date
        var end: Date?

        func contains(_ date: Date) -> Bool { date >= start && end.map { date <= $0 } ?? true }
    }

    /// The screenshots the run's events carry, each under the step whose span holds when it was recorded (the newest
    /// such step), else returned as the run's own. A finding's screenshots are its card's, never the run's.
    static func placeScreenshots(_ events: [TicketEventsPayload.Event], in steps: inout [RunStep], spans: [Int: StepSpan]) -> [TicketScreenshot] {
        var outside: [TicketScreenshot] = []
        var seen = Set<String>()
        for event in events where event.type != "finding.recorded" {
            let shots = event.screenshots.filter { seen.insert($0.id).inserted }
            guard !shots.isEmpty else { continue }
            let index = event.date.flatMap { date in steps.indices.last { spans[$0]?.contains(date) == true } }
            if let index { steps[index].screenshots += shots } else { outside += shots }
        }
        return outside
    }

    /// The facts the run's events carry (`RunFact.facts`), each in the step it was recorded in, else returned as the
    /// run's own: a step's completion's in the step it completes, any other's in the newest step whose span holds when
    /// it was recorded.
    static func placeFacts(
        _ events: [TicketEventsPayload.Event], in steps: inout [RunStep], spans: [Int: StepSpan], runKind: String? = nil
    ) -> [RunFact] {
        var outside: [RunFact] = []
        for event in events {
            let facts = RunFact.facts(event, runKind: runKind)
            guard !facts.isEmpty else { continue }
            var index: Int?
            if event.type == "step.completed", let stepID = event.payload.stepID?.trimmingWhitespace().nonEmpty {
                index = steps.indices.last { step in steps[step].stepID == stepID && (spans[step].map { span in span.end == event.date } ?? true) }
            }
            if index == nil { index = event.date.flatMap { date in steps.indices.last { spans[$0]?.contains(date) == true } } }
            if let index { steps[index].facts += facts } else { outside += facts }
        }
        return outside
    }

    static func stepsAndSpans(
        _ events: [TicketEventsPayload.Event], live: Bool, runNow: RunNow?, reference: Date
    ) -> (steps: [RunStep], spans: [Int: StepSpan]) {
        var steps: [RunStep] = []
        var startedAt: [Int: Date] = [:]
        var endedAt: [Int: Date] = [:]
        var times: [String: Int] = [:]

        func begin(_ stepID: String, title: String?, at: Date?) -> Int {
            times[stepID, default: 0] += 1
            let count = times[stepID]!
            steps.append(RunStep(
                id: count == 1 ? stepID : "\(stepID)#\(count)", stepID: stepID, title: title?.trimmingWhitespace().nonEmpty ?? stepID,
                state: .current
            ))
            // A step the run enters again after Symphony refused its push says so.
            if steps.dropLast().last?.isPushRefusal == true { steps[steps.count - 1].title += againSuffix }
            if let at { startedAt[steps.count - 1] = at }
            return steps.count - 1
        }

        var setupIndex: [String: Int] = [:]
        for event in events where event.type == setupStepType {
            guard let name = event.payload.step?.trimmingWhitespace().nonEmpty else { continue }
            let started = event.payload.startedAt.flatMap(TicketPage.date)
            let key = name + "|" + (event.payload.startedAt ?? "")
            let index = setupIndex[key] ?? begin(setupStepPrefix + name, title: name, at: started)
            setupIndex[key] = index
            var step = steps[index]
            switch event.payload.state {
            case "done", "cached":
                step.state = .done
                step.reason = event.payload.state == "cached" ? cachedReason : nil
            case "failed":
                step.state = .failed
                step.reason = event.payload.error?.trimmingWhitespace().nonEmpty
                step.reasonDetail = step.reason
            default:
                step.state = .current
            }
            if step.state != .current, let ended = event.payload.endedAt.flatMap(TicketPage.date) {
                endedAt[index] = ended
                if let started { step.durationSeconds = max(Int(ended.timeIntervalSince(started)), 0) }
            }
            steps[index] = step
        }

        for event in events where stepEventTypes.contains(event.type) {
            let at = event.date
            // A heavy step that waits for its turn on its host says whose it waits for, until it starts.
            if event.type == heavyStepWaitingType || event.type == heavyStepStartedType {
                guard let index = steps.lastIndex(where: { $0.state == .current && !$0.stepID.hasPrefix(setupStepPrefix) }) else { continue }
                steps[index].reason = event.type == heavyStepWaitingType ? event.summary?.title?.trimmingWhitespace().nonEmpty : nil
                continue
            }
            if event.type == pushRefusedType {
                var refusal = RunStep(
                    id: "\(pushRefusedType)#\(steps.count)", stepID: pushRefusedType,
                    title: event.payload.reason?.trimmingWhitespace().nonEmpty ?? pushRefusedTitle, state: .failed
                )
                refusal.isPushRefusal = true
                steps.append(refusal)
                continue
            }
            guard let stepID = event.payload.stepID?.trimmingWhitespace().nonEmpty else { continue }
            if event.type == "step.started" {
                // A start of the step the run is on already is the same step, recorded twice.
                if steps.contains(where: { $0.stepID == stepID && $0.state == .current }) { continue }
                _ = begin(stepID, title: event.payload.title, at: at)
                continue
            }
            let index = steps.lastIndex { $0.stepID == stepID && $0.state == .current } ?? begin(stepID, title: event.payload.title, at: nil)
            var step = steps[index]
            if let title = event.payload.title?.trimmingWhitespace().nonEmpty {
                step.title = step.title.hasSuffix(againSuffix) ? title + againSuffix : title
            }
            (step.state, step.reason) = completion(event.payload)
            step.ranNothing = event.payload.outcome?.lowercased() == "empty"
            step.answer = event.payload.answer
            step.reasonDetail = event.payload.reason?.trimmingWhitespace().nonEmpty
            step.reasonOutput = event.payload.reasonDetail?.trimmingWhitespace().nonEmpty
            if let ms = event.payload.durationMs {
                step.durationSeconds = ms / 1_000
            } else if let begun = startedAt[index], let at {
                step.durationSeconds = max(Int(at.timeIntervalSince(begun)), 0)
            }
            step.transcript = event.artifacts.first { $0.kind == "transcript" }.map(\.output)
            steps[index] = step
            if let at { endedAt[index] = at }
        }

        // The run now's step, written to the read before the feed has its start; its setup step is the feed's own.
        if live, let current = runNow?.currentStep, current.id != setupCurrentStepID,
           !steps.contains(where: { $0.stepID == current.id && $0.state == .current }) {
            _ = begin(current.id, title: current.title, at: current.startedDate)
        }

        for index in steps.indices where steps[index].state == .current {
            if live {
                if let begun = startedAt[index] { steps[index].durationSeconds = max(Int(reference.timeIntervalSince(begun)), 0) }
                if let runNow, runNow.currentStep?.id == steps[index].stepID { steps[index].liveLines = runNow.lines }
            } else {
                steps[index].state = .failed
                steps[index].reason = endedInStep
            }
        }
        let spans = Dictionary(uniqueKeysWithValues: startedAt.map { index, start in (index, StepSpan(start: start, end: endedAt[index])) })
        return (steps, spans)
    }

    static let heavyStepWaitingType = "heavy_step.waiting"
    static let heavyStepStartedType = "heavy_step.started"
    private static let stepEventTypes: Set<String> = ["step.started", "step.completed", pushRefusedType, heavyStepWaitingType, heavyStepStartedType]

    static let endedInStep = "The run ended during this step"

    /// A host run's setup steps (`run.setup_step`): drawn first among its steps, each with its time.
    public static let setupStepType = "run.setup_step"
    /// Symphony refused the run's push (`git.push_failed`), as the step rows say it.
    public static let pushRefusedType = "git.push_failed"
    static let pushRefusedTitle = "Push refused"
    /// The title of a step the run enters again after a refused push.
    public static let againSuffix = " (again)"
    static let setupStepPrefix = "setup:"
    /// The id the ticket read gives the setup step a run is on.
    static let setupCurrentStepID = "setup"
    static let cachedReason = "Cached"

    /// Where a failed step's `returns_to` says the run ends there.
    public static let runEnds = "end"

    /// What the row of a failed step that ends the run says.
    public static func endsTheRun(reason: String? = nil) -> String {
        "the run ends here" + (reason.map { ": \($0)" } ?? "")
    }

    /// A `step.completed`'s state and its reason. A step that ran to an answer and judged it (a QA check's
    /// `result.status`) is drawn with what it judged; "the step ran" is not what the row says.
    static func completion(_ payload: TicketEventsPayload.Payload) -> (RunStep.State, String?) {
        switch payload.outcome?.lowercased() {
        case "passed":
            // A check that judged its step not a pass says why in one sentence: that is its row's reason.
            return (payload.answer?.judgement ?? .done, payload.reason?.trimmingWhitespace().nonEmpty ?? payload.answer?.result?.why)
        case "failed":
            let reason = payload.reason?.trimmingWhitespace().nonEmpty
            if payload.returnsTo?.trimmingWhitespace() == runEnds { return (.failed, endsTheRun(reason: reason)) }
            let back = payload.returnsToTitle?.trimmingWhitespace().nonEmpty ?? payload.returnsTo?.trimmingWhitespace().nonEmpty
            return (.failed, back.map { "back to \($0)" } ?? reason)
        case "paused": return (.paused, "waiting on your answer")
        case "skipped": return (.skipped, payload.reason?.trimmingWhitespace().nonEmpty)
        // A step of the central list whose box the repository's manifest leaves empty: it ran nothing.
        case "empty": return (.skipped, payload.reason?.trimmingWhitespace().nonEmpty.map { "nothing to run: \($0)" } ?? "nothing to run")
        default: return (.done, payload.reason?.trimmingWhitespace().nonEmpty)
        }
    }
}

/// A row of a run's step list: a step, or steps in a row that ran nothing because the repository's manifest names no
/// check for them, drawn as one row that unfolds into them ("7 checks skipped: the manifest has no checks").
public enum StepListItem: Equatable, Identifiable {
    case step(RunStep)
    case ranNothing([RunStep])

    public var id: String {
        switch self {
        case let .step(step): step.id
        case let .ranNothing(steps): "ran-nothing:" + (steps.first?.id ?? "")
        }
    }

    /// The fewest steps in a row that fold into one row.
    public static let foldsFrom = 2

    /// `steps` as their rows, oldest first.
    public static func items(_ steps: [RunStep]) -> [StepListItem] {
        var items: [StepListItem] = []
        var run: [RunStep] = []
        func flush() {
            if run.count >= foldsFrom { items.append(.ranNothing(run)) } else { items += run.map(StepListItem.step) }
            run = []
        }
        for step in steps {
            if step.ranNothing { run.append(step) } else { flush(); items.append(.step(step)) }
        }
        flush()
        return items
    }

    /// "7 checks skipped: the manifest has no checks".
    public static func ranNothingTitle(_ count: Int) -> String {
        "\(count) \(count == 1 ? "check" : "checks") skipped: the manifest has no checks"
    }
}

/// A model's name as a person reads it, for a Symphony whose feed doesn't name it (`model_name`): its id read as
/// Symphony reads it, so `claude-opus-5-5` is "Claude Opus 5.5" and `claude-haiku-4-5-20251001` "Claude Haiku 4.5".
public enum ModelName {
    static let upper: [String: String] = ["gpt": "GPT", "glm": "GLM", "ai": "AI"]

    public static func display(_ id: String) -> String {
        let name: String = id.split(separator: "/").last.map(String.init) ?? id
        var parts: [String] = name.split(separator: "-").map { String($0) }
        if let last = parts.last, last.count == 8, last.allSatisfy(\.isNumber) { parts.removeLast() }
        var words: [String] = []
        var version: [String] = []
        // Numbers next to each other are one version ("5", "5" is "5.5"); any other part is a word.
        for part in parts {
            if part.allSatisfy(\.isNumber) {
                version.append(part)
                continue
            }
            if !version.isEmpty { words.append(version.joined(separator: ".")); version = [] }
            words.append(upper[part] ?? (part.prefix(1).uppercased() + part.dropFirst()))
        }
        if !version.isEmpty { words.append(version.joined(separator: ".")) }
        return words.joined(separator: " ")
    }
}

/// The transcripts of the steps a person unfolded, read through the window's API client on a step's first unfold
/// and kept by artifact id: an id is the hash of its bytes, so what it names never changes.
@MainActor
public final class StepTranscripts: ObservableObject {
    public enum Lines: Equatable {
        case loading
        case loaded([TranscriptLine])
        /// Symphony no longer keeps it (`available: false`, a 404 or a 410).
        case unavailable
        /// It couldn't be read just now; unfolding the step again reads it again.
        case failed
    }

    public typealias Get = (_ path: String) async -> APIAnswer

    /// How many transcripts it keeps; past that the oldest goes.
    public static let capacity = 32

    @Published public private(set) var transcripts: [String: Lines] = [:]
    /// Every path it asked for, oldest first.
    public private(set) var requests: [String] = []
    private var loadedOrder: [String] = []
    private let get: Get

    public init(get: @escaping Get) {
        self.get = get
    }

    /// What the unfolded step shows now.
    public func lines(_ transcript: TicketOutput) -> Lines {
        guard transcript.available else { return .unavailable }
        return transcripts[transcript.id] ?? .loading
    }

    /// Reads `transcript` unless it is kept, being read, or unavailable.
    @discardableResult
    public func load(_ transcript: TicketOutput) -> Task<Void, Never>? {
        guard transcript.available else { return nil }
        switch transcripts[transcript.id] {
        case .loading?, .loaded?, .unavailable?: return nil
        case .failed?, nil: break
        }
        transcripts[transcript.id] = .loading
        requests.append(transcript.path)
        return Task {
            let answer = await get(transcript.path)
            store(Self.lines(answer), for: transcript.id)
        }
    }

    /// Keeps `lines` as `id`'s, as a read would: the snapshots draw a step's lines without a server.
    public func keep(_ lines: [TranscriptLine], for id: String) {
        store(.loaded(lines), for: id)
    }

    /// What an answer to an artifact's GET shows.
    nonisolated static func lines(_ answer: APIAnswer) -> Lines {
        switch answer {
        case let .answered(data, 200): return .loaded(TranscriptLine.lines(data))
        case .answered(_, 404), .answered(_, 410): return .unavailable
        case .answered, .unreachable: return .failed
        }
    }

    private func store(_ lines: Lines, for id: String) {
        transcripts[id] = lines
        guard case .loaded = lines else { return }
        loadedOrder.removeAll { $0 == id }
        loadedOrder.append(id)
        while loadedOrder.count > Self.capacity {
            transcripts[loadedOrder.removeFirst()] = nil
        }
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}

/// The Conductor's guidance to a running run (`conductor.steer`): folded into the Conductor's message that sent it.
public struct RunSteer: Equatable, Identifiable {
    public var id: String
    public var at: Date?
    public var text: String

    public init(id: String, at: Date?, text: String) {
        self.id = id
        self.at = at
        self.text = text
    }

    /// The steer `event` records; nil for any other event, or one with no text.
    public init?(event: TicketEventsPayload.Event) {
        guard event.type == "conductor.steer", let text = event.payload.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        self.init(id: event.id, at: event.date, text: text)
    }
}

/// A message of the Conductor inside a run's group, with the step it comes after.
public struct RunConductorMessage: Equatable, Identifiable {
    public var message: ConductorMessage
    /// The index of the step it follows; nil puts it above the first step.
    public var afterStep: Int?

    public var id: String { message.id }

    public init(message: ConductorMessage, afterStep: Int?) {
        self.message = message
        self.afterStep = afterStep
    }
}
