#!/usr/bin/env python3
"""Measures where a saved clip really starts in its YouTube video, so streaming it lands on the same clip time.

    python3 Tools/Bench/align.py              every clip marked ? in clip0.tsv
    python3 Tools/Bench/align.py keR0 Tke     named clips (measured again if already known)

Clips saved before fetch.sh cut exactly begin at the keyframe before `start`, up to a few seconds early. This
matches the saved video against a 70 s stream window around `start`: where each frame changes from the one before
(brightness-normalised thumbnails, at two sizes), over every offset the cut allows. Accurate to about a frame at
30 fps. It writes nothing unless one size clearly beats every other offset or both sizes agree. Writes Tools/Bench/clip0.tsv.
"""
import math
import os
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import bench  # noqa: E402

FPS = 30
W, H = 32, 18
F = W * H


def thumbs(args):
    cmd = [bench.FFMPEG, "-nostdin", "-v", "error"] + args + [
        "-an", "-vf", "fps=%d,scale=%d:%d,format=gray" % (FPS, W, H), "-f", "rawvideo", "-"]
    d = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE).stdout
    out = []
    for i in range(0, len(d) - F + 1, F):
        f = d[i:i + F]
        m = sum(f) / F
        sd = math.sqrt(sum((x - m) ** 2 for x in f) / F) or 1.0
        out.append([(x - m) / sd for x in f])
    return out


def deriv(fr):
    """Frame-to-frame change, pixel by pixel: where things move, not just how much."""
    return [None] + [[a - b for a, b in zip(fr[i], fr[i - 1])] for i in range(1, len(fr))]


def match(old, new, before, step=3):
    """Correlation of the saved clip's pixel changes with the stream's, at each offset the cut allows (the clip
    starts up to `before` s before `start`, never more than 2 s after). Returns [(score, frames)], best first."""
    do, dn = deriv(old), deriv(new)
    idx = list(range(30, len(old) - 1, step))
    no = math.sqrt(sum(sum(x * x for x in do[i]) for i in idx)) or 1.0
    res = []
    for k in range(0, min(len(new) - idx[-1] - 1, (before + 2) * FPS)):
        dot = sum(sum(a * b for a, b in zip(do[i], dn[i + k])) for i in idx)
        nn = math.sqrt(sum(sum(x * x for x in dn[i + k]) for i in idx)) or 1.0
        res.append((dot / (no * nn), k))
    return sorted(res, reverse=True)


def align(c):
    global W, H, F
    path = bench.video_path(c["name"])
    if not path:
        raise bench.BenchError("%s isn't saved: nothing to align (streamed clips start exactly at start)" % c["name"])
    before = 15
    url = bench.stream_url(c["youtube"], "video", 360)
    found = []
    for W, H in ((32, 18), (64, 36)):
        F = W * H
        old = thumbs(["-t", "40", "-i", path])
        new = thumbs(["-reconnect", "1", "-reconnect_streamed", "1", "-ss", "%.3f" % (c["start"] - before),
                      "-t", "70", "-i", url])
        if len(old) < 300 or len(new) < 900:
            raise bench.BenchError("couldn't read enough video (saved %d, stream %d frames)" % (len(old), len(new)))
        res = match(old, new, before)
        best, k = res[0]
        second = next(s for s, j in res if abs(j - k) > 2)
        found.append((best, second, k, W))
    ks = [k for _, _, k, _ in found]
    # Confident when one resolution clearly beats every other offset, or both resolutions agree to a frame.
    clear = [f for f in found if f[0] >= 0.15 and f[0] >= 2 * f[1]]
    ok = bool(clear) or abs(ks[0] - ks[1]) <= 1
    k = (clear[-1] if clear else found[-1])[2]
    clip0 = c["start"] - before + k / float(FPS)
    how = "align (motion pattern %s)" % ", ".join("%dpx %.2f vs %.2f" % (w, b, s) for b, s, _, w in found)
    return clip0, ok, how


def write(results):
    path = os.path.join(bench.BENCH, "clip0.tsv")
    lines = open(path, encoding="utf-8").read().split("\n")
    seen = set()
    for i, line in enumerate(lines):
        name = line.split("\t")[0]
        if name in results and not line.startswith("#"):
            lines[i] = "%s\t%.3f\t%s" % (name, results[name][0], results[name][1])
            seen.add(name)
    for name, (v, how) in results.items():
        if name not in seen:
            lines.insert(len(lines) - 1 if lines and lines[-1] == "" else len(lines), "%s\t%.3f\t%s" % (name, v, how))
    with open(path, "w", encoding="utf-8") as f:
        f.write("\n".join(lines))


def main():
    names = sys.argv[1:] or [c["name"] for c in bench.clips() if not c["exact"]]
    done = {}
    for name in names:
        try:
            c = bench.clip(name)
            clip0, ok, how = align(c)
        except bench.BenchError as e:
            print("%s: %s" % (name, e))
            continue
        print("%s: clip 0 = %.3f s into %s (start %.0f) - %s%s" % (
            name, clip0, c["youtube"], c["start"], how, "" if ok else "  NOT CONFIDENT, not written"), flush=True)
        if ok:
            done[name] = (clip0, how)
    if done:
        write(done)
        print("Wrote Tools/Bench/clip0.tsv (%d clip%s)" % (len(done), "" if len(done) == 1 else "s"))


if __name__ == "__main__":
    main()
