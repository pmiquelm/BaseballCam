import CoreGraphics
import CoreImage
import CoreText
import Foundation

// The DirectorLab debug overlay. Its job is to make it obvious, at every moment, which camera is
// on air and why. The picture underneath is always the wide camera, since that is what the
// director looks at:
//
//   • a coloured frame border and camera chip (orange = Wide, blue = Zoom),
//   • the zoom shot's crop as a rectangle (solid, with the rest dimmed, while it's on air),
//   • a box around every person Vision finds, orange with their speed when they count as running,
//   • the reason for the current shot in plain words, with the numbers that caused it,
//   • a live panel showing what the director is measuring against each threshold, how far
//     along each timer is, and what (if anything) is holding a switch back,
//   • a ±10 s timeline of shots, cuts, vetoes and the "play" / "calm" signals,
//   • a big flash on every cut and every vetoed false alarm.

// MARK: - Plain-language reasons

/// Why a switch happened, in words, with the numbers the director saw when it decided.
/// `event` nil = the starting shot. `line` = the analysis line at detection time.
func explainSwitch(_ event: SwitchEvent?, camera: CameraRole, line: AnalysisLine?, config: DirectorConfig)
    -> (headline: String, detail: String) {
    guard let event else {
        return camera == config.restingCamera
            ? ("BETWEEN PLAYS", "Starting shot: waiting for the first play")
            : ("STARTING SHOT", "Recording started on \(camera.label)")
    }
    let f = line?.features
    let why = line?.why
    switch event.reason {
    case "ballInPlay:runners":
        let movers = f.map { "\($0.movers) people" } ?? "Several people"
        let hold = why?.hotFor ?? config.triggerHold
        var detail = String(format: "%@ running faster than %.1f body heights/s (trigger: %d) for %.1f s",
                            movers, config.runnerSpeed, config.actionMovers, hold)
        if let speed = f?.scene?.batterSpeed, speed >= config.runnerSpeed { detail += ", including the batter" }
        if let ratio = why?.ratio { detail += String(format: " · motion %.1f× baseline", ratio) }
        return ("BALL IN PLAY: PLAYERS RUNNING", detail)
    case "ballInPlay:motion":
        let ratio = why.map { String(format: "%.1f×", $0.ratio) } ?? "well above"
        let active = f.map { String(format: "%.0f%%", $0.wideActiveFraction * 100) } ?? "enough"
        let hold = why?.hotFor ?? config.triggerHold
        return ("BALL IN PLAY: BURST OF MOTION",
                String(format: "Motion %@ the calm baseline (trigger %.1f×) across %@ of the field (min %.0f%%) for %.1f s",
                       ratio, config.actionMotionRatio, active, config.actionActiveFraction * 100, hold))
    case "ballInPlay:batter":
        let run = why?.batterRunningFor ?? config.batterRunHold
        var detail = String(format: "The batter ran (faster than %.1f body heights/s) for %.1f s right after a pitch", config.runnerSpeed, run)
        if let speed = f?.scene?.batterSpeed { detail += String(format: " · %.1f body h/s", speed) }
        return ("BALL IN PLAY: BATTER RUNNING", detail)
    case "ballInPlay:pitcher":
        let run = why?.pitcherRunningFor ?? config.pitcherRunHold
        var detail = String(format: "The pitcher sprinted off the mound (faster than %.1f body heights/s) for %.1f s right after a pitch", config.runnerSpeed, run)
        if let speed = f?.scene?.pitcherSpeed { detail += String(format: " · %.1f body h/s", speed) }
        return ("BALL IN PLAY: PITCHER FIELDING", detail)
    case "deadBall:set":
        let who = config.returnNeedsSet && config.returnNeedsUmpire ? "a batter in the box and the umpire behind the plate, all still"
                                                                     : "a batter at the plate, both still"
        var detail = String(format: "Pitcher on the mound, %@, for %.1f s", who, config.setReturnHold)
        if let play = why?.playFor { detail += String(format: " · the play lasted %.0f s", play) }
        return ("PLAY OVER: NEXT PITCH SET UP", detail)
    case "deadBall":
        var detail = String(format: "Calm for %.1f s: motion under %.1f× baseline and nobody running",
                            why?.calmFor ?? config.settleHold, config.calmMotionRatio)
        if let play = why?.playFor { detail += String(format: " · the play lasted %.0f s", play) }
        return ("PLAY OVER: BACK TO BETWEEN PLAYS", detail)
    case "manual":
        return ("MANUAL: OPERATOR CHOSE \(camera.label.uppercased())", "Forced on the phone; no automatic cuts until Auto is back on")
    case "auto-resume":
        return ("AUTO DIRECTOR RESUMED", "Operator switched back to Auto; this is the shot for the current play state")
    case "settings":
        return ("SETTINGS CHANGED", "Between-plays camera was set to \(camera.label)")
    default:
        return (event.reason.uppercased(), event.source == "manual" ? "Manual switch" : "Automatic switch")
    }
}

/// Short words for a vetoed switch's reason.
func vetoedWhat(_ reason: String) -> String {
    switch reason {
    case "ballInPlay:runners": return "\"players running\""
    case "ballInPlay:motion": return "\"burst of motion\""
    case "ballInPlay:batter": return "\"batter running\""
    case "ballInPlay:pitcher": return "\"pitcher fielding\""
    default: return "\"\(reason)\""
    }
}

// MARK: - Per-frame input

struct OverlayFrame {
    var t: Double
    var camera: CameraRole
    /// The switch that put `camera` on air (nil = starting shot), and where its cut is drawn.
    var onAirSince: Double
    var event: SwitchEvent?
    var headline: String
    var detail: String
    /// Current analysis line (what the director sees right now).
    var line: AnalysisLine?
    /// A cut that happened within the last second.
    var recentCut: (camera: CameraRole, age: Double)?
    /// A vetoed false alarm near now.
    var recentVeto: (event: SwitchEvent, age: Double)?
}

/// Everything the timeline strip needs, prepared once per render.
struct OverlayTimeline {
    /// Shots in order: (start, end, camera).
    var shots: [(start: Double, end: Double, camera: CameraRole)]
    var cuts: [Double]
    var vetoes: [Double]
    var analysis: [AnalysisLine]
    var liveTiming: Bool
    /// The simulated zoom shot (normalised, top-left origin), or nil when it comes from tele.mov.
    var crop: CGRect?
    /// Where the wide picture sits in the output frame, in pixels (bottom-left origin).
    var videoRect: CGRect
}

// MARK: - Painter

final class OverlayPainter {
    let size: CGSize
    /// Pixels at the bottom of the frame the overlay uses (other graphics go above it).
    var bottomReserved: CGFloat { (Layout.timelineHeight + Layout.panelHeight + Layout.margin * 3) * scale }

    private let ctx: CGContext
    private let scale: CGFloat
    private let config: DirectorConfig
    private let timeline: OverlayTimeline
    private var fonts: [String: CTFont] = [:]

    private enum Layout {
        static let margin: CGFloat = 24
        static let border: CGFloat = 8
        static let panelHeight: CGFloat = 232
        static let timelineHeight: CGFloat = 78
        static let window: Double = 10
    }

    private enum Palette {
        static let wide = CGColor(red: 1.0, green: 0.58, blue: 0.1, alpha: 1)
        static let zoom = CGColor(red: 0.22, green: 0.56, blue: 1.0, alpha: 1)
        static let hot = CGColor(red: 1.0, green: 0.45, blue: 0.1, alpha: 1)
        static let calm = CGColor(red: 0.3, green: 0.75, blue: 1.0, alpha: 1)
        static let red = CGColor(red: 1.0, green: 0.25, blue: 0.25, alpha: 1)
        static let yellow = CGColor(red: 1.0, green: 0.85, blue: 0.2, alpha: 1)
        static let green = CGColor(red: 0.35, green: 0.9, blue: 0.45, alpha: 1)
        static let white = CGColor(red: 1, green: 1, blue: 1, alpha: 1)
        static let gray = CGColor(red: 0.72, green: 0.72, blue: 0.74, alpha: 1)
        static let dim = CGColor(red: 0.35, green: 0.35, blue: 0.38, alpha: 1)
        static let panel = CGColor(red: 0, green: 0, blue: 0, alpha: 0.66)
        static let track = CGColor(red: 1, green: 1, blue: 1, alpha: 0.16)
    }

    init?(size: CGSize, config: DirectorConfig, timeline: OverlayTimeline) {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
                                  bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        self.ctx = ctx
        self.size = size
        self.scale = size.height / 1080
        self.config = config
        self.timeline = timeline
    }

    static func color(_ camera: CameraRole) -> CGColor { camera == .wide ? Palette.wide : Palette.zoom }

    func image(for frame: OverlayFrame) -> CIImage? {
        ctx.clear(CGRect(origin: .zero, size: size))
        drawScene(frame)
        drawBorder(frame)
        drawShotPanel(frame)
        drawClock(frame)
        drawStatusPanel(frame)
        drawTimeline(frame)
        drawFlash(frame)
        guard let cg = ctx.makeImage() else { return nil }
        return CIImage(cgImage: cg)
    }

    /// Only the scene graphics (ignored band, learned plate and mound, people), transparent elsewhere.
    /// Used by `directorlab detect` for its stills.
    func sceneImage(for frame: OverlayFrame) -> CIImage? {
        ctx.clear(CGRect(origin: .zero, size: size))
        drawScene(frame)
        guard let cg = ctx.makeImage() else { return nil }
        return CIImage(cgImage: cg)
    }

    // MARK: Sections

    /// Drawn on the wide picture itself: the ignored top band, the zoom crop and the people.
    private func drawScene(_ f: OverlayFrame) {
        let vr = timeline.videoRect
        /// Normalised top-left-origin rect → output pixels.
        func px(_ x: Double, _ y: Double, _ w: Double, _ h: Double) -> CGRect {
            CGRect(x: vr.minX + CGFloat(x) * vr.width, y: vr.maxY - CGFloat(y + h) * vr.height,
                   width: CGFloat(w) * vr.width, height: CGFloat(h) * vr.height)
        }

        // The band the director ignores.
        if config.ignoreTopFraction > 0 {
            let band = px(0, 0, 1, config.ignoreTopFraction)
            fill(band, CGColor(red: 0, green: 0, blue: 0, alpha: 0.3))
            fill(CGRect(x: band.minX, y: band.minY, width: band.width, height: 2 * scale), Palette.dim)
            textAt("ignored by the director (sky, stands, net)", x: band.maxX - 24 * scale, rightAligned: true,
                   y: band.minY + 6 * scale, size: 18, color: Palette.gray)
        }

        // The zoom shot.
        let zoomOnAir = f.camera == .tele
        if let crop = timeline.crop {
            let r = px(Double(crop.minX), Double(crop.minY), Double(crop.width), Double(crop.height))
            if zoomOnAir {
                let shade = CGColor(red: 0, green: 0, blue: 0, alpha: 0.45)
                fill(CGRect(x: vr.minX, y: r.maxY, width: vr.width, height: vr.maxY - r.maxY), shade)
                fill(CGRect(x: vr.minX, y: vr.minY, width: vr.width, height: r.minY - vr.minY), shade)
                fill(CGRect(x: vr.minX, y: r.minY, width: r.minX - vr.minX, height: r.height), shade)
                fill(CGRect(x: r.maxX, y: r.minY, width: vr.maxX - r.maxX, height: r.height), shade)
                ctx.setStrokeColor(Palette.zoom); ctx.setLineWidth(6 * scale)
                ctx.stroke(r)
                tag("ZOOM SHOT: ON AIR", x: r.minX, top: r.maxY, size: 22, fg: CGColor(red: 0, green: 0, blue: 0, alpha: 1), bg: Palette.zoom)
            } else {
                ctx.setStrokeColor(Palette.zoom.copy(alpha: 0.8) ?? Palette.zoom); ctx.setLineWidth(3 * scale)
                ctx.setLineDash(phase: 0, lengths: [14 * scale, 10 * scale])
                ctx.stroke(r)
                ctx.setLineDash(phase: 0, lengths: [])
                tag("zoom shot (not on air)", x: r.minX, top: r.maxY, size: 18, fg: Palette.white, bg: Palette.panel)
            }
        } else if zoomOnAir {
            let msg = "ZOOM CAMERA ON AIR (tele.mov): showing the wide camera, which is what the director watches"
            tag(msg, x: vr.midX - measure(msg, 22, bold: true) * scale / 2 - 10 * scale, top: vr.maxY - 200 * scale,
                size: 22, fg: CGColor(red: 0, green: 0, blue: 0, alpha: 1), bg: Palette.zoom)
        }

        // The field layout the role classifier learned on its own.
        if let scene = currentLine(at: f.t)?.features.scene {
            let need = RoleClassifier.samplesNeeded
            if let plate = scene.plate {
                let c = CGPoint(x: vr.minX + plate.x * vr.width, y: vr.maxY - plate.y * vr.height)
                let d = 12 * scale
                let diamond = CGMutablePath()
                diamond.move(to: CGPoint(x: c.x, y: c.y + d)); diamond.addLine(to: CGPoint(x: c.x + d, y: c.y))
                diamond.addLine(to: CGPoint(x: c.x, y: c.y - d)); diamond.addLine(to: CGPoint(x: c.x - d, y: c.y)); diamond.closeSubpath()
                fill(diamond, Palette.white)
                tag(scene.plateSamples >= need ? "home plate (learned)" : "home plate? learning \(scene.plateSamples)/\(need)",
                    x: c.x + 16 * scale, top: c.y - 12 * scale, size: 14, fg: Palette.white, bg: Palette.panel)
            }
            if let mound = scene.mound {
                let c = CGPoint(x: vr.minX + mound.x * vr.width, y: vr.maxY - mound.y * vr.height)
                ctx.setFillColor(Palette.white)
                ctx.fillEllipse(in: CGRect(x: c.x - 9 * scale, y: c.y - 9 * scale, width: 18 * scale, height: 18 * scale))
                tag(scene.moundSamples >= need ? "mound (learned)" : "mound? learning \(scene.moundSamples)/\(need)",
                    x: c.x + 14 * scale, top: c.y - 10 * scale, size: 14, fg: Palette.white, bg: Palette.panel)
            }
        }

        // People: box and stick figure in the role's colour; thick when they count as running.
        for b in boxes(at: f.t) {
            let r = px(b.x, b.y, b.w, b.h)
            let role = b.role.flatMap(PlayerRole.init(rawValue:))
            let running = (b.speed ?? 0) >= config.runnerSpeed
            let color = Self.roleColor(role, running: running)

            if let joints = b.joints {
                func point(_ i: Int) -> CGPoint? {
                    guard joints.count > i * 2 + 1, joints[i * 2] >= 0 else { return nil }
                    return CGPoint(x: vr.minX + CGFloat(joints[i * 2]) * vr.width, y: vr.maxY - CGFloat(joints[i * 2 + 1]) * vr.height)
                }
                ctx.setStrokeColor(color.copy(alpha: 0.9) ?? color); ctx.setLineWidth(2.5 * scale)
                for (i, j) in BodyPose.bones {
                    guard let p = point(i), let q = point(j) else { continue }
                    ctx.move(to: p); ctx.addLine(to: q)
                }
                ctx.strokePath()
            }

            if b.speed == nil && role == nil {
                // Too new to measure.
                ctx.setStrokeColor(Palette.gray.copy(alpha: 0.7) ?? Palette.gray); ctx.setLineWidth(1.5 * scale)
                ctx.setLineDash(phase: 0, lengths: [6 * scale, 5 * scale])
                ctx.stroke(r)
                ctx.setLineDash(phase: 0, lengths: [])
                continue
            }
            ctx.setStrokeColor(color); ctx.setLineWidth((running ? 4 : (role?.isFixed == true ? 3 : 2)) * scale)
            ctx.stroke(r)

            var label = role?.label ?? ""
            if b.crouched == true, role == .catcher || role == .umpire || role == nil { label += label.isEmpty ? "crouched" : " · crouched" }
            if let speed = b.speed {
                if running {
                    label = role == .runner || role == nil ? String(format: "RUNNING %.1f", speed)
                        : String(format: "%@ RUNNING %.1f", role!.label, speed)
                } else if role == nil || role == .fielder {
                    label += String(format: " %.1f", speed)
                }
            }
            let fixed = role?.isFixed == true || running
            tag(label.trimmingCharacters(in: .whitespaces), x: r.minX, top: r.maxY, size: fixed ? 16 : 14,
                fg: fixed ? CGColor(red: 0, green: 0, blue: 0, alpha: 1) : Palette.white, bg: fixed ? color : Palette.panel)
        }
    }

    static func roleColor(_ role: PlayerRole?, running: Bool) -> CGColor {
        switch role {
        case .pitcher: return Palette.green
        case .catcher: return CGColor(red: 0.78, green: 0.5, blue: 1.0, alpha: 1)
        case .umpire: return CGColor(red: 0.75, green: 0.8, blue: 0.9, alpha: 1)
        case .batter: return Palette.yellow
        case .runner: return Palette.hot
        case .fielder, .none: return running ? Palette.hot : (Palette.white.copy(alpha: 0.75) ?? Palette.white)
        }
    }

    /// The analysis line in effect at `t`.
    private func currentLine(at t: Double) -> AnalysisLine? {
        let lines = timeline.analysis
        let next = firstIndex(atOrAfter: t + 1e-9, in: lines)
        guard next > 0, t - lines[next - 1].t < 0.5 else { return nil }
        return lines[next - 1]
    }

    /// Person boxes at time `t`, moved smoothly between analysed frames (same tracker id).
    private func boxes(at t: Double) -> [PersonBox] {
        let lines = timeline.analysis
        let next = firstIndex(atOrAfter: t + 1e-9, in: lines)
        guard next > 0 else { return [] }
        let a = lines[next - 1]
        guard t - a.t < 0.5, let boxesA = a.features.personBoxes else { return [] }
        guard next < lines.count, let boxesB = lines[next].features.personBoxes, lines[next].t - a.t < 0.5 else { return boxesA }
        let k = (t - a.t) / max(lines[next].t - a.t, 1e-6)
        func lerp(_ p: Double, _ q: Double) -> Double { p + (q - p) * k }
        let byID = Dictionary(boxesB.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return boxesA.map { box in
            guard let other = byID[box.id] else { return box }
            var out = box
            out.x = lerp(box.x, other.x); out.y = lerp(box.y, other.y)
            out.w = lerp(box.w, other.w); out.h = lerp(box.h, other.h)
            if let ja = box.joints, let jb = other.joints, ja.count == jb.count {
                out.joints = zip(ja, jb).map { p, q in p < 0 || q < 0 ? p : lerp(p, q) }
            }
            return out
        }
    }

    private func drawBorder(_ f: OverlayFrame) {
        let b = Layout.border * scale
        ctx.setStrokeColor(Self.color(f.camera))
        ctx.setLineWidth(b)
        ctx.stroke(CGRect(origin: .zero, size: size).insetBy(dx: b / 2, dy: b / 2))
    }

    /// Top left: which camera, why, and for how long.
    private func drawShotPanel(_ f: OverlayFrame) {
        let m = Layout.margin, pad: CGFloat = 18
        let chipText = f.camera == .wide ? "WIDE" : "ZOOM"
        let chipW = measure(chipText, 50, bold: true) + 36
        let headlineW = measure(f.headline, 38, bold: true)

        var sub = String(format: "On air %.1f s", max(0, f.t - f.onAirSince))
        if let e = f.event {
            sub += "  ·  cut at \(timecode(f.onAirSince))"
            if !timeline.liveTiming, e.detectedAt - e.t > 0.05 {
                sub += String(format: ", back-dated %.1f s (director was sure at %@)", e.detectedAt - e.t, timecode(e.detectedAt))
            }
            if e.source == "auto" { sub += String(format: "  ·  confidence %.0f%%", e.confidence * 100) }
        }
        let width = pad * 2 + max(chipW + 18 + headlineW, measure(f.detail, 27), measure(sub, 22))
        let height: CGFloat = 154
        panel(x: m, top: m, width: width, height: height)

        // Camera chip.
        fill(roundedRect(x: m + pad, top: m + pad, width: chipW, height: 62, radius: 10), Self.color(f.camera))
        text(chipText, x: m + pad + 18, top: m + pad + 4, size: 50, color: CGColor(red: 0, green: 0, blue: 0, alpha: 1), bold: true)
        text(f.headline, x: m + pad + chipW + 18, top: m + pad + 10, size: 38, color: Palette.white, bold: true)
        text(f.detail, x: m + pad, top: m + pad + 74, size: 27, color: Palette.white)
        text(sub, x: m + pad, top: m + pad + 110, size: 22, color: Palette.gray)
    }

    /// Top right: timecode and which timing is shown.
    private func drawClock(_ f: OverlayFrame) {
        let w = size.width / scale
        let tc = timecode(f.t)
        let mode = timeline.liveTiming ? "LIVE TIMING (zero-delay stream)" : "EDIT TIMING (back-dated cuts)"
        let width = max(measure(tc, 34, bold: true), measure(mode, 17)) + 32
        panel(x: w - Layout.margin - width, top: Layout.margin, width: width, height: 78)
        text(tc, x: w - Layout.margin - width + 16, top: Layout.margin + 10, size: 34, color: Palette.white, bold: true)
        text(mode, x: w - Layout.margin - width + 16, top: Layout.margin + 50, size: 17, color: Palette.gray)
    }

    /// Bottom: what the director measures right now, against each threshold.
    private func drawStatusPanel(_ f: OverlayFrame) {
        let h = size.height / scale
        let m = Layout.margin, pad: CGFloat = 16
        let top = h - m * 2 - Layout.timelineHeight - Layout.panelHeight
        let width: CGFloat = 1180
        panel(x: m, top: top, width: width, height: Layout.panelHeight)
        let x = m + pad
        var y = top + pad

        guard let line = f.line else {
            text("No analysis data for this part of the video", x: x, top: y, size: 24, color: Palette.gray)
            return
        }
        let feat = line.features
        let why = line.why
        let playing = line.state == "action"
        let manual = why.map { $0.mode != "auto" } ?? false

        // Header: director state.
        let state = manual ? "MANUAL CONTROL" : (playing ? "FOLLOWING A PLAY" : "WAITING FOR A PLAY")
        let stateColor = manual ? Palette.yellow : (playing ? Palette.wide : Palette.zoom)
        let wState = text("DIRECTOR:  ", x: x, top: y, size: 24, color: Palette.gray, bold: true)
        let wName = text(state, x: x + wState, top: y, size: 24, color: stateColor, bold: true)
        let hint = playing
            ? String(format: "goes back to %@ after %.1f s calm (and %.0f s on wide)", config.restingCamera.label, config.settleHold, config.minWideDuration)
            : String(format: "cuts to %@ when motion or runners pass the trigger for %.1f s", config.restingCamera.other.label, config.triggerHold)
        text("  —  " + hint, x: x + wState + wName, top: y + 2, size: 20, color: Palette.gray)
        y += 36

        // Motion gauge.
        if let why {
            let maxRatio = max(config.actionMotionRatio * 2, 5)
            let color = why.motionHot ? Palette.hot : (why.ratio <= config.calmMotionRatio ? Palette.calm : Palette.gray)
            label("Motion", x: x, top: y)
            gauge(x: x + 130, top: y + 4, width: 360, value: why.ratio / maxRatio, color: color,
                  marks: [(config.calmMotionRatio / maxRatio, Palette.calm), (config.actionMotionRatio / maxRatio, Palette.hot)])
            let activeOK = feat.wideActiveFraction >= config.actionActiveFraction
            let w1 = text(String(format: "%.1f× baseline", why.ratio), x: x + 510, top: y, size: 22, color: color, bold: true)
            let w2 = text(String(format: "   (calm ≤ %.1f×, play ≥ %.1f×)   moving area ", config.calmMotionRatio, config.actionMotionRatio),
                          x: x + 510 + w1, top: y, size: 22, color: Palette.gray)
            text(String(format: "%.0f%% %@ %.0f%%", feat.wideActiveFraction * 100, activeOK ? "≥" : "<", config.actionActiveFraction * 100),
                 x: x + 510 + w1 + w2, top: y, size: 22, color: activeOK ? Palette.hot : Palette.gray, bold: true)
        } else {
            label("Motion", x: x, top: y)
            text(String(format: "%.4f   moving area %.0f%%", feat.wideMotion, feat.wideActiveFraction * 100), x: x + 130, top: y, size: 22, color: Palette.gray)
        }
        y += 34

        // Runners.
        label("Runners", x: x, top: y)
        let needed = max(config.actionMovers, 1)
        for i in 0..<max(needed, min(feat.movers, 8)) {
            let on = i < feat.movers
            let r = CGRect(x: (x + 130 + CGFloat(i) * 30) * scale, y: (h - y - 26) * scale, width: 22 * scale, height: 22 * scale)
            ctx.setFillColor(on ? Palette.hot : Palette.track)
            ctx.fillEllipse(in: r)
            if i == needed - 1 {
                ctx.setStrokeColor(Palette.white); ctx.setLineWidth(2 * scale)
                ctx.strokeEllipse(in: r.insetBy(dx: -3 * scale, dy: -3 * scale))
            }
        }
        let runnersHot = why?.runnersHot ?? (feat.movers >= config.actionMovers)
        let w3 = text("\(feat.movers) running", x: x + 510, top: y, size: 22, color: runnersHot ? Palette.hot : Palette.white, bold: true)
        text(String(format: " of %d people (trigger: %d)   fastest %.1f body h/s (running ≥ %.1f)",
                    feat.people, config.actionMovers, feat.maxPersonSpeed, config.runnerSpeed),
             x: x + 510 + w3, top: y, size: 22, color: Palette.gray)
        y += 34

        // Timers.
        if let why {
            if playing {
                label("Calm", x: x, top: y)
                let calmFor = why.calmFor ?? 0
                gauge(x: x + 130, top: y + 4, width: 360, value: calmFor / config.settleHold, color: Palette.calm, marks: [])
                let w = text(String(format: "%.1f / %.1f s", calmFor, config.settleHold), x: x + 510, top: y, size: 22,
                             color: why.calm ? Palette.calm : Palette.gray, bold: true)
                var rest = String(format: "   play so far %.1f s (min wide %.0f s)", why.playFor ?? 0, config.minWideDuration)
                if let left = why.vetoLeft { rest += String(format: "   false-alarm check: %.1f s left", left) }
                text(rest, x: x + 510 + w, top: y, size: 22, color: Palette.gray)
            } else {
                label("Trigger", x: x, top: y)
                let hotFor = why.hotFor ?? 0
                gauge(x: x + 130, top: y + 4, width: 360, value: hotFor / max(config.triggerHold, 0.01), color: Palette.hot, marks: [])
                let w = text(String(format: "%.1f / %.1f s", hotFor, config.triggerHold), x: x + 510, top: y, size: 22,
                             color: (why.motionHot || why.runnersHot) ? Palette.hot : Palette.gray, bold: true)
                let source = why.runnersHot ? "runners" : (why.motionHot ? "motion" : (why.hotFor != nil ? "brief dropout, still counting" : "nothing yet"))
                text("   signal: \(source)", x: x + 510 + w, top: y, size: 22, color: Palette.gray)
            }
        }
        y += 36

        // Who is who.
        label("Players", x: x, top: y)
        if let scene = feat.scene {
            let need = RoleClassifier.samplesNeeded
            if scene.plateSamples < need || scene.moundSamples < need {
                text("learning where home plate (\(min(scene.plateSamples, need))/\(need)) and the mound (\(min(scene.moundSamples, need))/\(need)) are, from still frames between plays",
                     x: x + 130, top: y, size: 20, color: Palette.gray)
            } else {
                var cx = x + 130
                let present: [(PlayerRole, Bool, Double?)] = [(.pitcher, scene.pitcher, scene.pitcherSpeed), (.catcher, scene.catcher, nil),
                                                              (.umpire, scene.umpire, nil), (.batter, scene.batter, scene.batterSpeed)]
                for (role, here, speed) in present {
                    var s = (here ? "✓ " : "– ") + role.label.lowercased()
                    let running = here && (speed ?? 0) >= config.runnerSpeed
                    if running, let speed { s += String(format: " RUNNING %.1f", speed) }
                    cx += text(s + "    ", x: cx, top: y, size: 22,
                               color: here ? Self.roleColor(role, running: false) : Palette.dim, bold: running)
                }
            }
        } else {
            text("off (identifyRoles), or not in this analysis", x: x + 130, top: y, size: 20, color: Palette.gray)
        }
        y += 34

        // What is holding things back / ignored frames.
        if let why, why.ignored {
            text(String(format: "IGNORING THIS FRAME: %.0f%% of the picture changed at once (camera shake or exposure jump)",
                        feat.wideActiveFraction * 100),
                 x: x, top: y, size: 22, color: Palette.yellow, bold: true)
        } else if let blocker = why?.blocker {
            text("SWITCH DUE BUT HELD BACK: \(blocker)", x: x, top: y, size: 22, color: Palette.red, bold: true)
        } else if let context = why?.context {
            // What the player roles mean for the director right now.
            let color = why?.batterRunningFor != nil ? Palette.hot : (why?.pitchLikely == true ? Palette.green : Palette.gray)
            text("Game: " + context, x: x, top: y, size: 20, color: color, bold: why?.batterRunningFor != nil)
        } else if let shift = feat.brightnessShift, abs(shift) > 0.02 {
            text(String(format: "Brightness changed %+.0f%% (exposure/clouds), compensated", shift * 100), x: x, top: y, size: 20, color: Palette.gray)
        }
    }

    /// Bottom strip: ±10 s of shots, cuts, vetoes and the play/calm signals.
    private func drawTimeline(_ f: OverlayFrame) {
        let w = size.width / scale, h = size.height / scale
        let m = Layout.margin
        let top = h - m - Layout.timelineHeight
        panel(x: m, top: top, width: w - 2 * m, height: Layout.timelineHeight)
        let left = m + 70, right = w - m - 70
        let t0 = f.t - Layout.window, t1 = f.t + Layout.window
        func xOf(_ t: Double) -> CGFloat { left + CGFloat((t - t0) / (t1 - t0)) * (right - left) }

        text("−10 s", x: m + 10, top: top + 12, size: 18, color: Palette.gray)
        text("+10 s", x: right + 10, top: top + 12, size: 18, color: Palette.gray)

        // Shots.
        let barTop = top + 10, barH: CGFloat = 30
        for shot in timeline.shots where shot.end > t0 && shot.start < t1 {
            let x0 = xOf(max(shot.start, t0)), x1 = xOf(min(shot.end, t1))
            fill(CGRect(x: x0 * scale, y: (h - barTop - barH) * scale, width: max(1, x1 - x0) * scale, height: barH * scale),
                 Self.color(shot.camera).copy(alpha: 0.85) ?? Self.color(shot.camera))
            let name = shot.camera == .wide ? "WIDE" : "ZOOM"
            if x1 - x0 > measure(name, 18, bold: true) + 12 {
                text(name, x: x0 + 6, top: barTop + 5, size: 18, color: CGColor(red: 0, green: 0, blue: 0, alpha: 1), bold: true)
            }
        }

        // Signals: play trigger (orange) and calm (blue), one sliver per analysed frame.
        let sigTop = barTop + barH + 6
        let lines = timeline.analysis
        var i = firstIndex(atOrAfter: t0, in: lines)
        while i < lines.count, lines[i].t <= t1 {
            let line = lines[i]
            let next = i + 1 < lines.count ? lines[i + 1].t : line.t + 0.1
            let x0 = xOf(line.t), x1 = xOf(min(next, line.t + 0.3))
            let width = max(1, x1 - x0) * scale
            let hot = line.why.map { $0.motionHot || $0.runnersHot } ?? false
            let calm = line.why?.calm ?? false
            if hot { fill(CGRect(x: x0 * scale, y: (h - sigTop - 8) * scale, width: width, height: 8 * scale), Palette.hot) }
            if calm { fill(CGRect(x: x0 * scale, y: (h - sigTop - 18) * scale, width: width, height: 8 * scale), Palette.calm) }
            if line.why?.ignored == true { fill(CGRect(x: x0 * scale, y: (h - sigTop - 18) * scale, width: width, height: 18 * scale), Palette.yellow) }
            i += 1
        }
        text("play signal", x: right + 8, top: sigTop - 4, size: 13, color: Palette.hot)
        text("calm", x: right + 8, top: sigTop + 8, size: 13, color: Palette.calm)

        // Cuts and vetoes.
        for c in timeline.cuts where c >= t0 && c <= t1 {
            fill(CGRect(x: (xOf(c) - 1.5) * scale, y: (h - top - Layout.timelineHeight + 6) * scale, width: 3 * scale,
                        height: (Layout.timelineHeight - 12) * scale), Palette.white)
        }
        for v in timeline.vetoes where v >= t0 && v <= t1 {
            text("✕", x: xOf(v) - 9, top: barTop + 2, size: 24, color: Palette.red, bold: true)
        }

        // Now.
        let nx = xOf(f.t)
        fill(CGRect(x: (nx - 2) * scale, y: (h - top - Layout.timelineHeight) * scale, width: 4 * scale,
                    height: Layout.timelineHeight * scale), Palette.green)
        text("NOW", x: nx + 6, top: top + Layout.timelineHeight - 22, size: 14, color: Palette.green, bold: true)
    }

    /// Centre: big flash right after a cut or a vetoed false alarm.
    private func drawFlash(_ f: OverlayFrame) {
        let w = size.width / scale
        var title: String?, sub: String?, color = Palette.white
        if let cut = f.recentCut, cut.age < 1.0 {
            title = "✂  CUT TO \(cut.camera == .wide ? "WIDE" : "ZOOM")"
            sub = f.headline
            color = Self.color(cut.camera)
        } else if let veto = f.recentVeto, veto.age < 2.5 {
            title = "✕  FALSE ALARM IGNORED"
            sub = String(format: "%@ died out within %.1f s (throw back, pickoff, coach…), so it stayed on %@",
                         vetoedWhat(veto.event.reason), config.vetoWindow, config.restingCamera.label)
            color = Palette.red
        }
        guard let title, let sub else { return }
        let width = max(measure(title, 60, bold: true), measure(sub, 26)) + 60
        let top: CGFloat = 230
        panel(x: (w - width) / 2, top: top, width: width, height: 130)
        ctx.setStrokeColor(color); ctx.setLineWidth(4 * scale)
        ctx.addPath(roundedRect(x: (w - width) / 2, top: top, width: width, height: 130, radius: 14)); ctx.strokePath()
        text(title, x: (w - measure(title, 60, bold: true)) / 2, top: top + 14, size: 60, color: color, bold: true)
        text(sub, x: (w - measure(sub, 26)) / 2, top: top + 88, size: 26, color: Palette.white)
    }

    // MARK: Drawing helpers (all sizes in 1080p units, `top` measured from the top edge)

    /// A small label with a background, its bottom-left corner just above `top` (pixels, bottom-left origin).
    private func tag(_ s: String, x: CGFloat, top: CGFloat, size: CGFloat, fg: CGColor, bg: CGColor) {
        let line = ctLine(s, size, bold: true, color: fg)
        var ascent: CGFloat = 0, descent: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, nil))
        let pad = 5 * scale
        let box = CGRect(x: x, y: top, width: width + 2 * pad, height: ascent + descent + 2 * pad)
        fill(box, bg)
        ctx.textPosition = CGPoint(x: x + pad, y: top + pad + descent)
        CTLineDraw(line, ctx)
    }

    /// Text at a pixel position (bottom-left origin baseline area), optionally right-aligned on `x`.
    private func textAt(_ s: String, x: CGFloat, rightAligned: Bool, y: CGFloat, size: CGFloat, color: CGColor) {
        let line = ctLine(s, size, bold: false, color: color)
        var descent: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(line, nil, &descent, nil))
        ctx.textPosition = CGPoint(x: rightAligned ? x - width : x, y: y + descent)
        CTLineDraw(line, ctx)
    }

    private func label(_ s: String, x: CGFloat, top: CGFloat) {
        text(s, x: x, top: top, size: 22, color: Palette.white, bold: true)
    }

    private func gauge(x: CGFloat, top: CGFloat, width: CGFloat, value: Double, color: CGColor, marks: [(Double, CGColor)]) {
        let h = size.height / scale
        let height: CGFloat = 18
        let base = CGRect(x: x * scale, y: (h - top - height) * scale, width: width * scale, height: height * scale)
        fill(base, Palette.track)
        let v = CGFloat(min(1, max(0, value)))
        fill(CGRect(x: base.minX, y: base.minY, width: base.width * v, height: base.height), color)
        for (pos, markColor) in marks {
            let mx = base.minX + base.width * CGFloat(min(1, max(0, pos)))
            fill(CGRect(x: mx - 1.5 * scale, y: base.minY - 4 * scale, width: 3 * scale, height: base.height + 8 * scale), markColor)
        }
    }

    private func panel(x: CGFloat, top: CGFloat, width: CGFloat, height: CGFloat) {
        fill(roundedRect(x: x, top: top, width: width, height: height, radius: 12), Palette.panel)
    }

    private func roundedRect(x: CGFloat, top: CGFloat, width: CGFloat, height: CGFloat, radius: CGFloat) -> CGPath {
        let h = size.height / scale
        let r = CGRect(x: x * scale, y: (h - top - height) * scale, width: width * scale, height: height * scale)
        return CGPath(roundedRect: r, cornerWidth: radius * scale, cornerHeight: radius * scale, transform: nil)
    }

    private func fill(_ path: CGPath, _ color: CGColor) {
        ctx.setFillColor(color); ctx.addPath(path); ctx.fillPath()
    }

    private func fill(_ rect: CGRect, _ color: CGColor) {
        ctx.setFillColor(color); ctx.fill(rect)
    }

    private func font(_ size: CGFloat, bold: Bool) -> CTFont {
        let key = "\(size)-\(bold)"
        if let f = fonts[key] { return f }
        let f = CTFontCreateWithName((bold ? "HelveticaNeue-Bold" : "HelveticaNeue") as CFString, size * scale, nil)
        fonts[key] = f
        return f
    }

    private func ctLine(_ s: String, _ size: CGFloat, bold: Bool, color: CGColor) -> CTLine {
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font(size, bold: bold),
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
        ]
        return CTLineCreateWithAttributedString(NSAttributedString(string: s, attributes: attrs) as CFAttributedString)
    }

    /// Width in 1080p units.
    private func measure(_ s: String, _ size: CGFloat, bold: Bool = false) -> CGFloat {
        CGFloat(CTLineGetTypographicBounds(ctLine(s, size, bold: bold, color: Palette.white), nil, nil, nil)) / scale
    }

    /// Draws one line of text; returns its width in 1080p units.
    @discardableResult
    private func text(_ s: String, x: CGFloat, top: CGFloat, size: CGFloat, color: CGColor, bold: Bool = false) -> CGFloat {
        let line = ctLine(s, size, bold: bold, color: color)
        var ascent: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, nil, nil))
        let h = self.size.height
        ctx.textPosition = CGPoint(x: x * scale, y: h - top * scale - ascent)
        CTLineDraw(line, ctx)
        return width / scale
    }

    private func firstIndex(atOrAfter t: Double, in lines: [AnalysisLine]) -> Int {
        var lo = 0, hi = lines.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if lines[mid].t < t { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }
}
