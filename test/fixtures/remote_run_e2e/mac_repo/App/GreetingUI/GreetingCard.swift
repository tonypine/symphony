import AppKit

// The fixture's UI library: a greeting card, a label (`greeting`) above the card's badge. Hello shows
// it and HelloGallery draws it, so a change here reaches the app and the gallery, its catalog.
public enum GreetingCard {
    // The states the gallery lists for the card.
    public static let states = ["waiting", "greeted"]

    public static let badge = "GreetingUI 1"

    // The card's text in `state`.
    public static func text(for state: String) -> String {
        state == "greeted" ? "Hello, world!" : "Not yet"
    }

    // The card: its label (accessibility identifier `greeting`) and badge, stacked.
    public static func make(state: String, label: NSTextField = NSTextField(labelWithString: "")) -> NSStackView {
        label.stringValue = text(for: state)
        label.setAccessibilityIdentifier("greeting")
        label.font = .systemFont(ofSize: 18, weight: .semibold)
        let badgeLabel = NSTextField(labelWithString: badge)
        badgeLabel.setAccessibilityIdentifier("badge")
        badgeLabel.textColor = .secondaryLabelColor
        let card = NSStackView(views: [label, badgeLabel])
        card.orientation = .vertical
        card.alignment = .leading
        card.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        return card
    }
}
