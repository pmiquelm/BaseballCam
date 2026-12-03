#!/usr/bin/env python3
"""The labelling page, served from this Mac: pick a clip from a list and everything loads; every change is saved
straight into Tools/Bench/truth/<clip>.json.

    python3 Tools/Bench/label.py            (or double-click Tools/Bench/Label.command in Finder)

It opens http://127.0.0.1:8765 in the browser. Leave the Terminal window open while labelling; close it (or
Ctrl-C) when done. Running it twice just opens the page again.

What it reads (the same places as fetch.sh and run.sh; override with the same environment variables):
- the clip list: Tools/Bench/clips.tsv
- videos: $CLIPS_DIR/<clip>.mp4 (default ~/DirectorLab/videos/clips)
- ground truth: Tools/Bench/truth/<clip>.json (written here)
- a draft for a clip without ground truth: the director's wide shots in the newest bench run
  ($BENCH_DIR/runs/*/<clip>/switches.json, default ~/DirectorLab/bench), as plays to check
- the pitch detector's proposals: $BENCH_DIR/pitches/<clip>.json (Tools/Bench/pitches.py)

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

REPO = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))
BENCH = os.path.join(REPO, "Tools", "Bench")
TRUTH_DIR = os.path.expanduser(os.environ.get("TRUTH_DIR", os.path.join(BENCH, "truth")))
CLIPS_DIR = os.path.expanduser(os.environ.get("CLIPS_DIR", "~/DirectorLab/videos/clips"))
BENCH_DIR = os.path.expanduser(os.environ.get("BENCH_DIR", "~/DirectorLab/bench"))
PORT = int(os.environ.get("LABEL_PORT", "8765"))


def clips():
    """The test set from clips.tsv, in its order."""
    out = []
    for line in open(os.path.join(BENCH, "clips.tsv"), encoding="utf-8"):
        line = line.rstrip("\n")
        if not line.strip() or line.startswith("#"):
            continue
        f = line.split("\t")
        f += [""] * (6 - len(f))
        name, youtube, start, duration, fmt, camera = f[:6]
        fps = int(fmt.split("p", 1)[1]) if re.match(r"^\d+p\d+$", fmt) else 30
        out.append({"name": name, "youtube": youtube, "start": float(start or 0), "duration": float(duration or 0),
                    "format": fmt, "fps": fps, "camera": camera})
    return out


def clip_names():
    return {c["name"] for c in clips()}


def video_path(name):
    for ext in ("mp4", "mov", "m4v"):
        p = os.path.join(CLIPS_DIR, "%s.%s" % (name, ext))
        if os.path.exists(p):
            return p
    return None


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


def draft_from_run(name):
    """Each stretch the director spent on the wide camera, as a play to check (the same as draft.py)."""
    run = newest_run(name)
    sw = read_json(os.path.join(run, "switches.json")) if run else None
    if not sw:
        return None
    cuts = sorted(sw.get("switches", []), key=lambda s: s["t"])
    plays = []
    for i, c in enumerate(cuts):
        if c.get("camera") != "wide":
            continue
        end = next((d["t"] for d in cuts[i + 1:] if d.get("camera") != "wide"), sw.get("duration", c["t"] + 10))
        plays.append({"start": round(c["t"], 1), "end": round(end, 1), "kind": "inPlay",
                      "note": "director: %s" % c.get("reason", ""), "checked": False})
    return {"clip": name, "complete": False, "plays": plays,
            "draftFrom": os.path.relpath(run, BENCH_DIR) if run.startswith(BENCH_DIR) else run}


def proposals(name):
    p = read_json(os.path.join(BENCH_DIR, "pitches", name + ".json"))
    return p if isinstance(p, dict) and isinstance(p.get("pitches"), list) else None


def summary(name):
    t = read_json(truth_path(name))
    if not t:
        return None
    pitches = t.get("pitches") or []
    return {"plays": len(t.get("plays") or []), "complete": bool(t.get("complete")),
            "toCheck": sum(1 for p in t.get("plays") or [] if p.get("checked") is False),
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
        if kind not in ("inPlay", "live", "walk", "unsure"):
            raise ValueError("unknown play kind %r" % kind)
        o = {"start": round(start, 1), "end": round(max(end, start), 1), "kind": kind}
        if p.get("note"):
            o["note"] = str(p["note"])
        if p.get("checked") is False and not out["complete"]:
            o["checked"] = False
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
        out["pitches"].append(o)
    out["pitches"].sort(key=lambda p: p["t"])
    return out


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
            if path in ("/", "/index.html"):
                body = open(os.path.join(BENCH, "label.html"), "rb").read()
                self.send_response(200)
                self.send_header("Content-Type", "text/html; charset=utf-8")
                self.send_header("Content-Length", str(len(body)))
                self.send_header("Cache-Control", "no-store")
                self.end_headers()
                self.wfile.write(body)
            elif path == "/api/clips":
                out = []
                for c in clips():
                    pr = proposals(c["name"])
                    out.append(dict(c, video=video_path(c["name"]) is not None, truth=summary(c["name"]),
                                    proposals=len(pr["pitches"]) if pr else None))
                self.send_json({"clips": out, "clipsDir": CLIPS_DIR})
            elif path.startswith("/api/clip/"):
                name = self.clip_from("/api/clip/")
                if name is None:
                    return
                truth = read_json(truth_path(name))
                draft = None
                if truth is None:
                    draft = draft_from_run(name)
                    truth = draft or {"clip": name, "complete": False, "plays": []}
                truth.setdefault("pitches", [])
                truth.setdefault("pitchesComplete", False)
                self.send_json({"truth": truth, "isDraft": draft is not None, "saved": draft is None
                                and os.path.exists(truth_path(name)), "proposals": proposals(name)})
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
    print("  clips: %d of %d downloaded, in %s" % (have, len(clips()), CLIPS_DIR))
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
