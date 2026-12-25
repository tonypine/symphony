import Foundation

// The ticket page's Timeline section (`docs/design/director-ticket-page.md` §1 facts 12 and 32, §4, and the catalog's
// Timeline and Timeline entry): a ticket's history newest first, one entry per thing that happened with a glyph per
// class and who did it, runs folded into their Run groups, and a separator on each day. Writes that changed nothing
// for the ticket fold into the entry they belong to: a pause reads once with how long it lasted, a move once with who
// made it, a write recorded twice once.

/// One thing that happened to a ticket, as its timeline row shows it.
public struct TimelineEntry: Equatable, Identifiable {
    /// The entry's class: its glyph, and its tone, which says the outcome only where there is one.
    public enum Kind: String, CaseIterable, Equatable {
        case phase, sendBack, pause, pauseCleared, questionAsked, questionAnswered, questionClosed, runStarted, runPassed
        case runFailed, runStopped, person, rule, finding, findingResolved, note, message, update, ticket, situation, other
        case plan, ask, checkProved, checkWaived, intervention

        /// The glyph inside the entry's round mark (the catalog's `.tl-entry .mark`, which draws the circle itself).
        public var symbol: String {
            switch self {
            case .phase: "arrow.right"
            case .sendBack: "arrow.uturn.backward"
            case .pause: "pause.fill"
            case .pauseCleared: "play.fill"
            case .questionAsked: "questionmark"
            case .questionAnswered: "checkmark.bubble"
            case .questionClosed: "bubble.left"
            case .runStarted: "play.fill"
            case .runPassed: "checkmark"
            case .runFailed: "xmark"
            case .runStopped: "stop.fill"
            case .person: "hand.raised"
            case .rule: "gearshape"
            case .finding: "ladybug"
            case .findingResolved: "ladybug"
            case .note: "note.text"
            case .message: "note.text"
            case .update: "text.bubble"
            case .ticket: "doc.badge.plus"
            case .situation: "arrow.clockwise"
            case .other: "circle.fill"
            case .plan: "doc.text.magnifyingglass"
            case .ask: "text.quote"
            case .checkProved: "checkmark.seal"
            case .checkWaived: "seal"
            case .intervention: "arrow.triangle.branch"
            }
        }

        public var tone: Tone {
            switch self {
            case .phase, .person, .message, .ask: .accent
            case .pause, .questionClosed, .runStopped, .rule, .findingResolved, .note, .update, .ticket, .other, .plan, .checkWaived,
                 .intervention:
                .status(.idle)
            case .pauseCleared, .runStarted: .status(.working)
            case .questionAsked: .status(.you)
            case .questionAnswered, .runPassed, .checkProved: .status(.done)
            case .runFailed, .finding, .situation, .sendBack: .status(.problem)
            }
        }

        /// VoiceOver's word for the class: "phase move", "pause".
        public var word: String {
            switch self {
            case .phase: "phase move"
            case .sendBack: "sent back"
            case .pause: "pause"
            case .pauseCleared: "pause cleared"
            case .questionAsked: "question asked"
            case .questionAnswered: "question answered"
            case .questionClosed: "question"
            case .runStarted: "run started"
            case .runPassed: "passed"
            case .runFailed: "failed"
            case .runStopped: "stopped"
            case .person: "your action"
            case .rule: "rule action"
            case .finding: "finding"
            case .findingResolved: "finding resolved"
            case .note: "note"
            case .message: "message"
            case .update: "update"
            case .ticket: "ticket"
            case .situation: "situation"
            case .other: "event"
            case .plan: "plan"
            case .ask: "ask"
            case .checkProved: "check proved"
            case .checkWaived: "check waived"
            case .intervention: "Conductor action"
            }
        }
    }

    /// The glyph's colour: the accent for a move and a person's action, else a status's.
    public enum Tone: Equatable {
        case accent
        case status(DesignTokens.Status)
    }

    /// The first event folded into it.
    public var id: String
    public var kind: Kind
    public var at: Date
    /// What happened: "Entered In Progress from Todo", "Paused: waiting for TP-1443 to finish".
    public var title: String
    public var detail: String?
    /// Who did it: "Symphony", a rule ("Rule: CI wait"), a person, a run ("Code #2").
    public var actor: String
    /// A pause's end; nil while it lasts.
    public var endedAt: Date?
    /// How long a pause lasted, or has so far.
    public var durationSeconds: Int?
    /// Every event folded into it, in the order Symphony wrote them.
    public var eventIDs: [String]
    /// One of its events is newer than the person's last look: it carries the new dot (TP-1451).
    public var isNew: Bool
    /// What QA found, drawn as the finding card under the entry, with its screenshots.
    public var finding: TimelineFinding?
    /// It restates what the runs and the moves around it say (a phase entered, a workspace synced, an attempt pushed,
    /// the PR watcher updating the branch, a short pause that waited on no one): the timeline folds it behind "Show
    /// all events".
    public var isMechanical = false
    /// The Conductor's words, for a `conductor.update`: the row draws them as the Conductor speaking, not as an entry
    /// with a title.
    public var conductor: ConductorMessage?
    /// A message written to the ticket that no run read yet: it sits on top of the timeline, above the run now, until
    /// the next run reads it. On a groomed ticket it waits for the Conductor's reply instead.
    public var waitsForRun = false
    /// The Conductor's reply to a message (`conductor.update` at the `message` junction, whose parent is the message):
    /// drawn directly under the message's words, in the place of its read line.
    public var reply: ConductorMessage?

    public init(
        id: String, kind: Kind, at: Date, title: String, detail: String? = nil, actor: String, endedAt: Date? = nil,
        durationSeconds: Int? = nil, eventIDs: [String]? = nil, isNew: Bool = false, finding: TimelineFinding? = nil
    ) {
        self.id = id
        self.kind = kind
        self.at = at
        self.title = title
        self.detail = detail
        self.actor = actor
        self.endedAt = endedAt
        self.durationSeconds = durationSeconds
        self.eventIDs = eventIDs ?? [id]
        self.isNew = isNew
        self.finding = finding
    }

    /// A send-back to Rework: the row is drawn highlighted (the prototype's send-back entry).
    public var isHighlighted: Bool { kind == .sendBack }

    /// A pause that still holds the ticket.
    public var isOngoing: Bool { kind == .pause && endedAt == nil }

    /// "35 min", "4 min so far": how long a pause lasted.
    public var duration: String? {
        durationSeconds.map { Overview.duration($0) + (isOngoing ? " so far" : "") }
    }

    /// The bold words that say what happened: up to and with the first colon, else the whole title.
    public var lead: String {
        guard let colon = title.range(of: ": ") else { return title }
        return String(title[..<colon.upperBound]).trimmingCharacters(in: .whitespaces)
    }

    /// The rest of the title after `lead`, nil when there is none.
    public var rest: String? {
        guard let colon = title.range(of: ": ") else { return nil }
        let rest = title[colon.upperBound...].trimmingCharacters(in: .whitespaces)
        return rest.isEmpty ? nil : rest
    }

    /// The entry for VoiceOver, as one sentence: "09:30, pause, Paused: deploy freeze, lasted 35 minutes, by Tony",
    /// and ", new since you last looked" when it carries the dot.
    public func accessibilityLabel(time: String) -> String {
        let lasted = durationSeconds.map { (isOngoing ? "for " : "lasted ") + Overview.spokenDuration($0) + (isOngoing ? " so far" : "") }
        let new = isNew ? Self.newWords : nil
        let answered = reply?.accessibilityLabel(time: nil)
        return ([time, kind.word, title, detail, lasted, "by " + actor, answered, new].compactMap { $0 }).joined(separator: ", ")
    }

    /// The title of the Conductor's update for the person (`conductor.update`).
    public static let updateTitle = "Update"

    /// A message's lead when the feed names no writer.
    public static let messageLead = "You wrote"
    /// A message's line while no run read it.
    public static let messageWaits = "The next run reads it first"

    /// A plan's line (`plan.written`): the first version is written, each later one changed for a reason.
    public static let planWritten = "Plan written"
    public static let planChanged = "Plan changed"

    /// "Plan drafted", "Plan drafted again" (`plan.drafted`).
    static func draftTitle(_ payload: TicketEventsPayload.Payload) -> String {
        (payload.version ?? 1) > 1 ? "Plan drafted again" : "Plan drafted"
    }

    /// "Plan traced: 3 major gaps", "Plan traced: no major gaps" (`plan.traced`).
    static func traceTitle(_ payload: TicketEventsPayload.Payload) -> String {
        "Plan traced: " + TraceGap.majorsText(payload.gaps.count(where: \.isMajor) + payload.earlierMajorsOpen)
    }

    /// "Plan written" for a plan's first version, "Plan changed: <reason>" for a later one.
    public static func planTitle(_ payload: TicketEventsPayload.Payload) -> String {
        guard (payload.version ?? 1) > 1 else { return planWritten }
        return payload.reason?.trimmedNonEmpty.map { "\(planChanged): \($0)" } ?? planChanged
    }

    /// A message's line: `messageWaits` until a run read it, then "Read by Code #2 at 11:51" (the day too
    /// when it isn't `reference`'s).
    public static func messageReadLine(_ read: TicketEventsPayload.MessageRead?, reference: Date, calendar: Calendar) -> String {
        guard let read else { return messageWaits }
        let at = read.at.map { date -> String in
            let moment = FactsMoment.say(date, reference: reference, calendar: calendar)
            return moment.hasPrefix("today ") ? String(moment.dropFirst("today ".count)) : moment
        }
        return ["Read by " + (read.run?.trimmedNonEmpty ?? "a run"), at].compactMap { $0 }.joined(separator: " ")
    }

    /// The entry of a message written to the ticket (`message.sent`): "You wrote: “…”" with the whole text, then whether
    /// a run read it; on top of the timeline while none did. On a `groomed` ticket a message no run read has no line of
    /// its own: the Conductor's reply is drawn there once it comes.
    static func message(
        _ entry: TimelineEntry, event: TicketEventsPayload.Event, groomed: Bool = false, reference: Date, calendar: Calendar
    ) -> TimelineEntry {
        var entry = entry
        let lead = event.summary?.title?.trimmedNonEmpty ?? messageLead
        let text = event.payload.text?.trimmedNonEmpty ?? event.summary?.detail?.trimmedNonEmpty ?? ""
        entry.title = "\(lead): \u{201C}\(text)\u{201D}"
        entry.detail = groomed && event.read == nil ? nil : messageReadLine(event.read, reference: reference, calendar: calendar)
        entry.waitsForRun = event.read == nil
        return entry
    }

    /// What the new dot says to VoiceOver.
    public static let newWords = "new since you last looked"
    /// The dot's help, under the pointer.
    public static let newHelp = "New since you last looked"
}

/// What QA found, as the finding card under its entry shows it: the finding's line, QA's description and the
/// screenshots QA attached.
public struct TimelineFinding: Equatable {
    /// "QA found content clipped at laptop (1440×900): Step 2".
    public var title: String
    public var text: String?
    public var screenshots: [TicketScreenshot]
    /// Who resolved it, once a run or a person did: "Resolved in Code #3". Nil while it is open.
    public var resolution: String?

    public init(title: String, text: String? = nil, screenshots: [TicketScreenshot] = [], resolution: String? = nil) {
        self.title = title
        self.text = text
        self.screenshots = screenshots
        self.resolution = resolution
    }

    /// The card's badge word.
    public static let word = "Finding"

    /// The card from QA's description: its first sentence is the card's heading, as the prototype's finding title, and
    /// the rest its body. QA writes "Walkthrough 2 at 1440x900: The row is cut. Expected: …": the step and viewport
    /// before the sentence's last colon are the entry's own words, so the heading leaves them out. Nil without a
    /// description.
    public static func card(description: String?, screenshots: [TicketScreenshot] = []) -> TimelineFinding? {
        guard let said = description?.trimmedNonEmpty else { return nil }
        let stop = said.range(of: ". ")
        let first: String = stop.map { String(said[..<$0.lowerBound]) } ?? said
        let rest: String? = stop.flatMap { String(said[$0.upperBound...]).trimmedNonEmpty }
        return TimelineFinding(title: headline(first), text: rest, screenshots: screenshots)
    }

    /// A sentence as a heading: its first letter up, no closing full stop.
    static func headline(_ sentence: String) -> String {
        var bare: String = sentence.hasSuffix(".") ? String(sentence.dropLast()) : sentence
        if let colon = bare.range(of: ": ", options: .backwards), let after = String(bare[colon.upperBound...]).trimmedNonEmpty {
            bare = after
        }
        return bare.prefix(1).uppercased() + bare.dropFirst()
    }

    /// The card for VoiceOver: "Finding, QA found content clipped, The row is cut at its right edge, 1 screenshot".
    public var accessibilityLabel: String {
        let shots = screenshots.isEmpty ? nil : (screenshots.count == 1 ? "1 screenshot" : "\(screenshots.count) screenshots")
        return [Self.word, title, text, shots, resolution].compactMap { $0 }.joined(separator: ", ")
    }
}

/// One line of the timeline: an entry, or a run folded into its group.
public enum TimelineItem: Equatable, Identifiable {
    case entry(TimelineEntry)
    case run(RunGroupModel, at: Date)

    public var id: String {
        switch self {
        case let .entry(entry): "entry-\(entry.id)"
        case let .run(run, _): "run-\(run.id)"
        }
    }

    public var at: Date {
        switch self {
        case let .entry(entry): entry.at
        case let .run(_, at): at
        }
    }

    /// When it ended: a pause's end, a run's start plus its duration; else when it happened.
    var end: Date {
        switch self {
        case let .entry(entry): entry.endedAt ?? entry.at
        case let .run(run, at): at.addingTimeInterval(TimeInterval(run.durationSeconds ?? 0))
        }
    }

    public var run: RunGroupModel? {
        if case let .run(run, _) = self { return run }
        return nil
    }

    /// Where it sits above the rest, whenever it happened: a message no run read yet on top, then the run now; 0 for
    /// everything else, newest first.
    var pin: Int {
        switch self {
        case let .entry(entry): entry.waitsForRun ? 2 : 0
        case let .run(run, _): run.isLive ? 1 : 0
        }
    }

    /// It folds behind "Show all events": an entry that restates what is around it, or the Conductor's run.
    public var isMechanical: Bool {
        switch self {
        case let .entry(entry): entry.isMechanical
        case let .run(run, _): run.isMechanical
        }
    }

    /// Newer than the person's last look: an entry or a run with a new event.
    public var isNew: Bool {
        switch self {
        case let .entry(entry): entry.isNew
        case let .run(run, _): run.isNew
        }
    }
}

/// The line "Since you last looked, at 16:50" between what is new and what the person saw (TP-1451).
public struct TimelineMarker: Equatable {
    /// When the person last looked: the line's time.
    public var lookedAt: Date
    /// The item the line sits above: the newest one the person saw.
    public var before: String

    public init(lookedAt: Date, before: String) {
        self.lookedAt = lookedAt
        self.before = before
    }
}

/// An event a ticket page opens at (the Journal's row, TP-1459): the page selects the timeline's item that holds it and
/// scrolls it into view.
public struct TimelineFocus: Equatable, Hashable {
    /// The ticket whose page opens.
    public var identifier: String
    public var eventID: String
    /// The run the event was recorded for, whose group holds it when no entry does.
    public var runID: String?

    public init(identifier: String, eventID: String, runID: String? = nil) {
        self.identifier = identifier
        self.eventID = eventID
        self.runID = runID
    }
}

/// The entries of one day, newest first, under its separator.
public struct TimelineDay: Equatable, Identifiable {
    /// "2026-10-08".
    public var id: String
    /// "Today", "Yesterday", else nil: the date says it.
    public var relative: String?
    /// "Thu 8 Oct".
    public var date: String
    /// "over 2 h 38 min": from the day's first thing to its last; nil when it holds one moment.
    public var span: String?
    public var items: [TimelineItem]

    public init(id: String, relative: String?, date: String, span: String?, items: [TimelineItem]) {
        self.id = id
        self.relative = relative
        self.date = date
        self.span = span
        self.items = items
    }

    /// The separator's words: "Today, Thu 8 Oct", "Wed 7 Oct".
    public var title: String { [relative, date].compactMap { $0 }.joined(separator: ", ") }

    /// The separator for VoiceOver: "Today, Thu 8 Oct, over 2 hours 38 minutes".
    public var accessibilityLabel: String { [title, spokenSpan].compactMap { $0 }.joined(separator: ", ") }

    var spokenSpan: String?
}

/// A ticket's timeline: its days, newest first, each with its entries and runs newest first; the run now at the top.
public struct TimelineModel: Equatable {
    public var days: [TimelineDay]
    /// Where the person last looked; nil on a first visit, and when nothing is new or nothing was seen.
    public var marker: TimelineMarker?
    /// The moment its durations so far count to; a live duration on the page counts on from it (TP-1479).
    public var reference: Date?

    public init(days: [TimelineDay], marker: TimelineMarker? = nil, reference: Date? = nil) {
        self.days = days
        self.marker = marker
        self.reference = reference
    }

    /// Every item, top to bottom: the order the arrow keys move the selection in.
    public var items: [TimelineItem] { days.flatMap(\.items) }

    public var isEmpty: Bool { days.isEmpty }

    /// The run working on the ticket, on top of the timeline; nil when none is. The Conductor's turn, live in the run's
    /// first moments, is never it.
    public var runNow: RunGroupModel? {
        items.lazy.compactMap(\.run).prefix { $0.isLive }.first { !$0.isMechanical }
    }

    /// The run `id`, as the timeline has it now.
    public func run(_ id: String) -> RunGroupModel? {
        items.lazy.compactMap(\.run).first { $0.id == id }
    }

    public static let empty = "Nothing has happened to this ticket yet."

    /// How many entries and runs restate what is around them (`TimelineItem.isMechanical`): the ones "Show all events"
    /// brings.
    public var mechanicalCount: Int { items.count(where: \.isMechanical) }

    /// The timeline as the page shows it: every item with `allEvents`, else without the mechanical ones, each day that
    /// held only those gone with them. The marker stays above the newest item the person saw that still shows.
    public func showing(allEvents: Bool) -> TimelineModel {
        guard !allEvents, mechanicalCount > 0 else { return self }
        let hidden: (TimelineItem) -> Bool = \.isMechanical
        var shown = self
        shown.days = days.compactMap { day in
            var day = day
            day.items.removeAll(where: hidden)
            return day.items.isEmpty ? nil : day
        }
        if let marker {
            let below = items.firstIndex { $0.id == marker.before }.flatMap { index in items[index...].first { !hidden($0) } }
            shown.marker = below.map { TimelineMarker(lookedAt: marker.lookedAt, before: $0.id) }
        }
        return shown
    }

    /// The toggle at the timeline's head that shows the folded entries.
    public static let showAllEvents = "Show all events"

    /// The item that holds `focus`'s event: the entry it folded into, else its run's group; nil while the history read
    /// holds neither (the page selects and scrolls to it once it does).
    public func item(holding focus: TimelineFocus) -> String? {
        let holder = items.first { item in
            if case let .entry(entry) = item { return entry.eventIDs.contains(focus.eventID) }
            return false
        }
        if let holder { return holder.id }
        guard let runID = focus.runID else { return nil }
        return items.first { $0.run?.id == runID }?.id
    }

    /// The selection `steps` items down (up when negative) from `selection`; the first item when nothing is selected
    /// and the keys go down, the last when they go up. It stops at either end.
    public func moving(_ selection: String?, by steps: Int) -> String? {
        let ids = items.map(\.id)
        guard !ids.isEmpty, steps != 0 else { return selection }
        guard let selection, let index = ids.firstIndex(of: selection) else { return steps > 0 ? ids.first : ids.last }
        return ids[min(max(index + steps, 0), ids.count - 1)]
    }

    // MARK: - Building

    /// The history as the timeline: `runNow` and `liveTokens` go to the running run, durations so far count to
    /// `reference`, and the days and times are `calendar`'s. `lookedAt`, when the person last looked, keeps the feed's
    /// `new` as the dots and draws the marker; nil, a first visit, draws neither (the feed calls everything new then).
    public static func build(
        _ history: TicketEventsPayload, runNow: RunNow? = nil, liveTokens: Int? = nil, reference: Date, calendar: Calendar,
        lookedAt: Date? = nil
    ) -> TimelineModel {
        let newRuns: Set<String> = lookedAt == nil ? [] : Set(history.events.filter(\.isNew).compactMap(\.runID))
        let runs = RunGroupModel.groups(history, runNow: runNow, liveTokens: liveTokens, reference: reference).map { run in
            var run = run
            run.isNew = newRuns.contains(run.id)
            return run
        }
        let runItems: [TimelineItem] = runs.compactMap { run in
            let header = history.runs[run.id]
            let first = history.events.lazy.filter { $0.runID == run.id }.compactMap(\.date).first
            guard let at = header?.startedDate ?? first else { return nil }
            return .run(run, at: at)
        }
        let entries = self.entries(history, reference: reference, calendar: calendar).map { entry in
            var entry = entry
            if lookedAt == nil { entry.isNew = false }
            return TimelineItem.entry(entry)
        }
        // Newest first; the messages no run read yet on top, then the run now, whenever they happened.
        let ordered = (entries + runItems).enumerated().sorted { lhs, rhs in
            let left = lhs.element, right = rhs.element
            if left.pin != right.pin { return left.pin > right.pin }
            return left.at == right.at ? lhs.offset > rhs.offset : left.at > right.at
        }.map(\.element)
        return TimelineModel(
            days: days(ordered, reference: reference, calendar: calendar), marker: lookedAt.flatMap { marker(ordered, lookedAt: $0) },
            reference: reference
        )
    }

    /// The marker above the newest item the person saw, newest first in `items`, when something new is above it. The
    /// run now and the messages waiting for a run, on top whenever they happened, don't say where the line goes.
    static func marker(_ items: [TimelineItem], lookedAt: Date) -> TimelineMarker? {
        var newAbove = false
        for item in items {
            if item.isNew {
                newAbove = true
            } else if item.pin == 0 {
                return newAbove ? TimelineMarker(lookedAt: lookedAt, before: item.id) : nil
            }
        }
        return nil
    }

    /// The items cut into days by the day each happened, newest first. The run now, and the messages waiting for a run,
    /// sit in the newest day.
    static func days(_ items: [TimelineItem], reference: Date, calendar: Calendar) -> [TimelineDay] {
        var days: [TimelineDay] = []
        for item in items {
            let pinned = item.pin > 0
            let day = pinned ? days.first.map(\.id) ?? dayID(reference, calendar) : dayID(item.at, calendar)
            if let index = days.firstIndex(where: { $0.id == day }) {
                days[index].items.append(item)
            } else {
                let date = pinned && days.isEmpty ? reference : item.at
                days.append(TimelineDay(
                    id: day, relative: relative(date, reference: reference, calendar: calendar),
                    date: dayDate(date, calendar), span: nil, items: [item]
                ))
            }
        }
        return days.map { day in
            var day = day
            let start = day.items.map(\.at).min(), end = day.items.map(\.end).max()
            if let start, let end {
                let seconds = Int(end.timeIntervalSince(start))
                if seconds >= 60 {
                    day.span = "over " + Overview.duration(seconds)
                    day.spokenSpan = "over " + Overview.spokenDuration(seconds)
                }
            }
            return day
        }
    }

    static func dayID(_ date: Date, _ calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    static func relative(_ date: Date, reference: Date, calendar: Calendar) -> String? {
        if calendar.isDate(date, inSameDayAs: reference) { return "Today" }
        guard let yesterday = calendar.date(byAdding: .day, value: -1, to: reference) else { return nil }
        return calendar.isDate(date, inSameDayAs: yesterday) ? "Yesterday" : nil
    }

    /// "Thu 8 Oct".
    static func dayDate(_ date: Date, _ calendar: Calendar) -> String {
        SharedDateFormatter.string(date, format: "EEE d MMM", calendar: calendar)
    }

    /// "09:02", in `calendar`'s time zone.
    public static func clock(_ calendar: Calendar) -> (Date) -> String {
        { SharedDateFormatter.string($0, format: "HH:mm", calendar: calendar) }
    }

    // MARK: - Entries

    /// The events a run's group stands for: they fold into it.
    static let runTypes: Set<String> = [
        "run.started", "run.ended", "step.started", "step.completed", "step.skipped", "attempt.pushed", "verdict.recorded",
        "evidence", "checklist.answered", "conductor.steer", "run.setup_step", "git.push_failed",
    ]

    /// What a run does to its ticket, not only to itself: the only events of a run that are entries of the timeline.
    /// Every other type, one added later included, is drawn inside the run that recorded it.
    static let ticketTypes: Set<String> = [
        "ask.recorded", "check.waived", "conductor.instructions", "conductor.intervention", "conductor.update", "finding.confirmed",
        "finding.recorded", "finding.resolved", "message.sent", "person.action", "phase.entered", "plan.drafted", "plan.traced", planType,
        "rule.action", "run.started_by_person", "situation.changed",
    ]
    /// The families of such events: a question or a decision asked and answered, a pause, a move, a drift.
    static let ticketTypePrefixes = ["question.", "decision.", "pause.", "hold.", "ticket.", "drift."]

    /// Whether `event` is an entry of the timeline even when a run recorded it: it is the ticket's, or a person did it.
    static func staysOnTimeline(_ event: TicketEventsPayload.Event) -> Bool {
        ticketTypes.contains(event.type) || ticketTypePrefixes.contains { event.type.hasPrefix($0) }
            || (event.type == "note" && event.actor?.kind == "person")
    }

    /// Bookkeeping that changes nothing a person reads.
    static let silentTypes: Set<String> = ["note.read", "message.read"]
    /// Agent events that are only the runner's bookkeeping: the agent's session id, which the session reader uses, and
    /// its whole session, which the run's end carries.
    static let silentAgentEventKinds: Set<String> = ["session", "transcript"]

    /// Whether `event` is bookkeeping no person reads.
    static func silent(_ event: TicketEventsPayload.Event) -> Bool {
        silentTypes.contains(event.type) || (event.type == "agent.event" && silentAgentEventKinds.contains(event.payload.kind ?? ""))
    }

    /// The situations worth an entry of their own; every other restates an entry beside it (a pause, a run, a question).
    static let situationsShown: Set<String> = ["retrying"]

    /// A pause set again this soon after it cleared, for the same reason, is the same pause.
    static let pauseRejoin: TimeInterval = 120
    /// A pause shorter than this that waited on no person restates the runs around it: it folds behind "Show all
    /// events".
    static let shortPause: TimeInterval = 120
    /// The writes that restate the runs and moves around them, and the Conductor's advice to the next run: they fold
    /// behind "Show all events".
    static let mechanicalTypes: Set<String> = ["workspace.synced", "workspace.rebuilt", "attempt.pushed", "conductor.instructions"]
    /// The events whose payload `text` is the entry's body, whole: the summary's detail is their first line only.
    static let wholeTextTypes: Set<String> = ["conductor.update", "conductor.instructions"]
    /// The plan's events, each one line of the timeline with no detail under it: the Plan panel holds the rest.
    static let oneLineTypes: Set<String> = [
        "plan.drafted", "plan.traced", "plan.written", "check.proved", "check.waived", "conductor.intervention", "ask.recorded",
    ]
    /// A ticket is groomed once its history holds a plan.
    static let planType = "plan.written"
    /// How long a groomed ticket's message stays on top with no reply: past it, the Conductor's next update or the next
    /// run's event lets it go, as a run reading it does on a ticket with no plan.
    static let replyWait: TimeInterval = 5 * 60
    /// The junction a Conductor's reply to a message is written at.
    static let replyJunction = ConductorJunction.message.rawValue
    /// The rule actions that restate a run's work: the PR watcher keeping the branch current.
    static let mechanicalRuleActions: Set<String> = ["updated_branch"]
    /// The pause reasons that wait on a person.
    static let personReasons: Set<String> = ["question", "person"]
    /// A rule's action or a phase entered this close to the entry it caused folds into it.
    static let causeWindow: TimeInterval = 10

    /// The entries of the events no run's group stands for, oldest first, with the writes that changed nothing
    /// folded into the entry they belong to.
    static func entries(_ history: TicketEventsPayload, reference: Date, calendar: Calendar = .current) -> [TimelineEntry] {
        var drafts: [Draft] = []
        var openPause: [String: Int] = [:]
        var rules: [(event: TicketEventsPayload.Event, at: Date, order: Int)] = []
        let groomed = history.events.contains { $0.type == planType }

        for (order, event) in history.events.enumerated() {
            guard let at = event.date, !silent(event), !event.bookkeeping else { continue }
            // A groomed ticket's message nothing answered leaves the top once the ticket has moved on without a reply.
            if groomed, event.type == ConductorMessage.eventType || event.runID != nil {
                for index in drafts.indices
                where drafts[index].type == "message.sent" && at.timeIntervalSince(drafts[index].entry.at) > replyWait {
                    drafts[index].entry.waitsForRun = false
                }
            }
            // What a run recorded is drawn inside its group (`RunFact.facts`), when the page has the run. The notes
            // Symphony wrote itself under it stay here, folded.
            if let runID = event.runID, history.runs[runID] != nil, !staysOnTimeline(event), !isMachineNote(event, history: history) { continue }
            // What the Conductor said while it watched a run is drawn inside that run's group, when the page has the run.
            if let watched = ConductorMessage(event: event)?.watchedRunID, history.runs[watched] != nil { continue }
            // The Conductor's reply to a message is drawn under that message, when the page has it.
            if event.type == ConductorMessage.eventType, event.payload.junction == replyJunction, let parent = event.parent,
               let index = drafts.lastIndex(where: { $0.type == "message.sent" && $0.entry.id == parent }),
               let reply = ConductorMessage(event: event, runTitle: actor(event, history: history)) {
                drafts[index].entry.reply = reply
                drafts[index].entry.detail = nil
                drafts[index].entry.waitsForRun = false
                drafts[index].fold(event, at: at)
                continue
            }
            if event.type == "situation.changed", !situationsShown.contains(event.payload.to ?? "") { continue }
            if event.type == "rule.action", ruleCauses.contains(event.payload.action ?? "") {
                rules.append((event, at, order))
                continue
            }
            var draft = Draft(event, at: at, order: order, kind: kind(event), actor: actor(event, history: history))
            if event.type == "message.sent" {
                draft.entry = TimelineEntry.message(draft.entry, event: event, groomed: groomed, reference: reference, calendar: calendar)
            }
            // The answers of a run's steps, written as notes before Symphony recorded them on the steps: they fold.
            // So do Symphony's own wait and status messages between runs.
            if isMachineNote(event, history: history) { draft.mechanical = true }

            // A finding resolved says so on its finding's card, not as an entry of its own.
            if event.type == "finding.resolved", let findingID = event.payload.findingID,
               let index = drafts.lastIndex(where: { $0.entry.id == findingID && $0.entry.finding != nil }) {
                drafts[index].entry.finding?.resolution = resolution(event, history: history)
                drafts[index].fold(event, at: at)
                continue
            }

            // A pause: its set opens one entry, each reason added or cleared folds into it, and its clear ends it.
            if let slot = pauseSlot(event.type) {
                if ["pause.set", "hold.set", "pause.reason_added"].contains(event.type) {
                    if let index = openPause[slot] {
                        drafts[index].fold(event, at: at, also: draft.entry.title)
                    } else if let index = drafts.lastIndex(where: { $0.slot == slot }), let ended = drafts[index].entry.endedAt,
                              at.timeIntervalSince(ended) <= pauseRejoin, drafts[index].entry.title == draft.entry.title {
                        // Set again at once for the same reason: the same pause goes on.
                        drafts[index].entry.endedAt = nil
                        drafts[index].fold(event, at: at)
                        openPause[slot] = index
                    } else {
                        var pause = draft
                        pause.entry.kind = .pause
                        pause.slot = slot
                        drafts.append(pause)
                        openPause[slot] = drafts.count - 1
                    }
                } else if let index = openPause[slot] {
                    if event.type != "pause.reason_cleared" {
                        drafts[index].entry.endedAt = at
                        openPause[slot] = nil
                    }
                    drafts[index].fold(event, at: at)
                } else {
                    var cleared = draft
                    cleared.entry.kind = .pauseCleared
                    drafts.append(cleared)
                }
                continue
            }
            drafts.append(draft)
        }

        drafts = foldMoves(drafts)

        // A rule that paused, lifted or moved the ticket is who did the entry it caused.
        for (event, at, order) in rules {
            let rule = ruleName(event)
            let near = { (moment: Date) in abs(moment.timeIntervalSince(at)) <= causeWindow }
            let caused: Int? = if event.payload.action == "moved" {
                drafts.indices.last(where: { drafts[$0].entry.kind == .phase && near(drafts[$0].entry.at) })
            } else {
                drafts.indices.last(where: { drafts[$0].slot != nil && drafts[$0].moments.contains(where: near) })
            }
            if let caused {
                if drafts[caused].entry.actor == symphony { drafts[caused].entry.actor = rule }
                drafts[caused].fold(event, at: at)
            } else {
                drafts.append(Draft(event, at: at, order: order, kind: .rule, actor: rule))
            }
        }
        drafts.sort { $0.entry.at == $1.entry.at ? $0.order < $1.order : $0.entry.at < $1.entry.at }

        // The same write recorded again, with nothing between them, is the one entry.
        var entries: [TimelineEntry] = []
        for var draft in drafts {
            draft.entry.isMechanical = draft.mechanical
            if draft.entry.kind == .pause, !draft.waitsOnPerson, let ended = draft.entry.endedAt,
               ended.timeIntervalSince(draft.entry.at) < shortPause {
                draft.entry.isMechanical = true
            }
            // Each message is its own entry, the same words written twice too.
            // So is each check proved or waived, and each write of a plan, whatever its line says.
            if let last = entries.indices.last, draft.slot == nil, entries[last].kind != .pause, entries[last].kind != .message,
               !distinctKinds.contains(draft.entry.kind), entries[last].sameWrite(as: draft.entry) {
                entries[last].eventIDs += draft.entry.eventIDs
                entries[last].isNew = entries[last].isNew || draft.entry.isNew
            } else {
                entries.append(draft.entry)
            }
        }
        return entries.map { entry in
            guard entry.kind == .pause else { return entry }
            var entry = entry
            entry.durationSeconds = max(Int((entry.endedAt ?? reference).timeIntervalSince(entry.at)), 0)
            return entry
        }
    }

    /// The classes whose entries never fold into the one before, the same words or not.
    static let distinctKinds: Set<TimelineEntry.Kind> = [.checkProved, .checkWaived, .plan]

    /// A note Symphony wrote itself, which folds behind "Show all events": a wait or status message ("Waiting for CI",
    /// "Waiting for GitHub to pick up …"), as the note's own `status` field says, never its words; or, under a run, one
    /// of the old shapes that held a step's answer before the step carried it (`MachineNote`). A person's note is never
    /// one, and a wait note recorded before notes carried `status`, or a note under no run, is drawn as it was.
    static func isMachineNote(_ event: TicketEventsPayload.Event, history: TicketEventsPayload) -> Bool {
        guard let runID = event.runID, let run = history.runs[runID] else { return event.type == "note" && event.actor?.kind != "person" && event.payload.isStatus }
        return isMachineNote(event, runKind: run.runKind)
    }

    /// The same, for a note under a run of kind `runKind`.
    static func isMachineNote(_ event: TicketEventsPayload.Event, runKind: String?) -> Bool {
        guard event.type == "note", event.actor?.kind != "person" else { return false }
        if event.payload.isStatus { return true }
        return event.payload.text.map { MachineNote.isMachineWritten($0, runKind: runKind) } ?? false
    }

    /// The rule actions that fold into the entry they caused: a pause they set or lifted, a move they made.
    static let ruleCauses: Set<String> = ["paused", "lifted_pause", "moved"]

    /// A phase entered beside a person's move to it, and a person's action beside the move it made, are that move:
    /// the move with the person keeps them all.
    private static func foldMoves(_ drafts: [Draft]) -> [Draft] {
        var drafts = drafts
        var removed = Set<Int>()
        for index in drafts.indices {
            guard let target = drafts[index].target else { continue }
            let rank = moveRank(drafts[index].type)
            let keeper = drafts.indices.first { other in
                other != index && !removed.contains(other) && drafts[other].target == target && moveRank(drafts[other].type) > rank
                    && abs(drafts[other].entry.at.timeIntervalSince(drafts[index].entry.at)) <= causeWindow
            }
            guard let keeper else { continue }
            drafts[keeper].entry.eventIDs += drafts[index].entry.eventIDs
            drafts[keeper].entry.isNew = drafts[keeper].entry.isNew || drafts[index].entry.isNew
            if drafts[keeper].entry.detail == nil { drafts[keeper].entry.detail = drafts[index].entry.detail }
            removed.insert(index)
        }
        return drafts.indices.filter { !removed.contains($0) }.map { drafts[$0] }
    }

    private static func moveRank(_ type: String) -> Int {
        switch type {
        case "ticket.moved": 2
        case "person.action": 1
        default: 0
        }
    }

    static func pauseSlot(_ type: String) -> String? {
        if type.hasPrefix("pause.") { return "pause" }
        if type.hasPrefix("hold.") { return "hold" }
        return nil
    }

    /// An entry being built: what it folded, where its pause set and cleared, the phase its move went to.
    private struct Draft {
        var entry: TimelineEntry
        var type: String
        /// Its place in Symphony's order, to keep events of one moment as they came.
        var order: Int
        var slot: String?
        var moments: [Date]
        var target: String?
        /// It restates what is around it (`TimelineEntry.isMechanical`).
        var mechanical: Bool
        /// A pause one of whose reasons is a person (a question, a person's hold).
        var waitsOnPerson: Bool

        init(_ event: TicketEventsPayload.Event, at: Date, order: Int, kind: TimelineEntry.Kind, actor: String) {
            let title: String = switch event.type {
            case "conductor.update": TimelineEntry.updateTitle
            case "plan.drafted": TimelineEntry.draftTitle(event.payload)
            case "plan.traced": TimelineEntry.traceTitle(event.payload)
            case TimelineModel.planType: TimelineEntry.planTitle(event.payload)
            default: event.summary?.title?.trimmedNonEmpty ?? event.type
            }
            let finding = event.type == "finding.recorded"
                ? TimelineFinding.card(description: event.payload.description, screenshots: event.screenshots)
                    ?? TimelineFinding(title: title, screenshots: event.screenshots)
                : nil
            // A note a run or a person wrote, and the Conductor's update and instructions, read whole: the summary's detail
            // is their first line only.
            let whole = (event.type == "note" && event.payload.signal == nil) || TimelineModel.wholeTextTypes.contains(event.type)
            let note = whole ? event.payload.text?.trimmedNonEmpty : nil
            let detail = TimelineModel.oneLineTypes.contains(event.type) ? nil : note ?? event.summary?.detail?.trimmedNonEmpty
            entry = TimelineEntry(
                id: event.id, kind: kind, at: at, title: title, detail: detail, actor: actor,
                isNew: event.isNew, finding: finding
            )
            entry.conductor = ConductorMessage(event: event, runTitle: actor)
            type = event.type
            self.order = order
            moments = [at]
            mechanical = (event.type == "phase.entered" && kind != .sendBack) || TimelineModel.mechanicalTypes.contains(event.type)
                || (event.type == "rule.action" && TimelineModel.mechanicalRuleActions.contains(event.payload.action ?? ""))
            waitsOnPerson = TimelineModel.personReasons.contains(event.payload.reason ?? "")
            let moves = event.type == "phase.entered" || event.type == "ticket.moved" || event.type == "person.action"
            target = moves ? event.payload.to?.trimmedNonEmpty : nil
        }

        /// Takes in `event`, written at `at`; `also` adds a reason the entry didn't say yet to its detail.
        mutating func fold(_ event: TicketEventsPayload.Event, at: Date, also: String? = nil) {
            entry.eventIDs.append(event.id)
            entry.isNew = entry.isNew || event.isNew
            moments.append(at)
            if TimelineModel.personReasons.contains(event.payload.reason ?? "") { waitsOnPerson = true }
            guard let also, also != entry.title, !(entry.detail ?? "").contains(also) else { return }
            entry.detail = [entry.detail, also].compactMap { $0 }.joined(separator: "\n")
        }
    }

    // MARK: - Classes and actors

    static let symphony = "Symphony"

    static func kind(_ event: TicketEventsPayload.Event) -> TimelineEntry.Kind {
        switch event.type {
        case "phase.entered" where sentBack(event.payload):
            return .sendBack
        case "phase.entered", "ticket.moved", "ticket.cancelled", "drift.detected", "drift.reverted", "drift.revert_failed":
            return .phase
        case "question.asked", "decision.requested", "question.reopened": return .questionAsked
        case "question.answered", "decision.recorded", "question.answer_delivered", "question.answer_corrected": return .questionAnswered
        case "question.withdrawn", "decision.withdrawn", "question.not_asked": return .questionClosed
        case "run.started": return .runStarted
        case "run.ended":
            return outcomeKind(TicketEventsPayload.exitState(event.payload.exit).0)
        case "verdict.recorded":
            return outcomeKind(event.payload.outcome.map { TicketEventsPayload.verdictState(kind: event.payload.kind, outcome: $0).0 } ?? .done)
        // On the Journal alone: no ticket holds them.
        case "infrastructure.github_runners_failing", "infrastructure.github_job_not_rerun": return .runFailed
        case "person.action", "run.started_by_person": return .person
        case "rule.action": return .rule
        case "finding.recorded": return .finding
        case "finding.resolved", "finding.confirmed": return .findingResolved
        case "note", "brief.written", "conductor.instructions": return .note
        case "message.sent": return .message
        case "conductor.update": return .update
        case "ticket.filed", "ticket.filed_from": return .ticket
        case "situation.changed": return .situation
        case "plan.drafted", "plan.traced", "plan.written": return .plan
        case "ask.recorded": return .ask
        case "check.proved": return .checkProved
        case "check.waived": return .checkWaived
        case "conductor.intervention": return .intervention
        default: return .other
        }
    }

    /// The phases a review sends a ticket back from.
    static let reviewPhases: Set<String> = ["Code Review", "QA"]

    /// A review's move back to Rework.
    static func sentBack(_ payload: TicketEventsPayload.Payload) -> Bool {
        payload.to == "Rework" && reviewPhases.contains(payload.from ?? "")
    }

    static func outcomeKind(_ result: TicketPage.Step.Result) -> TimelineEntry.Kind {
        switch result {
        case .failed: .runFailed
        case .stopped: .runStopped
        case .done, .current: .runPassed
        }
    }

    /// Who did `event`: the rule a `rule.action` names; the person or the run its actor is; the rule, person or run
    /// a pause or a question names as its setter; the run it was recorded for; else Symphony.
    static func actor(_ event: TicketEventsPayload.Event, history: TicketEventsPayload) -> String {
        if event.type == "rule.action" { return ruleName(event) }
        switch event.actor?.kind {
        case "person": return event.actor?.name?.trimmedNonEmpty ?? you
        case "agent": return runName(event.actor?.runId ?? event.runID, kind: event.actor?.runKind, history: history)
        default: break
        }
        if let setter = event.payload.setter {
            switch setter.kind {
            case "rule": return "Rule: " + (event.rule?.trimmedNonEmpty ?? setter.name?.trimmedNonEmpty ?? "a rule")
            case "person": return setter.name?.trimmedNonEmpty ?? you
            case "run": return runName(event.runID, kind: setter.name, history: history)
            default: break
            }
        }
        if let runID = event.runID, history.runs[runID] != nil { return runName(runID, kind: nil, history: history) }
        return symphony
    }

    static let you = "You"

    /// The finding card's line for `event`, a `finding.resolved`: the run that resolved it, else who did.
    static func resolution(_ event: TicketEventsPayload.Event, history: TicketEventsPayload) -> String {
        if let runID = event.runID, history.runs[runID] != nil { return "Resolved in " + runName(runID, kind: nil, history: history) }
        return "Resolved by " + actor(event, history: history)
    }

    /// "Rule: blockers first": the rule as the feed names it, by what it does; a Symphony that doesn't name it gives
    /// the payload's name.
    static func ruleName(_ event: TicketEventsPayload.Event) -> String {
        "Rule: " + (event.rule?.trimmedNonEmpty ?? event.payload.rule?.trimmedNonEmpty ?? "a rule")
    }

    static func runName(_ runID: String?, kind: String?, history: TicketEventsPayload) -> String {
        if let runID, let run = history.runs[runID] { return TicketEventsPayload.runTitle(kind: run.runKind, number: run.runNumber) }
        return TicketEventsPayload.runTitle(kind: kind, number: nil)
    }
}

extension TimelineEntry {
    /// The same write recorded twice: the same class, words and actor, and for the Conductor the same blocks.
    func sameWrite(as other: TimelineEntry) -> Bool {
        kind == other.kind && title == other.title && detail == other.detail && actor == other.actor
            && (conductor == nil) == (other.conductor == nil) && conductor?.blocks == other.conductor?.blocks
    }
}

private extension String {
    var trimmedNonEmpty: String? {
        let trimmed = trimmingWhitespace()
        return trimmed.isEmpty ? nil : trimmed
    }
}
