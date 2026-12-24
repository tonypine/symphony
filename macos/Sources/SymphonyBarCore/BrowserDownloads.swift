import Foundation

/// `repositories[<key>].browser_downloads`, whether the repo's coding runs download the browsers its Playwright
/// versions need: `on`, the default, or `off`. The default's choice removes the key.
public enum BrowserDownloadsChoice: String, CaseIterable, Identifiable {
    case on
    case off

    public var id: String { rawValue }

    /// The choice for the value in the file: nil or an unknown value is On, the default.
    public init(override: String?) {
        self = override.flatMap(BrowserDownloadsChoice.init(rawValue:)) ?? .on
    }

    /// The value written to `symphony.yml`; nil for On, the default, removes the key.
    public var override: String? {
        self == .on ? nil : rawValue
    }
}

/// The browser downloads control's labels.
public enum BrowserDownloads {
    /// The Source sheet's checkbox, on for `on`.
    public static let checkboxTitle = "Let runs download the browsers of the repo's Playwright"

    /// The repo's Browser downloads row in the Repos page's Source, shown only while they are off: the default
    /// draws none.
    public static func sourceRow(_ choice: BrowserDownloadsChoice) -> RepoRow? {
        choice == .off ? RepoRow("Browser downloads", value: "Off") : nil
    }
}
