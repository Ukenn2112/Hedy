import AVFoundation
import HedyKit
import SwiftUI

/// The voices the assistant can speak with, each with a sample to listen to.
struct AssistantVoicesView: View {
    @Environment(AppModel.self) private var model
    @State private var player = SamplePlayer()
    /// The voice whose sample plays as soon as it has come.
    @State private var wanted: String?

    private var callActive: Bool { model.calls.active != nil }

    var body: some View {
        let assistant = model.assistant
        List {
            Section {
                ForEach(assistant.state.profile?.voices ?? []) { voice in
                    VoiceRow(voice: voice, isChosen: assistant.state.profile?.voice == voice.key, isPlaying: player.playing == voice.key,
                             isLoading: wanted == voice.key && assistant.isWaiting(.sample(voice.key)),
                             choose: { assistant.setVoice(voice.key) }, play: { toggle(voice.key) })
                }
                .disabled(!assistant.isReachable)
            } footer: {
                if callActive { Text("Playback is unavailable during a call.") } else { Text("Tap the play button to hear a voice, and its name to choose it.") }
            }
        }
        .assistantList()
        .navigationTitle("Voice")
        .navigationBarTitleDisplayMode(.inline)
        .sensoryFeedback(.selection, trigger: assistant.state.profile?.voice)
        .onChange(of: assistant.samples) { _, samples in
            guard let key = wanted, let sample = samples[key] else { return }
            wanted = nil
            play(key, sample)
        }
        .onChange(of: callActive) { _, active in
            if active { player.stop(callActive: true) }
        }
        .onDisappear { player.stop(callActive: callActive) }
    }

    private func toggle(_ key: String) {
        if player.playing == key { return player.stop(callActive: callActive) }
        player.stop(callActive: callActive)
        guard !callActive else { return }
        if let sample = model.assistant.samples[key] { return play(key, sample) }
        wanted = key
        model.assistant.requestSample(key)
    }

    private func play(_ key: String, _ sample: Data) {
        guard !callActive else { return }
        player.play(key, sample)
    }
}

private struct VoiceRow: View {
    let voice: AssistantProfile.Voice
    let isChosen: Bool
    let isPlaying: Bool
    let isLoading: Bool
    let choose: () -> Void
    let play: () -> Void

    var body: some View {
        let name = voice.key.capitalized
        HStack(spacing: 14) {
            Button(action: play) {
                ZStack {
                    Circle().fill(Color(.tertiarySystemFill))
                    if isLoading {
                        ProgressView()
                    } else {
                        Image(systemName: isPlaying ? "stop.fill" : "play.fill")
                            .font(.callout)
                            .contentTransition(.symbolEffect(.replace))
                    }
                }
                .frame(width: 44, height: 44)
                .contentShape(.circle)
            }
            .accessibilityLabel(isPlaying ? Text("Stop \(name)") : Text("Play \(name)"))
            Button(action: choose) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: name).font(.body.weight(.medium))
                        Text(verbatim: voice.about.inAppLanguage)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    if isChosen {
                        Image(systemName: "checkmark")
                            .fontWeight(.semibold)
                            .transition(.blurReplace)
                            .accessibilityHidden(true)
                    }
                }
                .contentShape(.rect)
            }
            .accessibilityAddTraits(isChosen ? .isSelected : [])
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.primary)
        .animation(Motion.respond, value: isChosen)
    }
}

/// Plays one sample at a time. Takes the audio session for playback only while
/// it plays, as `RecordingPlayer` does.
@MainActor
@Observable
private final class SamplePlayer {
    private(set) var playing: String?
    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var end: Task<Void, Never>?

    func play(_ key: String, _ sample: Data) {
        let session = AVAudioSession.sharedInstance()
        guard let player = try? AVAudioPlayer(data: sample),
              (try? session.setCategory(.playback, mode: .spokenAudio)) != nil, (try? session.setActive(true)) != nil, player.play() else { return }
        self.player = player
        playing = key
        end = Task { [weak self] in
            while !Task.isCancelled, player.isPlaying { try? await Task.sleep(for: .milliseconds(100)) }
            if !Task.isCancelled { self?.stop(callActive: false) }
        }
    }

    /// Gives the audio session back, unless a call owns it now.
    func stop(callActive: Bool) {
        end?.cancel()
        guard let player else { return }
        player.stop()
        self.player = nil
        playing = nil
        if !callActive { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
    }
}
