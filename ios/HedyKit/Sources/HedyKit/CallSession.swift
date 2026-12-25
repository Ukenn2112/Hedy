import Foundation

/// Media for one call: UDP paths + Opus + jitter buffer + audio I/O.
public final class CallSession: @unchecked Sendable {
    public let id: UUID
    public let params: MediaParams
    public let media: MediaSession
    public let jitter: JitterBuffer
    /// Where recording taps the call's audio and the recording tone is mixed in.
    /// It outlives audio restarts, so a recording continues across them.
    public let tap: AudioTap
    private let encoder: OpusEncoder
    private let decoder: OpusDecoder
    private let decodeLock = NSLock()
    private var audio: CallAudio?
    private var samplesSent: UInt64 = 0
    private var firstFrameNanos: UInt64?
    private let encodeQueue = DispatchQueue(label: "hedy.encode", qos: .userInteractive)
    public private(set) var framesSent = 0
    /// Nobody waits for the silence of this microphone (the owner listens to the
    /// assistant's call): send little of it, for the gateway may be on a slow line.
    public var sparesSilence = false
    private var silentFrames = 0

    public init(id: UUID, params: MediaParams) throws {
        self.id = id
        self.params = params
        let frame = params.rate * params.ptime / 1000
        jitter = JitterBuffer(frameSamples: frame)
        tap = AudioTap(sampleRate: Double(params.rate))
        encoder = try OpusEncoder(sampleRate: Double(params.rate), frameMilliseconds: params.ptime)
        decoder = try OpusDecoder(sampleRate: Double(params.rate), frameMilliseconds: params.ptime)
        let jitter = self.jitter
        let decoder = self.decoder
        let lock = decodeLock
        let counter = Counter()
        received = counter
        media = MediaSession(params: params) { ts, _, opus in
            let pcm: [Int16]? = lock.withLock { try? decoder.decode(opus) }
            guard let pcm else { return }
            counter.add()
            jitter.insert(timestamp: ts, pcm: pcm)
        }
        media.onCongestion = { [weak self] slow in
            guard let self else { return }
            self.encodeQueue.async { self.encoder.setBitrate(slow ? 12000 : 28000) }
        }
    }

    private let received: Counter
    public var framesReceivedCount: Int { received.value }

    /// Opens media paths to the gateway; `hosts` are the direct hosts to try.
    /// `onRelayCandidate` receives this phone's TURN relayed address for the
    /// gateway (`relay.candidate`); without it, or without TURN in the call's
    /// media, only direct paths are used.
    public func startMedia(hosts: [String], onRelayCandidate: (@Sendable (String) -> Void)? = nil) {
        for h in Set(hosts) { media.addDirect(host: h, port: params.port) }
        if let turn = params.turn, let onRelayCandidate { media.addRelay(turn, onCandidate: onRelayCandidate) }
        media.start()
    }

    /// Starts microphone and speaker (on iOS: after the audio session was activated).
    public func startAudio() throws {
        guard audio == nil else { return }
        let a = CallAudio(sampleRate: Double(params.rate), frameSamples: jitter.frameSamples, jitter: jitter, tap: tap) { [weak self] frame in
            self?.send(frame)
        }
        a.muted = muted
        do { try a.start() } catch {
            HedyLog.log("audio: start failed: \(error)")
            throw error
        }
        audio = a
    }

    public var audioRunning: Bool { audio?.running ?? false }
    public var audioDiagnostics: String { audio?.diagnostics ?? "no audio" }

    private let muteLock = NSLock()
    private var _muted = false

    /// Kept across audio restarts (the system deactivating and reactivating the session).
    public var muted: Bool {
        get { muteLock.withLock { _muted } }
        set {
            muteLock.withLock { _muted = newValue }
            audio?.muted = newValue
        }
    }

    /// Feeds one frame of PCM (used by the audio engine, or by tests).
    public func send(_ frame: [Int16]) {
        let captured = DispatchTime.now().uptimeNanoseconds
        encodeQueue.async {
            // Timestamps follow the wall clock across gaps (iOS restarting the
            // audio unit, a stalled capture), so the gateway's playout stays
            // aligned. Capture arrives in bursts of up to ~100 ms, so only a lag
            // well beyond that counts as a gap.
            let n = UInt64(frame.count)
            let start = self.firstFrameNanos ?? captured
            self.firstFrameNanos = start
            let elapsed = (captured - start) * UInt64(self.params.rate) / 1_000_000_000
            if elapsed > self.samplesSent + 10 * n { self.samplesSent = elapsed - 2 * n }
            guard let opus = try? self.encoder.encode(frame), !opus.isEmpty else { return }
            self.samplesSent += n
            if self.sparesSilence {
                self.silentFrames = Self.silent(frame) ? self.silentFrames + 1 : 0
                if self.silentFrames > 25, self.silentFrames % 10 != 0 { return }
            }
            let timestamp = UInt32(truncatingIfNeeded: self.samplesSent)
            self.framesSent += 1
            self.media.sendAudio(timestamp: timestamp, opus: opus)
        }
    }

    /// Below about -46 dBFS.
    static func silent(_ frame: [Int16]) -> Bool {
        frame.reduce(0) { $0 + Int64($1) * Int64($1) } < Int64(frame.count) * 160 * 160
    }

    public func stopAudio() {
        audio?.stop()
        audio = nil
    }

    public func stop() {
        stopAudio()
        media.stop()
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func add() { lock.withLock { n += 1 } }
    var value: Int { lock.withLock { n } }
}
