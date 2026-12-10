import Foundation

// The session reader (`docs/design/director-ticket-page.md` §2 question 3, analysis §2.5 decision (c) and §6.1): the
// window that reads one run's whole session, opened from its Run group's More as "Read the whole session". Its lines
// are the run's steps' transcripts top to bottom, the step the run now is on with its newest lines; each line reads
// in short and expands in place to its full text.

/// One run's whole session, step by step, as the reader shows it.
public struct SessionReader: Equatable {
    /// What one step holds in the reader.
    public enum Content: Equatable {
        case lines([Line])
        /// Its transcript is being read.
        case loading
        /// Symphony no longer keeps it.
        case unavailable
        /// It couldn't be read just now.
        case failed
        /// Its transcript, or the run now's step, holds no line.
        case empty
        /// Symphony kept no lines for it: a step Symphony ran itself, or one skipped.
        case noTranscript
    }

    /// One line with the key that stays with it as the run now's lines come in.
    public struct Line: Equatable, Identifiable {
        public var id: String
        public var line: TranscriptLine
        /// Its short form cuts something off: it has more than one line, or more than `shortLength` characters.
        public var expands: Bool

        public init(id: String, line: TranscriptLine) {
            self.id = id
            self.line = line
            // A line Symphony phrased unfolds to the line as it was saved.
            expands = line.phrased != nil || line.text.contains(where: \.isNewline) || line.text.count > SessionReader.shortLength
        }
    }

    /// One step: its header and its lines.
    public struct Section: Equatable, Identifiable {
        public var step: RunStep
        public var content: Content

        public var id: String { step.id }

        public init(step: RunStep, content: Content) {
            self.step = step
            self.content = content
        }
    }

    /// The ticket the run worked on.
    public var identifier: String
    public var run: RunGroupModel
    public var sections: [Section]
    /// A run that walks no steps (a QA or Code Review run): its own lines, the run now's newest while it works, its
    /// whole session once it ended with one. Nil for a run with steps.
    public var session: Content?

    public init(identifier: String, run: RunGroupModel, sections: [Section], session: Content? = nil) {
        self.identifier = identifier
        self.run = run
        self.sections = sections
        self.session = session
    }

    /// The characters a line shows in short.
    public static let shortLength = 160

    /// The window's title: "TP-1452 · Code #2".
    public var windowTitle: String { "\(identifier) · \(run.title)" }

    /// Every line of the session, top to bottom.
    public var lines: [Line] {
        if case let .lines(lines)? = session { return lines }
        return sections.flatMap { section -> [Line] in
            if case let .lines(lines) = section.content { return lines }
            return []
        }
    }

    /// The menu item on a Run group's More that opens it.
    public static let menuTitle = "Read the whole session"
    /// Why the item is off: the run has no step with lines to read.
    public static let nothingToRead = "This run has nothing to read yet"

    /// Whether `run` has anything for the reader: a step with a transcript, or lines, or the step the run now is on;
    /// for a run that walks no steps, its newest lines or its session.
    public static func canRead(_ run: RunGroupModel) -> Bool {
        guard run.steps.isEmpty else { return run.steps.contains(where: \.canUnfold) }
        return !run.liveLines.isEmpty || run.transcript != nil
    }

    /// The reader of `run` on ticket `identifier`, each step's transcript (or a stepless run's session) as `lines` has
    /// it now.
    public static func build(
        identifier: String, run: RunGroupModel, lines: (TicketOutput) -> StepTranscripts.Lines
    ) -> SessionReader {
        let sections = run.steps.map { step -> Section in
            if step.isLive, !step.liveLines.isEmpty || step.transcript == nil {
                return Section(step: step, content: keyed(step.liveLines, step: step))
            }
            guard let transcript = step.transcript else { return Section(step: step, content: .noTranscript) }
            return Section(step: step, content: content(lines(transcript), key: step.id))
        }
        return SessionReader(identifier: identifier, run: run, sections: sections, session: session(run, lines: lines))
    }

    /// A stepless run's own lines: the run now's newest, else its whole session once it ended with one.
    static func session(_ run: RunGroupModel, lines: (TicketOutput) -> StepTranscripts.Lines) -> Content? {
        guard run.steps.isEmpty else { return nil }
        if run.isLive, !run.liveLines.isEmpty || run.transcript == nil {
            return run.liveLines.isEmpty ? nil : keyed(run.liveLines, key: run.id)
        }
        return run.transcript.map { content(lines($0), key: run.id) }
    }

    static func content(_ read: StepTranscripts.Lines, key: String) -> Content {
        switch read {
        case .loading: .loading
        case .unavailable: .unavailable
        case .failed: .failed
        case let .loaded(read): keyed(read, key: key)
        }
    }

    /// `lines` keyed under their step, so two steps' alike lines never share a key.
    static func keyed(_ lines: [TranscriptLine], step: RunStep) -> Content {
        keyed(lines, key: step.id)
    }

    static func keyed(_ lines: [TranscriptLine], key: String) -> Content {
        guard !lines.isEmpty else { return .empty }
        var seen: [String: Int] = [:]
        return .lines(lines.map { line in
            let base = "\(key)|\(line.at ?? "")|\(line.kind.rawValue)|\(line.text)"
            seen[base, default: 0] += 1
            let count = seen[base]!
            return Line(id: count == 1 ? base : "\(base)#\(count)", line: line)
        })
    }

    /// What a stepless run's session says when it has no lines to show.
    public static func sessionNote(_ content: Content) -> String? {
        switch content {
        case .lines: nil
        case .loading: "Reading the session…"
        case .unavailable: "Symphony no longer keeps this session."
        case .failed: "Couldn't read this session. Close the window and open it again to try again."
        case .empty, .noTranscript: "The agent said nothing in this run."
        }
    }

    /// What a step without lines says.
    public static func note(_ content: Content, live: Bool) -> String? {
        switch content {
        case .lines: nil
        case .loading: "Reading what happened in this step…"
        case .unavailable: "Symphony no longer keeps what happened in this step."
        case .failed: "Couldn't read what happened in this step. Close the window and open it again to try again."
        case .empty: live ? "The agent hasn't said anything in this step yet." : "The agent said nothing in this step."
        case .noTranscript: "Symphony kept no lines for this step."
        }
    }

    /// The expand control's words for VoiceOver.
    public static func expandLabel(expanded: Bool) -> String { expanded ? "Show less" : "Show all" }
}

/// The line at the top of the timeline when no run works on the ticket: why nothing runs, in the situation's words,
/// in the place the run now takes, so the page keeps its shape (§2 question 3).
public struct TimelineIdleLine: Equatable {
    public var kind: DesignTokens.SituationKind
    /// "No run now".
    public var lead: String
    /// The situation's word: "Waiting on you", "Waiting for a slot", "Shipped".
    public var word: String
    /// Its cause and what moves it next.
    public var detail: String?

    public init(kind: DesignTokens.SituationKind, word: String, detail: String?) {
        self.kind = kind
        lead = Self.noRun
        self.word = word
        self.detail = detail
    }

    public static let noRun = "No run now"

    /// The line for `situation`; nil when there is none.
    public init?(_ situation: Situation?, reference: Date) {
        guard let situation else { return nil }
        let text = SituationText(situation, reference: reference)
        let detail = [text.cause, text.next].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
        self.init(kind: text.kind, word: text.word, detail: detail.isEmpty ? nil : detail)
    }

    /// What VoiceOver reads: "No run now. Waiting on you: Answer the question."
    public var accessibilityLabel: String {
        "\(lead). " + (detail.map { "\(word): \($0)" } ?? word)
    }
}

extension TicketPage {
    /// The line at the top of the timeline when no run works on the ticket; nil while one does. A run can be
    /// dispatched before the events feed lists it, so the timeline has no live run group yet: the state's running
    /// entry decides, never the timeline alone, or the page would say "No run now" beside a running header.
    public var idleLine: TimelineIdleLine? {
        isRunning ? nil : TimelineIdleLine(situation, reference: reference)
    }
}
