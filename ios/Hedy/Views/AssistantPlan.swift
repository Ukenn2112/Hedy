import HedyKit
import SwiftUI

/// The plan of a prepared call: whom it goes to, what the assistant still wants
/// to know, what it may say. The owner checks it here and places the call.
struct AssistantPlanView: View {
    @Environment(AppModel.self) private var model
    let job: AssistantJob
    @State private var draft = AssistantPlanDraft()

    var body: some View {
        if let brief = job.brief {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: brief.callee.isEmpty ? job.request : brief.callee)
                            .font(.title2.weight(.semibold))
                            .accessibilityAddTraits(.isHeader)
                        if !brief.objective.isEmpty { Text(verbatim: brief.objective) }
                    }
                    .padding(.vertical, 4)
                    AssistantNumberRow(job: job, brief: brief)
                }

                AssistantQuestionsSection(questions: brief.ownerQuestions, answers: $draft.answers)
                AssistantConsentSection(consent: job.consent, allowed: $draft.allowed)

                if !brief.opening.isEmpty {
                    Section("Might Begin Like This") { Text(verbatim: "“\(brief.opening)”").textSelection(.enabled) }
                }
                points("To Find Out", brief.ask)
                points("May Be Told", brief.facts)
                points("Only After Asking You", brief.limits)
                more(brief)

                AssistantChangeSection(note: $draft.note)
            }
            .assistantList()
            .safeAreaBar(edge: .bottom) { AssistantPlanBar(job: job, brief: brief, draft: $draft) }
        }
    }

    // MARK: Plan

    @ViewBuilder private func points(_ title: LocalizedStringKey, _ items: [String]) -> some View {
        if !items.isEmpty {
            Section(title) { BulletList(items: items).padding(.vertical, 4) }
        }
    }

    /// What is worth a look but not needed to decide.
    @ViewBuilder private func more(_ brief: AssistantJob.Brief) -> some View {
        if !brief.likelyQuestions.isEmpty || !brief.background.isEmpty {
            Section {
                if !brief.likelyQuestions.isEmpty {
                    DisclosureGroup("If They Ask") {
                        ForEach(brief.likelyQuestions, id: \.question) { q in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: q.question)
                                Group {
                                    if q.answer.isEmpty { Text("Will ask you") } else { Text(verbatim: q.answer) }
                                }
                                .foregroundStyle(.secondary)
                            }
                            .font(.subheadline)
                            .accessibilityElement(children: .combine)
                        }
                    }
                }
                if !brief.background.isEmpty {
                    DisclosureGroup("Background") { BulletList(items: brief.background).font(.subheadline) }
                }
            }
        }
    }
}

// MARK: - Questions

/// What the assistant still wants to know before the call.
struct AssistantQuestionsSection: View {
    let questions: [AssistantJob.Brief.OwnerQuestion]
    @Binding var answers: [String: String]

    var body: some View {
        if !questions.isEmpty {
            Section("Questions for You") {
                ForEach(questions, id: \.question) { q in
                    OwnerQuestionRow(question: q, answer: Binding(get: { answers[q.question] ?? "" }, set: { answers[q.question] = $0 }))
                }
            }
        }
    }
}

/// A question of the assistant before the call: suggestions to tap, or an
/// answer in the owner's own words.
private struct OwnerQuestionRow: View {
    let question: AssistantJob.Brief.OwnerQuestion
    @Binding var answer: String

    private var picked: String? { question.suggestions.first { $0 == answer } }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: question.question).font(.body.weight(.semibold))
                if question.required {
                    TightLabel(systemImage: "exclamationmark.circle.fill") { Text("Required") }
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.orange)
                }
                if !question.why.isEmpty {
                    Text(verbatim: question.why)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            // Above a growing text field the list proposes too little height, and the question is cut off.
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
            if !question.suggestions.isEmpty {
                FlowLayout(spacing: 8) {
                    ForEach(question.suggestions, id: \.self) { s in
                        SuggestionChip(text: s, isOn: picked == s) { answer = picked == s ? "" : s }
                    }
                }
            }
            TextField(question.suggestions.isEmpty ? "Your answer" : "Another answer",
                      text: Binding(get: { picked == nil ? answer : "" }, set: { new in
                          // Clearing the field must not take back a tapped suggestion.
                          if picked == nil || !new.isEmpty { answer = new }
                      }), axis: .vertical)
                .assistantTextLimit($answer)
                .accessibilityLabel(Text(verbatim: question.question))
        }
        .padding(.vertical, 6)
        .sensoryFeedback(.selection, trigger: picked)
    }
}

/// A suggested answer; filled with ink when chosen.
private struct SuggestionChip: View {
    let text: String
    let isOn: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(verbatim: text)
                .font(.subheadline.weight(.medium))
                .multilineTextAlignment(.leading)
                .foregroundStyle(isOn ? Color(.systemBackground) : Color(.label))
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(minHeight: 40)
                .background(isOn ? Color(.label) : Color(.tertiarySystemFill), in: .rect(cornerRadius: 20))
                .contentShape(.rect(cornerRadius: 20))
        }
        .buttonStyle(.borderless)
        .animation(Motion.respond, value: isOn)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

/// Lays its views out in rows, starting a new one where the width ends.
struct FlowLayout: Layout {
    let spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) -> CGSize {
        let frames = frames(subviews, width: proposal.width ?? .infinity)
        return CGSize(width: proposal.width ?? frames.map(\.maxX).max() ?? 0, height: frames.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) {
        for (view, frame) in zip(subviews, frames(subviews, width: bounds.width)) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: ProposedViewSize(frame.size))
        }
    }

    private func frames(_ subviews: Subviews, width: CGFloat) -> [CGRect] {
        var out: [CGRect] = [], x: CGFloat = 0, y: CGFloat = 0, height: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(ProposedViewSize(width: width, height: nil))
            if x > 0, x + size.width > width {
                x = 0
                y += height + spacing
                height = 0
            }
            out.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            x += size.width + spacing
            height = max(height, size.height)
        }
        return out
    }
}
