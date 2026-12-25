import AudioToolbox
import Foundation

public enum OpusError: Error, Equatable {
    case create(OSStatus), encode(OSStatus), decode(OSStatus), badFrame
}

private let noMoreInput: OSStatus = 0x6E6F_6D72 // 'nomr'

/// Hands one buffer to an AudioConverter input callback, then reports "no more data".
private final class ConverterInput {
    var data: UnsafeMutableRawPointer
    var capacity: Int
    var bytes: Int = 0
    var packets: UInt32 = 0
    var consumed = true
    var description = AudioStreamPacketDescription()
    let compressed: Bool

    init(capacity: Int, compressed: Bool) {
        self.capacity = capacity
        self.compressed = compressed
        data = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 16)
    }

    deinit { data.deallocate() }

    func load(_ bytes: UnsafeRawBufferPointer, packets: UInt32) {
        if bytes.count > capacity {
            data.deallocate()
            capacity = bytes.count
            data = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 16)
        }
        data.copyMemory(from: bytes.baseAddress!, byteCount: bytes.count)
        self.bytes = bytes.count
        self.packets = packets
        consumed = false
    }
}

private let inputProc: AudioConverterComplexInputDataProc = { _, ioPackets, ioData, outDesc, user in
    let input = Unmanaged<ConverterInput>.fromOpaque(user!).takeUnretainedValue()
    if input.consumed {
        ioPackets.pointee = 0
        return noMoreInput
    }
    ioData.pointee.mNumberBuffers = 1
    ioData.pointee.mBuffers.mData = input.data
    ioData.pointee.mBuffers.mDataByteSize = UInt32(input.bytes)
    ioData.pointee.mBuffers.mNumberChannels = 1
    ioPackets.pointee = input.packets
    if input.compressed {
        input.description = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(input.bytes))
        withUnsafeMutablePointer(to: &input.description) { outDesc?.pointee = $0 }
    }
    input.consumed = true
    return noErr
}

func pcmFormat(_ rate: Double) -> AudioStreamBasicDescription {
    AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
                                mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
                                mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2,
                                mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0)
}

func opusFormat(_ rate: Double, frameSamples: Int) -> AudioStreamBasicDescription {
    AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatOpus, mFormatFlags: 0,
                                mBytesPerPacket: 0, mFramesPerPacket: UInt32(frameSamples), mBytesPerFrame: 0,
                                mChannelsPerFrame: 1, mBitsPerChannel: 0, mReserved: 0)
}

/// Opus encoder (AudioToolbox), mono Int16 PCM in, one Opus packet per frame out.
public final class OpusEncoder {
    public let sampleRate: Double
    public let frameSamples: Int
    private var converter: AudioConverterRef?
    private let input: ConverterInput
    private let output: UnsafeMutableRawPointer
    private let outputCapacity: Int

    public init(sampleRate: Double = 16000, frameMilliseconds: Int = 20, bitrate: UInt32 = 28000) throws {
        self.sampleRate = sampleRate
        frameSamples = Int(sampleRate) * frameMilliseconds / 1000
        var src = pcmFormat(sampleRate)
        var dst = opusFormat(sampleRate, frameSamples: frameSamples)
        var c: AudioConverterRef?
        let st = AudioConverterNew(&src, &dst, &c)
        guard st == noErr, let c else { throw OpusError.create(st) }
        converter = c
        var rate = bitrate
        AudioConverterSetProperty(c, kAudioConverterEncodeBitRate, UInt32(MemoryLayout<UInt32>.size), &rate)
        var maxSize: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        AudioConverterGetProperty(c, kAudioConverterPropertyMaximumOutputPacketSize, &size, &maxSize)
        outputCapacity = max(Int(maxSize), 1500)
        output = UnsafeMutableRawPointer.allocate(byteCount: outputCapacity, alignment: 16)
        input = ConverterInput(capacity: frameSamples * 2, compressed: false)
    }

    deinit {
        if let converter { AudioConverterDispose(converter) }
        output.deallocate()
    }

    /// Between two packets, not during `encode`.
    func setBitrate(_ rate: UInt32) {
        guard let converter else { return }
        var rate = rate
        AudioConverterSetProperty(converter, kAudioConverterEncodeBitRate, UInt32(MemoryLayout<UInt32>.size), &rate)
    }

    /// Encodes exactly `frameSamples` samples.
    public func encode(_ pcm: [Int16]) throws -> Data {
        guard pcm.count == frameSamples, let converter else { throw OpusError.badFrame }
        pcm.withUnsafeBytes { input.load($0, packets: UInt32(frameSamples)) }
        var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(outputCapacity), mData: output))
        var packets: UInt32 = 1
        var desc = AudioStreamPacketDescription()
        let st = AudioConverterFillComplexBuffer(converter, inputProc, Unmanaged.passUnretained(input).toOpaque(), &packets, &list, &desc)
        guard st == noErr || st == noMoreInput else { throw OpusError.encode(st) }
        guard packets == 1 else { return Data() }
        return Data(bytes: output.advanced(by: Int(desc.mStartOffset)), count: Int(desc.mDataByteSize))
    }
}

/// Opus decoder (AudioToolbox), one packet in, `frameSamples` Int16 samples out.
public final class OpusDecoder {
    public let sampleRate: Double
    public let frameSamples: Int
    private var converter: AudioConverterRef?
    private let input = ConverterInput(capacity: 1500, compressed: true)
    private var pcm: [Int16]

    public init(sampleRate: Double = 16000, frameMilliseconds: Int = 20) throws {
        self.sampleRate = sampleRate
        frameSamples = Int(sampleRate) * frameMilliseconds / 1000
        var src = opusFormat(sampleRate, frameSamples: frameSamples)
        var dst = pcmFormat(sampleRate)
        var c: AudioConverterRef?
        let st = AudioConverterNew(&src, &dst, &c)
        guard st == noErr, let c else { throw OpusError.create(st) }
        converter = c
        pcm = [Int16](repeating: 0, count: frameSamples * 6) // up to 120 ms packets
    }

    deinit { if let converter { AudioConverterDispose(converter) } }

    public func decode(_ packet: Data) throws -> [Int16] {
        guard let converter, !packet.isEmpty else { throw OpusError.badFrame }
        packet.withUnsafeBytes { input.load($0, packets: 1) }
        var frames = UInt32(pcm.count)
        let st: OSStatus = pcm.withUnsafeMutableBytes { buf in
            var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(buf.count), mData: buf.baseAddress))
            return AudioConverterFillComplexBuffer(converter, inputProc, Unmanaged.passUnretained(input).toOpaque(), &frames, &list, nil)
        }
        guard st == noErr || st == noMoreInput else { throw OpusError.decode(st) }
        let n = Int(frames)
        // The first packet loses the codec's priming samples; keep the frame length constant.
        if n < frameSamples { return [Int16](repeating: 0, count: frameSamples - n) + pcm.prefix(n) }
        return Array(pcm.prefix(n))
    }

    /// Clears decoder state, e.g. after a gap.
    public func reset() { if let converter { AudioConverterReset(converter) } }
}
