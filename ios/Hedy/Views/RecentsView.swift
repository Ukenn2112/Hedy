import HedyKit
import SwiftUI

struct RecentsView: View {
    enum Filter: Hashable { case all, missed, recorded }

    @Environment(AppModel.self) private var model
    @State private var filter = Filter.all
    @State private var path: [RecentGroup] = []
    /// Calls whose deletion also deletes recordings, waiting for confirmation.
    @State private var pendingDelete: Set<UUID>?
    @State private var confirmingClear = false

    /// Recents rows that have a recording.
    private var recorded: Set<UUID> { Set(model.recordings.all.compactMap(\.recentID)) }

    /// Consecutive calls with the same number and the same missed state fold
    /// into one row, as in the Phone app. Calls without a number stay apart:
    /// nothing says that they are from the same person.
    private func groups(recorded: Set<UUID>) -> [RecentGroup] {
        let items = switch filter {
        case .all: model.recents
        case .missed: model.recents.filter { $0.outcome == .missed }
        case .recorded: model.recents.filter { recorded.contains($0.id) }
        }
        var out: [RecentGroup] = []
        for call in items {
            if let last = out.last, last.latest.peer.peerKey == call.peer.peerKey, PeerID(call.peer) != .withheld,
               (last.latest.outcome == .missed) == (call.outcome == .missed) {
                out[out.count - 1].calls.append(call)
            } else {
                out.append(RecentGroup(calls: [call]))
            }
        }
        return out
    }

    var body: some View {
        let recorded = recorded
        let groups = groups(recorded: recorded)
        NavigationStack(path: $path) {
            List {
                ForEach(groups) { group in
                    RecentRow(group: group, hasRecording: group.calls.contains { recorded.contains($0.id) }) {
                        path.append(group)
                    }
                    .listRowInsets(EdgeInsets(top: 0, leading: Theme.margin, bottom: 0, trailing: Theme.margin))
                    .listRowSeparator(group.id == groups.first?.id ? .hidden : .automatic, edges: .top)
                    .contextMenu {
                        if group.latest.peer.isPhoneNumber {
                            Button("Call", systemImage: "phone") { model.dial(group.latest.peer) }
                            Button("Send Message", systemImage: "message") { model.openThread = group.latest.peer }
                            Button("Copy Number", systemImage: "doc.on.doc") { UIPasteboard.general.string = group.latest.peer }
                            Divider()
                        }
                        Button("Delete", systemImage: "trash", role: .destructive) {
                            withAnimation(Motion.settle) { delete(group.ids) }
                        }
                    }
                }
                .onDelete { offsets in
                    delete(offsets.reduce(into: Set<UUID>()) { $0.formUnion(groups[$1].ids) })
                }
            }
            .listStyle(.plain)
            // Switching the filter moves, inserts and removes rows rather than cutting.
            .animation(Motion.settle, value: filter)
            .overlay {
                if groups.isEmpty {
                    Group {
                        switch filter {
                        case .all: ContentUnavailableView("No Recent Calls", systemImage: "phone")
                        case .missed: ContentUnavailableView("No Missed Calls", systemImage: "phone.arrow.down.left")
                        case .recorded: ContentUnavailableView("No Recordings", systemImage: "waveform")
                        }
                    }
                    .transition(.blurReplace)
                }
            }
            .animation(Motion.settle, value: groups.isEmpty)
            .navigationTitle("Recents")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: RecentGroup.self) { CallDetailView(group: $0) }
            .alert("Delete Call Record and Recording?", isPresented: confirmingDelete, presenting: pendingDelete) { ids in
                Button("Delete", role: .destructive) {
                    withAnimation(Motion.settle) { model.deleteCallRecords(ids) }
                }
                Button("Cancel", role: .cancel) {}
            }
            .onChange(of: model.openRecent, initial: true) { _, n in
                if let n, groups.indices.contains(n) { path = [groups[n]] }
                model.openRecent = nil
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if !model.recents.isEmpty { EditButton() }
                }
                ToolbarItem(placement: .topBarTrailing) { filterMenu }
            }
        }
    }

    /// An alert rather than a confirmation dialog: a dialog anchored to a
    /// swiped row is dismissed with the swipe, and one anchored to the list
    /// points at the navigation bar.
    private var confirmingDelete: Binding<Bool> {
        Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } })
    }

    private var filterMenu: some View {
        Menu {
            Picker("Filter", selection: $filter) {
                Label("All", systemImage: "phone").tag(Filter.all)
                Label("Missed", systemImage: "phone.arrow.down.left").tag(Filter.missed)
                Label("Recorded", systemImage: "waveform").tag(Filter.recorded)
            }
            .pickerStyle(.inline)
            Section {
                Button("Clear All", systemImage: "trash", role: .destructive) { confirmingClear = true }
                    .disabled(model.recents.isEmpty)
            }
        } label: {
            Label("Filter", systemImage: filter == .all ? "line.3.horizontal.decrease" : "line.3.horizontal.decrease.circle.fill")
                .contentTransition(.symbolEffect(.replace))
        }
        .accessibilityValue(filter == .all ? Text("All") : filter == .missed ? Text("Missed") : Text("Recorded"))
        .confirmationDialog("Clear All Recents?", isPresented: $confirmingClear, titleVisibility: .visible) {
            Button("Clear All", role: .destructive) {
                withAnimation(Motion.settle) { model.clearCallRecords() }
            }
        } message: {
            if model.hasRecordings(Set(model.recents.map(\.id))) {
                Text("Recordings of these calls will also be deleted.")
            }
        }
    }

    /// Rows without recordings go at once; recordings are only deleted after a confirmation.
    private func delete(_ ids: Set<UUID>) {
        if model.hasRecordings(ids) {
            pendingDelete = ids
        } else {
            model.deleteRecents(ids)
        }
    }
}

struct RecentGroup: Identifiable, Hashable {
    var calls: [RecentCall]
    var latest: RecentCall { calls[0] }
    var ids: Set<UUID> { Set(calls.map(\.id)) }
    var id: UUID { latest.id }
}

extension AppModel {
    /// Recordings linked to these Recents rows. A recording is reached only
    /// through its row, so deleting the row deletes its recording too.
    func recordingIDs(forRecents ids: Set<UUID>) -> [UUID] {
        recordings.all.filter { $0.recentID.map(ids.contains) ?? false }.map(\.id)
    }

    func hasRecordings(_ ids: Set<UUID>) -> Bool {
        recordings.all.contains { $0.recentID.map(ids.contains) ?? false }
    }

    /// Deletes the calls and their recordings.
    func deleteCallRecords(_ ids: Set<UUID>) {
        for id in recordingIDs(forRecents: ids) { recordings.delete(id) }
        deleteRecents(ids)
    }

    /// Clears Recents and the recordings of the cleared calls.
    func clearCallRecords() {
        for id in recordingIDs(forRecents: Set(recents.map(\.id))) { recordings.delete(id) }
        clearRecents()
    }
}

private struct RecentRow: View {
    @Environment(AppModel.self) private var model
    let group: RecentGroup
    let hasRecording: Bool
    let open: () -> Void
    @State private var waved = false
    private var call: RecentCall { group.latest }

    /// Like the Phone app: the number's label, or the app that carried the call;
    /// the outcome when it did not connect.
    private var kind: String {
        if call.outcome != .answered { return call.result }
        return ContactNames.shared.label(for: call.peer) ?? "Hedy"
    }

    var body: some View {
        let name = PhoneFormat.display(call.peer)
        HStack(spacing: 4) {
            Button(action: open) {
                HStack(spacing: 4) {
                    Avatar(peer: call.peer, size: 40)
                        .padding(.trailing, 8)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: group.calls.count > 1 ? "\(name) (\(group.calls.count))" : name)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(call.outcome == .missed ? .red : .primary)
                            .lineLimit(1)
                        HStack(spacing: 5) {
                            Image(systemName: call.outgoing ? "arrow.up.right" : "arrow.down.left")
                                .font(.caption2.weight(.semibold))
                                .accessibilityHidden(true)
                            Text(verbatim: kind)
                                .lineLimit(1)
                            if hasRecording {
                                HStack(spacing: 3) {
                                    Image(systemName: "waveform")
                                        // Once, as the row appears: no endless loops in a list.
                                        .symbolEffect(.variableColor.iterative, options: .nonRepeating, value: waved)
                                        .onAppear { waved = true }
                                        .accessibilityHidden(true)
                                    Text("Recording")
                                }
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .padding(.leading, 4)
                            }
                        }
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    }
                    .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
                    Spacer(minLength: 4)
                    Text(PhoneFormat.date(call.date))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .padding(.trailing, 4)
                }
                .frame(minHeight: 66)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)

            if call.peer.isPhoneNumber {
                // A glass circle, as the system draws a round symbol button.
                Button { model.dial(call.peer) } label: {
                    Image(systemName: "phone.fill")
                        .font(.system(size: 15, weight: .medium))
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .tint(.primary)
                .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                .accessibilityLabel(Text("Call \(name)"))
                .alignmentGuide(.listRowSeparatorTrailing) { $0[.trailing] }
            } else {
                // Nobody to call back; the dates stay in one column.
                Color.clear
                    .frame(width: 44, height: 44)
                    .alignmentGuide(.listRowSeparatorTrailing) { $0[.trailing] }
                    .accessibilityHidden(true)
            }
        }
    }
}

extension RecentCall {
    /// What became of the call, in the words of the cause behind the network's
    /// answer (ITU-T Q.850 as the Japanese carriers interconnect per TTC
    /// JJ-90.30; the terminal sees only the SIP status). Asterisk folds 603
    /// into 403 and 600 into 486, as Q.850 does.
    var result: String {
        guard outcome == .failed else { return outcome.label }
        switch code {
        case 486, 600: return String(localized: "Busy")                 // 17 user busy
        case 480, 408: return String(localized: "No Answer")            // 19 no answer, 20 absent, 18 no response
        case 403, 603: return String(localized: "Rejected")             // 21 call rejected
        case 404, 604: return String(localized: "Not in Service")       // 1 unallocated number
        case 410: return String(localized: "Number Changed")            // 22 number changed
        case 484: return String(localized: "Incomplete Number")         // 28 invalid number format
        case 503: return String(localized: "Network Busy")              // 34 / 42 congestion
        default: return String(localized: "Not Connected")
        }
    }
}

extension RecentCall.Outcome {
    var label: String {
        switch self {
        case .answered: String(localized: "Answered")
        case .missed: String(localized: "Missed Call")
        case .declined: String(localized: "Declined")
        case .cancelled: String(localized: "Cancelled")
        case .failed: String(localized: "Failed")
        }
    }
}
