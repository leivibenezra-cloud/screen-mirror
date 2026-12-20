import Foundation
import AudioToolbox
import CoreMedia

/// Converts any PCM sample buffer (ReplayKit app audio is often 16-bit big-endian) to Float32 interleaved.
enum AudioPCM {
    struct Chunk {
        let samples: [Float]   // interleaved
        let channels: Int
        let sampleRate: Double
    }

    static func chunk(from sb: CMSampleBuffer) -> Chunk? {
        guard let fmt = CMSampleBufferGetFormatDescription(sb),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(fmt) else { return nil }
        let asbd = asbdPtr.pointee
        guard asbd.mFormatID == kAudioFormatLinearPCM, asbd.mChannelsPerFrame > 0 else { return nil }

        var listSize = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sb, bufferListSizeNeededOut: &listSize, bufferListOut: nil, bufferListSize: 0,
            blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: nil)
        guard listSize > 0 else { return nil }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: listSize, alignment: 16)
        defer { raw.deallocate() }
        let list = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
        var block: CMBlockBuffer?
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sb, bufferListSizeNeededOut: nil, bufferListOut: list, bufferListSize: listSize,
            blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &block) == noErr else { return nil }

        let buffers = UnsafeMutableAudioBufferListPointer(list)
        let flags = asbd.mFormatFlags
        let isFloat = (flags & kAudioFormatFlagIsFloat) != 0
        let bigEndian = (flags & kAudioFormatFlagIsBigEndian) != 0
        let nonInterleaved = (flags & kAudioFormatFlagIsNonInterleaved) != 0
        let bytes = Int(asbd.mBitsPerChannel) / 8
        let inChannels = Int(asbd.mChannelsPerFrame)
        let outChannels = min(inChannels, 2)
        let frames = CMSampleBufferGetNumSamples(sb)
        guard frames > 0, bytes == 2 || bytes == 4 else { return nil }

        var out = [Float](repeating: 0, count: frames * outChannels)
        for c in 0..<outChannels {
            let buffer = nonInterleaved ? (c < buffers.count ? buffers[c] : buffers[0]) : buffers[0]
            guard let base = buffer.mData else { continue }
            let limit = Int(buffer.mDataByteSize)
            for f in 0..<frames {
                let index = nonInterleaved ? f : f * inChannels + c
                let offset = index * bytes
                guard offset + bytes <= limit else { break }
                out[f * outChannels + c] = sample(base + offset, bytes: bytes, isFloat: isFloat, bigEndian: bigEndian)
            }
        }
        return Chunk(samples: out, channels: outChannels, sampleRate: asbd.mSampleRate)
    }

    private static func sample(_ p: UnsafeMutableRawPointer, bytes: Int, isFloat: Bool, bigEndian: Bool) -> Float {
        if bytes == 2 {
            var u = p.loadUnaligned(as: UInt16.self)
            if bigEndian { u = UInt16(bigEndian: u) }
            return Float(Int16(bitPattern: u)) / 32768
        }
        var u = p.loadUnaligned(as: UInt32.self)
        if bigEndian { u = UInt32(bigEndian: u) }
        return isFloat ? Float(bitPattern: u) : Float(Int32(bitPattern: u)) / 2_147_483_648
    }
}

/// AAC-LC encoder producing ADTS frames (playable inside MPEG-TS and directly by browsers).
/// The output is always 48 kHz stereo, whatever the phone sends, because players break
/// when the format changes in the middle of a stream.
final class AACEncoder {
    private var converter: AudioConverterRef?
    private let channels = 2
    static let outputRate: Double = 48_000
    private(set) var inputRate: Double = 0

    private var pending: [Float] = []
    private var readPos = 0
    private let scratchFrames = 4096
    private var scratch: UnsafeMutablePointer<Float>
    private let outCapacity = 4096
    private let outBuffer: UnsafeMutablePointer<UInt8>

    /// Seconds of sound given to the encoder so far.
    private(set) var secondsIn: Double = 0
    /// Output samples (48 kHz) already turned into AAC packets.
    private var framesOut: Int64 = 0

    /// (ADTS frame, index of its first 48 kHz sample)
    var onEncoded: ((Data, Int64) -> Void)?

    init() {
        scratch = .allocate(capacity: 4096 * 2)
        outBuffer = .allocate(capacity: 4096)
    }

    deinit {
        if let converter { AudioConverterDispose(converter) }
        scratch.deallocate()
        outBuffer.deallocate()
    }

    func append(_ chunk: AudioPCM.Chunk) {
        guard chunk.channels > 0, chunk.sampleRate > 0 else { return }
        if converter == nil || chunk.sampleRate != inputRate {
            guard setup(rate: chunk.sampleRate) else { return }
        }
        if chunk.channels == 1 {
            var stereo = [Float](repeating: 0, count: chunk.samples.count * 2)
            for (i, v) in chunk.samples.enumerated() { stereo[2 * i] = v; stereo[2 * i + 1] = v }
            pending.append(contentsOf: stereo)
        } else {
            pending.append(contentsOf: chunk.samples)
        }
        secondsIn += Double(chunk.samples.count / chunk.channels) / chunk.sampleRate
        drain()
        if readPos > 96_000 {
            pending.removeFirst(readPos)
            readPos = 0
        }
    }

    /// A new converter for a new input rate. The output stream (and its sample count) continues.
    private func setup(rate: Double) -> Bool {
        if let converter { AudioConverterDispose(converter) }
        converter = nil
        pending.removeAll()
        readPos = 0

        let outRate = Self.outputRate
        var inFormat = AudioStreamBasicDescription(
            mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(4 * channels), mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(4 * channels), mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 32, mReserved: 0)
        var outFormat = AudioStreamBasicDescription(
            mSampleRate: outRate, mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: UInt32(MPEG4ObjectID.AAC_LC.rawValue),
            mBytesPerPacket: 0, mFramesPerPacket: 1024, mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 0, mReserved: 0)
        var conv: AudioConverterRef?
        guard AudioConverterNew(&inFormat, &outFormat, &conv) == noErr, let conv else { return false }
        var bitrate: UInt32 = 128_000
        AudioConverterSetProperty(conv, kAudioConverterEncodeBitRate, UInt32(MemoryLayout<UInt32>.size), &bitrate)

        converter = conv
        inputRate = rate
        return true
    }

    private static let noMoreData: OSStatus = 0x6E6D6F72 // 'nmor'

    private static let inputProc: AudioConverterComplexInputDataProc = { _, ioPackets, ioData, _, userData in
        let encoder = Unmanaged<AACEncoder>.fromOpaque(userData!).takeUnretainedValue()
        return encoder.provide(ioPackets, ioData)
    }

    private func provide(_ ioPackets: UnsafeMutablePointer<UInt32>, _ ioData: UnsafeMutablePointer<AudioBufferList>) -> OSStatus {
        let available = (pending.count - readPos) / channels
        guard available > 0 else {
            ioPackets.pointee = 0
            return Self.noMoreData
        }
        let frames = min(Int(ioPackets.pointee), available, scratchFrames)
        let count = frames * channels
        pending.withUnsafeBufferPointer { src in
            scratch.update(from: src.baseAddress! + readPos, count: count)
        }
        readPos += count
        ioData.pointee.mNumberBuffers = 1
        ioData.pointee.mBuffers.mNumberChannels = UInt32(channels)
        ioData.pointee.mBuffers.mDataByteSize = UInt32(count * 4)
        ioData.pointee.mBuffers.mData = UnsafeMutableRawPointer(scratch)
        ioPackets.pointee = UInt32(frames)
        return noErr
    }

    private func drain() {
        guard let converter else { return }
        while (pending.count - readPos) / channels >= 1024 {
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: UInt32(channels), mDataByteSize: UInt32(outCapacity),
                                      mData: UnsafeMutableRawPointer(outBuffer)))
            var packets: UInt32 = 1
            var description = AudioStreamPacketDescription()
            let status = AudioConverterFillComplexBuffer(
                converter, Self.inputProc, Unmanaged.passUnretained(self).toOpaque(),
                &packets, &list, &description)
            guard packets > 0, status == noErr || status == Self.noMoreData else { break }
            let size = Int(list.mBuffers.mDataByteSize)
            var frame = Data(Self.adtsHeader(payload: size, rateIndex: 3, channels: channels)) // 3 = 48 kHz
            frame.append(outBuffer, count: size)
            onEncoded?(frame, framesOut)
            framesOut += 1024
        }
    }

    static func adtsHeader(payload: Int, rateIndex: Int, channels: Int) -> [UInt8] {
        let length = payload + 7
        return [
            0xFF, 0xF1,
            UInt8((1 << 6) | (rateIndex << 2) | (channels >> 2)),
            UInt8(((channels & 3) << 6) | (length >> 11)),
            UInt8((length >> 3) & 0xFF),
            UInt8(((length & 7) << 5) | 0x1F),
            0xFC,
        ]
    }
}

/// Live sound for the browser page: 48 kHz stereo 16-bit little-endian, with smooth resampling.
final class PCMResampler {
    private var rate: Double = 0
    private var position: Double = 0  // next output sample, in input frames of the current chunk
    private var previous: (Float, Float) = (0, 0)

    func process(_ chunk: AudioPCM.Chunk) -> Data {
        let channels = chunk.channels
        let count = chunk.samples.count / max(channels, 1)
        guard count > 0, chunk.sampleRate > 0 else { return Data() }
        if chunk.sampleRate != rate { rate = chunk.sampleRate; position = 0 }
        let step = rate / 48_000
        let samples = chunk.samples

        func frame(_ i: Int) -> (Float, Float) {
            if i < 0 { return previous }
            let b = i * channels
            return channels == 1 ? (samples[b], samples[b]) : (samples[b], samples[b + 1])
        }
        func int16(_ v: Float) -> Int16 { Int16(max(-1, min(1, v)) * 32767) }

        var out: [Int16] = []
        out.reserveCapacity(Int(Double(count) / step + 4) * 2)
        while position < Double(count - 1) {
            let i = Int(position.rounded(.down))
            let f = Float(position - Double(i))
            let a = frame(i), b = frame(i + 1)
            out.append(int16(a.0 + (b.0 - a.0) * f))
            out.append(int16(a.1 + (b.1 - a.1) * f))
            position += step
        }
        previous = frame(count - 1)
        position -= Double(count)
        return out.withUnsafeBufferPointer { Data(buffer: $0) }
    }
}
