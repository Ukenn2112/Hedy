import AudioToolbox
import AVFoundation
import Foundation
import Synchronization

public enum CallAudioError: Error {
    case noVoiceProcessingUnit
    case audioUnit(String, OSStatus)
}

/// Microphone → 16 kHz Int16 frames, and jitter buffer → speaker, through Apple's
/// VoiceProcessingIO audio unit (echo cancellation, AGC, noise suppression).
///
/// The unit runs directly at the call's sample rate (it resamples internally) and
/// keeps running across route changes, unlike AVAudioEngine's voice processing,
/// which stops on every configuration change while a call owns the audio session.
public final class CallAudio: @unchecked Sendable {
    public let sampleRate: Double
    public let frameSamples: Int
    public let jitter: JitterBuffer
    /// Recording tap and tone mixer; sees exactly what is sent and played.
    public let tap: AudioTap?
    private let onFrame: @Sendable ([Int16]) -> Void
    private let lock = NSLock()

    private var unit: AudioUnit?
    private var micBuffer: UnsafeMutablePointer<Float>
    private let micCapacity = 4096
    private var pending: [Int16] = []
    private let _muted = Atomic<Bool>(false)

    private let renders = Counter()
    private let captures = Counter()
    public private(set) var running = false

    public var muted: Bool {
        get { _muted.load(ordering: .relaxed) }
        set { _muted.store(newValue, ordering: .relaxed) }
    }

    public var diagnostics: String { "unit \(running ? "running" : "stopped") renders \(renders.value) captures \(captures.value)" }

    public init(sampleRate: Double = 16000, frameSamples: Int = 320, jitter: JitterBuffer, tap: AudioTap? = nil, onFrame: @escaping @Sendable ([Int16]) -> Void) {
        self.sampleRate = sampleRate
        self.frameSamples = frameSamples
        self.jitter = jitter
        self.tap = tap
        self.onFrame = onFrame
        micBuffer = .allocate(capacity: micCapacity)
        pending.reserveCapacity(frameSamples * 4)
    }

    deinit {
        stop()
        micBuffer.deallocate()
    }

    /// On iOS call this only after the system activated the audio session
    /// (LiveCommunicationKit/CallKit `didActivate`).
    public func start() throws {
        guard !running else { return }
        var desc = AudioComponentDescription(componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_VoiceProcessingIO,
                                             componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &desc) else { throw CallAudioError.noVoiceProcessingUnit }
        var newUnit: AudioUnit?
        try check("new", AudioComponentInstanceNew(component, &newUnit))
        guard let unit = newUnit else { throw CallAudioError.noVoiceProcessingUnit }
        do {
            try configure(unit)
            try check("initialize", AudioUnitInitialize(unit))
            self.unit = unit
            try check("start", AudioOutputUnitStart(unit))
        } catch {
            AudioComponentInstanceDispose(unit)
            self.unit = nil
            throw error
        }
        running = true
        HedyLog.log("audio: voice processing unit started at \(Int(sampleRate)) Hz")
    }

    public func stop() {
        guard let unit else { return }
        AudioOutputUnitStop(unit)
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
        self.unit = nil
        running = false
        lock.withLock { pending.removeAll(keepingCapacity: true) }
        jitter.reset()
    }

    private func configure(_ unit: AudioUnit) throws {
        let input: AudioUnitElement = 1, output: AudioUnitElement = 0
        var one: UInt32 = 1
        try check("enable input", AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, input, &one, 4))
        try check("enable output", AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, output, &one, 4))

        var format = AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0)
        let size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        // What we read from the microphone, and what we hand to the speaker.
        try check("mic format", AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, input, &format, size))
        try check("speaker format", AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, output, &format, size))
        var maxFrames = UInt32(micCapacity)
        AudioUnitSetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maxFrames, 4)

        let ref = Unmanaged.passUnretained(self).toOpaque()
        var inputCallback = AURenderCallbackStruct(inputProc: { ref, flags, ts, bus, frames, _ in
            Unmanaged<CallAudio>.fromOpaque(ref).takeUnretainedValue().captureMic(flags, ts, bus, frames)
        }, inputProcRefCon: ref)
        try check("input callback", AudioUnitSetProperty(unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, input,
                                                         &inputCallback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)))
        var renderCallback = AURenderCallbackStruct(inputProc: { ref, _, _, _, frames, abl in
            Unmanaged<CallAudio>.fromOpaque(ref).takeUnretainedValue().renderSpeaker(frames, abl)
        }, inputProcRefCon: ref)
        try check("render callback", AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, output,
                                                          &renderCallback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)))
    }

    private func check(_ what: String, _ status: OSStatus) throws {
        guard status == noErr else {
            HedyLog.log("audio: \(what) failed (\(status))")
            throw CallAudioError.audioUnit(what, status)
        }
    }

    // MARK: Real-time callbacks

    private func renderSpeaker(_ frames: UInt32, _ abl: UnsafeMutablePointer<AudioBufferList>?) -> OSStatus {
        renders.add()
        guard let abl else { return noErr }
        for (n, buf) in UnsafeMutableAudioBufferListPointer(abl).enumerated() {
            guard let data = buf.mData else { continue }
            let samples = UnsafeMutableBufferPointer(start: data.assumingMemoryBound(to: Float.self), count: Int(frames))
            jitter.read(into: samples)
            // The far end as heard (+ the recording tone); the format is mono, one buffer.
            if n == 0 { tap?.processDownlink(samples) }
        }
        return noErr
    }

    private func captureMic(_ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>, _ ts: UnsafePointer<AudioTimeStamp>,
                            _ bus: UInt32, _ frames: UInt32) -> OSStatus {
        guard let unit, Int(frames) <= micCapacity else { return noErr }
        captures.add()
        var abl = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: frames * 4, mData: micBuffer))
        let status = AudioUnitRender(unit, flags, ts, bus, frames, &abl)
        guard status == noErr else { return status }
        let samples = UnsafeMutableBufferPointer(start: micBuffer, count: Int(frames))
        if _muted.load(ordering: .relaxed) { samples.update(repeating: 0) }
        // What is sent: muted mic as silence, plus the recording tone.
        tap?.processUplink(samples)
        var out: [[Int16]] = []
        lock.withLock {
            for v in samples {
                pending.append(Int16(max(-1, min(1, v)) * 32767))
            }
            while pending.count >= frameSamples {
                out.append(Array(pending[0..<frameSamples]))
                pending.removeFirst(frameSamples)
            }
        }
        out.forEach(onFrame)
        return noErr
    }
}
