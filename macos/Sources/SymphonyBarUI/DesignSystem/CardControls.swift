import SwiftUI
import SymphonyBarCore

/// A button that is all its content, a card or a name, with the link pointer and no face of its own.
struct BareButton<Label: View>: View {
    let action: () -> Void
    @ViewBuilder let label: Label

    var body: some View {
        Button(action: action) { label }.buttonStyle(.plainPointer)
    }
}

extension View {
    /// A ring round a card, outside its edge and behind it: `width` wide, from `gap` off the edge.
    func outerRing(_ color: Color, width: Double, gap: Double = 0, shape: RoundedRectangle) -> some View {
        background { shape.inset(by: -(gap + width / 2)).stroke(color, lineWidth: width) }
    }

    /// Takes no input while what was asked of it is on its way to Symphony; it looks the same.
    func held(_ held: Bool) -> some View {
        disabled(held)
    }
}
