import HedyKit
import SwiftUI

/// One call of the assistant, from the preparation to the summary: the screen
/// follows the phase the call is in.
struct AssistantJobView: View {
    @Environment(AppModel.self) private var model
    let id: String

    var body: some View {
        let job = model.assistant.state.jobs[id]
        ZStack {
            switch job?.phase {
            case .planning: if let job { AssistantPlanningView(job: job).transition(.blurReplace) }
            case .failed: if let job { AssistantFailedView(job: job).transition(.blurReplace) }
            case .ready: if let job { AssistantPlanView(job: job).transition(.blurReplace) }
            case .calling: if let job { AssistantCallView(job: job).transition(.blurReplace) }
            case .summing, .done: if let job { AssistantResultView(job: job).transition(.blurReplace) }
            case nil:
                ZStack {
                    if isGone { ContentUnavailableView("This Call Was Deleted", systemImage: "trash") } else { ProgressView() }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .safeAreaInset(edge: .top) { AssistantNotice() }
            }
        }
        .animation(Motion.settle, value: job?.phase)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        // Again after each connection: a sync only brings the call in progress.
        .task(id: model.assistant.syncs) { model.assistant.open(id) }
        .onAppear { model.assistant.shownJob = id }
        .onDisappear { if model.assistant.shownJob == id { model.assistant.shownJob = nil } }
    }

    /// The assistant has no such call (any more), e.g. for an old notification.
    private var isGone: Bool {
        guard let rows = model.assistant.state.rows else { return false }
        return !rows.contains { $0.id == id } && !model.assistant.isWaiting(.prepare(id))
    }
}

// MARK: - Preparing

/// While the assistant works out the plan.
struct AssistantPlanningView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let job: AssistantJob

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                Image(systemName: "person.wave.2.fill")
                    .font(.system(size: 52))
                    .symbolEffect(.variableColor.iterative, options: .repeat(.continuous))
                    .accessibilityHidden(true)
                    .entrance(0)
                Text("Preparing the Call…")
                    .font(.title2.weight(.semibold))
                    .padding(.top, 20)
                    .entrance(1)
                Text("The assistant looks up the number and works out what to say and ask. You can leave this screen meanwhile.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.top, 8)
                    .entrance(2)
                Text(verbatim: job.request)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                    .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 20))
                    .padding(.top, 28)
                    .entrance(3)
            }
            .multilineTextAlignment(.center)
            .padding(.horizontal, Theme.margin)
            .padding(.top, 60)
        }
        .scrollBounceBehavior(.basedOnSize)
        .safeAreaBar(edge: .top) { AssistantNotice() }
        .safeAreaBar(edge: .bottom) {
            Button("Cancel", role: .cancel) {
                model.assistant.delete(job.id)
                dismiss()
            }
            .secondaryActionStyle()
            .padding(.horizontal, Theme.margin)
            .padding(.vertical, 8)
        }
    }
}

/// The preparation failed: why, and another try with anything to add.
struct AssistantFailedView: View {
    @Environment(AppModel.self) private var model
    let job: AssistantJob
    @State private var note = ""

    var body: some View {
        let waiting = model.assistant.isWaiting(.answers(job.id))
        List {
            Section {
                Label {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("The call couldn't be prepared").font(.headline)
                        if !job.error.isEmpty {
                            Text(verbatim: job.error)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
            }
            Section("Your Request") { Text(verbatim: job.request) }
            Section("Anything to Add?") {
                TextField("In your own words", text: $note, axis: .vertical)
                    .lineLimit(2...10)
                    .assistantTextLimit($note)
            }
        }
        .assistantList()
        .safeAreaBar(edge: .bottom) {
            Button { model.assistant.answer(job.id, [], note: note.trimmingCharacters(in: .whitespacesAndNewlines)) } label: {
                Text("Try Again").primaryActionLabel()
            }
            .primaryActionStyle()
            .disabled(waiting || !model.assistant.isReachable)
            .padding(.horizontal, Theme.margin)
            .padding(.vertical, 8)
        }
    }
}
