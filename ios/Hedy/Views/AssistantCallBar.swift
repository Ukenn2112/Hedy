import HedyKit
import SwiftUI

/// Shown above the tab bar while the assistant is on the phone: with whom, how
/// long, and whether it needs an answer. Tapping it opens the call.
struct AssistantCallBar: View {
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement
    let job: AssistantJob
    let open: () -> Void

    var body: some View {
        let inline = placement == .inline
        let asks = job.question != nil
        Button(action: open) {
            HStack(spacing: 10) {
                Image(systemName: asks ? "questionmark.bubble.fill" : "person.wave.2.fill")
                    .font(.system(size: 17))
                    .foregroundStyle(asks ? .orange : .green)
                    .contentTransition(.symbolEffect(.replace))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 0) {
                    Text(verbatim: job.brief?.callee ?? job.request)
                        .font(.subheadline.weight(.semibold))
                    if !inline { status(asks).font(.caption) }
                }
                .lineLimit(1)
                if inline { status(asks).font(.subheadline) }
                Spacer(minLength: 0)
                Image(systemName: "chevron.forward")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .animation(Motion.settle, value: asks)
            .frame(maxHeight: .infinity)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 16)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func status(_ asks: Bool) -> some View {
        if asks {
            Text("Needs Your Answer")
                .fontWeight(.semibold)
                .foregroundStyle(.orange)
                .transition(.blurReplace)
        } else {
            AssistantLineStatus(job: job)
                .foregroundStyle(.secondary)
                .transition(.blurReplace)
        }
    }
}

extension View {
    /// Haptics and VoiceOver announcements for the assistant's call, on
    /// whichever screen the owner is.
    func assistantSignals() -> some View { modifier(AssistantSignals()) }
}

private struct AssistantSignals: ViewModifier {
    @Environment(AppModel.self) private var model

    private struct Asked: Equatable {
        var job: String
        var question: AssistantJob.Question
    }

    private var asked: Asked? {
        guard let job = model.assistant.state.live, let question = job.question else { return nil }
        return Asked(job: job.id, question: question)
    }

    /// The callee asks for the owner, who only listens so far.
    private var isWanted: Bool {
        guard let job = model.assistant.state.live, let handover = job.handover else { return false }
        return handover.state == .ringing && handover.byCallee && model.calls.active?.listensTo == job.id
    }

    func body(content: Content) -> some View {
        let asked = asked, live = model.assistant.state.live?.id, isWanted = isWanted
        content
            .sensoryFeedback(.warning, trigger: isWanted) { _, now in now }
            .onChange(of: isWanted) { if isWanted { announce(String(localized: "They want to talk with you. Tap Speak Now.")) } }
            .sensoryFeedback(.warning, trigger: asked) { _, now in now != nil }
            .sensoryFeedback(.success, trigger: live) { was, now in was != nil && now == nil }
            .onChange(of: asked) { if let asked { announce(String(localized: "Your answer is needed: \(asked.question.question)")) } }
            .onChange(of: live) { if live == nil { announce(String(localized: "The call ended")) } }
            .onChange(of: model.assistant.failure) { _, failure in
                if let failure { announce(failure) }
            }
    }

    private func announce(_ text: String) {
        var text = AttributedString(text)
        text.accessibilitySpeechAnnouncementPriority = .high
        AccessibilityNotification.Announcement(text).post()
    }
}
