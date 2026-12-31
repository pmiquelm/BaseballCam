import CoreGraphics
import CoreImage
import Foundation

/// What Vision and the frame differences read out of a clip, saved the first time and handed out again, so that the lab can try another rule in
/// seconds. The detector notices nothing: it asks at the same moments, in the same order, and gets the same numbers. A reading that was never
/// made, or not for long enough, is made from the video then. Only the lab's clip runs use it, never the app.
final class PitchReadings {
    struct Missing: Error { var key: String? }          // nil: the picture itself is needed

    private struct List { var v: [Double]; var at = 0; var new = false }
    private let folder: URL
    private var lists: [String: List] = [:], short: Set<String> = []
    /// The video isn't open: everything must have been saved.
    var blind = true

    init(_ folder: URL) throws {
        self.folder = folder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    private func file(_ key: String) -> URL { folder.appendingPathComponent(key + ".f64") }

    /// Before a run. A list that was too short is made again.
    func rewind(dropping key: String? = nil) {
        lists = lists.filter { !$0.value.new && $0.key != key }
        for k in lists.keys { lists[k]!.at = 0 }
        if let key { short.insert(key) }
        for k in short { lists[k] = List(v: [], new: true) }
    }

    func save() throws {
        for (k, l) in lists where l.new {
            try l.v.withUnsafeBufferPointer { try Data(buffer: $0).write(to: file(k), options: .atomic) }
            lists[k]!.new = false
        }
        short = []
    }

    /// The numbers read at t, saved or made now.
    func numbers(_ key: String, _ t: Double, _ make: () throws -> [Double]) throws -> [Double] {
        if lists[key] == nil {
            if let d = try? Data(contentsOf: file(key)) {
                lists[key] = List(v: d.withUnsafeBytes { b in (0..<d.count / 8).map { b.loadUnaligned(fromByteOffset: $0 * 8, as: Double.self) } })
            } else {
                if blind { throw Missing(key: nil) }
                lists[key] = List(v: [], new: true)
            }
        }
        if lists[key]!.new {
            if blind { throw Missing(key: key) }
            let v = try make()
            lists[key]!.v += [t, Double(v.count)] + v
            return v
        }
        let i = lists[key]!.at, n = lists[key]!.v.count
        guard i + 1 < n, lists[key]!.v[i] == t else { throw Missing(key: key) }
        let c = Int(lists[key]!.v[i + 1])
        lists[key]!.at = i + 2 + c
        return Array(lists[key]!.v[i + 2..<i + 2 + c])
    }

    func frame(_ kind: String, _ place: String, _ from: Double, _ t: Double, _ make: () throws -> PitchFrame) throws -> PitchFrame {
        PitchFrame(numbers: try numbers("\(kind)-\(place)-\(String(format: "%.2f", from))", t) { try make().numbers })
    }

    /// Pictures as numbers: 6 bytes in each, which a Double holds exactly.
    static func packed(_ p: [[UInt8]]) -> [Double] {
        [Double(p.count)] + p.flatMap { b -> [Double] in
            [Double(b.count)] + stride(from: 0, to: b.count, by: 6).map { i in
                var v = 0
                for k in i..<min(i + 6, b.count) { v = v << 8 | Int(b[k]) }
                return Double(v)
            }
        }
    }

    static func unpacked(_ v: [Double]) -> [[UInt8]] {
        var i = 1
        return (0..<Int(v[0])).map { _ in
            let n = Int(v[i])
            var out: [UInt8] = []
            out.reserveCapacity(n)
            i += 1
            while out.count < n {
                let m = min(6, n - out.count), x = Int(v[i])
                for k in (0..<m).reversed() { out.append(UInt8(x >> (8 * k) & 255)) }
                i += 1
            }
            return out
        }
    }

    /// The times of the clip's frames, or nil if they aren't saved.
    func times() -> [Double]? {
        guard let d = try? Data(contentsOf: file("frames")) else { return nil }
        return d.withUnsafeBytes { b in (0..<d.count / 8).map { b.loadUnaligned(fromByteOffset: $0 * 8, as: Double.self) } }
    }
    func save(times: [Double]) throws { try times.withUnsafeBufferPointer { try Data(buffer: $0).write(to: file("frames"), options: .atomic) } }
}

extension PitchFrame {
    var numbers: [Double] {
        var v = [t, global ? 1 : 0, shift.x, shift.y]
        func put(_ m: (all: Double, top: Double, bottom: Double)?) { if let m { v += [1, m.all, m.top, m.bottom] } else { v.append(0) } }
        func put(_ l: [[Double]]) { v.append(Double(l.count)); for x in l { v.append(Double(x.count)); v += x } }
        put(mound); put(plate); put(balls); put(quietBalls); put(pitcher.map { [$0] } ?? []); put(bodies)
        return v
    }

    init(numbers v: [Double]) {
        self.init()
        var i = 4
        func one() -> Double { i += 1; return v[i - 1] }
        func three() -> (all: Double, top: Double, bottom: Double)? { one() == 1 ? (one(), one(), one()) : nil }
        func list() -> [[Double]] { (0..<Int(one())).map { _ in let n = Int(one()); i += n; return Array(v[i - n..<i]) } }
        t = v[0]; global = v[1] == 1; shift = (v[2], v[3])
        mound = three(); plate = three(); balls = list(); quietBalls = list(); pitcher = list().first; bodies = list()
    }
}

/// What the app's own analysis says about a frame, as far as the pitch detector asks.
struct PitchSeen {
    var people: [(box: CGRect, role: Character?)] = []
    var umpire = false, batter = false, catcher = false

    init() {}
    init(_ f: FrameFeatures) {
        people = (f.personBoxes ?? []).map { (CGRect(x: $0.x, y: $0.y, width: $0.w, height: $0.h), $0.role?.first) }
        umpire = f.scene?.umpire ?? false; batter = f.scene?.batterAtPlate ?? false; catcher = f.scene?.catcher ?? false
    }

    var numbers: [Double] {
        [umpire ? 1 : 0, batter ? 1 : 0, catcher ? 1 : 0] + people.flatMap {
            [Double($0.box.minX), Double($0.box.minY), Double($0.box.width), Double($0.box.height), Double($0.role?.asciiValue ?? 0)]
        }
    }

    init(numbers v: [Double]) {
        umpire = v[0] == 1; batter = v[1] == 1; catcher = v[2] == 1
        people = stride(from: 3, to: v.count - 4, by: 5).map { i in
            let box = CGRect(x: v[i], y: v[i + 1], width: v[i + 2], height: v[i + 3]), role: Character? = v[i + 4] == 0 ? nil : Character(UnicodeScalar(UInt8(v[i + 4])))
            return (box: box, role: role)
        }
    }
}
