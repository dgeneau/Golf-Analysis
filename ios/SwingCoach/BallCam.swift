import AVFoundation
import CoreMotion
import QuartzCore
import SwiftUI
import UIKit
import simd

/// The ball camera: 240 fps, the phone behind the golfer looking down the line.
///
/// This class only FINDS the ball, frame by frame, and reports where it is and
/// how big it looks. It does no physics. Turning those detections into ball
/// speed, launch and start direction happens in the page (ballFit in
/// dashboard.html), where it is tested headless and can be fixed with a push.
///
/// Why one camera is enough: a golf ball is always 42.67 mm, so its apparent
/// diameter is its distance. Each frame carries its own range.
///
/// Image coordinates are the sensor's NATIVE landscape orientation (the same
/// space `captureDevicePointConverted` taps use - Apple documents it as
/// landscape with the home button on the right). Stabilisation is OFF: it
/// crops and warps frames, which would break the geometry.
///
///   page   -> native : {cmd: "ballCamSetup"} | {cmd: "ballCamOff"}
///   native -> page   : window._nativeBallCam(state, detail)
///                      window._nativeBall({v, W, H, fx, fy, cx, cy, kSrc, fps,
///                                          grav, addr, tgt, tp, obs, exp})
///
/// Timestamps are host time, the same clock as CACurrentMediaTime, which the
/// DOT samples carry as `mt` - so the page pairs a ball with its swing on the
/// clock model it already has.
final class BallCam: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    static let shared = BallCam()
    var evaluator: ((String) -> Void)?

    // MARK: setup-sheet state (main thread)
    enum TapPhase { case ball, target, done }
    @Published var showSetup = false
    @Published var tapPhase: TapPhase = .ball
    @Published var headline = "Tap the ball"
    @Published var detail = ""
    @Published var ballMark: CGPoint? = nil        // normalized capture-device point
    @Published var ballMarkR: CGFloat = 0          // normalized radius (of width)
    @Published var targetMark: CGPoint? = nil
    @Published var pitchDeg: Double? = nil
    @Published var rollDeg: Double? = nil

    let session = AVCaptureSession()
    private var device: AVCaptureDevice?
    private let output = AVCaptureVideoDataOutput()
    private let videoQueue = DispatchQueue(label: "ballcam.video", qos: .userInteractive)
    private let motion = CMMotionManager()
    private var configured = false
    private(set) var running = false

    // MARK: per-frame state (videoQueue only)
    private enum Mode { case idle, seeking, locking, locked, tracking, cooldown }
    private var mode: Mode = .idle
    private var W = 0, H = 0
    private var fx = 0.0, fy = 0.0, pcx = 0.0, pcy = 0.0, kSrc = "none"
    private var fps = 240.0
    private var seekAt: CGPoint = .zero            // pixels
    private var seekR = 60.0
    private var stable = 0
    private var lastSeek: Blob? = nil
    private var lockSum = (u: 0.0, v: 0.0, d: 0.0, n: 0)
    private var addr: Blob? = nil
    private var addrN = 0
    private var lastPresentT = 0.0
    private var missAtAddr = 0
    private var track: [(t: Double, b: Blob)] = []
    private var trackMiss = 0
    private var cooldownUntil = 0.0
    private var targetPx: CGPoint? = nil
    private var gravAtLock: CMAcceleration? = nil
    private var gravLatest: CMAcceleration? = nil
    private var exposureS = 0.0

    struct Blob { var u: Double; var v: Double; var d: Double; var peak: Double; var elong: Double }

    // MARK: - control (main thread)

    func openSetup() {
        showSetup = true
        tapPhase = .ball
        headline = "Tap the ball"
        detail = "Mount the phone behind you, looking down the target line, with the ball low in the frame and open range above it."
        ballMark = nil; targetMark = nil
        start()
    }

    func start() {
        let go = { [weak self] (ok: Bool) in
            DispatchQueue.main.async {
                guard let self else { return }
                guard ok else {
                    self.report("denied", "Camera access is off for Downrange. Settings \u{203A} Privacy \u{203A} Camera.")
                    self.headline = "Camera access is off"
                    self.detail = "Settings \u{203A} Privacy \u{203A} Camera \u{203A} Downrange."
                    return
                }
                self.begin()
            }
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: go(true)
        case .notDetermined: AVCaptureDevice.requestAccess(for: .video, completionHandler: go)
        default: go(false)
        }
    }

    func stop() {
        showSetup = false
        motion.stopDeviceMotionUpdates()
        videoQueue.async { [weak self] in
            guard let self else { return }
            if self.session.isRunning { self.session.stopRunning() }
            self.mode = .idle
            self.addr = nil
            DispatchQueue.main.async { self.running = false }
        }
        report("off", "")
    }

    private func begin() {
        if motion.isDeviceMotionAvailable && !motion.isDeviceMotionActive {
            motion.deviceMotionUpdateInterval = 0.05
            motion.startDeviceMotionUpdates(to: .main) { [weak self] m, _ in
                guard let self, let g = m?.gravity else { return }
                self.videoQueue.async { self.gravLatest = g }
                self.updateTilt(g)
            }
        }
        videoQueue.async { [weak self] in
            guard let self else { return }
            if !self.configured {
                do { try self.configure() } catch {
                    self.report("error", "Couldn't open the camera: \(error.localizedDescription)")
                    return
                }
                self.configured = true
            }
            if !self.session.isRunning { self.session.startRunning() }
            DispatchQueue.main.async { self.running = true }
            if self.addr == nil { self.mode = .idle }
            self.report(self.addr == nil ? "aim" : "locked",
                        String(format: "%dx%d at %.0f fps \u{00B7} focal length from %@", self.W, self.H, self.fps, self.kSrc))
        }
    }

    // MARK: - camera configuration (videoQueue)

    private enum CamError: Error, LocalizedError {
        case noCamera, noFormat, cantAdd
        var errorDescription: String? {
            switch self {
            case .noCamera: return "no back camera"
            case .noFormat: return "this phone's camera has no 240 fps mode"
            case .cantAdd: return "couldn't attach the camera to the capture session"
            }
        }
    }

    private func configure() throws {
        guard let dev = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
        else { throw CamError.noCamera }
        // 240 fps, preferring 1080p over 720p; never a format that bins so
        // hard the ball shrinks below a dozen pixels at 1.5 m.
        var best: AVCaptureDevice.Format? = nil
        var bestScore = -1
        for f in dev.formats {
            let maxFps = f.videoSupportedFrameRateRanges.map { $0.maxFrameRate }.max() ?? 0
            guard maxFps >= 239 else { continue }
            let sub = CMFormatDescriptionGetMediaSubType(f.formatDescription)
            guard sub == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
               || sub == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange else { continue }
            let dims = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            var score = Int(dims.width)
            if dims.width > 1920 { score = 0 }                    // 4K240 does not exist; be safe
            if sub == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange { score += 1 }
            if score > bestScore { bestScore = score; best = f }
        }
        guard let fmt = best else { throw CamError.noFormat }

        session.beginConfiguration()
        session.automaticallyConfiguresApplicationAudioSession = false   // leave the strike mic alone
        session.sessionPreset = .inputPriority
        let input = try AVCaptureDeviceInput(device: dev)
        guard session.canAddInput(input) else { session.commitConfiguration(); throw CamError.cantAdd }
        session.addInput(input)
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String:
                                    kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
        output.alwaysDiscardsLateVideoFrames = false
        output.setSampleBufferDelegate(self, queue: videoQueue)
        guard session.canAddOutput(output) else { session.commitConfiguration(); throw CamError.cantAdd }
        session.addOutput(output)

        try dev.lockForConfiguration()
        dev.activeFormat = fmt
        dev.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 240)
        dev.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: 240)
        if dev.isFocusModeSupported(.continuousAutoFocus) { dev.focusMode = .continuousAutoFocus }
        if dev.isExposureModeSupported(.continuousAutoExposure) { dev.exposureMode = .continuousAutoExposure }
        dev.unlockForConfiguration()

        if let conn = output.connection(with: .video) {
            if conn.isVideoStabilizationSupported { conn.preferredVideoStabilizationMode = .off }
            if #available(iOS 17.0, *) {
                if conn.isVideoRotationAngleSupported(0) { conn.videoRotationAngle = 0 }
            }
            if conn.isCameraIntrinsicMatrixDeliverySupported { conn.isCameraIntrinsicMatrixDeliveryEnabled = true }
        }
        session.commitConfiguration()

        device = dev
        let dims = CMVideoFormatDescriptionGetDimensions(fmt.formatDescription)
        W = Int(dims.width); H = Int(dims.height)
        fps = 240
        // Fallback focal length from the format's field of view; replaced by the
        // factory intrinsics the first frame that carries them. Down the line,
        // 1% here is 1.8 mph on a driver, so which one was used is reported.
        let fov = Double(fmt.videoFieldOfView) * .pi / 180
        fx = Double(W) / 2 / tan(fov / 2); fy = fx
        pcx = Double(W) / 2; pcy = Double(H) / 2
        kSrc = "fov"
    }

    /// Once a ball is locked: freeze focus, and shorten the shutter so a ball
    /// a few metres out isn't a streak. ISO rises to pay for it.
    private func lockOptics() {
        guard let dev = device else { return }
        do {
            try dev.lockForConfiguration()
            if dev.isFocusModeSupported(.locked) { dev.focusMode = .locked }
            let fmt = dev.activeFormat
            let want = CMTimeMaximum(fmt.minExposureDuration, CMTime(value: 1, timescale: 1000))
            let cur = dev.exposureDuration.seconds
            let iso = min(fmt.maxISO, max(fmt.minISO, dev.iso * Float(cur / max(want.seconds, 1e-6))))
            if dev.isExposureModeSupported(.custom) {
                dev.setExposureModeCustom(duration: want, iso: iso, completionHandler: nil)
                exposureS = want.seconds
            }
            dev.unlockForConfiguration()
        } catch {}
    }

    // MARK: - taps from the setup sheet (main thread)

    /// `p` is a normalized capture-device point: (0,0) top-left, (1,1)
    /// bottom-right of the native landscape image.
    func handleTap(_ p: CGPoint) {
        switch tapPhase {
        case .ball:
            headline = "Finding the ball\u{2026}"
            detail = "Hold still."
            videoQueue.async { [weak self] in
                guard let self, self.W > 0 else { return }
                self.seekAt = CGPoint(x: p.x * CGFloat(self.W), y: p.y * CGFloat(self.H))
                self.seekR = 60; self.stable = 0; self.lastSeek = nil
                self.addr = nil
                self.mode = .seeking
            }
        case .target, .done:
            targetMark = p
            videoQueue.async { [weak self] in
                guard let self else { return }
                self.targetPx = CGPoint(x: p.x * CGFloat(self.W), y: p.y * CGFloat(self.H))
            }
            tapPhase = .done
            headline = "Ready"
            detail = "Tap Done and hit. Tap the target again to move it."
        }
    }

    private func updateTilt(_ g: CMAcceleration) {
        // Camera axes from device axes (see ballFrame in the page): forward is
        // device -z, image-left is device +y, image-up is device +x.
        let gc = simd_double3(-g.z, g.y, g.x)
        let up = simd_normalize(-gc)
        pitchDeg = asin(max(-1, min(1, up.x))) * 180 / .pi
        rollDeg = atan2(up.y, up.z) * 180 / .pi
    }

    // MARK: - frames (videoQueue)

    func captureOutput(_ output: AVCaptureOutput, didOutput sb: CMSampleBuffer, from connection: AVCaptureConnection) {
        if kSrc != "intrinsics",
           let data = CMGetAttachment(sb, key: kCMSampleBufferAttachmentKey_CameraIntrinsicMatrix,
                                      attachmentModeOut: nil) as? Data,
           data.count >= MemoryLayout<matrix_float3x3>.size {
            // Data gives no alignment guarantee, and simd types need 16 bytes
            let m = data.withUnsafeBytes { $0.loadUnaligned(as: matrix_float3x3.self) }
            fx = Double(m.columns.0.x); fy = Double(m.columns.1.y)
            pcx = Double(m.columns.2.x); pcy = Double(m.columns.2.y)
            kSrc = "intrinsics"
        }
        guard mode != .idle, let pb = CMSampleBufferGetImageBuffer(sb) else { return }
        var pts = CMSampleBufferGetPresentationTimeStamp(sb)
        if let clk = session.synchronizationClock {
            pts = CMSyncConvertTime(pts, from: clk, to: CMClockGetHostTimeClock())
        }
        let t = pts.seconds

        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0) else { return }
        let luma = base.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        let w = CVPixelBufferGetWidthOfPlane(pb, 0), h = CVPixelBufferGetHeightOfPlane(pb, 0)
        let img = Luma(p: luma, stride: stride, w: w, h: h)

        switch mode {
        case .idle: break
        case .seeking, .locking: seek(img, t)
        case .locked: watchAddress(img, t)
        case .tracking: trackFrame(img, t)
        case .cooldown:
            if t >= cooldownUntil, let a = addr {
                // the next ball goes down near the last one
                seekAt = CGPoint(x: a.u, y: a.v); seekR = max(250, 6 * a.d)
                stable = 0; lastSeek = nil; mode = .seeking
                report("seeking", "Looking for the next ball\u{2026}")
            }
        }
    }

    /// Find a still, bright, round thing near `seekAt`; once it has held still
    /// for ~40 frames, average it for 60 more and lock it as the address ball.
    private func seek(_ img: Luma, _ t: Double) {
        guard let b = measure(img, cx: Double(seekAt.x), cy: Double(seekAt.y), r: seekR,
                              minContrast: 50, maxD: 120) else { stable = 0; lastSeek = nil; return }
        guard b.d >= 8, b.elong < 1.6 else { stable = 0; return }
        if let p = lastSeek, hypot(b.u - p.u, b.v - p.v) < 1.5, abs(b.d - p.d) < 1.5 { stable += 1 } else { stable = 0 }
        lastSeek = b
        if mode == .seeking {
            if stable >= 40 { mode = .locking; lockSum = (0, 0, 0, 0) }
            return
        }
        // locking: average
        if stable == 0 { mode = .seeking; return }
        lockSum.u += b.u; lockSum.v += b.v; lockSum.d += b.d; lockSum.n += 1
        if lockSum.n >= 60 {
            let n = Double(lockSum.n)
            addr = Blob(u: lockSum.u / n, v: lockSum.v / n, d: lockSum.d / n, peak: b.peak, elong: b.elong)
            addrN = lockSum.n
            gravAtLock = gravLatest
            lastPresentT = t; missAtAddr = 0
            mode = .locked
            lockOptics()
            let a = addr!
            let wW = Double(W), hH = Double(H)
            DispatchQueue.main.async {
                self.ballMark = CGPoint(x: a.u / wW, y: a.v / hH)
                self.ballMarkR = CGFloat(a.d / 2 / wW)
                if self.tapPhase == .ball {
                    self.tapPhase = .target
                    self.headline = "Now tap your target"
                    self.detail = "The flag or marker you're aiming at. It sets zero for start direction."
                }
            }
            report("locked", String(format: "ball %.0f px across, about %.1f m away", a.d, fx * 0.04267 / a.d))
        }
    }

    /// Watch the address ball. The first frame it is not there is the frame
    /// after impact - or a club or a foot passing in front of it. Tracking
    /// decides which.
    private func watchAddress(_ img: Luma, _ t: Double) {
        guard let a = addr else { mode = .seeking; return }
        if let b = measure(img, cx: a.u, cy: a.v, r: 1.2 * a.d, minContrast: 40, maxD: a.d * 1.6),
           hypot(b.u - a.u, b.v - a.v) < 0.35 * a.d, abs(b.d - a.d) < 0.2 * a.d {
            lastPresentT = t; missAtAddr = 0
            return
        }
        // gone: start looking for it in flight
        track = []; trackMiss = 0
        mode = .tracking
        trackFrame(img, t)
    }

    private func trackFrame(_ img: Luma, _ t: Double) {
        guard let a = addr else { mode = .seeking; return }
        // where to look: off the address spot at first, then along the path
        var cx = a.u, cy = a.v, r = 4 * a.d + 60
        var dLo = 0.45 * a.d, dHi = 1.15 * a.d
        if let last = track.last {
            if track.count >= 2 {
                let p = track[track.count - 2].b
                cx = last.b.u + (last.b.u - p.u); cy = last.b.v + (last.b.v - p.v)
                r = max(2.5 * last.b.d, 30) + 0.5 * hypot(last.b.u - p.u, last.b.v - p.v)
            } else { cx = last.b.u; cy = last.b.v; r = 3 * last.b.d + 40 }
            dLo = 0.55 * last.b.d; dHi = 1.15 * last.b.d
        }
        if let b = measure(img, cx: cx, cy: cy, r: r, minContrast: 35, maxD: dHi * 1.3),
           b.d >= dLo, b.d <= dHi, b.elong < 3.5,
           (track.isEmpty ? hypot(b.u - a.u, b.v - a.v) > 0.4 * a.d : true) {
            track.append((t, b)); trackMiss = 0
        } else {
            trackMiss += 1
        }
        // the ball is back where it was: that was a club or a foot, not a shot
        if track.isEmpty, trackMiss >= 2,
           let back = measure(img, cx: a.u, cy: a.v, r: 1.2 * a.d, minContrast: 40, maxD: a.d * 1.6),
           hypot(back.u - a.u, back.v - a.v) < 0.35 * a.d {
            mode = .locked; lastPresentT = t; return
        }
        let done = track.count >= 24 || trackMiss >= 3 || (track.last.map { $0.b.d < 7 } ?? false)
        if !done { return }
        if track.count >= 5 { emit() }
        else if !track.isEmpty {
            report("missed", "Saw the ball leave but kept it for only \(track.count) frame\(track.count == 1 ? "" : "s").")
        } else if t - lastPresentT <= 1.0 { return }
        else { report("lost", "Lost the ball \u{2014} looking for the next one.") }
        cooldownUntil = t + 1.5
        mode = .cooldown
    }

    // MARK: - the measurement

    struct Luma { let p: UnsafeMutablePointer<UInt8>; let stride: Int; let w: Int; let h: Int
        @inline(__always) func at(_ x: Int, _ y: Int) -> Int { Int(p[y * stride + x]) } }

    /// Brightest compact blob in a square window. Diameter comes from the
    /// MINOR axis of the intensity-weighted second moments: motion blur
    /// stretches a ball along its path but not across it, and for a disc the
    /// variance across any axis is d^2/16. Partial pixels at the edge count
    /// by how bright they are, so the diameter is sub-pixel.
    private func measure(_ img: Luma, cx: Double, cy: Double, r: Double,
                         minContrast: Double, maxD: Double) -> Blob? {
        let x0 = max(1, Int(cx - r)), x1 = min(img.w - 2, Int(cx + r))
        let y0 = max(1, Int(cy - r)), y1 = min(img.h - 2, Int(cy + r))
        guard x1 - x0 > 4, y1 - y0 > 4 else { return nil }
        var peak = 0, px = x0, py = y0
        var border = 0, nb = 0
        for y in y0...y1 {
            for x in x0...x1 {
                let v = img.at(x, y)
                if v > peak { peak = v; px = x; py = y }
            }
            border += img.at(x0, y) + img.at(x1, y); nb += 2
        }
        for x in x0...x1 { border += img.at(x, y0) + img.at(x, y1); nb += 2 }
        let bg = Double(border) / Double(max(nb, 1))
        let contrast = Double(peak) - bg
        guard contrast >= minContrast else { return nil }
        let thr = Int(bg + 0.5 * contrast)
        // flood fill from the peak
        let ww = x1 - x0 + 1, hh = y1 - y0 + 1
        var seen = [Bool](repeating: false, count: ww * hh)
        var stack = [(px, py)]
        seen[(py - y0) * ww + (px - x0)] = true
        var filled = 0, bx0 = px, bx1 = px, by0 = py, by1 = py
        let cap = max(64, Int(Double.pi * maxD * maxD / 4 * 1.6))
        while let pt = stack.popLast() {
            let (x, y) = pt
            filled += 1
            if filled > cap { return nil }                // far too big to be the ball
            bx0 = min(bx0, x); bx1 = max(bx1, x); by0 = min(by0, y); by1 = max(by1, y)
            for (nx, ny) in [(x + 1, y), (x - 1, y), (x, y + 1), (x, y - 1)] {
                guard nx >= x0, nx <= x1, ny >= y0, ny <= y1 else { continue }
                let k = (ny - y0) * ww + (nx - x0)
                if seen[k] || img.at(nx, ny) < thr { continue }
                seen[k] = true
                stack.append((nx, ny))
            }
        }
        let boxArea = Double((bx1 - bx0 + 1) * (by1 - by0 + 1))
        guard Double(filled) / boxArea > 0.4 else { return nil }   // a line (a shaft), not a ball
        // moments over the blob's box plus a 2 px margin, edge pixels fractional
        let mx0 = max(x0, bx0 - 2), mx1 = min(x1, bx1 + 2), my0 = max(y0, by0 - 2), my1 = min(y1, by1 + 2)
        var s0 = 0.0, su = 0.0, sv = 0.0
        var wts: [(Double, Double, Double)] = []
        wts.reserveCapacity((mx1 - mx0 + 1) * (my1 - my0 + 1))
        for y in my0...my1 { for x in mx0...mx1 {
            let c = min(1, max(0, (Double(img.at(x, y)) - bg) / contrast))
            if c < 0.08 { continue }
            s0 += c; su += c * Double(x); sv += c * Double(y)
            wts.append((Double(x), Double(y), c))
        } }
        guard s0 > 3 else { return nil }
        let mu = su / s0, mv = sv / s0
        var cuu = 0.0, cvv = 0.0, cuv = 0.0
        for (x, y, c) in wts { let du = x - mu, dv = y - mv; cuu += c * du * du; cvv += c * dv * dv; cuv += c * du * dv }
        cuu /= s0; cvv /= s0; cuv /= s0
        let mid = (cuu + cvv) / 2, rad = sqrt(max(0, (cuu - cvv) * (cuu - cvv) / 4 + cuv * cuv))
        let lMin = max(1e-6, mid - rad), lMax = mid + rad
        let d = 4 * sqrt(lMin)
        guard d <= maxD else { return nil }
        return Blob(u: mu, v: mv, d: d, peak: Double(peak), elong: sqrt(lMax / lMin))
    }

    // MARK: - to the page

    private func emit() {
        guard let a = addr else { return }
        let g = gravAtLock ?? gravLatest
        var js = String(format: "window._nativeBall && window._nativeBall({v:1,W:%d,H:%d,fx:%.3f,fy:%.3f,cx:%.3f,cy:%.3f,kSrc:'%@',fps:%.1f,exp:%.6f,",
                        W, H, fx, fy, pcx, pcy, kSrc, fps, exposureS)
        if let g { js += String(format: "grav:[%.5f,%.5f,%.5f],", g.x, g.y, g.z) } else { js += "grav:null," }
        js += String(format: "addr:{u:%.3f,v:%.3f,d:%.3f,n:%d},", a.u, a.v, a.d, addrN)
        if let tp = targetPx { js += String(format: "tgt:{u:%.2f,v:%.2f},", Double(tp.x), Double(tp.y)) } else { js += "tgt:null," }
        js += String(format: "tp:%.6f,obs:[", lastPresentT)
        js += track.map { String(format: "[%.6f,%.3f,%.3f,%.3f,%.0f,%.2f]", $0.t, $0.b.u, $0.b.v, $0.b.d, $0.b.peak, $0.b.elong) }
                   .joined(separator: ",")
        js += "]});"
        DispatchQueue.main.async { [weak self] in self?.evaluator?(js) }
        report("shot", "\(track.count) frames")
    }

    private func report(_ state: String, _ detail: String) {
        let d = detail.replacingOccurrences(of: "\\", with: "\\\\")
                      .replacingOccurrences(of: "'", with: "\\'")
                      .replacingOccurrences(of: "\n", with: " ")
        let js = "window._nativeBallCam && window._nativeBallCam('\(state)','\(d)');"
        DispatchQueue.main.async { [weak self] in self?.evaluator?(js) }
    }
}

// MARK: - the setup sheet

/// Full-screen preview. Tap the ball, then the target. Shows the camera's
/// tilt from CoreMotion: if a level tripod reads anything but ~0 roll, the
/// camera-axis mapping is wrong, and that should be found here, on day one,
/// not in the data afterwards.
struct BallCamSheet: View {
    @ObservedObject var cam = BallCam.shared

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            BallCamPreview(cam: cam, ball: cam.ballMark, ballR: cam.ballMarkR, target: cam.targetMark)
                .ignoresSafeArea()
            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(cam.headline).font(.system(size: 20, weight: .semibold))
                    if !cam.detail.isEmpty { Text(cam.detail).font(.system(size: 14)) }
                    if let p = cam.pitchDeg, let r = cam.rollDeg {
                        Text(String(format: "Lens %.0f\u{00B0} %@ \u{00B7} roll %.0f\u{00B0}",
                                    abs(p), p < 0 ? "down" : "up", r))
                            .font(.system(size: 13, design: .monospaced)).opacity(0.85)
                    }
                }
                .foregroundColor(Color(red: 0.941, green: 0.929, blue: 0.886))
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.black.opacity(0.55))
                Spacer()
                HStack(spacing: 12) {
                    Button("Turn off") { cam.stop() }
                        .padding(.vertical, 12).padding(.horizontal, 18)
                        .background(Color.black.opacity(0.55)).foregroundColor(.white).cornerRadius(10)
                    Spacer()
                    Button("Done") { cam.showSetup = false }
                        .padding(.vertical, 12).padding(.horizontal, 26)
                        .background(Color(red: 0.235, green: 0.29, blue: 0.188))
                        .foregroundColor(Color(red: 0.941, green: 0.929, blue: 0.886)).cornerRadius(10)
                        .disabled(cam.ballMark == nil).opacity(cam.ballMark == nil ? 0.5 : 1)
                }
                .padding(16)
            }
        }
        .statusBarHidden(true)
    }
}

struct BallCamPreview: UIViewRepresentable {
    let cam: BallCam
    let ball: CGPoint?
    let ballR: CGFloat
    let target: CGPoint?

    final class PView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var pl: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
        let ballRing = CAShapeLayer(), targetMark = CAShapeLayer()
        var onTap: ((CGPoint) -> Void)?
        var coordinatorRef: AnyObject?
        var rotationObs: NSKeyValueObservation?
    }

    func makeUIView(context: Context) -> PView {
        let v = PView()
        v.pl.session = cam.session
        v.pl.videoGravity = .resizeAspect
        for l in [v.ballRing, v.targetMark] {
            l.fillColor = UIColor.clear.cgColor; l.lineWidth = 2.5
            v.layer.addSublayer(l)
        }
        v.ballRing.strokeColor = UIColor(red: 0.79, green: 0.82, blue: 0.68, alpha: 1).cgColor
        v.targetMark.strokeColor = UIColor(red: 0.71, green: 0.39, blue: 0.18, alpha: 1).cgColor
        // keep the picture level with the horizon however the phone is mounted
        if #available(iOS 17.0, *), let dev = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) {
            let rc = AVCaptureDevice.RotationCoordinator(device: dev, previewLayer: v.pl)
            v.coordinatorRef = rc
            v.rotationObs = rc.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.initial, .new]) { [weak v] rc, _ in
                DispatchQueue.main.async {
                    guard let conn = v?.pl.connection else { return }
                    let a = rc.videoRotationAngleForHorizonLevelPreview
                    if conn.isVideoRotationAngleSupported(a) { conn.videoRotationAngle = a }
                }
            }
        }
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped(_:)))
        v.addGestureRecognizer(tap)
        context.coordinator.view = v
        return v
    }

    func updateUIView(_ v: PView, context: Context) {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        if let b = ball {
            let c = v.pl.layerPointConverted(fromCaptureDevicePoint: b)
            let e = v.pl.layerPointConverted(fromCaptureDevicePoint: CGPoint(x: b.x + ballR, y: b.y))
            let r = max(10, hypot(e.x - c.x, e.y - c.y) + 6)
            v.ballRing.path = UIBezierPath(ovalIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)).cgPath
        } else { v.ballRing.path = nil }
        if let t = target {
            let c = v.pl.layerPointConverted(fromCaptureDevicePoint: t)
            let p = UIBezierPath()
            p.move(to: CGPoint(x: c.x - 12, y: c.y)); p.addLine(to: CGPoint(x: c.x + 12, y: c.y))
            p.move(to: CGPoint(x: c.x, y: c.y - 12)); p.addLine(to: CGPoint(x: c.x, y: c.y + 12))
            v.targetMark.path = p.cgPath
        } else { v.targetMark.path = nil }
        CATransaction.commit()
    }

    func makeCoordinator() -> Coordinator { Coordinator(cam: cam) }

    final class Coordinator: NSObject {
        let cam: BallCam
        weak var view: PView?
        init(cam: BallCam) { self.cam = cam }
        @objc func tapped(_ g: UITapGestureRecognizer) {
            guard let v = view else { return }
            let p = v.pl.captureDevicePointConverted(fromLayerPoint: g.location(in: v))
            guard p.x >= 0, p.x <= 1, p.y >= 0, p.y <= 1 else { return }
            cam.handleTap(p)
        }
    }
}
