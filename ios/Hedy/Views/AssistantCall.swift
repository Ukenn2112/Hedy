import HedyKit
import SwiftUI

/// The call while it goes on: what is said with its translation, the question
/// that needs an answer, and ways to step in.
struct AssistantCallView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let job: AssistantJob
    /// The latest line stays in sight, until the owner scrolls back to read.
    @State private var follows = true
    @State private var showKeypad = false
    @State private var endTaps = 0

    var body: some View {
        let transcript = model.assistant.transcripts[job.id]
        let entries = transcript.entries(notes: job.notes, since: job.since)
        let partials = [AssistantTranscript.Side.callee, .assistant, .owner].compactMap { side in transcript.partial(side).map { (side: side, text: $0) } }
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    LazyVStack(spacing: 10) {
                        ForEach(entries) { TranscriptEntry(entry: $0).transition(transition) }
                        ForEach(partials, id: \.side) { p in
                            TranscriptBubble(side: p.side, text: p.text, isPartial: true).transition(.opacity)
                        }
                    }
                    .animation(Motion.settle, value: entries.map(\.id))
                    .animation(Motion.respond, value: partials.map(\.side))
                    .padding(.horizontal, Theme.margin)
                    .padding(.top, 14)
                    Color.clear.frame(height: 14).id(Self.end)
                }
            }
            .defaultScrollAnchor(.bottom)
            // Also when the question's card or the keyboard takes room from the lines.
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentSize.height + $0.contentInsets.bottom - $0.containerSize.height } action: { _, _ in
                if follows { withAnimation(Motion.settle) { proxy.scrollTo(Self.end, anchor: .bottom) } }
            }
            .onScrollPhaseChange { _, phase, context in
                if phase == .interacting {
                    follows = false
                } else if phase == .idle, !follows {
                    let g = context.geometry
                    follows = g.contentOffset.y + g.containerSize.height - g.contentInsets.bottom > g.contentSize.height - 40
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .overlay {
            if entries.isEmpty, partials.isEmpty { waiting.transition(.blurReplace) }
        }
        .animation(Motion.settle, value: entries.isEmpty)
        // Black bubbles run under the bar; its small text needs a calm ground.
        .toolbarBackground(Color(.systemBackground), for: .navigationBar)
        .toolbarBackgroundVisibility(.visible, for: .navigationBar)
        .safeAreaBar(edge: .top) { AssistantNotice() }
        .safeAreaBar(edge: .bottom) {
            VStack(spacing: 8) {
                if let question = job.question {
                    AssistantQuestionCard(job: job, question: question)
                        .id(question.id)
                        .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                }
                if job.line == .waiting, job.question == nil {
                    redial.transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                }
                if let handover = job.handover {
                    AssistantHandoverCard(job: job, handover: handover) { showKeypad = true }
                        .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                }
                if !job.listen.isEmpty || job.line == .connected, job.handover == nil || job.handover?.state == .ringing {
                    AssistantLineBar(job: job)
                        .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                }
                if job.handover == nil || job.handover?.state == .ringing {
                    AssistantCallInput(job: job) { showKeypad = true }
                }
            }
            .padding(.horizontal, Theme.margin)
            .padding(.vertical, 8)
            .animation(Motion.settle, value: job.question?.id)
            .animation(Motion.settle, value: job.line)
            .animation(Motion.settle, value: job.handover)
        }
        .toolbar {
            ToolbarItem(placement: .principal) { header }
                .sharedBackgroundVisibility(.hidden)
            ToolbarItem(placement: .topBarTrailing) {
                Button("End call", systemImage: "phone.down.fill", role: .destructive) {
                    endTaps += 1
                    model.assistant.hangUp(job.id)
                }
                .buttonStyle(.glassProminent)
                .tint(.red)
                .disabled(!model.assistant.isReachable)
            }
        }
        .sensoryFeedback(.impact(weight: .medium), trigger: endTaps)
        .sheet(isPresented: $showKeypad) { AssistantKeypadSheet(job: job.id) }
        .onChange(of: job.listen, initial: true) { _, line in
            if !line.isEmpty { model.assistant.canHear(job) }
        }
        .onChange(of: job.question?.id) { _, question in
            if question != nil { showKeypad = false } // it would cover the question
        }
    }

    private static let end = "end"

    private var transition: AnyTransition {
        reduceMotion ? .opacity : .asymmetric(insertion: .offset(y: 20).combined(with: .opacity), removal: .opacity)
    }

    /// Who is called, and the time or what the call waits for.
    private var header: some View {
        VStack(spacing: 1) {
            Text(verbatim: job.brief?.callee ?? "")
                .font(.headline)
            HStack(spacing: 6) {
                if job.rehearsal { RehearsalTag() }
                AssistantLineStatus(job: job)
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
        .lineLimit(1)
        .accessibilityElement(children: .combine)
    }

    /// Between two calls: what stood in the way, and when it goes on.
    private var redial: some View {
        HStack(spacing: 12) {
            Image(systemName: "phone.arrow.right.fill")
                .foregroundStyle(.green)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: job.why.isEmpty ? String(localized: "The call didn't get through") : job.why)
                    .font(.subheadline.weight(.semibold))
                Group {
                    if let next = job.next { RedialCountdown(next: next) } else { Text("Calling Again Soon…") }
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button("Stop") {
                endTaps += 1
                model.assistant.hangUp(job.id)
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .tint(.red)
            .disabled(!model.assistant.isReachable)
            .accessibilityHint("The assistant doesn't call again.")
        }
        .padding(16)
        .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 26))
    }

    /// Before anybody speaks.
    private var waiting: some View {
        VStack(spacing: 14) {
            Image(systemName: "phone.connection.fill")
                .font(.system(size: 44))
                .symbolEffect(.variableColor.iterative, options: .repeat(.continuous), isActive: job.line != .connected)
                .accessibilityHidden(true)
            Text((job.line ?? .starting).title).font(.title3.weight(.semibold))
            if !job.rehearsal, let number = job.brief?.number, !number.isEmpty {
                Text(PhoneFormat.formatted(number)).foregroundStyle(.secondary).monospacedDigit()
            }
        }
        .padding(.horizontal, Theme.margin)
    }
}

// MARK: - Question

/// A question the callee is waiting on: one tap on a suggestion answers it.
struct AssistantQuestionCard: View {
    @Environment(AppModel.self) private var model
    let job: AssistantJob
    let question: AssistantJob.Question
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var picked: String?

    var body: some View {
        let sending = model.assistant.isWaiting(.reply(job.id, question.id))
        ViewThatFits(in: .vertical) {
            content(sending: sending)
            ScrollView { content(sending: sending) }
        }
        .frame(maxHeight: typeSize.isAccessibilitySize ? 440 : 380)
        .fixedSize(horizontal: false, vertical: true)
        // Opaque, not glass: the question must be easy to read over black bubbles.
        .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 26))
        .sensoryFeedback(.selection, trigger: picked) { _, now in now != nil }
    }

    /// For an item kept back a plain yes or no: the assistant takes nothing else for the owner's OK (protocol §9.3).
    private var answers: [String] {
        question.locked.isEmpty ? question.suggestions : [String(localized: "Yes"), String(localized: "No")]
    }

    private func content(sending: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Label("Needs Your Answer", systemImage: "questionmark.bubble.fill")
                        .foregroundStyle(.orange)
                    Spacer(minLength: 8)
                    if let until = question.until { TimeLeft(until: until) }
                }
                .font(.footnote.weight(.semibold))
                Text(verbatim: question.question).font(.headline)
                if !question.locked.isEmpty { locked }
            }
            .padding(.bottom, 4)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            ForEach(answers, id: \.self) { s in
                Button {
                    picked = s
                    model.assistant.reply(job.id, question: question.id, s)
                } label: {
                    HStack(spacing: 8) {
                        Text(verbatim: s)
                            .font(.body.weight(.semibold))
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if sending, picked == s { ProgressView() }
                    }
                }
                .buttonStyle(AnswerButtonStyle())
            }
            .disabled(sending || !model.assistant.isReachable)
        }
        .padding(16)
    }

    /// It is about an item kept back: which one, and what they would be told.
    private var locked: some View {
        let value = model.assistant.state.profile?.items.first { $0.label == question.locked }?.value
        return Label {
            Text(verbatim: value.map { "\(question.locked): \($0)" } ?? question.locked)
        } icon: {
            Image(systemName: "lock.fill")
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
    }
}

/// A suggested answer: a raised row across the card, easy to hit.
private struct AnswerButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(isEnabled ? .primary : .secondary)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(minHeight: 50)
            .background(Color(.tertiarySystemBackground), in: .rect(cornerRadius: 14))
            .opacity(configuration.isPressed ? 0.6 : 1)
            .animation(Motion.respond, value: configuration.isPressed)
    }
}

/// How long the assistant keeps the callee waiting for the answer.
private struct TimeLeft: View {
    let until: Date

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let left = max(0, until.timeIntervalSince(context.date))
            Text(verbatim: CallClock.format(left))
                .monospacedDigit()
                .foregroundStyle(left < 20 ? .red : .secondary)
                .accessibilityLabel(Text("\(CallClock.spoken(left)) left"))
        }
    }
}

// MARK: - Listening

/// Hearing the call, and stepping in at any moment.
private struct AssistantLineBar: View {
    @Environment(AppModel.self) private var model
    let job: AssistantJob
    @State private var taps = 0

    var body: some View {
        let assistant = model.assistant, calls = model.calls
        let here = calls.active?.listensTo == job.id, elsewhere = assistant.isElsewhere(job.id)
        let later = assistant.paused == job.id && !here && !elsewhere, on = here || elsewhere || later
        let ringsHere = calls.active?.handsOver == job.id
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                if on || !job.listen.isEmpty {
                    Button {
                        taps += 1
                        if on { assistant.stopListening() } else { assistant.listen(job) }
                    } label: {
                        label(on ? "Listening" : "Listen", on ? "waveform" : "ear")
                            .symbolEffect(.variableColor.iterative, options: .repeat(.continuous), isActive: on && !later)
                            .foregroundStyle(on ? .blue : Color(.label))
                    }
                    .buttonStyle(.glass)
                    .disabled(elsewhere || !on && calls.active != nil)
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
                if here {
                    Button { calls.setSpeaker(!calls.speakerOn) } label: {
                        Label("Speaker", systemImage: calls.speakerOn ? "speaker.wave.2.fill" : "speaker.fill")
                            .labelStyle(.iconOnly)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(calls.speakerOn ? .blue : Color(.label))
                    }
                    .buttonStyle(.glass)
                    .buttonSizing(.fitted)
                    .accessibilityAddTraits(calls.speakerOn ? .isSelected : [])
                }
                if job.line == .connected || job.line == .reconnecting, job.handover == nil || job.handover?.byCallee == true {
                    Button {
                        taps += 1
                        assistant.takeOver(job.id)
                    } label: {
                        label("Speak Now", "mic.fill").foregroundStyle(Color(.systemBackground))
                    }
                    .buttonStyle(.glassProminent)
                    .tint(Color(.label))
                    .disabled(assistant.isWaiting(.takeOver(job.id)) || assistant.stepsIn == job.id || elsewhere || calls.active != nil && !here && !ringsHere)
                    .accessibilityHint("The assistant falls silent, and they hear you.")
                }
            }
            .buttonBorderShape(.capsule)
            .buttonSizing(.flexible)
            .controlSize(.large)
            if on {
                Text(here ? "You hear both sides. They can't hear you." : later ? "You'll hear the next call." : "Another device is listening. Speak from there.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .sensoryFeedback(.impact(weight: .medium), trigger: taps)
        .animation(Motion.respond, value: on)
        .disabled(!assistant.isReachable)
    }

    private func label(_ title: LocalizedStringKey, _ symbol: String) -> some View {
        Label(title, systemImage: symbol)
            .labelStyle(.titleAndIcon)
            .font(.subheadline.weight(.semibold))
            .lineLimit(1)
    }
}

// MARK: - Hand-over

/// The owner's phone rings, or they are on the line in place of the assistant.
private struct AssistantHandoverCard: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let job: AssistantJob
    let handover: AssistantJob.Handover
    let openKeypad: () -> Void
    /// The owner has just come on the line. The callee does not know it before they say something.
    @State private var begins = false

    var body: some View {
        let talking = handover.state == .talking, returning = handover.state == .returning
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: talking ? "person.fill" : returning ? "person.wave.2.fill" : "phone.badge.waveform.fill")
                    .foregroundStyle(talking ? .blue : .green)
                    .symbolEffect(.variableColor.iterative, options: .repeat(.continuous), isActive: !talking)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(talking ? "You're on the Line" : returning ? "Giving the Call Back…" : "Putting You Through…")
                        .font(.subheadline.weight(.semibold))
                    Text(talking && begins ? "They're waiting. Speak first." : talking ? "Hanging up ends the call." : returning ? "They can't hear you any more." : handover.byCallee ? job.listening && !model.assistant.isElsewhere(job.id) ? "They want to talk with you. Tap Speak Now." : job.listening ? "They want to talk with you. Speak from the device that is listening." : "They want to talk with you. Answer the call on your phone." : "The assistant asks them to wait.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                if handover.state == .ringing {
                    Button("Cancel") { model.assistant.giveBack(job.id) }
                        .buttonStyle(.bordered)
                        .buttonBorderShape(.capsule)
                }
            }
            .accessibilityElement(children: .contain)
            if !handover.cue.isEmpty, !returning {
                // Long lines scroll: the callee's words above must stay in sight.
                ViewThatFits(in: .vertical) {
                    cue
                    ScrollView { cue }
                        .id(handover.cue) // each one begins at its first line
                }
                .frame(maxHeight: dynamicTypeSize.isAccessibilitySize ? 440 : 280)
                .fixedSize(horizontal: false, vertical: true)
                .animation(Motion.settle, value: handover.cue)
            }
            if talking {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { controls }
                    HStack(spacing: 8) { controls }.labelStyle(.iconOnly)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .buttonSizing(.flexible)
                .controlSize(.large)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
            }
        }
        .padding(16)
        .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 26))
        .disabled(!model.assistant.isReachable)
        .task(id: talking) {
            begins = talking
            guard talking else { return }
            try? await Task.sleep(for: .seconds(12))
            begins = false
        }
        .onChange(of: model.assistant.transcripts[job.id].lines.last { $0.side == .owner }?.id) { begins = false }
    }

    /// What to say next, large enough to be read out with the phone on the table.
    private var cue: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(handover.state == .ringing ? "Say This First" : "You Could Say")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.blue)
            ForEach(handover.cue, id: \.self) { line in
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: line.say)
                        .font(.title3.weight(.semibold))
                    if !line.read.isEmpty {
                        Text(verbatim: line.read)
                            .font(.subheadline)
                    }
                    if !line.means.isEmpty {
                        Text(verbatim: line.means)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentTransition(.opacity)
    }

    @ViewBuilder private var controls: some View {
        let calls = model.calls
        if calls.active != nil { // it could also be on another device
            Button("Mute", systemImage: calls.muted ? "mic.slash.fill" : "mic.slash") { calls.setMuted(!calls.muted) }
                .tint(calls.muted ? .red : Color(.label))
                .accessibilityAddTraits(calls.muted ? .isSelected : [])
            Button("Speaker", systemImage: "speaker.wave.2.fill") { calls.setSpeaker(!calls.speakerOn) }
                .tint(calls.speakerOn ? .blue : Color(.label))
                .accessibilityAddTraits(calls.speakerOn ? .isSelected : [])
        }
        Button("Keypad", systemImage: "circle.grid.3x3.fill", action: openKeypad)
            .tint(Color(.label))
        Button("Give Back", systemImage: "person.wave.2.fill") { model.assistant.giveBack(job.id) }
            .tint(Color(.label))
            .disabled(model.assistant.isWaiting(.giveBack(job.id)))
            .accessibilityHint("The assistant goes on with the call.")
    }
}

// MARK: - Input

/// The field at the bottom and what to do with the text in it. The buttons say
/// where the text goes, so that a question arriving while the owner types
/// doesn't silently turn a remark into the answer.
private struct AssistantCallInput: View {
    @Environment(AppModel.self) private var model
    let job: AssistantJob
    let openKeypad: () -> Void
    @State private var draft = ""
    /// What was sent last. It stays in the field until the assistant has it.
    @State private var sending: (request: AssistantModel.Request, text: String)?
    @State private var sent = 0

    var body: some View {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        GlassEffectContainer(spacing: 8) {
            VStack(spacing: 8) {
                TextField(job.question == nil ? "Tell the assistant…" : "Another answer…", text: $draft, axis: .vertical)
                    .lineLimit(1...5)
                    .padding(.vertical, 11)
                    .padding(.horizontal, 16)
                    .frame(minHeight: Theme.navRow)
                    .glassEffect(.regular.interactive(), in: .rect(cornerRadius: Theme.navRow / 2))
                    .assistantTextLimit($draft)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { buttons(text) }
                    // Large text: the row must not take the lines' room.
                    if text.isEmpty { HStack(spacing: 8) { buttons(text, iconOnly: true) } }
                    VStack(spacing: 8) { buttons(text) }
                }
            }
        }
        .animation(Motion.respond, value: text.isEmpty)
        .sensoryFeedback(.impact(weight: .light), trigger: sent)
        .onChange(of: isSending) { _, now in
            guard !now, let sending else { return }
            if model.assistant.failure == nil, text == sending.text { draft = "" }
            self.sending = nil
        }
        .disabled(!model.assistant.isReachable)
    }

    @ViewBuilder private func buttons(_ text: String, iconOnly: Bool = false) -> some View {
        let assistant = model.assistant
        if text.isEmpty, job.line == .waiting {
            EmptyView() // no call is up
        } else if text.isEmpty {
            action("Keypad", "circle.grid.3x3.fill", iconOnly: iconOnly, perform: openKeypad)
            action("Say Goodbye", "hand.wave.fill", iconOnly: iconOnly) { assistant.sayGoodbye(job.id) }
        } else {
            Group {
                if job.line != .waiting {
                    action("Say on the Phone", "quote.bubble.fill") { send(text) { assistant.say(job.id, text) } }
                }
                if let question = job.question {
                    action("Answer", "arrow.up", prominent: true) { send(text) { assistant.reply(job.id, question: question.id, text) } }
                } else {
                    action("Tell Assistant", "arrow.up", prominent: true) { send(text) { assistant.steer(job.id, text) } }
                }
            }
            .disabled(isSending)
        }
    }

    private var isSending: Bool { sending.map { model.assistant.isWaiting($0.request) } ?? false }

    private func send(_ text: String, _ what: () -> AssistantModel.Request) {
        sent += 1
        sending = (what(), text)
    }

    @ViewBuilder private func action(_ title: LocalizedStringKey, _ symbol: String, prominent: Bool = false, iconOnly: Bool = false, perform: @escaping () -> Void) -> some View {
        let button = Button(action: perform) {
            Group {
                if iconOnly {
                    Label(title, systemImage: symbol).labelStyle(.iconOnly)
                } else {
                    Label(title, systemImage: symbol).labelStyle(.titleAndIcon)
                }
            }
            .font(.subheadline.weight(.semibold))
            .lineLimit(1)
            .foregroundStyle(prominent ? Color(.systemBackground) : Color(.label))
        }
        .buttonBorderShape(.capsule)
        .buttonSizing(.flexible)
        .controlSize(.large)
        if prominent {
            button.buttonStyle(.glassProminent).tint(Color(.label))
        } else {
            button.buttonStyle(.glass)
        }
    }
}

/// The dial pad for phone menus the assistant doesn't get through by itself.
private struct AssistantKeypadSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let job: String
    @State private var digits = ""

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                Text(verbatim: digits.isEmpty ? " " : digits)
                    .font(.system(size: 34))
                    .tracking(3)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .contentTransition(.numericText())
                    .accessibilityHidden(digits.isEmpty)
                DialPad(scale: 0.9) { d in
                    withAnimation(Motion.respond) { digits += d }
                    model.assistant.press(job, d)
                }
            }
            .padding(.horizontal, Theme.margin)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .sensoryFeedback(.selection, trigger: digits)
            .navigationTitle("Keypad")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(role: .close) { dismiss() } }
            }
        }
        .presentationDetents([.height(520)])
        // The call may end while the pad is up.
        .onChange(of: model.assistant.state.live?.id) { _, live in
            if live != job { dismiss() }
        }
    }
}
