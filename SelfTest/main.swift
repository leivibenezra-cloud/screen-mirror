import Foundation
import CoreVideo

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
