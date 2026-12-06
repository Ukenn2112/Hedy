import Foundation

/// Adaptive playout buffer of decoded 20 ms frames, keyed by RTP-style timestamp.
///
/// The delay follows the network. Wi-Fi stalls deliver a run of frames late
/// and together; by then their slots were concealed. Instead of dropping them,
/// playout steps back to the first of them and plays the real audio: the
/// delay grows by the length of the stall, so the next stall of that size is
/// absorbed. A late frame whose neighbours did play (reordering) is dropped,
/// as replaying would repeat them. When the buffer has had slack for a while,
/// one quiet frame is skipped and the delay shrinks by 20 ms, down to
/// `targetFrames`. Up to 320 ms: Wi-Fi to the iPhone was seen holding
/// packets back 280 ms.
public final class JitterBuffer: @unchecked Sendable {
    public let frameSamples: Int
    private let lock = NSLock()
    private var frames: [UInt32: [Int16]] = [:]
    private var next: UInt32?          // timestamp of the next frame to play
    private var playing = false
    private var current: [Int16] = []
    private var offset = 0
    private var last: [Int16] = []
    private var concealed = 0
    private let minTarget: Int         // frames to buffer before (re)starting
    private let maxTarget: Int         // most delay the buffer grows to
    private let maxFrames: Int
    private var target: Int
    /// Timestamps of recently concealed slots: a late run may replace them.
    private var concealedSlots: [UInt32] = []
    // Shrinking: the fewest frames waiting at a playout over the window.
    private static let window = 150    // 3 s
    private var windowFrames = 0
    private var windowMin = Int.max
    private var shrinkWait = 0         // frames waited for a quiet one to skip
    private var shrinking = false

    public private(set) var late = 0
    public private(set) var lost = 0
    /// Times playout stepped back to play a late run (the delay grew).
    public private(set) var stretched = 0
    /// Frames skipped to bring the delay back down.
    public private(set) var shrunk = 0
    /// Largest number of frames waiting to play during the call.
    public private(set) var peakFrames = 0

    /// Current playout delay in frames (waiting frames, not counting the one playing).
    public var delayFrames: Int { lock.withLock { frames.count } }

    public init(frameSamples: Int = 320, targetFrames: Int = 3, maxTargetFrames: Int = 16) {
        self.frameSamples = frameSamples
        minTarget = targetFrames
        maxTarget = max(targetFrames, maxTargetFrames)
        maxFrames = maxTarget + 4
        target = targetFrames
    }

    /// Drops the buffered audio (the audio unit restarted); keeps what was
    /// learned about the network.
    public func reset() {
        lock.withLock {
            frames.removeAll(); next = nil; playing = false; current = []; offset = 0; concealed = 0
            concealedSlots.removeAll(); resetWindow()
        }
    }

    public func insert(timestamp: UInt32, pcm: [Int16]) {
        lock.withLock {
            if let n = next, Int32(bitPattern: timestamp &- n) < 0 {
                guard stepBack(to: timestamp, from: n) else { late += 1; return }
            }
            frames[timestamp] = pcm
            if next == nil { next = timestamp }
            if frames.count > maxFrames, let n = next {
                // Far more than the largest delay (a long stall flushed at
                // once): skip ahead to keep `target` frames.
                let sorted = frames.keys.sorted { Int32(bitPattern: $0 &- n) < Int32(bitPattern: $1 &- n) }
                for k in sorted.prefix(frames.count - target) { frames.removeValue(forKey: k) }
                next = sorted[sorted.count - frames.count]
                concealedSlots.removeAll()
            }
            peakFrames = max(peakFrames, frames.count)
            if !playing && frames.count >= target { playing = true }
        }
    }

    /// A frame for `timestamp` arrived after playout passed it (at `n`). If
    /// every slot from it up to `n` was concealed, the run was delayed, not
    /// lost: play it after all, which adds its length to the delay.
    private func stepBack(to timestamp: UInt32, from n: UInt32) -> Bool {
        let behind = Int(n &- timestamp) / frameSamples
        guard behind > 0, frames.count + behind <= maxTarget else { return false }
        for k in 0..<behind where !concealedSlots.contains(timestamp &+ UInt32(k * frameSamples)) {
            return false
        }
        concealedSlots.removeAll { Int32(bitPattern: $0 &- timestamp) >= 0 }
        next = timestamp
        concealed = 0
        stretched += 1
        target = min(maxTarget, max(target, frames.count + behind))
        resetWindow()
        return true
    }

    /// Fills `out` with float samples (−1…1); called from the audio render thread.
    public func read(into out: UnsafeMutableBufferPointer<Float>) {
        lock.withLock {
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
        guard playing, let n = next else { current = [Int16](repeating: 0, count: frameSamples); return }
        if var f = frames.removeValue(forKey: n) {
            var at = n
            if shrinkDue(), let following = frames[n &+ UInt32(frameSamples)],
               Self.quiet(f) || shrinkWait >= 100 {
                // Skip this frame: 20 ms less delay, on a quiet frame if one comes within 2 s.
                frames.removeValue(forKey: n &+ UInt32(frameSamples))
                f = following
                at = n &+ UInt32(frameSamples)
                shrunk += 1
                target = max(minTarget, target - 1)
                shrinking = false
                shrinkWait = 0
            }
            current = f
            last = f
            concealed = 0
            next = at &+ UInt32(frameSamples)
        } else {
            lost += 1
            concealed += 1
            concealedSlots.append(n)
            if concealedSlots.count > maxTarget { concealedSlots.removeFirst(concealedSlots.count - maxTarget) }
            // Repeat the last frame, fading out, then silence; rebuffer after a long gap.
            let gain = concealed <= 2 ? 0.5 / Double(concealed) : 0
            current = last.isEmpty ? [Int16](repeating: 0, count: frameSamples) : last.map { Int16(Double($0) * gain) }
            if concealed > 10 && frames.isEmpty {
                playing = false; self.next = nil; concealedSlots.removeAll(); resetWindow()
                return
            }
            next = n &+ UInt32(frameSamples)
        }
        noteDepth()
    }

    /// After a window in which more frames than the minimum always waited.
    private func shrinkDue() -> Bool {
        if shrinking { shrinkWait += 1 }
        return shrinking
    }

    private func noteDepth() {
        windowMin = min(windowMin, frames.count)
        windowFrames += 1
        guard windowFrames >= Self.window else { return }
        // Steady state keeps minTarget - 1 frames waiting behind the one playing.
        if windowMin > minTarget - 1 && !shrinking { shrinking = true; shrinkWait = 0 }
        resetWindow()
    }

    private func resetWindow() {
        windowFrames = 0
        windowMin = Int.max
    }

    /// Below about −40 dBFS: skipping it is not heard.
    private static func quiet(_ f: [Int16]) -> Bool {
        var sum: Int64 = 0
        for s in f { sum += Int64(s) * Int64(s) }
        return f.isEmpty || sum / Int64(f.count) < 330 * 330
    }
}
