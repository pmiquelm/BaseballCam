#!/usr/bin/env python3
"""Measures where a saved clip really starts in its YouTube video, so streaming it lands on the same clip time.

    python3 Tools/Bench/align.py              every clip marked ? in clip0.tsv
    python3 Tools/Bench/align.py keR0 Tke     named clips (measured again if already known)

Clips saved before fetch.sh cut exactly begin at the keyframe before `start`, up to a few seconds early. This
matches the saved video against a 70 s stream window around `start`: motion over time (how much each frame
changes), confirmed by brightness-normalised picture similarity. Accurate to one frame at 30 fps. It refuses to
write anything when the match isn't clearly better than every other offset. Writes Tools/Bench/clip0.tsv.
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


def zc(xs):
    m = sum(xs) / len(xs)
    sd = math.sqrt(sum((x - m) ** 2 for x in xs) / len(xs)) or 1.0
    return [(x - m) / sd for x in xs]


def motion(fr):
    return [0.0] + [sum(abs(a - b) for a, b in zip(fr[i], fr[i - 1])) for i in range(1, len(fr))]


def align(c):
    path = bench.video_path(c["name"])
    if not path:
        raise bench.BenchError("%s isn't saved: nothing to align (streamed clips start exactly at start)" % c["name"])
    before = 15
    url = bench.stream_url(c["youtube"], "video", 360)
    old = thumbs(["-t", "40", "-i", path])
    new = thumbs(["-reconnect", "1", "-reconnect_streamed", "1", "-ss", "%.3f" % (c["start"] - before),
                  "-t", "70", "-i", url])
    if len(old) < 300 or len(new) < 900:
        raise bench.BenchError("couldn't read enough video (saved %d, stream %d frames)" % (len(old), len(new)))
    mo, mn = motion(old), motion(new)
    n = len(old) - 30
    a = zc(mo[30:30 + n])
    res = sorted(((sum(x * y for x, y in zip(a, zc(mn[30 + k:30 + k + n]))) / n, k)
                  for k in range(0, len(new) - n - 30)), reverse=True)
    best, k = res[0]
    second = next(s for s, j in res if abs(j - k) > 5)
    idx = range(30, 30 + n, 10)
    pix = sum(sum(x * y for x, y in zip(old[i], new[i + k])) / F for i in idx) / len(idx)
    clip0 = c["start"] - before + k / float(FPS)
    ok = best >= 0.6 and best - second >= 0.2 and pix >= 0.6
    how = "align (motion match %.2f, next best %.2f, picture %.2f)" % (best, second, pix)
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
            name, clip0, c["youtube"], c["start"], how, "" if ok else "  NOT CONFIDENT, not written"))
        if ok:
            done[name] = (clip0, how)
    if done:
        write(done)
        print("Wrote Tools/Bench/clip0.tsv (%d clip%s)" % (len(done), "" if len(done) == 1 else "s"))


if __name__ == "__main__":
    main()
