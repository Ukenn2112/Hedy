import SwiftUI

/// The layout grid of the D design (390 × 844 pt mockups). Use system metrics
/// wherever a system component draws the screen; these are for custom layouts.
enum Theme {
    /// Outer side margin: titles, glass buttons, cards and bubbles start and stop here.
    static let margin: CGFloat = 20
    /// Text inside inset cards, section headers and footnotes, from the screen edge.
    static let cardInset: CGFloat = 36
    /// The nav row (back / title / actions) and every control placed in a row.
    static let navRow: CGFloat = 44
    /// Space between the nav row and the first content line.
    static let contentTop: CGFloat = 12
    /// From the last control's bottom edge to the bottom edge of the screen
    /// (not of the safe area).
    static let bottomGap: CGFloat = 30

    /// The call keypad (Keypad tab and in call).
    enum Keypad {
        static let key: CGFloat = 78
        static let columnGap: CGFloat = 26
        static let rowGap: CGFloat = 16
    }
}
