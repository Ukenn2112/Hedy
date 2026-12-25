import HedyKit
import SwiftUI

/// The finished call: the result first, then what was agreed and what is left
/// to do; the transcript is folded away. After a rehearsal, or a call that
/// reached nobody, the plan can be changed and the call placed from here.
struct AssistantResultView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let job: AssistantJob
    @State private var draft = AssistantPlanDraft()
    @State private var confirmingDelete = false

    var body: some View {
        let transcript = model.assistant.transcripts[job.id]
        let entries = transcript.entries(notes: job.notes, since: job.since)
        let callable = job.canBePlaced(after: transcript)
        List {
            if job.result?.unconfirmed == true { Section { openLine } }

            Section { header }

            if let outcome = job.outcome {
                points("Agreed", outcome.agreed, symbol: "checkmark")
                points("To Do", outcome.followUps, symbol: "circle")
                points("Answers", outcome.answers)
            }

            ForEach(model.assistant.state.changes) { AssistantChangesSection(changes: $0) }

            if callable, let brief = job.brief {
                Section("Number to Call") { AssistantNumberRow(job: job, brief: brief) }
                AssistantQuestionsSection(questions: brief.ownerQuestions, answers: $draft.answers)
                AssistantConsentSection(consent: job.consent, allowed: $draft.allowed)
                AssistantChangeSection(note: $draft.note)
            }

            Section("Your Request") { Text(verbatim: job.request).textSelection(.enabled) }

            if !entries.isEmpty {
                Section {
                    DisclosureGroup("Transcript") {
                        ForEach(entries) { entry in
                            TranscriptEntry(entry: entry)
                                .listRowSeparator(.hidden)
                                .listRowInsets(EdgeInsets(top: 4, leading: 12, bottom: 4, trailing: 12))
                        }
                    }
                }
            }
        }
        .assistantList()
        .animation(Motion.settle, value: job)
        .animation(Motion.settle, value: model.assistant.state.changes)
        .safeAreaBar(edge: .bottom) {
            if callable, let brief = job.brief {
                AssistantPlanBar(job: job, brief: brief, draft: $draft)
            }
        }
        .toolbar {
            if job.phase == .done {
                ToolbarItem(placement: .topBarTrailing) { menu(callable: callable) }
            }
        }
        .alert("Delete This Call?", isPresented: $confirmingDelete) {
            Button("Delete", role: .destructive) {
                model.assistant.delete(job.id)
                dismiss()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The summary and the transcript will be deleted from the assistant.")
        }
    }

    // MARK: Pieces

    /// Comes before everything else: an open line costs money and is heard.
    private var openLine: some View {
        TightLabel(systemImage: "phone.badge.waveform.fill") {
            VStack(alignment: .leading, spacing: 3) {
                Text("The Line May Still Be Open").font(.headline)
                Text("The phone system didn't confirm the hang-up. Check that the call has really ended.").font(.subheadline)
            }
        }
        .foregroundStyle(.red)
        .accessibilityElement(children: .combine)
    }

    /// Who, what came of it, when, and the summary.
    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: AssistantJob.Row(job).title)
                    .font(.title2.weight(.semibold))
                    .lineLimit(3)
                    .accessibilityAddTraits(.isHeader)
                HStack(spacing: 6) {
                    status
                    if job.rehearsal { RehearsalTag() }
                }
                .font(.subheadline.weight(.semibold))
                Text(verbatim: facts)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if let summary = job.outcome?.summary, !summary.isEmpty {
                Text(verbatim: summary).textSelection(.enabled)
            }
            if let details = job.result.flatMap({ AssistantEnding.details($0.reason) }), job.outcome == nil {
                Text(verbatim: details)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            if !job.error.isEmpty { CautionLabel(verbatim: job.error.inAppLanguage) }
        }
        .padding(.vertical, 4)
    }

    /// What came of it; for a call without a summary why it ended.
    @ViewBuilder private var status: some View {
        if job.phase == .summing {
            HStack(spacing: 8) {
                ProgressView()
                Text("Summing Up…").foregroundStyle(.secondary)
            }
        } else if let label = job.outcome?.status?.label {
            TightLabel(systemImage: label.symbol) { Text(label.title) }.foregroundStyle(label.color)
        } else {
            TightLabel(systemImage: "phone.down.fill") { Text(AssistantEnding(reason: job.result?.reason ?? "").text) }.foregroundStyle(.secondary)
        }
    }

    /// "03 0000 0000 · 20 Dec 18:02 · 2 min 14 s"
    private var facts: String {
        var parts: [String] = []
        if !job.rehearsal, let number = job.brief?.number, !number.isEmpty { parts.append(PhoneFormat.formatted(number)) }
        parts.append((job.since ?? job.at).formatted(.dateTime.month().day().hour().minute()))
        if let seconds = job.result?.seconds, seconds >= 1 { parts.append(RecordingTime.spoken(seconds)) }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private func points(_ title: LocalizedStringKey, _ items: [String], symbol: String = "circle.fill") -> some View {
        if !items.isEmpty {
            Section(title) { BulletList(items: items, symbol: symbol).padding(.vertical, 4) }
        }
    }

    private func menu(callable: Bool) -> some View {
        Menu("More", systemImage: "ellipsis") {
            if !callable {
                Button("Prepare Again", systemImage: "arrow.clockwise") { model.openJob = model.assistant.prepare(job.request) }
                    .disabled(!model.assistant.isReachable)
            }
            Button("Delete", systemImage: "trash", role: .destructive) { confirmingDelete = true }
        }
    }
}
