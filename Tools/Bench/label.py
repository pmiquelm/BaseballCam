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
"""
import glob
import json
import os
import re
import sys
import threading
import time
import webbrowser
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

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


def recorded_runs(name):
    """The recorded runs that have this clip's detection times, newest first."""
    runs = {}
    for r in recorded_results():
        if r["clip"] == name and "times" in r:
            run = runs.setdefault(r["run"], {"run": r["run"], "note": r["note"], "match": r["match"], "times": {}})
            if r["available"]:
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
    """Checks a truth file sent by the page and keeps only the known fields, rounded to 0.1 s (pitches 0.01 s)."""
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
        o = {"t": round(float(p["t"]), 2)}
        kind = p.get("kind", "pitch")
        if kind not in ("pitch", "warmup"):
            raise ValueError("unknown pitch kind %r" % kind)
        if kind != "pitch":
            o["kind"] = kind
        if p.get("from") == "detector":
            o["from"] = "detector"
        if p.get("windup") is not None:  # the pitcher's first move from set, before the ball reaches the plate
            w = round(float(p["windup"]), 2)
            if not 0 <= w < o["t"]:
                raise ValueError("windup %.2f isn't before the pitch at %.2f" % (w, o["t"]))
            o["windup"] = w
        if p.get("snapped"):  # the time was set on the exact frame, in the snap view
            o["snapped"] = True
        out["pitches"].append(o)
    out["pitches"].sort(key=lambda p: p["t"])
    return out


_FOCUS = {}


def focus_box(name):
    """Where pitcher, catcher and batter usually are in the frame (median role boxes in the newest bench run),
    as a crop (x, y, w, h) in 0-1 with a margin, so frame strips show the mound and the plate large. None
    without an analysis."""
    if name in _FOCUS:
        return _FOCUS[name]
    run = newest_run(name)
    path = os.path.join(run, "analysis.jsonl") if run else None
    box = None
    if path and os.path.exists(path):
        roles = {"P": [], "C": [], "B": []}
        for i, line in enumerate(open(path, encoding="utf-8")):
            if i % 5:
                continue
            for b in json.loads(line).get("features", {}).get("personBoxes", []):
                if b.get("role") in roles:
                    roles[b["role"]].append((b["x"], b["y"], b["x"] + b["w"], b["y"] + b["h"]))
        meds = []
        for r in roles.values():
            if len(r) >= 20:
                meds.append(tuple(sorted(v[k] for v in r)[len(r) // 2] for k in range(4)))
        if len(meds) >= 2:
            x0, y0 = min(m[0] for m in meds), min(m[1] for m in meds)
            x1, y1 = max(m[2] for m in meds), max(m[3] for m in meds)
            w, h = x1 - x0, y1 - y0
            w, h = max(w * 1.6, 0.25), max(h * 1.5, 0.25)
            w = max(w, h * 9 / 16 * 1.0)  # keep it from getting too tall and thin
            cx, cy = (x0 + x1) / 2, (y0 + y1) / 2
            w, h = min(w, 1.0), min(h, 1.0)
            box = (min(max(0.0, cx - w / 2), 1 - w), min(max(0.0, cy - h / 2), 1 - h), w, h)
    _FOCUS[name] = box
    return box


def frame_strip(name, src, t0, step, n, cols, width, crop):
    """n frames from clip time t0, step s apart, tiled cols wide, as one JPEG."""
    import subprocess
    m = bench.media(name, "video", src)
    if m.startswith("http") and "#t=" in m:
        url, frag = m.split("#t=", 1)
        a = float(frag.split(",")[0])
        inp = ["-reconnect", "1", "-reconnect_streamed", "1", "-ss", "%.3f" % (a + t0), "-i", url]
    else:
        inp = ["-ss", "%.3f" % t0, "-i", m]
    vf = []
    box = focus_box(name) if crop else None
    if box:
        vf.append("crop=iw*%.4f:ih*%.4f:iw*%.4f:ih*%.4f" % (box[2], box[3], box[0], box[1]))
    rows = (n + cols - 1) // cols
    vf += ["fps=%.4f" % (1.0 / step), "scale=%d:-2" % width, "tile=%dx%d:padding=2" % (cols, rows)]
    cmd = [bench.FFMPEG, "-nostdin", "-v", "error"] + inp + ["-t", "%.3f" % (n * step + 0.05), "-an",
           "-vf", ",".join(vf), "-frames:v", "1", "-q:v", "4", "-f", "image2", "-c:v", "mjpeg", "-"]
    try:
        r = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=90)
    except subprocess.TimeoutExpired:
        raise bench.BenchError("ffmpeg took over 90 s for the frames")
    if not r.stdout:
        raise bench.BenchError(r.stderr.decode(errors="replace").strip()[-300:] or "ffmpeg made no image")
    return r.stdout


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
                self.send_json({"results": recorded_results(), "clips": [dict(c, set=bench.split().get(c["name"], "tune"))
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
                shots = director_shots(name)
                self.send_json({"truth": truth, "saved": saved is not None, "guesses": len(guesses),
                                "director": [{"start": g["start"], "end": g["end"]} for g in guesses] or None
                                if shots is None else shots, "proposals": proposals(name),
                                "runs": recorded_runs(name), "plausible": pitches.plausible_sections(name)})
            elif path.startswith("/frames/"):
                name = self.clip_from("/frames/")
                if name is None:
                    return
                from urllib.parse import parse_qs
                q = {k: v[0] for k, v in parse_qs(self.path.split("?", 1)[1] if "?" in self.path else "").items()}
                n = max(1, min(48, int(q.get("n", 24))))
                body = frame_strip(name, q.get("src") or None, max(0.0, float(q.get("t0", 0))),
                                   max(0.005, float(q.get("step", 0.1))), n, max(1, min(12, int(q.get("cols", 8)))),
                                   max(80, min(640, int(q.get("w", 240)))), q.get("crop", "1") == "1")
                self.send_response(200)
                self.send_header("Content-Type", "image/jpeg")
                self.send_header("Content-Length", str(len(body)))
                self.send_header("Cache-Control", "max-age=3600")
                self.end_headers()
                self.wfile.write(body)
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
