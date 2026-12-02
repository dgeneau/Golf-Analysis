import SwiftUI

/// Swipe up/down between pages (watchOS vertical paging). The watch leads:
/// - Nothing running: Home (Range session / Play a round) → Session.
/// - On the range: Last swing → Session.
/// - On a round: Hole → Score → Card → Last swing → Session.
struct WatchContentView: View {
    @EnvironmentObject var motion: WatchMotionManager
    @ObservedObject var round = RoundModel.shared
    @State private var picking = false

    var body: some View {
        TabView {
            if round.active {
                HolePage(picking: $picking)
                ScorePage()
                CardPage()
                SwingPage(picking: $picking)
            } else if motion.state == .capturing || motion.state == .starting {
                SwingPage(picking: $picking)
            } else {
                HomePage()
            }
            SessionPage()
        }
        .tabViewStyle(.verticalPage)
        .sheet(isPresented: $picking) { ClubPicker(picking: $picking) }
    }
}

// MARK: - Hole: distance to the green, suggestion, club

private struct HolePage: View {
    @ObservedObject var round = RoundModel.shared
    @Binding var picking: Bool

    var body: some View {
        VStack(spacing: 4) {
            HStack {
                Text("Hole \(round.hole)").font(.system(size: 15, weight: .semibold))
                Spacer()
                if let p = round.par { Text("Par \(p)").font(.system(size: 13)).foregroundStyle(.secondary) }
            }
            if let d = round.fmb {
                Text(round.fmt(d.middle))
                    .font(.system(size: 56, weight: .bold, design: .rounded))
                    .minimumScaleFactor(0.6)
                    .contentTransition(.numericText())
                HStack {
                    Text("F \(round.fmt(d.front))")
                    Spacer()
                    Text(round.unit == "m" ? "m to middle" : "yd to middle").foregroundStyle(.secondary)
                    Spacer()
                    Text("B \(round.fmt(d.back))")
                }
                .font(.system(size: 12, weight: .medium))
            } else {
                Spacer()
                Text(round.gpsNote.isEmpty ? "No green mapped for this hole" : round.gpsNote)
                    .font(.system(size: 13)).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Spacer()
            }
            if let s = round.suggestion {
                Button { round.setClub(s.club.id) } label: {
                    Text("Suggest \(s.club.name) · avg \(round.fmt(s.avg))")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(maxWidth: .infinity)
                }
                .tint(s.club.id == round.club ? .green : .blue)
            }
            Button { picking = true } label: {
                Label(round.clubName, systemImage: "figure.golf").font(.system(size: 13))
                    .frame(maxWidth: .infinity)
            }
        }
        .padding(.horizontal, 4)
    }
}

// MARK: - Score: putts and the hole's score

private struct ScorePage: View {
    @ObservedObject var round = RoundModel.shared

    var body: some View {
        let c = round.card[round.hole] ?? RoundModel.HoleCard()
        VStack(spacing: 6) {
            HStack {
                Text("Hole \(round.hole)").font(.system(size: 15, weight: .semibold))
                Spacer()
                if let p = round.par { Text("Par \(p)").font(.system(size: 13)).foregroundStyle(.secondary) }
            }
            HStack {
                Button { round.adjustScore(-1) } label: { Image(systemName: "minus") }.frame(width: 44)
                VStack(spacing: 0) {
                    Text("\(round.shown(round.hole))")
                        .font(.system(size: 44, weight: .bold, design: .rounded))
                        .contentTransition(.numericText())
                    Text(c.score == nil ? "STROKES · AUTO" : "STROKES")
                        .font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                Button { round.adjustScore(1) } label: { Image(systemName: "plus") }.frame(width: 44)
            }
            HStack {
                Button { round.addPutt(-1) } label: { Image(systemName: "minus") }.frame(width: 44)
                Button { round.addPutt(1) } label: {
                    Text("Putt +1 · \(c.putts)").font(.system(size: 15, weight: .semibold))
                        .frame(maxWidth: .infinity)
                }
                .tint(.green)
            }
            HStack {
                Button { round.goTo(round.hole - 1) } label: { Image(systemName: "chevron.left") }
                    .disabled(round.hole <= 1)
                Button { round.goTo(round.hole + 1) } label: {
                    Text("Next hole").font(.system(size: 14, weight: .semibold)).frame(maxWidth: .infinity)
                }
                .disabled(round.hole >= 18)
            }
        }
        .padding(.horizontal, 4)
    }
}

// MARK: - Home: start practice or a round, right here

private struct HomePage: View {
    @EnvironmentObject var motion: WatchMotionManager
    @State private var choosingCourse = false

    var body: some View {
        VStack(spacing: 8) {
            Text("Downrange").font(.system(size: 17, weight: .semibold))
                .frame(maxWidth: .infinity, alignment: .leading)
            Spacer(minLength: 0)
            Button { motion.start() } label: {
                Label("Range session", systemImage: "figure.golf")
                    .font(.system(size: 15, weight: .semibold)).frame(maxWidth: .infinity)
            }
            .tint(.green)
            Button { choosingCourse = true } label: {
                Label("Play a round", systemImage: "flag")
                    .font(.system(size: 15, weight: .semibold)).frame(maxWidth: .infinity)
            }
            Spacer(minLength: 0)
            Text("Your iPhone follows along and keeps every swing.")
                .font(.system(size: 10)).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .padding(.horizontal, 4)
        .sheet(isPresented: $choosingCourse) { StartRoundPage() }
    }
}

// MARK: - Start a round from the watch (course library from the phone)

private struct StartRoundPage: View {
    @ObservedObject var round = RoundModel.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            Section {
                if round.library.isEmpty {
                    Text("Load a course on your phone once and it appears here, ready to play without the phone.")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                }
                ForEach(round.sortedLibrary) { e in
                    Button { round.startRound(e.id); dismiss() } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(e.name).font(.system(size: 15, weight: .semibold)).lineLimit(2)
                            Text(e.have ? (round.distanceText(e) ?? "Tap to start") : "Syncing from phone…")
                                .font(.system(size: 11)).foregroundStyle(.secondary)
                        }
                    }
                    .disabled(!e.have)
                }
            } header: {
                Text("Start a round")
            }
        }
        .onAppear { round.locateOnce() }
    }
}

// MARK: - Card: the round so far

private struct CardPage: View {
    @ObservedObject var round = RoundModel.shared
    @State private var confirmEnd = false

    var body: some View {
        ScrollView {
            VStack(spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Text("\(round.total)").font(.system(size: 40, weight: .bold, design: .rounded))
                    if let vp = round.vsPar {
                        Text(vp == 0 ? "E" : (vp > 0 ? "+\(vp)" : "\(vp)"))
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(vp > 0 ? .orange : .green)
                    }
                    Spacer()
                    Text("thru \(round.thru)").font(.system(size: 13)).foregroundStyle(.secondary)
                }
                if let name = round.courseName {
                    Text(name).font(.system(size: 11)).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                ForEach(round.card.keys.sorted().filter { round.shown($0) > 0 }, id: \.self) { n in
                    let c = round.card[n]!
                    HStack {
                        Text("\(n)").frame(width: 24, alignment: .leading)
                        Text(c.par.map { "P\($0)" } ?? "").foregroundStyle(.secondary).frame(width: 30)
                        Spacer()
                        Text("\(c.putts)p").foregroundStyle(.secondary)
                        Text("\(round.shown(n))").font(.system(size: 15, weight: .semibold)).frame(width: 28)
                    }
                    .font(.system(size: 13))
                }
                Button(role: .destructive) { confirmEnd = true } label: {
                    Text("End round").frame(maxWidth: .infinity)
                }
                .padding(.top, 6)
            }
            .padding(.horizontal, 4)
        }
        .confirmationDialog("End this round?", isPresented: $confirmEnd) {
            Button("End round", role: .destructive) { round.endRound() }
            Button("Keep playing", role: .cancel) {}
        }
    }
}

// MARK: - Last swing: the biomechanics read-out

private struct SwingPage: View {
    @ObservedObject var round = RoundModel.shared
    @Binding var picking: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Last swing").font(.system(size: 15, weight: .semibold))
                    Spacer()
                    Button { picking = true } label: { Text(round.clubName).font(.system(size: 11)) }
                        .buttonStyle(.bordered).controlSize(.mini)
                }
                if let s = round.last {
                    if s.implausible {
                        Text("That one didn't look like a full swing, so it's left out.")
                            .font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                    if let t = s.tempo {
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text(String(format: "%.1f", t)).font(.system(size: 40, weight: .bold, design: .rounded))
                            Text(": 1 tempo").font(.system(size: 13)).foregroundStyle(.secondary)
                        }
                        Text(cue(t)).font(.system(size: 12)).foregroundStyle(t >= 2.5 && t <= 3.5 ? .green : .orange)
                    }
                    row("Back · down", s.back.flatMap { b in s.down.map { String(format: "%.2f · %.2f s", b, $0) } },
                        avg: nil)
                    row("Plane", s.plane.map { String(format: "%.0f°", $0) },
                        avg: s.source == "watch" ? round.average({ $0.planeTilt }).map({ String(format: "avg %.0f°", $0) }) : nil)
                    row("Turn", s.turn.map { String(format: "%.0f°", $0) },
                        avg: s.source == "watch" ? round.average({ $0.turn }).map({ String(format: "avg %.0f°", $0) }) : nil)
                    row("Wrist speed", s.peakDps.map { String(format: "%.0f °/s", $0) }, avg: nil)
                    Text(s.source == "watch" ? "Measured on the watch · pilot" : "From the phone · \(s.source)")
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                } else {
                    Text("Swing and your tempo, plane and turn show up here.")
                        .font(.system(size: 13)).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 4)
        }
    }

    private func cue(_ t: Double) -> String {
        if t < 2.5 { return "Quick from the top — let the backswing finish" }
        if t > 3.5 { return "Slow transition — keep it moving from the top" }
        return "In the 2.5–3.5 band"
    }

    @ViewBuilder private func row(_ k: String, _ v: String?, avg: String?) -> some View {
        if let v {
            HStack {
                Text(k).foregroundStyle(.secondary)
                Spacer()
                Text(v).font(.system(size: 14, weight: .semibold))
                if let avg { Text(avg).foregroundStyle(.secondary) }
            }
            .font(.system(size: 12))
        }
    }
}

// MARK: - Session: capture on/off (the original screen)

private struct SessionPage: View {
    @EnvironmentObject var motion: WatchMotionManager
    @ObservedObject var round = RoundModel.shared
    @AppStorage(Haptics.key) private var haptics = "on"
    @State private var askEnd = false

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                Circle().fill(dotColor).frame(width: 8, height: 8)
                Text(stateLabel).font(.system(size: 13, weight: .semibold))
                Spacer()
            }
            if !motion.detail.isEmpty {
                Text(motion.detail)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !motion.warning.isEmpty {
                Text(motion.warning)
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if motion.pauses > 0 {
                Text("Sensor paused \(motion.pauses)× · \(Int(motion.pausedSeconds)) s missed")
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Spacer()
            VStack(spacing: 0) {
                Text("\(motion.swingCount)")
                    .font(.system(size: 54, weight: .bold, design: .rounded))
                    .contentTransition(.numericText())
                Text(motion.swingCount == 1 ? "SWING SENT" : "SWINGS SENT")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .kerning(1.2)
            }
            Spacer()
            Button(action: {
                if motion.state == .capturing {
                    if round.active { askEnd = true } else { motion.stop() }
                } else { motion.start() }
            }) {
                Text(motion.state == .capturing ? "Stop" : "Start session")
                    .font(.system(size: 15, weight: .semibold))
            }
            .tint(motion.state == .capturing ? .red : .blue)
            Toggle("Wrist taps", isOn: Binding(get: { haptics != "off" },
                                                set: { haptics = $0 ? "on" : "off" }))
                .font(.system(size: 13))
        }
        .padding(.horizontal, 4)
        .confirmationDialog("A round is in progress", isPresented: $askEnd) {
            Button("End round", role: .destructive) { round.endRound() }   // also stops capture
            Button("Stop capture only") { motion.stop() }
            Button("Keep going", role: .cancel) {}
        }
    }

    private var stateLabel: String {
        switch motion.state {
        case .idle: return "Ready"
        case .starting: return "Starting…"
        case .capturing: return motion.highRate ? "Capturing · 200 Hz" : "Capturing · 100 Hz"
        case .unsupported: return "Not supported"
        case .error: return "Error"
        }
    }

    private var dotColor: Color {
        switch motion.state {
        case .capturing: return .green
        case .error, .unsupported: return .orange
        default: return .gray
        }
    }
}

// MARK: - Club picker

private struct ClubPicker: View {
    @ObservedObject var round = RoundModel.shared
    @Binding var picking: Bool

    var body: some View {
        List {
            if round.bag.isEmpty {
                Text("Open Downrange on your phone once to load your bag.")
                    .font(.system(size: 13)).foregroundStyle(.secondary)
            }
            ForEach(round.bag) { c in
                Button {
                    round.setClub(c.id)
                    picking = false
                } label: {
                    HStack {
                        Text(c.name)
                        Spacer()
                        if c.id == round.club { Image(systemName: "checkmark").foregroundStyle(.green) }
                    }
                }
            }
        }
    }
}
