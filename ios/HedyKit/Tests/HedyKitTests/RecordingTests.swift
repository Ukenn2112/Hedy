import AVFoundation
import Foundation
import Testing
@testable import HedyKit

@Suite struct SampleRingTests {
    @Test func wrapsAroundAndKeepsOrder() {
        let ring = SampleRing(minimumCapacity: 6)
        #expect(ring.capacity == 8)
        var out = [Float](repeating: 0, count: 8)
        var next: Float = 0
        var expected: Float = 0
        for _ in 0..<20 {
            let chunk = (0..<5).map { _ -> Float in next += 1; return next }
            #expect(chunk.withUnsafeBufferPointer { ring.write($0) } == 5)
            #expect(ring.available == 5)
            let n = out.withUnsafeMutableBufferPointer { ring.read(into: $0) }
            #expect(n == 5)
            for v in out.prefix(n) { expected += 1; #expect(v == expected) }
        }
        #expect(ring.available == 0 && ring.dropped == 0)
    }

    @Test func dropsWhatDoesNotFit() {
        let ring = SampleRing(minimumCapacity: 4)
        let data: [Float] = [1, 2, 3, 4, 5, 6]
        #expect(data.withUnsafeBufferPointer { ring.write($0) } == 4)
        #expect(ring.dropped == 2)
        var out = [Float](repeating: 0, count: 2)
        #expect(out.withUnsafeMutableBufferPointer { ring.read(into: $0) } == 2)
        #expect(out == [1, 2])
        ring.discardAll()
        #expect(ring.available == 0)
    }

    @Test func concurrentProducerConsumer() async {
        let ring = SampleRing(minimumCapacity: 1024)
        let total = 200_000
        let producer = Task.detached {
            var v: Float = 0
            var chunk = [Float](repeating: 0, count: 160)
            var sent = 0
            while sent < total {
                for i in 0..<160 { v += 1; chunk[i] = v }
                var off = 0
                while off < 160 {
                    off += chunk.withUnsafeBufferPointer { ring.write(UnsafeBufferPointer(rebasing: $0[off...])) }
                    if off < 160 { await Task.yield() }
                }
                sent += 160
            }
        }
        var out = [Float](repeating: 0, count: 300)
        var expected: Float = 0
        var ok = true
        var received = 0
        while received < total {
            let n = out.withUnsafeMutableBufferPointer { ring.read(into: $0) }
            for v in out.prefix(n) { expected += 1; if v != expected { ok = false } }
            received += n
            if n == 0 { await Task.yield() }
        }
        await producer.value
        // Every sample arrives once and in order (a full ring refuses, the producer retries).
        #expect(ok)
        #expect(ring.available == 0)
    }
}

@Suite struct RecordingToneTests {
    @Test func shapeAndLevel() {
        let rate = 16000.0
        let t = RecordingTone.samples(sampleRate: rate)
        #expect(t.count == Int(RecordingTone.seconds * rate))
        let peak = t.map(abs).max() ?? 0
        #expect(peak <= RecordingTone.peak && peak > RecordingTone.peak * 0.98)
        // Gentle edges: the ramps start and end near zero.
        #expect(abs(t.first!) < 0.001 && abs(t.last!) < 0.02)
        // First beep 440 Hz, second 880 Hz, silence between.
        let beep = Int(RecordingTone.beepSeconds * rate), gap = Int(RecordingTone.gapSeconds * rate)
        let first = Array(t[0..<beep]), second = Array(t[(beep + gap)...])
        #expect(t[beep..<(beep + gap)].allSatisfy { $0 == 0 })
        #expect(power(first, 440, rate) > 50 * power(first, 880, rate))
        #expect(power(second, 880, rate) > 50 * power(second, 440, rate))
    }

    @Test func tapMixesToneIntoBothDirectionsOnce() {
        let tap = AudioTap(sampleRate: 16000)
        var buf = [Float](repeating: 0, count: 160)
        buf.withUnsafeMutableBufferPointer { tap.processUplink($0) }
        #expect(buf.allSatisfy { $0 == 0 })
        tap.playTone()
        let tone = RecordingTone.samples(sampleRate: 16000)
        var up: [Float] = [], down: [Float] = []
        for _ in 0..<50 {
            var u = [Float](repeating: 0, count: 160), d = [Float](repeating: 0.5, count: 160)
            u.withUnsafeMutableBufferPointer { tap.processUplink($0) }
            d.withUnsafeMutableBufferPointer { tap.processDownlink($0) }
            up += u
            down += d.map { $0 - 0.5 }
        }
        #expect(Array(up.prefix(tone.count)) == tone)
        #expect(up.dropFirst(tone.count).allSatisfy { $0 == 0 })
        #expect(zip(down.prefix(tone.count), tone).allSatisfy { abs($0 - $1) < 1e-6 })
        // Not recording: nothing reaches the rings.
        #expect(tap.uplink.available == 0 && tap.downlink.available == 0)
    }

    private func power(_ x: [Float], _ f: Double, _ rate: Double) -> Double {
        // Goertzel.
        let k = 2 * cos(2 * Double.pi * f / rate)
        var s1 = 0.0, s2 = 0.0
        for v in x { let s = Double(v) + k * s1 - s2; s2 = s1; s1 = s }
        return s1 * s1 + s2 * s2 - k * s1 * s2
    }
}

@Suite struct CallMixerTests {
    @Test func pacing() {
        #expect(CallMixer.framesToWrite(uplink: 320, downlink: 480, maxSkew: 8000, final: false) == 320)
        #expect(CallMixer.framesToWrite(uplink: 320, downlink: 480, maxSkew: 8000, final: true) == 480)
        // One side stalled: write the other against silence, keeping half the skew.
        #expect(CallMixer.framesToWrite(uplink: 0, downlink: 9000, maxSkew: 8000, final: false) == 5000)
        #expect(CallMixer.framesToWrite(uplink: 0, downlink: 0, maxSkew: 8000, final: true) == 0)
    }

    @Test func mixesPadsAndClamps() {
        let a: [Float] = [0.25, 0.75, -0.75, 0.1]
        let b: [Float] = [0.25, 0.5, -0.5]
        var out = [Float](repeating: 9, count: 4)
        a.withUnsafeBufferPointer { a in b.withUnsafeBufferPointer { b in out.withUnsafeMutableBufferPointer { CallMixer.mix(a, b, into: $0) } } }
        #expect(out == [0.5, 1, -1, 0.1])
    }
}

@Suite struct CallRecorderTests {
    /// Feeds two seconds of a simulated call through a tap (10 ms callbacks, as
    /// the audio unit would), records it with the tone, and reads the m4a back.
    @Test(arguments: [16000.0, 48000.0])
    func writesReadableM4A(rate: Double) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("hedy-test-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        let tap = AudioTap(sampleRate: rate)
        let recorder = try CallRecorder(url: url, tap: tap)
        recorder.start(tone: true)
        tap.queue.sync {} // started
        #expect(tap.isRecording)
        let block = Int(rate / 100)
        let seconds = 2.0
        var phase = 0.0
        for n in 0..<Int(seconds * 100) {
            var u = [Float](repeating: 0, count: block)
            var d = [Float](repeating: 0, count: block)
            if n >= 100 { // the far end talks in the second half
                for i in 0..<block { d[i] = Float(0.3 * sin(phase)); phase += 2 * .pi * 300 / rate }
            }
            u.withUnsafeMutableBufferPointer { tap.processUplink($0) }
            d.withUnsafeMutableBufferPointer { tap.processDownlink($0) }
            if n % 10 == 0 { try await Task.sleep(for: .milliseconds(5)) }
        }
        let result = try await recorder.stop()
        #expect(!tap.isRecording)
        #expect(result.interruption == nil)
        #expect(abs(result.duration - seconds) < 0.05)
        #expect(result.bytes > 1000)
        let again = try await recorder.stop()
        #expect(again == result)

        let file = try AVAudioFile(forReading: url)
        #expect(file.fileFormat.sampleRate == rate)
        #expect(file.fileFormat.channelCount == 1)
        #expect(file.fileFormat.settings[AVFormatIDKey] as? UInt32 == kAudioFormatMPEG4AAC)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let pcm = Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
        func rms(_ from: Double, _ to: Double) -> Float {
            let s = pcm[Int(from * rate)..<min(pcm.count, Int(to * rate))]
            return (s.reduce(0) { $0 + $1 * $1 } / Float(s.count)).squareRoot()
        }
        // Tone (≈ −21 dB RMS = 0.089) where both sides carry it, then silence, then the far end (0.3 / √2 ≈ 0.21).
        #expect(rms(0.03, 0.13) > 0.1)
        #expect(rms(0.6, 0.95) < 0.01)
        #expect(abs(rms(1.1, 1.9) - 0.212) < 0.04)
    }

    @Test func emptyRecordingLeavesNoFile() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("hedy-test-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        let recorder = try CallRecorder(url: url, tap: AudioTap(sampleRate: 16000))
        recorder.start(tone: false)
        await #expect(throws: RecordingError.empty) { try await recorder.stop() }
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func nextRecorderStartsAfterPreviousFinished() async throws {
        let tap = AudioTap(sampleRate: 16000)
        let urls = (0..<2).map { _ in FileManager.default.temporaryDirectory.appendingPathComponent("hedy-test-\(UUID().uuidString).m4a") }
        defer { for u in urls { try? FileManager.default.removeItem(at: u) } }
        let first = try CallRecorder(url: urls[0], tap: tap)
        first.start(tone: false)
        tap.queue.sync {}
        feed(tap, seconds: 1)
        first.stop { _ in }
        // Started at once, but only after `first` drained its share.
        let second = try CallRecorder(url: urls[1], tap: tap)
        second.start(tone: false)
        tap.queue.sync {}
        #expect(tap.isRecording)
        feed(tap, seconds: 0.5)
        let a = try await first.stop(), b = try await second.stop()
        #expect(abs(a.duration - 1) < 0.05)
        #expect(abs(b.duration - 0.5) < 0.05)
    }

    private func feed(_ tap: AudioTap, seconds: Double) {
        let block = Int(tap.sampleRate / 100)
        for _ in 0..<Int(seconds * 100) {
            var u = [Float](repeating: 0.1, count: block), d = [Float](repeating: 0.1, count: block)
            u.withUnsafeMutableBufferPointer { tap.processUplink($0) }
            d.withUnsafeMutableBufferPointer { tap.processDownlink($0) }
        }
    }
}
