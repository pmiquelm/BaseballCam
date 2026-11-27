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
}

/// Works out who is who from a fixed camera behind home plate, with no setup.
///
/// 1. **Learns the field.** Between plays (nobody running), the biggest person standing still is in
///    the group at home plate (catcher, umpire, batter are the people nearest the camera): their feet
///    are home plate. The biggest other still person further up the frame and roughly in line with
///    the plate is the pitcher: their feet are the mound. Both are running averages, so a wrong
///    frame here and there doesn't matter, and they keep adapting slowly all game.
/// 2. **Assigns roles** in the plate group: the biggest one in the middle (nearest the camera) is the
///    umpire; the crouched one in front of the umpire is the catcher; the one standing beside the
///    catcher/umpire column (hands up helps) is the batter. Nobody beside the column means no batter.
///    The person standing on the mound is the pitcher.
/// 3. **Keeps them.** A role sticks to the tracker id, so the batter is still the batter when they
///    run to first. It only moves to someone else after ~1 s of consistent disagreement.
final class RoleClassifier {
    static let samplesNeeded = 30

    private(set) var plate: CGPoint?
    private(set) var plateHeight: Double = 0
    private(set) var mound: CGPoint?
    private(set) var moundHeight: Double = 0
    private(set) var plateSamples = 0
    private(set) var moundSamples = 0

    private struct Memory { var role: PlayerRole; var since: Double; var lastSeen: Double; var disagree: Int }
    private var memory: [Int: Memory] = [:]

    func reset() {
        plate = nil; mound = nil; plateHeight = 0; moundHeight = 0
        plateSamples = 0; moundSamples = 0; memory = [:]
    }

    /// Returns a role per person, in order. `aspect` = frame width / height.
    func classify(_ people: [PersonObservation], time: Double, aspect: Double, runnerSpeed: Double) -> [PlayerRole] {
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
            final[id] = role
            claimed.insert(role)
            memory[id] = Memory(role: role, since: time, lastSeen: time, disagree: 0)
        }
        memory = memory.filter { time - $0.value.lastSeen < 2 }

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
        return SceneFeatures(plate: round(plate), mound: round(mound), plateSamples: plateSamples, moundSamples: moundSamples,
                             pitcher: roles.contains(.pitcher), catcher: roles.contains(.catcher),
                             umpire: roles.contains(.umpire), batter: roles.contains(.batter),
                             batterSpeed: speed(of: .batter), pitcherSpeed: speed(of: .pitcher))
    }

    // MARK: - Learning the field

    private func learn(_ people: [PersonObservation], aspect: Double, runnerSpeed: Double) {
        guard !people.contains(where: { ($0.speed ?? 0) >= runnerSpeed }) else { return } // a play: don't learn
        let still = people.filter { ($0.speed ?? .infinity) < 0.6 }
        guard let near = still.max(by: { $0.box.height < $1.box.height }), near.box.height > 0.06 else { return }

        plateSamples += 1
        let a = max(1 / Double(plateSamples), 0.01)
        plate = blend(plate, near.feet, a)
        plateHeight += (Double(near.box.height) - plateHeight) * (plateSamples == 1 ? 1 : a)

        guard let plate, plateSamples >= 10 else { return }
        let candidates = still.filter {
            $0.id != near.id
                && Double($0.box.height) < 0.65 * plateHeight
                && $0.feet.y < plate.y - 0.04
                && abs(Double($0.feet.x - plate.x)) * aspect < 0.35
        }
        guard let pitcher = candidates.max(by: { $0.box.height < $1.box.height }) else { return }
        moundSamples += 1
        let b = max(1 / Double(moundSamples), 0.01)
        mound = blend(mound, pitcher.feet, b)
        moundHeight += (Double(pitcher.box.height) - moundHeight) * (moundSamples == 1 ? 1 : b)
    }

    private func blend(_ old: CGPoint?, _ new: CGPoint, _ a: Double) -> CGPoint {
        guard let old else { return new }
        return CGPoint(x: old.x + (new.x - old.x) * a, y: old.y + (new.y - old.y) * a)
    }

    // MARK: - Assigning roles in one frame

    private func assign(_ people: [PersonObservation], aspect: Double) -> [Int: PlayerRole] {
        var roles: [Int: PlayerRole] = [:]
        /// Distance in frame-height units.
        func dist(_ a: CGPoint, _ b: CGPoint) -> Double { hypot(Double(a.x - b.x) * aspect, Double(a.y - b.y)) }
        func crouched(_ p: PersonObservation) -> Bool {
            if let pose = p.pose, pose.kneeAngle != nil { return pose.crouched }
            // No legs seen: a crouched body is about as wide as tall (standing ≈ 2.5× taller).
            return Double(p.box.height) / max(Double(p.box.width) * aspect, 1e-6) < 1.5
        }

        if let plate, plateSamples >= 10 {
            let group = people.filter {
                dist($0.feet, plate) < 1.1 * plateHeight && Double($0.box.height) >= 0.45 * plateHeight
            }
            /// Horizontal offset from x, in frame-height units.
            func dx(_ p: PersonObservation, _ x: CGFloat) -> Double { abs(Double(p.box.midX - x)) * aspect }

            // Umpire: nearest the camera, right behind the plate: biggest box, about as big as the plate
            // group's usual size, in the middle. Doesn't need a catcher to be found first.
            let umpire = group.filter { dx($0, plate.x) < 0.5 * plateHeight && Double($0.box.height) >= 0.8 * plateHeight }
                .max { a, b in a.box.height == b.box.height ? a.feet.y < b.feet.y : a.box.height < b.box.height }
            if let umpire { roles[umpire.id] = .umpire }

            // Catcher: in the umpire's column (or the plate's) and in front of them (higher feet), and
            // crouched, or much smaller than the umpire (half hidden behind them; nobody that small stands
            // there).
            let column = umpire.map { $0.box.midX } ?? plate.x
            let catcher = group.filter { p in
                roles[p.id] == nil && dx(p, column) < 0.5 * plateHeight
                    && (crouched(p) || umpire.map { u in p.box.height < 0.65 * u.box.height } == true)
                    && (umpire.map { u in p.feet.y <= u.feet.y + 0.02 } ?? true)
            }.min { dist($0.feet, plate) < dist($1.feet, plate) }
            if let catcher { roles[catcher.id] = .catcher }

            // Batter: standing beside the plate, left or right of the catcher/umpire column. Never the
            // only person in the column: an unknown is better than a wrong batter.
            let batter = group.filter {
                roles[$0.id] == nil && !crouched($0) && dx($0, column) >= 0.3 * plateHeight
                    && abs(Double($0.feet.y - plate.y)) < 0.35 * plateHeight
            }.max { a, b in
                let sa = (a.pose?.handsHigh == true ? 1.0 : 0) + Double(a.box.height) / plateHeight
                let sb = (b.pose?.handsHigh == true ? 1.0 : 0) + Double(b.box.height) / plateHeight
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
