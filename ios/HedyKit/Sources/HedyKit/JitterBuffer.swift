import Foundation

/// Adaptive playout buffer of decoded 20 ms frames, keyed by RTP-style timestamp.
///
/// The delay follows the network. Wi-Fi and mobile networks hold packets back
/// for a moment and then deliver them together; by then their slots were
/// concealed. They are played all the same: playout steps back to the first of
/// them, and what this adds to the delay beyond `target` is won back by playing
/// slightly faster (one pitch period less now and then, or a quiet frame less),
/// so no word is lost. `target`, the delay that would have absorbed the stall,
/// is kept for the next one and sinks slowly while the network is calm.
/// A late frame whose neighbours did play (reordering) is dropped, as
/// replaying would repeat them.
public final class JitterBuffer: @unchecked Sendable {
    public let frameSamples: Int
    private let lock = NSLock()
    private var frames: [UInt32: [Int16]] = [:]
    private var next: UInt32?          // timestamp of the next frame to play
    private var playing = false
    private var current: [Int16] = []
    private var offset = 0
    private var waited = 0             // slots since the first frame came, before playing
    private var fresh = true           // nothing has been read yet
    private var concealed = 0          // slots in a row
    private var concealedInSound = 0   // of those, while the filler could be heard
    private var lateInARow = 0
    private let minTarget: Int         // frames to buffer before starting
    private let maxTarget: Int         // most delay that is kept for the next stall
    private let maxFrames: Int         // most that is ever waiting; beyond it playout jumps
    private var target: Int
    /// Timestamps of recently concealed slots: a late run may replace them.
    private var concealedSlots: Set<UInt32> = []

    // Playing faster while more than `target` is waiting.
    private var draining = false
    private var sinceCut = 0           // frames played since the last one that was shortened

    // How long before their turn frames arrive, in frames: the least over the window is delay that nothing needed.
    private static let window = 1500    // 30 s of sound
    private var windowFrames = 0
    private var windowMin = Int.max
    private var windowMax = 0

    /// The last 40 ms played, to go on from in a gap.
    private var history: [Int16] = []
    private var filler: Filler?
    private var voice = 0.0            // energy of the voice lately

    public private(set) var late = 0
    /// Slots whose frame was not there in time. Pauses of the sender are not counted.
    public private(set) var lost = 0
    /// Of `lost`, those that interrupted a sound.
    public private(set) var lostInSound = 0
    /// Most of `lost` in a row.
    public private(set) var longestGap = 0
    /// Times playout stepped back to play a late run (the delay grew).
    public private(set) var stretched = 0
    /// Times a frame was shortened or left out to bring the delay back down.
    public private(set) var shrunk = 0
    /// Frames that arrived and were never played, as too many were waiting.
    public private(set) var skipped = 0
    /// Largest number of frames waiting to play during the call.
    public private(set) var peakFrames = 0

    /// Current playout delay in frames (waiting frames, not counting the one playing).
    public var delayFrames: Int { lock.withLock { frames.count } }
    /// Whether what was read last fills a gap.
    var concealing: Bool { lock.withLock { concealed > 0 } }

    public init(frameSamples: Int = 320, targetFrames: Int = 3, maxTargetFrames: Int = 20, maxFrames: Int = 75) {
        self.frameSamples = frameSamples
        minTarget = targetFrames
        maxTarget = max(targetFrames, maxTargetFrames)
        self.maxFrames = max(maxTarget + 4, maxFrames)
        target = targetFrames
    }

    /// Drops the buffered audio (the audio unit restarted); keeps what was
    /// learned about the network.
    public func reset() {
        lock.withLock {
            frames.removeAll(); current = []; offset = 0; history = []
            restart()
            fresh = true
        }
    }

    private func restart() {
        next = nil; playing = false; waited = 0; concealed = 0; concealedInSound = 0; filler = nil; draining = false
        concealedSlots.removeAll()
    }

    public func insert(timestamp: UInt32, pcm: [Int16]) {
        lock.withLock {
            if let n = next, Int32(bitPattern: timestamp &- n) < 0 {
                if !stepBack(to: timestamp, from: n) {
                    late += 1
                    lateInARow += 1
                    guard lateInARow >= 10, concealed > 0 else { return }
                    frames.removeAll()  // another count of time altogether: begin again
                    restart()
                }
            }
            lateInARow = 0
            if playing, let n = next { noteLead(Int(timestamp &- n) / frameSamples) }
            frames[timestamp] = pcm
            if next == nil { next = timestamp }
            if frames.count > maxFrames { skipped += keepNewest(maxTarget) }
            peakFrames = max(peakFrames, frames.count)
            if !playing && frames.count >= target { playing = true }
        }
    }

    private func keepNewest(_ count: Int) -> Int {
        guard let n = next, frames.count > count else { return 0 }
        let sorted = frames.keys.sorted { Int32(bitPattern: $0 &- n) < Int32(bitPattern: $1 &- n) }
        for k in sorted.dropLast(count) { frames.removeValue(forKey: k) }
        next = sorted[sorted.count - count]
        concealedSlots.removeAll()
        return sorted.count - count
    }

    /// A frame for `timestamp` arrived after playout passed it (at `n`). If
    /// every slot from it up to `n` was concealed, the run was delayed, not
    /// lost: play it after all, which adds its length to the delay.
    private func stepBack(to timestamp: UInt32, from n: UInt32) -> Bool {
        let behind = Int(n &- timestamp) / frameSamples
        guard behind > 0, frames.count + behind <= maxFrames else { return false }
        for k in 0..<behind where !concealedSlots.contains(timestamp &+ UInt32(k * frameSamples)) {
            return false
        }
        concealedSlots.removeAll()
        next = timestamp
        countGap()
        stretched += 1
        target = min(maxTarget, target + behind)  // the delay that would have covered it
        resetWindow()
        return true
    }

    /// Fills `out` with float samples (−1…1); called from the audio render thread.
    public func read(into out: UnsafeMutableBufferPointer<Float>) {
        lock.withLock {
            if fresh {  // what came before the audio unit ran is only delay
                fresh = false
                _ = keepNewest(target)
            }
            var i = 0
            while i < out.count {
                if offset >= current.count { nextFrame() }
                let n = min(out.count - i, current.count - offset)
                for k in 0..<n { out[i + k] = Float(current[offset + k]) / 32768 }
                i += n
                offset += n
            }
        }
    }

    private func nextFrame() {
        offset = 0
        if !playing, next != nil {  // also when no more than a word has come
            waited += 1
            playing = waited >= target
        }
        guard playing, let n = next else { current = [Int16](repeating: 0, count: frameSamples); return }
        if let f = frames.removeValue(forKey: n) { return play(f, at: n) }
        if frames.count >= minTarget, let ahead = frames.keys.map({ $0 &- n }).min(), ahead > UInt32(maxFrames * frameSamples) {
            // The sender's time has jumped, not passed.
            let at = n &+ ahead
            if let f = frames.removeValue(forKey: at) { return play(f, at: at) }
        }
        conceal(n)
    }

    private func play(_ f: [Int16], at n: UInt32) {
        let step = UInt32(frameSamples)
        var out = f
        next = n &+ step
        noteVoice(f)
        // In steady state `target` − 1 frames wait behind the one that plays.
        let excess = frames.count - (target - 1)
        if excess >= 2 { draining = true } else if excess <= 0 { draining = false }
        sinceCut += 1
        if draining, sinceCut >= (excess > 8 ? 2 : 4), f.count == frameSamples, let g = frames[n &+ step], g.count == frameSamples,
           let short = isQuiet(f) && isQuiet(g) ? Pitch.joined(f, g) : Pitch.shortened(f + g) ?? (sinceCut >= 25 ? Pitch.joined(f, g) : nil) {
            frames.removeValue(forKey: n &+ step)
            noteVoice(g)
            next = n &+ step &+ step
            out = short
            shrunk += 1
            sinceCut = 0
        }
        if var filler { filler.lead(into: &out) }
        filler = nil
        if concealed <= 10 { countGap() }  // longer, and nothing came late: the sender has paused
        concealed = 0
        concealedInSound = 0
        current = out
        history = Array((history + out).suffix(Pitch.span))
    }

    private func conceal(_ n: UInt32) {
        concealed += 1
        concealedSlots.insert(n)
        if concealedSlots.count > 2 * maxFrames {
            concealedSlots = concealedSlots.filter { Int32(bitPattern: n &- $0) <= Int32(maxFrames * frameSamples) }
        }
        if filler == nil { filler = Filler(after: history) }
        if filler!.sounds { concealedInSound += 1 }
        current = filler!.next(frameSamples)
        next = n &+ UInt32(frameSamples)
        if concealed >= maxFrames && frames.isEmpty { restart() }
    }

    private func countGap() {
        lost += concealed
        lostInSound += concealedInSound
        longestGap = max(longestGap, concealed)
        concealed = 0
        concealedInSound = 0
    }

    /// A frame came `lead` frames before its turn.
    private func noteLead(_ lead: Int) {
        guard lead <= maxFrames else { return }
        windowMin = min(windowMin, lead + 1)
        windowMax = max(windowMax, lead + 1)
        windowFrames += 1
        guard windowFrames >= Self.window else { return }
        let spare = windowMin - (minTarget - 1)
        if spare > 0 { target = min(target, windowMin + 1) - max(1, spare / 3) }
        target = max(minTarget, min(target, windowMax + 1))
        resetWindow()
    }

    private func resetWindow() {
        windowFrames = 0
        windowMin = Int.max
        windowMax = 0
    }

    /// Follows the loud parts at once and forgets them over half a minute.
    private func noteVoice(_ f: [Int16]) {
        let e = Self.energy(f)
        voice = e > voice ? voice + (e - voice) * 0.3 : voice * 0.9995
    }

    /// A pause: below about −40 dBFS and 20 dB below the voice, which may itself be faint.
    private func isQuiet(_ f: [Int16]) -> Bool { Self.energy(f) < max(30 * 30, min(330 * 330, voice * 0.01)) }

    private static func energy(_ f: [Int16]) -> Double {
        var sum: Int64 = 0
        for s in f { sum += Int64(s) * Int64(s) }
        return f.isEmpty ? 0 : Double(sum) / Double(f.count)
    }
}

/// Finding the period of a voice, and leaving one out. Times are for 16 kHz.
private enum Pitch {
    static let span = 640              // 40 ms
    private static let compared = 240  // 15 ms
    private static let lags = 40...320 // 2.5–20 ms

    /// The lag at which `x`, from `at`, resembles itself, and how much (−1…1): of those
    /// that are `asGood` as the best, the longest, which spans several periods of a high voice.
    /// `ahead`: compared with what follows, otherwise with what came before.
    static func lag(_ x: [Int16], at: Int, ahead: Bool, asGood: Double) -> (Int, Double) {
        var likenesses = [Double](repeating: 0, count: lags.count)
        x.withUnsafeBufferPointer { x in
            var own = 0.0
            for i in stride(from: 0, to: compared, by: 2) { own += Double(x[at + i]) * Double(x[at + i]) }
            for lag in lags {
                let other = ahead ? at + lag : at - lag
                var cross: Int64 = 0, power: Int64 = 0
                for i in stride(from: 0, to: compared, by: 2) {
                    let b = Int64(x[other + i])
                    cross += Int64(x[at + i]) * b
                    power += b * b
                }
                if own > 0 && power > 0 { likenesses[lag - lags.lowerBound] = Double(cross) / (own * Double(power)).squareRoot() }
            }
        }
        let best = likenesses.max()!
        guard best > 0 else { return (lags.upperBound, 0) }
        let i = likenesses.lastIndex { $0 >= asGood * best }!
        return (lags.lowerBound + i, likenesses[i])
    }

    /// 40 ms without a few periods of the voice in it, or nil where it has none (a consonant).
    static func shortened(_ x: [Int16]) -> [Int16]? {
        guard x.count == span else { return nil }
        let at = (span - lags.upperBound - compared) / 2
        let (lag, likeness) = lag(x, at: at, ahead: true, asGood: 0.97)
        guard likeness > 0.5 else { return nil }
        return Array(x[..<at]) + fade(x[at..<(at + compared)], x[(at + lag)..<(at + lag + compared)]) + Array(x[(at + lag + compared)...])
    }

    /// From one frame into the next in the time of one.
    static func joined(_ f: [Int16], _ g: [Int16]) -> [Int16] { fade(f[...], g[...]) }

    static func fade(_ a: ArraySlice<Int16>, _ b: ArraySlice<Int16>) -> [Int16] {
        let n = Double(a.count)
        return zip(a, b).enumerated().map { i, s in
            let w = (Double(i) + 0.5) / n
            return Int16((Double(s.0) * (1 - w) + Double(s.1) * w).rounded())
        }
    }
}

/// What is heard in a gap: the last period of the voice, again and again, fading out within 80 ms.
private struct Filler {
    private static let length = 1280.0  // samples until silence
    private static let joint = 80       // 5 ms into the voice that follows
    private var period: [Int16] = []
    private var at = 0

    init(after history: [Int16]) {
        guard history.count == Pitch.span else { return }
        let from = Pitch.span - 240
        let (best, likeness) = Pitch.lag(history, at: from, ahead: false, asGood: 0.999)
        let lag = likeness > 0.5 ? best : 320  // no voice: a short period would hum
        period = Array(history.suffix(lag))
        // The end of the period leads into its beginning.
        let q = lag / 4, end = history.count
        period.replaceSubrange((lag - q)..., with: Pitch.fade(history[(end - q)...], history[(end - lag - q)..<(end - lag)]))
    }

    /// Whether it still fills the gap with something that can be heard.
    var sounds: Bool { Double(at) < Self.length && period.contains { abs(Int($0)) > 100 } }

    mutating func next(_ count: Int) -> [Int16] {
        guard !period.isEmpty else { return [Int16](repeating: 0, count: count) }
        return (0..<count).map { _ in
            let gain = max(0, 1 - Double(at) / Self.length)
            defer { at += 1 }
            return Int16(Double(period[at % period.count]) * gain)
        }
    }

    mutating func lead(into out: inout [Int16]) {
        let n = min(Self.joint, out.count)
        out.replaceSubrange(..<n, with: Pitch.fade(next(n)[...], out[..<n]))
    }
}
