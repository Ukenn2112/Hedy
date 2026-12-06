import SwiftUI

/// Shared motion: the same curves everywhere, and nothing that moves when
/// Reduce Motion is on (content then only fades).
enum Motion {
    /// Content settling into place (entrances, layout changes).
    static let settle = Animation.smooth(duration: 0.6)
    /// Direct responses to a tap.
    static let respond = Animation.snappy(duration: 0.3)
    /// Gap between items of a staggered entrance.
    static let stagger: Double = 0.07
}

/// Fades content in, rising and unblurring, the first time it appears.
private struct Entrance: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let delay: Double
    let rise: CGFloat
    @State private var shown = false

    func body(content: Content) -> some View {
        let moving = !shown && !reduceMotion
        content
            .opacity(shown ? 1 : 0)
            .offset(y: moving ? rise : 0)
            .blur(radius: moving ? 8 : 0)
            .onAppear {
                guard !shown else { return }
                withAnimation(Motion.settle.delay(delay)) { shown = true }
            }
    }
}

extension View {
    /// Enters after the items before it: `order` 0 first, then one
    /// `Motion.stagger` per step, after `delay`.
    func entrance(_ order: Int = 0, delay: Double = 0.05, rise: CGFloat = 14) -> some View {
        modifier(Entrance(delay: delay + Double(order) * Motion.stagger, rise: rise))
    }

    /// The primary action of a full-screen step: a full-width prominent glass
    /// capsule in the label colour (black in light mode, white in dark).
    func primaryActionStyle() -> some View {
        buttonStyle(.glassProminent)
            .buttonSizing(.flexible)
            .controlSize(.extraLarge)
            .tint(Color(.label))
    }

    /// The title of a `primaryActionStyle()` button: the system background
    /// colour, so it reads on the label-coloured glass in light and dark mode.
    /// Apply it to the label, not the button.
    func primaryActionLabel() -> some View {
        foregroundStyle(Color(.systemBackground))
    }

    /// The action under the primary one: a full-width regular glass capsule.
    func secondaryActionStyle() -> some View {
        buttonStyle(.glass)
            .buttonSizing(.flexible)
            .controlSize(.extraLarge)
            .tint(.primary)
    }
}
