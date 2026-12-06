import Dispatch
import Foundation
import Synchronization

/// Single-producer, single-consumer ring of Float samples.
///
/// The producer is an audio thread: `write` never blocks, locks or allocates; when
/// the ring is full the samples that do not fit are dropped (and counted). The
/// consumer is one serial queue. Indices count samples ever written / read, so
/// they never wrap in practice (Int64 at 48 kHz lasts millions of years).
final class SampleRing: @unchecked Sendable {
    let capacity: Int
    private let mask: Int
    private let storage: UnsafeMutablePointer<Float>
    private let written = Atomic<Int>(0)
    private let consumed = Atomic<Int>(0)
    private let droppedSamples = Atomic<Int>(0)

    init(minimumCapacity: Int) {
        var c = 1
        while c < max(minimumCapacity, 2) { c <<= 1 }
        capacity = c
        mask = c - 1
        storage = .allocate(capacity: c)
        storage.initialize(repeating: 0, count: c)
    }

    deinit { storage.deallocate() }

    /// Producer side. Returns how many samples were stored.
    @discardableResult
    func write(_ samples: UnsafeBufferPointer<Float>) -> Int {
        guard let base = samples.baseAddress, !samples.isEmpty else { return 0 }
        let w = written.load(ordering: .relaxed)
        let r = consumed.load(ordering: .acquiring)
        let n = min(samples.count, capacity - (w - r))
        if n < samples.count { droppedSamples.wrappingAdd(samples.count - n, ordering: .relaxed) }
        guard n > 0 else { return 0 }
        let start = w & mask
        let first = min(n, capacity - start)
        (storage + start).update(from: base, count: first)
        if n > first { storage.update(from: base + first, count: n - first) }
        written.store(w + n, ordering: .releasing)
        return n
    }

    /// Consumer side: samples ready to read.
    var available: Int { written.load(ordering: .acquiring) - consumed.load(ordering: .relaxed) }

    /// Consumer side: samples the producer had to drop because the ring was full.
    var dropped: Int { droppedSamples.load(ordering: .relaxed) }

    /// Consumer side. Returns how many samples were read into `out`.
    @discardableResult
    func read(into out: UnsafeMutableBufferPointer<Float>) -> Int {
        guard let base = out.baseAddress else { return 0 }
        let r = consumed.load(ordering: .relaxed)
        let w = written.load(ordering: .acquiring)
        let n = min(out.count, w - r)
        guard n > 0 else { return 0 }
        let start = r & mask
        let first = min(n, capacity - start)
        base.update(from: storage + start, count: first)
        if n > first { (base + first).update(from: storage, count: n - first) }
        consumed.store(r + n, ordering: .releasing)
        return n
    }

    /// Consumer side: drops everything buffered so far.
    func discardAll() {
        consumed.store(written.load(ordering: .acquiring), ordering: .releasing)
    }
}

/// The tone both parties hear when a call recording starts: two short beeps,
/// 440 Hz then 880 Hz, 150 ms each with 120 ms between them, raised-cosine
/// 12 ms ramps, peaking at −18 dBFS.
public enum RecordingTone {
    public static let peak: Float = 0.125_892_5 // 10^(−18/20)
    public static let beepSeconds = 0.150
    public static let gapSeconds = 0.120
    public static let rampSeconds = 0.012
    public static let frequencies: [Double] = [440, 880]

    public static var seconds: Double { beepSeconds * Double(frequencies.count) + gapSeconds * Double(frequencies.count - 1) }

    public static func samples(sampleRate: Double) -> [Float] {
        let beep = Int(beepSeconds * sampleRate), gap = Int(gapSeconds * sampleRate)
        let ramp = max(1, Int(rampSeconds * sampleRate))
        var out: [Float] = []
        out.reserveCapacity(Int(seconds * sampleRate) + 1)
        for (n, f) in frequencies.enumerated() {
            if n > 0 { out.append(contentsOf: repeatElement(0, count: gap)) }
            for i in 0..<beep {
                let edge = min(i, beep - 1 - i)
                let envelope = edge >= ramp ? 1 : 0.5 - 0.5 * cos(Double.pi * Double(edge) / Double(ramp))
                out.append(peak * Float(envelope * sin(2 * Double.pi * f * Double(i) / sampleRate)))
            }
        }
        return out
    }
}

/// Mono mixing of the two sides of a call for the recording.
enum CallMixer {
    /// How many frames to write now. Both sides come from the same audio unit and
    /// advance together, so normally the shorter side sets the pace. If one side
    /// stops delivering (the unit restarting, a stalled capture), the other runs
    /// ahead; past `maxSkew` it is written against silence, keeping half of
    /// `maxSkew` in hand for the lagging side. `final` writes everything.
    static func framesToWrite(uplink: Int, downlink: Int, maxSkew: Int, final: Bool) -> Int {
        let lo = min(uplink, downlink), hi = max(uplink, downlink)
        if final { return hi }
        if hi - lo > maxSkew { return hi - maxSkew / 2 }
        return lo
    }

    /// `out[i] = clamp(a[i] + b[i])`, where a side shorter than `count` counts as silence.
    static func mix(_ a: UnsafeBufferPointer<Float>, _ b: UnsafeBufferPointer<Float>, into out: UnsafeMutableBufferPointer<Float>) {
        for i in 0..<out.count {
            let s = (i < a.count ? a[i] : 0) + (i < b.count ? b[i] : 0)
            out[i] = max(-1, min(1, s))
        }
    }
}

/// Where the call's audio is tapped for recording and where the recording tone
/// is mixed in. One per call (it outlives audio-unit restarts).
///
/// `processUplink` and `processDownlink` run on the audio I/O thread: they only
/// touch atomics, preallocated memory and lock-free rings. Everything else runs
/// on `queue` (the recorder) or on the caller's thread.
public final class AudioTap: @unchecked Sendable {
    public let sampleRate: Double
    let uplink: SampleRing
    let downlink: SampleRing
    /// Serial queue every recorder of this tap runs on, so one recorder finishes
    /// draining the rings before the next one starts.
    let queue = DispatchQueue(label: "hedy.recorder", qos: .utility)

    private let recording = Atomic<Bool>(false)
    private let toneRequests = Atomic<Int>(0)
    private let tone: UnsafeMutablePointer<Float>
    private let toneCount: Int
    /// [uplink, downlink] playheads, each touched only by its own audio callback.
    private let playheads: UnsafeMutablePointer<Playhead>

    struct Playhead {
        var request: Int
        var position: Int
    }

    public init(sampleRate: Double) {
        self.sampleRate = sampleRate
        let ringSeconds = 2.0 // drained every 100 ms
        uplink = SampleRing(minimumCapacity: Int(sampleRate * ringSeconds))
        downlink = SampleRing(minimumCapacity: Int(sampleRate * ringSeconds))
        let t = RecordingTone.samples(sampleRate: sampleRate)
        toneCount = t.count
        let buffer = UnsafeMutablePointer<Float>.allocate(capacity: max(t.count, 1))
        t.withUnsafeBufferPointer { buffer.initialize(from: $0.baseAddress!, count: t.count) }
        tone = buffer
        playheads = .allocate(capacity: 2)
        playheads.initialize(repeating: Playhead(request: 0, position: t.count), count: 2)
    }

    deinit {
        tone.deallocate()
        playheads.deallocate()
    }

    /// Whether the audio callbacks feed the rings.
    public var isRecording: Bool { recording.load(ordering: .acquiring) }

    func setRecording(_ on: Bool) { recording.store(on, ordering: .releasing) }

    /// Plays the recording tone into both directions from the next callback on.
    public func playTone() { toneRequests.wrappingAdd(1, ordering: .releasing) }

    /// Audio thread (capture): `samples` is what will be encoded and sent, after
    /// muting. Mixes in the tone, in place, then records it.
    public func processUplink(_ samples: UnsafeMutableBufferPointer<Float>) {
        process(samples, playhead: playheads, ring: uplink)
    }

    /// Audio thread (render): `samples` is what the speaker is about to play,
    /// after the jitter buffer. Mixes in the tone, in place, then records it.
    public func processDownlink(_ samples: UnsafeMutableBufferPointer<Float>) {
        process(samples, playhead: playheads + 1, ring: downlink)
    }

    private func process(_ samples: UnsafeMutableBufferPointer<Float>, playhead: UnsafeMutablePointer<Playhead>, ring: SampleRing) {
        let request = toneRequests.load(ordering: .acquiring)
        if request != playhead.pointee.request {
            playhead.pointee.request = request
            playhead.pointee.position = 0
        }
        let position = playhead.pointee.position
        if position < toneCount {
            let n = min(samples.count, toneCount - position)
            for i in 0..<n { samples[i] = max(-1, min(1, samples[i] + tone[position + i])) }
            playhead.pointee.position = position + n
        }
        if recording.load(ordering: .acquiring) { ring.write(UnsafeBufferPointer(samples)) }
    }
}
