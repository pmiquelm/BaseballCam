#!/usr/bin/env python3
"""Finds the pitcher from the whole clip, instead of believing the analysis's "P" (wrong on 4 of the 32 clips and missing on 1).

    python3 Tools/Bench/mound.py people [clip ...]    everybody in the picture, every 3 s
    python3 Tools/Bench/mound.py places [clip ...]    body and motion at each place where the pitcher could be standing
    python3 Tools/Bench/mound.py choose [clip ...]    scores the places and keeps the best: ~/DirectorLab/bench/pitcher/found/<clip>.json

A place is somewhere people often stand: the detections of `people` and of the analysis, grouped (each corrected for the
camera's movement). Every place is then read as if it were the mound, and scored by what only a pitcher does there: a
delivery, again and again, by the delivery model learned on the other clips; and a sound at the plate at the same delay
after each. No marks are read."""
import json
import math
import os
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import bench
import signals as S

DIR = os.path.join(bench.BENCH_DIR, "pitcher")
MOST = 6           # places tried per clip


def median(v):
    return sorted(v)[len(v) // 2]


def people(name):
    """[(t, x, feet, height)] in the camera's usual place, the seconds looked at, and the camera's moves."""
    lines = open(os.path.join(DIR, "people", name + ".jsonl"), encoding="utf-8").read().splitlines()
    moves = json.loads(lines[0])["moves"]
    out, seen = [], 0
    for line in lines[1:]:
        d = json.loads(line)
        dx, dy = ([(0, 0)] + [m[1:] for m in moves if m[0] <= d["t"]])[-1]
        seen += 1
        out += [(d["t"], x + w / 2 - dx, y + h - dy, h) for x, y, w, h, _ in d["p"]]
    return out, seen, moves


def analysed(name, moves):
    """The same from the analysis, every 3 s, with its roles."""
    import pitches
    out, path, last = [], pitches.analysis_path(name), -9
    for line in open(path, encoding="utf-8") if path else []:
        d = json.loads(line)
        if d["t"] - last < 3:
            continue
        last = d["t"]
        dx, dy = ([(0, 0)] + [m[1:] for m in moves if m[0] <= d["t"]])[-1]
        out += [(d["t"], p["x"] + p["w"] / 2 - dx, p["y"] + p["h"] - dy, p["h"], p["role"])
                for p in d["features"].get("personBoxes", [])]
    return out


def near(p, q, x, y, h):
    """Standing where p does, within x and y of its heights, and about as tall."""
    return abs(q[1] - p[1]) < x * p[3] and abs(q[2] - p[2]) < y * p[3] and 1 / h < q[3] / p[3] < h


def places(name):
    """[(x, feet, height, share of the time)] most used first, and the plate group's (x, feet, height) or None."""
    own, seen, moves = people(name)
    theirs = analysed(name, moves)
    plate = [p for p in theirs if p[4] in "UC"]
    home = None
    if len(plate) > 0.1 * seen:
        us = [p for p in plate if p[4] == "U"] or plate
        home = tuple(median([p[i] for p in us]) for i in (1, 2, 3))
    left, out = own + [p[:4] for p in theirs], []
    while left and len(out) < 40:
        best = max(left, key=lambda p: sum(near(p, q, 0.35, 0.25, 1.33) for q in left))
        group = [q for q in left if near(best, q, 0.5, 0.35, 1.5)]
        left = [q for q in left if not near(best, q, 0.5, 0.35, 1.5)]
        share = len(set(int(q[0] / 3) for q in group)) / float(seen)
        if share < 0.04:
            break
        out.append(tuple(round(median([q[i] for q in group]), 4) for i in (1, 2, 3)) + (round(share, 3),))
    return out, home


def possible(p, home):
    """The camera stands behind the plate: the pitcher is farther away, so smaller and higher in the picture."""
    return home is None or (p[2] < 0.72 * home[2] and p[1] < home[1] - 0.1 * home[2])


def tries(name):
    """The places worth reading: often used, farther than the plate, and not far to the side."""
    all_, home = places(name)
    ps = [p for p in all_ if possible(p, home) and -0.02 < p[0] < 1.02]
    x = home[0] if home else 0.5
    ps.sort(key=lambda p: -(p[3] - 0.4 * abs(p[0] - x)))
    return ps[:MOST], home


def read_places(name, lab):
    out = os.path.join(DIR, "places", name)
    if os.path.exists(os.path.join(out, "tried.json")):
        return
    ps, home = tries(name)
    if not ps:
        return
    os.makedirs(out, exist_ok=True)
    subprocess.check_call([lab, "places", bench.video_path(name), "--places", ";".join("%.4f,%.4f,%.4f" % p[:3] for p in ps),
                           "--out", out])
    with open(os.path.join(out, "tried.json"), "w") as f:
        json.dump({"places": ps, "home": home}, f)


def heard(name):
    models = S.models_for(name)
    ps = S.pops(S.heard(name, "files"), models)
    return sorted(p["t"] for p in ps or [] if p["score"] >= S.TRUSTED["pop"])


def evidence(name, i, sounds):
    """What place i looks like as a mound: {clear: how much its clearest deliveries look like one, sound: how much more often
    than by chance a sharp sound follows them at one delay, here: share of time a body was read}."""
    import bisect
    tr = S.in_spreads(S.read_tracks(os.path.join(DIR, "places", name, "place%d.jsonl" % i)))
    here = sum(tr["here"]) / len(tr["here"])
    ps = [(v, t) for v, t in S.peaks(S.curve(S.models_for(name)["delivery"], tr), 8.0)][:15]
    best, end = 0.0, len(tr["here"]) / float(S.GRID)
    if sounds:
        hit = lambda t: bisect.bisect_right(sounds, t + 0.15) > bisect.bisect_left(sounds, t - 0.15)
        chance = sum(hit(k * 0.5) for k in range(int(end * 2))) / (end * 2)
        best = max(sum(hit(t + d / 20.0) for _, t in ps) / float(len(ps)) for d in range(-2, 13)) - chance
    return {"clear": round(sum(v for v, _ in ps[:10]) / 10, 2), "sound": round(best, 2), "here": round(here, 2)}


def main():
    what, names = sys.argv[1], sys.argv[2:] or [r.split("\t")[0] for r in open(os.path.join(bench.BENCH, "clips.tsv")) if r[:1] not in "#\n"]
    lab = os.environ.get("LAB") or os.path.join(bench.BENCH_DIR, "..", "bin", "directorlab")
    for n in names:
        if what == "people":
            out = os.path.join(DIR, "people", n + ".jsonl")
            if not os.path.exists(out):
                subprocess.check_call([lab, "people", bench.video_path(n), "--every", "3", "--out", out])
        elif what == "places":
            read_places(n, lab)
        elif what == "choose":
            j = json.load(open(os.path.join(DIR, "places", n, "tried.json")))
            snd = heard(n)
            print(n, j["home"])
            for i, p in enumerate(j["places"]):
                print("   ", i, p, evidence(n, i, snd))


if __name__ == "__main__":
    main()
