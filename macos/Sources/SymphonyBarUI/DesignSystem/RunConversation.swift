import SwiftUI
import SymphonyBarCore

// A step's lines as a conversation (`docs/design/prototypes/run-conversation/`, approved 2026-11-24): the agent's notes
// at reading size across the column, what each note did folded into one line under it, a failure in its own row in the
// problem mark, one line, and the minute above an entry when it changes. 12 pt between entries, 4 pt between a note and
// its fold line. A click on a fold line unfolds its actions, one designed line each (`ConversationActionRow`); what a
// tool returned shows, in monospace, only behind a row's disclosure.

// MARK: - The conversation

/// A step's conversation, top to bottom, its groups folded or unfolded as `folds` says.
public struct RunConversationView: View {
    public var componentName = "run-conversation-view"

    let entries: [ConversationEntry]
    @Binding var folds: ConversationFolds
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(entries: [ConversationEntry], folds: Binding<ConversationFolds>) {
        self.entries = entries
        _folds = folds
    }

    public var body: some View { componentBody.componentElement(named: componentName) }

    @ViewBuilder private var componentBody: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                ConversationEntryView(entry: entry, open: folds.isOpen(entry.id)) {
                    withAnimation(.motion(.standard, reduceMotion: reduceMotion)) { folds.toggle(entry.id, among: entries.map(\.id)) }
                }
                .padding(.top, index == 0 ? 0 : Self.spacing(entries[index - 1], entry))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Self.accessibilityLabel)
    }

    /// Between two entries.
    public static let entrySpacing: CGFloat = DesignTokens.Space.s3
    /// Between two facts in a row with no minute line between them: a step list's row spacing, so what a step
    /// recorded reads as rows at the pitch of the steps around them.
    public static let factSpacing: CGFloat = StepListMetrics.rowSpacing

    static func spacing(_ previous: ConversationEntry, _ entry: ConversationEntry) -> CGFloat {
        previous.kind == .fact && entry.kind == .fact && entry.minute == nil ? factSpacing : entrySpacing
    }
    /// Between a note and its fold line.
    public static let foldSpacing: CGFloat = DesignTokens.Space.s1
    public static let accessibilityLabel = "What the agent said and did"
}

extension RunConversationView: NamedComponent {}

/// One entry: its minute line when the minute changed, then its note and fold line, its fold line alone, or its failure.
struct ConversationEntryView: View {
    let entry: ConversationEntry
    let open: Bool
    let toggle: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let minute = entry.minute {
                ConversationMinuteLine(minute: minute)
                    .padding(.bottom, 2)
            }
            switch entry.kind {
            case .note:
                if let note = entry.note { ConversationNote(text: note.text) }
                if entry.hasFold {
                    fold.padding(.top, RunConversationView.foldSpacing)
                }
            case .actions:
                fold
            case .failure:
                if let failure = entry.failure { ConversationActionRow(row: failure.row, repeats: entry.repeats) }
                if entry.working { ConversationWorkingMark().padding(.top, RunConversationView.foldSpacing) }
            case .fact:
                if let fact = entry.fact { ConversationFact(fact: fact, open: open, toggle: toggle) }
                if entry.working { ConversationWorkingMark().padding(.top, RunConversationView.foldSpacing) }
            }
        }
    }

    @ViewBuilder private var fold: some View {
        ConversationFoldLine(gist: entry.gist, open: open, working: entry.working, toggle: toggle)
        if open, !entry.actions.isEmpty {
            ConversationActionRows(actions: entry.actions)
                .padding(.top, DesignTokens.Space.s1)
                .transition(.opacity)
        }
    }
}

// MARK: - Note

/// What the agent wrote: the compact reading style, the full width of the column, its Markdown rendered (bold, italic,
/// inline code, lists, paragraphs and code blocks). Never cut.
public struct ConversationNote: View {
    public var componentName = "conversation-note"

    let markup: ConductorMarkup

    public init(text: String) {
        markup = RunNote.markup(text)
    }

    public var body: some View { componentBody.componentElement(named: componentName) }

    @ViewBuilder private var componentBody: some View {
        ConductorMarkupText(markup: markup, style: .readingCompact)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("The agent said: " + markup.plainText)
    }
}

extension ConversationNote: NamedComponent {}

// MARK: - Fold line

/// A group's one line: its chevron, "3 actions" ("2 actions so far" while the run works on it), and its gist, the files
/// written or edited as chips. "Working" follows while the run works on the group. A click unfolds or folds it.
public struct ConversationFoldLine: View {
    public var componentName = "conversation-fold-line"

    let gist: ActionGist
    let open: Bool
    let working: Bool
    let toggle: () -> Void
    @State private var hovered = false

    public init(gist: ActionGist, open: Bool, working: Bool = false, toggle: @escaping () -> Void = {}) {
        self.gist = gist
        self.open = open
        self.working = working
        self.toggle = toggle
    }

    public var body: some View { componentBody.componentElement(named: componentName) }

    @ViewBuilder private var componentBody: some View {
        if gist.count == 0 {
            if working { ConversationWorkingMark() }
        } else {
            Button(action: toggle) { line }
                .buttonStyle(.plain)
                .onHover { hovered = $0 }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(accessibilityLabel)
                .accessibilityValue(open ? "Expanded" : "Collapsed")
                .accessibilityAddTraits(.isButton)
        }
    }

    private var line: some View {
        FlowLayout(spacing: DesignTokens.Space.s1, lineSpacing: 2) {
            FoldLineCount(count: gist.countText(soFar: working), hasGist: !gist.parts.isEmpty, open: open, hovered: hovered)
            ForEach(Array(gist.parts.enumerated()), id: \.offset) { index, part in
                partView(part, last: index == gist.parts.count - 1)
            }
            if working { ConversationWorkingMark() }
        }
        .contentShape(Rectangle())
    }

    @ViewBuilder private func partView(_ part: ActionGist.Part, last: Bool) -> some View {
        switch part {
        case let .wrote(files):
            word("wrote")
            ForEach(files, id: \.self) { ConversationFileChip(name: $0) }
        case let .edited(files):
            word("edited")
            ForEach(files, id: \.self) { ConversationFileChip(name: $0) }
        case let .words(words):
            word(last ? words : words + ",")
        }
    }

    private func word(_ text: String) -> some View {
        Text(text)
            .font(DesignTokens.TypeStyle.secondary.font)
            .foregroundStyle(DesignTokens.TextColor.secondary.color)
    }

    private var accessibilityLabel: String {
        ([gist.countText(soFar: working), gist.text.isEmpty ? nil : gist.text, working ? ConversationWorkingMark.word : nil].compactMap { $0 })
            .joined(separator: ", ")
    }
}

extension ConversationFoldLine: NamedComponent {}

/// A fold line's start: its chevron, how much it folds in bold, and the dot before its gist.
private struct FoldLineCount: View {
    let count: String
    let hasGist: Bool
    let open: Bool
    let hovered: Bool

    var body: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(DesignTokens.TextColor.secondary.color)
            .rotationEffect(.degrees(open ? 90 : 0))
            .frame(width: 12)
        Text(count)
            .font(DesignTokens.TypeStyle.secondary.font.weight(.semibold))
            .foregroundStyle(hovered ? DesignTokens.TextColor.primary.color : DesignTokens.TextColor.secondary.color)
            .fixedSize()
        if hasGist {
            Text(verbatim: "·")
                .font(DesignTokens.TypeStyle.secondary.font)
                .foregroundStyle(DesignTokens.TextColor.tertiary.color)
        }
    }
}

/// What a run recorded side by side, in one fold line: "10 checks proved · c17, c18, …", "3 notes · Choices: …". A
/// click unfolds a line for each proof with its checks, each note whole, or a line for each event.
public struct ConversationFactGroup: View {
    public var componentName = "conversation-fact-group"

    let group: RunFactGroup
    let open: Bool
    let toggle: () -> Void
    @State private var hovered = false

    public init(group: RunFactGroup, open: Bool, toggle: @escaping () -> Void = {}) {
        self.group = group
        self.open = open
        self.toggle = toggle
    }

    public var body: some View { componentBody.componentGroup(named: componentName) }

    @ViewBuilder private var componentBody: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: toggle) { line }
                .buttonStyle(.plain)
                .onHover { hovered = $0 }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(group.count + ", " + group.gist)
                .accessibilityValue(open ? "Expanded" : "Collapsed")
                .accessibilityAddTraits(.isButton)
            if open {
                VStack(alignment: .leading, spacing: group.content == .notes ? DesignTokens.Space.s3 : ConversationActionRow.rowSpacing) {
                    ForEach(Array(group.rows.enumerated()), id: \.offset) { _, row in
                        switch group.content {
                        case .checks:
                            ConversationProvedChecks(proof: row.text, checkIDs: row.checkIDs)
                        case .notes:
                            // Each note whole, behind its own hairline: where one ends and the next begins.
                            HStack(alignment: .top, spacing: DesignTokens.Space.s2) {
                                HairlineDivider(.vertical)
                                ConversationNote(text: row.text)
                            }
                            .fixedSize(horizontal: false, vertical: true)
                        case .events:
                            Text(row.text)
                                .font(DesignTokens.TypeStyle.secondary.font)
                                .foregroundStyle(DesignTokens.TextColor.secondary.color)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                        }
                    }
                }
                .padding(.top, DesignTokens.Space.s1)
                .padding(.leading, DesignTokens.Space.s4)
                .transition(.opacity)
            }
        }
    }

    private var line: some View {
        HStack(alignment: .center, spacing: DesignTokens.Space.s1) {
            FoldLineCount(count: group.count, hasGist: !open, open: open, hovered: hovered)
            if !open {
                Text(group.gist)
                    .font(DesignTokens.TypeStyle.secondary.font)
                    .foregroundStyle(DesignTokens.TextColor.secondary.color)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        // A step row's height: groups one after the other read at the pitch of the steps around them.
        .frame(minHeight: StepListMetrics.rowHeight)
        .contentShape(Rectangle())
    }
}

extension ConversationFactGroup: NamedComponent {}

/// A file written or edited, named in a fold line: its name after a document glyph, in a hairline capsule. A
/// finding's file carries its lines after the name ("DoneRow.swift  70–79").
public struct ConversationFileChip: View {
    public var componentName = "conversation-file-chip"

    let name: String
    let detail: String?

    public init(name: String, detail: String? = nil) {
        self.name = name
        self.detail = detail
    }

    public var body: some View { componentBody.componentGroup(named: componentName) }

    @ViewBuilder private var componentBody: some View {
        HStack(spacing: 3) {
            Image(systemName: "doc")
                .font(.system(size: 9, weight: .medium))
            Text(name)
                .font(DesignTokens.TypeStyle.caption.font)
                .lineLimit(1)
                .truncationMode(.middle)
            if let detail {
                Text(detail)
                    .font(DesignTokens.TypeStyle.caption.font)
                    .foregroundStyle(DesignTokens.TextColor.tertiary.color)
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.leading, 2)
            }
        }
        .foregroundStyle(DesignTokens.TextColor.secondary.color)
        .padding(.horizontal, DesignTokens.Chip.padding + 1)
        .padding(.vertical, 1)
        .background {
            RoundedRectangle(cornerRadius: DesignTokens.Chip.radius, style: .continuous)
                .strokeBorder(DesignTokens.Surface.separator.color, lineWidth: 1)
        }
    }
}

extension ConversationFileChip: NamedComponent {}

/// "Working", after the live dot: the run works on this entry.
public struct ConversationWorkingMark: View {
    public var componentName = "conversation-working-mark"

    public init() {}

    public var body: some View { componentBody.componentElement(named: componentName) }

    @ViewBuilder private var componentBody: some View {
        HStack(spacing: DesignTokens.Space.s1) {
            StatusDot(.working, size: .regular, live: true)
            Text(Self.word)
                .font(DesignTokens.TypeStyle.secondary.font.weight(.medium))
                .foregroundStyle(DesignTokens.Status.working.text)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.word)
    }

    public static let word = "Working"
}

extension ConversationWorkingMark: NamedComponent {}

// MARK: - Failure

/// An action as one line (`ActionRow`), collapsed by default: its mark, what was done in words and what came back at a
/// glance. One of Symphony's own tools wears its icon on an accent tile, "Symphony did this"; the agent's own tools a
/// quiet glyph. A failure is the same line with the problem mark and why it failed, never a card: the agent's tools
/// fail as a normal part of its work. The same failure back to back is one row with its count ("×8"). A click shows what
/// came back, whole, in monospace.
public struct ConversationActionRow: View {
    public var componentName = "conversation-action-row"

    let row: ActionRow
    let repeats: Int
    @State private var open: Bool
    @State private var hovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(row: ActionRow, repeats: Int = 1, open: Bool = false) {
        self.row = row
        self.repeats = repeats
        _open = State(initialValue: open)
    }

    public var body: some View { componentBody.componentGroup(named: componentName) }

    private var expandable: Bool { !row.detail.isEmpty }

    @ViewBuilder private var componentBody: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                guard expandable else { return }
                withAnimation(.motion(.standard, reduceMotion: reduceMotion)) { open.toggle() }
            } label: {
                line
            }
            .buttonStyle(.plain)
            .onHover { hovered = $0 }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityLabel)
            .accessibilityAddTraits(expandable ? .isButton : [])
            .accessibilityHint(expandable ? (open ? "Hides what came back" : "Shows what came back") : "")
            if open, expandable {
                detail
                    .padding(.top, DesignTokens.Space.s1)
                    .padding(.bottom, DesignTokens.Space.s2)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// What the row unfolds to, attached to it: a hairline leader dropping from the mark's centre, the content at the
    /// phrase's start. Items read in the regular style; only a command's output is monospace.
    private var detail: some View {
        HStack(alignment: .top, spacing: Self.markWidth / 2 + DesignTokens.Space.s2 - HairlineDivider.thickness) {
            HairlineDivider(.vertical)
            Group {
                switch row.detail {
                case .none:
                    EmptyView()
                case let .items(items):
                    VStack(alignment: .leading, spacing: Self.itemSpacing) {
                        ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                            Text(item)
                                .font(DesignTokens.TypeStyle.secondary.font)
                                .foregroundStyle(DesignTokens.TextColor.secondary.color)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                case let .output(output):
                    Text(output)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(DesignTokens.TextColor.secondary.color)
                        .lineLimit(Self.detailLines)
                        .truncationMode(.tail)
                        .lineSpacing(Self.itemSpacing)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
            .padding(.vertical, Self.itemSpacing)
        }
        .padding(.leading, Self.markWidth / 2)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var line: some View {
        HStack(alignment: .center, spacing: DesignTokens.Space.s2) {
            mark
            (Text(row.phrase).foregroundStyle(phraseColor) + outcomeText)
                .font(DesignTokens.TypeStyle.secondary.font)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
            if repeats > 1 {
                Text(Self.count(repeats))
                    .font(DesignTokens.TypeStyle.label.font)
                    .foregroundStyle(DesignTokens.TextColor.tertiary.color)
                    .monospacedDigit()
                    .fixedSize()
            }
            if expandable {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(DesignTokens.TextColor.tertiary.color)
                    .rotationEffect(.degrees(open ? 90 : 0))
                    .opacity(hovered || open ? 1 : 0)
            }
        }
        .frame(minHeight: Self.lineHeight)
        .contentShape(Rectangle())
    }

    @ViewBuilder private var mark: some View {
        let symbol = row.failed ? Self.failedSymbol : row.icon
        let tint = row.failed ? DesignTokens.Status.problem.tint : (row.actor == .symphony ? DesignTokens.ColorToken.accentText.color : DesignTokens.TextColor.tertiary.color)
        Image(systemName: symbol)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: Self.markWidth, height: Self.markWidth)
            .background {
                if row.actor == .symphony {
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(row.failed ? DesignTokens.Status.problem.tint.opacity(DesignTokens.Chip.tint) : DesignTokens.ColorToken.accentTint.color)
                }
            }
    }

    private var phraseColor: Color {
        row.actor == .symphony ? DesignTokens.TextColor.primary.color : DesignTokens.TextColor.secondary.color
    }

    private var outcomeText: Text {
        guard let outcome = row.outcome else { return Text("") }
        // The agent's own command failing is a normal part of its work: only Symphony's tools say why in the problem tint.
        let color = row.failed && row.actor == .symphony ? DesignTokens.Status.problem.text : DesignTokens.TextColor.tertiary.color
        return Text(" · " + ActionRow.clause(outcome)).foregroundColor(color)
    }

    /// "×8".
    static func count(_ repeats: Int) -> String { "×\(repeats)" }

    /// The mark's square, and the indent of what came back.
    static let markWidth: CGFloat = 16
    /// A row's line: its mark with room above and below.
    static let lineHeight: CGFloat = 20
    /// Between two rows.
    public static let rowSpacing: CGFloat = DesignTokens.Space.s1
    /// Between a row's items, tighter than between rows.
    static let itemSpacing: CGFloat = 2
    /// How many lines of what came back the disclosure shows.
    static let detailLines = 14
    static let failedSymbol = "xmark.circle.fill"

    private var accessibilityLabel: String {
        let who = row.actor == .symphony ? "Symphony" : "The agent"
        let times = repeats > 1 ? "\(repeats) times in a row" : nil
        return [who + ": " + row.text, row.failed ? "failed" : nil, times].compactMap { $0 }.joined(separator: ", ")
    }
}

extension ConversationActionRow: NamedComponent {}

// MARK: - Minute line

/// The time above an entry, when the minute changed from the entry before: small, quiet, in no column of its own.
public struct ConversationMinuteLine: View {
    public var componentName = "conversation-minute-line"

    let minute: String

    public init(minute: String) {
        self.minute = minute
    }

    public var body: some View { componentBody.componentElement(named: componentName) }

    @ViewBuilder private var componentBody: some View {
        Text(minute)
            .font(DesignTokens.TypeStyle.caption.font)
            .foregroundStyle(DesignTokens.TextColor.tertiary.color)
            .monospacedDigit()
            .accessibilityLabel("At " + minute)
    }
}

extension ConversationMinuteLine: NamedComponent {}

// MARK: - Unfolded actions

/// A group's actions unfolded: one line each (`ConversationActionRow`), reads and searches side by side as one.
struct ConversationActionRows: View {
    let actions: [RunAction]

    var body: some View {
        VStack(alignment: .leading, spacing: ConversationActionRow.rowSpacing) {
            ForEach(Array(ActionRow.rows(actions).enumerated()), id: \.offset) { _, row in
                ConversationActionRow(row: row)
            }
        }
        .padding(.leading, DesignTokens.Space.s4)
    }
}

// MARK: - Facts

/// A fact the run recorded, as its component (TP-1698): a verdict chip with its findings' files and lines, a QA step's
/// answer, evidence with its counts, measured values and named pictures, a test-result line, the checks a test proves,
/// the files and commits a run changed. Drawn from the fact's typed values alone.
public struct ConversationFact: View {
    let fact: RunFact
    let open: Bool
    let toggle: () -> Void

    public init(fact: RunFact, open: Bool = false, toggle: @escaping () -> Void = {}) {
        self.fact = fact
        self.open = open
        self.toggle = toggle
    }

    public var body: some View {
        switch fact.kind {
        case let .verdict(verdict):
            ConversationVerdict(verdict: verdict)
        case let .answer(marks, measures):
            VStack(alignment: .leading, spacing: DesignTokens.Space.s1) {
                if !marks.isEmpty { ConversationAnswerMarks(marks: marks) }
                if !measures.isEmpty { ConversationMeasures(measures: measures) }
            }
        case let .evidence(counts, measures, pictures):
            ConversationEvidence(counts: counts, measures: measures, pictures: pictures)
        case let .testResult(result):
            ConversationTestResultLine(result: result)
        case .provedChecks, .notes, .events:
            if let group = RunFactGroup(fact.kind) { ConversationFactGroup(group: group, open: open, toggle: toggle) }
        case let .changes(changes):
            ConversationChanges(changes: changes)
        case let .conductor(message):
            ConductorRunNote(message: message, showsTime: false)
        }
    }
}

/// A small capsule in a status's tint: its glyph, a title and, quieter, what it counts or says ("Step 6 evidence 4").
public struct ConversationFactChip: View {
    public var componentName = "conversation-fact-chip"

    let status: DesignTokens.Status
    let symbol: String
    let title: String
    let detail: String?

    public init(status: DesignTokens.Status, symbol: String, title: String, detail: String? = nil) {
        self.status = status
        self.symbol = symbol
        self.title = title
        self.detail = detail
    }

    public var body: some View { componentBody.componentElement(named: componentName) }

    @ViewBuilder private var componentBody: some View {
        HStack(spacing: DesignTokens.Space.s1) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(status.tint)
            Text(title)
                .font(DesignTokens.TypeStyle.caption.font.weight(.semibold))
                .foregroundStyle(DesignTokens.TextColor.primary.color)
                .lineLimit(1)
            if let detail {
                Text(detail)
                    .font(DesignTokens.TypeStyle.caption.font)
                    .foregroundStyle(status == .done || status == .idle ? DesignTokens.TextColor.secondary.color : status.text)
                    .monospacedDigit()
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, DesignTokens.Chip.padding + 3)
        .padding(.vertical, 2)
        .background {
            Capsule(style: .continuous).fill(status.tint.opacity(DesignTokens.Chip.tint))
            Capsule(style: .continuous).strokeBorder(status.tint.opacity(0.35), lineWidth: 1)
        }
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(([title, detail].compactMap { $0 }).joined(separator: ", "))
    }
}

extension ConversationFactChip: NamedComponent {}

/// A review's verdict: its chip in its run's treatment ("Request changes": amber, the return arrow), how many major
/// gaps its trace found, then each
/// finding's file with its lines.
public struct ConversationVerdict: View {
    public var componentName = "conversation-verdict"

    let verdict: RunFact.Verdict

    public init(verdict: RunFact.Verdict) {
        self.verdict = verdict
    }

    public var body: some View { componentBody.componentElement(named: componentName) }

    @ViewBuilder private var componentBody: some View {
        FlowLayout(spacing: DesignTokens.Space.s2, lineSpacing: DesignTokens.Space.s1) {
            Badge(status: verdict.state.status, word: verdict.word, symbol: verdict.state.badgeSymbol)
            if !verdict.majorGaps.isEmpty {
                ConversationFactChip(status: .problem, symbol: "exclamationmark.triangle", title: TraceGap.majorsText(verdict.majorGaps.count))
                    .help(verdict.majorGaps.map(\.missing).joined(separator: "\n"))
            }
            ForEach(Array(verdict.findings.enumerated()), id: \.offset) { _, finding in
                if let name = finding.fileName {
                    ConversationFileChip(name: name, detail: finding.linesText)
                        .help(finding.summary ?? finding.file ?? name)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
    }

    private var accessibilityLabel: String {
        let files = verdict.findings.compactMap { finding in finding.fileName.map { name in finding.linesText.map { name + " lines " + $0 } ?? name } }
        let gaps = verdict.majorGaps.isEmpty ? [] : [TraceGap.majorsText(verdict.majorGaps.count)]
        return (["Verdict: " + verdict.word] + gaps + files).joined(separator: ", ")
    }
}

extension ConversationVerdict: NamedComponent {}

/// A QA step's answer: one chip per judged step, its state's glyph and word ("Step 3 Failed"); Blocked in the idle
/// grey with a struck circle.
public struct ConversationAnswerMarks: View {
    public var componentName = "conversation-answer-marks"

    let marks: [RunFact.Mark]

    public init(marks: [RunFact.Mark]) {
        self.marks = marks
    }

    public var body: some View { componentBody.componentGroup(named: componentName) }

    @ViewBuilder private var componentBody: some View {
        FlowLayout(spacing: DesignTokens.Space.s2, lineSpacing: DesignTokens.Space.s1) {
            ForEach(Array(marks.enumerated()), id: \.offset) { _, mark in
                ConversationFactChip(status: mark.state.status, symbol: mark.state.symbol, title: mark.title, detail: mark.word)
            }
        }
    }
}

extension ConversationAnswerMarks: NamedComponent {}

/// Measured values, one quiet line each: "Window width 1440 pt"; one that missed its expected number says so in the
/// problem tint.
public struct ConversationMeasures: View {
    public var componentName = "conversation-measures"

    let measures: [TicketMeasure]

    public init(measures: [TicketMeasure]) {
        self.measures = measures
    }

    public var body: some View { componentBody.componentGroup(named: componentName) }

    @ViewBuilder private var componentBody: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(measures.enumerated()), id: \.offset) { _, measure in
                HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Space.s1) {
                    Image(systemName: "ruler")
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(DesignTokens.TextColor.tertiary.color)
                    Text(measure.name)
                        .font(DesignTokens.TypeStyle.secondary.font)
                        .foregroundStyle(DesignTokens.TextColor.secondary.color)
                    Text(measure.valueText)
                        .font(DesignTokens.TypeStyle.secondary.font.weight(.semibold))
                        .foregroundStyle(measure.missed ? DesignTokens.Status.problem.text : DesignTokens.TextColor.primary.color)
                        .monospacedDigit()
                    if measure.missed, let expected = measure.expectedText {
                        Text(expected)
                            .font(DesignTokens.TypeStyle.secondary.font)
                            .foregroundStyle(DesignTokens.TextColor.tertiary.color)
                            .monospacedDigit()
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(measure.text)
            }
        }
    }
}

extension ConversationMeasures: NamedComponent {}

/// The evidence a run recorded side by side: a chip per step with how many it recorded, the values it measured, and
/// each picture where it was taken, the real one, named under it.
public struct ConversationEvidence: View {
    public var componentName = "conversation-evidence"

    let counts: [RunFact.EvidenceCount]
    let measures: [TicketMeasure]
    let pictures: [TicketPicture]

    public init(counts: [RunFact.EvidenceCount], measures: [TicketMeasure], pictures: [TicketPicture]) {
        self.counts = counts
        self.measures = measures
        self.pictures = pictures
    }

    public var body: some View { componentBody.componentGroup(named: componentName) }

    @ViewBuilder private var componentBody: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.s2) {
            if !counts.isEmpty {
                FlowLayout(spacing: DesignTokens.Space.s2, lineSpacing: DesignTokens.Space.s1) {
                    ForEach(Array(counts.enumerated()), id: \.offset) { _, count in
                        ConversationFactChip(status: .done, symbol: DesignTokens.Status.done.symbol, title: count.title, detail: "\(count.count)")
                    }
                }
            }
            if !measures.isEmpty { ConversationMeasures(measures: measures) }
            if !pictures.isEmpty { ConversationPictures(pictures: pictures) }
        }
    }
}

extension ConversationEvidence: NamedComponent {}

/// Pictures where the run took them: each the real picture read from its artifact's address, its name under it.
public struct ConversationPictures: View {
    public var componentName = "conversation-pictures"

    let pictures: [TicketPicture]

    public init(pictures: [TicketPicture]) {
        self.pictures = pictures
    }

    public var body: some View { componentBody.componentElement(named: componentName) }

    @ViewBuilder private var componentBody: some View {
        ThumbnailSet(shots: pictures.map(\.screenshot), size: FindingShot.size, showsLabels: true)
            .accessibilityLabel(Self.accessibilityLabel(pictures))
    }

    static func accessibilityLabel(_ pictures: [TicketPicture]) -> String {
        "Pictures: " + pictures.map { $0.screenshot.label }.joined(separator: ", ")
    }
}

extension ConversationPictures: NamedComponent {}

/// A test result as the run recorded it: "Tests  41 passed, 1 failed, 2 skipped · 1 min 35 s", red when one failed.
public struct ConversationTestResultLine: View {
    public var componentName = "conversation-test-result-line"

    let result: TicketTestResult

    public init(result: TicketTestResult) {
        self.result = result
    }

    public var body: some View { componentBody.componentElement(named: componentName) }

    @ViewBuilder private var componentBody: some View {
        let status: DesignTokens.Status = result.isRed ? .problem : .done
        HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Space.s2) {
            Image(systemName: status.symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(status.tint)
            Text(Self.word)
                .font(DesignTokens.TypeStyle.secondary.font.weight(.semibold))
                .foregroundStyle(DesignTokens.TextColor.primary.color)
            Text(result.text)
                .font(DesignTokens.TypeStyle.secondary.font)
                .foregroundStyle(result.isRed ? status.text : DesignTokens.TextColor.secondary.color)
                .monospacedDigit()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.word + ": " + result.text)
    }

    public static let word = "Tests"
}

extension ConversationTestResultLine: NamedComponent {}

/// The checks one proof covers: the test (or "QA", "A search that found nothing"), then each check's id as a chip.
public struct ConversationProvedChecks: View {
    public var componentName = "conversation-proved-checks"

    let proof: String
    let checkIDs: [String]

    public init(proof: String, checkIDs: [String]) {
        self.proof = proof
        self.checkIDs = checkIDs
    }

    public var body: some View { componentBody.componentElement(named: componentName) }

    @ViewBuilder private var componentBody: some View {
        // One line: the proof in the body font, cut short at its end, and the checks it proves after it, whole.
        HStack(alignment: .center, spacing: DesignTokens.Space.s1) {
            Image(systemName: "checkmark.seal")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(DesignTokens.Status.done.tint)
            Text(proof)
                .font(DesignTokens.TypeStyle.body.font)
                .foregroundStyle(DesignTokens.TextColor.secondary.color)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(proof)
            ForEach(checkIDs, id: \.self) { check in
                ConversationFactChip(status: .done, symbol: DesignTokens.Status.done.symbol, title: check)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(proof + " " + Self.covers + " " + checkIDs.joined(separator: ", "))
    }

    public static let covers = "covers"
}

extension ConversationProvedChecks: NamedComponent {}

/// What a run changed: the files as chips after "changed", then each commit, its short sha and subject.
public struct ConversationChanges: View {
    public var componentName = "conversation-changes"

    let changes: RunChanges

    public init(changes: RunChanges) {
        self.changes = changes
    }

    public var body: some View { componentBody.componentElement(named: componentName) }

    @ViewBuilder private var componentBody: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.s1) {
            if !changes.files.isEmpty {
                FlowLayout(spacing: DesignTokens.Space.s1, lineSpacing: 2) {
                    Text(Self.changedWord)
                        .font(DesignTokens.TypeStyle.secondary.font)
                        .foregroundStyle(DesignTokens.TextColor.secondary.color)
                    ForEach(Array(changes.files.enumerated()), id: \.offset) { _, file in
                        ConversationFileChip(name: ActionGist.fileName(file.path), detail: Self.statusWord(file.status))
                            .help(file.from.map { $0 + " → " + file.path } ?? file.path)
                    }
                    if changes.fileCount > changes.files.count {
                        Text("+\(changes.fileCount - changes.files.count)")
                            .font(DesignTokens.TypeStyle.caption.font)
                            .foregroundStyle(DesignTokens.TextColor.tertiary.color)
                    }
                }
            }
            ForEach(Array(changes.commits.enumerated()), id: \.offset) { _, commit in
                HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Space.s2) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(DesignTokens.TextColor.tertiary.color)
                    Text(commit.shortSHA)
                        .font(DesignTokens.TypeStyle.mono.font)
                        .foregroundStyle(DesignTokens.TextColor.secondary.color)
                    if let subject = commit.subject {
                        Text(subject)
                            .font(DesignTokens.TypeStyle.secondary.font)
                            .foregroundStyle(DesignTokens.TextColor.primary.color)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Commit " + commit.shortSHA + (commit.subject.map { ", " + $0 } ?? ""))
            }
            if changes.commitCount > changes.commits.count {
                Text("+\(changes.commitCount - changes.commits.count) more commits")
                    .font(DesignTokens.TypeStyle.caption.font)
                    .foregroundStyle(DesignTokens.TextColor.tertiary.color)
            }
        }
        .accessibilityElement(children: .contain)
    }

    public static let changedWord = "changed"

    /// "added", "deleted", "renamed"; nil for a file modified, the usual case.
    static func statusWord(_ status: RunChanges.File.Status) -> String? {
        switch status {
        case .added: "added"
        case .deleted: "deleted"
        case .renamed: "renamed"
        case .modified: nil
        case let .unknown(word): word.isEmpty ? nil : word
        }
    }
}

extension ConversationChanges: NamedComponent {}
