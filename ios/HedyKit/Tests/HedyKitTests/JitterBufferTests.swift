import Foundation
import Testing
@testable import HedyKit

/// Plays a simulated network into a JitterBuffer. Frame i is sent at i·20 ms
/// and reaches the buffer at `arrival(i)` ms; one 20 ms frame is played per
/// tick until the last frame has played. Frame i carries 16384 + i (loud);
/// concealment plays at most half of a frame, so the output tells real audio
/// (>= 16384) from concealment.
private struct Simulation {
    let jb = JitterBuffer(frameSamples: 320)
    var played: [Int] = []    // value of each played frame, 0 for concealment or silence

    mutating func run(frames: Int, arrival: (Int) -> Int) {
        var pending = (0..<frames).map { (at: arrival($0), index: $0) }.filter { $0.at != Int.max }
        pending.sort { $0.at < $1.at || ($0.at == $1.at && $0.index < $1.index) }
        var out = [Float](repeating: 0, count: 320)
        var p = 0
        for tick in 0..<(frames * 3) {
            while p < pending.count, pending[p].at <= tick * 20 {
                let i = pending[p].index
                jb.insert(timestamp: UInt32(i * 320), pcm: [Int16](repeating: Int16(16384 + i), count: 320))
                p += 1
            }
            out.withUnsafeMutableBufferPointer { jb.read(into: $0) }
            let v = Int((out[0] * 32768).rounded())
            played.append(v >= 16384 ? v : 0)
            if p == pending.count && jb.delayFrames == 0 && v == 16384 + (pending.map(\.index).max() ?? 0) { break }
        }
    }

    var real: [Int] { played.filter { $0 > 0 }.map { $0 - 16384 } }
    var concealedAfterStart: Int { played.drop { $0 == 0 }.filter { $0 == 0 }.count }
}

/// Wi-Fi: packets queue during a stall and arrive together, in order, when it ends.
private func wifi(_ i: Int, stalls: [(at: Int, ms: Int)]) -> Int {
    let sent = i * 20
    for s in stalls where sent >= s.at && sent < s.at + s.ms { return s.at + s.ms + 5 }
    return sent + 5
}

@Suite struct JitterBufferTests {
    @Test func steadyNetworkKeepsTheMinimumDelay() {
        var s = Simulation()
        s.run(frames: 500) { $0 * 20 + 5 }
        #expect(s.jb.lost == 0 && s.jb.late == 0 && s.jb.stretched == 0)
        #expect(s.real == Array(0..<500))
        #expect(s.jb.peakFrames <= 4)
    }

    /// A 100 ms stall: heard once (concealed), then nothing is dropped and the
    /// delay has grown; an identical stall later is absorbed without a gap.
    @Test func stallGrowsTheDelayAndTheNextOneIsAbsorbed() {
        var s = Simulation()
        s.run(frames: 400) { wifi($0, stalls: [(2000, 100), (6000, 100)]) }
        #expect(s.jb.late == 0)                    // the delayed run was played, not dropped
        #expect(s.jb.stretched == 1)
        let r = s.real                             // every frame, once, in order,
        #expect(r == r.sorted() && Set(r).count == r.count)
        #expect(r.count == 400 - s.jb.shrunk)      // but those skipped to shrink the delay
        #expect(s.concealedAfterStart <= 3)        // only the first stall is heard
    }

    /// The same stall every 3 seconds: after the first, nothing is concealed.
    @Test func repeatedStallsAfterTheFirstAreNotHeard() {
        var s = Simulation()
        let stalls = stride(from: 1000, to: 20000, by: 3000).map { (at: $0, ms: 100) }
        s.run(frames: 1000) { wifi($0, stalls: stalls) }
        let r = s.real
        #expect(r == r.sorted() && Set(r).count == r.count && r.count == 1000 - s.jb.shrunk)
        #expect(s.jb.late == 0)
        #expect(s.concealedAfterStart <= 3)
    }

    /// Before: a fixed 60 ms buffer dropped every frame of a 100 ms stall that
    /// arrived after its slot. Stalls growing to 180 ms are followed up to the
    /// largest delay, each heard at most once.
    @Test func growingStallsAreFollowed() {
        var s = Simulation()
        s.run(frames: 800) { wifi($0, stalls: [(2000, 60), (5000, 100), (8000, 140), (11000, 180), (14000, 180)]) }
        #expect(s.jb.late == 0)
        let r = s.real
        #expect(r == r.sorted() && Set(r).count == r.count && r.count == 800 - s.jb.shrunk)
        #expect(s.concealedAfterStart <= 12)
    }

    /// A single frame overtaken by the next ones (reordering) is dropped, not
    /// replayed together with its neighbours.
    @Test func reorderedFrameIsDroppedWithoutRepeating() {
        var s = Simulation()
        s.run(frames: 300) { $0 == 100 ? 100 * 20 + 85 : $0 * 20 + 5 }
        #expect(s.jb.stretched == 0)
        #expect(s.jb.late == 1)
        let r = s.real
        #expect(Set(r).count == r.count && r == r.sorted())
        #expect(!r.contains(100))
    }

    /// After a stall, a calm network brings the delay back down to the minimum.
    @Test func delayShrinksBackWhenTheNetworkCalms() {
        var s = Simulation()
        s.run(frames: 2500) { wifi($0, stalls: [(2000, 160)]) }
        #expect(s.jb.stretched == 1)
        #expect(s.jb.shrunk >= 5)
        let r = s.real
        #expect(r == r.sorted() && Set(r).count == r.count)
        #expect(r.count >= 2500 - s.jb.shrunk)     // only the skipped frames are missing
    }

    /// An announcement with pauses (no packets, the timestamps jump over
    /// them, as the gateway now sends it): every frame plays, none late.
    @Test func pausedStreamWithTimestampJumpsPlaysEverything() {
        var s = Simulation()
        let talking = (0..<1500).filter { ($0 / 50) % 3 != 2 }  // 1 s on, 0.5 s off
        s.run(frames: 1500) { talking.contains($0) ? $0 * 20 + 5 : Int.max }
        #expect(s.jb.late == 0 && s.jb.stretched == 0)
        let r = s.real
        #expect(Set(r).count == r.count && r == r.sorted())
        #expect(r.count >= talking.count - s.jb.shrunk - 1)
    }

    /// A stall longer than the largest delay is not chased: the delay stays
    /// bounded and playout recovers.
    @Test func longStallDoesNotGrowPastTheMaximum() {
        var s = Simulation()
        s.run(frames: 600) { wifi($0, stalls: [(2000, 900)]) }
        #expect(s.jb.peakFrames <= 20)
        let tail = s.played.suffix(150)
        #expect(tail.filter { $0 > 0 }.count >= 140)
    }
}
