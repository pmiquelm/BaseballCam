#!/usr/bin/env python3
"""Teaches the app which pitches lead to a play worth the wide shot (BaseballCam/Shared/PlayJudge.swift).

    python3 Tools/Bench/plays.py train [--runs <folder>] [--check]

For every marked pitch it describes the 2.5 s after the ball reached the plate with the numbers the auto director's analysis
already has (analysis.jsonl of a bench run): how much of the picture moves, how fast people run, whether the batter left the
plate and the pitcher the mound. A logistic regression learns from them which pitches were followed by a ball in play, a steal
or a wild pitch. Walks count neither way: cutting to wide there is fine too. It writes play_model.json: one model from all the
clips, for the app, and one for each clip that never saw it, for a fair score.

Only training happens here. The calls are made, and scored, by the Swift code the phone runs: `directorlab plays`.
--check prints how well the clips' own models tell their pitches apart."""
import argparse
import glob
import json
import math
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import bench      # noqa: E402

OUT = os.path.join(HERE, "play_model.json")
WANTED = ("inPlay", "steal", "wildPitch")
AFTER, BEFORE = 2.5, 3.0      # s looked at after the ball reached the plate, and before it for comparison
L2 = 3.0
CUT = 1 / 3.0                 # open wide from this chance on: a false cut is half as bad as a missed play (the owner's choice, Jan 1, 2027)


def mean(v):
    return sum(v) / len(v) if v else 0.0


def percentile(v, q):
    """Between the two nearest, as numpy's."""
    s = sorted(v)
    x = (len(s) - 1) * q
    i = int(x)
    return s[i] + (s[min(i + 1, len(s) - 1)] - s[i]) * (x - i)


def describe(frames, t):
    """The numbers for a pitch at t, or None. Must stay the same as PlayJudge.describe in Swift. frames: sorted features."""
    before = [f for f in frames if t - BEFORE - 1e-6 <= f["hostTime"] < t - 0.5 - 1e-6]
    after = [f for f in frames if t - 1e-6 <= f["hostTime"] < t + AFTER - 1e-6]
    if not before or not after:
        return None
    end = [f for f in after if f["hostTime"] >= t + AFTER - 0.5 - 1e-6] or after[-1:]
    active = lambda v: mean([f["wideActiveFraction"] for f in v])
    motion = lambda v: mean([f["wideMotion"] for f in v])
    a0, m0 = active(before) + 0.004, motion(before) + 0.001
    x, last = [], active(before)
    for k in range(5):
        part = [f for f in after if k * 0.5 - 1e-6 <= f["hostTime"] - t < k * 0.5 + 0.5 - 1e-6]
        last = active(part) if part else last
        x.append(math.log((last + 0.002) / a0))
    x += [math.log((motion(after) + 0.0005) / m0), math.log((motion(end) + 0.0005) / m0)]
    speed = lambda v: min(5.0, percentile([f["maxPersonSpeed"] for f in v], 0.8))
    share = lambda v, k: mean([1.0 if f.get("scene", {}).get(k) else 0.0 for f in v])
    top = lambda k: min(4.0, max(f.get("scene", {}).get(k) or 0.0 for f in after))
    return x + [speed(after), speed(before), min(3.0, mean([f["movers"] for f in after])),
                share(end, "batterAtPlate") - share(before, "batterAtPlate"), share(end, "pitcherOnMound") - share(before, "pitcherOnMound"),
                top("batterSpeed"), top("pitcherSpeed")]


def play_of(truth, t):
    """The play a pitch led to. Some starts are marked up to 2 s before their pitch."""
    for p in truth["plays"]:
        if -2.6 <= p["start"] - t <= 4 and p["kind"] != "pickoff":
            return p["kind"]
    return None


def solve(a, b):
    n = len(b)
    m = [r[:] + [v] for r, v in zip(a, b)]
    for i in range(n):
        p = max(range(i, n), key=lambda r: abs(m[r][i]))
        m[i], m[p] = m[p], m[i]
        for r in range(i + 1, n):
            k = m[r][i] / m[i][i]
            for c in range(i, n + 1):
                m[r][c] -= k * m[i][c]
    x = [0.0] * n
    for i in reversed(range(n)):
        x[i] = (m[i][n] - sum(m[i][c] * x[c] for c in range(i + 1, n))) / m[i][i]
    return x


def learn(xs, ys):
    n = len(xs[0])
    mid = [mean([x[j] for x in xs]) for j in range(n)]
    wide = [math.sqrt(mean([(x[j] - mid[j]) ** 2 for x in xs])) + 1e-6 for j in range(n)]
    z = [[(x[j] - mid[j]) / wide[j] for j in range(n)] + [1.0] for x in xs]
    w = [0.0] * (n + 1)
    for _ in range(30):
        g = [L2 * v for v in w[:-1]] + [0.0]
        h = [[(L2 if i == j and i < n else 0.0) + (1e-6 if i == j else 0.0) for j in range(n + 1)] for i in range(n + 1)]
        for r, y in zip(z, ys):
            p = 1 / (1 + math.exp(-sum(a * b for a, b in zip(w, r))))
            for i in range(n + 1):
                g[i] += (p - y) * r[i]
                for j in range(n + 1):
                    h[i][j] += p * (1 - p) * r[i] * r[j]
        w = [a - b for a, b in zip(w, solve(h, g))]
    # As weights on the numbers themselves.
    weights = [w[j] / wide[j] for j in range(n)]
    return {"weights": [round(v, 6) for v in weights], "bias": round(w[n] - sum(a * b for a, b in zip(weights, mid)), 6)}


def chance(model, x):
    return 1 / (1 + math.exp(-(model["bias"] + sum(a * b for a, b in zip(model["weights"], x)))))


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("what", choices=["train"])
    ap.add_argument("--runs", help="a bench run's folder (default: the newest)")
    ap.add_argument("--field", help="learn from what FieldSight saw instead (<clip>.json.field.jsonl in these folders, one folder per reading)")
    ap.add_argument("--out", default=OUT)
    ap.add_argument("--check", action="store_true")
    a = ap.parse_args()
    runs = "" if a.field else a.runs or max(glob.glob(os.path.join(bench.BENCH_DIR, "runs", "*")), key=os.path.getmtime)
    folders = [os.path.expanduser(f) for f in a.field.split(",")] if a.field else []
    sources = lambda clip: [os.path.join(f, clip + ".json.field.jsonl") for f in folders] or [os.path.join(runs, clip, "analysis.jsonl")]
    global L2
    L2 *= max(1, len(folders))          # the same pitches again aren't more of them
    rows = []
    for path in sorted(glob.glob(os.path.join(HERE, "truth", "*.json"))):
        with open(path, encoding="utf-8") as f:
            truth = json.load(f)
        if not (truth.get("complete") and truth.get("pitchesComplete")):
            continue
        for path in sources(truth["clip"]):
            with open(path, encoding="utf-8") as f:
                lines = [json.loads(line) for line in f]
            frames = [dict(r["features"], hostTime=r["t"]) for r in lines]
            for p in truth["pitches"]:
                kind = play_of(truth, p["t"])
                x = describe(frames, p["t"])
                if p.get("kind") != "warmup" and kind != "walk" and kind != "unsure" and x:
                    rows.append((truth["clip"], p["t"], kind, x))
    clips = sorted({r[0] for r in rows})
    teach = lambda rs: learn([r[3] for r in rs], [1.0 if r[2] in WANTED else 0.0 for r in rs])
    models = {c: teach([r for r in rows if r[0] != c]) for c in clips}
    models["all"] = teach(rows)
    with open(a.out, "w", encoding="utf-8") as f:
        json.dump({"cut": round(CUT, 4), "run": "FieldSight" if folders else os.path.basename(runs.rstrip("/")), "pitches": len(rows), "plays": sum(r[2] in WANTED for r in rows), "models": models},
                  f, sort_keys=True, indent=1)
        f.write("\n")
    print("Learned from %d pitches in %d clips, %d followed by a play: %s" % (len(rows), len(clips), sum(r[2] in WANTED for r in rows), a.out))
    if a.check:
        said = [(chance(models[c], x), c, t, kind) for c, t, kind, x in rows]
        for kind in WANTED:
            mine = [s for s in said if s[3] == kind]
            print("  %s: %d of %d" % (kind, sum(s[0] >= CUT for s in mine), len(mine)))
        print("  no play: %d of %d opened wide" % (sum(s[0] >= CUT for s in said if s[3] is None), sum(s[3] is None for s in said)))


if __name__ == "__main__":
    main()
