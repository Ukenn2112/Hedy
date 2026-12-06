import AVFoundation
import Observation
import SwiftUI
import UIKit

/// Plays one recording. The audio session is taken for playback only when
/// playing starts, and given back when the player stops.
@MainActor
@Observable
final class RecordingPlayer {
    private(set) var duration: TimeInterval
    private(set) var time: TimeInterval = 0
    private(set) var isPlaying = false
    private(set) var rate: Float = 1
    let isAvailable: Bool
    @ObservationIgnored private let player: AVAudioPlayer?
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private var ownsSession = false

    static let rates: [Float] = [1, 1.5, 2]

    init(url: URL, duration: TimeInterval) {
        let player = try? AVAudioPlayer(contentsOf: url)
        player?.enableRate = true
        player?.prepareToPlay()
        self.player = player
        isAvailable = player != nil
        if let player, player.duration > 0 {
            self.duration = player.duration
        } else {
            self.duration = duration
        }
    }

    func toggle() { isPlaying ? pause() : play() }

    func play() {
        guard let player else { return }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .spokenAudio)
            try session.setActive(true)
            ownsSession = true
        } catch {
            return
        }
        if player.currentTime >= duration - 0.05 { player.currentTime = 0 }
        player.rate = rate
        guard player.play() else { return }
        sync()
        ticker?.cancel()
        ticker = Task { [weak self] in
            while !Task.isCancelled, let self, self.isPlaying {
                try? await Task.sleep(for: .milliseconds(33))
                self.sync()
            }
        }
    }

    func pause() {
        player?.pause()
        sync()
    }

    func seek(to t: TimeInterval) {
        guard let player else { return }
        player.currentTime = min(max(0, t), duration)
        time = player.currentTime
    }

    func skip(_ seconds: TimeInterval) { seek(to: time + seconds) }

    func cycleRate() {
        let i = Self.rates.firstIndex(of: rate) ?? 0
        rate = Self.rates[(i + 1) % Self.rates.count]
        player?.rate = rate
    }

    /// Stops playing and gives the audio session back, unless a call owns it now.
    func stop(callActive: Bool) {
        player?.stop()
        ticker?.cancel()
        sync()
        if ownsSession, !callActive {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        ownsSession = false
    }

    private func sync() {
        guard let player else { return }
        time = player.currentTime
        isPlaying = player.isPlaying
    }
}

/// The Recording player sheet (D07).
struct RecordingPlayerView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let recording: CallRecording
    @State private var player: RecordingPlayer?
    @State private var shareURL: URL?
    /// While dragging: the position under the finger, 0…1.
    @State private var scrub: Double?
    @State private var exporting = false
    @State private var confirmingDelete = false
    @State private var skippedBack = 0
    @State private var skippedForward = 0

    private var url: URL { model.recordings.url(for: recording) }
    private var callActive: Bool { model.calls.active != nil }

    var body: some View {
        NavigationStack {
            GeometryReader { proxy in
                ScrollView {
                    if let player {
                        content(player)
                            .frame(minHeight: proxy.size.height)
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            .navigationTitle("Call Recording")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(role: .close) { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    ShareLink(item: shareURL ?? url) {
                        Label("Share", systemImage: "square.and.arrow.up")
                    }
                }
            }
        }
        .presentationDetents([.large])
        .onAppear {
            if player == nil { player = RecordingPlayer(url: url, duration: recording.duration) }
            if shareURL == nil { shareURL = RecordingExport.copy(recording, from: url) }
        }
        .onDisappear { player?.stop(callActive: callActive) }
        .onChange(of: callActive) { _, active in
            if active { player?.pause() }
        }
        .sheet(isPresented: $exporting) {
            DocumentExporter(url: shareURL ?? url)
                .ignoresSafeArea()
        }
        .confirmationDialog("Delete Recording", isPresented: $confirmingDelete, titleVisibility: .hidden) {
            Button("Delete Recording", role: .destructive) {
                player?.stop(callActive: callActive)
                model.recordings.delete(recording.id)
                dismiss()
            }
        }
    }

    private var subtitle: String {
        let date = recording.date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
        let kind = recording.outgoing ? String(localized: "Outgoing Call") : String(localized: "Incoming Call")
        return "\(date) · \(kind)"
    }

    private func content(_ player: RecordingPlayer) -> some View {
        let playable = player.isAvailable && !callActive
        let progress = scrub ?? (player.duration > 0 ? player.time / player.duration : 0)
        let elapsed = progress * player.duration
        return VStack(spacing: 0) {
            VStack(spacing: 0) {
                Avatar(peer: recording.peer, size: 64)
                    .entrance(0)
                Text(PhoneFormat.display(recording.peer))
                    .font(.title2.bold())
                    .multilineTextAlignment(.center)
                    .padding(.top, 12)
                    .entrance(1)
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.top, 4)
                    .entrance(2)
            }
            .padding(.top, Theme.contentTop)

            Spacer(minLength: 32)

            scrubber(player, progress: progress, playable: playable)

            HStack {
                Text(RecordingTime.clock(elapsed))
                Spacer()
                Text(verbatim: "\u{2212}" + RecordingTime.clock(player.duration - elapsed))
            }
            .contentTransition(.numericText())
            .font(.footnote.weight(.medium))
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .padding(.top, 8)
            .accessibilityHidden(true)

            transport(player)
                .disabled(!playable)
                .padding(.top, 24)
                .entrance(3)

            Group {
                if callActive {
                    Text("Playback is unavailable during a call.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                } else {
                    Button {
                        withAnimation(Motion.respond) { player.cycleRate() }
                    } label: {
                        Text(verbatim: "\(player.rate.formatted())×")
                            .font(.subheadline.weight(.semibold))
                            .monospacedDigit()
                            .contentTransition(.numericText(value: Double(player.rate)))
                            .padding(.horizontal, 4)
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.capsule)
                    .tint(.primary)
                    .disabled(!playable)
                    .accessibilityLabel("Playback Speed")
                    .accessibilityValue(Text(verbatim: "\(player.rate.formatted())×"))
                }
            }
            .frame(minHeight: 44)
            .padding(.top, 15)
            .animation(Motion.settle, value: callActive)
            .entrance(4)

            actions
                .padding(.top, 19)
                .entrance(5)

            Text(verbatim: "\(recording.bytes.formatted(.byteCount(style: .file))) · \(String(localized: "Stored only on this iPhone"))")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.top, 8)
        }
        .padding(.horizontal, Theme.margin)
        .padding(.bottom, 8)
    }

    private func scrubber(_ player: RecordingPlayer, progress: Double, playable: Bool) -> some View {
        GeometryReader { geo in
            let width = max(geo.size.width, 1)
            ZStack(alignment: .leading) {
                RecordingWaveform(url: url, progress: progress)
                Capsule()
                    .fill(.primary)
                    .frame(width: 2, height: geo.size.height + 12)
                    .offset(x: min(max(0, progress * width - 1), width - 2))
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .contentShape(.rect)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { scrub = min(max(0, $0.location.x / width), 1) }
                    .onEnded {
                        player.seek(to: min(max(0, $0.location.x / width), 1) * player.duration)
                        scrub = nil
                    },
                isEnabled: playable
            )
        }
        .frame(height: 84)
        .accessibilityElement()
        .accessibilityLabel("Playback Position")
        .accessibilityValue(Text("\(RecordingTime.spoken(progress * player.duration)) of \(RecordingTime.spoken(player.duration))"))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: player.skip(15)
            case .decrement: player.skip(-15)
            @unknown default: break
            }
        }
        .opacity(playable ? 1 : 0.4)
    }

    /// Skip back, play/pause and skip forward: glass circles round an ink one.
    private func transport(_ player: RecordingPlayer) -> some View {
        GlassEffectContainer(spacing: 32) {
            HStack(spacing: 32) {
                Button {
                    skippedBack += 1
                    withAnimation(Motion.respond) { player.skip(-15) }
                } label: {
                    Image(systemName: "gobackward.15")
                        .font(.system(size: 22, weight: .medium))
                        .symbolEffect(.rotate.counterClockwise.byLayer, value: skippedBack)
                        .frame(width: 34, height: 34)
                }
                .buttonStyle(.glass)
                .tint(.primary)
                .accessibilityLabel("Skip Back 15 Seconds")

                Button { player.toggle() } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 28))
                        .contentTransition(.symbolEffect(.replace))
                        .offset(x: player.isPlaying ? 0 : 2)
                        .foregroundStyle(Color(.systemBackground))
                        .frame(width: 52, height: 52)
                }
                .buttonStyle(.glassProminent)
                .tint(Color(.label))
                .accessibilityLabel(player.isPlaying ? "Pause" : "Play")

                Button {
                    skippedForward += 1
                    withAnimation(Motion.respond) { player.skip(15) }
                } label: {
                    Image(systemName: "goforward.15")
                        .font(.system(size: 22, weight: .medium))
                        .symbolEffect(.rotate.clockwise.byLayer, value: skippedForward)
                        .frame(width: 34, height: 34)
                }
                .buttonStyle(.glass)
                .tint(.primary)
                .accessibilityLabel("Skip Forward 15 Seconds")
            }
            .buttonBorderShape(.circle)
            .controlSize(.large)
        }
    }

    /// Save to Files and Delete Recording as full-width glass buttons.
    private var actions: some View {
        VStack(spacing: 10) {
            Button("Save to Files", systemImage: "folder") { exporting = true }
                .secondaryActionStyle()
            Button("Delete Recording", systemImage: "trash", role: .destructive) { confirmingDelete = true }
                .buttonStyle(.glass)
                .buttonSizing(.flexible)
                .controlSize(.extraLarge)
                .tint(.red)
        }
    }
}

/// A copy of the recording named for people ("Mom 2026-12-03 14.32.m4a")
/// for Share and Save to Files; the stored file keeps its own name.
enum RecordingExport {
    @MainActor
    static func copy(_ recording: CallRecording, from url: URL) -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm"
        let name = "\(PhoneFormat.display(recording.peer)) \(formatter.string(from: recording.date))"
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Recordings", isDirectory: true)
            .appendingPathComponent(recording.id.uuidString, isDirectory: true)
        let target = dir.appendingPathComponent(name).appendingPathExtension(url.pathExtension)
        do {
            try? FileManager.default.removeItem(at: dir)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: url, to: target)
            return target
        } catch {
            return url
        }
    }
}

/// Save to Files: the system's export picker.
private struct DocumentExporter: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        UIDocumentPickerViewController(forExporting: [url], asCopy: true)
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}
}
