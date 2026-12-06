import AVFoundation
import Foundation

public enum RecordingError: Error, Equatable {
    /// Less than `CallRecorder.minimumFreeBytes` left on the volume.
    case insufficientSpace
    /// Nothing was recorded (audio never ran), so there is no file.
    case empty
}

/// A finished recording.
public struct RecordingResult: Sendable, Equatable {
    public let url: URL
    public let duration: TimeInterval
    public let bytes: Int64
    /// Why the recording ended early (a write error such as a full disk); the file
    /// holds what was written up to then.
    public let interruption: String?
}

/// Records one call: drains both sides from an `AudioTap`, mixes them to mono and
/// writes AAC to an `.m4a` file at the call's sample rate.
///
/// Mono rather than stereo me/them: a phone call is one conversation, the file is
/// half the size, it sounds natural on a single speaker or earbud (stereo puts each
/// voice in one ear), and the player shows one waveform.
///
/// Threading: `init`, `start` and `stop` may be called from any thread (the app
/// calls them on the main actor); all file work runs on the tap's serial queue.
public final class CallRecorder: @unchecked Sendable {
    /// Recording does not start with less free space than this.
    public static let minimumFreeBytes: Int64 = 32_000_000

    public let url: URL
    public let sampleRate: Double
    private let tap: AudioTap
    private let chunk = 4096
    private let maxSkew: Int

    // Confined to `tap.queue`.
    private var file: AVAudioFile?
    private let buffer: AVAudioPCMBuffer
    private let up: UnsafeMutablePointer<Float>
    private let down: UnsafeMutablePointer<Float>
    private var timer: DispatchSourceTimer?
    private var framesWritten: Int64 = 0
    private var failure: Error?
    private var onFailure: (@Sendable (Error) -> Void)?
    private var outcome: Result<RecordingResult, Error>?

    /// Creates the file. Throws `RecordingError.insufficientSpace` when the disk
    /// is nearly full, or the file error.
    public init(url: URL, tap: AudioTap) throws {
        self.url = url
        self.tap = tap
        sampleRate = tap.sampleRate
        maxSkew = Int(tap.sampleRate * 0.5)
        let dir = url.deletingLastPathComponent()
        if let free = try? dir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage,
           free < Self.minimumFreeBytes {
            throw RecordingError.insufficientSpace
        }
        let bitRate = sampleRate <= 16000 ? 24000 : sampleRate <= 24000 ? 32000 : 48000
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: bitRate,
        ]
        let f = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        #if os(iOS)
        // Readable while the phone is locked, as calls happen then too.
        try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path)
        #endif
        guard let b = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(chunk)) else {
            throw RecordingError.empty
        }
        file = f
        buffer = b
        up = .allocate(capacity: chunk)
        down = .allocate(capacity: chunk)
    }

    deinit {
        up.deallocate()
        down.deallocate()
    }

    /// Starts capturing (after any earlier recorder of this tap has finished).
    /// With `tone`, both parties hear the recording tone, and the recording has it.
    /// `onFailure` runs (on the recorder queue) if writing fails; the recorder has
    /// then stopped capturing, and `stop` still finalises what was written.
    public func start(tone: Bool, onFailure: (@Sendable (Error) -> Void)? = nil) {
        tap.queue.async { [self] in
            guard file != nil, outcome == nil else { return }
            self.onFailure = onFailure
            tap.uplink.discardAll()
            tap.downlink.discardAll()
            tap.setRecording(true)
            if tone { tap.playTone() }
            let t = DispatchSource.makeTimerSource(queue: tap.queue)
            t.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100), leeway: .milliseconds(20))
            t.setEventHandler { [weak self] in self?.drain(final: false) }
            t.resume()
            timer = t
        }
    }

    /// Stops capturing now and finalises the file in the background. `completion`
    /// runs on the recorder queue. Calling it again returns the same result.
    public func stop(completion: @escaping @Sendable (Result<RecordingResult, Error>) -> Void) {
        tap.setRecording(false)
        tap.queue.async { [self] in completion(finish()) }
    }

    public func stop() async throws -> RecordingResult {
        try await withCheckedThrowingContinuation { cont in stop { cont.resume(with: $0) } }
    }

    // MARK: Recorder queue

    private func drain(final: Bool) {
        guard let file, failure == nil else { return }
        while true {
            let u = tap.uplink.available, d = tap.downlink.available
            let n = min(chunk, CallMixer.framesToWrite(uplink: u, downlink: d, maxSkew: maxSkew, final: final))
            guard n > 0 else { return }
            let gotUp = tap.uplink.read(into: UnsafeMutableBufferPointer(start: up, count: min(n, u)))
            let gotDown = tap.downlink.read(into: UnsafeMutableBufferPointer(start: down, count: min(n, d)))
            let out = UnsafeMutableBufferPointer(start: buffer.floatChannelData![0], count: n)
            CallMixer.mix(UnsafeBufferPointer(start: up, count: gotUp), UnsafeBufferPointer(start: down, count: gotDown), into: out)
            buffer.frameLength = AVAudioFrameCount(n)
            do {
                try file.write(from: buffer)
            } catch {
                fail(error)
                return
            }
            framesWritten += Int64(n)
        }
    }

    private func fail(_ error: Error) {
        HedyLog.log("recording: write failed after \(framesWritten) frames: \(error)")
        failure = error
        tap.setRecording(false)
        timer?.cancel()
        timer = nil
        onFailure?(error)
        onFailure = nil
    }

    private func finish() -> Result<RecordingResult, Error> {
        if let outcome { return outcome }
        tap.setRecording(false)
        timer?.cancel()
        timer = nil
        onFailure = nil
        drain(final: true)
        let dropped = tap.uplink.dropped + tap.downlink.dropped
        if dropped > 0 { HedyLog.log("recording: \(dropped) samples dropped (recorder fell behind)") }
        file?.close()
        file = nil
        let result: Result<RecordingResult, Error>
        if let check = try? AVAudioFile(forReading: url), check.length > 0 {
            let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { Int64($0) } ?? 0
            result = .success(RecordingResult(url: url, duration: Double(check.length) / check.fileFormat.sampleRate, bytes: bytes,
                                              interruption: failure.map { "\($0)" }))
        } else {
            try? FileManager.default.removeItem(at: url)
            result = .failure(failure ?? RecordingError.empty)
        }
        outcome = result
        return result
    }
}
