#!/usr/bin/env python3
"""The labelling page, served from this Mac: pick a clip from a list and everything loads; every change is saved
straight into Tools/Bench/truth/<clip>.json.

    python3 Tools/Bench/label.py            (or double-click Tools/Bench/Label.command in Finder)

It opens http://127.0.0.1:8765 in the browser. Leave the Terminal window open while labelling; close it (or
Ctrl-C) when done. Running it twice just opens the page again.

What it reads (the same places as fetch.sh and run.sh; override with the same environment variables):
- the clip list: Tools/Bench/clips.tsv
- videos: $CLIPS_DIR/<clip>.mp4 (default ~/DirectorLab/videos/clips), or each clip's window on YouTube in an
  embedded player (the page's "Play from" switch; the default follows BENCH_SOURCE, see bench.py)
- ground truth: Tools/Bench/truth/<clip>.json (written here)
- the pitch detector's results history, for the Pitch results page (/pitches): Tools/Bench/pitch_results.jsonl
  (written by pitches.py --record)
- to compare with, only when the page's Compare button is on: the director's wide shots in the newest bench run
  ($BENCH_DIR/runs/*/<clip>/switches.json, default ~/DirectorLab/bench) and the pitch detector's pitches
  ($BENCH_DIR/pitches/<clip>.json, Tools/Bench/pitches.py). They never become labels by themselves.

Only the Python that comes with macOS is needed (3.8 or later), nothing to install. It only listens on this
computer (127.0.0.1), not the network.

The same page (label.html) is on https://pmiquelm.github.io/BaseballCam/label/ too, playing from YouTube and saving to
main on GitHub, with a phone layout: build_site.py publishes it. What Compare shows there comes from auto_labels.json,
since the analyses themselves stay on the Mac that made them. On that Mac, after a bench run:

    python3 Tools/Bench/label.py --export      writes Tools/Bench/auto_labels.json (then commit it)
"""
import glob
import hashlib
import json
import os
import re
import subprocess
import sys
import tempfile
import threading
import time
import webbrowser
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import bench  # noqa: E402
import pitches  # noqa: E402

BENCH = bench.BENCH
TRUTH_DIR = os.path.expanduser(os.environ.get("TRUTH_DIR", os.path.join(BENCH, "truth")))
CLIPS_DIR = bench.CLIPS_DIR
BENCH_DIR = bench.BENCH_DIR
# What a play can be. The director must go wide for all but walk and unsure. "live" is the old label that covered
# steals, wild pitches and pickoffs together: still accepted, no longer offered.
KINDS = ("inPlay", "steal", "wildPitch", "pickoff", "walk", "unsure", "live")
PORT = int(os.environ.get("LABEL_PORT", "8765"))


def clips():
    """The test set from clips.tsv, in its order, with each clip's time base (bench.py)."""
    return bench.clips()


def clip_names():
    return {c["name"] for c in clips()}


def video_path(name):
    return bench.video_path(name)


def truth_path(name):
    return os.path.join(TRUTH_DIR, name + ".json")


def read_json(path):
    try:
        with open(path, encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return None


def unseen(name):
    """A test clip nobody has marked yet (split.tsv). What the detectors say about it isn't shown before that, so it can't
    steer the marks."""
    return bench.split().get(name) == "test" and not (read_json(truth_path(name)) or {}).get("pitchesComplete")


AUTO = os.path.join(BENCH, "auto_labels.json")


def auto_labels(name):
    """What Compare shows besides the recorded runs: the director's wide shots, when a pitch is plausible, and the newest
    detections. From the bench runs on this Mac, else as exported on the Mac that has them (auto_labels.json)."""
    if unseen(name):
        return {"director": None, "plausible": "kept", "proposals": None}
    kept = (read_json(AUTO) or {}).get(name) or {}
    mine = {"director": director_shots(name), "plausible": pitches.plausible_sections(name), "proposals": proposals(name)}
    return {k: v if v is not None else kept.get(k) for k, v in mine.items()}


def export():
    """Writes auto_labels.json from the bench runs on this Mac; a clip without any keeps what the file had."""
    out = {}
    for c in clips():
        a = auto_labels(c["name"])
        if recorded_runs(c["name"]):
            a["proposals"] = None  # the newest recorded run says it already
        if a["proposals"]:  # only the times are shown
            a["proposals"] = {"criteria": a["proposals"].get("criteria") or {}, "pitches": [{"t": p["t"]} for p in a["proposals"]["pitches"]]}
        if any(v is not None for v in a.values()) and not unseen(c["name"]):
            out[c["name"]] = a
    with open(AUTO, "w", encoding="utf-8") as f:
        f.write("{\n" + ",\n".join("%s: %s" % (json.dumps(k), json.dumps(v, separators=(",", ":"))) for k, v in sorted(out.items())) + "\n}\n")
    print("%s: %d clips" % (AUTO, len(out)))


def newest_run(name):
    """The clip's folder in the most recent bench run that analysed it, or None."""
    found = glob.glob(os.path.join(BENCH_DIR, "runs", "*", name, "switches.json"))
    if not found:
        return None
    return os.path.dirname(max(found, key=os.path.getmtime))


def director_shots(name):
    """Each stretch the director spent on the wide camera in the newest bench run; None without a run."""
    run = newest_run(name)
    sw = read_json(os.path.join(run, "switches.json")) if run else None
    if not sw:
        return None
    cuts = sorted(sw.get("switches", []), key=lambda s: s["t"])
    return [{"start": round(c["t"], 1),
             "end": round(next((d["t"] for d in cuts[i + 1:] if d.get("camera") != "wide"),
                               sw.get("duration", c["t"] + 10)), 1)}
            for i, c in enumerate(cuts) if c.get("camera") == "wide"]


def own_labels(t):
    """The truth file with only what a person marked, and the director's never-confirmed guesses taken out of it
    (older files were drafted from the director's cuts). Without them the clip doesn't count as fully watched."""
    guesses = [p for p in t.get("plays") or []
               if p.get("checked") is False and str(p.get("note", "")).startswith("director:")]
    if guesses:
        t = dict(t, plays=[p for p in t["plays"] if p not in guesses], complete=False)
    return t, guesses


def proposals(name):
    p = read_json(os.path.join(BENCH_DIR, "pitches", name + ".json"))
    return p if isinstance(p, dict) and isinstance(p.get("pitches"), list) else None


def recorded_results():
    """Every line of the pitch detector's results history (pitches.py --record)."""
    rows = []
    hist = os.path.join(BENCH, "pitch_results.jsonl")
    if os.path.exists(hist):
        for line in open(hist, encoding="utf-8"):
            if line.strip():
                rows.append(json.loads(line))
    return rows


LANES = ("vision", "radar", "sound", "combined", "delivery", "pop")  # the criteria label.html draws


def recorded_runs(name, rows=None):
    """The recorded runs that have this clip's detection times, newest first."""
    runs = {}
    if unseen(name):
        return []
    for r in recorded_results() if rows is None else rows:
        if r["clip"] == name and "times" in r and not r.get("skip"):
            run = runs.setdefault(r["run"], {"run": r["run"], "note": r["note"], "match": r["match"], "times": {}})
            if r["available"] and r["criterion"] in LANES:
                run["times"][r["criterion"]] = r["times"]
    return [runs[k] for k in sorted(runs, reverse=True)]


def summary(name):
    t = read_json(truth_path(name))
    if not t:
        return None
    t, _ = own_labels(t)
    pitches = t.get("pitches") or []
    unnamed = sum(1 for p in t.get("plays") or [] if p.get("checked") is False)
    return {"plays": len(t.get("plays") or []), "complete": bool(t.get("complete")) and not unnamed,
            "unnamed": unnamed,
            "pitches": sum(1 for p in pitches if p.get("kind", "pitch") == "pitch"),
            "pitchesComplete": bool(t.get("pitchesComplete"))}


def site_data(rows, repo):
    """Everything the published page needs that this server would otherwise answer. rows: the results history to compare
    with. The marks are read again from GitHub when the page opens; `sha` says which ones didn't change."""
    out = {"repo": repo, "clips": [], "data": {}}
    for c in clips():
        name = c["name"]
        out["clips"].append(dict(c, video=False, truth=summary(name)))
        d = dict(auto_labels(name), runs=recorded_runs(name, rows), truth=None, sha=None)
        if os.path.exists(truth_path(name)):
            with open(truth_path(name), "rb") as f:
                raw = f.read()
            d["truth"] = own_labels(json.loads(raw.decode("utf-8")))[0]
            d["sha"] = hashlib.sha1(b"blob %d\0" % len(raw) + raw).hexdigest()  # as git names it
        out["data"][name] = d
    return out


# label.html has format_truth, clean_truth and summary in JavaScript too, for the published page, which saves to GitHub
# without this server. Tools/ci/test_label_page.py checks that both write the same files.
def format_truth(t):
    """Stable, diff-friendly JSON: one play or pitch per line."""
    def one(o):
        return json.dumps(o, ensure_ascii=False, separators=(", ", ": "))
    lines = ["{"]
    lines.append('  "clip": %s,' % json.dumps(t["clip"]))
    lines.append('  "complete": %s,' % json.dumps(bool(t.get("complete"))))
    plays = t.get("plays") or []
    lines.append('  "plays": [' + ("" if plays else "],"))
    for i, p in enumerate(plays):
        lines.append("    " + one(p) + ("," if i < len(plays) - 1 else ""))
    if plays:
        lines.append("  ],")
    lines.append('  "pitchesComplete": %s,' % json.dumps(bool(t.get("pitchesComplete"))))
    pitches = t.get("pitches") or []
    lines.append('  "pitches": [' + ("" if pitches else "]"))
    for i, p in enumerate(pitches):
        lines.append("    " + one(p) + ("," if i < len(pitches) - 1 else ""))
    if pitches:
        lines.append("  ]")
    lines.append("}")
    return "\n".join(lines) + "\n"


def clean_truth(name, t):
    """Checks a truth file sent by the page and keeps only the known fields, rounded to 0.1 s (pitches 0.001 s)."""
    if not isinstance(t, dict) or not isinstance(t.get("plays", []), list) or not isinstance(t.get("pitches", []), list):
        raise ValueError("not a truth file")
    out = {"clip": name, "complete": bool(t.get("complete")), "plays": [],
           "pitchesComplete": bool(t.get("pitchesComplete")), "pitches": []}
    for p in t.get("plays", []):
        start, end = float(p["start"]), float(p["end"])
        kind = p.get("kind", "inPlay")
        if kind not in KINDS:
            raise ValueError("unknown play kind %r" % kind)
        o = {"start": round(start, 1), "end": round(max(end, start), 1), "kind": kind}
        if p.get("note"):
            o["note"] = str(p["note"])
        if p.get("checked") is False:
            o["checked"] = False
            out["complete"] = False  # not done while a play still waits for someone to say what it was
        out["plays"].append(o)
    out["plays"].sort(key=lambda p: p["start"])
    for p in t.get("pitches", []):
        o = {"t": round(float(p["t"]), 3)}
        kind = p.get("kind", "pitch")
        if kind not in ("pitch", "warmup"):
            raise ValueError("unknown pitch kind %r" % kind)
        if kind != "pitch":
            o["kind"] = kind
        if p.get("from") == "detector":
            o["from"] = "detector"
        if p.get("windup") is not None:  # the pitcher's first move from set, before the ball reaches the plate
            w = round(float(p["windup"]), 3)
            if not 0 <= w < o["t"]:
                raise ValueError("windup %.2f isn't before the pitch at %.2f" % (w, o["t"]))
            o["windup"] = w
        if p.get("snapped"):  # the time was set on the exact frame, in the snap view
            o["snapped"] = True
        out["pitches"].append(o)
    out["pitches"].sort(key=lambda p: p["t"])
    return out


SEGMENTS = os.path.join(tempfile.gettempdir(), "baseballcam-labeller")
SEGMENTS_KEPT = 16                   # 15-90 MB each
_making = threading.Semaphore(2)     # ffmpegs at once
_segment_locks, _segment_lock = {}, threading.Lock()


def segment(name, src, t0, length):
    """A few seconds of a clip from clip time t0 as a small video in which every frame is a keyframe, at the clip's
    nominal frame rate: the page can show any frame of it at once, which neither a saved 4K file nor YouTube's player
    can. Made on request, the newest kept in the temporary folder. Returns its path."""
    c = bench.clip(name)
    path = os.path.join(SEGMENTS, "%s-%s-%.4f-%.2f.mp4" % (name, src, t0, length))
    with _segment_lock:
        lock = _segment_locks.setdefault(path, threading.Lock())
    with lock:
        if os.path.exists(path):
            os.utime(path)
            return path
        os.makedirs(SEGMENTS, exist_ok=True)
        m = bench.media(name, "video", src)
        if m.startswith("http") and "#t=" in m:
            url, frag = m.split("#t=", 1)
            inp = ["-reconnect", "1", "-reconnect_streamed", "1", "-ss", "%.4f" % (float(frag.split(",")[0]) + t0), "-i", url]
        else:
            inp = ["-hwaccel", "videotoolbox", "-ss", "%.4f" % t0, "-i", m]
        tmp = path + ".part"
        cmd = [bench.FFMPEG, "-nostdin", "-v", "error", "-y"] + inp + ["-t", "%.4f" % length, "-an",
               "-vf", "fps=%d,scale='min(1920,iw)':-2" % c["fps"], "-pix_fmt", "yuv420p", "-c:v", "libx264",
               "-preset", "ultrafast", "-crf", "22", "-g", "1", "-movflags", "+faststart", "-f", "mp4", tmp]
        with _making:
            try:
                r = subprocess.run(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, timeout=120)
            except subprocess.TimeoutExpired:
                raise bench.BenchError("ffmpeg took over 2 min for these frames")
        if r.returncode or not os.path.exists(tmp):
            raise bench.BenchError(r.stderr.decode(errors="replace").strip()[-300:] or "ffmpeg made no video")
        os.replace(tmp, path)
    old = sorted(glob.glob(os.path.join(SEGMENTS, "*.mp4")), key=os.path.getmtime)[:-SEGMENTS_KEPT]
    for p in old:
        try:
            os.remove(p)
        except OSError:
            pass
    return path


class Handler(BaseHTTPRequestHandler):
    server_version = "BenchLabel/1"

    def log_message(self, fmt, *args):  # quiet: only errors are printed (see send_error)
        pass

    def send_json(self, obj, status=200):
        body = json.dumps(obj).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def fail(self, status, message):
        sys.stderr.write("  %s %s: %s\n" % (self.command, self.path, message))
        self.send_json({"error": message}, status)

    def clip_from(self, prefix):
        name = self.path.split("?", 1)[0][len(prefix):]
        if name not in clip_names():
            self.fail(404, "no clip %r in clips.tsv" % name)
            return None
        return name

    def do_GET(self):
        path = self.path.split("?", 1)[0]
        try:
            if path in ("/", "/index.html", "/pitches"):
                page = "pitches.html" if path == "/pitches" else "label.html"
                body = open(os.path.join(BENCH, page), "rb").read()
                self.send_response(200)
                self.send_header("Content-Type", "text/html; charset=utf-8")
                self.send_header("Content-Length", str(len(body)))
                self.send_header("Cache-Control", "no-store")
                self.end_headers()
                self.wfile.write(body)
            elif path == "/api/pitch-results":
                self.send_json({"versions": (read_json(os.path.join(BENCH, "versions.json")) or {}).get("versions", []), "results": recorded_results(), "clips": [dict(c, set=bench.split().get(c["name"], "tune"))
                                                           for c in clips()]})
            elif path == "/api/clips":
                out = []
                for c in clips():
                    out.append(dict(c, video=video_path(c["name"]) is not None, truth=summary(c["name"])))
                self.send_json({"clips": out, "clipsDir": CLIPS_DIR,
                                "source": os.environ.get("BENCH_SOURCE", "files")})
            elif path.startswith("/api/clip/"):
                name = self.clip_from("/api/clip/")
                if name is None:
                    return
                saved = read_json(truth_path(name))
                truth, guesses = own_labels(saved or {"clip": name, "complete": False, "plays": []})
                truth.setdefault("pitches", [])
                truth.setdefault("pitchesComplete", False)
                auto = auto_labels(name)
                shots = auto["director"]
                self.send_json({"truth": truth, "saved": saved is not None, "guesses": len(guesses),
                                "director": [{"start": g["start"], "end": g["end"]} for g in guesses] or None
                                if shots is None else shots, "proposals": auto["proposals"],
                                "runs": recorded_runs(name), "plausible": auto["plausible"]})
            elif path.startswith("/segment/"):
                name = self.clip_from("/segment/")
                if name is None:
                    return
                q = {k: v[0] for k, v in parse_qs(self.path.partition("?")[2]).items()}
                src = "stream" if q.get("src") == "stream" else "files"
                self.send_video(segment(name, src, max(0.0, float(q.get("t0", 0))), min(10.0, max(0.5, float(q.get("len", 4))))))
            elif path.startswith("/video/"):
                name = self.clip_from("/video/")
                if name is None:
                    return
                p = video_path(name)
                if not p:
                    self.fail(404, "no video for %s in %s (Tools/Bench/fetch.sh %s)" % (name, CLIPS_DIR, name))
                    return
                self.send_video(p)
            else:
                self.fail(404, "not found")
        except (BrokenPipeError, ConnectionResetError):
            pass  # the browser gave up on a request (normal while seeking)
        except (bench.BenchError, ValueError, OSError) as e:
            self.fail(500, str(e))

    def do_PUT(self):
        path = self.path.split("?", 1)[0]
        if not path.startswith("/api/truth/"):
            return self.fail(404, "not found")
        name = self.clip_from("/api/truth/")
        if name is None:
            return
        try:
            length = int(self.headers.get("Content-Length", 0))
            t = clean_truth(name, json.loads(self.rfile.read(length).decode("utf-8")))
        except (ValueError, KeyError, TypeError) as e:
            return self.fail(400, "not saved: %s" % e)
        os.makedirs(TRUTH_DIR, exist_ok=True)
        tmp = truth_path(name) + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            f.write(format_truth(t))
        os.replace(tmp, truth_path(name))  # all or nothing: a crash never leaves half a file
        self.send_json({"saved": time.strftime("%H:%M:%S"), "summary": summary(name)})

    do_POST = do_PUT  # what a page sends while closing

    def send_video(self, p):
        """Serves the file with byte ranges: browsers need them to seek (Safari won't play without)."""
        size = os.path.getsize(p)
        start, end = 0, size - 1
        m = re.match(r"bytes=(\d*)-(\d*)$", self.headers.get("Range", "").strip())
        if m and (m.group(1) or m.group(2)):
            if m.group(1):
                start = int(m.group(1))
                end = min(int(m.group(2)), size - 1) if m.group(2) else size - 1
            else:  # the last N bytes
                start = max(0, size - int(m.group(2)))
            if start > end or start >= size:
                self.send_response(416)
                self.send_header("Content-Range", "bytes */%d" % size)
                self.end_headers()
                return
            self.send_response(206)
            self.send_header("Content-Range", "bytes %d-%d/%d" % (start, end, size))
        else:
            self.send_response(200)
        ext = os.path.splitext(p)[1].lower()
        self.send_header("Content-Type", "video/quicktime" if ext == ".mov" else "video/mp4")
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Content-Length", str(end - start + 1))
        self.end_headers()
        with open(p, "rb") as f:
            f.seek(start)
            left = end - start + 1
            while left > 0:
                chunk = f.read(min(1 << 20, left))
                if not chunk:
                    break
                self.wfile.write(chunk)
                left -= len(chunk)


def main():
    if "--export" in sys.argv:
        return export()
    url = "http://127.0.0.1:%d/" % PORT
    try:
        server = ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
    except OSError:
        print("The labeller is already running: opening %s" % url)
        webbrowser.open(url)
        return
    server.daemon_threads = True
    have = sum(1 for c in clips() if video_path(c["name"]))
    print("Labeller: %s" % url)
    print("  clips: %d of %d saved in %s; the rest play from YouTube" % (have, len(clips()), CLIPS_DIR))
    print("  saving to %s" % TRUTH_DIR)
    print("Leave this window open while labelling. Ctrl-C (or close the window) to stop.")
    if "--no-open" not in sys.argv:
        threading.Timer(0.5, lambda: webbrowser.open(url)).start()
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\nStopped.")


if __name__ == "__main__":
    main()
