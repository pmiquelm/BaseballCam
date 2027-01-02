// DirectorLab: test and tune BaseballCam's auto director on a Mac, using video files
// instead of a live game. It runs the *same* FrameAnalyzer + DirectorEngine code as the app.
//
//   Tools/directorlab analyze <video | app recording folder> [--render] [options]
//   Tools/directorlab retune  <app recording folder | analysis.jsonl> [--set key=value ...] [--render]
//   Tools/directorlab config  > director.json
//
// Run `Tools/directorlab help` for all options.

import AVFoundation
import Foundation

let usage = """
DirectorLab: replay video through BaseballCam's auto director.

USAGE
  directorlab pitchscan <video | stream window> --analysis <analysis.jsonl> | --regions <found.json> [--out <dir>] [--pose-rate N] [--start s] [--duration s]
      Every frame at full rate: mound and plate motion, the pitcher's pose, and ball candidates
      between them. Writes pitchscan.jsonl for Tools/Bench/pitches.py. --debug-frame <sec> writes
      the corridor and its difference image at that time instead.
      --wide also follows the camera when it moves (saved files), reads the bodies at the plate, 30 poses
      a second, and finds the ball against each pixel's own noise (Tools/Bench/ideas.py).
  directorlab people <video> --out <file.jsonl> [--every <sec>] [--soften <pixels at 1920>]
  directorlab places <video> --places x,feet,height[;...] --out <dir>
      Two passes for finding the pitcher without the director's roles (Tools/Bench/mound.py).
  directorlab analyze <video.mov | recording-folder | YouTube link> [options]
      Runs Vision + the director over the video (10 analysed frames/s, like the app).
      Writes switches.json, analysis.jsonl and summary.txt.
      Input can be any video shot from behind home plate (one wide camera), or a
      recording folder from the app (wide.mov + tele.mov are picked up automatically).
      A YouTube link (put it in quotes) is downloaded once with yt-dlp, at up to 1080p,
      into ~/Movies/DirectorLab/, and the results go to ~/Movies/DirectorLab/<id>-lab/.
      Use a single-camera video: not a stream the app already switched between cameras.
      If YouTube says "confirm you're not a bot", add --cookies-from-browser safari
      (or chrome, firefox) to use the sign-in from that browser.
      A stream window (a direct link ending in #t=<from>,<to>, from Tools/Bench/bench.py media)
      is read straight from YouTube at playback speed through ffmpeg; nothing is saved.

  directorlab score <run-folder | switches.json> --truth <Tools/Bench/truth/clip.json> [--json <out.json>]
      Compares the director's cuts with a clip's ground truth: plays caught and missed, false
      cuts to wide, how late each cut was and how soon it went back. See Tools/Bench/README.md.

  directorlab speedtest <video> [--detector lite|full] [--duration s] [--live] [--out <file.json>]
      The app's speed test (Settings > Speed test) on this Mac: detects the pitches of a video as in a live game, with
      V4 Lite or V4 Full, and times it. On a labelled clip it also gives the score. Run it from the repo.
      --live plays the video at normal speed and counts what's done in time, like the test while filming.
      --pitcher x,feet,height  says where the pitcher is instead of asking the analysis (fractions of the frame)
      --readings <folder>  keeps what was read from the picture there and uses it the next time, to try other rules in
          seconds: the calls are the same, the times mean nothing
      See docs/SpeedTest.md.

  directorlab calls <folder> [--detector lite|full] [--clip <name>]
      The same detector on readings saved by Tools/Bench/live.py, to check that it makes the lab's calls (see CallsLab.swift).

  directorlab plays <bench run's folder> --calls <folder>[,<folder>] [--cut <0-1>] [--details] [--out <dir>]
      The director that decides once per pitch, live over the marked clips, scored next to today's director. Calls are the
      files swift_runs.py keeps for V5, one folder per reading of the clips. Run it from the repo (see PlaysLab.swift).

  directorlab retune <recording-folder | analysis.jsonl> [options]
      Re-runs only the director over saved features. Takes seconds, no video decoding.
      Use it to try different thresholds.

  directorlab export <recording-folder> [options]
      Renders the upload-quality edit of an app recording: wide.mov + tele.mov cut
      with the recording's own switches.json, at full resolution, with the original
      audio and no overlay. Writes <folder>/program-export.mov. Upload that to YouTube.
      Options: --switches <file>  (e.g. a retuned switches.json; default: the folder's)
               --codec hevc|h264  (default hevc)   --bitrate <Mbps>   --size 1920x1080
               --overlay          (debug view: wide camera + overlay)   --start / --duration

  directorlab detect <video | recording-folder> [options]
      The fast loop for people detection and roles: analyses sampled moments only and writes
      stills to look at (full frame with boxes/roles/pose, a zoomed plate crop, contact sheets),
      detect.json and a summary. Each sample gets the --warmup seconds before it (default 2) so
      the tracker and roles are warm, as in the app.
      Options: --times 612.4,640,10:41   (or --times-file times.txt, one per line, # comments)
               --every <sec>  with --start/--duration (default every 10 s)
               --crop x,y,w,h  plate crop, normalised, top-left (default: around the learned plate)
               --warmup <sec>  --save-frames (also save the raw frames as JPEG)

  directorlab config
      Prints the default director settings as JSON (edit it and pass it with --config).

OPTIONS
  --out <dir>             Output folder (default: <input>-lab next to the input)
  --start <sec>           Start at this time in the video
  --duration <sec>        Only process this many seconds
  --config <file.json>    Director settings (from `directorlab config`)
  --set key=value         Override one setting, repeatable, e.g. --set actionMotionRatio=3
  --tele <file>           The real zoom-camera video (same timeline as the wide one)
  --fake-tele x,y,w,h     Simulate the zoom camera by cropping the wide video. The rect is
                          normalised with a top-left origin. Default 0.375,0.3,0.25,0.25
                          (the middle quarter, slightly high: the mound seen from behind the plate).
                          analyze/detect: the analyser also gets this zoom picture, cut from the
                          video at full resolution (a 4K video gives it real extra detail)
  --tele-nominal x,y,w,h  analyze/detect: the analyser's starting guess of where the zoom picture sits
                          (default: the --fake-tele rect, or from session.json). Give a wrong one to
                          check it corrects itself (features.teleRegion in analysis.jsonl)
  --render                Also render program.mov, the debug view: always the wide camera (what the
                          director watches), the zoom shot as a rectangle, boxes around people,
                          and an overlay explaining every cut. Add --no-overlay for the switched video
  --video <file>          (retune) wide video to render from, if not in the recording folder
  --live-timing           Render cuts at detection time (a zero-delay stream) instead of
                          back-dated cuts (the recorded edit / delayed stream)
  --no-overlay            Render the switched video (wide/zoom cuts) without the debug overlay
  --no-radar              Don't show pitch speeds from radar.jsonl (shown by default when present)
"""

// MARK: - Argument parsing

struct Arguments {
    var command = ""
    var input: String?
    var options: [String: String] = [:]
    var sets: [String] = []
    var flags: Set<String> = []

    init(_ argv: [String]) throws {
        var args = Array(argv.dropFirst())
        guard !args.isEmpty else { return }
        command = args.removeFirst()
        let valued: Set<String> = ["--out", "--calls", "--model", "--cut", "--readings", "--analysis", "--rule", "--net", "--second", "--mix", "--given", "--detector", "--pitcher", "--clip", "--models", "--start", "--duration", "--config", "--tele", "--fake-tele", "--tele-nominal", "--video",
                                   "--switches", "--codec", "--bitrate", "--size", "--cookies-from-browser",
                                   "--times", "--times-file", "--every", "--crop", "--warmup", "--truth", "--json",
                                   "--analysis", "--pose-rate", "--pose-on", "--debug-frame", "--places", "--moves", "--regions", "--soften"]
        while !args.isEmpty {
            let a = args.removeFirst()
            if a == "--set" {
                guard !args.isEmpty else { throw LabError("--set needs key=value") }
                sets.append(args.removeFirst())
            } else if valued.contains(a) {
                guard !args.isEmpty else { throw LabError("\(a) needs a value") }
                options[a] = args.removeFirst()
            } else if a.hasPrefix("--") {
                flags.insert(a)
            } else if input == nil {
                input = a
            } else {
                throw LabError("Unexpected argument: \(a)")
            }
        }
    }

    func double(_ key: String) throws -> Double? {
        guard let v = options[key] else { return nil }
        guard let d = Double(v) else { throw LabError("\(key) expects a number") }
        return d
    }
}

// MARK: - Inputs

struct Inputs {
    var wide: VideoSequence?
    var tele: VideoSequence?
    var analysis: URL?
    var radar: URL?
    var base: URL
}

/// Which files make up each camera's recording: from switches.json, else the crash-safe segments.jsonl.
func loadVideoSegments(folder: URL) -> [CameraRole: [VideoSegment]] {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    if let data = try? Data(contentsOf: folder.appendingPathComponent("switches.json")),
       let doc = try? decoder.decode(SwitchDocument.self, from: data), let segments = doc.videoSegments {
        var out: [CameraRole: [VideoSegment]] = [:]
        for (key, list) in segments { if let role = CameraRole(rawValue: key) { out[role] = list } }
        return out
    }
    var out: [CameraRole: [VideoSegment]] = [:]
    for line in jsonlLines(folder.appendingPathComponent("segments.jsonl")) {
        guard let s = try? JSONDecoder().decode(VideoSegment.self, from: Data(line.utf8)) else { continue }
        if out[s.camera]?.contains(where: { $0.file == s.file }) != true { out[s.camera, default: []].append(s) }
    }
    return out.mapValues { $0.sorted { $0.start < $1.start } }
}

/// Lines of a JSONL log plus its "-continued" counterpart (written to the iPhone after the
/// external drive was unplugged mid-game, then moved back next to the original).
func jsonlLines(_ url: URL) -> [Substring] {
    let name = url.deletingPathExtension().lastPathComponent
    let base = name.hasSuffix("-continued") ? String(name.dropLast("-continued".count)) : name
    let dir = url.deletingLastPathComponent()
    var lines: [Substring] = []
    for candidate in ["\(base).jsonl", "\(base)-continued.jsonl"] {
        if let text = try? String(contentsOf: dir.appendingPathComponent(candidate), encoding: .utf8) {
            lines += text.split(separator: "\n")
        }
    }
    return lines
}

func loadRadar(_ inputs: Inputs, _ args: Arguments) -> [RadarReading] {
    guard !args.flags.contains("--no-radar"), let url = inputs.radar else { return [] }
    let all = jsonlLines(url).compactMap { try? JSONDecoder().decode(RadarReading.self, from: Data($0.utf8)) }
    // Only pitches, from when the app showed them (not the ball off the bat, a throw back or a glitch).
    let readings = all.filter(\.isPitch).map { r -> RadarReading in var r = r; r.t = r.shownAt ?? r.t; return r }
        .sorted { $0.t < $1.t }
    if all.count > readings.count { print("\(all.count - readings.count) radar readings weren't pitches (see \"role\" in radar.jsonl)") }
    // Speeds the app already drew into the video files aren't drawn again.
    let burned = readings.filter { $0.burnedIn == true }.count
    if burned > 0 { print("\(burned) pitch speeds are already in the video (\"Show speed in saved video\")") }
    let toDraw = readings.filter { $0.burnedIn != true }
    if !toDraw.isEmpty { print("Showing \(toDraw.count) pitch speeds from radar.jsonl") }
    return toDraw
}

func resolveInputs(_ path: String) throws -> Inputs {
    if StreamWindow.isStream(path) {  // a streamed clip (Tools/Bench/bench.py): read like a single video file
        let here = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        return Inputs(wide: singleFile(mediaURL(path)), tele: nil, analysis: nil, radar: nil,
                      base: here.appendingPathComponent("stream"))
    }
    let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
        throw LabError("Not found: \(url.path)")
    }
    if isDir.boolValue {
        func existing(_ name: String) -> URL? {
            let u = url.appendingPathComponent(name)
            return FileManager.default.fileExists(atPath: u.path) ? u : nil
        }
        let segments = loadVideoSegments(folder: url)
        func sequence(_ role: CameraRole) -> VideoSequence? {
            if let list = segments[role], !list.isEmpty {
                let refs = list.map { SegmentRef(url: url.appendingPathComponent($0.file), start: $0.start) }
                    .filter { FileManager.default.fileExists(atPath: $0.url.path) }
                if !refs.isEmpty {
                    if refs.count > 1 { print("\(role.label): \(refs.count) files (resolution changed during the game)") }
                    return refs
                }
            }
            return existing("\(role.rawValue).mov").map(singleFile)
        }
        return Inputs(wide: sequence(.wide), tele: sequence(.tele),
                      analysis: existing("analysis.jsonl") ?? existing("analysis-continued.jsonl"),
                      radar: existing("radar.jsonl") ?? existing("radar-continued.jsonl"), base: url)
    }
    if url.pathExtension == "jsonl" {
        return Inputs(wide: nil, tele: nil, analysis: url, radar: nil, base: url.deletingPathExtension())
    }
    return Inputs(wide: singleFile(url), tele: nil, analysis: nil, radar: nil, base: url.deletingPathExtension())
}

func loadConfig(_ args: Arguments) throws -> DirectorConfig {
    var config = DirectorConfig()
    if let path = args.options["--config"] {
        let data = try Data(contentsOf: URL(fileURLWithPath: (path as NSString).expandingTildeInPath))
        config = try JSONDecoder().decode(DirectorConfig.self, from: data)
    }
    guard !args.sets.isEmpty else { return config }
    var dict = try JSONSerialization.jsonObject(with: JSONEncoder().encode(config)) as! [String: Any]
    for item in args.sets {
        let parts = item.split(separator: "=", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { throw LabError("--set expects key=value, got \(item)") }
        guard dict[parts[0]] != nil else {
            throw LabError("Unknown setting \(parts[0]). Known: \(dict.keys.sorted().joined(separator: ", "))")
        }
        // Booleans must be JSON booleans: the tolerant decoder silently keeps the default for "false".
        if let b = ["true": true, "on": true, "false": false, "off": false][parts[1].lowercased()] { dict[parts[0]] = b }
        else if let i = Int(parts[1]) { dict[parts[0]] = i } else if let d = Double(parts[1]) { dict[parts[0]] = d } else { dict[parts[0]] = parts[1] }
    }
    return try JSONDecoder().decode(DirectorConfig.self, from: JSONSerialization.data(withJSONObject: dict))
}

/// The director settings an app recording was made with (session.json), else the defaults.
func sessionConfig(_ folder: URL) -> DirectorConfig {
    guard let data = try? Data(contentsOf: folder.appendingPathComponent("session.json")),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let director = json["director"],
          let directorData = try? JSONSerialization.data(withJSONObject: director),
          let config = try? JSONDecoder().decode(DirectorConfig.self, from: directorData) else { return DirectorConfig() }
    return config
}

func outputFolder(_ args: Arguments, inputs: Inputs) throws -> URL {
    let out = args.options["--out"].map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
        ?? inputs.base.deletingLastPathComponent().appendingPathComponent(inputs.base.lastPathComponent + "-lab")
    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    return out
}

// MARK: - Output

func write(_ result: ReplayResult, config: DirectorConfig, to folder: URL) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    encoder.dateEncodingStrategy = .iso8601
    try encoder.encode(result.document).write(to: folder.appendingPathComponent("switches.json"))
    try encoder.encode(result.vetoes).write(to: folder.appendingPathComponent("vetoes.json"))
    try encoder.encode(config).write(to: folder.appendingPathComponent("director.json"))

    let lineEncoder = JSONEncoder()
    lineEncoder.outputFormatting = [.sortedKeys]
    var jsonl = Data()
    for line in result.analysis {
        jsonl.append(try lineEncoder.encode(line))
        jsonl.append(0x0A)
    }
    try jsonl.write(to: folder.appendingPathComponent("analysis.jsonl"))

    let summary = summarize(result, config: config)
    try summary.write(to: folder.appendingPathComponent("summary.txt"), atomically: true, encoding: .utf8)
    print(summary)
    print("Wrote \(folder.path)")
}

func summarize(_ result: ReplayResult, config: DirectorConfig) -> String {
    let doc = result.document
    let wideSegments = doc.segments.filter { $0.camera == .wide }
    let wideTime = wideSegments.reduce(0) { $0 + $1.end - $1.start }
    let lengths = wideSegments.map { $0.end - $0.start }.sorted()
    let median = lengths.isEmpty ? 0 : lengths[lengths.count / 2]

    var s = """
    Duration      \(timecode(doc.duration))
    Cuts          \(doc.switches.count)  (\(doc.switches.filter { $0.camera == .wide }.count) to wide)
    Vetoed        \(result.vetoes.count) false alarms
    Wide on air   \(String(format: "%.0f%%", doc.duration > 0 ? wideTime / doc.duration * 100 : 0)), median wide shot \(String(format: "%.1f s", median))

    Cut list (t = back-dated edit cut, detected = when a live director knew):

    """
    let lines = result.analysis
    var events: [(Double, String)] = doc.switches.map { e in
        let line = lines.last { $0.t <= e.detectedAt + 1e-6 }
        let why = explainSwitch(e, camera: e.camera, line: line, config: config)
        return (e.t, String(format: "  %@  → %-5@ %-20@ detected %@  conf %.2f\n                 %@: %@",
                            timecode(e.t), e.camera.label, e.reason, timecode(e.detectedAt), e.confidence,
                            why.headline, why.detail))
    }
    events += result.vetoes.map { e in
        (e.t, String(format: "  %@  ✕ vetoed %@ (%@)", timecode(e.t), e.camera.label, e.reason))
    }
    for (_, line) in events.sorted(by: { $0.0 < $1.0 }) { s += line + "\n" }
    return s
}

/// Rebuilds a SwitchDocument from switches.jsonl, applying vetoes ("veto" lines cancel the previous auto switch).
func documentFromJSONL(_ url: URL, duration: Double, initialCamera: CameraRole) throws -> SwitchDocument {
    var switches: [SwitchEvent] = []
    var seen = Set<String>()
    for line in jsonlLines(url) {
        guard let e = try? JSONDecoder().decode(SwitchEvent.self, from: Data(line.utf8)) else { continue }
        // The "-continued" log repeats the switches from before the drive was unplugged.
        guard seen.insert("\(e.t)|\(e.camera.rawValue)|\(e.source)").inserted else { continue }
        if e.source == "veto" {
            if let last = switches.last, last.source == "auto", last.camera != e.camera { switches.removeLast() }
        } else {
            switches.append(e)
        }
    }
    return SwitchDocument(createdAt: Date(), files: ["wide": "wide.mov", "tele": "tele.mov"],
                          video: .init(width: 0, height: 0, fps: 0), duration: duration,
                          initialCamera: initialCamera, switches: switches,
                          segments: SwitchDocument.segments(initial: initialCamera, switches: switches, duration: duration))
}

func progressBar(_ label: String) -> (Double) -> Void {
    { fraction in
        let pct = Int(min(1, max(0, fraction)) * 100)
        FileHandle.standardError.write("\r\(label) \(pct)%   ".data(using: .utf8)!)
    }
}

func renderIfRequested(_ args: Arguments, inputs: Inputs, result: ReplayResult, config: DirectorConfig, folder: URL) async throws {
    guard args.flags.contains("--render") else { return }
    let wideSequence = inputs.wide ?? args.options["--video"].map { singleFile(mediaURL($0)) }
    guard let wideSequence else { throw LabError("--render needs the wide video (pass --video <file>)") }

    let tele: ProgramRenderer.TeleInput
    if let t = args.options["--tele"] {
        tele = .file(singleFile(URL(fileURLWithPath: (t as NSString).expandingTildeInPath)))
    } else if let t = inputs.tele, args.options["--fake-tele"] == nil {
        tele = .file(t)
    } else {
        tele = .fake(try args.options["--fake-tele"].map(FakeTele.init(parsing:)) ?? .default)
    }

    var options = ProgramRenderer.Options()
    options.overlay = !args.flags.contains("--no-overlay")
    options.liveTiming = args.flags.contains("--live-timing")
    let out = folder.appendingPathComponent(options.liveTiming ? "program-live.mov" : "program.mov")
    try await ProgramRenderer().render(
        wide: wideSequence, tele: tele, document: result.document, analysis: result.analysis, vetoes: result.vetoes,
        radar: loadRadar(inputs, args), config: config, start: try args.double("--start") ?? 0, length: try args.double("--duration"),
        to: out, options: options, progress: progressBar("Rendering"))
    FileHandle.standardError.write("\n".data(using: .utf8)!)
    print("Rendered \(out.path)")
}

// MARK: - Commands

func run() async throws {
    let args = try Arguments(CommandLine.arguments)
    switch args.command {
    case "analyze":
        guard var input = args.input else { throw LabError("analyze needs a video or recording folder") }
        if WebVideo.isURL(input) && !StreamWindow.isStream(input) {
            input = try WebVideo.download(input, cookiesFrom: args.options["--cookies-from-browser"]).path
        }
        let inputs = try resolveInputs(input)
        guard let wideSequence = inputs.wide else { throw LabError("No wide video found in \(input)") }
        let config = try loadConfig(args)
        let folder = try outputFolder(args, inputs: inputs)
        let start = try args.double("--start") ?? 0
        let length = try args.double("--duration")

        let fake = try args.options["--fake-tele"].map(FakeTele.init(parsing:))
        let wide = try await SegmentedSource.open(wideSequence, start: start, length: length,
                                                  maxWidth: fake != nil ? LabCameras.sourceWidth : LabCameras.wideWidth)
        var tele: SyncedSource?
        if fake == nil, let t = args.options["--tele"].map({ singleFile(URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath)) }) ?? inputs.tele {
            tele = SyncedSource(try await SegmentedSource.open(t, start: start, length: length))
        }
        let nominal = try args.options["--tele-nominal"].map { try FakeTele(parsing: $0).rect }
            ?? fake?.rect ?? (tele != nil ? LabCameras.nominalFromSession(inputs.base) : nil)
        print("Analysing \(wide.url.lastPathComponent) (\(Int(wide.size.width))x\(Int(wide.size.height)) @ \(Int(wide.fps)) fps, \(timecode(wide.duration)))")
        if let fake { print("Fake zoom camera: \(fake.rect), analyser starts from \(nominal ?? fake.rect)") }
        let result = Replay.analyze(wide: wide, tele: tele, fakeTele: fake, teleNominal: nominal, config: config,
                                    progress: progressBar("Analysing"))
        FileHandle.standardError.write("\n".data(using: .utf8)!)
        try write(result, config: config, to: folder)
        try await renderIfRequested(args, inputs: inputs, result: result, config: config, folder: folder)

    case "retune":
        guard let input = args.input else { throw LabError("retune needs a recording folder or analysis.jsonl") }
        let inputs = try resolveInputs(input)
        guard let analysisURL = inputs.analysis else { throw LabError("No analysis.jsonl found in \(input)") }
        let config = try loadConfig(args)
        let folder = try outputFolder(args, inputs: inputs)
        let lines = jsonlLines(analysisURL)
            .compactMap { try? JSONDecoder().decode(AnalysisLine.self, from: Data($0.utf8)) }
            .sorted { $0.t < $1.t }
        guard !lines.isEmpty else { throw LabError("analysis.jsonl is empty") }
        let result = Replay.retune(lines, config: config)
        try write(result, config: config, to: folder)
        try await renderIfRequested(args, inputs: inputs, result: result, config: config, folder: folder)

    case "export":
        guard let input = args.input else { throw LabError("export needs an app recording folder") }
        let inputs = try resolveInputs(input)
        // --video: the wide video to use instead of the folder's wide.mov (a file or a stream window).
        guard let wideSequence = args.options["--video"].map({ singleFile(mediaURL($0)) }) ?? inputs.wide else {
            throw LabError("No wide.mov in \(input) (or pass --video <file or stream>)")
        }
        let switchesURL = args.options["--switches"].map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            ?? inputs.base.appendingPathComponent("switches.json")
        let document: SwitchDocument
        if FileManager.default.fileExists(atPath: switchesURL.path) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            document = try decoder.decode(SwitchDocument.self, from: Data(contentsOf: switchesURL))
        } else {
            // The app was killed before Stop: rebuild from the crash-safe switches.jsonl.
            let jsonl = inputs.base.appendingPathComponent("switches.jsonl")
            guard !jsonlLines(jsonl).isEmpty else {
                throw LabError("No switches.json or switches.jsonl in \(input)")
            }
            print("No switches.json (recording wasn't stopped cleanly): rebuilding from switches.jsonl.")
            let duration = try await SegmentedSource.open(wideSequence).duration
            document = try documentFromJSONL(jsonl, duration: duration, initialCamera: DirectorConfig().restingCamera)
        }

        var options = ProgramRenderer.Options()
        options.outputSize = nil
        options.overlay = args.flags.contains("--overlay")
        switch args.options["--codec"]?.lowercased() ?? "hevc" {
        case "hevc", "h265": options.codec = .hevc
        case "h264", "avc": options.codec = .h264
        case let other: throw LabError("Unknown codec \(other) (use hevc or h264)")
        }
        if let mbps = try args.double("--bitrate") { options.bitrate = Int(mbps * 1_000_000) }
        if let size = args.options["--size"] {
            let wh = size.lowercased().split(separator: "x").compactMap { Double($0) }
            guard wh.count == 2 else { throw LabError("--size expects WIDTHxHEIGHT, e.g. 1920x1080") }
            options.outputSize = CGSize(width: wh[0], height: wh[1])
        }

        let tele: ProgramRenderer.TeleInput = inputs.tele.map { .file($0) } ?? .fake(.default)
        if inputs.tele == nil { print("No tele.mov found: simulating the zoom shot with a crop.") }

        var analysis: [AnalysisLine] = []
        let config = try args.options["--config"] != nil || !args.sets.isEmpty ? loadConfig(args) : sessionConfig(inputs.base)
        if options.overlay, let a = inputs.analysis {
            analysis = jsonlLines(a)
                .compactMap { try? JSONDecoder().decode(AnalysisLine.self, from: Data($0.utf8)) }
                .sorted { $0.t < $1.t }
            // Recordings from older app versions don't log the director's reasoning: replay it.
            if analysis.contains(where: { $0.why == nil }) {
                print("analysis.jsonl has no director reasoning (older app version): re-running the director for the overlay.")
                analysis = Replay.retune(analysis, config: config).analysis
            }
        }

        let out = args.options["--out"].map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            ?? inputs.base.appendingPathComponent("program-export.mov")
        print("Exporting \(document.switches.count) cuts, \(timecode(document.duration)) → \(out.path)")
        try await ProgramRenderer().render(
            wide: wideSequence, tele: tele, document: document, analysis: analysis, vetoes: [],
            radar: loadRadar(inputs, args), config: config, start: try args.double("--start") ?? 0, length: try args.double("--duration"),
            to: out, options: options, progress: progressBar("Exporting"))
        FileHandle.standardError.write("\n".data(using: .utf8)!)
        print("Done: \(out.path)")

    case "detect":
        guard let input = args.input else { throw LabError("detect needs a video or recording folder") }
        let inputs = try resolveInputs(input)
        guard let wideSequence = inputs.wide else { throw LabError("No wide video found in \(input)") }
        let config = try loadConfig(args)
        var times: [Double] = []
        if let t = args.options["--times"] { times += try Detect.parseTimes(t) }
        if let f = args.options["--times-file"] { times += try Detect.readTimes(URL(fileURLWithPath: (f as NSString).expandingTildeInPath)) }
        if times.isEmpty {
            let start = try args.double("--start") ?? 0
            let every = try args.double("--every") ?? 10
            guard every > 0 else { throw LabError("--every must be more than 0") }
            var end = try args.double("--duration").map { start + $0 } ?? 0
            if try args.double("--duration") == nil { end = try await SegmentedSource.open(wideSequence, start: start).duration }
            times = Array(stride(from: start + (try args.double("--warmup") ?? 2), through: end, by: every))
        }
        var options = Detect.Options(times: times)
        options.warmup = try args.double("--warmup") ?? 2
        options.saveFrames = args.flags.contains("--save-frames")
        if let c = args.options["--crop"] { options.crop = try FakeTele(parsing: c).rect }
        options.fakeTele = try args.options["--fake-tele"].map(FakeTele.init(parsing:))
        options.teleNominal = try args.options["--tele-nominal"].map { try FakeTele(parsing: $0).rect }
        let folder = args.options["--out"] != nil ? try outputFolder(args, inputs: inputs)
            : try outputFolder(args, inputs: inputs).appendingPathComponent("detect")
        print("Detecting at \(times.count) moments of \(wideSequence[0].url.lastPathComponent)")
        try await Detect.run(video: wideSequence, config: config, options: options, out: folder)

    case "people":
        guard let input = args.input, let out = args.options["--out"] else { throw LabError("people needs a saved video and --out <file.jsonl>") }
        try await Places.people(video: URL(fileURLWithPath: input), every: try args.double("--every") ?? 1, soften: try args.double("--soften") ?? 0, out: URL(fileURLWithPath: out)) { _ in }

    case "places":
        guard let input = args.input, let out = args.options["--out"], let list = args.options["--places"] else {
            throw LabError("places needs a saved video, --places x,feet,height[;...] and --out <dir>")
        }
        let places = list.split(separator: ";").map { $0.split(separator: ",").compactMap { Double($0) } }
        guard !places.isEmpty, places.allSatisfy({ $0.count == 3 }) else { throw LabError("--places wants x,feet,height[;x,feet,height...]") }
        try await Places.scan(video: URL(fileURLWithPath: input), places: places, moves: try args.options["--moves"].map(PitchScan.moves(fromFile:)),
                              rate: try args.double("--pose-rate") ?? 10, out: URL(fileURLWithPath: out)) { _ in }

    case "moves":
        guard let input = args.input, let out = args.options["--out"] else { throw LabError("moves needs a saved video and --out <file.json>") }
        let seen = await PitchScan.cameraPlaces(URL(fileURLWithPath: input), start: 0, length: try args.double("--duration"))
        try JSONSerialization.data(withJSONObject: seen.map { [$0.t, $0.x, $0.y] }).write(to: URL(fileURLWithPath: out), options: .atomic)

    case "pitchscan":
        guard let input = args.input, let analysis = args.options["--analysis"] ?? args.options["--regions"] else {
            throw LabError("pitchscan needs a video (or stream window) and --analysis <the bench run's analysis.jsonl> or --regions <mound.py's file>")
        }
        let out = URL(fileURLWithPath: ((args.options["--out"] ?? ".") as NSString).expandingTildeInPath)
        var options = PitchScan.Options()
        options.wide = args.flags.contains("--wide")
        if options.wide { options.poseRate = 30 }
        if let r = try args.double("--pose-rate") { options.poseRate = r }
        options.debugFrameAt = try args.double("--debug-frame")
        options.poseOnCPU = args.options["--pose-on"] == "cpu"
        options.givenRegions = args.options["--regions"] != nil
        options.moves = try args.options["--moves"].map(PitchScan.moves(fromFile:))
        options.start = try args.double("--start") ?? 0
        options.length = try args.double("--duration")
        print("Pitch scan of \(input)")
        try await PitchScan.run(video: mediaURL(input), analysis: URL(fileURLWithPath: (analysis as NSString).expandingTildeInPath),
                                out: out, options: options, progress: progressBar("Scanning"))
        FileHandle.standardError.write("\n".data(using: .utf8)!)
        print("Wrote \(out.appendingPathComponent("pitchscan.jsonl").path)")

    case "score":
        guard let input = args.input, let truth = args.options["--truth"] else {
            throw LabError("score needs a run folder (or switches.json) and --truth <truth.json>")
        }
        func path(_ s: String) -> URL { URL(fileURLWithPath: (s as NSString).expandingTildeInPath) }
        try Score.run(runFolder: path(input), truthURL: path(truth), jsonOut: args.options["--json"].map(path))

    case "make-test-video":
        guard let input = args.input else { throw LabError("make-test-video needs an output path") }
        let url = URL(fileURLWithPath: (input as NSString).expandingTildeInPath)
        try await TestVideo.write(to: url)
        print("Wrote \(url.path)")

    case "memory-selftest":
        // An invented game of two and a half hours, with the pitcher's place changing now and then.
        let models = try PitchFiles.models(.full, clip: nil), size = CGSize(width: 1920, height: 1080)
        let game = PitchGame(version: .full, models: models, size: size, clock: SpeedClock())
        var seed: UInt64 = 7, half = 0.0, end = 0.0
        func any() -> Double { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Double(seed >> 33) / Double(UInt64(1) << 31) }
        let hours = 2.5, homes = [(0.5, 0.4), (0.3, 0.45)]
        for i in 1...Int(hours * 36000) {
            let t = Double(i) / 10, home = homes[Int(t / 1500) % 2]
            autoreleasepool {
                func body(_ x: Double, _ y: Double) -> [Double] { 
                    var out: [Double] = []
                    for k in 0..<15 {
                        let down: Double = y - 0.1 + 0.007 * Double(k)
                        out += [x + 0.01 * any(), down + 0.002 * any(), 0.8]
                    }
                    return out
                }
                func box(_ x: Double, _ y: Double, _ h: Double) -> CGRect { CGRect(x: x - 0.2 * h + 0.002 * any(), y: y - h, width: 0.4 * h, height: h) }
                game.arrived(t, fps: 30)
                for s in game.sights(at: t) {
                    for k in 0..<3 {
                        var f = PitchFrame()
                        f.t = t - 0.066 + 0.033 * Double(k)
                        f.mound = (any(), any(), any()); f.plate = (any(), any(), any())
                        f.balls = (0..<6).map { _ in [any(), any(), 0.5, 40, 1, 0.5] }; f.quietBalls = f.balls
                        if k == 2 { f.pitcher = body(home.0, home.1); f.bodies = [body(0.5, 0.8), body(0.45, 0.8)] }
                        game.add(frame: f, from: s)
                    }
                }
                if i % 2 == 0 { for p in game.places { var f = PitchFrame(); f.t = t; f.mound = (any(), any(), any()); f.pitcher = body(home.0, home.1); game.add(place: f, from: p) } }
                var who = PitchSeen()
                who.people = [(box(home.0, home.1, 0.12), "P"), (box(0.5, 0.8, 0.2), "C"), (box(0.45, 0.8, 0.22), "B"), (box(0.5, 0.85, 0.25), "U")]
                who.umpire = true; who.batter = true; who.catcher = true
                game.add(analysis: who, at: t)
                game.add(sound: (0..<1600).map { _ in Float(any() - 0.5) * 0.02 }, rate: 16000, at: t - 0.1)
                _ = game.advance(t)
            }
            if i % 9000 == 0 { print(String(format: "%3.0f minutes: %.0f MB, %d places read", t / 60, SpeedMachine.memoryMB, game.regions.count)) }
            if t == 3600 { half = SpeedMachine.memoryMB }
            end = SpeedMachine.memoryMB
        }
        if end > half + 20 { throw LabError(String(format: "it still grows: %.0f MB more after the first hour", end - half)) }
        print("It stops growing.")
    case "resize-selftest":
        // Heat lowers the camera's resolution after 12 minutes: the same pitcher is read on, the search doesn't start again, and its looks don't pile up.
        let models = try PitchFiles.models(.lite, clip: nil)
        let game = PitchGame(version: .lite, models: models, size: CGSize(width: 1920, height: 1080), clock: SpeedClock())
        func box(_ x: Double, _ y: Double, _ h: Double) -> CGRect { CGRect(x: x - 0.2 * h, y: y - h, width: 0.4 * h, height: h) }
        var before: [Double] = [], gap = 0
        for i in 1...7500 {
            let t = Double(i) / 10, small = CGSize(width: 1280, height: 720)
            if i == 7200 { before = game.regions.last.map { [$0.region.x, $0.region.feet, $0.region.height] } ?? []; game.resize(small) }
            game.arrived(t, fps: 30)
            let sights = game.sights(at: t)
            if i > 7200, sights.isEmpty { gap += 1 }
            if i > 7205, sights.contains(where: { $0.size != small }) || !game.places.isEmpty || game.searching { throw LabError("the game starts over at \(t) s") }
            for s in sights {
                var f = PitchFrame()
                f.t = t; f.mound = (1, 1, 1); f.plate = (1, 1, 1)
                var joints: [Double] = []
                for k in 0..<15 {
                    let x: Double = 0.5 + 0.01 * sin(t + Double(k)), y: Double = 0.3 + 0.007 * Double(k)
                    joints += [x, y, 0.8]
                }
                f.pitcher = joints
                game.add(frame: f, from: s)
            }
            var who = PitchSeen()
            who.people = [(box(0.5, 0.4, 0.12), "P"), (box(0.5, 0.8, 0.2), "C"), (box(0.45, 0.8, 0.22), "B"), (box(0.5, 0.85, 0.25), "U")]
            game.add(analysis: who, at: t)
            _ = game.advance(t)
        }
        let after = game.regions.last.map { [$0.region.x, $0.region.feet, $0.region.height] } ?? []
        if before.isEmpty || before != after || gap > 2 { throw LabError("not the same place: \(before) \(after), \(gap) frames without a reader") }
        print("The game goes on where it was.")
    case "sound-selftest":
        // Clicks at known times must reach the detector at those times, whenever the sound starts.
        var wrong = 0
        let models = try PitchFiles.models(.lite, clip: nil)
        for from in [0.0, 0.004, 0.05, 0.1, 1.234, 7.5] {
            let rate = 48000.0, clicks = stride(from: 9.0, through: 39.0, by: 5.0).map { $0 + 0.37 }
            let game = PitchGame(version: .lite, models: models, size: CGSize(width: 1920, height: 1080), clock: SpeedClock())
            var sound = [Float](repeating: 0, count: Int((42 - from) * rate)), seed: UInt32 = 1
            func noise() -> Float { seed = seed &* 1664525 &+ 1013904223; return Float(Int32(bitPattern: seed)) / Float(Int32.max) }
            for i in sound.indices { sound[i] = 0.002 * noise() }
            for c in clicks { let i = Int(((c - from) * rate).rounded()); for k in 0..<960 { sound[i + k] += 0.5 * noise() * exp(-Float(k) / 200) } }
            var fed = 0
            for step in 1...420 {                                    // a tenth of a second at a time, as in a game
                let now = Double(step) / 10, to = min(sound.count, max(0, Int((now - from) * rate)))
                if to > fed { game.add(sound: Array(sound[fed..<to]), rate: rate, at: from + Double(fed) / rate); fed = to }
                _ = game.advance(now, last: step == 420)
            }
            let heard: [Double] = game.sounds.map { $0.t }
            var off: [Double] = []
            for c in clicks { off.append(heard.map { $0 - c }.min(by: { abs($0) < abs($1) }) ?? .infinity) }
            let worst = off.max(by: { abs($0) < abs($1) })!
            if abs(worst) > 0.03 { wrong += 1 }
            print(String(format: "sound from %.3f s: %d of %d clicks heard within 0.03 s, furthest off %+.3f s", from, off.filter { abs($0) <= 0.03 }.count, clicks.count, worst))
        }
        if wrong > 0 { throw LabError("the sound reaches the detector at the wrong time") }
        print("Sound arrives on time.")
    case "speedtest":
        guard let input = args.input else { throw LabError("speedtest needs a saved video") }
        let detector = try pitchVersion(args)
        let url = URL(fileURLWithPath: (input as NSString).expandingTildeInPath)
        let seconds = try args.double("--duration") ?? 600
        let place = args.options["--pitcher"]?.split(separator: ",").compactMap { Double($0) }
        if let place, place.count != 3 { throw LabError("--pitcher needs x,feet,height") }
        let told = place.map { p in
            PitchRegion(x: p[0], feet: p[1], height: p[2], plates: [CGRect(x: p[0] - 1.5 * p[2], y: p[1] + p[2], width: 3 * p[2], height: 2 * p[2])])
        }
        let result: SpeedResult
        var seen: [FrameFeatures] = []
        if args.flags.contains("--live") {
            result = try await SpeedTestLab.live(url, detector: detector, seconds: seconds, told: told, onField: args.flags.contains("--field"))
        } else {
            let bar = progressBar("Speed test")
            let test = ClipSpeedTest(url: url, detector: detector, seconds: seconds)
            test.told = told
            for r in (args.options["--rule"] ?? "").split(separator: ",") {
                let v = Double(r.split(separator: "=").last ?? "") ?? 0
                switch r.split(separator: "=")[0] {
                case "wait": PitchDetector.rule.wait = v
                case "drop": PitchDetector.rule.history = false
                case "certain": PitcherSearch.certain = v
                case "stay": PitcherSearch.stay = v
                case "shows": PitchGame.shows = v > 0; PitcherSearch.trust = v
                case "patience": PitcherSearch.patience = Int(v)
                case "gap": PitchDetector.gap = v
                case "over": PitchDetector.over = v
                case "floor": PitchDetector.floor = v
                case "keeps": PitchGame.keeps = v > 0
                case "likely": PitcherSearch.likely = v
                case "skip": ClipSpeedTest.skip = Int(v)
                case "quiet": PitchGame.quiet = v > 0 ? v : .infinity
                case "moved": PitchGame.watchesCamera = v > 0
                case "shrink": ClipSpeedTest.shrink = v
                case "late": ClipSpeedTest.late = v
                case "most": PitcherSearch.most = Int(v)
                case "plate": ClipSpeedTest.fewer[.plate] = Int(v)
                case "pitcher": ClipSpeedTest.fewer[.pitcher] = Int(v)
                case "looks": ClipSpeedTest.fewer[.search] = Int(v)
                case "people": PeopleSight.on = v > 0
                case "videoonly": PitchDetector.videoOnly = true
                case "copy": PitchPose.direct = true
                case "slowgrey": Gray.direct = false
                case "slowwatch": WatchSight.direct = false
                case "field":         // field=[s-][m<ratio>-]<every>-<whole>-<mound>-<plate> (everything, s: while the pitcher is searched, m: while that much more than usual moves), or field for the app's own (FieldSight.Plan)
                    let parts = r.split(separator: "=").last!.split(separator: "-"), n = parts.compactMap { Int($0) }
                    test.field = n.count == 4 ? .init(every: n[0], whole: n[1], mound: n[2], plate: n[3], searches: parts.contains("s"),
                                                         moves: parts.first { $0.hasPrefix("m") }.flatMap { Double($0.dropFirst()) } ?? 0) : .standard
                default: throw LabError("--rule: wait=<s>, drop, certain=<grade>, people=0, videoonly, copy, slowgrey")
                }
            }
            if let f = args.options["--second"] { ClipSpeedTest.second = PitchNet(try Data(contentsOf: URL(fileURLWithPath: f))) }
            if let f = args.options["--net"] { test.net = PitchNet(try Data(contentsOf: URL(fileURLWithPath: f))) }
            if let f = args.options["--mix"] { test.mix = try JSONDecoder().decode(PitchDetector.Mix.self, from: Data(contentsOf: URL(fileURLWithPath: f))) }
            if let f = args.options["--given"] {
                let all = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: f))) as? [[Any]] ?? []
                PitcherSearch.given = all.compactMap { a in
                    guard let t = a[0] as? Double, let r = a[2] as? [String: Any], let p = r["place"] as? [Double] else { return nil }
                    func box(_ k: String) -> CGRect { let b = r[k] as? [Double] ?? [0, 0, 0, 0]; return CGRect(x: b[0], y: b[1], width: b[2], height: b[3]) }
                    return (t, PitchRegion(x: p[0], feet: p[1], height: p[2], mound: box("mound"), plate: box("plate"), corridor: box("corridor")))
                }
            }
            if let f = args.options["--analysis"] { test.savedAnalysis = try PitchReadings(URL(fileURLWithPath: (f as NSString).expandingTildeInPath)) }
            if let f = args.options["--readings"] { PitchSight.everything = true; test.readings = try PitchReadings(URL(fileURLWithPath: (f as NSString).expandingTildeInPath)) }
            result = try await test.run { fraction, _ in bar(fraction) }
            seen = test.fieldSeen
            FileHandle.standardError.write("\n".data(using: .utf8)!)
            if args.options["--net"] != nil || detector.watches, let out = args.options["--out"] {
                let o = test.curves.map { ["from": $0.from, "to": min(1e6, $0.to), "v": $0.v.map { Double($0) }] as [String: Any] }
                try JSONSerialization.data(withJSONObject: ["curves": o, "judged": test.judged, "search": test.searchJudged, "again": test.again.map { [$0.t, $0.why] as [Any] }, "places": test.shownThere] as [String: Any]).write(to: URL(fileURLWithPath: out + ".net"))
            }
        }
        print(result.summary)
        if let out = args.options["--out"], !seen.isEmpty {
            let encoder = JSONEncoder()
            let lines = try seen.map { f -> Data in
                var f = f
                f.personBoxes = nil
                return try encoder.encode(AnalysisLine(t: f.hostTime, features: f, state: PlayState.resting.rawValue, program: .tele, why: nil))
            }
            try Data(lines.joined(separator: [10])).write(to: URL(fileURLWithPath: PlaysLab.field((out as NSString).expandingTildeInPath)))
        }
        if let out = args.options["--out"] {
            try result.write(to: URL(fileURLWithPath: (out as NSString).expandingTildeInPath))
            print("Wrote \(out)")
        }

    case "netcheck":      // netcheck <folder with mound.raw, plate.raw> --models <weights> --out <curve.f32>
        guard let input = args.input, let w = args.options["--models"], let out = args.options["--out"],
              let net = PitchNet(try Data(contentsOf: URL(fileURLWithPath: w))) else { throw LabError("netcheck <crops> --models <weights> --out <file>") }
        let raw = try ["mound", "plate"].map { [UInt8](try Data(contentsOf: URL(fileURLWithPath: input).appendingPathComponent($0 + ".raw"))) }
        let sizes = net.streams.map { $0.w * $0.h }, watch = PitchWatch(net), from = SpeedMachine.now
        let n = zip(raw, sizes).map { $0.count / $1 }.min()!
        for k in 0..<n { watch.add(zip(raw, sizes).map { Array($0[k * $1..<(k + 1) * $1]) }) }
        print("\(n) steps, \((SpeedMachine.now - from) / Double(n) * 1000) ms each")
        try watch.curve.withUnsafeBufferPointer { Data(buffer: $0) }.write(to: URL(fileURLWithPath: out))

    case "calls":
        guard let input = args.input else { throw LabError("calls needs a clip's folder") }
        let models = URL(fileURLWithPath: args.options["--models"] ?? "Tools/Bench/idea_models.json")
        let options = CallsLab.Options(version: try pitchVersion(args), clip: args.options["--clip"])
        let calls = try CallsLab.calls(URL(fileURLWithPath: (input as NSString).expandingTildeInPath), models: models, options: options).calls
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        print(String(decoding: try encoder.encode(calls), as: UTF8.self))

    case "plays":
        guard let input = args.input, let calls = args.options["--calls"] else { throw LabError("plays needs a bench run's folder and --calls <folder>") }
        func at(_ s: String) -> URL { URL(fileURLWithPath: (s as NSString).expandingTildeInPath) }
        try PlaysLab.run(run: at(input), calls: calls.split(separator: ",").map { at(String($0)) }, truth: at(args.options["--truth"] ?? "Tools/Bench/truth"),
                         model: at(args.options["--model"] ?? "Tools/Bench/play_model.json"), cut: try args.double("--cut"),
                         details: args.flags.contains("--details"), out: args.options["--out"].map(at))

    case "smartcoach-selftest":
        guard let input = args.input else { throw LabError("smartcoach-selftest needs Tools/ci/smartcoach_vectors.json") }
        try SmartCoachSelfTest.run(URL(fileURLWithPath: (input as NSString).expandingTildeInPath))

    case "pitchtiming-selftest":
        try PitchTimingSelfTest.run()

    case "scorebug-sample":
        guard let input = args.input else { throw LabError("scorebug-sample needs an output folder") }
        try ScoreBugSample.run(URL(fileURLWithPath: (input as NSString).expandingTildeInPath))

    case "config":
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        print(String(decoding: try encoder.encode(DirectorConfig()), as: UTF8.self))

    default:
        print(usage)
    }
}

private func pitchVersion(_ args: Arguments) throws -> PitchVersion {
    switch args.options["--detector"] ?? "full" {
    case "lite": return .lite
    case "full": return .full
    case "video": return .video
    default: throw LabError("--detector is lite, full or video")
    }
}

@main
struct DirectorLabMain {
    static func main() async {
        do {
            try await run()
        } catch {
            FileHandle.standardError.write("error: \(error.localizedDescription)\n".data(using: .utf8)!)
            exit(1)
        }
    }
}
