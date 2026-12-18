import SwiftUI
import SymphonyBarCore

/// The end of a sheet that saves: why it can't yet at the leading edge, then Cancel and the button that saves, all on one
/// line.
struct SheetButtons: View {
    let title: String
    let waitReason: String?
    let saveName: String
    let save: () -> Void
    let cancel: () -> Void

    init(_ title: String, waitReason: String?, saveName: String, save: @escaping () -> Void, cancel: @escaping () -> Void) {
        self.title = title
        self.waitReason = waitReason
        self.saveName = saveName
        self.save = save
        self.cancel = cancel
    }

    var body: some View {
        HStack(spacing: DesignTokens.Space.s3) {
            if let waitReason { Refusal(reason: waitReason) }
            Spacer(minLength: 0)
            Button("Cancel", action: cancel)
                .keyboardShortcut(.cancelAction)
                .directorButton(.quiet)
            Button(title, action: save)
                .keyboardShortcut(.defaultAction)
                .directorButton(.primary)
                .disabled(waitReason != nil)
                .notAllowedPointer(waitReason != nil)
                .help(waitReason ?? "")
                .accessibilityHint(waitReason ?? "")
                .qaName(saveName)
        }
    }
}
