import Foundation

/// On-wrist swing read-out: a line-for-line port of the phone pipeline's
/// segmentation and the timing / speed / plane parts of its metrics
/// (dashboard.html: segmentSwing + computeMetricsJS, constant P). With the
/// phone locked its JS is suspended, so the watch has to compute what it
/// shows after a swing itself. Keep in lockstep with the JS: same
/// thresholds, same index arithmetic, so the two agree when both run.
///
/// Samples are in the DOT convention (see WatchMotionManager.feed): earth-
/// frame free acceleration in m/s², body-frame rates in deg/s.
struct QSample {
    var t, ax, ay, az, gx, gy, gz: Double
}

struct QuickSwing {
    var backswing: Double       // s
    var downswing: Double       // s, top → impact
    var tempo: Double           // backswing / downswing
    var handMph: Double
    var clubMph: Double         // estimate, with the 1.40 release calibration
    var peakDps: Double         // peak wrist rotation speed, top → impact
    var planeTilt: Double?      // deg from vertical of the downswing plane
    var turn: Double            // deg of wrist rotation, takeaway → top
    var implausible: String?    // why it isn't a swing, if it isn't
}

enum SwingQuick {
    // P in dashboard.html
    static let QUIET_GYRO = 40.0, SWING_GYRO = 450.0, MIN_SWING_PEAK_ACC = 20.0
    static let EFF_LEVER_K = 1.40
    static let TEMPO_MIN = 1.4, TEMPO_MAX = 4.5

    private static func gmag(_ s: QSample) -> Double { (s.gx * s.gx + s.gy * s.gy + s.gz * s.gz).squareRoot() }
    private static func amag(_ s: QSample) -> Double { (s.ax * s.ax + s.ay * s.ay + s.az * s.az).squareRoot() }
    private static func idxAt(_ s: [QSample], _ t: Double, _ dflt: Int) -> Int {
        for i in 0..<s.count where s[i].t >= t { return i }
        return dflt
    }

    static func analyse(_ s: [QSample], leverM: Double) -> QuickSwing? {
        // ---- segmentSwing ----
        let n = s.count
        if n < 20 { return nil }
        let gyro = s.map(gmag), acc = s.map(amag)
        guard let peakGyro = gyro.max(), peakGyro >= SWING_GYRO,
              let iPk = gyro.firstIndex(of: peakGyro) else { return nil }
        let lo = max(1, idxAt(s, s[iPk].t - 0.06, 0))
        let hi = max(lo, idxAt(s, s[iPk].t + 0.18, n - 1))
        func jerk(_ i: Int) -> Double {
            let dx = s[i].ax - s[i - 1].ax, dy = s[i].ay - s[i - 1].ay, dz = s[i].az - s[i - 1].az
            return (dx * dx + dy * dy + dz * dz).squareRoot()
        }
        var iImpact = -1
        for i in lo...hi where gyro[i] >= 0.5 * peakGyro && (iImpact < 0 || jerk(i) > jerk(iImpact)) {
            iImpact = i
        }
        if iImpact < 0 {
            iImpact = lo
            for i in lo...hi where jerk(i) > jerk(iImpact) { iImpact = i }
        }
        var imuFrac = 0.0
        if iImpact > 1 && iImpact < n - 1 {
            let y0 = jerk(iImpact - 1), y1 = jerk(iImpact), y2 = jerk(iImpact + 1)
            let den = y0 - 2 * y1 + y2
            if abs(den) > 1e-12 { imuFrac = max(-0.5, min(0.5, 0.5 * (y0 - y2) / den)) }
        }
        if (acc[lo...hi].max() ?? 0) < MIN_SWING_PEAK_ACC { return nil }

        var iTop: Int? = nil
        var k = iImpact - 2
        while k > 1 {
            if gyro[k] <= gyro[k - 1] && gyro[k] <= gyro[k + 1] && gyro[k] < 0.5 * peakGyro { iTop = k; break }
            k -= 1
        }
        if iTop == nil {
            let span = s[n - 1].t - s[0].t, dt = span / Double(max(1, n - 1))
            iTop = max(1, iImpact - Int((0.25 / dt).rounded()))
        }
        let i1 = iTop!
        var i = i1
        while i > 0 && gyro[i] < QUIET_GYRO { i -= 1 }
        while i > 0 && gyro[i] >= QUIET_GYRO { i -= 1 }
        let i0 = i, i2 = iImpact
        if !(i0 < i1 && i1 < i2) { return nil }
        let back0 = s[i1].t - s[i0].t, down0 = s[i2].t - s[i1].t
        if !(back0 > 0.1 && back0 < 3.0 && down0 > 0.18 && down0 < 1.0) { return nil }

        // ---- computeMetricsJS (timing, speed, turn, plane) ----
        let t = s.map { $0.t }
        let fI = max(-0.999, min(0.999, imuFrac))
        let jI = fI >= 0 ? min(n - 1, i2 + 1) : max(0, i2 - 1)
        let uI = abs(fI)
        let tI = t[i2] * (1 - uI) + t[jI] * uI
        let backswing = t[i1] - t[i0]
        let downswing = tI - t[i1]
        let tempo = downswing > 0 ? backswing / downswing : 0

        var implausible: String? = nil
        if downswing < 0.18 { implausible = String(format: "downswing of %.2fs is too quick to be a swing", downswing) }
        else if downswing > 0.60 { implausible = String(format: "downswing of %.2fs is too slow to be a swing", downswing) }
        else if backswing < 0.35 { implausible = String(format: "backswing of %.2fs is too quick to be a swing", backswing) }
        else if tempo > TEMPO_MAX || tempo < TEMPO_MIN { implausible = String(format: "tempo of %.1f is outside anything a golf swing produces", tempo) }

        // velocity: integrate free acc from the top, shock samples interpolated out
        let accV = s.map { [$0.ax, $0.ay, $0.az] }
        var accI = accV
        let aLo = i2 - 1, aHi = min(i2 + 3, n - 1)
        if aHi > aLo + 1 {
            var kk = 0
            for idx in (aLo + 1)..<aHi {
                let u = Double(kk + 1) / Double(aHi - aLo)
                for d in 0..<3 { accI[idx][d] = accV[aLo][d] * (1 - u) + accV[aHi][d] * u }
                kk += 1
            }
        }
        var vel = Array(repeating: [0.0, 0.0, 0.0], count: n)
        if i1 + 1 < n {
            for j in (i1 + 1)..<n {
                let dt = t[j] - t[j - 1]
                for d in 0..<3 { vel[j][d] = vel[j - 1][d] + accI[j][d] * dt }
            }
        }
        let vI = (0..<3).map { vel[i2][$0] * (1 - uI) + vel[jI][$0] * uI }
        let hand = (vI[0] * vI[0] + vI[1] * vI[1] + vI[2] * vI[2]).squareRoot()

        var om = 0.0
        for j in max(i1, i2 - 1)...i2 { om = max(om, gyro[j]) }
        let peak = gyro[i1...i2].max() ?? 0
        let club = (hand + om * Double.pi / 180 * leverM * EFF_LEVER_K) * 2.23694

        var rot = 0.0
        if i0 + 1 <= i1 { for j in (i0 + 1)...i1 { rot += gyro[j] * (t[j] - t[j - 1]) } }

        var tilt: Double? = nil
        var dirs: [[Double]] = []
        if i1 + 1 <= i2 {
            let vseg = Array(vel[(i1 + 1)...i2])
            let speeds = vseg.map { ($0[0] * $0[0] + $0[1] * $0[1] + $0[2] * $0[2]).squareRoot() }
            let thresh = max(0.5, 0.1 * (speeds.max() ?? 0))
            for q in 0..<vseg.count where speeds[q] > thresh { dirs.append(vseg[q].map { $0 / speeds[q] }) }
        }
        if dirs.count >= 3 {
            var A = [[0.0, 0.0, 0.0], [0.0, 0.0, 0.0], [0.0, 0.0, 0.0]]
            for d in dirs { for r in 0..<3 { for c in 0..<3 { A[r][c] += d[r] * d[c] } } }
            var nrm = smallestEigenvector(A)
            if nrm[2] < 0 { nrm = nrm.map { -$0 } }
            tilt = acos(min(1, max(-1, nrm[2]))) * 180 / Double.pi
        }
        return QuickSwing(backswing: backswing, downswing: downswing, tempo: tempo,
                          handMph: hand * 2.23694, clubMph: club, peakDps: peak,
                          planeTilt: tilt, turn: rot, implausible: implausible)
    }

    /// Jacobi rotation, as smallestEigenvector() in the JS.
    private static func smallestEigenvector(_ M: [[Double]]) -> [Double] {
        var a = M
        var V = [[1.0, 0.0, 0.0], [0.0, 1.0, 0.0], [0.0, 0.0, 1.0]]
        for _ in 0..<60 {
            var p = 0, q = 1, mx = abs(a[0][1])
            if abs(a[0][2]) > mx { p = 0; q = 2; mx = abs(a[0][2]) }
            if abs(a[1][2]) > mx { p = 1; q = 2; mx = abs(a[1][2]) }
            if mx < 1e-12 { break }
            let th = 0.5 * atan2(2 * a[p][q], a[q][q] - a[p][p])
            let c = cos(th), sn = sin(th)
            for k in 0..<3 { let kp = a[k][p], kq = a[k][q]; a[k][p] = c * kp - sn * kq; a[k][q] = sn * kp + c * kq }
            for k in 0..<3 { let pk = a[p][k], qk = a[q][k]; a[p][k] = c * pk - sn * qk; a[q][k] = sn * pk + c * qk }
            for k in 0..<3 { let vp = V[k][p], vq = V[k][q]; V[k][p] = c * vp - sn * vq; V[k][q] = sn * vp + c * vq }
        }
        let ev = [a[0][0], a[1][1], a[2][2]]
        var mi = 0
        if ev[1] < ev[mi] { mi = 1 }
        if ev[2] < ev[mi] { mi = 2 }
        return [V[0][mi], V[1][mi], V[2][mi]]
    }
}
