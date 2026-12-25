import HedyKit
import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Group {
            // Each stage dissolves into the next (blur and fade; fade only
            // with Reduce Motion).
            if model.pairing == nil {
                OnboardingView(startAtScan: model.resumeAtScan)
                    .transition(.blurReplace)
            } else if !model.setupComplete {
                SetupView()
                    .transition(.blurReplace)
            } else {
                MainTabs()
                    .transition(.blurReplace)
            }
        }
        #if DEBUG
        .fullScreenCover(item: Binding(get: { model.preview.map(PreviewScreen.init) }, set: { model.preview = $0?.id })) { p in
            switch p.id {
            case "onboarding": OnboardingView()
            case "keypad": KeypadView()
            case "assistant-me": NavigationStack { AssistantProfileView() }
            case "assistant-voices": NavigationStack { AssistantVoicesView() }
            default: SetupView()
            }
        }
        #endif
        .animation(.smooth, value: model.pairing == nil)
        .animation(.smooth, value: model.setupComplete)
    }
}

struct MainTabs: View {
    enum Section: Hashable { case keypad, recents, messages, assistant, settings }
    @Environment(AppModel.self) private var model
    @State private var section: Section = .keypad
    @State private var showCall = false

    var body: some View {
        TabView(selection: $section) {
            Tab("Keypad", systemImage: "circle.grid.3x3.fill", value: .keypad) { KeypadView() }
            Tab("Recents", systemImage: "clock.fill", value: .recents) { RecentsView() }
                .badge(model.recents.prefix(50).filter { $0.outcome == .missed && $0.date > lastSeenRecents }.count)
            Tab("Messages", systemImage: "message.fill", value: .messages) { MessagesView() }
                .badge(model.messages.filter { !$0.read }.count)
            if model.assistant.isShown {
                Tab("Assistant", systemImage: "person.wave.2.fill", value: .assistant) { AssistantView() }
                    .badge(model.assistant.state.live?.question == nil ? 0 : 1)
            }
            Tab("Settings", systemImage: "gearshape.fill", value: .settings) { SettingsView() }
        }
        .tabViewBottomAccessory(isEnabled: model.calls.active.map { $0.listensTo == nil } ?? false || assistantCall != nil) {
            if let call = model.calls.active, call.listensTo == nil {
                ActiveCallBar(call: call) { showCall = true }
            } else if let job = assistantCall {
                AssistantCallBar(job: job) { model.openJob = job.id }
            }
        }
        .assistantSignals()
        .alert("You're Talking on the Assistant's Call", isPresented: Bindable(model.calls).refusesCall) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Another call would hang up on them. Give the call back to the assistant or end it first.")
        }
        .fullScreenCover(isPresented: $showCall) { InCallView() }
        .onChange(of: model.calls.active?.id) { old, new in
            // Open the call screen for a call placed from Hedy, or one answered in it.
            if let new, new != old, let call = model.calls.active, call.outgoing, call.listensTo == nil { showCall = true }
        }
        .onChange(of: model.calls.active?.connectedAt != nil) { _, connected in
            guard connected, model.calls.active?.listensTo == nil else { return }
            // Put through by the assistant: its screen has the conversation, and the controls.
            if let job = model.assistant.state.live, job.handover != nil { model.openJob = job.id } else { showCall = true }
        }
        .onChange(of: model.openThread) { _, peer in
            if peer != nil { section = .messages }
        }
        .onChange(of: model.openJob, initial: true) { _, job in
            if job != nil { section = .assistant }
        }
        .onChange(of: model.openTab, initial: true) { _, tab in
            switch tab {
            case "keypad": section = .keypad
            case "recents": section = .recents
            case "messages": section = .messages
            case "assistant": section = .assistant
            case "settings": section = .settings
            default: break
            }
            model.openTab = nil
        }
        .onChange(of: model.assistant.isShown) { _, shown in
            if !shown, section == .assistant { section = .keypad }
        }
        .onChange(of: model.dialRequest) { _, n in
            if n != nil { section = .keypad }
        }
        .onChange(of: section) { _, s in
            if s == .recents { lastSeenRecentsRaw = Date().timeIntervalSince1970 }
        }
    }

    /// The assistant's call, for the bar above the tabs; its own tab shows it anyway.
    private var assistantCall: AssistantJob? { section == .assistant ? nil : model.assistant.state.live }

    @AppStorage("lastSeenRecents") private var lastSeenRecentsRaw: Double = 0
    private var lastSeenRecents: Date { Date(timeIntervalSince1970: lastSeenRecentsRaw) }
}

#if DEBUG
private struct PreviewScreen: Identifiable {
    let id: String
}
#endif

/// Shown above the tab bar while a call is in progress: who, how long, whether
/// it records, and hang up. Tapping it opens the call screen.
struct ActiveCallBar: View {
    @Environment(AppModel.self) private var model
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement
    let call: CallManager.Summary
    let open: () -> Void

    var body: some View {
        let inline = placement == .inline
        let recording = model.calls.recordingStartedAt != nil
        HStack(spacing: 10) {
            Button(action: open) {
                HStack(spacing: 10) {
                    Image(systemName: "phone.fill")
                        .font(.system(size: 17))
                        .foregroundStyle(.green)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(PhoneFormat.display(call.peer))
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        if !inline {
                            HStack(spacing: 6) {
                                status.foregroundStyle(.secondary)
                                if recording {
                                    HStack(spacing: 4) {
                                        RecordingDot()
                                        Text(.recordingNow)
                                    }
                                    .fontWeight(.semibold)
                                    .foregroundStyle(Color.red.mix(with: .white, by: 0.15))
                                    .lineLimit(1)
                                    .transition(.blurReplace)
                                }
                            }
                            .font(.caption)
                        }
                    }
                    .lineLimit(1)
                    if inline {
                        status.font(.subheadline).foregroundStyle(.secondary)
                        if recording {
                            RecordingDot()
                                .accessibilityLabel(Text(.recordingNow))
                                .transition(.blurReplace)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .animation(Motion.settle, value: recording)
                .animation(Motion.settle, value: call.connectedAt != nil)
                .frame(maxHeight: .infinity)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)

            Button(role: .destructive) { model.calls.end(call.id) } label: {
                Image(systemName: "phone.down.fill")
                    .font(.system(size: inline ? 13 : 16))
                    .frame(width: inline ? 16 : 22, height: inline ? 16 : 22)
            }
            .buttonStyle(.glassProminent)
            .buttonBorderShape(.circle)
            .controlSize(inline ? .small : .regular)
            .tint(.red)
            .accessibilityLabel("End call")
        }
        .padding(.leading, 16)
        .padding(.trailing, inline ? 6 : 4)
    }

    @ViewBuilder private var status: some View {
        if let since = call.connectedAt {
            ActiveCallClock(since: since)
                .transition(.blurReplace)
        } else {
            Text(call.outgoing ? "Calling…" : "Incoming call")
                .transition(.blurReplace)
        }
    }
}

/// The call time, its digits rolling as they change.
private struct ActiveCallClock: View {
    let since: Date

    var body: some View {
        TimelineView(.periodic(from: since, by: 1)) { context in
            let t = context.date.timeIntervalSince(since)
            Text(verbatim: CallClock.format(t))
                .monospacedDigit()
                .contentTransition(.numericText())
                .animation(Motion.respond, value: Int(t))
                .accessibilityLabel(Text(verbatim: CallClock.spoken(t)))
        }
    }
}

/// The red recording dot, pulsing while it records.
private struct RecordingDot: View {
    var body: some View {
        Image(systemName: "circle.fill")
            .font(.system(size: 6))
            .foregroundStyle(.red)
            .symbolEffect(.pulse)
    }
}
