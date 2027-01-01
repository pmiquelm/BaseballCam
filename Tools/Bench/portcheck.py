#!/usr/bin/env python3
"""Numbers to check another version of the live detector against (the Swift port), step by step.

    python3 Tools/Bench/portcheck.py invent                        writes portcheck/invented.json.gz: a made-up game, fixed seed
    python3 Tools/Bench/portcheck.py real Tke 4uVR                 the first REAL s of real clips into ~/DirectorLab/bench/portcheck
    python3 Tools/Bench/portcheck.py compare <set> <results.json>  another program's results against a set's

Numbers read from real clips stay on this Mac and are never committed. docs/briefs/live-port.md says what each step does.

A set is {"inputs", "results"}. `inputs` are the notes of live.py's clip folder, by file name: each .jsonl a list of its lines, `scans`
and `places` by folder or place, `sound` as {"rate", "frames per second", "envelope", "bursts": [[first sample, [samples]]]} (silence
between them). `results` is {code id: {"regions", "onsets", "blocks", "calls"}}, see `trace`. The other program writes the same
`results`, or the parts it has. All are made with the models learned from every marked clip ("all" in the model files)."""
import array
import gzip
import json
import math
import os
import random
import shutil
import sys
import tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import bench    # noqa: E402
import ideas    # noqa: E402
import live     # noqa: E402
import pitches  # noqa: E402
import signals as S  # noqa: E402

HERE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "portcheck")
OUT = os.path.join(bench.BENCH_DIR, "portcheck")
OPTIONS = ("plate", "fine+ball2+plate")       # V4 Lite, V4 Full
REAL = 152.0                                  # s
NOBODY = "portcheck"                          # no clip's name, so the models learned from all clips are used


def tidy(x):
    if isinstance(x, float):
        return round(x, 6)
    if isinstance(x, dict):
        return dict((k, tidy(v)) for k, v in x.items())
    return [tidy(v) for v in x] if isinstance(x, (list, tuple)) else x


# ---------------------------------------------------------------- what the Python does

def trace(folder, option):
    """Runs live.py on a clip's folder and notes what every step gave."""
    clip, opts = live.Clip(NOBODY, folder), tuple(option.split("+"))
    regions = clip.choices()
    out = {"regions": [[t, r] for t, r in regions], "onsets": clip.heard(), "blocks": []}
    kept = {"adapted_once": S.adapted_once, "adapted": S.adapted, "lessons": ideas.lessons, "clearest": ideas.clearest, "candidates": live.candidates,
            "part": live.part}
    now = {}

    def adapted(model, tr, ok, plate=None):
        now["adapted"] = kept["adapted"](model, tr, ok, plate)
        return now["adapted"]

    def adapted_once(model, tr, ok, order, plate=None, rounds=3):
        got = kept["adapted_once"](model, tr, ok, order, plate, rounds)
        now.setdefault("adapted parts", []).append({"w": got["w"], "b": got["b"]})
        return got

    def clearest(*a):
        now["clearest"] = kept["clearest"](*a)
        return now["clearest"]

    def lessons(sig, models, picks, *a):
        m = kept["lessons"](sig, models, picks, *a)
        now["first pass"] = {"delay": sig["delay"], "trust": sig["trust"], "rubber": sig["rubber"] and [sig["rubber"]["x"], sig["rubber"]["y"]]}
        now["taught"] = dict((k, {"w": m[k]["w"], "b": m[k]["b"]}) for k in ("delivery", "ball", "pop"))
        return m

    def part(c, region, m, o, start, end):
        now.clear()
        now.update(start=start, end=end)
        sig = kept["part"](c, region, m, o, start, end)
        now["events"] = dict((k, sig[k]) for k in ("delivery", "ball", "pop"))
        now["delay"], now["trust"] = sig["delay"], sig["trust"]
        now["rubber"] = sig["rubber"] and [sig["rubber"]["x"], sig["rubber"]["y"], sig["rubber"]["rate"]]
        now["plate"] = sig["plate"][int(start * S.GRID):int((end + 1) * S.GRID)]
        return sig

    def candidates(c, sig, *a):
        got = kept["candidates"](c, sig, *a)
        now["candidates"] = [dict(d, set=S.on_rubber(sig, d["t"])) for d in got]
        for k in ("adapted parts", "adapted"):
            if k in now:
                now[k] = [{"w": p["w"], "b": p["b"]} for p in now[k]] if isinstance(now[k], list) else {"w": now[k]["w"], "b": now[k]["b"]}
        out["blocks"].append(json.loads(json.dumps(tidy(now))))
        return got
    S.adapted, S.adapted_once, ideas.lessons, ideas.clearest, live.part, live.candidates = adapted, adapted_once, lessons, clearest, part, candidates
    try:
        out["calls"] = live.calls(clip, option)
    finally:
        S.adapted, S.adapted_once, ideas.lessons, ideas.clearest = kept["adapted"], kept["adapted_once"], kept["lessons"], kept["clearest"]
        live.part, live.candidates = kept["part"], kept["candidates"]
    return tidy(out)


# ---------------------------------------------------------------- a set as one file

def pack(folder):
    read = lambda *p: open(os.path.join(folder, *p), encoding="utf-8")
    lines = lambda *p: [json.loads(x) for x in read(*p)]
    out = {"camera.json": json.load(read("camera.json")), "analysis.jsonl": lines("analysis.jsonl"), "people.jsonl": lines("people.jsonl"),
           "places": dict((p[:-6], lines("places", p)) for p in sorted(os.listdir(os.path.join(folder, "places"))) if p.endswith(".jsonl")),
           "scans": dict((p, lines("scans", p, "pitchscan.jsonl")) for p in sorted(os.listdir(os.path.join(folder, "scans"))))}
    env, pcm = array.array("f"), array.array("h")
    for a, f in ((env, "sound.env"), (pcm, "sound.s16")):
        with open(os.path.join(folder, f), "rb") as g:
            a.frombytes(g.read())
    out["sound"] = {"rate": S.RATE, "frames per second": pitches.FPS, "envelope": [round(v, 2) for v in env], "bursts": bursts(pcm)}
    return out


def bursts(pcm, gap=2000):
    out, i, n = [], 0, len(pcm)
    while i < n:
        if not pcm[i]:
            i += 1
            continue
        j = last = i
        while j < n and j - last < gap:
            last, j = (j if pcm[j] else last), j + 1
        out.append([i, list(pcm[i:last + 1])])
        i = last + 1
    return out


def unpack(inputs, folder):
    write = lambda data, *p: live.in_place(os.path.join(folder, *p), data)
    text = lambda rows: "".join(json.dumps(r) + "\n" for r in rows)
    for d in ["places"] + [os.path.join("scans", k) for k in inputs["scans"]]:
        os.makedirs(os.path.join(folder, d))
    write(json.dumps(inputs["camera.json"]), "camera.json")
    for f in ("analysis.jsonl", "people.jsonl"):
        write(text(inputs[f]), f)
    for k, rows in inputs["places"].items():
        write(text(rows), "places", k + ".jsonl")
    for k, rows in inputs["scans"].items():
        write(text(rows), "scans", k, "pitchscan.jsonl")
    s = inputs["sound"]
    pcm = array.array("h", [0]) * int(len(s["envelope"]) / float(s["frames per second"]) * s["rate"])
    for i, v in s["bursts"]:
        pcm[i:i + len(v)] = array.array("h", v)
    live.in_place(os.path.join(folder, "sound.s16"), pcm.tobytes(), "wb")
    live.in_place(os.path.join(folder, "sound.env"), array.array("f", s["envelope"]).tobytes(), "wb")


def make(folder, path):
    """Packs a folder and traces the packed copy, so that what is stored is exactly what gave the results."""
    inputs = json.loads(json.dumps(pack(folder)))
    with tempfile.TemporaryDirectory() as d:
        unpack(inputs, d)
        results = dict((o, trace(d, o)) for o in OPTIONS)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    data = json.dumps({"inputs": inputs, "results": results}, sort_keys=True, separators=(",", ":")).encode()
    with open(path, "wb") as f, gzip.GzipFile(filename="", mode="wb", fileobj=f, mtime=0) as g:      # no name or date: the same bytes each time
        g.write(data)
    for o in OPTIONS:
        print("%s, %s: %d blocks, %d calls, %d KB" % (os.path.relpath(path), o, len(results[o]["blocks"]), len(results[o]["calls"]),
                                                      os.path.getsize(path) // 1024))
    return results


# ---------------------------------------------------------------- an invented game

LONG, WIDE, TALL, FPS = 135.0, 1920, 1080, 30.0
STAND = [(0, -1.0), (0, -0.85), (-0.12, -0.82), (-0.16, -0.62), (-0.06, -0.55), (0.12, -0.82), (0.16, -0.62), (0.06, -0.55), (0, -0.48),
         (-0.07, -0.48), (-0.08, -0.25), (-0.08, 0.0), (0.07, -0.48), (0.08, -0.25), (0.08, 0.0)]      # joints of somebody standing, in heights from the feet


def throwing(u):
    """The joints u s from the ball reaching the plate."""
    j = [list(p) for p in STAND]
    bump = lambda c, w: math.exp(-((u - c) / w) ** 2)
    lift, step, over = bump(-1.35, 0.28), 1 / (1 + math.exp(-(u + 0.85) / 0.07)) * (1 / (1 + math.exp((u - 1.4) / 0.3))), bump(-0.3, 0.25)
    for i, k in ((13, 0.32), (14, 0.42)):
        j[i][1] -= k * lift
    for i, k in ((13, 0.25), (14, 0.5)):
        j[i][0] += k * step
    for i in range(9):
        j[i][0] += 0.15 * step + (0.25 * over if i < 8 else 0)
        j[i][1] += 0.08 * step + (0.2 * over if i < 8 else 0)
    for i, k in ((3, 0.3), (4, 0.6)):
        j[i][1] -= k * bump(-0.5, 0.12)
        j[i][0] += k * bump(-0.35, 0.12)
    return j


def invent(folder, seed=20261231):
    rnd = random.Random(seed)
    n3 = lambda v: round(v, 3)
    times, t = [], 14.0
    while t < LONG - 5:
        times.append(round(t, 3))
        t += rnd.uniform(9.5, 13.5)
    asp = WIDE / float(TALL)
    pitcher, batter, catcher, umpire = (0.5, 0.52, 0.08), (0.42, 0.86, 0.3), (0.5, 0.88, 0.2), (0.53, 0.95, 0.36)
    others = [(0.2, 0.45, 0.07), (0.8, 0.46, 0.07)]
    box = lambda p, w=0.45: [p[0] - w * p[2] / asp / 2, p[1] - p[2], w * p[2] / asp, p[2]]
    shake = lambda b: [round(v + rnd.gauss(0, 0.0006), 4) for v in b]
    near = lambda u: min(times, key=lambda p: abs(p - u))
    os.makedirs(os.path.join(folder, "places"))
    os.makedirs(os.path.join(folder, "scans"))
    put = lambda rows, *p: live.in_place(os.path.join(folder, *p), "".join(json.dumps(r) + "\n" for r in rows))
    live.in_place(os.path.join(folder, "camera.json"), json.dumps([[2 * i, 0.012 if 2 * i >= 70 else 0, 0] for i in range(int(LONG / 2))]))
    moved = lambda u: 0.012 if u >= 70 else 0.0                       # somebody bumps the tripod
    rows = []
    for i in range(int(LONG * 10)):
        u = i / 10.0
        there = [(pitcher, "P"), (batter, "B"), (catcher, "C"), (umpire, "U")] if u > 3 else [(pitcher, "F")]
        rows.append({"t": u, "r": [int(u > 3)] * 3, "b": [shake([box(p)[0] + moved(u)] + box(p)[1:]) + [r] for p, r in there + [(o, "F") for o in others]]})
    put(rows, "analysis.jsonl")
    put([{"t": 3 * i, "p": [shake([box(p)[0] + moved(3 * i)] + box(p)[1:]) + [0.8] for p in [pitcher, batter, catcher, umpire] + others]}
         for i in range(int(LONG / 3))], "people.jsonl")

    def body(p, joints, u, noise=0.012):
        out = []
        for x, y in joints:
            out += [n3(p[0] + moved(u) + (x + rnd.gauss(0, noise)) * p[2] / asp), n3(p[1] + (y + rnd.gauss(0, noise)) * p[2]), n3(rnd.uniform(0.45, 0.9))]
        return out

    def motion(u, k=1.0):
        d = u - near(u)
        a = 0.6 + 3.5 * k * math.exp(-((d + 0.35) / 0.3) ** 2) + rnd.uniform(0, 0.2)
        return [n3(a), 0.5, 0.5, n3(a * 0.9), n3(a * 1.1)]
    head = lambda r, kind, h: {"fps": FPS, "pitcherHeight": h, "pitchscan": kind, "regions": r, "size": [WIDE, TALL]}

    def place(p):
        rows, real = [], live.mound.near((0,) + tuple(p), (0,) + pitcher, 0.5, 0.35, 1.5)
        for i in range(int(LONG * FPS)):
            u = n3(i / FPS)
            d = {"t": u}
            if i % 6 == 0:
                d["m"] = motion(u, 1.0 if real else 0.0)
                d["j"] = body(p, throwing(u - near(u)) if real else STAND, u)
            if len(d) > 1 or i == 0:
                rows.append(d)
        put([dict(head({"mound": [0, 0, 1, 1]}, 1, p[2]), place=list(p[:3]))] + rows, "places", live.key(p) + ".jsonl")

    def scan(region):
        p, rows = region["place"], []
        for i in range(int(LONG * FPS)):
            u = n3(i / FPS)
            t0 = near(u)
            d, v = {"t": u, "m": motion(u), "p": [0.5, 0.5, 0.5]}, u - t0
            if moved(u):
                d["o"] = [moved(u), 0]
            d["j"] = body(pitcher, throwing(v), u)
            if i % 3 == 0:
                swing = 0.35 * math.exp(-(v / 0.18) ** 2)
                d["q"] = [body(b, [(x + (swing if k in (3, 4, 6, 7) and b is batter else 0), y + (0.05 if abs(v) < 0.3 else 0)) for k, (x, y) in enumerate(STAND)], u)
                          for b in (batter, catcher, umpire)]
            for f, share in (("b", 0.75), ("c", 0.95)):
                balls = [[n3(rnd.uniform(0.44, 0.56)), n3(rnd.uniform(0.4, 0.8)), rnd.randint(2, 9), rnd.randint(20, 60), 1.5, 0.4] for _ in range(rnd.randint(0, 1))]
                if -0.52 < v < 0.0 and rnd.random() < share and times.index(t0) % 5 != 4:       # up a little out of the hand, then down
                    k = v + 0.52
                    balls.insert(0, [round(pitcher[0] + (0.35 - 1.5 * k) * pitcher[2] / asp + moved(u), 4),
                                     round(pitcher[1] + (-0.6 - 3 * k + 22 * k * k) * pitcher[2], 4), int(3 + 20 * k), 110, 1.2, 0.8])
                if balls:
                    d[f] = balls
            rows.append(d)
        out = os.path.join("scans", live.view(region))
        os.makedirs(os.path.join(folder, out))
        put([head(dict((k, region[k]) for k in ("mound", "plate", "corridor")), 2, region["pitcherHeight"])] + rows, out, "pitchscan.jsonl")
    # sound: a mitt 0.4 s after most pitches, and noises that aren't one
    n = int(LONG * pitches.FPS)
    env, pcm = array.array("f", [round(30 + rnd.uniform(-1, 1), 2) for _ in range(n)]), array.array("h", [0]) * int(LONG * S.RATE)
    for t, loud, low in [(t + 0.4, 30, 0.15) for i, t in enumerate(times) if i % 4 != 3] + [(t + rnd.uniform(4, 6), 22, 0.75) for t in times[::2]]:
        i, was = int(t * S.RATE), 0.0
        for k in range(int(0.08 * S.RATE)):
            was = low * was + (1 - low) * rnd.gauss(0, 1)
            pcm[i + k] = int(max(-30000, min(30000, 9000 * was * math.exp(-k / (0.012 * S.RATE)))))
        for k in range(20):
            e = int(t * pitches.FPS) + k
            env[e] = round(max(env[e], 30 + loud * math.exp(-k / 5.0)), 2)
    live.in_place(os.path.join(folder, "sound.s16"), pcm.tobytes(), "wb")
    live.in_place(os.path.join(folder, "sound.env"), env.tobytes(), "wb")
    clip = live.Clip(NOBODY, folder)
    for t in live.CHOOSE:
        for p in clip.places_to_read(t)[0] if t <= clip.end else []:
            if not os.path.exists(clip.path("places", live.key(p) + ".jsonl")):
                place(p[:3])
    for _, r in clip.choices():
        if not os.path.exists(clip.path("scans", live.view(r))):
            scan(r)
    return times


# ---------------------------------------------------------------- comparing

def differences(a, b, where, out, near=2e-4):
    """Every place where b isn't a: (path, a, b)."""
    if isinstance(a, dict) and isinstance(b, dict):
        for k in sorted(a):
            if k in b:
                differences(a[k], b[k], "%s.%s" % (where, k), out, near)
            elif k != "why":
                out.append((where + "." + k, "there", "missing"))
    elif isinstance(a, list) and isinstance(b, list):
        if len(a) != len(b):
            out.append((where, "%d items" % len(a), "%d items" % len(b)))
        for i, (x, y) in enumerate(zip(a, b)):
            differences(x, y, "%s[%d]" % (where, i), out, near)
    elif isinstance(a, (int, float)) and isinstance(b, (int, float)):
        if abs(a - b) > near * max(1.0, abs(a)):
            out.append((where, a, b))
    elif a != b and where.rsplit(".", 1)[-1] != "why":
        out.append((where, a, b))
    return out


def load(path):
    with (gzip.open if path.endswith(".gz") else open)(path, "rb") as f:
        return json.loads(f.read().decode("utf-8"))


def main():
    what = sys.argv[1:2]
    if what == ["invent"]:
        with tempfile.TemporaryDirectory() as d:
            times = invent(d)
            got = make(d, os.path.join(HERE, "invented.json.gz"))
        print("pitches thrown:", times)
        for o in OPTIONS:
            print(o, [(c["t"], c["said"], c["score"]) for c in got[o]["calls"]])
    elif what == ["real"]:
        for name in sys.argv[2:]:
            with tempfile.TemporaryDirectory() as d:
                live.cut_copy(name, REAL, os.path.join(d, "clip"))
                make(os.path.join(d, "clip"), os.path.join(OUT, name + ".json.gz"))
    elif what == ["compare"] and len(sys.argv) == 4:
        want, got = load(sys.argv[2])["results"], load(sys.argv[3])
        got, bad = got.get("results", got), 0
        for o in sorted(want):
            if o not in got:
                print("%s: not in the other results" % o)
                bad += 1
                continue
            d = differences(want[o], got[o], o, [])
            bad += len(d)
            print("%s: %s" % (o, "the same" if not d else "%d differences, the first ones:" % len(d)))
            for where, x, y in d[:12]:
                print("   %s: %s, there %s" % (where, x, y))
        sys.exit(1 if bad else 0)
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main()
