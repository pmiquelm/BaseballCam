#!/usr/bin/env python3
"""Finds the pitcher from the whole clip, instead of believing the analysis's "P" (wrong on 4 of the 32 clips and missing on 1).

    python3 Tools/Bench/mound.py find [clip ...]      all four steps below for clips that haven't been looked at (~5 min each)
    python3 Tools/Bench/mound.py people [clip ...]    everybody in the picture, every 3 s
    python3 Tools/Bench/mound.py places [clip ...]    body and motion at each place where the pitcher could be standing
    python3 Tools/Bench/mound.py choose [clip ...]    scores the places and keeps the best: ~/DirectorLab/bench/pitcher/found/<clip>.json
    python3 Tools/Bench/mound.py live [clip ...]      what it would have chosen every 30 s from what came before; reads the
                                                      places that only looked likely early on too (~2 min each)
    python3 Tools/Bench/mound.py scan [clip ...]      a new pitch scan where the pitcher is surely not the analysis's

A place is somewhere people often stand: the detections of `people` and of the analysis, grouped (each corrected for the
camera's movement). Every place is then read as if it were the mound, and scored by what only a pitcher does there: a
delivery, again and again, by the delivery model learned on the other clips; and a sound at the plate at the same delay
after each. No marks are read."""
import bisect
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


def look(name, lab):
    out = os.path.join(DIR, "people", name + ".jsonl")
    if not os.path.exists(out):
        os.makedirs(os.path.dirname(out), exist_ok=True)
        subprocess.check_call([lab, "people", bench.video_path(name), "--every", "3", "--out", out])


def everybody(name):
    """(people(), analysed(), seconds looked at)"""
    own, seen, moves = people(name)
    return own, analysed(name, moves), seen


def places(name, until=None, who=None):
    """[(x, feet, height, share of the time)] most used first, and the plate group's (x, feet, height) or None.
    until: from what was seen before this time only."""
    own, theirs, seen = who or everybody(name)
    if until:
        own, theirs, seen = [p for p in own if p[0] < until], [p for p in theirs if p[0] < until], until / 3.0
    plate = [p for p in theirs if p[4] in "UC"]
    home = None
    if len(plate) > 0.1 * seen:
        us = [p for p in plate if p[4] == "U"] or plate
        home = tuple(median([p[i] for p in us]) for i in (1, 2, 3))
    who, out = own + [p[:4] for p in theirs], []
    order = sorted(range(len(who)), key=lambda i: who[i][1])      # by x, so that only the ones close by are compared
    xs, there = [who[i][1] for i in order], [True] * len(who)
    close = []                                                     # for each, everybody standing where they do
    for p in who:
        a, b = bisect.bisect_left(xs, p[1] - 0.35 * p[3] - 1e-9), bisect.bisect_right(xs, p[1] + 0.35 * p[3] + 1e-9)
        close.append([i for i in order[a:b] if near(p, who[i], 0.35, 0.25, 1.33)])
    count = [len(c) for c in close]
    while any(there) and len(out) < 40:
        best = who[max((i for i in range(len(who)) if there[i]), key=lambda i: count[i])]
        group = [i for i in range(len(who)) if there[i] and near(best, who[i], 0.5, 0.35, 1.5)]
        for i in group:
            there[i] = False
        gone = set(group)
        for i in range(len(who)):
            if there[i] and not gone.isdisjoint(close[i]):
                count[i] = sum(there[j] for j in close[i])
        group = [who[i] for i in group]
        share = len(set(int(q[0] / 3) for q in group)) / float(seen)
        if share < 0.04:
            break
        out.append(tuple(round(median([q[i] for q in group]), 4) for i in (1, 2, 3)) + (round(share, 3),))
    return out, home


def possible(p, home):
    """The camera stands behind the plate: the pitcher is farther away, so smaller and higher in the picture."""
    return home is None or (p[2] < 0.72 * home[2] and p[1] < home[1] - 0.1 * home[2])


def tries(name, until=None, who=None):
    """The places worth reading: often used, farther than the plate, and not far to the side."""
    all_, home = places(name, until, who)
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


def evidence(name, tr, sounds, until=None):
    """What a place whose tracks are tr looks like as a mound: {clear: how much its clearest deliveries look like one, sound: how much more often
    than by chance a sharp sound follows them at one delay, here: share of time a body was read}."""
    part = min(1.0, (until or 600) / 600.0)       # fewer deliveries to expect
    if until:
        tr, sounds = dict((c, v[:int(until * S.GRID)]) for c, v in tr.items()), [t for t in sounds if t < until]
    tr = S.in_spreads(dict(tr))
    here = sum(tr["here"]) / len(tr["here"])
    ps = [(v, t) for v, t in S.peaks(S.curve(S.models_for(name)["delivery"], tr), 8.0)][:max(4, int(15 * part))]
    top = [v for v, _ in ps[:max(3, int(10 * part + 0.5))]]
    best, end = 0.0, len(tr["here"]) / float(S.GRID)
    if sounds and ps:
        hit = lambda t: bisect.bisect_right(sounds, t + 0.15) > bisect.bisect_left(sounds, t - 0.15)
        chance = sum(hit(k * 0.5) for k in range(int(end * 2))) / (end * 2)
        best = max(sum(hit(t + d / 20.0) for _, t in ps) / float(len(ps)) for d in range(-2, 13)) - chance
    return {"clear": round(sum(top) / max(1, len(top)), 2), "sound": round(best, 2), "here": round(here, 2)}


def grade(e):
    """The analysis's own pitcher gets a point: it is right on most cameras, and this decides where little else does.
    Deliveries count for as much of the time as a body could be read there: a place seen now and then looks wild when it is."""
    return e["clear"] * e["here"] + 4 * e["sound"] + 2 * e["share"] + (1 if e["analysis"] else 0)


def alike(p, q):
    """The same place, or as good as."""
    return near((0,) + tuple(p[:3]), (0,) + tuple(q[:3]), 0.5, 0.35, 1.5)


def live(name, lab):
    """[(second, place)]: the choice every 30 s, judged by what came before. Every likely place is read all along, as it would be
    in a live game. Prints + where that is the whole clip's choice."""
    right = json.load(open(os.path.join(DIR, "found", name + ".json")))["place"]
    who, folder, early = everybody(name), os.path.join(DIR, "places", name), os.path.join(DIR, "places-early", name)
    known = [tuple(p[:3]) for p in json.load(open(os.path.join(folder, "tried.json")))["places"]]
    times = [30 * k for k in range(1, 7)] + [60 * k for k in range(4, 11)]
    likely = dict((t, tries(name, t, who)[0]) for t in times)
    if not os.path.exists(os.path.join(early, "tried.json")):
        more = []
        for p in (p for t in times for p in likely[t]):
            if not any(alike(q, p) for q in known + more):
                more.append(tuple(p[:3]))
        os.makedirs(early, exist_ok=True)
        if more:
            subprocess.check_call([lab, "places", bench.video_path(name), "--places",
                                   ";".join("%.4f,%.4f,%.4f" % p for p in more), "--out", early])
        with open(os.path.join(early, "tried.json"), "w") as f:
            json.dump(more, f)
    more = [tuple(p) for p in json.load(open(os.path.join(early, "tried.json")))]
    read = [(p, S.read_tracks(os.path.join(d, "place%d.jsonl" % i))) for d, ps in ((folder, known), (early, more)) for i, p in enumerate(ps)]
    sounds, theirs, out = heard(name), [(q[0],) + q[1:] for q in who[1] if q[4] == "P"], []
    for t in times:
        box = [q for q in theirs if q[0] < t]
        box = (0,) + tuple(median([q[i] for q in box]) for i in (1, 2, 3)) if len(box) >= 4 else None
        best = []
        for p, tr in read:
            if any(alike(p, q) for q in likely[t]):
                here = len(set(int(q[0] / 3) for q in who[0] + who[1] if q[0] < t and near((0,) + p, q, 0.5, 0.35, 1.5))) / (t / 3.0)
                own = bool(box) and near((0,) + p, box, 0.6, 0.5, 1.4)
                best.append((grade(dict(evidence(name, tr, sounds, t), share=here, analysis=own)), p))
        out.append((t, max(best)[1] if best else None))
    print("%-5s %s" % (name, " ".join("%d%s" % (t, "-" if not p else "+" if alike(right, p) else "x") for t, p in out)), flush=True)
    return out


def box_of(rs):
    return [median([r[i] for r in rs]) for i in range(4)]


def analysis_boxes(name):
    """{role: its median box} from the analysis, where the role was seen at all often."""
    import pitches
    got, path = {}, pitches.analysis_path(name)
    for k, line in enumerate(open(path, encoding="utf-8") if path else []):
        if k % 3 == 0:
            for p in json.loads(line)["features"].get("personBoxes", []):
                if p["role"] in "PCBU":
                    got.setdefault(p["role"], []).append((p["x"], p["y"], p["w"], p["h"]))
    return dict((k, box_of(v)) for k, v in got.items() if len(v) >= 20)


def regions(x, feet, h, plates):
    """The parts of the picture a pitch scan reads, as PitchScan.swift works them out, for a pitcher standing at x."""
    p = (x - 0.22 * h, feet - h, 0.44 * h, h)
    u = (min(b[0] for b in plates), min(b[1] for b in plates), max(b[0] + b[2] for b in plates), max(b[1] + b[3] for b in plates))
    w, t = u[2] - u[0], u[3] - u[1]

    def inside(a, b, c, d):
        a, b, c, d = max(0.0, a), max(0.0, b), min(1.0, c), min(1.0, d)
        return [round(v, 4) for v in (a, b, c - a, d - b)]
    return {"mound": inside(x - 0.9 * h, p[1] - 0.35 * h, x + 0.9 * h, p[1] + 1.25 * h),
            "plate": inside(u[0] - 0.2 * w, u[1] - 0.15 * t, u[2] + 0.2 * w, u[3] + 0.15 * t),
            "corridor": inside(min(p[0], u[0]) - 0.5 * h, p[1] - 0.3 * h, max(p[0] + p[2], u[2]) + 0.5 * h, u[1] + 0.75 * t),
            "pitcherHeight": round(h, 4)}


def choose(name):
    """Scores the places tried and writes the best with its regions. Also says whether the analysis had the same place."""
    j = json.load(open(os.path.join(DIR, "places", name, "tried.json")))
    snd, roles = heard(name), analysis_boxes(name)
    old, plates = roles.pop("P", None), list(roles.values())

    def same(x, feet, h):
        return bool(old) and abs(old[0] + old[2] / 2 - x) < 0.6 * h and abs(old[1] + old[3] - feet) < 0.5 * h and 0.71 < old[3] / h < 1.4
    every = [dict(evidence(name, S.read_tracks(os.path.join(DIR, "places", name, "place%d.jsonl" % i)), snd), place=p[:3], share=p[3], analysis=same(*p[:3])) for i, p in enumerate(j["places"])]
    every.sort(key=lambda e: -grade(e))
    best = every[0]
    x, feet, h = best["place"]
    # Behind a net at night hardly anybody is seen, and whoever is found may be an umpire: better to say so.
    sure = best["here"] >= 0.5 and best["share"] >= 0.15
    out = {"place": best["place"], "sure": sure, "grade": round(grade(best), 2), "second": round(grade(every[1]), 2) if every[1:] else None,
           "same": best["analysis"], "tried": every}
    if not plates:   # the analysis saw nobody at the plate either: whoever stands nearer the camera, below the pitcher
        near_ = [p for p in places(name)[0] if p[2] > 1.4 * h and p[1] > feet + 0.5 * h and abs(p[0] - x) < 0.25]
        if near_:
            a, b, c, _ = max(near_, key=lambda p: p[3])
            plates = [[a - 0.6 * c, b - c, 1.2 * c, c]]
    if plates:
        out.update(regions(x, feet, h, plates))
    os.makedirs(os.path.join(DIR, "found"), exist_ok=True)
    with open(os.path.join(DIR, "found", name + ".json"), "w") as f:
        json.dump(out, f, indent=1)
    print("%-5s %s grade %5.2f, next %s, %s%s" % (name, best["place"], out["grade"], out["second"],
                                                  "as the analysis" if best["analysis"] else "NEW", "" if sure else ", UNSURE"))
    for e in every:
        print("      ", e)


def scan(name, lab):
    """The wide pitch scan of the place found, where the analysis had another (or none)."""
    found = os.path.join(DIR, "found", name + ".json")
    j, out = json.load(open(found)), os.path.join(DIR, "scan", name)
    if j["same"] or not j["sure"] or "mound" not in j or os.path.exists(out):
        return
    os.makedirs(out + ".part", exist_ok=True)
    subprocess.check_call([lab, "pitchscan", bench.video_path(name), "--regions", found, "--wide", "--out", out + ".part"],
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    os.rename(out + ".part", out)


def main():
    what, names = sys.argv[1], sys.argv[2:] or [r.split("\t")[0] for r in open(os.path.join(bench.BENCH, "clips.tsv")) if r[:1] not in "#\n"]
    is_new = lambda n: not os.path.exists(os.path.join(DIR, "found", n + ".json"))
    if what == "find":
        names = [n for n in names if is_new(n)]
        if not names:
            return
        what = "all"
    lab = os.environ.get("LAB")
    if not lab and what != "choose":
        subprocess.check_call([os.path.join(bench.BENCH, "scan.sh")], env=dict(os.environ, SCAN_WIDE="1", SCAN_BUILD="1"))
        lab = os.path.join(bench.BENCH_DIR, "scan2", "directorlab-scan")
    if what == "all":
        for n in names:
            look(n, lab)
            read_places(n, lab)
            choose(n)
            scan(n, lab)
        return
    for n in names:
        if what == "people":
            look(n, lab)
        elif what == "places":
            read_places(n, lab)
        elif what == "live":
            live(n, lab)
        elif what == "scan":
            scan(n, lab)
        elif what == "choose":
            choose(n)


if __name__ == "__main__":
    main()
