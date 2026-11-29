import CoreGraphics
import Foundation

/// Who a tracked person is. Fixed roles (pitcher, catcher, umpire, batter) stick to a tracker id;
/// everyone else is a runner while running and a fielder otherwise.
enum PlayerRole: String, Codable {
    case pitcher = "P"
    case catcher = "C"
    case umpire = "U"
    case batter = "B"
    case runner = "R"
    case fielder = "F"

    var label: String {
        switch self {
        case .pitcher: return "PITCHER"
        case .catcher: return "CATCHER"
        case .umpire: return "UMPIRE"
        case .batter: return "BATTER"
        case .runner: return "RUNNER"
        case .fielder: return "fielder"
        }
    }

    var isFixed: Bool { self != .runner && self != .fielder }
}

/// Body pose summary from Vision's body-pose request.
struct BodyPose {
    /// Smallest knee angle in degrees (180 = straight leg), nil if no leg was visible.
    var kneeAngle: Double?
    /// Both hands together at chest height or above (batting stance, pitcher's set).
    var handsHigh: Bool
    /// Joints in `BodyPose.jointOrder`, x,y pairs, normalised, top-left origin; -1 = not seen.
    var joints: [Double]

    var crouched: Bool { (kneeAngle ?? 180) < 115 }

    /// The joints logged for the debug overlay's stick figures, and the lines between them.
    static let jointNames = ["nose", "neck", "rShoulder", "rElbow", "rWrist", "lShoulder", "lElbow", "lWrist",
                             "root", "rHip", "rKnee", "rAnkle", "lHip", "lKnee", "lAnkle"]
    static let bones: [(Int, Int)] = [(0, 1), (1, 2), (2, 3), (3, 4), (1, 5), (5, 6), (6, 7), (1, 8),
                                      (8, 9), (9, 10), (10, 11), (8, 12), (12, 13), (13, 14)]
}

/// One person in one analysed frame, as the classifier sees them.
struct PersonObservation {
    var id: Int
    /// Normalised, top-left origin.
    var box: CGRect
    /// Body heights per second; nil while the track is too new.
    var speed: Double?
    var pose: BodyPose?

    /// Feet: bottom centre of the box.
    var feet: CGPoint { CGPoint(x: box.midX, y: box.maxY) }
}

/// What the classifier has learned about the field, logged with every frame.
struct SceneFeatures: Codable {
    /// Learned home plate (feet of the plate group) and mound, normalised, top-left origin.
    var plate: CGPoint?
    var mound: CGPoint?
    /// How many frames each was learned from (calibrated at `RoleClassifier.samplesNeeded`).
    var plateSamples: Int
    var moundSamples: Int
    var pitcher: Bool
    var catcher: Bool
    var umpire: Bool
    var batter: Bool
    /// The batter's speed (body heights/s) when known: a batter running is the clearest sign of a ball in play.
    var batterSpeed: Double?
    var pitcherSpeed: Double?
    /// The batter is at the plate and the pitcher on the mound (roles stick to people who move away,
    /// e.g. the batter running to first). nil in recordings from older versions.
    var batterAtPlate: Bool? = nil
    var pitcherOnMound: Bool? = nil
    /// How far the batter's feet are from the plate, in heights of a standing person there; nil if unknown.
    var batterFromPlate: Double? = nil
}

/// Works out who is who from a fixed camera behind home plate, with no setup.
///
/// 1. **Learns the field.** Between plays (nobody running), the biggest person standing still with
///    someone beside them is the umpire, nearest the camera: home plate is in line with them, at the
///    depth of the people beside them (catcher, batter). The height of a standing person there (the
///    batter) is the scale for everything else, so it works whether the camera is close behind the
///    umpire (who then looks 2.5× bigger) or high and far back. The biggest still person well under half
///    that size, above the plate and roughly in line with it, is the pitcher: their feet are the mound.
///    All are the median of the last 300 samples, so a wrong frame here and there doesn't matter, and a
///    wrong start (people on the field before the game, a moved camera) is forgotten within a minute.
/// 2. **Assigns roles** at the plate: the umpire is the biggest person behind it (nearer the camera);
///    the catcher is in front of the umpire, crouched or small for that depth; the batter stands at the
///    plate's depth, full size for it, beside the catcher/umpire column. Nobody there means no batter.
///    The person standing on the mound is the pitcher.
/// 3. **Keeps them.** A role sticks to the tracker id, so the batter is still the batter when they
///    run to first. It only moves to someone else after ~1 s of consistent disagreement.
final class RoleClassifier {
    static let samplesNeeded = 30

    private(set) var plate: CGPoint?
    /// Height of a standing person at the plate (the batter), the scale for the plate group.
    private(set) var plateHeight: Double = 0
    private(set) var mound: CGPoint?
    private(set) var moundHeight: Double = 0
    private(set) var plateSamples = 0
    private(set) var moundSamples = 0
    private var plateHistory: [(point: CGPoint, height: Double)] = []
    private var moundHistory: [(point: CGPoint, height: Double)] = []
    private var heightHistory: [(point: CGPoint, height: Double)] = []

    /// Frame width / height from the last `classify`.
    private var lastAspect: Double = 16.0 / 9.0

    private struct Memory {
        var role: PlayerRole; var since: Double; var lastSeen: Double; var disagree: Int
        /// When a new catcher started standing at full size (nil while they aren't).
        var standingSince: Double? = nil
    }
    private var memory: [Int: Memory] = [:]
    /// People who were the catcher or umpire for a while, and when they were last seen. When the catcher
    /// stands up and walks out after a play, they're at the batter's depth and full size, but they never
    /// become the batter (or the pitcher): those are other people.
    private var served: [Int: Double] = [:]
    private static let servedHold = 2.0

    func reset() {
        plate = nil; mound = nil; plateHeight = 0; moundHeight = 0
        plateSamples = 0; moundSamples = 0; memory = [:]; served = [:]
        plateHistory = []; moundHistory = []; heightHistory = []
    }

    /// Returns a role per person, in order. `aspect` = frame width / height.
    func classify(_ people: [PersonObservation], time: Double, aspect: Double, runnerSpeed: Double) -> [PlayerRole] {
        lastAspect = aspect
        learn(people, aspect: aspect, runnerSpeed: runnerSpeed)
        let computed = assign(people, aspect: aspect)

        // Merge with memory: remembered people (oldest first) keep their role unless the evidence has
        // disagreed for a while; then computed roles fill the roles nobody holds.
        var final: [Int: PlayerRole] = [:]
        var claimed = Set<PlayerRole>()
        let remembered = people.map(\.id).filter { memory[$0] != nil }
            .sorted { memory[$0]!.since < memory[$1]!.since }
        for id in remembered {
            guard var m = memory[id] else { continue }
            m.lastSeen = time
            // A new "catcher" (under `servedHold`) who then stands at full size at the plate for 0.4 s was a
            // batter half hidden behind the umpire for a moment: the role goes. A catcher held longer who stands
            // up between pitches keeps it, and so does a track that flips between a crouched catcher's and a
            // batter's box every frame (the two overlapping, from a high camera).
            if m.role == .catcher, time - m.since < Self.servedHold, plateHeight > 0, let p = people.first(where: { $0.id == id }) {
                let standing = !Self.crouched(p, aspect: aspect) && Double(p.box.height) >= 0.9 * plateHeight
                m.standingSince = standing ? (m.standingSince ?? time) : nil
                if let since = m.standingSince, time - since >= 0.4 {
                    memory[id] = nil
                    continue
                }
            }
            if (m.role == .catcher || m.role == .umpire), time - m.since >= Self.servedHold { served[id] = time }
            let mine = computed[id]
            let someoneElseIs = computed.contains { $0.key != id && $0.value == m.role }
            if mine == m.role {
                m.disagree = 0
            } else if (mine != nil && mine != m.role) || someoneElseIs {
                m.disagree += 1
            }
            if m.disagree > 10 || claimed.contains(m.role) {
                memory[id] = nil
                continue
            }
            memory[id] = m
            final[id] = m.role
            claimed.insert(m.role)
        }
        for (id, role) in computed where final[id] == nil && !claimed.contains(role) {
            if (role == .batter || role == .pitcher), served[id] != nil { continue }
            final[id] = role
            claimed.insert(role)
            memory[id] = Memory(role: role, since: time, lastSeen: time, disagree: 0)
        }
        memory = memory.filter { time - $0.value.lastSeen < 2 }
        for id in people.map(\.id) where served[id] != nil { served[id] = time }
        served = served.filter { time - $0.value < 2 && time >= $0.value }

        return people.map { p in
            final[p.id] ?? ((p.speed ?? 0) >= runnerSpeed ? .runner : .fielder)
        }
    }

    func scene(_ people: [PersonObservation], roles: [PlayerRole]) -> SceneFeatures {
        func speed(of role: PlayerRole) -> Double? {
            zip(people, roles).first { $0.1 == role }?.0.speed
        }
        func round(_ p: CGPoint?) -> CGPoint? {
            p.map { CGPoint(x: ($0.x * 1000).rounded() / 1000, y: ($0.y * 1000).rounded() / 1000) }
        }
        func person(_ role: PlayerRole) -> PersonObservation? { zip(people, roles).first { $0.1 == role }?.0 }
        func near(_ p: PersonObservation?, _ spot: CGPoint?, within: Double) -> Bool {
            guard let p, let spot, within > 0 else { return false }
            return hypot(Double(p.feet.x - spot.x) * lastAspect, Double(p.feet.y - spot.y)) < within
        }
        return SceneFeatures(plate: round(plate), mound: round(mound), plateSamples: plateSamples, moundSamples: moundSamples,
                             pitcher: roles.contains(.pitcher), catcher: roles.contains(.catcher),
                             umpire: roles.contains(.umpire), batter: roles.contains(.batter),
                             batterSpeed: speed(of: .batter), pitcherSpeed: speed(of: .pitcher),
                             batterAtPlate: near(person(.batter), plate, within: 1.1 * plateHeight),
                             pitcherOnMound: near(person(.pitcher), mound, within: 1.2 * moundHeight),
                             batterFromPlate: person(.batter).flatMap { b in
                                 plate.map { p in
                                     (hypot(Double(b.feet.x - p.x) * lastAspect, Double(b.feet.y - p.y)) / max(plateHeight, 0.01) * 100).rounded() / 100
                                 }
                             })
    }

    // MARK: - Learning the field

    private func learn(_ people: [PersonObservation], aspect: Double, runnerSpeed: Double) {
        guard !people.contains(where: { ($0.speed ?? 0) >= runnerSpeed }) else { return } // a play: don't learn
        // Someone cut off by the side of the frame has an unknown size: no use for measuring the field. (A
        // camera off to the side, zoomed on the batter with the catcher cut off, learns nothing, and the roles
        // stay off rather than guess.)
        let still = people.filter { ($0.speed ?? .infinity) < 0.6 && $0.box.minX > 0.005 && $0.box.maxX < 0.995 }
        guard let near = still.max(by: { $0.box.height < $1.box.height }), near.box.height > 0.03 else { return }
        // The umpire is the nearest of the plate group; the catcher and batter are at the plate just beyond
        // them. Someone alone (a coach or groundskeeper walking by) isn't the plate group.
        let h = Double(near.box.height)
        let partners = still.filter {
            $0.id != near.id && Double($0.box.height) > 0.3 * h
                && abs(Double($0.feet.x - near.feet.x)) * aspect < 1.0 * h
                && hypot(Double($0.feet.x - near.feet.x) * aspect, Double($0.feet.y - near.feet.y)) < 1.3 * h
        }
        guard !partners.isEmpty else { return }

        // Home plate: in line with the umpire (they stand right behind it), at the depth of the people
        // beside them. The size of a standing person there (the batter) is the scale for everything else:
        // the umpire, nearer the camera, looks 1.2× to 2.5× bigger depending on how close the camera is.
        // The umpire, nearer the camera, looks clearly bigger than the others. If nobody does (no umpire
        // behind the plate, as in some youth games, or a camera off to the side), the plate is simply
        // where the group stands.
        let umpireInView = h >= 1.1 * (partners.map { Double($0.box.height) }.max() ?? 0)
        let group = umpireInView ? partners : partners + [near]
        let depth = group.map { Double($0.feet.y) }.reduce(0, +) / Double(group.count)
        let x = umpireInView ? Double(near.feet.x) : group.map { Double($0.feet.x) }.reduce(0, +) / Double(group.count)
        plateSamples += 1
        Self.push(&plateHistory, (CGPoint(x: x, y: depth), plateHeight))
        let standing = group.filter { Double($0.box.height) / max(Double($0.box.width) * aspect, 1e-6) >= 1.8 }
        if let tallest = standing.max(by: { $0.box.height < $1.box.height }) {
            Self.push(&heightHistory, (.zero, Double(tallest.box.height)))
        }
        plate = Self.median(plateHistory).0
        // Until a standing partner has been seen, estimate from the umpire's size.
        plateHeight = heightHistory.isEmpty ? 0.7 * h : Self.median(heightHistory).1

        guard let plate, plateSamples >= 10 else { return }
        // The pitcher: well under half the size of a standing person at the plate (much further away; a
        // batter is about that size), above the plate, roughly in line with it.
        let candidates = still.filter {
            $0.id != near.id
                && Double($0.box.height) < 0.55 * plateHeight
                && Double(plate.y - $0.feet.y) > max(0.15 * plateHeight, 0.02)
                && abs(Double($0.feet.x - plate.x)) * aspect < max(0.35, 1.5 * plateHeight)
        }
        guard let pitcher = candidates.max(by: { $0.box.height < $1.box.height }) else { return }
        moundSamples += 1
        Self.push(&moundHistory, (pitcher.feet, Double(pitcher.box.height)))
        (mound, moundHeight) = Self.median(moundHistory)
    }

    /// Recent samples only, so a wrong start (warm-ups, people on the field before the game, a camera
    /// that was moved) is forgotten within a minute or so of play.
    private static let historyLength = 300

    private static func push(_ history: inout [(point: CGPoint, height: Double)], _ sample: (CGPoint, Double)) {
        history.append((point: sample.0, height: sample.1))
        if history.count > historyLength { history.removeFirst(history.count - historyLength) }
    }

    /// Per-coordinate median: robust to the odd wrong sample.
    private static func median(_ history: [(point: CGPoint, height: Double)]) -> (CGPoint?, Double) {
        guard !history.isEmpty else { return (nil, 0) }
        func mid(_ v: [Double]) -> Double { let s = v.sorted(); return s[s.count / 2] }
        return (CGPoint(x: mid(history.map { Double($0.point.x) }), y: mid(history.map { Double($0.point.y) })),
                mid(history.map(\.height)))
    }

    // MARK: - Assigning roles in one frame

    private static func crouched(_ p: PersonObservation, aspect: Double) -> Bool {
        if let pose = p.pose, pose.kneeAngle != nil { return pose.crouched }
        // No legs seen: a crouched body is about as wide as tall (standing ≈ 2.5× taller).
        return Double(p.box.height) / max(Double(p.box.width) * aspect, 1e-6) < 1.5
    }

    private func assign(_ people: [PersonObservation], aspect: Double) -> [Int: PlayerRole] {
        var roles: [Int: PlayerRole] = [:]
        /// Distance in frame-height units.
        func dist(_ a: CGPoint, _ b: CGPoint) -> Double { hypot(Double(a.x - b.x) * aspect, Double(a.y - b.y)) }
        func crouched(_ p: PersonObservation) -> Bool { Self.crouched(p, aspect: aspect) }

        if let plate, plateSamples >= 10, plateHeight > 0 {
            let S = plateHeight
            /// Horizontal offset from x, in frame-height units.
            func dx(_ p: PersonObservation, _ x: CGFloat) -> Double { abs(Double(p.box.midX - x)) * aspect }
            func depth(_ p: PersonObservation) -> Double { Double(p.feet.y - plate.y) } // + = nearer the camera

            // Umpire: right behind the plate, so nearer the camera and clearly bigger than a standing person
            // at the plate; the biggest such. Doesn't need a catcher to be found first. Nobody that big:
            // no umpire in view (youth games, a camera off to the side).
            let umpire = people.filter {
                // Nearer the camera than the plate, so clearly bigger than a standing person there.
                dx($0, plate.x) < 0.6 * S && Double($0.box.height) >= 1.1 * S && depth($0) > -0.15 * S && depth($0) < 3 * S
            }.max { a, b in a.box.height == b.box.height ? a.feet.y < b.feet.y : a.box.height < b.box.height }
            if let umpire { roles[umpire.id] = .umpire }

            // Catcher: at the plate in the umpire's column, in front of the umpire, and crouched or small for
            // a person standing there (half hidden behind the umpire).
            let column = umpire.map { $0.box.midX } ?? plate.x
            let catcher = people.filter { p in
                roles[p.id] == nil && dx(p, column) < 0.45 * S && abs(depth(p)) < 0.4 * S
                    && (crouched(p) || Double(p.box.height) < 0.8 * S)
                    && Double(p.box.height) > 0.25 * S
                    && (umpire.map { u in p.feet.y <= u.feet.y + 0.02 } ?? true)
            }.min { dist($0.feet, plate) < dist($1.feet, plate) }
            if let catcher { roles[catcher.id] = .catcher }

            // Batter: standing at the plate's depth, full size for it, beside the catcher/umpire column, or
            // (from a high camera, where they line up with it) clearly in front of the umpire. Never the only
            // person in the column: an unknown is better than a wrong batter.
            let batter = people.filter { p in
                guard roles[p.id] == nil, !crouched(p), abs(depth(p)) < 0.5 * S,
                      // A crouched catcher is at most ~0.75 of a standing person; a batter's stance ~0.85+.
                      Double(p.box.height) > 0.82 * S, Double(p.box.height) < 1.5 * S, dx(p, column) < 2 * S else { return false }
                let beside = dx(p, column) >= 0.25 * S
                let inFront = umpire.map { u in Double(u.feet.y - p.feet.y) > 0.2 * S } ?? false
                return beside || inFront
            }.max { a, b in
                let sa = (a.pose?.handsHigh == true ? 1.0 : 0) - abs(depth(a)) / S
                let sb = (b.pose?.handsHigh == true ? 1.0 : 0) - abs(depth(b)) / S
                return sa < sb
            }
            if let batter { roles[batter.id] = .batter }
        }

        if let mound, moundSamples >= 10 {
            let pitcher = people.filter {
                roles[$0.id] == nil && dist($0.feet, mound) < 1.2 * moundHeight && Double($0.box.height) < 1.6 * moundHeight
            }
                .min { dist($0.feet, mound) < dist($1.feet, mound) }
            if let pitcher { roles[pitcher.id] = .pitcher }
        }
        return roles
    }
}
