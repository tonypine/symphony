import Foundation

// The trace of a ticket's plan: before the ticket's first run Symphony has the plan read end to end, round after
// round, until a round finds no major gap. The ticket read's `trace` holds the draft the rounds work on and what the
// newest round found; a code review's verdict holds the same segments and gaps for the code.

/// One segment of the path a trace follows: what feeds the change, where it runs, who sees the result.
public struct TraceSegment: Equatable, Hashable, Decodable {
    /// Whether the segment is there already. A word this app does not know reads as nil.
    public enum Existence: String, Equatable, Hashable {
        case yes, partly, no
    }

    public var id: String?
    public var name: String
    /// The repository, host or outside service it is in.
    public var place: String?
    public var existence: Existence?
    /// Who builds or proves it: a check's id, a sub-ticket's key, or words.
    public var owner: String?
    public var testedBy: String?

    public init(id: String? = nil, name: String, place: String? = nil, existence: Existence? = nil, owner: String? = nil, testedBy: String? = nil) {
        self.id = id
        self.name = name
        self.place = place
        self.existence = existence
        self.owner = owner
        self.testedBy = testedBy
    }

    public init(from decoder: Decoder) throws {
        self.init(fields: try BlockFields(from: decoder))
    }

    init(fields: BlockFields) {
        self.init(
            id: fields.text("id"), name: fields.text("name") ?? "", place: fields.text("where"),
            existence: fields.text("exists").flatMap(Existence.init(rawValue:)), owner: fields.text("owner"),
            // The ticket read keeps the API's key; the events feed's decoder has made it `testedBy`.
            testedBy: fields.text("tested_by") ?? fields.text("testedBy")
        )
    }
}

/// Something a trace found missing.
public struct TraceGap: Equatable, Hashable, Decodable {
    public var id: String?
    /// The id of the segment it is in.
    public var segment: String?
    public var missing: String
    /// A major gap keeps the rounds going.
    public var isMajor: Bool

    public init(id: String? = nil, segment: String? = nil, missing: String, isMajor: Bool) {
        self.id = id
        self.segment = segment
        self.missing = missing
        self.isMajor = isMajor
    }

    public init(from decoder: Decoder) throws {
        self.init(fields: try BlockFields(from: decoder))
    }

    init(fields: BlockFields) {
        self.init(
            id: fields.text("id"), segment: fields.text("segment"), missing: fields.text("missing") ?? "", isMajor: fields.text("severity") == "major"
        )
    }

    /// "3 major gaps", "1 major gap", "no major gaps".
    public static func majorsText(_ count: Int) -> String {
        "\(count == 0 ? "no" : String(count)) major \(count == 1 ? "gap" : "gaps")"
    }

    /// A map's `gaps`; one that does not say what is missing is left out.
    static func list(_ fields: BlockFields?) -> [TraceGap] {
        (fields?.list("gaps") ?? []).map(TraceGap.init(fields:)).filter { !$0.missing.isEmpty }
    }
}

/// The ticket read's `trace`: the plan's draft and what the newest round found.
public struct TicketTraceRead: Equatable, Decodable {
    /// `drafting`, `tracing`, `asking` or `published`.
    public var state: String?
    public var round: Int?
    /// How many major gaps each round found, oldest first.
    public var majorsByRound: [Int]
    /// The plan before it is published.
    public var draft: TicketPlanRead?
    /// The draft's checks, when the read says them.
    public var draftChecks: [TicketCheckRead]
    public var segments: [TraceSegment]
    /// The newest round's open gaps.
    public var gaps: [TraceGap]

    public init(
        state: String? = nil, round: Int? = nil, majorsByRound: [Int] = [], draft: TicketPlanRead? = nil,
        draftChecks: [TicketCheckRead] = [], segments: [TraceSegment] = [], gaps: [TraceGap] = []
    ) {
        self.state = state
        self.round = round
        self.majorsByRound = majorsByRound
        self.draft = draft
        self.draftChecks = draftChecks
        self.segments = segments
        self.gaps = gaps
    }

    private enum CodingKeys: String, CodingKey {
        case state, round, draft
        case majorsByRound = "majors_by_round"
    }

    private struct DraftChecks: Decodable {
        var checks: LossyList<TicketCheckRead>?
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let fields = BlockFields(decoder)
        let checks = (try? container.decodeIfPresent(DraftChecks.self, forKey: .draft)) ?? nil
        self.init(
            state: (try? container.decodeIfPresent(String.self, forKey: .state)) ?? nil,
            round: (try? container.decodeIfPresent(Int.self, forKey: .round)) ?? nil,
            majorsByRound: ((try? container.decodeIfPresent([Int].self, forKey: .majorsByRound)) ?? nil) ?? [],
            draft: (try? container.decodeIfPresent(TicketPlanRead.self, forKey: .draft)) ?? nil,
            draftChecks: checks?.checks?.items ?? [],
            segments: (fields?.list("segments") ?? []).map(TraceSegment.init(fields:)).filter { !$0.name.isEmpty },
            gaps: TraceGap.list(fields)
        )
    }
}

// MARK: - The panel's block

/// The Plan panel's "Traced" block: how many major gaps each round found, the path's segments and the gaps still open.
public struct PlanTraceModel: Equatable {
    /// One line of the block: a segment or a gap.
    public struct Line: Equatable {
        public enum Mark: Equatable {
            case existing, partlyExisting, new, majorGap, minorGap
        }

        public var mark: Mark?
        public var text: String
        /// After the text, secondary: where a segment is.
        public var note: String?
        /// At the line's end: "Existing", "Major".
        public var word: String?
        /// Under the pointer, after the text.
        public var help: String?

        public var accessibilityLabel: String {
            [text, note, word].compactMap { $0 }.joined(separator: ", ")
        }

        public var symbol: String {
            switch mark {
            case .existing: "checkmark.circle"
            case .partlyExisting: "circle.lefthalf.filled"
            case .new: "plus.circle"
            case .majorGap: "exclamationmark.triangle.fill"
            case .minorGap: "exclamationmark.triangle"
            case nil: "circle"
            }
        }
    }

    /// "7, 3, 0 major gaps"; nil before a round ended.
    public var rounds: String?
    public var segments: [Line]
    public var gaps: [Line]

    public static let title = "Traced"
    public static let gapsTitle = "Open gaps"

    /// The block; nil before the first trace.
    static func build(_ trace: TicketTraceRead?, checks: [TicketCheckRead]) -> PlanTraceModel? {
        guard let trace, !(trace.majorsByRound.isEmpty && trace.segments.isEmpty && trace.gaps.isEmpty) else { return nil }
        let gaps = trace.gaps.filter(\.isMajor) + trace.gaps.filter { !$0.isMajor }
        return PlanTraceModel(
            rounds: rounds(trace.majorsByRound),
            segments: trace.segments.map { line($0, checks: checks) },
            gaps: gaps.map { line($0, segments: trace.segments) }
        )
    }

    /// "7, 3, 0 major gaps", "1 major gap", "no major gaps"; nil with no rounds.
    static func rounds(_ majorsByRound: [Int]) -> String? {
        guard let last = majorsByRound.last else { return nil }
        guard majorsByRound.count > 1 else { return TraceGap.majorsText(last) }
        return majorsByRound.map(String.init).joined(separator: ", ") + " major gaps"
    }

    private static func line(_ segment: TraceSegment, checks: [TicketCheckRead]) -> Line {
        let (mark, word): (Line.Mark?, String?) = switch segment.existence {
        case .yes: (.existing, "Existing")
        case .partly: (.partlyExisting, "Partly existing")
        case .no: (.new, "New")
        case nil: (nil, nil)
        }
        // A segment nothing has to change in says "none needed".
        let owner = segment.owner.flatMap { $0.lowercased().hasPrefix("none") ? nil : $0 }.map { owner in checks.first { $0.id == owner }?.statement ?? owner }
        let help = [owner.map { "Covered by: " + $0 }, segment.testedBy.map { "Tested by: " + $0 }].compactMap { $0 }
        return Line(mark: mark, text: segment.name, note: segment.place, word: word, help: help.isEmpty ? nil : help.joined(separator: "\n"))
    }

    private static func line(_ gap: TraceGap, segments: [TraceSegment]) -> Line {
        let segment = gap.segment.map { id in segments.first { $0.id == id }?.name ?? id }
        return Line(mark: gap.isMajor ? .majorGap : .minorGap, text: gap.missing, word: gap.isMajor ? "Major" : "Minor", help: segment)
    }
}
