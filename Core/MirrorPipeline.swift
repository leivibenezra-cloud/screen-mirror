import Foundation
import CoreMedia
import CoreVideo

/// Screen frames in, live video out:
/// - /stream.ts  MPEG-TS (H.264) for DLNA TVs
/// - /           a web page for any TV browser (MJPEG, with a snapshot fallback)
final class MirrorPipeline {
    static let width = 1280
    static let height = 720
    static let fps = 30

    let server = HTTPServer()
    private let queue = DispatchQueue(label: "mirror.pipeline")
    private let muxQueue = DispatchQueue(label: "mirror.mux")
    private let canvas = FrameCanvas(width: MirrorPipeline.width, height: MirrorPipeline.height)
    private let h264 = H264Encoder(width: Int32(MirrorPipeline.width), height: Int32(MirrorPipeline.height),
                                   bitrate: 4_000_000, fps: MirrorPipeline.fps)
    private let jpeg = JPEGEncoder(width: Int32(MirrorPipeline.width), height: Int32(MirrorPipeline.height), quality: 0.5)
    private let muxer = TSMuxer()
    private let aac = AACEncoder()
    private let resampler = PCMResampler()
    private let audioQueue = DispatchQueue(label: "mirror.audio")
    private let startTime = CFAbsoluteTimeGetCurrent()

    // Shared between queues, guarded by `lock`.
    private let lock = NSLock()
    private var tsClients = 0
    private var mjpegClients = 0
    private var aacClients = 0
    private var pcmClients = 0
    private var snapshotWantedUntil: CFAbsoluteTime = 0

    // Pipeline queue only.
    private var lastCanvas: CVPixelBuffer?
    private var lastSubmit: CFAbsoluteTime = 0
    private var lastEncode: CFAbsoluteTime = 0
    private var lastJPEG: CFAbsoluteTime = 0
    private var timer: DispatchSourceTimer?

    // Audio queue only.
    private var audioAnchor: CFAbsoluteTime?   // wall time of the encoder's sample 0
    private var lastRealAudio: CFAbsoluteTime = 0
    private var audioTimer: DispatchSourceTimer?

    // Server queue only.
    private var latestJPEG: Data?

    /// For the self test: encode video even with nobody watching, and copy the output here.
    var alwaysEncode = false
    var tsSink: ((Data) -> Void)?
    var jpegSink: ((Data) -> Void)?
    var audioSink: ((Data) -> Void)?
    var pcmSink: ((Data) -> Void)?

    var hasHardwareJPEG: Bool { jpeg.usingHardware }
    var hasH264: Bool { h264 != nil }

    init() {
        h264?.onEncoded = { [weak self] data, pts, isKey in self?.videoEncoded(data, pts: pts, isKey: isKey) }
        jpeg.onEncoded = { [weak self] data in self?.jpegEncoded(data) }
        aac.onEncoded = { [weak self] frame, firstSample in self?.audioEncoded(frame, firstSample: firstSample) }
        server.handler = { [weak self] request in self?.route(request) ?? .notFound }
        server.onClientsChanged = { [weak self] in self?.clientsChanged() }
    }

    func start(onReady: @escaping (UInt16) -> Void) {
        server.onReady = onReady
        server.start()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.1, repeating: 0.1)
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t

        let a = DispatchSource.makeTimerSource(queue: audioQueue)
        a.schedule(deadline: .now() + 0.1, repeating: 0.1)
        a.setEventHandler { [weak self] in self?.fillSilence() }
        a.resume()
        audioTimer = a
    }

    func stop() {
        timer?.cancel()
        timer = nil
        audioTimer?.cancel()
        audioTimer = nil
        server.stop()
        h264?.invalidate()
        jpeg.invalidate()
    }

    /// Called for every screen frame (from ReplayKit's thread).
    func submit(_ pixelBuffer: CVPixelBuffer, rotation: FrameRotation) {
        queue.sync {
            let now = CFAbsoluteTimeGetCurrent()
            guard now - lastSubmit >= 1.0 / Double(Self.fps + 2) else { return }
            lastSubmit = now
            guard let frame = canvas.render(pixelBuffer, rotation: rotation) else { return }
            lastCanvas = frame
            encode(frame, now: now)
        }
    }

    /// Called for every app-audio buffer from ReplayKit.
    func submitAudio(_ sampleBuffer: CMSampleBuffer) {
        guard wantsAudio, let chunk = AudioPCM.chunk(from: sampleBuffer) else { return }
        submitAudio(chunk)
    }

    func submitAudio(_ chunk: AudioPCM.Chunk) {
        audioQueue.async {
            self.lastRealAudio = CFAbsoluteTimeGetCurrent()
            self.feedAudio(chunk)
        }
    }

    private var wantsAudio: Bool {
        lock.lock(); defer { lock.unlock() }
        return tsClients > 0 || aacClients > 0 || pcmClients > 0 || alwaysEncode
    }

    // MARK: - Audio (audio queue)

    private func feedAudio(_ chunk: AudioPCM.Chunk) {
        let now = CFAbsoluteTimeGetCurrent()
        guard chunk.channels > 0, chunk.sampleRate > 0 else { return }
        let seconds = Double(chunk.samples.count / chunk.channels) / chunk.sampleRate
        // The newest sample is playing "now". Keep the clock unless it drifted (a gap in the sound).
        let expected = now - (aac.secondsIn + seconds)
        if audioAnchor == nil || abs(audioAnchor! - expected) > 0.3 {
            audioAnchor = expected
        }
        aac.append(chunk)

        lock.lock()
        let wantPCM = pcmClients > 0 || pcmSink != nil
        lock.unlock()
        if wantPCM {
            let pcm = resampler.process(chunk)
            pcmSink?(pcm)
            if !pcm.isEmpty { server.queue.async { self.server.broadcast(.pcm, data: pcm, isKey: true) } }
        }
    }

    /// TVs may stall when an audio track goes quiet, so send silence while the phone plays nothing.
    /// Only the missing time is filled, so the sound never runs ahead of the clock.
    private func fillSilence() {
        let now = CFAbsoluteTimeGetCurrent()
        guard wantsAudio, now - lastRealAudio > 0.5 else { return }
        let rate = aac.inputRate > 0 ? aac.inputRate : 48_000
        var seconds = 0.1
        if let anchor = audioAnchor {
            let missing = (now - anchor) - aac.secondsIn
            guard missing > 0.05 else { return }
            seconds = min(missing, 0.5)
        }
        let frames = Int(rate * seconds)
        feedAudio(AudioPCM.Chunk(samples: [Float](repeating: 0, count: frames * 2),
                                 channels: 2, sampleRate: rate))
    }

    private func audioEncoded(_ frame: Data, firstSample: Int64) {
        guard let anchor = audioAnchor else { return }
        let seconds = max(0, anchor + Double(firstSample) / AACEncoder.outputRate - startTime)
        let time90k = UInt64(seconds * 90_000)
        audioSink?(frame)
        server.queue.async { self.server.broadcast(.aac, data: frame, isKey: true) }
        muxQueue.async {
            let ts = self.muxer.muxAudio(frame, time90k: time90k)
            self.tsSink?(ts)
            self.server.queue.async { self.server.broadcast(.ts, data: ts, isKey: false) }
        }
    }

    // MARK: - Internals (pipeline queue)

    private func encode(_ frame: CVPixelBuffer, now: CFAbsoluteTime) {
        lock.lock()
        let wantTS = tsClients > 0 || alwaysEncode
        let wantJPEG = mjpegClients > 0 || now < snapshotWantedUntil || jpegSink != nil
        lock.unlock()

        lastEncode = now
        if wantTS {
            h264?.encode(frame, pts: CMTime(seconds: now - startTime, preferredTimescale: 90_000))
        }
        if wantJPEG, now - lastJPEG >= 1.0 / 15 {
            lastJPEG = now
            jpeg.encode(frame)
        }
    }

    /// When the screen does not change, ReplayKit sends no frames. Repeat the last one so the TV keeps playing.
    private func tick() {
        let now = CFAbsoluteTimeGetCurrent()
        guard let frame = lastCanvas, now - lastEncode > 0.25 else { return }
        encode(frame, now: now)
    }

    private func videoEncoded(_ data: Data, pts: CMTime, isKey: Bool) {
        muxQueue.async {
            let seconds = pts.isValid ? max(0, pts.seconds) : 0
            let ts = self.muxer.mux(data, time90k: UInt64(seconds * 90_000), isKey: isKey)
            self.tsSink?(ts)
            self.server.queue.async { self.server.broadcast(.ts, data: ts, isKey: isKey) }
        }
    }

    private func jpegEncoded(_ data: Data) {
        jpegSink?(data)
        var part = Data("--frame\r\nContent-Type: image/jpeg\r\nContent-Length: \(data.count)\r\n\r\n".utf8)
        part.append(data)
        part.append(Data("\r\n".utf8))
        server.queue.async {
            self.latestJPEG = data
            self.server.broadcast(.mjpeg, data: part, isKey: true)
        }
    }

    // MARK: - HTTP (server queue)

    private func clientsChanged() {
        let ts = server.clientCount(.ts)
        let mj = server.clientCount(.mjpeg)
        let au = server.clientCount(.aac)
        let pc = server.clientCount(.pcm)
        lock.lock()
        aacClients = au
        pcmClients = pc
        let newViewer = ts > tsClients
        tsClients = ts
        mjpegClients = mj
        lock.unlock()
        if newViewer {
            // Start the new TV on a keyframe right away, even if the screen is still.
            queue.async {
                self.h264?.requestKeyFrame()
                if let frame = self.lastCanvas { self.encode(frame, now: CFAbsoluteTimeGetCurrent()) }
            }
        }
    }

    private func route(_ request: HTTPServer.Request) -> HTTPServer.Response {
        switch request.path {
        case "/", "/index.html":
            return .data(status: "200 OK", headers: ["Content-Type": "text/html; charset=utf-8"], body: Data(Self.page.utf8))
        case "/stream.ts", "/stream.mpg", "/live.ts":
            return .stream(headers: [
                "Content-Type": "video/mpeg",
                "transferMode.dlna.org": "Streaming",
                "contentFeatures.dlna.org": DLNA.contentFeatures,
                "Accept-Ranges": "none",
            ], kind: .ts)
        case "/audio.pcm":
            return .stream(headers: ["Content-Type": "application/octet-stream"], kind: .pcm)
        case "/audio.aac":
            return .stream(headers: ["Content-Type": "audio/aac"], kind: .aac)
        case "/mjpeg":
            return .stream(headers: ["Content-Type": "multipart/x-mixed-replace; boundary=frame"], kind: .mjpeg)
        case "/snapshot.jpg":
            lock.lock()
            snapshotWantedUntil = CFAbsoluteTimeGetCurrent() + 3
            lock.unlock()
            if let jpg = latestJPEG {
                return .data(status: "200 OK", headers: ["Content-Type": "image/jpeg"], body: jpg)
            }
            return .data(status: "503 Service Unavailable", headers: ["Retry-After": "1"], body: Data())
        default:
            return .notFound
        }
    }

    /// The page a TV's web browser opens. Plain ES5 so old TV browsers run it.
    static let page = """
    <!DOCTYPE html>
    <html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
    <title>Screen Mirror</title>
    <style>html,body{margin:0;height:100%;background:#000;overflow:hidden}
    #v{position:absolute;top:0;left:0;width:100%;height:100%;object-fit:contain}
    #s{position:absolute;bottom:28px;right:28px;padding:16px 28px;border:0;border-radius:999px;background:#fff;color:#000;font:600 24px sans-serif}</style></head>
    <body><img id="v" src="/mjpeg" alt="">
    <audio id="a" preload="none"></audio>
    <button id="s" autofocus>&#128266; סאונד</button>
    <script>
    var v = document.getElementById('v'), polling = false;
    var a = document.getElementById('a'), s = document.getElementById('s');
    var stats = { chunks: 0, under: 0, dropped: 0, mode: '' };
    window.__stats = stats;

    // Sound: raw PCM pieces played back to back with Web Audio and a small, self-adjusting cushion.
    var ctx = null, started = false, next = 0, cushion = 0.12, pend = null;
    function feed(bytes) {
      var all;
      if (pend) { all = new Uint8Array(pend.length + bytes.length); all.set(pend); all.set(bytes, pend.length); }
      else { all = bytes; }
      var usable = all.length - (all.length % 4);
      if (usable < 4 * 2048) { pend = all; return; }
      pend = usable < all.length ? all.slice(usable) : null;
      var n = usable / 4, now = ctx.currentTime;
      if (next - now > cushion + 0.4) { stats.dropped++; return; }   // far behind live: skip this piece
      var view = new DataView(all.buffer, all.byteOffset, usable);
      var buf = ctx.createBuffer(2, n, 48000);
      var L = buf.getChannelData(0), R = buf.getChannelData(1);
      for (var i = 0; i < n; i++) { L[i] = view.getInt16(i * 4, true) / 32768; R[i] = view.getInt16(i * 4 + 2, true) / 32768; }
      var src = ctx.createBufferSource();
      src.buffer = buf;
      src.connect(ctx.destination);
      if (next < now + 0.01) {                       // ran dry: restart with a slightly bigger cushion
        if (stats.chunks > 0) { stats.under++; cushion = Math.min(0.4, cushion + 0.04); }
        next = now + cushion;
      }
      src.start(next);
      next += n / 48000;
      stats.chunks++;
    }
    function pcmStream() {
      fetch('/audio.pcm?t=' + new Date().getTime()).then(function (r) {
        var reader = r.body.getReader();
        function pump() {
          return reader.read().then(function (res) {
            if (res.done) { setTimeout(pcmStream, 1000); return; }
            feed(res.value);
            return pump();
          });
        }
        return pump();
      })['catch'](function () { setTimeout(pcmStream, 1000); });
    }
    function webAudio() {
      var AC = window.AudioContext || window.webkitAudioContext;
      if (!AC || !window.fetch || !window.ReadableStream) { return false; }
      if (!ctx) { ctx = new AC(); }
      if (ctx.resume) { ctx.resume(); }
      if (!started) { started = true; stats.mode = 'pcm'; pcmStream(); }
      return true;
    }
    function updateButton() {
      var on = stats.mode === 'pcm' ? (ctx && ctx.state === 'running') : !a.paused;
      s.style.display = on ? 'none' : 'block';
    }
    function sound() {
      if (!webAudio()) {
        stats.mode = 'aac';
        a.src = '/audio.aac?t=' + new Date().getTime();
        var p = a.play();
        if (p && p.then) { p.then(updateButton, updateButton); }
      }
      setTimeout(updateButton, 300);
    }
    s.onclick = sound;
    setInterval(updateButton, 1000);
    sound();

    function snap() {
      v.onload = function () { setTimeout(snap, 30); };
      v.onerror = function () { setTimeout(snap, 500); };
      v.src = '/snapshot.jpg?t=' + new Date().getTime();
    }
    function startPolling() { if (!polling) { polling = true; snap(); } }
    v.onerror = startPolling;
    setTimeout(function () { if (!v.naturalWidth) { startPolling(); } }, 4000);
    </script></body></html>
    """
}
