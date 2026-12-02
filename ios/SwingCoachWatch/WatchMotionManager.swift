import Foundation
import CoreMotion
import HealthKit
import WatchConnectivity
import WatchKit

/// Captures wrist motion on the watch and ships each detected swing to the
/// iPhone, where it enters the same analysis pipeline the Movella DOT feeds.
///
/// Two capture paths:
/// - Series 8 / Ultra and later (watchOS 10+): CMBatchedSensorManager device
///   motion at 200 Hz — Apple's API built for golf-swing analysis. Requires
///   an active HealthKit workout session.
/// - Older watches: CMMotionManager device motion at 100 Hz. (Measured on a
///   Series 4, 2026-12-01: no clipping up to 30 g / 1,940 deg/s, and the
///   impact shock is clearly visible — see claude/series4-range-session.md.)
///
/// Both need the HealthKit workout session to keep running with the screen
/// off. If it isn't, the stream pauses whenever the screen goes dark and
/// swings in those pauses are never seen — so pauses are counted, shown on
/// the Session page and shipped with each swing.
///
/// Detection here is deliberately crude (gyro burst → quiet → cut segment);
/// the real segmentation/metrics run in the shared pipeline on the phone.
final class WatchMotionManager: NSObject, ObservableObject {
    /// One instance: the app's UI and the delegate that the phone's
    /// startWatchApp wakes both drive the same capture.
    static let shared = WatchMotionManager()

    enum State { case idle, starting, capturing, unsupported, error }

    @Published var state: State = .idle
    @Published var detail = ""
    @Published var swingCount = 0
    @Published var highRate = true
    /// Why capture may stop with the screen off (missing Health permission,
    /// workout session failed), or "" when the session is running properly.
    @Published var warning = ""
    /// Sensor-stream pauses this session (gaps > 0.5 s in sensor time).
    @Published var pauses = 0
    @Published var pausedSeconds = 0.0

    private let health = HKHealthStore()
    private var workout: HKWorkoutSession?
    private let batched = CMBatchedSensorManager()
    private let classic = CMMotionManager()
    // Older-watch motion goes to its own queue, not .main: the main thread is
    // throttled or stopped while the app is in the background.
    private let motionQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "downrange.motion"
        q.maxConcurrentOperationCount = 1
        q.qualityOfService = .userInitiated
        return q
    }()
    // pause bookkeeping, touched only on the sensor queue
    private var lastFeedT: Double?
    private var streamStartT = 0.0
    private var pauseCount = 0
    private var pausedTotal = 0.0

    // ring buffer of converted samples (~12 s at 200 Hz)
    private struct S {
        var t, roll, pitch, yaw, ax, ay, az, gx, gy, gz: Double
    }
    private var buf: [S] = []
    private let bufMax = 2400

    // Burst segmentation. The phone's detector (P in dashboard.html) only ends
    // a swing after 0.6 s below 40 deg/s, capped 6 s after the burst; the
    // segment must contain that ending, so these match it (with margin).
    private let BURST_DPS = 450.0     // P.SWING_GYRO
    private let LOUD_DPS = 40.0       // P.QUIET_GYRO
    private let QUIET_S = 0.75        // P.QUIET_TIME 0.6 + margin
    private let PRE_S = 3.0           // P.PRE_BUFFER: address context
    private let MAX_SWING_S = 6.2     // P.MAX_SWING_WINDOW 6.0 + margin
    private var burstT: Double?
    private var lastLoudT = 0.0
    private var cooldownUntil = 0.0
    private var lastShippedT = -Double.infinity
    private var swingId: UInt32 = 0

    // Frame conventions (see feed): which way CoreMotion's quaternion turns,
    // decided from gravity, and whether the crown points at the elbow.
    private var qVotes = 0
    private var crownTowardHand = true

    private override init() {
        super.init()
        if WCSession.isSupported() {
            WCSession.default.delegate = self
            WCSession.default.activate()
        }
    }

    // MARK: session control

    func start() {
        guard state != .capturing && state != .starting else { return }
        state = .starting
        detail = "requesting permissions…"
        health.requestAuthorization(toShare: [HKObjectType.workoutType()], read: []) { [weak self] _, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                // Without permission to save workouts the session can't keep the
                // app awake: capture would only run while the screen is on.
                self.warning = self.health.authorizationStatus(for: HKObjectType.workoutType()) == .sharingAuthorized
                    ? "" : "Health permission for workouts is off, so capture pauses when the screen goes dark. On your iPhone: Health → profile → Apps → Downrange → turn Workouts on."
                self.beginCapture()
            }
        }
    }

    private func beginCapture() {
        // The DOT's +x runs toward the hand. The watch's +x points at the
        // crown, which is toward the hand when the crown is on the hand side
        // (left wrist + crown right, the default, or right wrist + crown left).
        let dev = WKInterfaceDevice.current()
        crownTowardHand = (dev.wristLocation == .left) == (dev.crownOrientation == .right)
        qVotes = 0
        // A workout session keeps the app running with the wrist down and is
        // required for batched (200 Hz) sensor delivery.
        let cfg = HKWorkoutConfiguration()
        cfg.activityType = .golf
        cfg.locationType = .outdoor
        do {
            workout = try HKWorkoutSession(healthStore: health, configuration: cfg)
            workout?.delegate = self
            workout?.startActivity(with: Date())
        } catch {
            state = .error
            detail = "couldn't start a workout session: \(error.localizedDescription)"
            sendEvent("error", extra: ["detail": "The watch couldn't start a workout session: \(error.localizedDescription)"])
            return
        }
        buf.removeAll(keepingCapacity: true)
        burstT = nil
        lastFeedT = nil
        pauseCount = 0
        pausedTotal = 0
        pauses = 0
        pausedSeconds = 0
        if CMBatchedSensorManager.isDeviceMotionSupported {
            highRate = true
            batched.startDeviceMotionUpdates { [weak self] batch, error in
                if let error {
                    DispatchQueue.main.async {
                        self?.state = .error
                        self?.detail = "sensor stream ended: \(error.localizedDescription)"
                        self?.sendEvent("error", extra: ["detail": "The watch's sensor stream ended: \(error.localizedDescription)"])
                    }
                    return
                }
                for dm in batch ?? [] { self?.feed(dm) }
            }
            state = .capturing
            detail = "swing away — each swing is sent to the phone"
        } else if classic.isDeviceMotionAvailable {
            highRate = false
            classic.deviceMotionUpdateInterval = 1.0 / 100.0
            classic.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: motionQueue) { [weak self] dm, _ in
                if let dm { self?.feed(dm) }
            }
            state = .capturing
            detail = "older watch: 100 Hz"
        } else {
            state = .unsupported
            detail = "this watch doesn't expose motion data"
            sendEvent("error", extra: ["detail": "This watch doesn't expose motion data."])
            workout?.end()
            workout = nil
            return
        }
        var extra: [String: Any] = ["rate": highRate ? 200 : 100]
        if !warning.isEmpty { extra["warn"] = warning }
        sendEvent("capturing", extra: extra)
    }

    func stop() {
        if CMBatchedSensorManager.isDeviceMotionSupported { batched.stopDeviceMotionUpdates() }
        classic.stopDeviceMotionUpdates()
        workout?.end()
        workout = nil
        state = .idle
        detail = ""
        sendEvent("stopped")
    }

    // MARK: sample conversion (watch frame → the DOT's conventions)
    //
    // The pipeline was built on the DOT, so a watch sample has to mean what a
    // DOT sample means:
    // - roll/pitch/yaw: ZYX Euler (roll about +x, pitch about +y, yaw about
    //   +z, z up). CoreMotion's own attitude.roll is about y and .pitch about
    //   x — the reverse — so Euler is recomputed from the quaternion.
    // - +x along the forearm toward the hand (the forearm direction the hand
    //   path is drawn from).
    // - acceleration: gravity-free, earth frame, m/s², the way the body
    //   actually accelerated. CoreMotion reports acceleration with the
    //   opposite sign (flat, face up, it reads gravity as z = -1 g, where a
    //   physical accelerometer reads +1 g), so userAcceleration is negated.
    // Build 1 shipped CoreMotion's values as-is; frames from here on are
    // version 2 ("SWG2") so old and new data never get mixed up.

    private func feed(_ dm: CMDeviceMotion) {
        // A gap in sensor time means the stream stopped (screen off with no
        // running workout session, most likely). Anything swung then is lost.
        if let last = lastFeedT {
            let gap = dm.timestamp - last
            if gap > 0.5 {
                pauseCount += 1
                pausedTotal += gap
                streamStartT = dm.timestamp
                let n = pauseCount, tot = pausedTotal
                DispatchQueue.main.async { self.pauses = n; self.pausedSeconds = tot }
            }
        } else {
            streamStartT = dm.timestamp
        }
        lastFeedT = dm.timestamp
        var q = dm.attitude.quaternion
        // CoreMotion doesn't spell out which way its quaternion turns. Gravity
        // settles it: device-frame gravity turned into the reference frame
        // must point straight down. Vote on samples where the two readings
        // disagree (any tilted moment); flat ones can't tell them apart.
        let g = dm.gravity
        let fwd = Self.rotate(q, g.x, g.y, g.z).2
        let inv = Self.rotate(CMQuaternion(x: -q.x, y: -q.y, z: -q.z, w: q.w), g.x, g.y, g.z).2
        if abs(fwd - inv) > 0.3 { qVotes += fwd < inv ? 1 : -1 }
        if qVotes < 0 { q = CMQuaternion(x: -q.x, y: -q.y, z: -q.z, w: q.w) }

        var bx = dm.userAcceleration.x, by = dm.userAcceleration.y
        let bz = dm.userAcceleration.z
        var wx = dm.rotationRate.x, wy = dm.rotationRate.y
        let wz = dm.rotationRate.z
        if !crownTowardHand {
            // Turn the body frame 180° about z so +x points at the hand:
            // vectors (x, y, z) → (-x, -y, z), quaternion q ⊗ (0, 0, 0, 1).
            bx = -bx; by = -by; wx = -wx; wy = -wy
            q = CMQuaternion(x: q.y, y: -q.x, z: q.w, w: -q.z)
        }
        let k = -9.80665   // g → m/s², and CoreMotion's sign → physical
        let (ax, ay, az) = Self.rotate(q, bx * k, by * k, bz * k)

        // ZYX Euler from a body→reference quaternion (the DOT's convention)
        let (qw, qx, qy, qz) = (q.w, q.x, q.y, q.z)
        let roll = atan2(2 * (qw * qx + qy * qz), 1 - 2 * (qx * qx + qy * qy))
        let pitch = asin(max(-1, min(1, 2 * (qw * qy - qz * qx))))
        let yaw = atan2(2 * (qw * qz + qx * qy), 1 - 2 * (qy * qy + qz * qz))

        let d = 180.0 / Double.pi
        let s = S(t: dm.timestamp,
                  roll: roll * d, pitch: pitch * d, yaw: yaw * d,
                  ax: ax, ay: ay, az: az,
                  gx: wx * d,   // body frame, deg/s — same as DOT
                  gy: wy * d,
                  gz: wz * d)
        buf.append(s)
        if buf.count > bufMax { buf.removeFirst(buf.count - bufMax) }
        detect(s)
    }

    /// v' = q · v · q⁻¹ (device → reference frame)
    private static func rotate(_ q: CMQuaternion, _ x: Double, _ y: Double, _ z: Double)
        -> (Double, Double, Double) {
        let qw = q.w, qx = q.x, qy = q.y, qz = q.z
        // t = 2 q_vec × v
        let tx = 2 * (qy * z - qz * y)
        let ty = 2 * (qz * x - qx * z)
        let tz = 2 * (qx * y - qy * x)
        // v' = v + w t + q_vec × t
        return (x + qw * tx + (qy * tz - qz * ty),
                y + qw * ty + (qz * tx - qx * tz),
                z + qw * tz + (qx * ty - qy * tx))
    }

    // MARK: crude burst detection → cut and ship a segment

    private func detect(_ s: S) {
        let gmag = (s.gx * s.gx + s.gy * s.gy + s.gz * s.gz).squareRoot()
        if s.t < cooldownUntil { return }
        if burstT == nil {
            if gmag > BURST_DPS { burstT = s.t; lastLoudT = s.t }
            return
        }
        if gmag > LOUD_DPS { lastLoudT = s.t }
        if s.t - lastLoudT > QUIET_S || s.t - burstT! > MAX_SWING_S {
            // never resend samples the previous swing already carried
            let from = max(burstT! - PRE_S, lastShippedT + 1e-6)
            let seg = buf.filter { $0.t >= from }
            if let last = seg.last { lastShippedT = last.t }
            burstT = nil
            cooldownUntil = s.t + 0.5
            // stream health travels with the swing, so the phone can tell a
            // swing caught just after a pause from one in a continuous stream
            let stream: [String: Any] = [
                "pauses": pauseCount, "pausedS": (pausedTotal * 10).rounded() / 10,
                "runS": seg.first.map { (($0.t - streamStartT) * 10).rounded() / 10 } ?? 0,
            ]
            ship(seg, stream: stream)
        }
    }

    // MARK: transfer to the phone
    // Binary chunks ≤ ~30 KB (WCSession message limit is 64 KB).
    // Layout, little-endian:
    //   UInt32 magic "SWG1" (0x53574731) · UInt32 swingId ·
    //   UInt16 chunkIdx · UInt16 chunkCount · Float64 t0 ·
    //   UInt32 sampleCount · then per sample 10×Float32:
    //   dt(from t0), roll, pitch, yaw, ax, ay, az, gx, gy, gz

    private func ship(_ seg: [S], stream: [String: Any]) {
        guard seg.count >= 40 else { return }   // noise, not a swing
        // On the main thread: the round model (club, hole) lives there, and
        // the wrist read-out is a few milliseconds of arithmetic.
        DispatchQueue.main.async { self.shipOnMain(seg, stream: stream) }
    }

    private func shipOnMain(_ seg: [S], stream: [String: Any]) {
        let round = RoundModel.shared
        let quick = SwingQuick.analyse(
            seg.map { QSample(t: $0.t, ax: $0.ax, ay: $0.ay, az: $0.az, gx: $0.gx, gy: $0.gy, gz: $0.gz) },
            leverM: round.clubLeverM)
        // The burst detector here is deliberately loose (anything past
        // 450 deg/s: a waggle, pulling a club, a gesture). The phone runs the
        // same segmentation as SwingQuick and drops whatever it rejects, so a
        // burst that isn't a swing is dropped here too: no send, no count, no
        // buzz. That was most of "it buzzes too much".
        guard let quick else { return }
        round.didSwing(quick)
        swingId &+= 1
        let t0 = seg[0].t
        // Trailer on every chunk: UInt16 length + JSON {club, hole, ep0} — see WatchLink.handle.
        var meta = round.swingMeta(t0: t0)
        meta.merge(stream) { a, _ in a }
        let metaJSON = (try? JSONSerialization.data(withJSONObject: meta)) ?? Data()
        let perChunk = 700
        let chunks = stride(from: 0, to: seg.count, by: perChunk).map {
            Array(seg[$0..<min($0 + perChunk, seg.count)])
        }
        for (idx, part) in chunks.enumerated() {
            var d = Data(capacity: 24 + part.count * 40 + 2 + metaJSON.count)
            d.appendLE(UInt32(0x5357_4732))   // "SWG2": DOT-convention frames
            d.appendLE(swingId)
            d.appendLE(UInt16(idx))
            d.appendLE(UInt16(chunks.count))
            d.appendLE(t0.bitPattern)
            d.appendLE(UInt32(part.count))
            for s in part {
                for v in [s.t - t0, s.roll, s.pitch, s.yaw,
                          s.ax, s.ay, s.az, s.gx, s.gy, s.gz] {
                    d.appendLE(Float32(v).bitPattern)
                }
            }
            d.appendLE(UInt16(metaJSON.count))
            d.append(metaJSON)
            send(d)
        }
        swingCount += 1
        // Held-out swings (implausible timing) are still sent so the phone can
        // record them, but only a real swing earns a tap — a light one.
        if quick.implausible == nil { Haptics.tap(.click) }
    }

    private func send(_ data: Data) {
        let session = WCSession.default
        guard session.activationState == .activated else { return }
        if session.isReachable {
            session.sendMessageData(data, replyHandler: nil) { _ in
                // reachable send failed — fall back to the background queue
                session.transferUserInfo(["blob": data])
            }
        } else {
            session.transferUserInfo(["blob": data])
        }
    }

    private func sendEvent(_ name: String, extra: [String: Any] = [:]) {
        let session = WCSession.default
        guard session.activationState == .activated else { return }
        var msg: [String: Any] = ["evt": name]
        for (k, v) in extra { msg[k] = v }
        if session.isReachable { session.sendMessage(msg, replyHandler: nil, errorHandler: nil) }
        else { session.transferUserInfo(msg) }
    }
}

// MARK: - WCSessionDelegate (watch side)

// MARK: - Workout session: is it actually keeping the app alive?

extension WatchMotionManager: HKWorkoutSessionDelegate {
    func workoutSession(_ workoutSession: HKWorkoutSession, didChangeTo toState: HKWorkoutSessionState,
                        from fromState: HKWorkoutSessionState, date: Date) {
        DispatchQueue.main.async {
            if toState == .running, self.warning.hasPrefix("The workout session") { self.warning = "" }
            if toState == .ended || toState == .stopped, self.state == .capturing {
                self.warning = "The workout session ended, so capture pauses when the screen goes dark. Stop and start the session again."
                self.sendEvent("capturing", extra: ["rate": self.highRate ? 200 : 100, "warn": self.warning])
            }
        }
    }
    func workoutSession(_ workoutSession: HKWorkoutSession, didFailWithError error: Error) {
        DispatchQueue.main.async {
            self.warning = "The workout session failed (\(error.localizedDescription)), so capture pauses when the screen goes dark."
            self.sendEvent("capturing", extra: ["rate": self.highRate ? 200 : 100, "warn": self.warning])
        }
    }
}

extension WatchMotionManager: WCSessionDelegate {
    func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState,
                 error: Error?) {
        // The phone's last round context, if it sent one while we were asleep.
        if let json = session.receivedApplicationContext["ctx"] as? String {
            RoundModel.shared.apply(contextJSON: json)
        }
    }

    // The round companion's state from the phone (course, bag, scorecard).
    func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        if let json = applicationContext["ctx"] as? String { RoundModel.shared.apply(contextJSON: json) }
    }

    // The phone's "Stop watch session" button
    func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        command(message)
    }
    func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        if let course = userInfo["course"] as? String {   // course library, from the phone
            RoundModel.shared.storeCourse(json: course)
            return
        }
        command(userInfo)
    }
    private func command(_ msg: [String: Any]) {
        guard let cmd = msg["cmd"] as? String else { return }
        DispatchQueue.main.async {
            switch cmd {
            case "stop": if self.state == .capturing || self.state == .starting { self.stop() }
            case "status":   // the phone (re)loaded and asks what we're doing
                self.sendEvent(self.state == .capturing ? "capturing" : "stopped",
                               extra: self.state == .capturing ? ["rate": self.highRate ? 200 : 100] : [:])
            case "start": self.start()
            default: break
            }
        }
    }
}

// MARK: - little-endian append helpers

private extension Data {
    mutating func appendLE(_ v: UInt16) { var x = v.littleEndian; Swift.withUnsafeBytes(of: &x) { append(contentsOf: $0) } }
    mutating func appendLE(_ v: UInt32) { var x = v.littleEndian; Swift.withUnsafeBytes(of: &x) { append(contentsOf: $0) } }
    mutating func appendLE(_ v: UInt64) { var x = v.littleEndian; Swift.withUnsafeBytes(of: &x) { append(contentsOf: $0) } }
}
