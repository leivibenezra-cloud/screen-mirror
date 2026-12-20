import Foundation
import CoreMedia
import CoreVideo
import CoreGraphics
import ImageIO
import VideoToolbox

/// Hardware H.264 encoder. Emits Annex B access units (AUD, SPS/PPS on keyframes, slices).
final class H264Encoder {
    private var session: VTCompressionSession?
    private let keyLock = NSLock()
    private var forceKey = true

    /// (access unit, presentation time, is keyframe)
    var onEncoded: ((Data, CMTime, Bool) -> Void)?

    init?(width: Int32, height: Int32, bitrate: Int, fps: Int) {
        var s: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil, width: width, height: height,
            codecType: kCMVideoCodecType_H264, encoderSpecification: nil,
            imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &s)
        guard status == noErr, let s else { return nil }
        session = s
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_Main_AutoLevel)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bitrate))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_DataRateLimits,
                             value: [NSNumber(value: bitrate * 3 / 16), NSNumber(value: 1)] as CFArray)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: fps))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: fps))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: 1))
        VTCompressionSessionPrepareToEncodeFrames(s)
    }

    func requestKeyFrame() {
        keyLock.lock(); forceKey = true; keyLock.unlock()
    }

    func encode(_ pixelBuffer: CVPixelBuffer, pts: CMTime) {
        guard let session else { return }
        keyLock.lock()
        let key = forceKey
        forceKey = false
        keyLock.unlock()
        let props: CFDictionary? = key
            ? [kVTEncodeFrameOptionKey_ForceKeyFrame as String: true] as CFDictionary
            : nil
        VTCompressionSessionEncodeFrame(
            session, imageBuffer: pixelBuffer, presentationTimeStamp: pts,
            duration: .invalid, frameProperties: props, infoFlagsOut: nil
        ) { [weak self] status, _, sampleBuffer in
            guard status == noErr, let sampleBuffer, let self else { return }
            self.output(sampleBuffer)
        }
    }

    func invalidate() {
        if let session {
            VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(session)
        }
        session = nil
    }

    private func output(_ sb: CMSampleBuffer) {
        guard CMSampleBufferDataIsReady(sb), let block = CMSampleBufferGetDataBuffer(sb) else { return }

        var isKey = true
        if let atts = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]],
           let first = atts.first,
           let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool, notSync {
            isKey = false
        }

        let startCode: [UInt8] = [0, 0, 0, 1]
        var out = Data([0, 0, 0, 1, 0x09, 0xF0]) // access unit delimiter

        if isKey, let fmt = CMSampleBufferGetFormatDescription(sb) {
            var count = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                fmt, parameterSetIndex: 0, parameterSetPointerOut: nil,
                parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
            for i in 0..<count {
                var ptr: UnsafePointer<UInt8>?
                var size = 0
                if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    fmt, parameterSetIndex: i, parameterSetPointerOut: &ptr,
                    parameterSetSizeOut: &size, parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: nil) == noErr, let ptr {
                    out.append(contentsOf: startCode)
                    out.append(ptr, count: size)
                }
            }
        }

        let avcc = Self.bytes(of: block)
        var i = 0
        let total = avcc.count
        while i + 4 <= total {
            let len = Int(avcc[i]) << 24 | Int(avcc[i + 1]) << 16 | Int(avcc[i + 2]) << 8 | Int(avcc[i + 3])
            i += 4
            guard len > 0, i + len <= total else { break }
            out.append(contentsOf: startCode)
            out.append(contentsOf: avcc[i..<(i + len)])
            i += len
        }

        onEncoded?(out, CMSampleBufferGetPresentationTimeStamp(sb), isKey)
    }

    static func bytes(of block: CMBlockBuffer) -> [UInt8] {
        let total = CMBlockBufferGetDataLength(block)
        var bytes = [UInt8](repeating: 0, count: total)
        _ = bytes.withUnsafeMutableBytes { raw in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: total, destination: raw.baseAddress!)
        }
        return bytes
    }
}

/// JPEG encoder for the web-browser mode. Uses the hardware encoder, falls back to ImageIO.
final class JPEGEncoder {
    private var session: VTCompressionSession?
    private let quality: Float
    private var frame: Int64 = 0
    private(set) var usingHardware = false
    var onEncoded: ((Data) -> Void)?

    init(width: Int32, height: Int32, quality: Float) {
        self.quality = quality
        var s: VTCompressionSession?
        if VTCompressionSessionCreate(
            allocator: nil, width: width, height: height,
            codecType: kCMVideoCodecType_JPEG, encoderSpecification: nil,
            imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &s) == noErr, let s {
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_Quality, value: NSNumber(value: quality))
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
            session = s
            usingHardware = true
        }
    }

    func encode(_ pixelBuffer: CVPixelBuffer) {
        if let session {
            frame += 1
            let status = VTCompressionSessionEncodeFrame(
                session, imageBuffer: pixelBuffer,
                presentationTimeStamp: CMTime(value: frame, timescale: 30),
                duration: .invalid, frameProperties: nil, infoFlagsOut: nil
            ) { [weak self] status, _, sb in
                guard status == noErr, let sb, let block = CMSampleBufferGetDataBuffer(sb) else { return }
                self?.onEncoded?(Data(H264Encoder.bytes(of: block)))
            }
            if status == noErr { return }
            usingHardware = false
            self.session = nil
        }
        if let data = Self.imageIO(pixelBuffer, quality: quality) { onEncoded?(data) }
    }

    func invalidate() {
        if let session { VTCompressionSessionInvalidate(session) }
        session = nil
    }

    static func imageIO(_ pb: CVPixelBuffer, quality: Float) -> Data? {
        var cg: CGImage?
        VTCreateCGImageFromCVPixelBuffer(pb, options: nil, imageOut: &cg)
        guard let cg else { return nil }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality as String: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }
}
