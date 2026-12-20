import ReplayKit
import ImageIO
import CoreMedia

/// Runs while the iPhone screen is being broadcast. Captures frames and serves them to the TV.
class SampleHandler: RPBroadcastSampleHandler {
    private var pipeline: MirrorPipeline?
    private var castTarget: TVDevice?

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        let pipeline = MirrorPipeline()
        self.pipeline = pipeline
        SharedSettings.lastStatus = ""
        pipeline.start { [weak self] port in
            self?.castIfNeeded(port: port)
        }
    }

    override func broadcastFinished() {
        if let device = castTarget {
            let done = DispatchSemaphore(value: 0)
            DLNA.stop(device) { done.signal() }
            _ = done.wait(timeout: .now() + 1.5)
        }
        pipeline?.stop()
        pipeline = nil
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        if sampleBufferType == .audioApp {
            pipeline?.submitAudio(sampleBuffer)
            return
        }
        guard sampleBufferType == .video, let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        var rotation = FrameRotation.none
        if let number = CMGetAttachment(sampleBuffer, key: RPVideoSampleOrientationKey as CFString, attachmentModeOut: nil) as? NSNumber,
           let orientation = CGImagePropertyOrientation(rawValue: number.uint32Value) {
            switch orientation {
            case .right: rotation = .cw90
            case .left: rotation = .ccw90
            case .down: rotation = .r180
            default: rotation = .none
            }
        }
        pipeline?.submit(pixelBuffer, rotation: rotation)
    }

    private func castIfNeeded(port: UInt16) {
        guard let ip = NetUtil.localIPv4()?.address else {
            SharedSettings.lastStatus = "האייפון לא מחובר ל-Wi-Fi."
            return
        }
        let url = "http://\(ip):\(port)/stream.ts"

        if SharedSettings.hasChoice {
            if let device = SharedSettings.selectedDevice { cast(to: device, url: url) }
            return // the user chose the TV browser
        }
        // No choice saved (or the app cannot share settings): use the only TV on the network.
        Discovery.search { [weak self] devices in
            if devices.count == 1 { self?.cast(to: devices[0], url: url) }
        }
    }

    private func cast(to device: TVDevice, url: String) {
        castTarget = device
        DLNA.cast(device, url: url, title: "iPhone") { ok, message in
            SharedSettings.lastStatus = ok
                ? "השידור נשלח אל \(device.name)."
                : "\(device.name) לא קיבלה את השידור. \(message)"
        }
    }
}
