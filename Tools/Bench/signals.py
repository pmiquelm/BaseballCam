#!/usr/bin/env python3
"""The learned pitch signals pitches.py uses, and their training.

    python3 Tools/Bench/signals.py train        learn from the tuning clips' marks; writes signal_models.json (~1 min)

- delivery: the pitcher's pose (about 10 a second) and the motion on the mound, from the pitch scan, over the 2.4 s
  before a moment and 0.4 s after it: set, leg lift, stride, arm through. A logistic regression says how much each moment
  looks like the ball reaching the plate; it then adapts to the clip's own pitcher from its ten clearest deliveries (no
  marks used). A second one finds the windup's start.
- ball: the scan's ball candidates linked into smooth falling paths that begin at the pitcher's hand. The path's start,
  length and speed give the plate time.
- pop: the spectrum of each sharp sound against the half second before it: is it a mitt or a bat?
- fused: candidates of the signals merged within MERGE s and scored together, by a regression for the signals the clip has.

Trained on the tuning clips only (split.tsv). signal_models.json holds one set of models per tuning clip, learned without that
clip, so scoring a tuning clip never uses its own marks; every other clip gets the set learned from all of them. Marks that
aren't `snapped` can be a second off, so there the model's best moment within 1.8 s of the mark is used instead.

Needs the clip's pitchscan.jsonl (scan.sh) for delivery and ball. Standard library only, Python 3.8, plus ffmpeg.
"""
import array
import bisect
import cmath
import glob
import json
import math
import os
import random
import subprocess
import sys
from operator import mul, sub

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import bench  # noqa: E402

CACHE = os.path.join(bench.BENCH_DIR, "pitches", "cache")
GRID = 20                   # tracks per second
VERSION = 3                 # of the cached tracks

# ---------------------------------------------------------------- a small logistic regression


def dot(w, x):
    return sum(map(mul, w, x))


def sigmoid(z):
    return 1.0 / (1.0 + math.exp(-max(-30.0, min(30.0, z))))


# Learning depends on chance: the order the examples come in, and which moments without a pitch are drawn. So everything is
# learned ORDERS times and averaged. The models are linear: averaging them averages their outputs. The delivery models are
# kept apart until each has adapted to the clip, because adapting magnifies small differences. Six was chosen on the tuning
# clips for how little another set of orders then changes: `ORDER_SET=1 Tools/Bench/rescore.sh --trial "other orders"`.
ORDERS = int(os.environ.get("ORDERS") or 6)
ORDER_SET = int(os.environ.get("ORDER_SET") or 0)


def orders():
    return range(ORDER_SET * ORDERS, (ORDER_SET + 1) * ORDERS)


def average(models):
    n = float(len(models))
    return {"w": [sum(v) / n for v in zip(*[m["w"] for m in models])], "b": sum(m["b"] for m in models) / n}


def fit(rows, l2=1e-3, epochs=30, rate=0.05, seed=None, base=None):
    if seed is None:
        return average([fit(rows, l2, epochs, rate, 1 + o, base) for o in orders()])
    return fit_once(rows, l2, epochs, rate, seed, base)


def fit_once(rows, l2, epochs, rate, seed, base):
    """rows: [(features, 0/1, weight)]. Averaged stochastic gradient descent on standardised features. Returns
    {"w", "b"} for the raw features. base: a logit per row to add to, with no constant of its own: features that are all
    0 then leave the base as it is."""
    n, k = len(rows), len(rows[0][0])
    mean = [0.0 if base else sum(r[0][j] for r in rows) / n for j in range(k)]
    sd = [math.sqrt(sum((r[0][j] - mean[j]) ** 2 for r in rows) / n) or 1.0 for j in range(k)]
    data = [([(x - m) / s for x, m, s in zip(r[0], mean, sd)], r[1], r[2], base[i] if base else 0.0)
            for i, r in enumerate(rows)]
    rnd = random.Random(seed)
    u, scale, b = [0.0] * k, 1.0, 0.0
    aw, ab, cnt = [0.0] * k, 0.0, 0
    for e in range(epochs):
        rnd.shuffle(data)
        lr = rate / (1 + 0.15 * e)
        for x, y, c, z in data:
            # w is kept as scale * u, so that shrinking it (l2) is one multiplication
            g = lr * c * (sigmoid(scale * sum(map(mul, u, x)) + b + z) - y)
            scale *= 1 - lr * l2
            u = list(map(sub, u, map((g / scale).__mul__, x)))
            b -= 0.0 if base else g
        if e >= epochs // 2:
            w = [scale * a for a in u]
            aw = [a + v for a, v in zip(aw, w)]
            ab += b
            cnt += 1
    w = [a / cnt / s for a, s in zip(aw, sd)]
    return {"w": w, "b": ab / cnt - dot(w, mean)}


def logit(model, x):
    return dot(model["w"], x) + model["b"]


# ---------------------------------------------------------------- the scan

def found_scan(name):
    p = os.path.join(bench.BENCH_DIR, "pitcher", "scan", name, "pitchscan.jsonl")
    return p if os.environ.get("PITCHER") != "analysis" and os.path.exists(p) else None


def sure_place(name):
    """False where mound.py isn't sure that the person it found is the pitcher."""
    p = os.path.join(bench.BENCH_DIR, "pitcher", "found", name + ".json")
    return not os.path.exists(p) or json.load(open(p)).get("sure", True)


def cached(name, what, kind):
    """The cache file of something read from a clip's scan; the scans of places mound.py found have their own."""
    return os.path.join(CACHE, "%s%s-%s%s.json" % (name, "@found" if found_scan(name) else "", what, "" if kind == "scan" else "-" + kind))


def scan_path(name, kind="scan"):
    """The newest directorlab pitchscan of a clip, or None. Any other kind reads the wide scan (SCAN_WIDE=1 scan.sh).
    Where mound.py found the pitcher somewhere else than the analysis, one wide scan of the right place serves for all."""
    p = found_scan(name)
    if p:
        return p
    if kind != "scan":
        p = os.path.join(bench.BENCH_DIR, "scan2", name, "pitchscan.jsonl")
        return p if os.path.exists(p) else None
    runs = sorted(glob.glob(os.path.join(bench.BENCH_DIR, "runs", "*", name, "pitchscan.jsonl")), key=os.path.getmtime)
    return runs[-1] if runs else None


def save(data, path):
    """Written whole and then put in place: several processes may want the same cache at once."""
    part = "%s.%d" % (path, os.getpid())
    with open(part, "w") as f:
        json.dump(data, f)
    os.replace(part, path)


CHANNELS = ("lift", "knee", "spread", "bend", "drop", "lean", "wristHi", "wristLo", "speed", "here",
            "motion", "top", "bottom")


def steadier(poses):
    """Each joint the median of itself and its neighbours in time, where all three are seen: single wild frames go."""
    out = []
    for i, (t, p) in enumerate(poses):
        near = [q for u, q in poses[max(0, i - 1):i + 2] if abs(u - t) < 0.08]
        if len(near) == 3:
            p = [(median([q[k][0] for q in near]), median([q[k][1] for q in near]), a[2])
                 if min(q[k][2] for q in near) > 0.2 else a for k, a in enumerate(p)]
        out.append((t, p))
    return out


def median(v):
    return sorted(v)[len(v) // 2] if v else 0.0


def tracks(name, kind="scan"):
    """{channel: values at GRID per second} of the pitcher from the pitch scan, sizes in body heights. Cached.
    kind: scan; or from the wide scan, which follows the pitcher when the camera moves, `follow` (10 poses a second, like
    the first scan) or `fine` (every pose, about 30 a second, each joint the median of three)."""
    path = scan_path(name, kind)
    if not path:
        return None
    os.makedirs(CACHE, exist_ok=True)
    cache = cached(name, "tracks%d" % VERSION, kind)
    if os.path.exists(cache) and os.path.getmtime(cache) > os.path.getmtime(path):
        return json.load(open(cache))
    out = read_tracks(path, kind)
    save(out, cache)
    return out


def read_tracks(path, kind="scan", until=1e9):
    """until: the clip's usual sizes, place and motion are taken from before this time only."""
    return as_tracks(read_poses(path, kind), until)


def read_poses(path, kind):
    """The pitcher's poses [(t, joints)] and the mound's motion (times, values) in a scan."""
    poses, mt, mv, seen = [], [], [], 0
    with open(path, encoding="utf-8") as f:
        head = json.loads(f.readline())
        asp = head["size"][0] / float(head["size"][1])
        for line in f:
            d = json.loads(line)
            if d.get("m") and not d.get("g"):
                mt.append(d["t"])
                mv.append((d["m"][0], d["m"][3], d["m"][4]))
            if d.get("j"):
                j, (ox, oy) = d["j"], d.get("o", (0, 0))
                seen += 1
                if kind == "fine" or (kind == "scan" and head["pitchscan"] == 1) or seen % 3 == 0:
                    poses.append((d["t"], [((j[3 * i] - ox) * asp, j[3 * i + 1] - oy, j[3 * i + 2]) for i in range(15)]))
    if kind == "fine":
        poses = steadier(poses)
    return poses, mt, mv, kind


def as_tracks(read, until=1e9):
    poses, mt, mv, kind = read
    end = max(mt[-1] if mt else 0, poses[-1][0] if poses else 0)
    n = int(end * GRID) + 1
    # body height: ankles to neck while standing
    H = median([(p[11][1] + p[14][1]) / 2 - p[1][1] for u, p in poses if u < until and min(p[11][2], p[14][2], p[1][2]) > 0.2]) or 0.05
    rootx = median([p[8][0] for u, p in poses if u < until and p[8][2] > 0.2])
    rooty = median([p[8][1] for u, p in poses if u < until and p[8][2] > 0.2])
    names = CHANNELS[:9]
    raw = {c: [] for c in names}   # [(t, value)]
    prev = []
    for t, p in poses:
        ok = lambda *ii: all(p[i][2] > 0.2 for i in ii)
        put = lambda c, v: raw[c].append((t, max(-3.0, min(3.0, v))))
        if not ok(1, 8) or abs(p[8][0] - rootx) > 2.5 * H or abs(p[8][1] - rooty) > 1.5 * H:
            continue
        if ok(11, 14):
            put("lift", abs(p[11][1] - p[14][1]) / H)
            put("spread", abs(p[11][0] - p[14][0]) / H)
        if ok(9, 10, 12, 13):
            put("knee", min(p[10][1] - p[9][1], p[13][1] - p[12][1]) / H)
        put("bend", (p[8][1] - p[1][1]) / H)
        put("drop", (p[8][1] - rooty) / H)
        put("lean", abs(p[1][0] - p[8][0]) / H)
        wr = [(p[2 if i == 4 else 5][1] - p[i][1]) / H for i in (4, 7) if p[i][2] > 0.2]
        if wr:
            put("wristHi", max(wr))
            put("wristLo", min(wr))
        back = [q for q in prev if 0 < t - q[0] < 0.35]
        if back:
            u, before = min(back, key=lambda q: abs(t - q[0] - 0.1))
            v = [math.hypot(a[0] - b[0], a[1] - b[1]) for a, b in zip(p, before) if a[2] > 0.2 and b[2] > 0.2]
            if v:
                put("speed", sum(v) / len(v) / (t - u) / H)
        prev = (prev + [(t, p)])[-6:] if kind == "fine" else [(t, p)]
    out = {}
    for c in names:
        ts = [a for a, _ in raw[c]]
        rest = median([v for u, v in raw[c] if u < until])
        col, near = [], []
        for i in range(n):
            t = i / float(GRID)
            k = bisect.bisect_left(ts, t)
            a = raw[c][k - 1] if k else None
            b = raw[c][k] if k < len(ts) else None
            if a and b and b[0] - a[0] <= 0.6:
                f = (t - a[0]) / (b[0] - a[0]) if b[0] > a[0] else 0
                col.append(a[1] + f * (b[1] - a[1]))
                near.append(1.0)
            else:
                col.append(rest)
                near.append(0.0)
        out[c] = col
        if c == "drop":
            out["here"] = near
    for q, c in enumerate(CHANNELS[10:]):
        med = max(median([v[q] for u, v in zip(mt, mv) if u < until]), 0.02)
        col, k = [], 0
        for i in range(n):
            t = i / float(GRID)
            s = []
            while k < len(mt) and mt[k] < t - 0.5 / GRID:
                k += 1
            kk = k
            while kk < len(mt) and mt[kk] < t + 0.5 / GRID + 1e-6:
                s.append(mv[kk][q])
                kk += 1
            col.append(math.log((sum(s) / len(s) if s else med) / med + 0.3, 2))
        out[c] = col
    return {c: [round(v, 3) for v in out[c]] for c in CHANNELS}


# ---------------------------------------------------------------- delivery

LAGS = [x / 10.0 for x in range(-24, 5, 2)]   # s from the plate time
USED = [c for c in CHANNELS if c != "here"]
POSE = 9                                      # the first channels come from the pose, and go missing with it
TOP = 10                                      # clearest deliveries of a clip used to adapt to its pitcher
_tracks = {}


def normal(name, kind="scan"):
    """tracks() with every channel in units of its own spread in the clip, so cameras compare. None without a scan."""
    if (name, kind) not in _tracks:
        tr = tracks(name, kind)
        _tracks[name, kind] = tr and in_spreads(tr)
    return _tracks[name, kind]


def in_spreads(tr):
    for c in USED:
        s = sorted(tr[c])
        m, sp = s[len(s) // 2], max((s[int(0.9 * len(s))] - s[int(0.1 * len(s))]) / 2, 0.02)
        tr[c] = [max(-4.0, min(4.0, (v - m) / sp)) for v in tr[c]]
    return tr


def moment(tr, t):
    n = len(tr["here"])
    ii = [max(0, min(n - 1, int(round((t + g) * GRID)))) for g in LAGS]
    return [tr[c][i] for c in USED for i in ii]


def hide(x, k):
    """The pitcher hidden from lag k on (behind the batter or catcher): pose channels at rest, which is 0."""
    x, n = list(x), len(LAGS)
    for c in range(POSE):
        x[c * n + k:(c + 1) * n] = [0.0] * (n - k)
    return x


def curve(model, tr):
    same = [tr[c] for c in USED]
    if not (tr.get("moments") and all(a is b for a, b in zip(tr["moments"][0], same))):      # several models read the same track
        tr["moments"] = same, [moment(tr, i / float(GRID)) for i in range(len(tr["here"]))]
    return [logit(model, m) for m in tr["moments"][1]]


def peaks(c, gap=8.0):
    """Local maxima of a curve, the higher one where two are within gap s. [(score, t)], best first."""
    p = sorted(((v, i / float(GRID)) for i, v in enumerate(c) if v == max(c[max(0, i - 10):i + 11])), reverse=True)
    kept = []
    for v, t in p:
        if all(abs(t - u) >= gap for _, u in kept):
            kept.append((v, t))
    return kept


def spread(v):
    m = sum(v) / len(v)
    return math.sqrt(sum((x - m) ** 2 for x in v) / len(v)) or 1.0


def around(tr, t, out, field_weight, rnd):
    """Training rows for a pitch whose ball (or windup) is at t: that moment is one, the moments around it aren't."""
    for d, y in [(d, 1) for d in (-0.05, 0, 0.05)] + [(s * d, 0) for s in (-1, 1) for d in
                                                      (0.2, 0.3, 0.4, 0.5, 0.7, 0.9, 1.2, 1.5)]:
        x = moment(tr, t + d)
        out.append((x, y, field_weight if y else 1.0))
        if rnd.random() < 0.5:
            out.append((hide(x, rnd.randrange(len(LAGS) // 2, len(LAGS))), y, field_weight if y else 1.0))


def elsewhere(tr, avoid, count, rnd, out):
    """Training rows from moments away from every (time, distance) in avoid."""
    end = len(tr["here"]) / float(GRID) - 0.5
    while count:
        t = rnd.uniform(2.5, end)
        if all(abs(t - a) > d for a, d in avoid):
            out.append((moment(tr, t), 0, 1.0))
            count -= 1


def train_delivery(truths, field="t", kind="scan", unmarked=None):
    each = [train_delivery_once(truths, field, kind, o, unmarked) for o in orders()]
    return dict(average(each), each=each) if field == "t" else average(each)


def train_delivery_once(truths, field, kind, order, unmarked=None):
    """truths: {clip: truth}. Exact marks first; then the loose ones, moved to the first model's best moment nearby.
    unmarked: {clip: {sure: [t], any: [t]}}, pitches found on clips without marks, which count half as much."""
    rnd, rows = random.Random(3 + 1000 * order), []
    clips = [n for n in sorted(truths) if normal(n, kind)]
    for n in clips:
        exact = [p for p in truths[n]["pitches"] if p.get("snapped") and field in p]
        if not exact:
            continue
        avoid = [(p[field], 0.2) if p in exact else (p["t"], 2.5) for p in truths[n]["pitches"]]
        for p in exact:
            around(normal(n, kind), p[field], rows, 2.0, rnd)
        elsewhere(normal(n, kind), avoid, 1500, rnd, rows)
    for n in sorted(unmarked or {}):
        for t in unmarked[n]["sure"]:
            around(normal(n, kind), t, rows, 1.0, rnd)
        elsewhere(normal(n, kind), [(t, 1.0) for t in unmarked[n]["any"]], 900, rnd, rows)
    model = fit(rows, l2=1e-2, epochs=20, seed=1 + order)
    if field != "t":
        return model
    more = []
    for n in clips:
        marks = [p for p in truths[n]["pitches"] if p.get("kind") != "warmup" and not p.get("snapped")]
        end = len(normal(n, kind)["here"]) / float(GRID)
        if not any(p["t"] < end - 0.5 for p in marks):
            continue
        c = curve(model, normal(n, kind))
        for p in marks:
            a, b = max(0, int((p["t"] - 0.2) * GRID)), min(len(c) - 1, int((p["t"] + 1.8) * GRID))
            if b - a < 5:
                continue
            i = max(range(a, b), key=lambda k: c[k])
            if c[i] > -3 and a < i < b - 1:
                around(normal(n, kind), i / float(GRID), more, 1.0, rnd)
        elsewhere(normal(n, kind), [(p["t"], 2.5) for p in truths[n]["pitches"]], 900, rnd, more)
    return fit(rows + more, l2=1e-2, epochs=20, seed=1 + order) if more else model


def adapted(model, tr, plausible, plate=None):
    """Each of the model's parts bent toward this clip, and then averaged."""
    return average([adapted_once(m, tr, plausible, o, plate) for o, m in zip(orders(), model["each"])])


def adapted_once(model, tr, plausible, order, plate=None, rounds=3):
    """The model bent toward this clip: its TOP clearest deliveries against the rest of the clip, averaged half and half.
    plate(t): how much t looks like a pitch at the plate; it helps to choose them, so nobody teaches who only walks about."""
    rnd, step = random.Random(5 + 1000 * order), 1.0 / GRID
    for _ in range(rounds):
        c = curve(model, tr)
        ps = [(v, t) for v, t in peaks(c) if plausible(t)]
        if plate:
            s1 = spread(c[::3])
            ps = sorted(((v / s1 + 2 * max(-1.0, min(1.2, plate(t))), t) for v, t in ps), reverse=True)
        ps = [t for _, t in ps]
        rows = []
        for t in ps[:TOP]:
            rows += [(moment(tr, t + d), 1, 1.0) for d in (-0.05, 0, 0.05)]
            rows += [(moment(tr, t + d), 0, 1.0) for d in (-1.2, -0.7, -0.4, -0.25, 0.25, 0.4, 0.7, 1.2)]
        if len(ps) < TOP:
            return model
        elsewhere(tr, [(t, 0.3) for t in ps[:40]], 600, rnd, rows)
        own = fit(rows, l2=1e-2, epochs=20, seed=1 + order)
        s1 = spread(c[::3])
        s2 = spread([logit(own, moment(tr, i * step)) for i in range(0, len(c), 3)])
        model = {"w": [(a / s1 + b / s2) / 2 for a, b in zip(model["w"], own["w"])],
                 "b": (model["b"] / s1 + own["b"] / s2) / 2}
    return model


def deliveries(name, models, plausible, kind="scan", plate=None):
    """[{t, score, windup}]: every delivery-like moment. Score: 0 = the clip's ordinary peak, 1 = its TOP clearest."""
    tr = normal(name, kind)
    if not tr:
        return None
    c = curve(adapted(models["delivery"], tr, plausible, plate), tr)
    ps = [(v, t) for v, t in peaks(c, 3.0)]
    if len(ps) < TOP:
        return []
    good = [v for v, t in ps if plausible(t)] or [v for v, _ in ps]
    hi, lo = sum(good[:TOP]) / len(good[:TOP]), median([v for v, _ in ps])
    out = []
    for v, t in ps:
        s = (v - lo) / max(hi - lo, 1e-6)
        if s > 0:
            w = max((logit(models["windup"], moment(tr, t - k / float(GRID))), t - k / float(GRID)) for k in range(18, 53))[1]
            out.append({"t": t, "score": s, "windup": round(w, 2)})
    return out


# ---------------------------------------------------------------- ball

def roots(name):
    """[(t, x, y)] of the pitcher's hips, in his heights, wherever a body was read. Cached."""
    kind = "wide" if scan_path(name, "wide") else "scan"
    path = scan_path(name, kind)
    if not path:
        return []
    cache = cached(name, "roots%d" % VERSION, kind)
    if os.path.exists(cache) and os.path.getmtime(cache) > os.path.getmtime(path):
        return json.load(open(cache))
    out = roots_in(path)
    os.makedirs(CACHE, exist_ok=True)
    save(out, cache)
    return out


def roots_in(path):
    out = []
    with open(path, encoding="utf-8") as f:
        h = json.loads(f.readline())
        asp, H = h["size"][0] / float(h["size"][1]), h["pitcherHeight"]
        for line in f:
            d = json.loads(line)
            j = d.get("j")
            seen = [i for i in (8, 9, 12) if j and j[3 * i + 2] > 0.2]
            if seen:
                ox, oy = d.get("o", (0, 0))
                out.append((d["t"], round((sum(j[3 * i] for i in seen) / len(seen) - ox) * asp / H, 3),
                            round((sum(j[3 * i + 1] for i in seen) / len(seen) - oy) / H, 3)))
    return out


SET = (2.2, 1.0)      # s before the plate: the pitcher stands on the rubber
ON = 0.35             # heights from the clip's usual place that still count as there


def standing(rt, t):
    """The pitcher's median place while he should be set for a pitch at t, or None if he was hardly seen then."""
    lo, hi = bisect.bisect_left(rt["ts"], t - SET[0]), bisect.bisect_left(rt["ts"], t - SET[1])
    if hi - lo < 0.25 * (SET[0] - SET[1]) * rt["rate"]:
        return None
    return median([r[1] for r in rt["at"][lo:hi]]), median([r[2] for r in rt["at"][lo:hi]])


def rubber(name, dels):
    """Where the pitcher stands before the clip's clearest deliveries: a pitcher always starts from the same few inches."""
    return usual_place(roots(name), dels)


def usual_place(at, dels):
    if len(at) < 50:
        return None
    gaps = sorted(b[0] - a[0] for a, b in zip(at, at[1:]))
    rt = {"at": at, "ts": [r[0] for r in at], "rate": 1.0 / max(0.02, gaps[len(gaps) // 2])}
    where = [w for w in (standing(rt, d["t"]) for d in sorted(dels or [], key=lambda d: -d["score"])[:20]) if w]
    if len(where) < 3:
        return None
    rt["x"], rt["y"] = median([w[0] for w in where]), median([w[1] for w in where])
    return rt


def on_rubber(sig, t):
    """1 = set on the usual spot before t, -1 = somewhere else, 0 = not seen."""
    rt = sig.get("rubber")
    w = standing(rt, t) if rt else None
    return 0 if w is None else 1 if abs(w[0] - rt["x"]) < ON and abs(w[1] - rt["y"]) < ON else -1


def parabola(ts, vs):
    """Least squares a + b u + c u^2 with u from the mean time: ((a, b, c), rms error), or None."""
    n = float(len(ts))
    m = sum(ts) / n
    u = [t - m for t in ts]
    S = [sum(x ** k for x in u) for k in range(5)]
    A = [[S[i + j] for j in range(3)] + [sum(v * x ** i for x, v in zip(u, vs))] for i in range(3)]
    c = solve(A)
    if not c:
        return None
    return c, math.sqrt(sum((c[0] + c[1] * x + c[2] * x * x - v) ** 2 for x, v in zip(u, vs)) / n)


def solve(A):
    """Gauss-Jordan on an augmented matrix, or None if singular."""
    k = len(A)
    for i in range(k):
        p = max(range(i, k), key=lambda r: abs(A[r][i]))
        A[i], A[p] = A[p], A[i]
        if abs(A[i][i]) < 1e-18:
            return None
        for r in range(k):
            if r != i:
                f = A[r][i] / A[i][i]
                A[r] = [a - f * b for a, b in zip(A[r], A[i])]
    return [A[i][k] / A[i][i] for i in range(k)]


def ball_paths(name, kind="scan"):
    """Smooth falling paths of ball candidates near the pitcher's hand. Lengths in pitcher heights from the mound box's
    centre, y down. [{t0, t1, n, x, y, side, fall, v0, v1, ay, rx, ry, fill, grow, peak}] Cached. kind: scan; `quiet` for the wide scan's second list of ball
    candidates, found against each pixel's own noise; `wide` for the first list in the wide scan."""
    path = scan_path(name, kind)
    if not path:
        return None
    os.makedirs(CACHE, exist_ok=True)
    cache = cached(name, "ball%d" % VERSION, kind)
    if os.path.exists(cache) and os.path.getmtime(cache) > os.path.getmtime(path):
        return json.load(open(cache))
    out = paths_in(path, kind)
    save(out, cache)
    return out


def paths_in(path, kind):
    fr = []
    with open(path, encoding="utf-8") as f:
        h = json.loads(f.readline())
        asp, H, fps = h["size"][0] / float(h["size"][1]), h["pitcherHeight"], h["fps"]
        M = h["regions"]["mound"]
        x0, y0 = (M[0] + M[2] / 2) * asp / H, (M[1] + M[3] / 2) / H
        for line in f:
            d = json.loads(line)
            ox, oy = d.get("o", (0, 0))
            fr.append((d["t"], [] if d.get("g") else
                       [((b[0] - ox) * asp / H - x0, (b[1] - oy) / H - y0, b[2], b[3])
                        for b in d.get("c" if kind == "quiet" else "b", [])]))
    fast = fps > 40
    unit, miss, least = 60.0 / fps, 2 if fast else 1, 7 if fast else 5
    n, used, out = len(fr), set(), []
    for i in range(n - 6):
        for a in fr[i][1]:
            if abs(a[0]) > 2.2 or not -1.2 < a[1] < 2.5:
                continue
            for j in (i + 1, i + 2) if fast else (i + 1,):
                for b in fr[j][1]:
                    el = (j - i) * unit                       # in 1/60 s
                    vx, vy = (b[0] - a[0]) / el, (b[1] - a[1]) / el
                    if not 0.012 <= math.hypot(vx, vy) <= 0.45 or vy < -0.06 or ((i, a) in used and (j, b) in used):
                        continue
                    tr, k, gap = [(i, a), (j, b)], j, 0
                    while gap <= miss and k + 1 < n:
                        k += 1
                        el = (k - tr[-1][0]) * unit
                        px, py = tr[-1][1][0] + vx * el, tr[-1][1][1] + vy * el
                        gate, best = 0.045 + 0.30 * math.hypot(vx, vy) * el, None
                        for c in fr[k][1]:
                            d = math.hypot(c[0] - px, c[1] - py)
                            if d < gate:
                                gate, best = d, c
                        if not best:
                            gap += 1
                            continue
                        gap = 0
                        tr.append((k, best))
                        q = tr[max(0, len(tr) - 4)]
                        el = (k - q[0]) * unit
                        vx, vy = (best[0] - q[1][0]) / el, (best[1] - q[1][1]) / el
                    if len(tr) < least:
                        continue
                    used.update(tr)
                    ts, xs, ys = [fr[k][0] for k, _ in tr], [p[0] for _, p in tr], [p[1] for _, p in tr]
                    dur = ts[-1] - ts[0]
                    if ys[-1] - ys[0] < 0.4 or dur < 0.1:
                        continue
                    qx, qy = parabola(ts, xs), parabola(ts, ys)
                    if not qx or not qy:
                        continue
                    (_, vy1, ay), ry = qy
                    out.append(dict(
                        t0=ts[0], t1=ts[-1], n=len(tr), x=xs[0], y=ys[0], side=xs[-1] - xs[0], fall=ys[-1] - ys[0],
                        v0=vy1 - ay * dur, v1=vy1 + ay * dur, ay=ay, rx=qx[1], ry=ry,
                        fill=len(tr) / (tr[-1][0] - tr[0][0] + 1.0), peak=median([p[3] for _, p in tr]),
                        grow=median([p[2] for _, p in tr[-4:]]) / max(1.0, median([p[2] for _, p in tr[:4]]))))
    return [dict((k, round(v, 4)) for k, v in b.items()) for b in out]


SHORTEST = 0.17    # s: shorter paths are mostly picture noise that happens to line up


def ball_x(b):
    lim = lambda v, a, z: max(a, min(z, v))
    v0 = lim(b["v0"], -5, 15)
    return [min(b["t1"] - b["t0"], 0.6), abs(b["x"]), b["x"] ** 2, b["y"], b["y"] ** 2, min(b["fall"], 6),
            min(abs(b["side"]), 4), lim(b["ay"], -10, 30), v0, v0 * v0 / 10, min(b["v1"], 30), min(b["rx"], 0.1) * 10,
            min(b["ry"], 0.2) * 10, b["fill"], math.log(max(b["grow"], 0.05)), math.log(max(b["peak"], 1))]


def flight_x(b):
    return [1.0, b["y"], b["t1"] - b["t0"], max(-5, min(b["v0"], 15)) / 10.0]


def near_loose(truth, dels):
    """Times of the clear deliveries at a clip's loose marks: the picture says when, the mark only that there was a pitch.
    In a clip that also has exact marks, loose warm-up marks are left out."""
    marks = truth["pitches"]
    some = any(p.get("snapped") for p in marks)
    loose = [p["t"] for p in marks if not p.get("snapped") and not (some and p.get("kind") == "warmup")]
    return [d["t"] for d in dels if d["score"] > 0.4 and any(-0.3 < d["t"] - t < 1.8 for t in loose)]


def train_ball(truths, seen, kind="scan"):
    """seen: {clip: delivery times near its loose marks}."""
    rows, X, y = [], [], []
    for n in sorted(truths):
        exact = [p["t"] for p in truths[n]["pitches"] if p.get("snapped")] + seen.get(n, [])
        if not exact:
            continue
        got = {}
        for b in ball_paths(n, kind) or []:
            if b["t1"] - b["t0"] < SHORTEST:
                continue
            near = [t for t in exact if -0.72 < b["t0"] - t < -0.15 and -0.35 < b["t1"] - t < 0.12]
            if near and b["ay"] > 2:
                got.setdefault(near[0], []).append(b)
            elif min(abs(b["t0"] - p["t"]) for p in truths[n]["pitches"]) > 2:
                rows.append((ball_x(b), 0, 1.0))
        for t, bs in got.items():
            for b in sorted(bs, key=lambda b: -b["n"] * b["fall"])[:2]:
                rows.append((ball_x(b), 1, 2.0))
                X.append(flight_x(b))
                y.append(t - b["t0"])
    m = fit(rows, l2=3e-3, epochs=25)
    k = len(X[0])
    m["flight"] = solve([[sum(a[i] * a[j] for a in X) + (0.05 if i == j else 0) for j in range(k)] +
                         [sum(a[i] * v for a, v in zip(X, y))] for i in range(k)])
    return m


def balls(name, models, kind="scan"):
    """[{t, score}]: every ball-like path, timed at the plate."""
    ps = ball_paths(name, kind)
    if ps is None:
        return None
    m = models["ball"]
    return [{"t": b["t0"] + dot(m["flight"], flight_x(b)), "score": logit(m, ball_x(b))}
            for b in ps if b["t1"] - b["t0"] >= SHORTEST]


# ---------------------------------------------------------------- pop

RATE, N = 16000, 512
EDGES = [4, 7, 11, 16, 23, 32, 45, 62, 85, 115, 160, 220]     # FFT bins of 31 Hz: 125 Hz to 7 kHz
HANN = [0.5 - 0.5 * math.cos(2 * math.pi * i / N) for i in range(N)]
TWIDDLE = {2 ** p: [cmath.exp(-2j * math.pi * k / 2 ** p) for k in range(2 ** p // 2)] for p in range(1, 10)}


def fft(x):
    n = len(x)
    if n == 1:
        return x
    e, o, w = fft(x[::2]), fft(x[1::2]), TWIDDLE[n]
    o = [a * b for a, b in zip(o, w)]
    return [a + b for a, b in zip(e, o)] + [a - b for a, b in zip(e, o)]


def bands(pcm, i):
    s = pcm[i:i + N] if i >= 0 else []
    if len(s) < N:
        return [0.0] * (len(EDGES) - 1)
    p = [abs(z) ** 2 for z in fft([a * b for a, b in zip(s, HANN)])[:N // 2]]
    return [10 * math.log10(sum(p[a:b]) / (b - a) + 1) for a, b in zip(EDGES, EDGES[1:])]


def sounds(name, src, env, bg, onsets):
    """[(t, features)] of every sharp sound in onsets [(t, prominence)]. Cached with the clip."""
    os.makedirs(CACHE, exist_ok=True)
    cache = os.path.join(CACHE, "%s-%s-pop%d.json" % (name, src, VERSION))
    v = bench.video_path(name) if src == "files" else None
    if os.path.exists(cache) and (not v or os.path.getmtime(cache) > os.path.getmtime(v)):
        return json.load(open(cache))
    out = spectra(read_pcm(name, src), env, bg, onsets)
    save(out, cache)
    return out


def read_pcm(name, src):
    raw = subprocess.run([bench.FFMPEG, "-nostdin", "-v", "error"] + bench.ffmpeg_input(name, "audio", src) +
                         ["-vn", "-ac", "1", "-ar", str(RATE), "-f", "s16le", "-"],
                         stdout=subprocess.PIPE, stderr=subprocess.DEVNULL).stdout
    pcm = array.array("h")
    pcm.frombytes(raw[:len(raw) // 2 * 2])
    return pcm


def spectra(pcm, env, bg, onsets):
    out = []
    for t, prom in onsets:
        i = int(t * RATE)
        before = [sorted(v)[1] for v in zip(*[bands(pcm, i - int(g * RATE)) for g in (0.5, 0.35, 0.2, 0.1)])]
        fr = [bands(pcm, i + int(g * RATE) - 64) for g in (-0.016, 0, 0.016, 0.032, 0.064, 0.12, 0.2, 0.3)]
        x = [a - b for f in fr[1:7] for a, b in zip(f, before)]
        tot = [sum(f) / len(f) for f in fr]
        k = max((1, 2, 3), key=lambda k: tot[k])
        top = [a - b for a, b in zip(fr[k], before)]
        x += [a - sum(top) / len(top) for a in top]
        e = int(t * 100)
        x += [tot[k] - tot[0], tot[k] - tot[5], tot[k] - tot[7], prom,
              max(0.0, max(env[max(0, e - 150):max(1, e - 5)]) - bg[e]), max(env[e + 30:e + 150] or [bg[e]]) - bg[e]]
        out.append([t, [round(a, 1) for a in x]])
    return out


def train_pop(truths, heard, seen):
    """heard: {clip: sounds()}, seen: {clip: plate times by the picture at its loose marks}."""
    rows = []
    for n in sorted(truths):
        if not heard.get(n):
            continue
        marks = truths[n]["pitches"]
        at = [(p["t"], -0.08, 0.32) for p in marks if p.get("snapped")]
        at += [(t, -0.12, 0.35) for t in seen.get(n, [])]   # a loose mark says a pitch is near; the picture says when
        for t, x in heard[n]:
            if any(a <= t - u <= b for u, a, b in at):
                rows.append((x, 1, 2.0))
            elif min(abs(t - p["t"]) for p in marks) > 2:
                rows.append((x, 0, 1.0))
    return fit(rows, l2=3e-2, epochs=20)


def pops(heard, models):
    return None if heard is None else [{"t": t, "score": logit(models["pop"], x)} for t, x in heard]


def sound_delay(pop, dels):
    """How much later than the picture the clip's pops are heard (distance, and sound out of step): the median over
    its clearest deliveries. 0 when too few agree."""
    d = []
    for v in sorted(dels or [], key=lambda v: -v["score"])[:15]:
        near = [(p["score"], p["t"] - v["t"]) for p in pop or [] if -0.15 <= p["t"] - v["t"] <= 0.7]
        if near:
            d.append(max(near)[1])
    if len(d) < 6:
        return 0.0
    m = median(d)
    return max(0.0, m) if sum(1 for x in d if abs(x - m) <= 0.12) >= len(d) / 2.0 else 0.0


def trust(sig, k):
    """How far a clip's ball or sound can be believed, 0-1: how much more often it's there at the clearest deliveries than
    at other moments. No marks needed: a ball too small to follow or a noisy field shows up as ~0."""
    dels, ev = sig.get("delivery"), sig.get(k)
    if ev is None:
        return 0.0
    if not dels:
        return 0.5
    delay = sig.get("delay", 0.0) if k == "pop" else 0.0
    ts = sorted(e["t"] - delay for e in ev if e["score"] >= TRUSTED[k])
    hit = lambda t: bisect.bisect_right(ts, t + 0.25) > bisect.bisect_left(ts, t - 0.25)
    top = [d["t"] for d in sorted(dels, key=lambda d: -d["score"])[:15]]
    at = sum(1 for t in top if hit(t)) / float(len(top))
    end = max(ts + top)
    rest = [t for t in (i * 0.5 for i in range(int(end * 2))) if min(abs(t - u) for u in top) > 2]
    by_chance = sum(1 for t in rest if hit(t)) / float(max(1, len(rest)))
    return max(0.0, at - by_chance)


# ---------------------------------------------------------------- fused

TRUSTED = {"ball": 0.0, "pop": -2.0}      # the scores that count as "there" for trust()

MERGE = 0.4      # s: closer than this, the signals are talking about the same moment
SIGNALS = ("delivery", "ball", "pop")


def candidates(sig):
    """sig: {signal: [{t, score}] or None}. One candidate per moment, timed by the ball if there is a clear one, then the
    sound, then the delivery; with the best score of every signal near it. With sig["slack"] (live.py) only what was complete
    (`done`) that long after the first of them counts, and `upto` says when that was."""
    delay = sig.get("delay", 0.0)
    floor = {"delivery": 0.25, "ball": -2.0, "pop": -3.0}
    ev = []
    for k in SIGNALS:
        for e in sig.get(k) or []:
            if e["score"] >= floor[k]:
                ev.append((e["t"] - (delay if k == "pop" else 0), k, e))
    ev.sort(key=lambda e: e[0])
    times, out = [e[0] for e in ev], []
    for t, k, e in ev:
        near = {}
        for u, j, f in ev[bisect.bisect_left(times, t - MERGE):bisect.bisect_right(times, t + MERGE)]:
            if j != k and (j not in near or f["score"] > near[j][1]["score"]):
                near[j] = (u, f)
        near[k] = (t, e)
        c = {"t": t, "by": k, "near": near}
        if "slack" in sig:
            while near:
                c["upto"] = min(u for u, _ in near.values()) + sig["slack"]
                late = [j for j in near if near[j][1]["done"] > c["upto"] + 1e-9]
                if not late:
                    break
                del near[max(late, key=lambda j: near[j][1]["done"])]
            if k not in near:
                continue
        out.append(c)
    return out


def clip_score(c, k):
    return max(-3.0, min(4.0, c["near"][k][1]["score"])) if k in c["near"] else 0.0


def delivery_part(c):
    return [1.0 if "delivery" in c["near"] else 0.0, clip_score(c, "delivery"), 1.0 if c["plausible"] else 0.0,
            1.0 if c["set"] > 0 else 0.0, 1.0 if c["set"] < 0 else 0.0]


def agree(c, sig):
    """A clear ball reaching the plate just as a pop is heard, in a clip where both can be trusted."""
    near = c["near"]
    return "ball" in near and "pop" in near and near["ball"][1]["score"] >= 0 and \
        near["pop"][1]["score"] >= TRUSTED["pop"] and min(sig["trust"][k] for k in ("ball", "pop")) >= 0.3 and \
        abs(near["ball"][0] - near["pop"][0]) <= 0.15


def support_part(c, use, sig, alone=False):
    """What ball and sound add, scaled by how far the clip lets them be trusted: 0 for a clip where they can't be."""
    x = []
    for k in use:
        if k != "delivery":
            w = 1.0 if alone or "delivery" not in use else sig["trust"][k]
            x += [w, w if k in c["near"] else 0.0, w * clip_score(c, k)]
    if sig.get("plate"):   # ideas.py: what the plate looked like at that moment
        import ideas
        x += [1.0, max(-1.0, min(2.0, ideas.plate_at(sig["plate"], c["t"], c.get("upto"))))]
    return x


def refine(c, sig):
    """The candidate's time: a clear ball, else a clear sound where the clip's sound can be trusted, else the delivery."""
    near = c["near"]
    for k in ("ball", "pop"):
        if k in near and near[k][1]["score"] >= TRUSTED[k] and sig["trust"][k] >= 0.3:
            return near[k][0]
    for k in ("delivery", "ball", "pop"):
        if k in near:
            return near[k][0]


def train_fused(truths, sigs, plausible, use):
    rows = []
    for n in sorted(truths):
        marks = truths[n]["pitches"]
        cs = candidates(dict((k, v) for k, v in sigs[n].items() if k in use or k in ("delay", "trust")))
        for c in cs:
            c["plausible"], c["set"] = plausible(n, c["t"]), on_rubber(sigs[n], c["t"])
            t = refine(c, sigs[n])
            p = min(marks, key=lambda p: abs(p["t"] - t))
            if p.get("snapped"):
                y = 1 if abs(t - p["t"]) <= 0.35 else 0
            elif any(-0.4 < t - q["t"] < 1.8 for q in marks if not q.get("snapped")):
                continue   # near a loose mark: it can't say which candidate is right
            else:
                y = 0
            rows.append((c, sigs[n], y))
    pos = max(1, sum(r[2] for r in rows))
    w = max(1.0, (len(rows) - pos) / 3.0 / pos)      # pitches are rare among candidates: count them for a quarter
    learn = lambda x, **k: fit([(x(c, g), y, w if y else 1.0) for c, g, y in rows], l2=1e-2, epochs=20, rate=0.02, **k)
    if "delivery" not in use:
        return {"support": learn(lambda c, g: support_part(c, use, g) + [1.0 if c["plausible"] else 0.0])}
    m = {"delivery": learn(lambda c, g: delivery_part(c))}
    if len(use) > 1:
        m["support"] = learn(lambda c, g: support_part(c, use, g), base=[logit(m["delivery"], delivery_part(c))
                                                                         for c, _, _ in rows])
    return m


def fused(name, sig, models, plausible, use=SIGNALS):
    """[{t, score, near}]: every candidate moment, scored by the signals in `use` that the clip has. Above 0 = a pitch."""
    use = tuple(k for k in use if sig.get(k) is not None)
    if not use:
        return []
    if use in (("ball",), ("pop",)):       # alone, a signal's own score is all there is
        k = use[0]
        return [{"t": e["t"], "score": e["score"] - TRUSTED[k], "near": {k: (e["t"], e)}} for e in sig[k]
                if plausible(name, e["t"])]
    m = models["fused"]["+".join(use)]
    out = []
    for c in candidates(dict((k, v) for k, v in sig.items() if k in use or k in ("delay", "trust", "slack"))):
        c["plausible"] = plausible(name, c["t"], c["upto"]) if "upto" in c else plausible(name, c["t"])
        c["set"] = on_rubber(sig, c["t"])
        if "delivery" in use:
            s = logit(m["delivery"], delivery_part(c))
            s += logit(m["support"], support_part(c, use, sig)) if len(use) > 1 else 0.0
            if len(use) == 3 and agree(c, sig):   # a pitch even where the delivery wasn't recognised
                bp = models["fused"]["ball+pop"]["support"]
                s = max(s, logit(bp, support_part(c, ("ball", "pop"), sig, True) + [1.0 if c["plausible"] else 0.0]))
        else:
            s = logit(m["support"], support_part(c, use, sig) + [1.0 if c["plausible"] else 0.0])
        out.append({"t": refine(c, sig), "score": s, "near": c["near"]})
    return out


# ---------------------------------------------------------------- all of a clip, and training

MODELS = os.environ.get("SIGNAL_MODELS") or os.path.join(os.path.dirname(os.path.abspath(__file__)), "signal_models.json")
_models = None


def models_for(name):
    global _models
    if _models is None:
        with open(MODELS, encoding="utf-8") as f:
            _models = json.load(f)
    return _models["without"].get(name) or _models["all"]


def evaluate(name, src, models):
    """{delivery, ball, pop, delay} of a clip: None for a signal it has no data for."""
    import pitches
    ok = lambda t: pitches.is_plausible(name, t)
    sig = {"delivery": deliveries(name, models, ok), "ball": balls(name, models)}
    sig["pop"] = pops(heard(name, src), models)
    sig["delay"] = sound_delay(sig["pop"], sig["delivery"])
    sig["trust"] = dict((k, trust(sig, k)) for k in ("ball", "pop"))
    sig["rubber"] = rubber(name, sig["delivery"])
    return sig


def heard(name, src):
    import pitches
    env = pitches.envelope(name, src)
    if not env or max(env) < 1.0:
        return None
    return sounds(name, src, env, pitches.background(env), pitches.audio_onsets(env, 4.5, 8.0))


SUBSETS = [("delivery",), ("delivery", "ball"), ("delivery", "pop"), ("ball", "pop"), SIGNALS]


def basic(job):
    """delivery, windup, ball and pop models learned from some clips."""
    names, truths = job
    truths = dict((n, truths[n]) for n in names)
    m = {"delivery": train_delivery(truths), "windup": train_delivery(truths, "windup")}
    import pitches
    hs = dict((n, heard(n, "files")) for n in names)
    seen = {}
    for n in names:
        if not all(p.get("snapped") for p in truths[n]["pitches"]):
            seen[n] = near_loose(truths[n], deliveries(n, m, lambda t: pitches.is_plausible(n, t)) or [])
    m["ball"] = train_ball(truths, seen)
    m["pop"] = train_pop(truths, hs, seen)
    return names, m


def level2(job):
    n, m = job
    return evaluate(n, "files", m)


def train():
    """For every tuning clip, models learned without it. The fused model must see its parts as they are on a clip they
    haven't seen, so it learns from clips scored by models that saw neither that clip nor the one being left out."""
    import multiprocessing
    import pitches
    truths = {}
    for n, kind in bench.split().items():
        p = os.path.join(pitches.TRUTH_DIR, n + ".json")
        if kind == "tune" and os.path.exists(p) and scan_path(n):
            t = json.load(open(p, encoding="utf-8"))
            if t.get("pitchesComplete") and t.get("pitches"):
                truths[n] = t
    names = sorted(truths)
    sets = [tuple(names)] + [tuple(x for x in names if x != a) for a in names]
    sets += [tuple(x for x in names if x not in (a, b)) for i, a in enumerate(names) for b in names[i + 1:]]
    pool = multiprocessing.Pool(max(1, min(8, (os.cpu_count() or 2) - 1)))
    pool.map(heard_cache, names, 1)
    base = dict(pool.map(basic, [(s, truths) for s in sets], 1))
    jobs = [(s, n) for s in sets[:len(names) + 1] for n in s]
    parts = pool.map(level2, [(n, base[tuple(x for x in s if x != n)]) for s, n in jobs], 1)
    pool.close()
    out = {"clips": names, "without": {}}
    for s in sets[:len(names) + 1]:
        sigs = dict((n, e) for (z, n), e in zip(jobs, parts) if z == s)
        m = base[s]
        m["fused"] = dict(("+".join(use), train_fused(dict((n, truths[n]) for n in s), sigs, pitches.is_plausible, use))
                          for use in SUBSETS)
        if len(s) == len(names):
            out["all"] = m
        else:
            out["without"][[n for n in names if n not in s][0]] = m
    trim = lambda o: dict((k, trim(v)) for k, v in o.items()) if isinstance(o, dict) else \
        [trim(v) for v in o] if isinstance(o, list) else float("%.4g" % o) if isinstance(o, float) else o
    with open(MODELS, "w", encoding="utf-8") as f:
        json.dump(trim(out), f, sort_keys=True)
        f.write("\n")
    print("Learned from %s; wrote %s" % (", ".join(names), os.path.relpath(MODELS)))


def heard_cache(n):
    normal(n), ball_paths(n), heard(n, "files")


if __name__ == "__main__":
    if sys.argv[1:] != ["train"]:
        sys.exit(__doc__)
    train()
