import Foundation
import CoreLocation
import WatchConnectivity
import WatchKit

/// The watch's round companion: distances, club, scorecard, last swing.
///
/// The phone is the brain for setting a round up (course search, greens,
/// pars, your bag and club distances), but once the phone is in a pocket its
/// page is suspended and can't answer anything. So the phone hands all of it
/// over as the watch's application context (see watchCtx() in dashboard.html)
/// and the watch carries on alone: its own GPS for front/middle/back, its own
/// club suggestion, its own scorecard. Edits go back to the phone as queued
/// commands, each stamped with when it was made; the newer edit wins on both
/// sides, so whichever device you last touched is right.
final class RoundModel: NSObject, ObservableObject {
    static let shared = RoundModel()

    typealias Coord = (lat: Double, lon: Double)
    struct Green { let c: Coord; let p: [Coord] }
    struct Hole { let n: Int; let par: Int?; let tee: Coord?; let g: Int? }
    struct Club: Identifiable, Equatable { let id: String; let name: String; let inches: Double }
    struct ClubDist { let id: String; let avg: Double; let n: Int }
    struct HoleCard: Codable {
        var putts = 0
        var score: Int? = nil        // confirmed total; nil = still counting
        var at: Double = 0           // ms epoch of the last edit
        var swings = 0               // full swings this watch counted here
        var phoneShots = 0           // shots the phone detected (when it last spoke)
        var pen = 0
        var par: Int? = nil
        var lastSwingLat: Double? = nil
        var lastSwingLon: Double? = nil
        var lastSwingAt: Double? = nil
    }
    struct LastSwing {
        let source: String           // "watch" or "phone"
        let club: String?
        let tempo, back, down: Double?
        let plane, turn, peakDps: Double?
        let implausible: Bool
    }
    struct FMB { let front, middle, back: Double }
    struct CourseEntry: Identifiable { let id: String; let name: String; let c: Coord?; let have: Bool }

    // from the phone
    @Published private(set) var active = false
    @Published private(set) var courseName: String?
    @Published private(set) var unit = "yd"
    @Published private(set) var bag: [Club] = []
    private var holes: [Int: Hole] = [:]
    private var greens: [Green] = []
    private var dists: [ClubDist] = []
    private var roundId: Double = 0
    private var phoneClubSeen: String?
    private var phoneLastSeen = 0

    // The course library: courses the phone has loaded. Geometry for each
    // arrives once (asked for with needCourses) and is kept on the watch, so a
    // round can be started here with the phone asleep in the bag.
    @Published private(set) var library: [CourseEntry] = []
    private var stored: [String: [String: Any]] = [:]   // id → geometry, as watchCourse() builds it
    private var askedFor: Set<String> = []
    private var courseId: String?

    // the watch's own state (persisted)
    @Published private(set) var hole = 1
    @Published private(set) var club = "driver"
    @Published private(set) var card: [Int: HoleCard] = [:]
    @Published private(set) var last: LastSwing?
    @Published private(set) var here: CLLocation?
    @Published private(set) var gpsNote = "Waiting for GPS…"
    private var holeAt: Double = 0
    private var recent: [QuickSwing] = []     // this session, for averages

    private let loc = CLLocationManager()
    private let store = UserDefaults.standard

    private override init() {
        super.init()
        loc.delegate = self
        loc.desiredAccuracy = kCLLocationAccuracyBest
        loc.distanceFilter = 2
        loadStore()
        restore()
        if active { startGPS() }
    }

    // MARK: phone → watch

    func apply(contextJSON json: String) {
        guard let data = json.data(using: .utf8),
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        DispatchQueue.main.async { self.apply(o) }
    }

    private func apply(_ o: [String: Any]) {
        unit = (o["unit"] as? String) == "m" ? "m" : "yd"
        bag = (o["bag"] as? [[String: Any]] ?? []).compactMap { (b: [String: Any]) -> Club? in
            guard let id = b["id"] as? String else { return nil }
            return Club(id: id, name: b["name"] as? String ?? id, inches: num(b["in"]) ?? 0)
        }
        dists = (o["dist"] as? [[String: Any]] ?? []).compactMap { (d: [String: Any]) -> ClubDist? in
            guard let id = d["id"] as? String, let avg = num(d["avg"]) else { return nil }
            return ClubDist(id: id, avg: avg, n: Int(num(d["n"]) ?? 0))
        }
        // A club change made on the phone comes across; otherwise the watch's own pick stands.
        if let pc = o["club"] as? String, pc != phoneClubSeen {
            phoneClubSeen = pc
            club = pc
        }
        if let l = o["last"] as? [String: Any], let n = int(l["n"]), n != phoneLastSeen {
            phoneLastSeen = n
            last = LastSwing(source: (l["sensor"] as? String) == "apple_watch" ? "phone · watch data" : "phone",
                             club: l["club"] as? String, tempo: num(l["tempo"]), back: num(l["back"]),
                             down: num(l["down"]), plane: num(l["plane"]), turn: num(l["turn"]),
                             peakDps: nil, implausible: (l["implausible"] as? Bool) ?? false)
        }
        if let lib = o["courses"] as? [[String: Any]] {
            var seen: [CourseEntry] = []
            for e in lib {
                guard let id = e["id"] as? String else { continue }
                seen.append(CourseEntry(id: id, name: e["name"] as? String ?? "Course",
                                        c: coord(e["c"]), have: stored[id] != nil))
            }
            library = seen
            let missing = seen.filter { !$0.have && !askedFor.contains($0.id) }.map { $0.id }
            if !missing.isEmpty {
                askedFor.formUnion(missing)
                send(["cmd": "needCourses", "ids": missing])
            }
        }
        if let r = o["round"] as? [String: Any] {
            let id = num(r["id"]) ?? 0
            // A round started here that the phone hasn't heard about yet is
            // newer than whatever the phone still shows: keep ours.
            let phoneBehind = active && id < roundId
            if !phoneBehind {
                if id != roundId {            // a new round: start the card fresh
                    roundId = id
                    card = [:]
                    hole = 1
                    holeAt = 0
                }
                courseName = r["course"] as? String
                courseId = r["cid"] as? String
                loadGeometry(r)
                saveGeometry(r)
                if let ph = int(r["hole"]), let pat = num(r["holeAt"]), pat > holeAt {
                    hole = ph
                    holeAt = pat
                }
                for (k, v) in r["card"] as? [String: [String: Any]] ?? [:] {
                    guard let n = Int(k) else { continue }
                    var hc = card[n] ?? HoleCard()
                    hc.phoneShots = Int(num(v["shots"]) ?? 0)
                    hc.pen = Int(num(v["pen"]) ?? 0)
                    if let p = num(v["par"]) { hc.par = Int(p) }
                    let at = num(v["at"]) ?? 0
                    if at > hc.at {
                        hc.putts = Int(num(v["putts"]) ?? 0)
                        hc.score = int(v["score"])
                        hc.at = at
                    }
                    card[n] = hc
                }
                if !active { active = true; startGPS() }
            }
        } else if active, let ended = num(o["ended"]), ended == roundId {
            // The phone ended this round. (No round at all just means the
            // phone hasn't caught up with one started here.)
            active = false
            stopGPS()
            // The round is over, so is the capture session it was running.
            if WatchMotionManager.shared.state == .capturing { WatchMotionManager.shared.stop() }
        }
        persist()
    }

    // MARK: distances and the suggestion

    var par: Int? { holes[hole]?.par ?? card[hole]?.par }

    private var green: Green? {
        if let gi = holes[hole]?.g, gi >= 0, gi < greens.count { return greens[gi] }
        guard let h = here else { return nil }
        return greens.min { dist(h.coordinate, $0.c) < dist(h.coordinate, $1.c) }
    }

    var fmb: FMB? {
        guard let h = here, let g = green else { return nil }
        let ds = g.p.map { dist(h.coordinate, $0) }
        let mid = dist(h.coordinate, g.c)
        return FMB(front: ds.min() ?? mid, middle: mid, back: ds.max() ?? mid)
    }

    /// suggestClubs() in the JS: the club whose average is nearest, if it is
    /// plausibly this shot (within 25 m or 25 %).
    var suggestion: (club: Club, avg: Double)? {
        guard let d = fmb?.middle else { return nil }
        let ranked = dists.filter { $0.n >= 2 }.sorted { abs($0.avg - d) < abs($1.avg - d) }
        guard let best = ranked.first, abs(best.avg - d) <= max(25, 0.25 * d) else { return nil }
        let c = bag.first { $0.id == best.id } ?? Club(id: best.id, name: best.id, inches: 0)
        return (c, best.avg)
    }

    func fmt(_ m: Double) -> String {
        unit == "m" ? "\(Int(m.rounded()))" : "\(Int((m * 1.09361).rounded()))"
    }

    var clubName: String { bag.first { $0.id == club }?.name ?? club }
    var clubLeverM: Double {
        let ins = bag.first { $0.id == club }?.inches ?? 0
        return (ins > 0 ? ins : 45.0) * 0.0254
    }

    // MARK: scorecard

    func shown(_ n: Int) -> Int {
        let c = card[n] ?? HoleCard()
        return c.score ?? (max(c.swings, c.phoneShots) + c.putts + c.pen)
    }
    var total: Int { card.keys.reduce(0) { $0 + shown($1) } }
    var thru: Int { card.keys.filter { shown($0) > 0 }.count }
    var vsPar: Int? {
        var diff = 0, any = false
        for (n, c) in card where shown(n) > 0 {
            guard let p = holes[n]?.par ?? c.par else { continue }
            diff += shown(n) - p; any = true
        }
        return any ? diff : nil
    }

    func addPutt(_ d: Int) {
        var c = card[hole] ?? HoleCard()
        let np = max(0, c.putts + d)
        if np == c.putts { return }
        if let s = c.score { c.score = max(1, s + (np - c.putts)) }
        c.putts = np
        edit(hole, c)
    }

    func adjustScore(_ d: Int) {
        var c = card[hole] ?? HoleCard()
        c.score = max(1, shown(hole) + d)
        edit(hole, c)
    }

    private func edit(_ n: Int, _ c0: HoleCard) {
        var c = c0
        c.at = Date().timeIntervalSince1970 * 1000
        card[n] = c
        persist()
        var cmd: [String: Any] = ["cmd": "holeScore", "hole": n, "putts": c.putts, "at": c.at]
        if let sc = c.score { cmd["score"] = sc }      // absent = still counting (plist has no null)
        send(cmd)
    }

    func goTo(_ n: Int) {
        guard (1...18).contains(n), n != hole else { return }
        // Leaving a hole confirms what it shows, as a Garmin scorecard does.
        if var c = card[hole], c.score == nil, shown(hole) > 0 {
            c.score = shown(hole)
            edit(hole, c)
        }
        hole = n
        holeAt = Date().timeIntervalSince1970 * 1000
        if card[n] == nil { card[n] = HoleCard() }
        persist()
        send(["cmd": "hole", "n": n, "at": holeAt])
    }

    // MARK: starting and ending a round on the watch

    func startRound(_ id: String) {
        guard let geo = stored[id] else { return }
        roundId = (Date().timeIntervalSince1970 * 1000).rounded()
        courseId = id
        courseName = geo["name"] as? String
        loadGeometry(geo)
        saveGeometry(geo)
        card = [:]
        // Start on the hole whose tee you're standing on, else hole 1.
        var startHole = 1
        if let h = here, h.horizontalAccuracy <= 50 {
            var best: (n: Int, d: Double)? = nil
            for x in holes.values {
                guard let tee = x.tee else { continue }
                let d = dist(h.coordinate, tee)
                if best == nil || d < best!.d { best = (x.n, d) }
            }
            if let best, best.d < 80 { startHole = best.n }
        }
        hole = startHole
        holeAt = roundId
        card[hole] = HoleCard()
        active = true
        startGPS()
        persist()
        send(["cmd": "startRound", "id": roundId, "course": id, "hole": hole])
        WatchMotionManager.shared.start()
    }

    func endRound() {
        guard active else { return }
        if var c = card[hole], c.score == nil, shown(hole) > 0 {   // confirm the hole in play
            c.score = shown(hole)
            edit(hole, c)
        }
        active = false
        stopGPS()
        persist()
        send(["cmd": "endRound", "id": roundId])
        WatchMotionManager.shared.stop()
    }

    /// For the course list: one fix, so it can sort by distance.
    func locateOnce() {
        if loc.authorizationStatus == .notDetermined { loc.requestWhenInUseAuthorization() }
        if !active { loc.requestLocation() }
    }

    func distanceText(_ e: CourseEntry) -> String? {
        guard let h = here, let c = e.c else { return nil }
        let m = dist(h.coordinate, c)
        if m < 1500 { return "here" }
        return unit == "m" ? String(format: "%.0f km", m / 1000) : String(format: "%.0f mi", m / 1609.34)
    }

    var sortedLibrary: [CourseEntry] {
        guard let h = here else { return library }
        func away(_ e: CourseEntry) -> Double {
            guard let c = e.c else { return .infinity }
            return dist(h.coordinate, c)
        }
        return library.sorted { away($0) < away($1) }
    }

    /// A course's geometry from the phone (transferUserInfo "course").
    func storeCourse(json: String) {
        guard let data = json.data(using: .utf8),
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = o["id"] as? String else { return }
        DispatchQueue.main.async {
            self.stored[id] = o
            self.askedFor.remove(id)
            self.library = self.library.map { CourseEntry(id: $0.id, name: $0.name, c: $0.c, have: self.stored[$0.id] != nil) }
            self.saveStore()
        }
    }

    // MARK: club

    func setClub(_ id: String) {
        club = id
        persist()
        send(["cmd": "club", "id": id])
    }

    // MARK: swings (called on the main thread by WatchMotionManager)

    /// Meta the phone needs to file a swing correctly however late it reads it.
    func swingMeta(t0: TimeInterval) -> [String: Any] {
        let ep0 = (Date().timeIntervalSince1970 - (ProcessInfo.processInfo.systemUptime - t0)) * 1000
        var m: [String: Any] = ["club": club, "ep0": ep0.rounded()]
        if active { m["hole"] = hole }
        return m
    }

    func didSwing(_ q: QuickSwing?) {
        if let q {
            if q.implausible == nil { recent.append(q); if recent.count > 30 { recent.removeFirst() } }
            last = LastSwing(source: "watch", club: club, tempo: q.tempo, back: q.backswing,
                             down: q.downswing, plane: q.planeTilt, turn: q.turn,
                             peakDps: q.peakDps, implausible: q.implausible != nil)
        }
        guard active, let q, q.implausible == nil else { return }   // only real swings are strokes
        _ = q
        // Count it as a stroke, unless it came from (about) where the last
        // one on this hole did: then the earlier one was a practice swing.
        // Same rule as addShot() on the phone (12 m, or 60 s without GPS).
        var c = card[hole] ?? HoleCard()
        let now = Date().timeIntervalSince1970
        var practice = false
        if c.swings > 0 {
            if let h = here, h.horizontalAccuracy <= 25, let la = c.lastSwingLat, let lo = c.lastSwingLon {
                practice = dist(h.coordinate, (la, lo)) < 12
            } else if let at = c.lastSwingAt {
                practice = now - at < 60
            }
        }
        if !practice { c.swings += 1 }
        c.lastSwingLat = here?.coordinate.latitude
        c.lastSwingLon = here?.coordinate.longitude
        c.lastSwingAt = now
        card[hole] = c
        persist()
    }

    /// The session's own average, so a number means something on the wrist.
    func average(_ f: (QuickSwing) -> Double?) -> Double? {
        let v = recent.compactMap(f)
        return v.count >= 3 ? v.reduce(0, +) / Double(v.count) : nil
    }

    // MARK: GPS + auto-advance

    private func startGPS() {
        if loc.authorizationStatus == .notDetermined { loc.requestWhenInUseAuthorization() }
        let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] ?? []
        if modes.contains("location") { loc.allowsBackgroundLocationUpdates = true }
        loc.startUpdatingLocation()
    }
    private func stopGPS() { loc.stopUpdatingLocation() }

    /// checkAutoHole() in the JS: standing on the next hole's tee moves you there.
    private func checkAutoHole(_ l: CLLocation) {
        guard active, l.horizontalAccuracy <= 25, shown(hole) > 0 else { return }
        var next = hole + 1
        if next > 18 { next = shown(1) == 0 ? 1 : 99 }
        guard next <= 18, let tee = holes[next]?.tee, dist(l.coordinate, tee) < 35 else { return }
        goTo(next)
        Haptics.tap(.notification)
    }

    // MARK: geometry

    private func loadGeometry(_ r: [String: Any]) {
        greens = (r["greens"] as? [[String: Any]] ?? []).compactMap { (g: [String: Any]) -> Green? in
            guard let c = coord(g["c"]) else { return nil }
            return Green(c: c, p: (g["p"] as? [Any] ?? []).compactMap { self.coord($0) })
        }
        var hs: [Int: Hole] = [:]
        for h in r["holes"] as? [[String: Any]] ?? [] {
            guard let n = int(h["n"]) else { continue }
            hs[n] = Hole(n: n, par: int(h["par"]), tee: coord(h["tee"]), g: int(h["g"]))
        }
        holes = hs
    }
    private func saveGeometry(_ r: [String: Any]) {
        let keep: [String: Any] = ["greens": r["greens"] ?? [Any](), "holes": r["holes"] ?? [Any]()]
        if let d = try? JSONSerialization.data(withJSONObject: keep) { store.set(d, forKey: "rc.geo") }
    }

    private var storeURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("courses.json")
    }
    private func loadStore() {
        if let d = try? Data(contentsOf: storeURL),
           let o = try? JSONSerialization.jsonObject(with: d) as? [String: [String: Any]] { stored = o }
    }
    private func saveStore() {
        // keep the 8 most recently listed by the phone, plus the one in play
        let keepIds = Set(library.prefix(8).map { $0.id } + [courseId].compactMap { $0 })
        stored = stored.filter { keepIds.contains($0.key) }
        if let d = try? JSONSerialization.data(withJSONObject: stored) { try? d.write(to: storeURL) }
    }

    // MARK: plumbing

    private func send(_ cmd: [String: Any]) {
        let s = WCSession.default
        guard s.activationState == .activated else { return }
        s.transferUserInfo(["wcmd": cmd])     // queued, in order, survives the phone sleeping
    }

    private func persist() {
        let enc = JSONEncoder()
        if let d = try? enc.encode(card.mapKeys { String($0) }) { store.set(d, forKey: "rc.card") }
        store.set(hole, forKey: "rc.hole")
        store.set(holeAt, forKey: "rc.holeAt")
        store.set(club, forKey: "rc.club")
        store.set(roundId, forKey: "rc.roundId")
        store.set(active, forKey: "rc.active")
        store.set(courseId, forKey: "rc.courseId")
        store.set(courseName, forKey: "rc.courseName")
    }
    private func restore() {
        if let d = store.data(forKey: "rc.card"),
           let m = try? JSONDecoder().decode([String: HoleCard].self, from: d) {
            card = Dictionary(uniqueKeysWithValues: m.compactMap { k, v in Int(k).map { ($0, v) } })
        }
        hole = max(1, store.integer(forKey: "rc.hole"))
        holeAt = store.double(forKey: "rc.holeAt")
        club = store.string(forKey: "rc.club") ?? "driver"
        roundId = store.double(forKey: "rc.roundId")
        courseId = store.string(forKey: "rc.courseId")
        courseName = store.string(forKey: "rc.courseName")
        if store.bool(forKey: "rc.active"), let d = store.data(forKey: "rc.geo"),
           let g = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            loadGeometry(g)
            active = true          // a round in progress survives the app relaunching
        }
    }

    private func num(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue }
    private func int(_ v: Any?) -> Int? { num(v).map({ Int($0) }) }
    private func coord(_ v: Any?) -> Coord? {
        guard let a = v as? [Any], a.count >= 2, let la = num(a[0]), let lo = num(a[1]) else { return nil }
        return (la, lo)
    }
    private func dist(_ a: CLLocationCoordinate2D, _ b: Coord) -> Double {
        let R = 6371008.8, p1 = a.latitude * .pi / 180, p2 = b.lat * .pi / 180
        let dp = p2 - p1, dl = (b.lon - a.longitude) * .pi / 180
        let h = sin(dp / 2) * sin(dp / 2) + cos(p1) * cos(p2) * sin(dl / 2) * sin(dl / 2)
        return 2 * R * asin(min(1, h.squareRoot()))
    }
}

extension RoundModel: CLLocationManagerDelegate {
    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let l = locations.last else { return }
        DispatchQueue.main.async {
            self.here = l
            self.gpsNote = l.horizontalAccuracy > 25 ? "GPS ±\(Int(l.horizontalAccuracy)) m" : ""
            self.checkAutoHole(l)
        }
    }
    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        DispatchQueue.main.async { self.gpsNote = "No GPS fix yet" }
    }
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        DispatchQueue.main.async {
            switch manager.authorizationStatus {
            case .denied, .restricted: self.gpsNote = "Location is off for Downrange in Settings"
            default: if self.active { manager.startUpdatingLocation() }
            }
        }
    }
}

private extension Dictionary {
    func mapKeys<K: Hashable>(_ f: (Key) -> K) -> [K: Value] {
        Dictionary<K, Value>(uniqueKeysWithValues: map { (f($0.key), $0.value) })
    }
}
