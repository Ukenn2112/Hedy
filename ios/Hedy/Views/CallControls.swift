import SwiftUI

// Pieces shared by the Keypad tab, the in-call screen and the call bar above
// the tab bar.

// MARK: - Keypad

/// The 3 × 4 dial pad: 78 pt glass keys, 26 pt between columns, 16 pt between
/// rows (`Theme.Keypad`), all scaled by `scale` where the screen is short. The
/// rows rise into place, one after another, the first time the pad appears.
struct DialPad: View {
    var scale: CGFloat = 1
    /// Called when a key goes down, as on the Phone keypad.
    let press: (String) -> Void
    /// Holding 0 types +.
    var plus: (() -> Void)?

    static let keys: [(digit: String, letters: String)] = [
        ("1", ""), ("2", "ABC"), ("3", "DEF"),
        ("4", "GHI"), ("5", "JKL"), ("6", "MNO"),
        ("7", "PQRS"), ("8", "TUV"), ("9", "WXYZ"),
        ("*", ""), ("0", "+"), ("#", ""),
    ]

    var body: some View {
        // Container spacing below the gaps, so neighbouring keys never merge.
        GlassEffectContainer(spacing: 4) {
            Grid(horizontalSpacing: Theme.Keypad.columnGap * scale, verticalSpacing: Theme.Keypad.rowGap * scale) {
                ForEach(0..<4, id: \.self) { row in
                    GridRow {
                        ForEach(0..<3, id: \.self) { col in
                            let key = Self.keys[row * 3 + col]
                            DialKey(digit: key.digit, letters: key.letters, size: Theme.Keypad.key * scale,
                                    press: { press(key.digit) }, hold: key.digit == "0" ? plus : nil)
                                .entrance(row, rise: 10)
                        }
                    }
                }
            }
        }
    }
}

/// One key: a glass circle button. It types on touch down, like the Phone
/// keypad (digits appear and tones play as the finger lands); `hold` runs
/// after half a second. The button's own action (on touch up) types for
/// VoiceOver, Voice Control and keyboards, which don't touch down.
///
/// A touch reaches both, and on device in either order, so each types only
/// if the other hasn't for this touch: skipping the action after a touch
/// down alone typed every digit twice when the action came first.
struct DialKey: View {
    let digit: String
    let letters: String
    var size: CGFloat = Theme.Keypad.key
    let press: () -> Void
    var hold: (() -> Void)?

    /// Resets on its own when the touch ends or the system cancels it.
    @GestureState private var pressed = false
    @State private var holdTask: Task<Void, Never>?
    /// The touch whose touch down typed; its action then doesn't.
    @State private var typedOnDown: Int?
    @State private var touches = 0
    /// When the action last typed: a touch down reported just after it
    /// belongs to the same touch.
    @State private var typedOnUp = Date.distantPast
    /// When the last touch lifted: a gesture the system restarts within the
    /// same touch comes back within milliseconds and must not type again.
    @State private var releasedAt = Date.distantPast

    var body: some View {
        Button {
            if typedOnDown != nil {
                typedOnDown = nil
            } else {
                typedOnUp = .now
                press()
            }
        } label: {
            label.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .buttonSizing(.flexible)
        .tint(.primary)
        .frame(width: size, height: size)
        .simultaneousGesture(DragGesture(minimumDistance: 0).updating($pressed) { _, down, _ in down = true })
        .onChange(of: pressed) { _, down in
            holdTask?.cancel()
            holdTask = nil
            guard down else {
                releasedAt = .now
                // A touch that slid off the key never reaches the action: disarm.
                let touch = touches
                Task {
                    try? await Task.sleep(for: .milliseconds(500))
                    if typedOnDown == touch { typedOnDown = nil }
                }
                return
            }
            let now = Date.now
            guard now.timeIntervalSince(typedOnUp) > 0.3, now.timeIntervalSince(releasedAt) > 0.05 else { return }
            touches += 1
            typedOnDown = touches
            press()
            if let hold {
                holdTask = Task {
                    try? await Task.sleep(for: .milliseconds(500))
                    if !Task.isCancelled { hold() }
                }
            }
        }
        .accessibilityLabel(Text(verbatim: digit))
        .modifier(PlusAction(hold: hold))
    }

    /// Digits over their letters, "1" at the same height as the rest; * and #
    /// centred on their own, as on the Phone keypad.
    @ViewBuilder private var label: some View {
        let s = size / Theme.Keypad.key
        switch digit {
        case "*":
            Text(verbatim: "*").font(.system(size: 54 * s)).offset(y: 10 * s)
        case "#":
            Text(verbatim: "#").font(.system(size: 31 * s))
        default:
            VStack(spacing: 0) {
                Text(verbatim: digit)
                    .font(.system(size: 36 * s))
                    .frame(height: 38 * s)
                Text(verbatim: letters.isEmpty ? " " : letters)
                    .font(.system(size: 10 * s, weight: .bold))
                    .tracking(1.6 * s)
                    .frame(height: 15 * s)
            }
            .offset(y: -2 * s)
        }
    }
}

/// VoiceOver: the 0 key's "+" as a custom action.
private struct PlusAction: ViewModifier {
    let hold: (() -> Void)?

    func body(content: Content) -> some View {
        if let hold {
            content.accessibilityAction(named: Text(verbatim: "+")) { hold() }
        } else {
            content
        }
    }
}

extension View {
    /// A 78 pt (by default) round call button: prominent glass in `color`
    /// (green to call, red to hang up) with a white glyph.
    func callCircleStyle(_ color: Color, size: CGFloat = Theme.Keypad.key) -> some View {
        buttonStyle(.glassProminent)
            .buttonBorderShape(.circle)
            .buttonSizing(.flexible)
            .tint(color)
            .frame(width: size, height: size)
    }
}

// MARK: - Time

/// Call time as "03:12" (or "1:03:12"), ticking every second from `since`.
struct CallClock: View {
    let since: Date

    var body: some View {
        TimelineView(.periodic(from: since, by: 1)) { context in
            let t = context.date.timeIntervalSince(since)
            Text(verbatim: Self.format(t))
                .monospacedDigit()
                // Always its own width: a narrower proposal (the status line
                // while it changes from "Calling…") truncated it to "01:…".
                .fixedSize()
                .accessibilityLabel(Text(verbatim: Self.spoken(t)))
        }
    }

    static func format(_ t: TimeInterval) -> String {
        let s = max(0, Int(t))
        return s >= 3600
            ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
            : String(format: "%02d:%02d", s / 60, s % 60)
    }

    /// "1 minute, 47 seconds", in the user's language.
    static func spoken(_ t: TimeInterval) -> String {
        Duration.seconds(max(0, Int(t))).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide))
    }
}

/// The call's time, or what it is waiting for. The clock blurs in over the
/// waiting text when the call connects.
struct CallStatusText: View {
    let call: CallManager.Summary
    /// The waiting text breathes, slowly dimming and brightening, until the
    /// call connects (the in-call screen).
    var breathes = false

    var body: some View {
        ZStack {
            if let since = call.connectedAt {
                CallClock(since: since)
                    .transition(.blurReplace)
            } else {
                waiting
                    .transition(.blurReplace)
            }
        }
        .animation(Motion.settle, value: call.connectedAt != nil)
    }

    @ViewBuilder private var waiting: some View {
        let text = Text(call.outgoing ? "Calling…" : "Connecting…").fixedSize()
        if breathes {
            text.phaseAnimator([1, 0.4]) { content, opacity in
                content.opacity(opacity)
            } animation: { _ in
                .easeInOut(duration: 1.2)
            }
        } else {
            text
        }
    }
}

// MARK: - Recording

extension LocalizedStringResource {
    /// "Recording" as a state ("● Recording"); Recents uses "Recording" as a noun.
    static let recordingNow = LocalizedStringResource("Recording.status", defaultValue: "Recording")
}

/// "● Recording" in red, next to the call time.
struct RecordingTag: View {
    var body: some View {
        HStack(spacing: 4) {
            Circle().fill(.red).frame(width: 6, height: 6)
            Text(.recordingNow)
        }
        .fontWeight(.semibold)
        .foregroundStyle(Color.red.mix(with: .white, by: 0.15))
        .lineLimit(1)
    }
}

/// Under the call time: a glass "Record" capsule (dimmed until the call
/// connects), then a red-tinted "● Recording 01:47" capsule that stops it.
struct RecordingCapsule: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let calls = model.calls
        if let started = calls.recordingStartedAt {
            TimelineView(.periodic(from: started, by: 1)) { context in
                let t = context.date.timeIntervalSince(started)
                Button { calls.stopRecording() } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "circle.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(.red)
                            .symbolEffect(.pulse, options: .repeat(.continuous))
                        Text("Recording \(CallClock.format(t))")
                            .monospacedDigit()
                            .lineLimit(1)
                        Image(systemName: "stop.circle.fill")
                            .font(.system(size: 20))
                            .symbolRenderingMode(.hierarchical)
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.red.mix(with: .white, by: 0.15))
                }
                .buttonStyle(.glass(.regular.tint(.red.opacity(0.35))))
                .buttonBorderShape(.capsule)
                .controlSize(.large)
                .accessibilityLabel(Text(.recordingNow))
                .accessibilityValue(Text(verbatim: CallClock.spoken(t)))
                .accessibilityHint("Stops recording.")
                .accessibilityAddTraits(.isSelected)
            }
            .transition(.blurReplace)
        } else {
            Button { calls.startRecording() } label: {
                HStack(spacing: 8) {
                    Circle().fill(.red.opacity(calls.canRecord ? 1 : 0.45)).frame(width: 10, height: 10)
                    Text("Record").lineLimit(1)
                }
                .font(.subheadline.weight(.semibold))
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.capsule)
            .controlSize(.large)
            .tint(.primary)
            .disabled(!calls.canRecord)
            .accessibilityHint(calls.canRecord ? Text(verbatim: "") : Text("Available after the call connects."))
            .transition(.blurReplace)
        }
    }
}

// MARK: - Path

/// How the call's audio travels ("● Direct" / "● Relay"): the call's active
/// path once media flows, before that the gateway connection.
struct CallPathLabel: View {
    @Environment(AppModel.self) private var model
    let path: String?

    var body: some View {
        if let relay {
            HStack(spacing: 6) {
                Circle().fill(relay ? Color.orange : Color.green).frame(width: 8, height: 8)
                Text(relay ? "Relay" : "Direct").lineLimit(1)
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            .contentTransition(.interpolate)
            .animation(Motion.settle, value: relay)
            .accessibilityElement(children: .combine)
        }
    }

    private var relay: Bool? {
        if let path { return path.hasPrefix("relay") }
        if case .connected(let via) = model.connection { return via.hasPrefix("relay") }
        return nil
    }
}
