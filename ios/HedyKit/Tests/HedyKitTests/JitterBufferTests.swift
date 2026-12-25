import Foundation
import Testing
@testable import HedyKit

/// Plays a simulated network into a JitterBuffer. Frame i is sent at i·20 ms
/// and reaches the buffer at `arrival(i)` ms; one 20 ms frame is played per
/// tick until the last frame has played. Frame i carries 16384 + i (loud).
private struct Simulation {
    let jb = JitterBuffer(frameSamples: 320)
    var played: [Int] = []    // value of each played frame, 0 for concealment or silence
    var depths: [Int] = []    // frames waiting after each tick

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
            let v = Int((out[160] * 32768).rounded())  // past the 5 ms that lead over from a concealment
            played.append(!jb.concealing && v >= 16384 ? v : 0)
            depths.append(jb.delayFrames)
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
        #expect(r.count >= 400 - s.jb.shrunk)      // but for the periods left out to shrink the delay
        #expect(s.jb.skipped == 0)
        #expect(s.concealedAfterStart <= 3)        // only the first stall is heard
    }

    /// The same stall every 3 seconds: after the first, nothing is concealed.
    @Test func repeatedStallsAfterTheFirstAreNotHeard() {
        var s = Simulation()
        let stalls = stride(from: 1000, to: 20000, by: 3000).map { (at: $0, ms: 100) }
        s.run(frames: 1000) { wifi($0, stalls: stalls) }
        let r = s.real
        #expect(r == r.sorted() && Set(r).count == r.count && r.count >= 1000 - s.jb.shrunk)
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
        #expect(r == r.sorted() && Set(r).count == r.count && r.count >= 800 - s.jb.shrunk)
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
        s.run(frames: 12000) { wifi($0, stalls: [(2000, 160)]) }
        #expect(s.jb.stretched == 1)
        #expect(s.depths[1500] >= 7)               // kept for a while: the next stall is as likely
        #expect(s.depths[11000] <= 3)
        let r = s.real
        #expect(r == r.sorted() && Set(r).count == r.count)
        #expect(r.count >= 12000 - s.jb.shrunk)    // only the periods left out are missing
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

    /// A stall longer than the largest delay: what was said meanwhile is heard
    /// late but whole, and the time is won back by playing faster.
    @Test func longStallLosesNothingAndIsWonBack() {
        var s = Simulation()
        s.run(frames: 1500) { wifi($0, stalls: [(2000, 900)]) }
        #expect(s.jb.skipped == 0 && s.jb.late == 0 && s.jb.stretched == 1)
        let r = s.real
        #expect(r == r.sorted() && r.count >= 1500 - s.jb.shrunk)
        #expect(zip(r, r.dropFirst()).allSatisfy { $1 - $0 <= 2 })   // no hole anywhere
        #expect(s.jb.longestGap >= 40)
        #expect(s.depths[600] <= 21)               // back at the largest delay within 10 s
    }

    /// Beyond 1.5 s playout jumps ahead: the delay stays bounded.
    @Test func veryLongStallJumpsAhead() {
        var s = Simulation()
        s.run(frames: 1500) { wifi($0, stalls: [(2000, 4000)]) }
        #expect(s.jb.peakFrames <= 75 && s.jb.skipped > 100)
        #expect(s.played.suffix(150).filter { $0 > 0 }.count >= 140)
    }

    /// Single frames that never arrive leave neither a click nor a hole in a steady voice.
    @Test func lostFrameIsFilledWithTheVoice() {
        let jb = JitterBuffer(frameSamples: 320)
        func voice(_ i: Int) -> [Int16] { (0..<320).map { Int16(8000 * sin(2 * .pi * 137 * Double(i * 320 + $0) / 16000)) } }
        var heard: [Float] = [], out = [Float](repeating: 0, count: 320)
        for i in 0..<100 {
            if i % 20 != 10 { jb.insert(timestamp: UInt32(i * 320), pcm: voice(i)) }
            out.withUnsafeMutableBufferPointer { jb.read(into: $0) }
            heard += out
        }
        heard = Array(heard[1000...])
        #expect(jb.lost == 5 && jb.lostInSound == 5)
        let step = zip(heard, heard.dropFirst()).map { abs($1 - $0) }.max()!
        #expect(step < 0.03)                       // the tone itself moves by 0.013
        for a in stride(from: 0, to: heard.count - 320, by: 160) { #expect(heard[a..<(a + 320)].map(abs).max()! > 0.15) }
    }

    /// Winning back time in a voice leaves out whole periods: no click, same pitch.
    @Test func playingFasterKeepsTheVoiceSmooth() {
        let jb = JitterBuffer(frameSamples: 320)
        func voice(_ i: Int) -> [Int16] { (0..<320).map { Int16(8000 * sin(2 * .pi * 137 * Double(i * 320 + $0) / 16000)) } }
        var heard: [Float] = [], out = [Float](repeating: 0, count: 320)
        out.withUnsafeMutableBufferPointer { jb.read(into: $0) }
        for i in 0..<40 { jb.insert(timestamp: UInt32(i * 320), pcm: voice(i)) }
        for i in 40..<340 {
            jb.insert(timestamp: UInt32(i * 320), pcm: voice(i))
            out.withUnsafeMutableBufferPointer { jb.read(into: $0) }
            heard += out
        }
        #expect(jb.shrunk > 30 && jb.delayFrames <= 4 && jb.lost == 0 && jb.skipped == 0)
        #expect(zip(heard, heard.dropFirst()).map { abs($1 - $0) }.max()! < 0.02)
    }

    /// A faint voice is no pause: its syllables are not left out.
    @Test func faintVoiceIsNotTakenForAPause() {
        let jb = JitterBuffer(frameSamples: 320)
        var g = SystemRandomNumberGenerator(), out = [Float](repeating: 0, count: 320)
        out.withUnsafeMutableBufferPointer { jb.read(into: $0) }
        // Noise has no period to leave out; at 200 it is below the old threshold for silence.
        for i in 0..<60 { jb.insert(timestamp: UInt32(i * 320), pcm: (0..<320).map { _ in Int16.random(in: -200...200, using: &g) }) }
        for _ in 0..<50 { out.withUnsafeMutableBufferPointer { jb.read(into: $0) } }
        #expect(jb.shrunk <= 2)
    }

    /// After a stall the delay to be kept is long. One short word after a pause is
    /// heard all the same, before anything else comes, and a pause is no loss.
    @Test func shortWordAfterAPauseIsNotHeldBack() {
        var s = Simulation()
        // Talk with a stall of 600 ms; 4 s of nothing; a word of 300 ms; 6 s of nothing; talk.
        let there = (0..<1000).filter { $0 < 200 || (400..<415).contains($0) || $0 >= 715 }
        s.run(frames: 1000) { there.contains($0) ? wifi($0, stalls: [(2000, 600)]) : Int.max }
        let word = s.played.firstIndex { $0 >= 16384 + 400 }!
        #expect(word <= 400 + 25)
        #expect(s.real.filter { (400..<415).contains($0) }.count >= 14)
        #expect(s.real.filter { (715..<765).contains($0) }.count >= 40)
        #expect(s.jb.lost < 40 && s.jb.longestGap < 40 && s.jb.skipped == 0)
    }

    /// The delay kept for the next stall goes also when the far end pauses often.
    @Test func delayIsWonBackInATalkWithPauses() {
        var s = Simulation()
        s.run(frames: 15000) { $0 % 250 >= 200 ? Int.max : wifi($0, stalls: [(2000, 600)]) }  // 4 s of talk, 1 s without packets
        #expect(s.depths[1190] > 5)
        #expect(s.depths[14150] <= 4)
    }

    /// Audio that came before the audio unit ran does not become delay.
    @Test func whatCameBeforeTheFirstReadIsNotKept() {
        let jb = JitterBuffer(frameSamples: 320)
        for i in 0..<60 { jb.insert(timestamp: UInt32(i * 320), pcm: [Int16](repeating: 1000, count: 320)) }
        var out = [Float](repeating: 0, count: 320)
        out.withUnsafeMutableBufferPointer { jb.read(into: $0) }
        #expect(jb.delayFrames == 2 && jb.skipped == 0)
    }

    /// The timestamps jump although no time has passed, forwards or backwards: heard again within half a second.
    @Test(arguments: [UInt32(5000 * 320), UInt32(bitPattern: Int32(-5000 * 320))]) func senderThatStartsAgainIsHeard(jump: UInt32) {
        let jb = JitterBuffer(frameSamples: 320)
        var out = [Float](repeating: 0, count: 320), silent = 0
        for i in 0..<400 {
            let ts = UInt32(100_000_000) &+ UInt32(i * 320) &+ (i >= 200 ? jump : 0)
            jb.insert(timestamp: ts, pcm: [Int16](repeating: 9000, count: 320))
            out.withUnsafeMutableBufferPointer { jb.read(into: $0) }
            if i >= 200, jb.concealing || out[160] < 0.2 { silent += 1 }
        }
        #expect(silent < 25)
        #expect(out[160] > 0.2 && jb.delayFrames <= 4)
    }
}
