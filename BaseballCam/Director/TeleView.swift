import CoreGraphics

/// Where the zoom camera's picture sits inside the wide one, so people found in the zoom picture (bigger and
/// sharper there) can be placed in the wide frame.
///
/// Both lenses point the same way, so the zoom picture is roughly a centred rectangle of the wide one, its
/// size set by the lenses' fields of view and zoom factors (`nominalRegion`). That's only approximate: the
/// field-of-view ratio is rounded, the lenses sit a centimetre or two apart and aren't perfectly parallel.
/// So the estimate is corrected from people seen by both cameras: for each one, the position and size the
/// wide camera sees say where the zoom picture must be. Medians over the last samples keep a bad match
/// from moving it.
struct TeleView {
    /// The capture layer's estimate, wide-frame normalised with a top-left origin. Setting a different
    /// one (a zoom change) forgets what was learned.
    var nominal: CGRect? {
        didSet { if nominal != oldValue { reset() } }
    }

    private var centreX: [Double] = []
    private var centreY: [Double] = [] // Vision-normalised (bottom-left origin)
    private var scale: [Double] = []
    static let historyLength = 60
    /// Corrections, and the zoom picture's boxes, are used once this many people have been matched.
    static let samplesNeeded = 10

    /// People matched so far (for the position).
    var samples: Int { centreX.count }
    /// Enough people matched to trust the estimate.
    var isLearned: Bool { samples >= Self.samplesNeeded }

    /// The best estimate of the zoom picture in the wide frame, Vision-normalised (bottom-left origin).
    var region: CGRect? {
        guard let n = nominal else { return nil }
        let s = scale.count >= Self.samplesNeeded ? Self.median(scale) : 1
        let w = Double(n.width) * s, h = Double(n.height) * s
        let placed = isLearned
        let cx = placed ? Self.median(centreX) : Double(n.midX)
        let cy = placed ? Self.median(centreY) : 1 - Double(n.midY)
        return CGRect(x: cx - w / 2, y: cy - h / 2, width: w, height: h)
    }

    /// A centred rectangle `wideZoom / (opticalRatio × teleZoom)` of the wide frame on each side.
    static func nominalRegion(opticalRatio: Double, wideZoom: Double, teleZoom: Double) -> CGRect? {
        guard opticalRatio > 0, wideZoom > 0, teleZoom > 0 else { return nil }
        let f = min(1, wideZoom / (opticalRatio * teleZoom))
        return CGRect(x: 0.5 - f / 2, y: 0.5 - f / 2, width: f, height: f)
    }

    mutating func reset() {
        centreX = []; centreY = []; scale = []
    }

    /// Learns from one pair of pictures taken at the same moment. `tele` are boxes found in the zoom picture
    /// (normalised to it), `wide` boxes found in the wide frame (frame-normalised); both Vision-normalised.
    ///
    /// In the wide frame two people standing together can share one box, so only boxes of the same shape
    /// are matched. The scale comes from each person's height and from how far apart two people are in
    /// each picture; the position from where each person's centre lands.
    mutating func learn(tele: [CGRect], wide: [CGRect]) {
        guard let n = nominal, let region else { return }
        var pairs: [(t: CGPoint, w: CGPoint, h: Double)] = []
        for t in tele {
            // Someone cut by the edge of the zoom picture has a box that doesn't match their whole body.
            guard t.minX > 0.01, t.maxX < 0.99, t.minY > 0.01, t.maxY < 0.99, t.height > 0.05 else { continue }
            let mapped = Self.map(t, into: region)
            // The same person in the wide frame: about the same place, size and shape (a wide box around two
            // people standing together has its centre between them). Only unambiguous ones.
            // Until learned, the estimate can be off by more than a small, far person is wide: look further.
            let reach = isLearned ? 0.35 * Double(mapped.height) : max(0.35 * Double(mapped.height), 0.06)
            let candidates = wide.filter { w in
                let rh = Double(w.height / mapped.height), rw = Double(w.width / mapped.width)
                return rh > 0.75 && rh < 1.33 && rw > 0.7 && rw < 1.43
                    && abs(Double(w.midX - mapped.midX)) < reach && abs(Double(w.midY - mapped.midY)) < reach
            }
            guard candidates.count == 1, let w = candidates.first else { continue }
            pairs.append((CGPoint(x: t.midX, y: t.midY), CGPoint(x: w.midX, y: w.midY), Double(mapped.height)))
            // A single person's height says the scale too, once boxes of different shapes are ruled out.
            Self.push(Double(w.height) / (Double(t.height) * Double(n.height)), to: &scale)
        }
        // Scale: two people apart by more than a body height in the wide frame.
        for i in pairs.indices {
            for j in pairs.indices where j > i {
                let dw = hypot(Double(pairs[i].w.x - pairs[j].w.x), Double(pairs[i].w.y - pairs[j].w.y))
                let dtx = Double(pairs[i].t.x - pairs[j].t.x) * Double(n.width)
                let dty = Double(pairs[i].t.y - pairs[j].t.y) * Double(n.height)
                let dt = hypot(dtx, dty)
                guard dw > max(pairs[i].h, pairs[j].h), dt > 0 else { continue }
                Self.push(dw / dt, to: &scale)
            }
        }
        // Position, at the current scale.
        let s = Double(region.width) / Double(n.width)
        for p in pairs {
            Self.push(Double(p.w.x) - (Double(p.t.x) - 0.5) * Double(n.width) * s, to: &centreX)
            Self.push(Double(p.w.y) - (Double(p.t.y) - 0.5) * Double(n.height) * s, to: &centreY)
        }
    }

    /// A box normalised to the zoom picture, placed in the wide frame (both Vision-normalised).
    static func map(_ b: CGRect, into region: CGRect) -> CGRect {
        CGRect(x: region.minX + b.minX * region.width, y: region.minY + b.minY * region.height,
               width: b.width * region.width, height: b.height * region.height)
    }

    private static func push(_ v: Double, to list: inout [Double]) {
        list.append(v)
        if list.count > historyLength { list.removeFirst(list.count - historyLength) }
    }

    private static func median(_ list: [Double]) -> Double {
        let s = list.sorted()
        return s.isEmpty ? 0 : s[s.count / 2]
    }
}
