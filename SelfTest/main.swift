import Foundation
import CoreVideo
import CoreMedia
import AudioToolbox

// Runs on GitHub's Mac in the build: feeds fake "phone screen" frames through the real pipeline
// and serves them, so the build can check the video, the web page and the HTTP server.

setvbuf(stdout, nil, _IOLBF, 0)
let out = FileManager.default.currentDirectoryPath
let pipeline = MirrorPipeline()
pipeline.alwaysEncode = true

let tsFile = FileHandle(forWritingAtPath: out + "/direct.ts") ?? {
    FileManager.default.createFile(atPath: out + "/direct.ts", contents: nil)
    return FileHandle(forWritingAtPath: out + "/direct.ts")!
}()
var jpegCount = 0
let sinkQueue = DispatchQueue(label: "sink")
pipeline.tsSink = { data in sinkQueue.async { tsFile.write(data) } }
pipeline.jpegSink = { data in
    sinkQueue.async {
        jpegCount += 1
        if jpegCount == 10 || jpegCount == 200 {
            try? data.write(to: URL(fileURLWithPath: out + "/frame\(jpegCount).jpg"))
        }
    }
}

let aacFile: FileHandle = {
    FileManager.default.createFile(atPath: out + "/direct.aac", contents: nil)
    return FileHandle(forWritingAtPath: out + "/direct.aac")!
}()
pipeline.audioSink = { data in sinkQueue.async { aacFile.write(data) } }

/// A 440 Hz tone as 16-bit big-endian mono at 44.1 kHz, like ReplayKit app audio.
func toneBuffer(startFrame: Int, frames: Int, rate: Double) -> CMSampleBuffer? {
    var asbd = AudioStreamBasicDescription(
        mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked | kAudioFormatFlagIsBigEndian,
        mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2, mChannelsPerFrame: 1,
        mBitsPerChannel: 16, mReserved: 0)
    var format: CMAudioFormatDescription?
    guard CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil,
                                         magicCookieSize: 0, magicCookie: nil, extensions: nil,
                                         formatDescriptionOut: &format) == noErr, let format else { return nil }
    var samples = [Int16](repeating: 0, count: frames)
    for i in 0..<frames {
        samples[i] = Int16(sin(2 * Double.pi * 440 * Double(startFrame + i) / rate) * 12000).bigEndian
    }
    let length = samples.count * 2
    var block: CMBlockBuffer?
    guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: length,
                                             blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
                                             dataLength: length, flags: 0, blockBufferOut: &block) == noErr,
          let block else { return nil }
    _ = samples.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: length) }
    var sb: CMSampleBuffer?
    CMAudioSampleBufferCreateReadyWithPacketDescriptions(
        allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: frames,
        presentationTimeStamp: CMTime(value: CMTimeValue(startFrame), timescale: CMTimeScale(rate)),
        packetDescriptions: nil, sampleBufferOut: &sb)
    return sb
}

let ready = DispatchSemaphore(value: 0)
pipeline.start { port in
    print("SERVER_READY port=\(port)")
    ready.signal()
}
_ = ready.wait(timeout: .now() + 5)
print("h264=\(pipeline.hasH264) hardwareJPEG=\(pipeline.hasHardwareJPEG)")

// A portrait phone-sized source, like ReplayKit gives.
let srcW = 1170, srcH = 2532
var src: CVPixelBuffer?
CVPixelBufferCreate(nil, srcW, srcH, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                    [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] as CFDictionary, &src)
guard let source = src else { print("FAIL could not create source buffer"); exit(1) }

func draw(_ pb: CVPixelBuffer, frame: Int) {
    CVPixelBufferLockBaseAddress(pb, [])
    defer { CVPixelBufferUnlockBaseAddress(pb, []) }
    let y = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self)
    let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
    let barTop = (frame * 20) % (srcH - 200)
    for row in 0..<srcH {
        let base = y + row * stride
        let value: UInt8 = (row >= barTop && row < barTop + 200) ? 235 : UInt8(30 + (row * 150 / srcH))
        memset(base, Int32(value), srcW)
    }
    // A marker in the top-left corner, to check the rotation.
    for row in 0..<300 { memset(y + row * stride, 255, 300) }
    let uv = CVPixelBufferGetBaseAddressOfPlane(pb, 1)!
    memset(uv, 128, CVPixelBufferGetBytesPerRowOfPlane(pb, 1) * CVPixelBufferGetHeightOfPlane(pb, 1))
}

let seconds = Int(CommandLine.arguments.dropFirst().first ?? "16") ?? 16

// Silence for 2 s (the pipeline fills it in at 48 kHz), then a 44.1 kHz tone until 10 s,
// then silence again: the format change a real phone makes when a video starts.
Thread.detachNewThread {
    usleep(2_000_000)
    let rate = 44_100.0
    var frame = 0
    let start = Date()
    while Date().timeIntervalSince(start) < 8 {
        if let sb = toneBuffer(startFrame: frame, frames: 1024, rate: rate) { pipeline.submitAudio(sb) }
        frame += 1024
        let due = start.addingTimeInterval(Double(frame) / rate)
        let wait = due.timeIntervalSinceNow
        if wait > 0 { usleep(useconds_t(wait * 1_000_000)) }
    }
    print("audio frames sent=\(frame)")
}
let total = seconds * 30
for i in 0..<total {
    draw(source, frame: i)
    // First half portrait, then "sideways", then still screen (no new frames) for the last 3 s.
    if i < total - 90 {
        pipeline.submit(source, rotation: i < total / 2 ? .none : .cw90)
    }
    usleep(33_333)
}

// Discovery runs too (no TVs on the build machine; this checks it does not crash).
let found = DispatchSemaphore(value: 0)
Discovery.search(listenFor: 1) { devices in
    print("discovery found \(devices.count)")
    found.signal()
}
// Discovery completes on the main queue; keep it running until it does.
while found.wait(timeout: .now()) == .timedOut {
    RunLoop.main.run(until: Date().addingTimeInterval(0.1))
}

pipeline.stop()
sinkQueue.sync { tsFile.closeFile() }
print("jpeg frames=\(jpegCount)")
print("DONE")
