import HedyKit
import SwiftUI

// What the owner checks, changes and confirms before a call is placed, the same
// for a prepared call and for one that is made again.

/// What the owner has entered about a plan and not sent yet.
struct AssistantPlanDraft {
    /// Answers by question.
    var answers: [String: String] = [:]
    /// Anything to change, in their own words.
    var note = ""
    /// Kept-back items the owner allows for this call. By item, not by label:
    /// a yes holds for the value that was shown.
    var allowed: Set<AssistantJob.Consent> = []

    func answered(_ questions: [AssistantJob.Brief.OwnerQuestion]) -> [(question: String, answer: String)] {
        questions.compactMap { q in
            let a = (answers[q.question] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return a.isEmpty ? nil : (q.question, a)
        }
    }
}

// MARK: - Number

/// The number that will be called, where it comes from, and a way to change it.
struct AssistantNumberRow: View {
    @Environment(AppModel.self) private var model
    let job: AssistantJob
    let brief: AssistantJob.Brief
    @State private var editing = false
    @State private var number = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    if brief.number.isEmpty {
                        Text("No number found")
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(.red)
                        Text("The call can't be placed without one.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        Text(PhoneFormat.formatted(brief.number))
                            .font(.title3.weight(.semibold))
                            .monospacedDigit()
                            .lineLimit(1)
                            .minimumScaleFactor(0.5)
                            .textSelection(.enabled)
                            .accessibilityLabel(Text("Phone Number"))
                            .accessibilityValue(Text(PhoneFormat.formatted(brief.number)))
                        source
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 8)
                Button(brief.number.isEmpty ? "Add Number" : "Edit") {
                    number = brief.number
                    editing = true
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .disabled(!model.assistant.isReachable)
            }
            if !job.warning.isEmpty { CautionLabel(verbatim: job.warning.inAppLanguage) }
            if model.assistant.state.profile?.phoneWorks == false {
                CautionLabel("The assistant's phone line isn't working right now.")
            }
        }
        .padding(.vertical, 4)
        .alert("Phone Number", isPresented: $editing) {
            TextField("Phone Number", text: $number)
                .keyboardType(.phonePad)
            Button("Cancel", role: .cancel) {}
            Button("Save") {
                let n = number.trimmingCharacters(in: .whitespaces)
                if !n.isEmpty, n != brief.number { model.assistant.setNumber(job.id, n) }
            }
        }
    }

    @ViewBuilder private var source: some View {
        switch brief.numberSource {
        case "owner": Text("Given by you")
        case "earlier call": Text("From an earlier call")
        case "": Text("Source unknown")
        default:
            if let url = URL(string: brief.numberSource), let host = url.host(), url.scheme == "https" || url.scheme == "http" {
                Link(destination: url) {
                    HStack(spacing: 4) {
                        Text("From \(host)").underline()
                        Image(systemName: "arrow.up.right").font(.caption2).accessibilityHidden(true)
                    }
                    .multilineTextAlignment(.leading)
                }
                .buttonStyle(.borderless)
            } else {
                Text(verbatim: brief.numberSource)
            }
        }
    }
}

/// Something to know before calling.
struct CautionLabel: View {
    let text: Text
    init(_ text: LocalizedStringKey) { self.text = Text(text) }
    init(verbatim text: String) { self.text = Text(verbatim: text) }

    var body: some View {
        TightLabel(systemImage: "exclamationmark.triangle.fill") { text }
            .font(.footnote.weight(.medium))
            .foregroundStyle(.orange)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Consent

/// Items the assistant keeps back but will probably need: each stays off until
/// the owner allows it for this call.
struct AssistantConsentSection: View {
    let consent: [AssistantJob.Consent]
    @Binding var allowed: Set<AssistantJob.Consent>

    var body: some View {
        if !consent.isEmpty {
            Section {
                ForEach(consent) { item in
                    Toggle(isOn: Binding(get: { allowed.contains(item) }, set: { on in
                        if on { allowed.insert(item) } else { allowed.remove(item) }
                    })) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: item.label)
                            Text(verbatim: item.value)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .tint(.green)
                }
            } header: {
                Text("May They Be Told?")
            } footer: {
                Text("This call will probably need these. If you leave one off, the assistant asks you when it comes up.")
            }
        }
    }
}

// MARK: - Changes to the plan

/// Room for anything the questions don't cover.
struct AssistantChangeSection: View {
    @Binding var note: String

    var body: some View {
        Section("Anything to Change?") {
            TextField("In your own words", text: $note, axis: .vertical)
                .lineLimit(1...10)
                .assistantTextLimit($note)
        }
    }
}

/// The buttons under a plan. With answers or changes that are not in the plan
/// yet the only way on is to update it: a call placed now would not know them.
struct AssistantPlanBar: View {
    @Environment(AppModel.self) private var model
    let job: AssistantJob
    let brief: AssistantJob.Brief
    @Binding var draft: AssistantPlanDraft

    var body: some View {
        let answers = draft.answered(brief.ownerQuestions), note = draft.note.trimmingCharacters(in: .whitespacesAndNewlines)
        let updating = !answers.isEmpty || !note.isEmpty
        let waiting = model.assistant.isWaiting(.answers(job.id))
        VStack(spacing: 10) {
            if updating {
                Button { model.assistant.answer(job.id, answers, note: note) } label: {
                    ZStack {
                        Text("Update Plan").primaryActionLabel().opacity(waiting ? 0 : 1)
                        if waiting { ProgressView() }
                    }
                }
                .primaryActionStyle()
                .disabled(waiting || !model.assistant.isReachable)
                .transition(.blurReplace)
            } else {
                if brief.ownerQuestions.contains(where: \.required) {
                    CautionLabel("A required question has no answer. The call may fail without it.")
                }
                AssistantCallButtons(job: job, brief: brief, allowed: draft.allowed)
                    .transition(.blurReplace)
            }
        }
        // A bar is first offered hardly any height; it must not cut the warning.
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, Theme.margin)
        .padding(.vertical, 8)
        .animation(Motion.respond, value: updating)
        // The items can change with the profile while the plan is open. Each yes
        // was given to the list as it was.
        .onChange(of: job.consent) { draft.allowed = [] }
    }
}

// MARK: - Placing the call

/// Rehearse, and Call with its confirmation: the only place in the app that
/// has the assistant place a call.
struct AssistantCallButtons: View {
    /// What the owner is asked to confirm.
    private struct Order: Equatable {
        var callee: String
        var number: String
        var consent: [AssistantJob.Consent]
        /// The items of `consent` they switched on.
        var allow: [AssistantJob.Consent]
    }

    @Environment(AppModel.self) private var model
    let job: AssistantJob
    let brief: AssistantJob.Brief
    let allowed: Set<AssistantJob.Consent>
    @State private var order: Order?
    @State private var taps = 0

    var body: some View {
        let assistant = model.assistant
        let waiting = assistant.isWaiting(.dial(job.id))
        let blocked = waiting || !assistant.isReachable || assistant.state.live != nil
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { buttons(waiting: waiting, blocked: blocked) }
            VStack(spacing: 10) { buttons(waiting: waiting, blocked: blocked) }
        }
        .sensoryFeedback(.impact(weight: .medium), trigger: taps)
        // The plan changed under the question: the owner has to look again.
        .onChange(of: current) { order = nil }
    }

    @ViewBuilder private func buttons(waiting: Bool, blocked: Bool) -> some View {
        Button(job.phase == .done && job.rehearsal ? "Rehearse Again" : "Rehearse") {
            model.assistant.dial(job.id, number: brief.number, allow: allow, rehearse: true)
        }
        .secondaryActionStyle()
        .disabled(blocked)
        .accessibilityHint("Practises with a simulated callee. No call is placed.")

        Button {
            order = current
        } label: {
            ZStack {
                Label(title, systemImage: "phone.fill")
                    .labelStyle(.titleAndIcon)
                    .lineLimit(1)
                    .opacity(waiting ? 0 : 1)
                if waiting { ProgressView() }
            }
        }
        .buttonStyle(.glassProminent)
        .buttonSizing(.flexible)
        .controlSize(.extraLarge)
        .tint(.green)
        .disabled(blocked || brief.number.isEmpty)
        .confirmationDialog(Text("Call \(order?.callee ?? "")?"), isPresented: confirming, titleVisibility: .visible, presenting: order) { order in
            Button("Call \(PhoneFormat.formatted(order.number))") {
                guard order == current else { return }
                taps += 1
                model.assistant.dial(job.id, number: order.number, allow: order.allow)
            }
            Button("Cancel", role: .cancel) {}
        } message: { order in
            if order.allow.isEmpty {
                Text("The assistant calls \(unbroken(order.number)) now.")
            } else {
                Text("The assistant calls \(unbroken(order.number)) now and may tell them: \(order.allow.map(\.label).formatted(.list(type: .and)))")
            }
        }
    }

    /// The call as it would be placed now.
    private var current: Order {
        Order(callee: brief.callee.isEmpty ? PhoneFormat.formatted(brief.number) : brief.callee, number: brief.number,
              consent: job.consent, allow: allow)
    }

    /// The number for running text: it stays on one line.
    private func unbroken(_ number: String) -> String { PhoneFormat.formatted(number).replacing(" ", with: "\u{A0}") }

    private var title: LocalizedStringKey {
        guard job.phase == .done else { return "Call" }
        return job.rehearsal ? "Call for Real" : "Call Again"
    }

    /// The allowed items that the call still has.
    private var allow: [AssistantJob.Consent] { job.consent.filter(allowed.contains) }

    private var confirming: Binding<Bool> {
        Binding(get: { order != nil }, set: { if !$0 { order = nil } })
    }
}
