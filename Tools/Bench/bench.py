#!/usr/bin/env python3
"""What every bench tool shares: the clip list, each clip's time base, and where its video and sound come from.

The switch:
    BENCH_SOURCE=files    (default) the clips saved in $CLIPS_DIR (~/DirectorLab/videos/clips) by fetch.sh
    BENCH_SOURCE=stream   each clip's window streamed from YouTube; nothing is saved
(run.sh, pitches.py and align.py also take --source files|stream.)

Time base: clip time 0 is `clip0` s into the YouTube video. For clips saved before cuts were exact, clip0.tsv holds
the measured value (align.py); for every other clip, clip0 = start in clips.tsv. Ground truth, analysis and pitch
times are all clip time, so they hold for either source.

Streams: `yt-dlp -g` gives a direct link (cached until shortly before it expires). It's read through ffmpeg no
faster than playback (video) or 4x (sound only); BENCH_READRATE overrides both (0 = as fast as possible). When
YouTube asks to confirm you're not a bot, cookies come from $COOKIES_FILE, else ~/DirectorLab/yt-cookies.txt if it
exists, else the browser in $COOKIES (e.g. chrome).

    python3 Tools/Bench/bench.py clips                         the clip list with time base and what's available
    python3 Tools/Bench/bench.py media <clip> video|audio      a file path, or a stream window URL (…#t=from,to)
                                                               that directorlab reads like a file
    python3 Tools/Bench/bench.py ffmpeg-input <clip> video|audio   ffmpeg input options, one per line
    python3 Tools/Bench/bench.py stream <youtube-id> video|audio [max height]   a direct stream link
  (media and ffmpeg-input take --source files|stream, default $BENCH_SOURCE, and --height N for the largest
   video stream wanted, default 1080.)
"""
import json
import os
import re
import subprocess
import sys
import time

REPO = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))
BENCH = os.path.join(REPO, "Tools", "Bench")
CLIPS_DIR = os.path.expanduser(os.environ.get("CLIPS_DIR", "~/DirectorLab/videos/clips"))
BENCH_DIR = os.path.expanduser(os.environ.get("BENCH_DIR", "~/DirectorLab/bench"))
BIN = os.path.expanduser(os.environ.get("BIN", "~/DirectorLab/bin"))
FFMPEG = os.path.expanduser(os.environ.get("FFMPEG", os.path.join(BIN, "ffmpeg")))
YTDLP = os.path.join(BIN, "yt-dlp")
URL_CACHE = os.path.join(BENCH_DIR, "urls")
SOURCES = ("files", "stream")


class BenchError(Exception):
    pass


def source(override=None):
    s = override or os.environ.get("BENCH_SOURCE", "files")
    if s not in SOURCES:
        raise BenchError("BENCH_SOURCE must be files or stream, not %r" % s)
    return s


# ---------------------------------------------------------------- clips

def _clip0_table():
    """name -> measured clip0 (float) or None (saved before cuts were exact, not measured yet)."""
    out = {}
    path = os.path.join(BENCH, "clip0.tsv")
    if not os.path.exists(path):
        return out
    for line in open(path, encoding="utf-8"):
        if not line.strip() or line.startswith("#"):
            continue
        f = line.rstrip("\n").split("\t")
        out[f[0]] = None if len(f) < 2 or f[1].strip() in ("", "?") else float(f[1])
    return out


def clips():
    """The test set from clips.tsv, in its order, with each clip's time base."""
    table = _clip0_table()
    out = []
    for line in open(os.path.join(BENCH, "clips.tsv"), encoding="utf-8"):
        line = line.rstrip("\n")
        if not line.strip() or line.startswith("#"):
            continue
        f = line.split("\t")
        f += [""] * (6 - len(f))
        name, youtube, start, duration, fmt, camera = f[:6]
        m = re.match(r"^(\d+)p(\d+)?$", fmt or "")
        height = int(m.group(1)) if m else 1080
        fps = int(m.group(2)) if m and m.group(2) else 30
        start = float(start or 0)
        if name in table:
            clip0, exact = (table[name], True) if table[name] is not None else (start, False)
        else:
            clip0, exact = start, True
        out.append({"name": name, "youtube": youtube, "start": start, "duration": float(duration or 600),
                    "format": fmt, "height": height, "fps": fps, "camera": camera,
                    "clip0": clip0, "exact": exact})
    return out


def split():
    """name -> "tune" or "test", from split.tsv (clips not listed: "tune")."""
    out = {}
    path = os.path.join(BENCH, "split.tsv")
    if os.path.exists(path):
        for line in open(path, encoding="utf-8"):
            if line.strip() and not line.startswith("#"):
                f = line.rstrip("\n").split("\t")
                if len(f) >= 2:
                    out[f[0]] = f[1]
    return {c["name"]: out.get(c["name"], "tune") for c in clips()}


def clip(name):
    for c in clips():
        if c["name"] == name:
            return c
    raise BenchError("no clip %r in clips.tsv" % name)


def video_path(name):
    for ext in ("mp4", "mov", "m4v"):
        p = os.path.join(CLIPS_DIR, "%s.%s" % (name, ext))
        if os.path.exists(p):
            return p
    return None


# ---------------------------------------------------------------- streams

def _cookies():
    f = os.environ.get("COOKIES_FILE") or os.path.expanduser("~/DirectorLab/yt-cookies.txt")
    if os.path.exists(os.path.expanduser(f)):
        return ["--cookies", os.path.expanduser(f)]
    if os.environ.get("COOKIES"):
        return ["--cookies-from-browser", os.environ["COOKIES"]]
    return []


def _formats(kind, height):
    if kind == "audio":
        return "ba[ext=m4a]/ba/b"
    h = int(height)
    # H.264 first: the cheapest to decode on this Mac. Video only: the sound is a separate stream.
    return "bv*[height<=%d][vcodec^=avc1]/bv*[height<=%d]/b[height<=%d]" % (h, h, h)


def stream_url(youtube, kind, height=1080):
    """A direct link to the video or sound of a YouTube video, cached until 30 min before it expires."""
    os.makedirs(URL_CACHE, exist_ok=True)
    key = os.path.join(URL_CACHE, "%s-%s-%s.txt" % (youtube, kind, height if kind == "video" else "a"))
    if os.path.exists(key):
        url = open(key).read().strip()
        m = re.search(r"[?&/]expire[=/](\d+)", url)
        if url and m and int(m.group(1)) > time.time() + 1800:
            return url
    cmd = [YTDLP, "-q", "--no-warnings", "--no-playlist"] + _cookies() + [
        "--js-runtimes", "deno:" + os.path.join(BIN, "deno"), "-g", "-f", _formats(kind, height), "--", youtube]
    r = subprocess.run(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                       universal_newlines=True)
    url = r.stdout.strip().split("\n")[0] if r.stdout.strip() else ""
    if r.returncode != 0 or not url.startswith("http"):
        msg = r.stderr.strip().split("\n")[-1] if r.stderr.strip() else "no link"
        if "not a bot" in msg or "cookies" in msg.lower():
            msg += ("\n  YouTube wants a signed-in session: export cookies to ~/DirectorLab/yt-cookies.txt "
                    "(see Tools/Bench/README.md, 'Streaming')")
        raise BenchError("yt-dlp couldn't get %s of %s: %s" % (kind, youtube, msg))
    with open(key, "w") as f:
        f.write(url + "\n")
    os.chmod(key, 0o600)
    return url


def readrate(kind):
    r = os.environ.get("BENCH_READRATE")
    if r is not None:
        return float(r)
    return 1.0 if kind == "video" else 4.0


def media(name, kind, src=None, height=None):
    """What to read for a clip: a file path (files) or a stream window URL (stream), in clip time either way."""
    c = clip(name)
    if source(src) == "files":
        p = video_path(name)
        if not p:
            raise BenchError("%s isn't saved in %s (Tools/Bench/fetch.sh %s, or use --source stream)"
                             % (name, CLIPS_DIR, name))
        return p
    url = stream_url(c["youtube"], kind, height or min(c["height"], 1080))
    return "%s#t=%.3f,%.3f" % (url, c["clip0"], c["clip0"] + c["duration"])


def ffmpeg_input(name, kind, src=None, height=None):
    """ffmpeg input options for a clip, starting at clip time 0 and lasting the clip."""
    m = media(name, kind, src, height)
    if "#t=" not in m or not m.startswith("http"):
        return ["-i", m]
    url, frag = m.split("#t=", 1)
    a, b = (float(x) for x in frag.split(","))
    opts = ["-reconnect", "1", "-reconnect_streamed", "1", "-reconnect_on_network_error", "1",
            "-reconnect_delay_max", "30"]
    rate = readrate(kind)
    if rate > 0:
        opts += ["-readrate", str(rate)]
    return opts + ["-ss", "%.3f" % a, "-t", "%.3f" % (b - a), "-i", url]


def main(argv):
    args, src, height = [], None, None
    i = 0
    while i < len(argv):
        if argv[i] == "--source":
            src = argv[i + 1]
            i += 2
        elif argv[i] == "--height":
            height = int(argv[i + 1])
            i += 2
        else:
            args.append(argv[i])
            i += 1
    try:
        if args[:1] == ["clips"]:
            for c in clips():
                print("%-6s %-12s clip0 %9.3f %-11s %s" % (c["name"], c["youtube"], c["clip0"],
                      "exact" if c["exact"] else "approximate", "saved" if video_path(c["name"]) else "stream only"))
        elif args[:1] == ["media"] and len(args) == 3:
            print(media(args[1], args[2], src, height))
        elif args[:1] == ["ffmpeg-input"] and len(args) == 3:
            print("\n".join(ffmpeg_input(args[1], args[2], src, height)))
        elif args[:1] == ["stream"] and len(args) in (3, 4):
            print(stream_url(args[1], args[2], int(args[3]) if len(args) == 4 else 1080))
        else:
            print(__doc__.strip())
            return 2
    except BenchError as e:
        sys.stderr.write("%s\n" % e)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
