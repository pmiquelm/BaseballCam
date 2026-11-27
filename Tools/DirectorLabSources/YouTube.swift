// Lets `directorlab analyze` take a YouTube (or any yt-dlp supported) link instead of a file.
// The video is downloaded once with yt-dlp into ~/Movies/DirectorLab/<id>.mp4 and reused after that.

import Foundation

enum WebVideo {
    static func isURL(_ input: String) -> Bool {
        input.hasPrefix("http://") || input.hasPrefix("https://")
    }

    static var cacheFolder: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies/DirectorLab", isDirectory: true)
    }

    /// Downloads the video (unless it's already in the cache) and returns the local file.
    /// `cookiesFrom`: a browser to borrow YouTube's sign-in from (safari, chrome, firefox…), for when YouTube asks
    /// "Sign in to confirm you're not a bot".
    static func download(_ link: String, cookiesFrom browser: String? = nil) throws -> URL {
        guard let ytdlp = findTool(["yt-dlp", "yt-dlp_macos"]) else {
            throw LabError("""
                Analysing a link needs yt-dlp. Put the yt-dlp file from the DirectorLab download next to \
                directorlab, or download yt-dlp_macos from https://github.com/yt-dlp/yt-dlp/releases/latest, \
                rename it to yt-dlp, put it next to directorlab, and run: chmod +x yt-dlp; xattr -c yt-dlp
                """)
        }
        let ffmpeg = findTool(["ffmpeg"])

        let cookies = browser.map { ["--cookies-from-browser", $0] } ?? []

        // 1. Look the video up: its id names the cached file.
        print("Looking up \(link)…")
        let info = try runTool(ytdlp, cookies + ["--no-playlist", "--no-warnings", "--print", "id", "--print", "title",
                                                  "--print", "is_live", link], captureOutput: true)
            .split(separator: "\n").map(String.init)
        guard info.count >= 3, !info[0].isEmpty else { throw LabError("yt-dlp couldn't read \(link)") }
        let (id, title, isLive) = (info[0], info[1], info[2])
        if isLive == "True" {
            throw LabError("\"\(title)\" is still live. Run this again once the stream has ended.")
        }

        try FileManager.default.createDirectory(at: cacheFolder, withIntermediateDirectories: true)
        let file = cacheFolder.appendingPathComponent("\(id).mp4")
        if FileManager.default.fileExists(atPath: file.path) {
            print("Using the copy downloaded earlier: \(file.path)")
            return file
        }

        // 2. Download. H.264 in MP4 (macOS 12 can decode it on any Mac), at most 1080p: plenty for the
        //    analysis, and a quicker download. With ffmpeg the audio is merged in; without it, video only
        //    (the analysis doesn't use audio).
        let format = ffmpeg != nil
            ? "bv*[height<=1080][vcodec^=avc1]+ba[ext=m4a]/b[height<=1080][ext=mp4]/b[ext=mp4]"
            : "bv*[height<=1080][vcodec^=avc1][ext=mp4]/b[height<=1080][ext=mp4]/b[ext=mp4]"
        if ffmpeg == nil { print("ffmpeg not found: downloading video only, without sound (fine for analysing).") }
        print("Downloading \"\(title)\" → \(file.path)")
        var args = cookies + ["--no-playlist", "-f", format, "--merge-output-format", "mp4",
                    "-o", cacheFolder.appendingPathComponent("\(id).%(ext)s").path]
        if let ffmpeg { args += ["--ffmpeg-location", ffmpeg.path] }
        _ = try runTool(ytdlp, args + [link], captureOutput: false)

        guard FileManager.default.fileExists(atPath: file.path) else {
            throw LabError("yt-dlp finished but \(file.lastPathComponent) isn't in \(cacheFolder.path). "
                           + "Try updating it: ./yt-dlp -U")
        }
        return file
    }

    /// Looks next to the directorlab binary first, then on PATH and in Homebrew's folders.
    static func findTool(_ names: [String]) -> URL? {
        var dirs: [URL] = []
        if let exe = Bundle.main.executableURL?.resolvingSymlinksInPath() { dirs.append(exe.deletingLastPathComponent()) }
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        dirs += path.split(separator: ":").map { URL(fileURLWithPath: String($0)) }
        dirs += ["/opt/homebrew/bin", "/usr/local/bin"].map { URL(fileURLWithPath: $0) }
        for dir in dirs {
            for name in names {
                let candidate = dir.appendingPathComponent(name)
                if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate }
            }
        }
        return nil
    }

    @discardableResult
    static func runTool(_ tool: URL, _ arguments: [String], captureOutput: Bool) throws -> String {
        let process = Process()
        process.executableURL = tool
        process.arguments = arguments
        let pipe = Pipe()
        if captureOutput { process.standardOutput = pipe }
        try process.run()
        let data = captureOutput ? pipe.fileHandleForReading.readDataToEndOfFile() : Data()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw LabError("yt-dlp failed (exit \(process.terminationStatus)). If YouTube asked you to sign in, "
                           + "add --cookies-from-browser safari (or chrome, firefox). Otherwise try updating "
                           + "it: ./yt-dlp -U")
        }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
