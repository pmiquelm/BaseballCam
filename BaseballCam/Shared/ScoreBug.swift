import CoreGraphics
import CoreImage
import CoreText
import CoreVideo
import Foundation

/// The live game situation sent by PitchTracker (its `buildLiveState` in js/game.js), through the
/// sheet script's `liveState` action. Everything is ready to draw: no baseball rules here.
/// Every field is optional, so a newer or older PitchTracker never breaks decoding.
///
/// A Live BP session (`mode` "bp") sends only `team`, the count, `inPlay`, the pitcher and the batter
/// (their line is for this session): no score, inning, outs or runners.
struct ScoreBugState: Codable, Equatable {
    struct Team: Codable, Equatable {
        var name: String?
        var short: String?
        var runs: Int?
    }
    struct Pitcher: Codable, Equatable {
        var name: String?
        var pitches: Int?
    }
    struct Batter: Codable, Equatable {
        var name: String?
        var number: String?
        /// What they've done so far in the game, e.g. "0-1, Strikeout" or "1-2, K, 1B". Empty before
        /// their first plate appearance.
        var line: String?
    }

    var v: Int?
    /// "bp" for a Live BP session; nil for a game.
    var mode: String?
    var gameKey: String?
    var gameId: String?
    /// When the scorer tapped the change (their clock, ms since 1970).
    var changedAt: Double?
    /// The pitch that tap recorded (its row id in PitchTracker's Pitches tab); empty when the tap
    /// wasn't a pitch. The radar's speed of that pitch is sent to the sheet with it.
    var pitchId: String?
    /// When their phone sent it, and when the script got it (ms since 1970).
    var sentAt: Double?
    var receivedAt: Double?
    /// Live score turned off in PitchTracker: take the graphic down.
    var off: Bool?
    var away: Team?
    var home: Team?
    /// Live BP: the one team (no runs).
    var team: Team?
    var inning: Int?
    /// "top" or "bottom".
    var half: String?
    var outs: Int?
    var balls: Int?
    var strikes: Int?
    /// Runners on [first, second, third].
    var bases: [Bool]?
    var inPlay: Bool?
    var pitcher: Pitcher?
    var batter: Batter?

    /// The same situation without the delivery times, to tell a real change from a resend.
    var content: ScoreBugState {
        var c = self
        c.sentAt = nil
        c.receivedAt = nil
        return c
    }

    /// A Live BP session rather than a game.
    var isBp: Bool { mode == "bp" }

    /// One line for logs and the HUD, e.g. "TIG 0 – BC 1 · ▲3 · 1-2, 1 out", or "BP SKY · 1-2 · Kim".
    var summary: String {
        if isBp {
            var parts = ["BP \(team?.short ?? team?.name ?? "")".trimmingCharacters(in: .whitespaces)]
            parts.append("\(balls ?? 0)-\(strikes ?? 0)")
            if let name = batter?.name, !name.isEmpty { parts.append(name) }
            return parts.joined(separator: " · ")
        }
        var parts: [String] = []
        let a = "\(away?.short ?? "AWAY") \(away?.runs ?? 0)"
        if let home { parts.append("\(a) – \(home.short ?? "HOME") \(home.runs ?? 0)") } else { parts.append(a) }
        parts.append("\(half == "bottom" ? "▼" : "▲")\(inning ?? 1)")
        parts.append("\(balls ?? 0)-\(strikes ?? 0), \(outs ?? 0) out")
        return parts.joined(separator: " · ")
    }
}

/// The on-screen graphic: score, inning, count, outs and runners, with the pitcher and batter
/// underneath, and the pitch speed as its own yellow cell for a few seconds after each pitch.
/// Without a live score it's just the speed, in the same style. A Live BP session gets a smaller
/// version: "LIVE BP", the team and the count on top, the pitcher and batter underneath. Drawn top-left.
///
/// Opaque, square-cornered and on even pixel positions, so it can be written straight into a
/// YUV 4:2:0 frame (the stream's own copy, or a recording's copy) without blending.
/// CoreGraphics and CoreText only, so DirectorLab (macOS) can use it too.
enum ScoreBug {
    // Colours.
    private static let panel = rgb(0.07, 0.10, 0.15)
    private static let runsCell = rgb(0.13, 0.17, 0.25)
    private static let strip = rgb(0.04, 0.06, 0.10)
    private static let divider = rgb(0.02, 0.03, 0.05)
    private static let white = rgb(1, 1, 1)
    private static let muted = rgb(0.68, 0.73, 0.80)
    private static let yellow = rgb(0.96, 0.72, 0.12)
    private static let ink = rgb(0.07, 0.07, 0.07)
    private static let emptyBase = rgb(0.38, 0.43, 0.52)

    /// The graphic as a CoreImage image for a frame `frameHeight` pixels tall, or nil if there's
    /// nothing to show.
    static func image(state: ScoreBugState?, speed: String?, frameHeight: Int) -> CIImage? {
        cgImage(state: state, speed: speed, frameHeight: frameHeight).map { CIImage(cgImage: $0) }
    }

    /// Draws the graphic into the top-left corner of `pixelBuffer`, touching only its own rectangle.
    /// The buffer must be one the caller owns, never a camera's capture buffer.
    static func draw(_ image: CIImage, into pixelBuffer: CVPixelBuffer, context: CIContext) {
        let height = CGFloat(CVPixelBufferGetHeight(pixelBuffer))
        let margin = even(height * 0.035)
        // CoreImage's origin is the bottom-left corner.
        let y = even(height - margin - image.extent.height)
        guard y >= 0 else { return }
        let destination = CIRenderDestination(pixelBuffer: pixelBuffer)
        _ = try? context.startTask(toRender: image, from: image.extent, to: destination, at: CGPoint(x: margin, y: y))
            .waitUntilCompleted()
    }

    static func cgImage(state: ScoreBugState?, speed: String?, frameHeight: Int) -> CGImage? {
        let s = max(0.3, CGFloat(frameHeight) / 1080)
        if let state { return state.isBp ? bpBoard(state, speed: speed, s: s) : scoreboard(state, speed: speed, s: s) }
        if let speed { return speedOnly(speed, s: s) }
        return nil
    }

    // MARK: - Layouts

    private static func speedOnly(_ speed: String, s: CGFloat) -> CGImage? {
        let label = Line("PITCH", size: 17 * s, bold: true, color: ink)
        let value = Line(speed, size: 32 * s, bold: true, color: ink)
        let pad = 16 * s, gap = 12 * s
        let width = even(pad + label.width + gap + value.width + pad)
        let height = even(58 * s)
        return render(width: width, height: height) { ctx in
            fill(ctx, CGRect(x: 0, y: 0, width: width, height: height), yellow)
            label.draw(ctx, x: pad, centeredIn: 0, height: height)
            value.draw(ctx, x: pad + label.width + gap, centeredIn: 0, height: height)
        }
    }

    private static func scoreboard(_ st: ScoreBugState, speed: String?, s: CGFloat) -> CGImage? {
        let row = 46 * s
        let mainHeight = row * 2

        // Teams and runs.
        let teams = [st.away, st.home].compactMap { $0 }
        let battingRow = st.half == "bottom" ? 1 : 0
        let names = teams.map { Line(shortName($0), size: 27 * s, bold: true, color: white, maxWidth: 150 * s) }
        let runs = teams.map { Line("\($0.runs ?? 0)", size: 30 * s, bold: true, color: white) }
        let stripe = 6 * s, padL = 12 * s, gap = 14 * s
        let runsWidth = max(50 * s, (runs.map(\.width).max() ?? 0) + 18 * s)
        let nameWidth = max(56 * s, names.map(\.width).max() ?? 0)
        let teamsWidth = stripe + padL + nameWidth + gap + runsWidth

        // Bases and outs, then inning and count.
        let diamondWidth = 86 * s
        let inning = Line("\(st.half == "bottom" ? "▼" : "▲")\(st.inning ?? 1)", size: 24 * s, bold: true, color: white)
        let count = Line("\(st.balls ?? 0)-\(st.strikes ?? 0)", size: 30 * s, bold: true, color: white)
        let infoWidth = max(58 * s, inning.width, count.width) + 24 * s

        // Pitch speed, while it's up.
        let speedLabel = speed.map { _ in Line("PITCH", size: 15 * s, bold: true, color: ink) }
        let speedValue = speed.map { Line($0, size: 29 * s, bold: true, color: ink) }
        let speedWidth = speedValue.map { max($0.width, speedLabel?.width ?? 0) + 32 * s } ?? 0

        let mainWidth = teamsWidth + diamondWidth + infoWidth + speedWidth

        // Pitcher and batter underneath.
        let stripRows = Self.stripRows(st, mainWidth: mainWidth, s: s)
        let stripRowHeight = Self.stripRowHeight * s
        let stripWidth = Self.stripWidth(stripRows, s: s)

        let width = even(max(mainWidth, stripWidth))
        let height = even(mainHeight + CGFloat(stripRows.count) * stripRowHeight)

        return render(width: width, height: height) { ctx in
            fill(ctx, CGRect(x: 0, y: 0, width: width, height: mainHeight), panel)

            // Team rows: a yellow edge on the team batting.
            for (i, name) in names.enumerated() {
                let y = CGFloat(i) * row
                if i == battingRow { fill(ctx, CGRect(x: 0, y: y, width: stripe, height: row), yellow) }
                name.draw(ctx, x: stripe + padL, centeredIn: y, height: row)
                let cell = CGRect(x: teamsWidth - runsWidth, y: y, width: runsWidth, height: row)
                fill(ctx, cell, runsCell)
                runs[i].draw(ctx, x: cell.midX - runs[i].width / 2, centeredIn: y, height: row)
            }
            if names.count > 1 { fill(ctx, CGRect(x: 0, y: row - s, width: teamsWidth, height: 2 * s), divider) }

            // Runners: second at the top, third left, first right. Outs: two dots below.
            let cx = teamsWidth + diamondWidth / 2, cy = 34 * s
            let spread = 17 * s, half = 11 * s
            let bases = st.bases ?? []
            for (i, center) in [CGPoint(x: cx + spread, y: cy), CGPoint(x: cx, y: cy - spread), CGPoint(x: cx - spread, y: cy)].enumerated() {
                diamond(ctx, center: center, half: half, filled: i < bases.count && bases[i], lineWidth: 2.5 * s)
            }
            let outs = st.outs ?? 0
            for i in 0..<2 {
                let r = 6 * s
                let center = CGPoint(x: cx + (i == 0 ? -10 : 10) * s, y: 74 * s)
                let dot = CGRect(x: center.x - r, y: center.y - r, width: 2 * r, height: 2 * r)
                if i < outs {
                    ctx.setFillColor(yellow); ctx.fillEllipse(in: dot)
                } else {
                    ctx.setStrokeColor(emptyBase); ctx.setLineWidth(2 * s); ctx.strokeEllipse(in: dot.insetBy(dx: s, dy: s))
                }
            }

            // Inning above the count.
            let infoX = teamsWidth + diamondWidth
            fill(ctx, CGRect(x: infoX, y: 8 * s, width: 2 * s, height: mainHeight - 16 * s), runsCell)
            inning.draw(ctx, x: infoX + (infoWidth - inning.width) / 2, centeredIn: 0, height: row)
            count.draw(ctx, x: infoX + (infoWidth - count.width) / 2, centeredIn: row - 4 * s, height: row)

            if let speedValue, let speedLabel {
                let x = infoX + infoWidth
                fill(ctx, CGRect(x: x, y: 0, width: speedWidth, height: mainHeight), yellow)
                speedLabel.draw(ctx, x: x + 16 * s, centeredIn: 8 * s, height: 26 * s)
                speedValue.draw(ctx, x: x + 16 * s, centeredIn: 34 * s, height: 50 * s)
            }

            drawStrip(ctx, stripRows, top: mainHeight, width: width, height: height - mainHeight, s: s)
        }
    }

    /// Live BP: "LIVE BP" and the team on a yellow-edged row with the count beside it (and the pitch speed
    /// while it's up), then the pitcher and batter rows as in a game.
    private static func bpBoard(_ st: ScoreBugState, speed: String?, s: CGFloat) -> CGImage? {
        let mainHeight = 56 * s
        let stripe = 6 * s, padL = 12 * s, gap = 12 * s
        let label = Line("LIVE BP", size: 20 * s, bold: true, color: yellow)
        let teamName = st.team.map(shortName) ?? ""
        let team = teamName.isEmpty ? nil : Line(teamName, size: 27 * s, bold: true, color: white, maxWidth: 150 * s)
        let teamWidth: CGFloat = team.map { gap + $0.width } ?? 0
        let titleWidth: CGFloat = stripe + padL + label.width + teamWidth + 18 * s
        let count = Line("\(st.balls ?? 0)-\(st.strikes ?? 0)", size: 30 * s, bold: true, color: white)
        let countWidth = max(70 * s, count.width + 28 * s)
        let speedLabel = speed.map { _ in Line("PITCH", size: 15 * s, bold: true, color: ink) }
        let speedValue = speed.map { Line($0, size: 29 * s, bold: true, color: ink) }
        let speedLabelWidth: CGFloat = speedLabel?.width ?? 0
        let speedValueWidth: CGFloat = speedValue?.width ?? 0
        let speedWidth: CGFloat = speedValue == nil ? 0 : 42 * s + speedLabelWidth + speedValueWidth
        let mainWidth = titleWidth + countWidth + speedWidth

        let stripRows = Self.stripRows(st, mainWidth: mainWidth, s: s)
        let width = even(max(mainWidth, Self.stripWidth(stripRows, s: s)))
        let height = even(mainHeight + CGFloat(stripRows.count) * Self.stripRowHeight * s)

        return render(width: width, height: height) { ctx in
            fill(ctx, CGRect(x: 0, y: 0, width: width, height: mainHeight), panel)
            fill(ctx, CGRect(x: 0, y: 0, width: stripe, height: mainHeight), yellow)
            label.draw(ctx, x: stripe + padL, centeredIn: 0, height: mainHeight)
            team?.draw(ctx, x: stripe + padL + label.width + gap, centeredIn: 0, height: mainHeight)
            // The count (and speed) sit at the right edge, also when the rows below are wider.
            let countX = width - speedWidth - countWidth
            fill(ctx, CGRect(x: countX, y: 0, width: countWidth, height: mainHeight), runsCell)
            count.draw(ctx, x: countX + (countWidth - count.width) / 2, centeredIn: 0, height: mainHeight)
            if let speedValue, let speedLabel {
                let x = width - speedWidth
                fill(ctx, CGRect(x: x, y: 0, width: speedWidth, height: mainHeight), yellow)
                speedLabel.draw(ctx, x: x + 16 * s, centeredIn: 0, height: mainHeight)
                speedValue.draw(ctx, x: x + 16 * s + speedLabel.width + 10 * s, centeredIn: 0, height: mainHeight)
            }
            drawStrip(ctx, stripRows, top: mainHeight, width: width, height: height - mainHeight, s: s)
        }
    }

    // MARK: - Pitcher and batter rows

    private struct StripRow { let label: Line; let main: Line; let extra: Line? }
    private static let stripRowHeight: CGFloat = 38
    private static let stripPad: CGFloat = 12, stripLabelWidth: CGFloat = 44, stripGap: CGFloat = 14

    /// The pitcher and batter, at most `stripMax` wide (a quarter of a 16:9 frame): long names are cut
    /// first, then the batter's line gets what's left.
    private static func stripRows(_ st: ScoreBugState, mainWidth: CGFloat, s: CGFloat) -> [StripRow] {
        var rows: [StripRow] = []
        let stripLabelSize = 18 * s, stripSize = 23 * s
        let pad = stripPad * s, labelWidth = stripLabelWidth * s, gap = stripGap * s
        let stripMax = max(mainWidth, 480 * s), nameMax = 240 * s
        let roomAfter = { (main: Line) in max(120 * s, stripMax - pad - labelWidth - main.width - gap - pad) }
        let pitcherName = st.pitcher?.name ?? ""
        let pitches = st.pitcher?.pitches ?? 0
        if !pitcherName.isEmpty || pitches > 0 {
            rows.append(StripRow(
                label: Line("P", size: stripLabelSize, bold: true, color: muted),
                main: Line(pitcherName.isEmpty ? "Pitcher" : pitcherName, size: stripSize, bold: true, color: white, maxWidth: nameMax),
                extra: Line("\(pitches) P", size: stripSize, bold: false, color: muted)))
        }
        let batterName = st.batter?.name ?? ""
        if !batterName.isEmpty {
            let number = st.batter?.number ?? ""
            let line = st.batter?.line ?? ""
            let main = Line(number.isEmpty ? batterName : "#\(number) \(batterName)", size: stripSize, bold: true, color: white, maxWidth: nameMax)
            rows.append(StripRow(
                label: Line("AB", size: stripLabelSize, bold: true, color: muted),
                main: main,
                extra: line.isEmpty ? nil : Line(line, size: stripSize, bold: false, color: yellow, maxWidth: roomAfter(main))))
        }
        return rows
    }

    private static func stripWidth(_ rows: [StripRow], s: CGFloat) -> CGFloat {
        let fixed: CGFloat = (2 * stripPad + stripLabelWidth) * s
        return rows.map { (r: StripRow) -> CGFloat in
            let extra: CGFloat = r.extra.map { stripGap * s + $0.width } ?? 0
            return fixed + r.main.width + extra
        }.max() ?? 0
    }

    private static func drawStrip(_ ctx: CGContext, _ rows: [StripRow], top: CGFloat, width: CGFloat, height: CGFloat, s: CGFloat) {
        fill(ctx, CGRect(x: 0, y: top, width: width, height: height), strip)
        let rowHeight = stripRowHeight * s
        for (i, r) in rows.enumerated() {
            let y = top + CGFloat(i) * rowHeight
            r.label.draw(ctx, x: stripPad * s, centeredIn: y, height: rowHeight)
            r.main.draw(ctx, x: stripPad * s + stripLabelWidth * s, centeredIn: y, height: rowHeight)
            r.extra?.draw(ctx, x: stripPad * s + stripLabelWidth * s + r.main.width + stripGap * s, centeredIn: y, height: rowHeight)
        }
    }

    private static func shortName(_ team: ScoreBugState.Team) -> String {
        if let short = team.short, !short.isEmpty { return short }
        return String((team.name ?? "").prefix(4)).uppercased()
    }

    // MARK: - Drawing helpers

    /// A bitmap with the origin at the top-left (y grows downwards), like the layout above.
    private static func render(width: CGFloat, height: CGFloat, _ body: (CGContext) -> Void) -> CGImage? {
        guard width > 0, height > 0,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: Int(width), height: Int(height), bitsPerComponent: 8, bytesPerRow: 0,
                                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.translateBy(x: 0, y: height)
        ctx.scaleBy(x: 1, y: -1)
        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        ctx.setShouldAntialias(true)
        ctx.setAllowsFontSmoothing(true)
        body(ctx)
        return ctx.makeImage()
    }

    private static func fill(_ ctx: CGContext, _ rect: CGRect, _ color: CGColor) {
        ctx.setFillColor(color)
        ctx.fill(rect)
    }

    private static func diamond(_ ctx: CGContext, center c: CGPoint, half h: CGFloat, filled: Bool, lineWidth: CGFloat) {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: c.x, y: c.y - h))
        path.addLine(to: CGPoint(x: c.x + h, y: c.y))
        path.addLine(to: CGPoint(x: c.x, y: c.y + h))
        path.addLine(to: CGPoint(x: c.x - h, y: c.y))
        path.closeSubpath()
        ctx.addPath(path)
        if filled {
            ctx.setFillColor(yellow)
            ctx.fillPath()
        } else {
            ctx.setStrokeColor(emptyBase)
            ctx.setLineWidth(lineWidth)
            ctx.strokePath()
        }
    }

    private static func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> CGColor {
        CGColor(srgbRed: r, green: g, blue: b, alpha: 1)
    }

    /// Rounded up to an even number of pixels (4:2:0 chroma covers 2×2 pixels).
    private static func even(_ v: CGFloat) -> CGFloat {
        (v / 2).rounded(.up) * 2
    }

    /// One line of text, measured, optionally cut short with "…".
    private struct Line {
        let line: CTLine
        let width: CGFloat
        let ascent: CGFloat
        let descent: CGFloat

        init(_ text: String, size: CGFloat, bold: Bool, color: CGColor, maxWidth: CGFloat? = nil) {
            let font = CTFontCreateUIFontForLanguage(bold ? .emphasizedSystem : .system, size, nil)
                ?? CTFontCreateWithName((bold ? "Helvetica-Bold" : "Helvetica") as CFString, size, nil)
            let attributes: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
            ]
            var line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
            if let maxWidth, CTLineGetTypographicBounds(line, nil, nil, nil) > Double(maxWidth) {
                let token = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: attributes))
                if let cut = CTLineCreateTruncatedLine(line, Double(maxWidth), .end, token) { line = cut }
            }
            var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
            width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading)).rounded(.up)
            self.line = line
            self.ascent = ascent
            self.descent = descent
        }

        /// Draws the line vertically centred in the band from `top` to `top + height`.
        func draw(_ ctx: CGContext, x: CGFloat, centeredIn top: CGFloat, height: CGFloat) {
            ctx.textPosition = CGPoint(x: x, y: top + (height + ascent - descent) / 2)
            CTLineDraw(line, ctx)
        }
    }
}
