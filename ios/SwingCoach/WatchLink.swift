import Foundation
import HealthKit
import UIKit
import WatchConnectivity

/// The phone end of the Apple Watch sensor.
///
/// Receives swing segments from the SwingCoach watch app and injects them into
/// the web pipeline through the same entry point the DOT uses
/// (window._nativeSamples), tagged {src: "watch", v: frame version} so the page
/// can keep one sensor feeding the detector at a time. Binary layout is
/// defined in WatchMotionManager.ship(_:) — keep the two in lockstep.
///
/// Page -> phone: watchQuery (report pairing), watchStart (launch the watch
/// app into a capture session), watchStop, watchCtx (the round companion's
/// state: course, bag, scorecard — handed to the watch as its application
/// context, so the watch always holds the latest even if it was asleep).
/// Phone -> page: window._nativeWatch({paired, installed, reachable}),
/// window._nativeWatchEvt(evt, detail), window._watchCmd({cmd, ...}).
///
/// While the phone is locked the page's JS is suspended, so everything bound
/// for the page queues here and drains when the app is active again — the
/// same arrangement DotBluetoothManager uses for DOT samples.
final class WatchLink: NSObject {
    static let shared = WatchLink()

    /// Injected by WebContainer: runs JS in the hosted page.
    var evaluator: ((String) -> Void)?

    private let health = HKHealthStore()
    private var chunks: [UInt32: [Int: [String]]] = [:]   // swingId → idx → sample JSON
    private var triedAuth = false
    private var appActive = true
    private var pending: [String] = []

    override init() {
        super.init()
        let nc = NotificationCenter.default
        nc.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.appActive = false
        }
        nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.appActive = true
            self?.drain()
        }
    }

    func start() {
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    /// All JS bound for the page goes through here (main thread only).
    private func js(_ code: String) {
        if appActive, let evaluator { evaluator(code) } else { pending.append(code) }
    }
    private func drain() {
        guard appActive, let evaluator else { return }
        let q = pending
        pending.removeAll()
        for code in q { evaluator(code) }
    }

    /// One course's geometry for the watch's course library (asked for by
    /// the watch with needCourses; queued, so it arrives even if the watch
    /// app isn't running).
    func sendCourse(_ json: String) {
        let session = WCSession.default
        guard WCSession.isSupported(), session.activationState == .activated,
              session.isPaired, session.isWatchAppInstalled else { return }
        session.transferUserInfo(["course": json])
    }

    /// The round companion's state, from the page.
    func pushContext(_ json: String) {
        let session = WCSession.default
        guard WCSession.isSupported(), session.activationState == .activated,
              session.isPaired, session.isWatchAppInstalled else { return }
        try? session.updateApplicationContext(["ctx": json])
    }

    // MARK: page commands

    func report() {
        let s = WCSession.isSupported() ? WCSession.default : nil
        let ok = s?.activationState == .activated
        let paired = ok && (s?.isPaired ?? false)
        let installed = ok && (s?.isWatchAppInstalled ?? false)
        let reachable = ok && (s?.isReachable ?? false)
        let code = "window._nativeWatch && window._nativeWatch({paired:\(paired),installed:\(installed),reachable:\(reachable)});"
        // Ask the watch what it's doing, so a freshly loaded page knows
        // whether a session is running (it answers with a capturing/stopped event).
        if reachable, let s { s.sendMessage(["cmd": "status"], replyHandler: nil, errorHandler: nil) }
        DispatchQueue.main.async { [self] in js(code) }
    }

    /// Launches the watch app straight into a capture session (the watch's
    /// WKApplicationDelegate receives the workout configuration).
    func startSession() {
        guard HKHealthStore.isHealthDataAvailable() else {
            event("error", "Health isn't available on this iPhone, so it can't start the watch. Open Downrange on the watch and tap Start session.")
            return
        }
        let cfg = HKWorkoutConfiguration()
        cfg.activityType = .golf
        cfg.locationType = .outdoor
        health.startWatchApp(with: cfg) { [weak self] ok, error in
            guard let self else { return }
            if ok { return }   // the watch reports "capturing" once it's running
            // First time through, the phone may need workout permission before
            // it is allowed to start a workout on the watch.
            if !self.triedAuth {
                self.triedAuth = true
                self.health.requestAuthorization(toShare: [HKObjectType.workoutType()], read: []) { _, _ in
                    self.startSession()
                }
                return
            }
            let why = error?.localizedDescription ?? "unknown error"
            self.event("error", "Couldn't start the watch (\(why)). Open Downrange on the watch and tap Start session.")
        }
    }

    func stopSession() {
        let session = WCSession.default
        guard WCSession.isSupported(), session.activationState == .activated else { return }
        let msg: [String: Any] = ["cmd": "stop"]
        if session.isReachable {
            session.sendMessage(msg, replyHandler: nil) { _ in session.transferUserInfo(msg) }
        } else {
            session.transferUserInfo(msg)
        }
    }

    private func event(_ evt: String, _ detail: String = "") {
        let d = detail.replacingOccurrences(of: "\\", with: "\\\\")
                      .replacingOccurrences(of: "'", with: "\\'")
        DispatchQueue.main.async { [self] in
            js("window._nativeWatchEvt ? window._nativeWatchEvt('\(evt)','\(d)') : (window._nativeStatus && window._nativeStatus('\(evt == "stopped" ? "disconnected" : "ready")','Apple Watch \(evt)',null));")
        }
    }

    // MARK: decode + inject

    private func handle(_ data: Data) {
        guard data.count >= 24 else { return }
        var off = 0
        func u16() -> UInt16 { defer { off += 2 }; return data.readLE(off) }
        func u32() -> UInt32 { defer { off += 4 }; return data.readLE(off) }
        func f64() -> Double { defer { off += 8 }; return Double(bitPattern: data.readLE(off)) }
        func f32() -> Double { defer { off += 4 }; return Double(Float32(bitPattern: data.readLE(off))) }
        let magic = u32()
        // "SWG1": build-1 watch frames. "SWG2": DOT-convention frames.
        let version: Int
        switch magic {
        case 0x5357_4731: version = 1
        case 0x5357_4732: version = 2
        default: return
        }
        let id = u32()
        let idx = Int(u16()), total = Int(u16())
        let t0 = f64()
        let n = Int(u32())
        guard data.count >= 24 + n * 40, total > 0, idx < total else { return }
        // Every chunk carries the swing's meta after its samples (watch
        // build 4+): UInt16 length + JSON {club, hole, ep0}. ep0 is the wall
        // clock (epoch ms) of t0, so each sample can carry "ep" like a DOT
        // sample does and the phone can place the shot on its GPS trail.
        var meta: [String: Any] = [:]
        let metaAt = 24 + n * 40
        if data.count >= metaAt + 2 {
            let len = Int(data.readLE(metaAt) as UInt16)
            if data.count >= metaAt + 2 + len,
               let obj = try? JSONSerialization.jsonObject(with: data.subdata(in: (metaAt + 2)..<(metaAt + 2 + len))),
               let dict = obj as? [String: Any] { meta = dict }
        }
        let ep0 = meta["ep0"] as? Double
        var out: [String] = []
        out.reserveCapacity(n)
        for _ in 0..<n {
            let dt = f32(), roll = f32(), pitch = f32(), yaw = f32()
            let ax = f32(), ay = f32(), az = f32()
            let gx = f32(), gy = f32(), gz = f32()
            let ep = ep0.map { String(format: ",\"ep\":%.0f", $0 + dt * 1000) } ?? ""
            out.append(String(
                format: "{\"t\":%.6f,\"roll\":%.3f,\"pitch\":%.3f,\"yaw\":%.3f,\"ax\":%.4f,\"ay\":%.4f,\"az\":%.4f,\"gx\":%.3f,\"gy\":%.3f,\"gz\":%.3f",
                t0 + dt, roll, pitch, yaw, ax, ay, az, gx, gy, gz) + ep + "}")
        }
        var tag = "src:'watch',v:\(version)"
        if let club = meta["club"] as? String,
           club.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }) {
            tag += ",club:'\(club)'"
        }
        if let hole = meta["hole"] as? Int { tag += ",hole:\(hole)" }
        // stream health: pauses so far, seconds missed, how long it had been running
        for k in ["pauses", "pausedS", "runS"] {
            if let v = (meta[k] as? NSNumber)?.doubleValue, v.isFinite { tag += ",\(k):\(v)" }
        }
        DispatchQueue.main.async { [self] in
            chunks[id, default: [:]][idx] = out
            guard chunks[id]?.count == total else { return }
            let all = (0..<total).compactMap { chunks[id]?[$0] }.flatMap { $0 }
            chunks[id] = nil
            inject(all, tag: tag)
        }
    }

    private func inject(_ samples: [String], tag: String) {
        guard !samples.isEmpty else { return }
        js("window._nativeWatchEvt && window._nativeWatchEvt('swing','');")
        // feed in slices so no single evaluateJavaScript call gets huge
        var i = 0
        while i < samples.count {
            let part = samples[i..<min(i + 300, samples.count)]
            js("window._nativeSamples && window._nativeSamples([\(part.joined(separator: ","))],{\(tag)});")
            i += 300
        }
    }

    /// Round-companion edits from the watch (club, hole, putts/score).
    private func handleCommand(_ cmd: [String: Any]) {
        guard JSONSerialization.isValidJSONObject(cmd),
              let data = try? JSONSerialization.data(withJSONObject: cmd),
              let json = String(data: data, encoding: .utf8) else { return }
        DispatchQueue.main.async { [self] in
            js("window._watchCmd && window._watchCmd(\(json));")
        }
    }

    private func handleEvent(_ msg: [String: Any]) {
        if let cmd = msg["wcmd"] as? [String: Any] { handleCommand(cmd); return }
        guard let evt = msg["evt"] as? String else { return }
        switch evt {
        case "capturing":
            let rate = (msg["rate"] as? Int) ?? 200
            let warn = (msg["warn"] as? String).map { " — " + $0 } ?? ""
            event("capturing", "Apple Watch capturing at \(rate) Hz" + warn)
        case "stopped":
            event("stopped")
        case "error":
            event("error", (msg["detail"] as? String) ?? "The watch couldn't start capturing.")
        default: break
        }
    }
}

// MARK: - WCSessionDelegate (phone side)

extension WatchLink: WCSessionDelegate {
    func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState,
                 error: Error?) { report() }
    func sessionDidBecomeInactive(_ session: WCSession) {}
    func sessionDidDeactivate(_ session: WCSession) { session.activate() }
    func sessionWatchStateDidChange(_ session: WCSession) { report() }
    func sessionReachabilityDidChange(_ session: WCSession) { report() }

    func session(_ session: WCSession, didReceiveMessageData messageData: Data) {
        handle(messageData)
    }
    func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        if let blob = userInfo["blob"] as? Data { handle(blob) }
        else { handleEvent(userInfo) }
    }
    func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        handleEvent(message)
    }
}

private extension Data {
    func readLE<T: FixedWidthInteger>(_ offset: Int) -> T {
        var v: T = 0
        _ = Swift.withUnsafeMutableBytes(of: &v) { dst in
            copyBytes(to: dst, from: offset..<(offset + MemoryLayout<T>.size))
        }
        return T(littleEndian: v)
    }
}
