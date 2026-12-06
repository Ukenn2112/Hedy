import SwiftUI

/// How calls are recorded, how long recordings are kept, and the space they use.
struct RecordingSettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var confirmDeleteAll = false

    var body: some View {
        @Bindable var recordings = model.recordings
        List {
            Section {
                // Checkmark rows drawn here rather than an inline Picker, whose
                // checkmark takes the window's tint instead of ink.
                MethodRow(title: "Manual", isSelected: recordings.mode == .manual) {
                    withAnimation(Motion.respond) { recordings.mode = .manual }
                }
                MethodRow(title: "Record All Calls Automatically", isSelected: recordings.mode == .automatic) {
                    withAnimation(Motion.respond) { recordings.mode = .automatic }
                }
            } header: {
                Text("Recording Method")
            } footer: {
                Group {
                    switch recordings.mode {
                    case .manual: Text("After a call connects, tap Record to start recording. Tap it again to stop.")
                    case .automatic: Text("Calls are recorded as soon as they connect. Tap Record to stop.")
                    }
                }
                .transition(.blurReplace)
            }

            Section {
                Toggle("Recording Tone", isOn: $recordings.playsTone)
                    .tint(.green)
            } footer: {
                Text("When recording starts, both parties hear a tone.")
            }

            Section {
                NavigationLink {
                    RetentionList()
                } label: {
                    LabeledContent("Keep Recordings") {
                        Text(recordings.retention.title).contentTransition(.opacity)
                    }
                }
            }

            Section {
                LabeledContent("Call Recordings") {
                    Text(storageSummary).contentTransition(.numericText())
                }
                .animation(Motion.settle, value: recordings.totalBytes)
                Button("Delete All Recordings", role: .destructive) { confirmDeleteAll = true }
                    .disabled(recordings.all.isEmpty)
                    .confirmationDialog("Delete All Recordings", isPresented: $confirmDeleteAll, titleVisibility: .hidden) {
                        Button("Delete All Recordings", role: .destructive) {
                            withAnimation(Motion.settle) { recordings.deleteAll() }
                        }
                    }
            } header: {
                Text("Storage")
            } footer: {
                Text("Recordings are stored only on this iPhone and are never uploaded to the gateway or the relay server.")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Call Recording")
        .navigationBarTitleDisplayMode(.inline)
    }

    /// "23 recordings, 186 MB"; only the count when there are none.
    private var storageSummary: String {
        let library = model.recordings
        let count = String(localized: "\(library.all.count) recordings")
        guard !library.all.isEmpty else { return count }
        let size = library.totalBytes.formatted(.byteCount(style: .file))
        return String(localized: "Storage.summary", defaultValue: "\(count), \(size)",
                      comment: "Call Recordings row: the number of recordings, then their total size.")
    }
}

/// The "Keep Recordings" choices, as a navigation-link picker shows them.
private struct RetentionList: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let recordings = model.recordings
        List {
            ForEach(RecordingRetention.allCases, id: \.self) { r in
                MethodRow(title: r.title, isSelected: recordings.retention == r) {
                    withAnimation(Motion.respond) { recordings.retention = r }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Keep Recordings")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// One choice of a single-choice list: a title and, when chosen, a checkmark.
private struct MethodRow: View {
    let title: LocalizedStringKey
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack {
                Text(title)
                Spacer(minLength: 8)
                Image(systemName: "checkmark")
                    .font(.body.weight(.semibold))
                    .opacity(isSelected ? 1 : 0)
                    .scaleEffect(isSelected ? 1 : 0.6)
                    .symbolEffect(.bounce, value: isSelected)
                    .accessibilityHidden(true)
            }
            .contentShape(.rect)
        }
        .tint(.primary)
        .sensoryFeedback(.selection, trigger: isSelected) { _, new in new }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private extension RecordingRetention {
    var title: LocalizedStringKey {
        switch self {
        case .forever: "Forever"
        case .oneYear: "1 Year"
        case .thirtyDays: "30 Days"
        }
    }
}
