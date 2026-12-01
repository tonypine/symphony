import Foundation

/// ⌘F from any page (TP-1455): a field that finds a ticket by its identifier, an external key (its Linear key, say) or
/// its title, and opens its page under its own identifier.
public enum TicketFinder {
    public static let title = "Find a Ticket"
    public static let menuTitle = "Find a Ticket…"
    public static let prompt = "Identifier or title"
    public static let openTitle = "Open"
    /// What the field searched, under it when nothing matches and nothing would open.
    public static let searched = "Find a Ticket looks at the identifiers, external keys and titles of the tickets Symphony tracks."
    public static let limit = 8

    /// The tracked tickets that match what was typed, best first: the identifier or an external key named exactly, then
    /// the identifiers that start with it, then the external keys that start with it, then the titles that hold every word of it. A ticket's own
    /// identifier wins over another ticket's external key. Nothing while the field is empty.
    public static func matches(_ query: String, in list: TicketList?) -> [TicketList.Row] {
        let query = query.trimmingWhitespace()
        guard !query.isEmpty, let list else { return [] }
        let upper = query.uppercased()
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        let keyed = { (row: TicketList.Row) in row.externalKeys.map { $0.uppercased() } }
        let exact = list.rows.filter { $0.identifier.uppercased() == upper }
            + list.rows.filter { $0.identifier.uppercased() != upper && keyed($0).contains(upper) }
        let named = Set(exact.map(\.identifier))
        let ownPrefixed = list.rows.filter { !named.contains($0.identifier) && $0.identifier.uppercased().hasPrefix(upper) }
        let listed = named.union(ownPrefixed.map(\.identifier))
        let keyPrefixed = list.rows.filter { row in !listed.contains(row.identifier) && keyed(row).contains { $0.hasPrefix(upper) } }
        let prefixed = ownPrefixed + keyPrefixed
        let titled = list.rows.filter { row in
            guard !([row.identifier.uppercased()] + keyed(row)).contains(where: { $0.hasPrefix(upper) }), let title = row.title else { return false }
            return words.allSatisfy { title.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        }
        return Array((exact + prefixed + titled).prefix(limit))
    }

    /// The ticket Return opens: the best match, else what was typed when it reads as an identifier ("tp-1455"), whose
    /// page says what Symphony knows of it. Nil while nothing would open.
    public static func target(_ query: String, in list: TicketList?) -> String? {
        if let row = matches(query, in: list).first { return row.identifier }
        let query = query.trimmingWhitespace()
        guard query.range(of: #"^[A-Za-z][A-Za-z0-9]*-[0-9]+$"#, options: .regularExpression) != nil else { return nil }
        return query.uppercased()
    }

    /// A match's line: "TP-1455 · The five destinations".
    public static func line(_ row: TicketList.Row) -> String {
        row.title.map { "\(row.identifier) · \($0)" } ?? row.identifier
    }
}
