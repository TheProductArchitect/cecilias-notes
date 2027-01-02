import SwiftUI

/// A button that can also be held. A long press given priority over a button
/// swallows its taps on iOS 17 (the pen could not be picked at all), so the
/// two run side by side and the tap that ends a hold is ignored.
struct HoldButton<Label: View>: View {
    var seconds = 0.4
    let action: () -> Void
    /// Nil makes this an ordinary button.
    var onHold: (() -> Void)?
    @ViewBuilder let label: () -> Label

    @State private var wasHeld = false

    var body: some View {
        if let onHold {
            Button {
                if wasHeld { wasHeld = false } else { action() }
            } label: { label() }
            .simultaneousGesture(
                LongPressGesture(minimumDuration: seconds)
                    .onChanged { _ in wasHeld = false }
                    .onEnded { _ in wasHeld = true; onHold() }
            )
        } else {
            Button(action: action, label: label)
        }
    }
}
