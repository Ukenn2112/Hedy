import SwiftUI

// The pieces every onboarding step is built from, so the glyph, the title and
// the buttons sit at the same y on every step (O1–O8 mockups):
//   nav row 44 pt (system bar: back button leading, "n / 7" trailing)
//   glyph 30 pt, 40 pt below the nav row; title 24 pt below the glyph
//   primary glass button + 6 pt + secondary slot (always reserved, the height
//   of a secondary glass button), whose bottom edge sits 30 pt above the
//   bottom edge of the screen.
//
// On first appearance the glyph draws itself in, then the title, the message
// and each list row follow, one `Motion.stagger` apart.

enum OnboardingMetrics {
    static let glyphTop: CGFloat = 40
    static let glyph: CGFloat = 30
    static let titleTop: CGFloat = 24
    static let messageTop: CGFloat = 14
    /// From the title block to a hairline list under it.
    static let listTop: CGFloat = 32
    static let buttonGap: CGFloat = 6
    /// Steps there are after Welcome (the counter's denominator).
    static let steps = 7
}

/// What a step's glyph does once it has drawn itself in.
enum GlyphAccent {
    /// Nothing more.
    case none
    /// Plays the success haptic as it draws, or when the accent turns to it
    /// (pairing done).
    case success
    /// Pulses for as long as it is the accent (waiting on the network).
    case working
    case wiggle, breathe, bounce
}

/// A step with a glyph, a title, an optional message, optional content under
/// it and the button area. The text scrolls when Dynamic Type needs more room;
/// the buttons stay where they are.
struct OnboardingPage<Content: View, Actions: View>: View {
    let step: Int
    let glyph: String
    var accent: GlyphAccent = .none
    let title: LocalizedStringResource
    var message: LocalizedStringResource?
    @ViewBuilder var content: Content
    @ViewBuilder var actions: Actions

    init(step: Int, glyph: String, accent: GlyphAccent = .none, title: LocalizedStringResource,
         message: LocalizedStringResource? = nil,
         @ViewBuilder content: () -> Content, @ViewBuilder actions: () -> Actions) {
        self.step = step
        self.glyph = glyph
        self.accent = accent
        self.title = title
        self.message = message
        self.content = content()
        self.actions = actions()
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    OnboardingGlyph(name: glyph, accent: accent)
                        .padding(.top, OnboardingMetrics.glyphTop)
                    OnboardingTitle(title)
                        .padding(.top, OnboardingMetrics.titleTop)
                        .entrance(1)
                    if let message {
                        OnboardingMessage(message)
                            .padding(.top, OnboardingMetrics.messageTop)
                            .entrance(2)
                    }
                    content
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Theme.margin)
                .padding(.bottom, 24)
            }
            .scrollBounceBehavior(.basedOnSize)
            OnboardingActions { actions }
        }
        .ignoresSafeArea(.container, edges: .bottom)
        .onboardingCounter(step)
    }
}

/// The step's symbol: draws itself in shortly after the step appears, then
/// plays its accent once. A new symbol replaces the old one in place.
/// Reduce Motion is handled by the system effects.
private struct OnboardingGlyph: View {
    let name: String
    let accent: GlyphAccent
    @State private var drawn = false
    @State private var beat = 0

    var body: some View {
        ZStack(alignment: .leading) {
            if drawn {
                Image(systemName: name)
                    .font(.system(size: OnboardingMetrics.glyph, weight: .light))
                    .modifier(GlyphAccentEffect(accent: accent, beat: beat))
                    .symbolEffect(.variableColor.iterative.dimInactiveLayers, options: .repeat(.continuous),
                                  isActive: accent == .working)
                    .contentTransition(.symbolEffect(.replace))
                    .transition(.symbolEffect(.drawOn))
            }
        }
        .animation(Motion.settle, value: name)
        .frame(height: OnboardingMetrics.glyph, alignment: .leading)
        .accessibilityHidden(true)
        .sensoryFeedback(.success, trigger: drawn && accent == .success) { _, new in new }
        .task {
            guard !drawn else { return }
            try? await Task.sleep(for: .seconds(0.1))
            withAnimation(Motion.settle) { drawn = true }
            guard [.wiggle, .breathe, .bounce].contains(accent) else { return }
            try? await Task.sleep(for: .seconds(0.7))
            beat += 1
        }
    }
}

private struct GlyphAccentEffect: ViewModifier {
    let accent: GlyphAccent
    let beat: Int

    func body(content: Content) -> some View {
        switch accent {
        case .none, .success, .working: content
        case .wiggle: content.symbolEffect(.wiggle, value: beat)
        case .breathe: content.symbolEffect(.breathe, value: beat)
        case .bounce: content.symbolEffect(.bounce, value: beat)
        }
    }
}

/// 32 pt bold, 40 pt lines; scales with Dynamic Type. A new title replaces
/// the old one with a blur (when the change is animated).
struct OnboardingTitle: View {
    @ScaledMetric(relativeTo: .largeTitle) private var size: CGFloat = 32
    let text: LocalizedStringResource
    var welcome = false

    init(_ text: LocalizedStringResource, welcome: Bool = false) {
        self.text = text
        self.welcome = welcome
    }

    var body: some View {
        Text(phrased: text)
            .font(.system(size: welcome ? size * 1.25 : size, weight: .bold))
            .lineSpacing(welcome ? 0 : size / 16)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
            .id(String(localized: text))
            .transition(.blurReplace)
    }
}

/// Body text under a title: 17 pt secondary, open leading.
struct OnboardingMessage: View {
    let text: LocalizedStringResource
    init(_ text: LocalizedStringResource) { self.text = text }

    var body: some View {
        Text(phrased: text)
            .font(.body)
            .lineSpacing(4)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .id(String(localized: text))
            .transition(.blurReplace)
    }
}

/// The primary button and the secondary slot under it, pinned to the bottom.
/// The secondary slot keeps its height whether or not there is a secondary action.
struct OnboardingActions<Actions: View>: View {
    @ViewBuilder var actions: Actions

    var body: some View {
        VStack(spacing: OnboardingMetrics.buttonGap) {
            actions
        }
        .padding(.horizontal, Theme.margin)
        .padding(.top, 12)
        .padding(.bottom, Theme.bottomGap)
    }
}

/// Fills the secondary slot when a step has no secondary action.
struct EmptySecondarySlot: View {
    var body: some View {
        ActionSlotPlaceholder(prominent: false)
    }
}

/// Takes exactly the room of a primary (or secondary) glass button without
/// drawing anything: the system decides the height, so it is measured by
/// laying out a hidden one rather than hard-coded.
struct ActionSlotPlaceholder: View {
    let prominent: Bool

    var body: some View {
        Group {
            if prominent {
                Button {} label: { Text(verbatim: " ") }
                    .primaryActionStyle()
            } else {
                Button {} label: { Text(verbatim: " ") }
                    .secondaryActionStyle()
            }
        }
        .hidden()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - Nav row

extension View {
    /// "n / 7" trailing in the nav row; the back button is the system's
    /// (a glass circle with a chevron).
    func onboardingCounter(_ step: Int) -> some View {
        toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Text(verbatim: "\(step) / \(OnboardingMetrics.steps)")
                    .font(.subheadline)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(Text("Step \(step) of \(OnboardingMetrics.steps)"))
            }
            .sharedBackgroundVisibility(.hidden)
        }
        .toolbarRole(.editor)
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Hairline list

/// Rows between hairlines, from margin to margin (O2, O4, O8). The rows enter
/// one after another, after the title and message of the page.
struct HairlineList<Rows: View>: View {
    /// Entrance order of the first row (the page's title is 1, its message 2).
    var order = 3
    @ViewBuilder var rows: Rows

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Divider()
                .entrance(order)
            Group(subviews: rows) { subviews in
                ForEach(Array(subviews.enumerated()), id: \.element.id) { index, row in
                    VStack(alignment: .leading, spacing: 0) {
                        row
                            .padding(.vertical, 14)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Divider()
                    }
                    .entrance(order + index, rise: 10)
                }
            }
        }
        .padding(.top, OnboardingMetrics.listTop)
    }
}

/// A numbered instruction: the number in a narrow column, then the text.
struct NumberedRow: View {
    @ScaledMetric(relativeTo: .body) private var numberWidth: CGFloat = 14
    let number: Int
    let text: LocalizedStringResource

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 16) {
            Text(verbatim: "\(number)")
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: numberWidth, alignment: .leading)
                .accessibilityHidden(true)
            Text(text)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.body)
        .accessibilityElement(children: .combine)
    }
}

/// A label and its value, as in O4.
struct ValueRow<Value: View>: View {
    let title: LocalizedStringKey
    @ViewBuilder var value: Value

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 16) {
            Text(title)
            Spacer(minLength: 0)
            value
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
        }
        .font(.body)
        .accessibilityElement(children: .combine)
    }
}
