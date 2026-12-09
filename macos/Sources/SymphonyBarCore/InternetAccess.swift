import Foundation

/// `repositories[<key>].internet_access`, what the sandboxes of the repo's runs reach: `strict`, only the run's
/// egress allow list, or `open`, any public host, both through the host agent's egress proxy. `strict` is the
/// default, so its choice removes the key.
public enum InternetAccessChoice: String, CaseIterable, Identifiable {
    case strict
    case open

    public var id: String { rawValue }

    /// The choice for the value in the file: nil or an unknown value is Strict, the default.
    public init(override: String?) {
        self = override.flatMap(InternetAccessChoice.init(rawValue:)) ?? .strict
    }

    /// The value written to `symphony.yml`; nil for Strict, the default, removes the key.
    public var override: String? {
        self == .strict ? nil : rawValue
    }
}

/// The internet access control's labels.
public enum InternetAccess {
    /// The Source sheet's checkbox, on for `open`.
    public static let checkboxTitle = "Let runs reach any host on the internet"

    /// The repo's Internet access row in the Repos page's Source, shown only while it is open: the default draws none.
    public static func sourceRow(_ choice: InternetAccessChoice) -> RepoRow? {
        choice == .open ? RepoRow("Internet access", value: "Open") : nil
    }
}
