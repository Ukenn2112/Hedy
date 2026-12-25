import HedyKit
import SwiftUI

/// The Assistant tab: a field for what the next call is for, the calls being
/// prepared or made, then the earlier ones with what came of them.
struct AssistantView: View {
    enum Route: Hashable { case job(String), profile }

    @Environment(AppModel.self) private var model
    @State private var path: [Route] = []
    @State private var request = ""
    /// The call just asked for, until the assistant has taken it.
    @State private var asked: String?

    var body: some View {
        let assistant = model.assistant
        let rows = assistant.state.rows ?? []
        let current = rows.filter { $0.phase != .done && $0.phase != .failed }
        let earlier = rows.filter { $0.phase == .done || $0.phase == .failed }
        NavigationStack(path: $path) {
            List {
                Section {
                    OwnWordsField(prompt: "What is the call for?", text: $request, isSending: isSending) { asked = assistant.prepare($0) }
                } footer: {
                    Text("Say it in your own words. The assistant finds the number and asks for what is missing. It calls only after you confirm.")
                }

                ForEach(assistant.state.changes) { AssistantChangesSection(changes: $0) }

                if !current.isEmpty {
                    Section("Now") { list(current) }
                }
                if !earlier.isEmpty {
                    Section("Earlier Calls") { list(earlier) }
                }
            }
            .assistantList()
            .animation(Motion.settle, value: rows)
            .animation(Motion.settle, value: assistant.state.changes)
            .navigationTitle("Assistant")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("About Me", systemImage: "person.crop.circle") { path.append(.profile) }
                }
            }
            .navigationDestination(for: Route.self) { route in
                switch route {
                case .job(let id): AssistantJobView(id: id).id(id)
                case .profile: AssistantProfileView()
                }
            }
            .onChange(of: model.openJob, initial: true) { _, job in
                guard let job else { return }
                if path != [.job(job)] { path = [.job(job)] }
                model.openJob = nil
            }
            // The request stays in the field until the assistant has it.
            .onChange(of: taken) { _, taken in
                guard taken, let job = asked else { return }
                asked = nil
                request = ""
                path = [.job(job)]
            }
        }
    }

    private var isSending: Bool { asked.map { model.assistant.isWaiting(.prepare($0)) } ?? false }
    private var taken: Bool { asked.map { model.assistant.state.jobs[$0] != nil } ?? false }

    private func list(_ rows: [AssistantJob.Row]) -> some View {
        ForEach(rows) { row in
            NavigationLink(value: Route.job(row.id)) { AssistantCallRow(row: row) }
                .swipeActions {
                    // A call in progress has to be ended first.
                    if row.phase != .calling, row.phase != .summing {
                        Button("Delete", systemImage: "trash", role: .destructive) {
                            withAnimation(Motion.settle) { model.assistant.delete(row.id) }
                        }
                    }
                }
        }
    }
}

/// Who was called, what came of it and when.
private struct AssistantCallRow: View {
    let row: AssistantJob.Row

    var body: some View {
        let label = row.label
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(verbatim: row.title)
                    .font(.body.weight(.semibold))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(PhoneFormat.date(row.at))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .layoutPriority(1)
            }
            HStack(spacing: 6) {
                Image(systemName: label.symbol)
                    .foregroundStyle(label.color)
                    .symbolEffect(.pulse, isActive: row.phase == .calling || row.phase == .planning)
                    .accessibilityHidden(true)
                Text(label.title)
                if row.rehearsal { RehearsalTag() }
            }
            .font(.subheadline)
            .contentTransition(.opacity)
            if !details.isEmpty {
                Text(verbatim: details)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    /// The summary; without one, what the call is for unless that is the title.
    private var details: String {
        if !row.summary.isEmpty { return row.summary }
        return row.callee.isEmpty ? "" : row.request
    }
}

/// Marks a call to the simulated callee.
struct RehearsalTag: View {
    var body: some View {
        Text("Rehearsal")
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Color(.tertiarySystemFill), in: .capsule)
            .lineLimit(1)
    }
}
