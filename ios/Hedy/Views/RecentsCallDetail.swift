import HedyKit
import SwiftUI

/// Number, quick actions and every call of one folded Recents row.
struct CallDetailView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let group: RecentGroup
    @State private var playing: CallRecording?
    @State private var confirmingDelete = false

    private var peer: String { group.latest.peer }

    /// The calls by day, newest first, as the Phone app lists them.
    private var days: [(day: Date, calls: [RecentCall])] {
        let cal = Calendar.current
        var out: [(day: Date, calls: [RecentCall])] = []
        for call in group.calls {
            let day = cal.startOfDay(for: call.date)
            if out.last?.day == day {
                out[out.count - 1].calls.append(call)
            } else {
                out.append((day, [call]))
            }
        }
        return out
    }

    var body: some View {
        let hasRecordings = model.hasRecordings(group.ids)
        List {
            Section {
                header
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
            }

            ForEach(days, id: \.day) { day in
                Section {
                    ForEach(day.calls) { call in
                        CallDetailRow(call: call, recording: model.recordings.recording(forRecent: call.id)) { playing = $0 }
                    }
                } header: {
                    Text(day.day, format: .dateTime.year().month().day().weekday(.wide))
                        .textCase(nil)
                }
            }

            Section {
                if peer.isPhoneNumber {
                    Button("Copy Number") { UIPasteboard.general.string = peer }
                        .foregroundStyle(.primary)
                }
                Button("Delete Call Record", role: .destructive) { confirmingDelete = true }
            }
        }
        .listStyle(.insetGrouped)
        .contentMargins(.top, 0, for: .scrollContent)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $playing) { RecordingPlayerView(recording: $0) }
        .confirmationDialog("Delete Call Record", isPresented: $confirmingDelete, titleVisibility: .hidden) {
            Button(hasRecordings ? "Delete Call Record and Recording" : "Delete Call Record", role: .destructive) {
                model.deleteCallRecords(group.ids)
                dismiss()
            }
        }
    }

    /// Avatar, name and the quick actions settle in one after another.
    private var header: some View {
        VStack(spacing: 0) {
            Avatar(peer: peer, size: 96)
                .entrance(0)
            Text(PhoneFormat.display(peer))
                .font(.title.weight(.semibold))
                .multilineTextAlignment(.center)
                .padding(.top, 12)
                .entrance(1)
            if ContactNames.shared.name(for: peer) != nil {
                Text(PhoneFormat.formatted(peer))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)
                    .entrance(2)
            }
            if peer.isPhoneNumber {
                GlassEffectContainer(spacing: 12) {
                    HStack(spacing: 12) {
                        ActionTile(title: "Message", systemImage: "message.fill") { model.openThread = peer }
                            .entrance(3)
                        ActionTile(title: "Call", systemImage: "phone.fill") { model.dial(peer) }
                            .entrance(4)
                    }
                }
                .padding(.top, 22)
            }
        }
        .frame(maxWidth: .infinity)
    }
}

/// A glass button with a symbol over a short label (Message, Call).
private struct ActionTile: View {
    let title: LocalizedStringKey
    let systemImage: String
    let action: () -> Void
    @State private var taps = 0

    var body: some View {
        Button {
            taps += 1
            action()
        } label: {
            VStack(spacing: 3) {
                Image(systemName: systemImage)
                    .font(.title2)
                    .symbolEffect(.bounce, value: taps)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.caption.weight(.medium))
            }
            .frame(maxWidth: .infinity, minHeight: 46)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.roundedRectangle(radius: 18))
        .tint(.primary)
    }
}

/// One call: time, kind and duration; its recording as a mini player.
private struct CallDetailRow: View {
    let call: RecentCall
    let recording: CallRecording?
    let play: (CallRecording) -> Void

    private var kind: String {
        switch call.outcome {
        case .answered: call.outgoing ? String(localized: "Outgoing Call") : String(localized: "Incoming Call")
        default: call.result
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(call.date, format: .dateTime.hour().minute())
                    Text(verbatim: kind)
                        .font(.subheadline)
                        .foregroundStyle(call.outcome == .missed ? .red : .secondary)
                }
                Spacer(minLength: 8)
                if call.outcome == .answered, call.duration >= 1 {
                    Text(RecordingTime.spoken(call.duration))
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
            if let recording {
                MiniPlayer(recording: recording) { play(recording) }
            }
        }
        .padding(.vertical, 2)
    }
}

/// A recording inline in Call detail; opens the player.
private struct MiniPlayer: View {
    @Environment(AppModel.self) private var model
    let recording: CallRecording
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: 12) {
                // The system's filled play circle: ink circle, background-coloured glyph.
                Image(systemName: "play.circle.fill")
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(Color(.systemBackground), Color.primary)
                    .font(.system(size: 34))
                RecordingWaveform(url: model.recordings.url(for: recording), barSpacing: 2, fill: 1, played: .secondary)
                    .frame(height: 26)
                Text(RecordingTime.clock(recording.duration))
                    .font(.footnote.weight(.semibold))
                    .monospacedDigit()
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.capsule)
        .tint(.primary)
        .accessibilityLabel("Play Call Recording")
        .accessibilityValue(RecordingTime.spoken(recording.duration))
    }
}
