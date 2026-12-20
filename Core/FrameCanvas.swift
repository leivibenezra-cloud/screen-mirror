import Foundation
import CoreVideo
import VideoToolbox

enum FrameRotation: Equatable {
    case none, cw90, ccw90, r180
}

/// Turns each screen frame into a fixed-size landscape picture for the TV:
/// scaled to fit with black bars, and rotated when the phone is sideways.
/// The output size never changes, because many TVs break if the video size changes mid-stream.
final class FrameCanvas {
    let width: Int
    let height: Int
    private let pool: CVPixelBufferPool?
    private let tallPool: CVPixelBufferPool?   // height x width, used before a 90° rotation
    private var transfer: VTPixelTransferSession?
    private var rotator: VTPixelRotationSession?
    private var currentRotation: FrameRotation?

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
        pool = Self.makePool(width: width, height: height)
        tallPool = Self.makePool(width: height, height: width)

        var t: VTPixelTransferSession?
        if VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &t) == noErr, let t {
            VTSessionSetProperty(t, key: kVTPixelTransferPropertyKey_ScalingMode, value: kVTScalingMode_Letterbox)
            transfer = t
        }
        var r: VTPixelRotationSession?
        if VTPixelRotationSessionCreate(allocator: nil, pixelRotationSessionOut: &r) == noErr {
            rotator = r
        }
    }

    deinit {
        if let transfer { VTPixelTransferSessionInvalidate(transfer) }
        if let rotator { VTPixelRotationSessionInvalidate(rotator) }
    }

    func render(_ source: CVPixelBuffer, rotation: FrameRotation) -> CVPixelBuffer? {
        guard let pool, let transfer, let dst = Self.buffer(from: pool) else { return nil }

        if rotation == .none || rotator == nil {
            Self.clear(dst)
            guard VTPixelTransferSessionTransferImage(transfer, from: source, to: dst) == noErr else { return nil }
            return dst
        }

        let quarterTurn = rotation == .cw90 || rotation == .ccw90
        guard let rotator,
              let midPool = quarterTurn ? tallPool : pool,
              let mid = Self.buffer(from: midPool) else { return nil }
        Self.clear(mid)
        guard VTPixelTransferSessionTransferImage(transfer, from: source, to: mid) == noErr else { return nil }

        if currentRotation != rotation {
            let value: CFString
            switch rotation {
            case .cw90: value = kVTRotation_CW90
            case .ccw90: value = kVTRotation_CCW90
            default: value = kVTRotation_180
            }
            VTSessionSetProperty(rotator, key: kVTPixelRotationPropertyKey_Rotation, value: value)
            currentRotation = rotation
        }
        guard VTPixelRotationSessionRotateImage(rotator, from: mid, to: dst) == noErr else { return nil }
        return dst
    }

    private static func makePool(width: Int, height: Int) -> CVPixelBufferPool? {
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ]
        let poolAttrs: [String: Any] = [kCVPixelBufferPoolMinimumBufferCountKey as String: 3]
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, poolAttrs as CFDictionary, attrs as CFDictionary, &pool)
        return pool
    }

    private static func buffer(from pool: CVPixelBufferPool) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
        return pb
    }

    /// Paints a YUV buffer black, so the bars beside the picture are black.
    static func clear(_ pb: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        if let y = CVPixelBufferGetBaseAddressOfPlane(pb, 0) {
            memset(y, 16, CVPixelBufferGetBytesPerRowOfPlane(pb, 0) * CVPixelBufferGetHeightOfPlane(pb, 0))
        }
        if let uv = CVPixelBufferGetBaseAddressOfPlane(pb, 1) {
            memset(uv, 128, CVPixelBufferGetBytesPerRowOfPlane(pb, 1) * CVPixelBufferGetHeightOfPlane(pb, 1))
        }
    }
}
