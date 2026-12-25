import HedyKit
import SwiftUI

/// Full-screen controls for the call in progress: the counterpart of the Phone
/// app's in-call screen while Hedy is in the foreground. Always dark.
struct InCallView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var showKeypad = false
    @State private var digits = ""
    /// Bumped on each tap of End, for its haptic.
    @State private var endTaps = 0
    /// The end button stays in place as the controls and the keypad swap.
    @Namespace private var space

    var body: some View {
        let calls = model.calls
        VStack(spacing: 0) {
            if showKeypad {
                keypad(calls)
                    .transition(.blurReplace)
            } else {
                controls(calls)
                    .transition(.blurReplace)
            }
        }
        .padding(.horizontal, Theme.margin)
        .padding(.bottom, Theme.bottomGap)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea(.container, edges: .bottom)
        .background {
            LinearGradient(stops: [.init(color: Color(.systemGray5), location: 0),
                                   .init(color: Color(.systemGray6), location: 0.55),
                                   .init(color: Color(.systemBackground), location: 1)],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
        }
        .environment(\.colorScheme, .dark)
        .preferredColorScheme(.dark)
        .animation(Motion.settle, value: calls.recordingStartedAt != nil)
        .sensoryFeedback(.selection, trigger: digits)
        .sensoryFeedback(.impact(weight: .medium), trigger: endTaps)
        .sensoryFeedback(trigger: calls.active?.connectedAt != nil) { was, now in
            !was && now ? .success : nil
        }
        .onChange(of: calls.active == nil || calls.active?.listensTo != nil) { _, ended in
            if ended { dismiss() }
        }
    }

    // MARK: Call (D11, D12)

    @ViewBuilder private func controls(_ calls: CallManager) -> some View {
        HStack {
            minimize
            Spacer(minLength: 8)
            CallPathLabel(path: calls.active?.path)
        }
        .frame(height: Theme.navRow)

        Spacer(minLength: Theme.contentTop).frame(maxHeight: 40)

        if let call = calls.active {
            VStack(spacing: 0) {
                Avatar(peer: call.peer, size: 96)
                    .entrance(0)
                Text(PhoneFormat.display(call.peer))
                    .font(.largeTitle.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .padding(.top, 16)
                    .accessibilityAddTraits(.isHeader)
                    .entrance(1)
                CallStatusText(call: call, breathes: true)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)
                    .entrance(2)
                RecordingCapsule()
                    .padding(.top, 16)
                    .entrance(3)
            }
        }

        Spacer(minLength: 16)

        GlassEffectContainer(spacing: 4) {
            HStack(alignment: .top, spacing: Theme.Keypad.columnGap) {
                Control(title: "Mute", systemImage: calls.muted ? "mic.slash.fill" : "mic.slash", on: calls.muted) {
                    calls.setMuted(!calls.muted)
                }
                Control(title: "Keypad", systemImage: "circle.grid.3x3.fill", on: false) {
                    withAnimation(Motion.settle) { showKeypad = true }
                }
                Control(title: "Speaker", systemImage: "speaker.wave.2.fill", on: calls.speakerOn) {
                    calls.setSpeaker(!calls.speakerOn)
                }
            }
        }
        .entrance(4)

        Spacer(minLength: 24).frame(maxHeight: 44)

        endButton(calls)
    }

    // MARK: Keypad (D13)

    @ViewBuilder private func keypad(_ calls: CallManager) -> some View {
        ZStack {
            HStack {
                minimize
                Spacer()
            }
            if let call = calls.active {
                VStack(spacing: 1) {
                    Text(PhoneFormat.display(call.peer))
                        .font(.headline)
                    HStack(spacing: 6) {
                        CallStatusText(call: call, breathes: true)
                            .foregroundStyle(.secondary)
                        if calls.recordingStartedAt != nil {
                            RecordingTag()
                                .transition(.blurReplace)
                        }
                    }
                    .font(.footnote)
                }
                .lineLimit(1)
                .padding(.horizontal, Theme.navRow + 8)
                .accessibilityElement(children: .combine)
            }
        }
        .frame(minHeight: Theme.navRow)

        Text(verbatim: digits.isEmpty ? " " : digits)
            .font(.system(size: 38))
            .tracking(3)
            .lineLimit(1)
            .truncationMode(.head)
            .minimumScaleFactor(0.6)
            .contentTransition(.numericText())
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityHidden(digits.isEmpty)

        DialPad { d in
            withAnimation(Motion.respond) { digits += d }
            calls.sendDigit(d)
        }

        HStack(spacing: Theme.Keypad.columnGap) {
            Color.clear.frame(width: Theme.Keypad.key, height: Theme.Keypad.key)
            endButton(calls)
            Button("Hide") { withAnimation(Motion.settle) { showKeypad = false } }
                .buttonStyle(.borderless)
                .tint(.primary)
                .font(.body.weight(.medium))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .frame(width: Theme.Keypad.key, height: Theme.navRow)
        }
        .padding(.top, 24)
    }

    // MARK: Pieces

    private var minimize: some View {
        Button { dismiss() } label: {
            Image(systemName: "chevron.down")
                .font(.system(size: 18, weight: .semibold))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .buttonSizing(.flexible)
        .tint(.primary)
        .frame(width: Theme.navRow, height: Theme.navRow)
        .accessibilityLabel("Minimize")
    }

    private func endButton(_ calls: CallManager) -> some View {
        Button(role: .destructive) {
            endTaps += 1
            if let id = calls.active?.id { calls.end(id) }
        } label: {
            Image(systemName: "phone.down.fill")
                .font(.system(size: 34))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .callCircleStyle(.red)
        .matchedGeometryEffect(id: "end", in: space)
        .accessibilityLabel("End call")
    }
}

/// Mute, Keypad, Speaker: a 78 pt glass circle over its name. When on, the
/// glass fills white and the glyph turns dark, as in the Phone app.
private struct Control: View {
    let title: LocalizedStringKey
    let systemImage: String
    let on: Bool
    let action: () -> Void

    var body: some View {
        VStack(spacing: 8) {
            Button(action: action) {
                Image(systemName: systemImage)
                    .font(.system(size: 28))
                    .contentTransition(.symbolEffect(.replace))
                    .foregroundStyle(on ? Color.black : Color.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .buttonStyle(.glass(on ? .regular.tint(.white) : .regular))
            .buttonBorderShape(.circle)
            .buttonSizing(.flexible)
            .frame(width: Theme.Keypad.key, height: Theme.Keypad.key)
            .animation(Motion.respond, value: on)
            .sensoryFeedback(.selection, trigger: on)
            .accessibilityLabel(title)
            .accessibilityAddTraits(on ? .isSelected : [])
            Text(title)
                .font(.footnote.weight(.medium))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .frame(width: Theme.Keypad.key + Theme.Keypad.columnGap)
                .accessibilityHidden(true)
        }
        .frame(width: Theme.Keypad.key)
    }
}
