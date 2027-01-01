import CoreGraphics
import Foundation

// Finds the pitcher during a game, ported from Tools/Bench/mound.py and the first steps of live.py. People stand in a few places
// again and again; the likeliest ones are followed at a few looks a second, and the one where somebody keeps making
// deliveries, with a sound after them, is the mound. Once the same place has won often enough the others are left alone.
// It gets boxes and readings, not pictures, and only knows what it was given.

/// Somewhere people stand: the middle, the feet and the height, as fractions of the frame, where the camera first pointed.
struct PitchPlace: Hashable {
    var x: Double, feet: Double, height: Double

    /// Within so many of its heights, and about as tall.
    func near(_ o: PitchPlace, _ dx: Double, _ dy: Double, _ tall: Double) -> Bool {
        abs(o.x - x) < dx * height && abs(o.feet - feet) < dy * height && 1 / tall < o.height / height && o.height / height < tall
    }
    var name: String { [x, feet, height].map { String(format: "%.4f", $0) }.joined(separator: "_") }
    /// The same place, or as good as.
    func alike(_ o: PitchPlace) -> Bool { near(o, 0.5, 0.35, 1.5) }
}

struct PitcherSearch {
    /// Seconds at which it looks again. The first two trust the analysis's own pitcher, if it has one.
    static let name = "with the pitcher search"
    /// Looks at the bodies of each place, a second.
    static let looks = 5.0
    static let first = [10.0, 20.0], every = 30.0
    static let history = 10.0            // s: a place says nothing until it has been followed this long
    static var stay = 0.5                // how much better another place must look
    static var most = 6                  // places followed from one look
    static var patience = 1              // a place not among them at so many looks in a row isn't read any more
    /// From this second on, a place this clearly a mound ends the search.
    static let least = 60.0
    static var certain = 5.0
    /// By now it has seen enough: a game goes on for hours, and all of it would have to be remembered.
    static let longest = 660.0

    /// A place being followed, and what was read there. Readings are timed from `since`.
    struct Followed {
        let place: PitchPlace, since: Double
        fileprivate(set) var track = PitcherTrack(smooth: false)
        fileprivate(set) var frames: [PitchFrame] = []
        fileprivate var video: [(t: Double, v: Double)] = []
        /// Looks in a row at which it wasn't among the likeliest places.
        fileprivate var out = 0
        var active: Bool { out < PitcherSearch.patience }
    }
    private(set) var following: [Followed] = []
    private(set) var settled = false
    /// The game's second at which this search began, and when it looks next.
    let began: Double
    private var due = first[0]
    var next: Double { began + due }
    private(set) var region: PitchRegion?

    private struct Seen { var t: Double, place: PitchPlace, role: Character? }
    private let delivery: PitchModel, aspect: Double
    private var own: [Seen] = [], analysed: [Seen] = [], analysedAt = -9.0
    private var boxes: [Character: [CGRect]] = [:], lines = 0
    private var sounds: [Double] = []
    /// For the lab: the regions another search chose and when, to be used instead of its own.
    static var given: [(t: Double, region: PitchRegion)]?
    /// For the lab: every place judged, at each look.
    private(set) var judged: [String] = []
    private var now: PitchPlace?, home: PitchPlace?
    /// How much it counts that the video model sees pitches with this place as the mound.
    static var trust = 2.0
    /// A second search, because nothing happened for long: the last place is kept unless another is clearly a mound.
    private let kept: PitchPlace?
    /// Below this grade no place looks like a mound, and the one it has is kept.
    static var likely = -Double.infinity
    static let second = 300.0

    /// delivery: the general model for 10 poses a second.
    init(delivery: PitchModel, aspect: Double, began: Double = 0, keeping r: PitchRegion? = nil) {
        self.delivery = delivery; self.aspect = aspect; self.began = began
        kept = r?.place; now = r?.place; region = r
    }

    // MARK: what it is given, in order of time

    /// Everybody the app's own analysis saw at t, with the role it gives them ("P", "C", "B", "U" or other).
    mutating func add(analysis people: [(box: CGRect, role: Character?)], at t: Double, shift: (x: Double, y: Double)) {
        let all = people.map { ($0.box.offsetBy(dx: -shift.x, dy: -shift.y), $0.role) }
        if !settled, t - analysedAt >= 3 {
            analysedAt = t
            analysed += all.map { Seen(t: t, place: Self.place($0.0), role: $0.1) }
        }
        if lines % 3 == 0 { for (b, r) in all { if let r, "PCBU".contains(r) { boxes[r, default: []].append(b) } } }
        lines += 1
    }

    /// Everybody found in a look at the whole picture, every 3 s. Not needed, but it sees people the analysis leaves out.
    mutating func add(people: [CGRect], at t: Double, shift: (x: Double, y: Double)) {
        guard !settled else { return }
        own += people.map { Seen(t: t, place: Self.place($0.offsetBy(dx: -shift.x, dy: -shift.y)), role: nil) }
    }

    /// The body and the motion at following[i]. f.t is the game's time.
    mutating func add(_ f: PitchFrame, place i: Int) {
        guard !settled, f.t >= following[i].since else { return }
        var f = f
        f.t -= following[i].since
        following[i].track.add(f, aspect: aspect, height: following[i].place.height)
        following[i].frames.append(f)
    }

    /// When a sound was heard that could be a ball in a mitt.
    mutating func add(sound t: Double) { if !settled { sounds.append(t) } }

    private static func place(_ b: CGRect) -> PitchPlace { PitchPlace(x: Double(b.midX), feet: Double(b.maxY), height: Double(b.height)) }

    /// Once it has made up its mind, only what was read at the places is of use, and only for so long.
    mutating func forget(before t: Double) {
        guard settled else { return }
        own = []; analysed = []; sounds = []
        for (r, b) in boxes where b.count > 6000 { boxes[r] = Array(b.suffix(4000)) }      // who usually stands where still moves the plate's box
        for i in following.indices {
            following[i].track = PitcherTrack(smooth: false)
            following[i].frames.removeFirst(PitchMath.place(t - following[i].since, in: following[i].frames) { $0.t })
        }
    }

    // MARK: looking

    /// The look that was due at `next`: the region to read from now on, or nil as long as nobody is known. Everything up to then has been added.
    mutating func look() -> PitchRegion? {
        let t = next, past = due, early = Self.first.contains(past)
        due = past < 20 ? 20 : (past / Self.every).rounded(.down) * Self.every + Self.every
        let usual = roles(), old = usual["P"].map { Self.place($0) }
        var home: PitchPlace?, likely: [(place: PitchPlace, share: Double)] = []
        if !settled { (likely, home) = follow(at: t) }
        var chosen: PitchPlace?, good = -Double.infinity
        if early { chosen = kept ?? old } else if settled { chosen = now } else {
            var best: (grade: Double, place: PitchPlace)?
            for (p, share) in likely {
                guard let f = following.last(where: { $0.place == p }), t - f.since >= Self.history, let e = evidence(f, t - f.since) else { continue }
                var g: Double = e.clear * e.here + 4 * e.sound + 2 * share
                judged.append(String(format: "%.0f s: %.2f %.2f %.3f clear %.2f here %.2f sound %.2f share %.2f", t, p.x, p.feet, p.height, e.clear, e.here, e.sound, share))
                let seen = peaks(f)
                judged[judged.count - 1] += " video " + seen.map { String(format: "%.1f", $0) }.joined(separator: " ")
                if Self.trust > 0 { g += Self.trust * seen.prefix(3).map { max(0, min(4, $0) + 1) }.reduce(0, +) / 3 }
                if let old, p.near(old, 0.6, 0.5, 1.4) { g += 1 }
                if let now, p.alike(now) { g += Self.stay }
                if best == nil || g > best!.grade { best = (g, p) }
            }
            good = best?.grade ?? good
            chosen = good < (kept != nil ? Self.certain : now != nil ? Self.likely : -.infinity) ? now : best?.place ?? now ?? old
        }
        if let given = Self.given {
            settled = false
            if let g = given.last(where: { $0.t <= t + 0.5 })?.region, region?.name != g.name { region = g; now = g.place }
            return region
        }
        guard let p = chosen else { return region }
        if !early, !settled { settled = (past >= Self.least && good >= Self.certain) || past >= (kept == nil ? Self.longest : Self.second) }
        let new = around(p, usual, home)
        self.home = home
        if region.map({ !$0.isLike(new) }) ?? true { region = new; now = p }
        return region
    }

    /// The parts of the picture to read if p is the pitcher's place.
    private func around(_ p: PitchPlace, _ usual: [Character: CGRect], _ home: PitchPlace?) -> PitchRegion {
        var plates = ["C", "B", "U"].compactMap { usual[Character($0)] }
        if plates.isEmpty {
            // Nobody known at the plate: where the umpire or catcher often stands, else below the pitcher.
            plates = [home.map { CGRect(x: $0.x - 0.6 * $0.height, y: $0.feet - $0.height, width: 1.2 * $0.height, height: $0.height) }
                ?? CGRect(x: p.x - 1.5 * p.height, y: p.feet - 0.2 * p.height, width: 3 * p.height, height: 2 * p.height)]
        }
        return PitchRegion(x: p.x, feet: p.feet, height: p.height, plates: plates)
    }
    func around(_ p: PitchPlace) -> PitchRegion { around(p, roles(), home) }

    /// What the video model says at following[i].
    mutating func add(watched t: Double, _ v: Double, place i: Int) { if !settled { following[i].video.append((t, v)) } }

    /// What was read at a place like this one while it was followed, timed by the game's clock.
    func history(of p: PitchPlace) -> Followed? {
        following.filter { $0.place.alike(p) }.min { abs($0.place.x - p.x) + abs($0.place.feet - p.feet) < abs($1.place.x - p.x) + abs($1.place.feet - p.feet) }
    }

    /// Each role's usual box, where it was seen at all often.
    private func roles() -> [Character: CGRect] {
        boxes.filter { $0.value.count >= 10 }.mapValues { b in
            func m(_ k: (CGRect) -> CGFloat) -> Double { PitchMath.median(b.map { Double(k($0)) }) }
            return CGRect(x: m { $0.origin.x }, y: m { $0.origin.y }, width: m { $0.size.width }, height: m { $0.size.height })
        }
    }

    /// Where people stand and a pitcher could: the likeliest places. New ones are followed from now on.
    private mutating func follow(at t: Double) -> ([(place: PitchPlace, share: Double)], PitchPlace?) {
        let (all, home) = places(t)
        let x = home?.x ?? 0.5
        func worth(_ p: (place: PitchPlace, share: Double)) -> Double { p.share - 0.4 * abs(p.place.x - x) }
        // The camera stands behind the plate: the pitcher is farther away, so smaller and higher in the picture.
        var ps = all.filter { p in p.place.x > -0.02 && p.place.x < 1.02 && (home.map { p.place.height < 0.72 * $0.height && p.place.feet < $0.feet - 0.1 * $0.height } ?? true) }
        ps = PitchMath.best(ps.map(worth)).prefix(Self.most).map { ps[$0] }
        for i in ps.indices {
            if let f = following.last(where: { $0.active && $0.place.near(ps[i].place, 0.35, 0.25, 1.25) }) { ps[i].place = f.place } else {
                following.append(Followed(place: ps[i].place, since: t))
            }
        }
        for i in following.indices { following[i].out = ps.contains { $0.place == following[i].place } ? 0 : following[i].out + 1 }
        return (ps, home)
    }

    /// The places where somebody often stands, most used first, with the share of the time; and the umpire's or catcher's.
    private func places(_ t: Double) -> ([(place: PitchPlace, share: Double)], PitchPlace?) {
        let looks = (t - began) / 3, theirs = analysed.filter { $0.t < t }
        var plate = theirs.filter { $0.role == "U" || $0.role == "C" }, home: PitchPlace?
        if Double(plate.count) > 0.1 * looks {
            let u = plate.filter { $0.role == "U" }
            if !u.isEmpty { plate = u }
            home = Self.middle(plate.map(\.place))
        }
        let who = own.filter { $0.t < t } + theirs, n = who.count
        let byX = who.indices.sorted { who[$0].place.x < who[$1].place.x }, xs = byX.map { who[$0].place.x }
        let close: [[Int]] = who.map { p in
            let r = 0.35 * p.place.height + 1e-9
            return byX[PitchMath.place(p.place.x - r, in: xs)..<PitchMath.place(p.place.x + r, in: xs, after: true)].filter { p.place.near(who[$0].place, 0.35, 0.25, 1.33) }
        }
        var left = [Bool](repeating: true, count: n), count = close.map(\.count), out: [(PitchPlace, Double)] = []
        while out.count < 40, let best = who.indices.filter({ left[$0] }).max(by: { count[$0] < count[$1] || (count[$0] == count[$1] && $0 > $1) }) {
            let group = who.indices.filter { left[$0] && who[best].place.near(who[$0].place, 0.5, 0.35, 1.5) }
            var gone = [Bool](repeating: false, count: n)
            for i in group { left[i] = false; gone[i] = true }
            for i in 0..<n where left[i] && close[i].contains(where: { gone[$0] }) { count[i] = close[i].filter { left[$0] }.count }
            let share = Double(Set(group.map { Int(who[$0].t / 3) }).count) / looks
            if share < 0.04 { break }
            out.append((Self.middle(group.map { who[$0].place }, digits: true), PitchMath.round(share, 3)))
        }
        return (out, home)
    }

    private static func middle(_ p: [PitchPlace], digits: Bool = false) -> PitchPlace {
        func m(_ k: (PitchPlace) -> Double) -> Double { let v = PitchMath.median(p.map(k)); return digits ? PitchMath.round(v, 4) : v }
        return PitchPlace(x: m(\.x), feet: m(\.feet), height: m(\.height))
    }

    /// The video model's highest moments, 8 s apart.
    private func peaks(_ f: Followed) -> [Double] {
        var out: [(t: Double, v: Double)] = []
        for x in f.video.sorted(by: { $0.v > $1.v }) where out.allSatisfy({ abs($0.t - x.t) >= 8 }) { out.append(x); if out.count == 5 { break } }
        return out.map(\.v)
    }

    /// How much a place looks like a mound after `past` seconds of following it. clear: how much its clearest moments look like deliveries; sound:
    /// how much more often than by chance a sharp sound follows them at one delay; here: the share of the time a body was read.
    private func evidence(_ f: Followed, _ past: Double) -> (clear: Double, sound: Double, here: Double)? {
        let s = f.track.scale(until: past), tr = f.track.channels(s, from: 0), here = f.track.share(s, until: past)
        guard here > 0, tr.end > 0 else { return nil }
        let c = delivery.curve(tr.cut(Int(past * 20))), part = min(1, past / 600), end = Double(c.count) / 20
        var top: [(v: Double, t: Double)] = []
        for i in PitchModel.peaks(c) where top.allSatisfy({ abs(Double(i) / 20 - $0.t) >= 8 }) { top.append((c[i], Double(i) / 20)) }
        top = Array(top.prefix(max(4, Int(15 * part))))
        let best = top.prefix(max(3, Int(10 * part + 0.5))).map(\.v)
        let clear = best.reduce(0, +) / Double(max(1, best.count))
        let heard = sounds.filter { $0 >= f.since && $0 <= f.since + past - 1.5 }.map { $0 - f.since }
        var sound = 0.0
        if !heard.isEmpty, !top.isEmpty {
            func hit(_ t: Double) -> Bool { PitchMath.place(t + 0.15, in: heard, after: true) > PitchMath.place(t - 0.15, in: heard) }
            let chance = Double((0..<Int(end * 2)).filter { hit(Double($0) * 0.5) }.count) / (end * 2)
            sound = (-2..<13).map { d in Double(top.filter { hit($0.t + Double(d) / 20) }.count) / Double(top.count) }.max()! - chance
        }
        return (PitchMath.round(clear, 2), PitchMath.round(sound, 2), PitchMath.round(here, 2))
    }
}

extension PitchModel {
    /// The score of every grid step.
    func curve(_ tr: PitcherTrack.Channels) -> [Double] {
        let last = tr.v[0].count - 1
        return (0...max(0, last)).map { i in
            var s = b, k = 0
            for c in tr.v { for g in 0..<15 { s += w[k] * c[max(0, min(last, i - 48 + 4 * g))]; k += 1 } }
            return s
        }
    }

    /// Local maxima of a curve, the highest first.
    static func peaks(_ c: [Double]) -> [Int] {
        c.indices.filter { i in c[max(0, i - 10)..<min(c.count, i + 11)].allSatisfy { $0 <= c[i] } }.sorted { c[$0] != c[$1] ? c[$0] > c[$1] : $0 > $1 }
    }
}
