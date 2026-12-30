#!/usr/bin/env python3
"""Options on top of the learned signals (signals.py), each a switch, to be measured alone and added to `fused`.

    python3 Tools/Bench/ideas.py train      learn what they need from the tuning clips; writes idea_models.json
    python3 Tools/Bench/ideas.py tune       every option on the tuning clips only, each clip by models that never saw it

- follow   delivery and ball from the wide scan, whose boxes follow the pitcher when the camera moves
- fine     the same with every pose (30 a second) instead of 10
- ball2    the ball from both lists of the wide scan: the first scan's way, and against each pixel's own noise for grainy
           pictures, each list with a model of its own
- plate    what batter, catcher and umpire do around the moment: motion at the plate, and their bodies
- learn    a second look at the clip: its own clearest pitches teach the delivery, ball and pop models (no marks used)
- live     the same looking only back: everything learned from the clip comes from before the minute being judged
- rhythm   the best whole sequence of pitches, by how long pitches are usually apart, instead of one per 8 s

A name is options joined by +: "plate+learn" is fused with both. "@plate", "@ball2", "@ball-follow" (the ball), "@follow"
and "@fine" (the delivery) are that signal alone. Clips without a wide scan (SCAN_WIDE=1 Tools/Bench/scan.sh) use the first scan for follow, fine and ball2.
Standard library only, Python 3.8.
"""
import bisect
import json
import math
import multiprocessing
import os
import random
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import bench  # noqa: E402
import signals as S  # noqa: E402

MODELS = os.environ.get("IDEA_MODELS") or os.path.join(os.path.dirname(os.path.abspath(__file__)), "idea_models.json")
OPTIONS = ("follow", "fine", "ball2", "plate", "learn", "live", "rhythm")
ALONE = ("@follow", "@fine", "@ball-follow", "@ball2", "@plate")
GRID = S.GRID


def have(name, kind):
    return kind if S.scan_path(name, kind) else "scan"


def track_kind(opts):
    return "fine" if "fine" in opts else "follow" if "follow" in opts else "scan"


def ball_kinds(opts):
    """The lists of ball candidates to use, the main one first."""
    if "ball2" in opts:
        return ("wide", "quiet")
    return ("wide",) if "follow" in opts or "fine" in opts else ("scan",)


def balls(name, m, kinds):
    out = S.balls(name, m, kinds[0])
    for k in kinds[1:]:
        out = out + S.balls(name, {"ball": m["ball:" + k]}, k)
    return out


# ---------------------------------------------------------------- plate

PLATE_LAGS = [x / 10.0 for x in range(-20, 13, 2)]
_plate = {}


def plate_tracks(name):
    """Channels at GRID per second of what happens at the plate, each in units of its own spread in the clip: motion (all,
    top, bottom); and from the bodies there the fastest wrist, the mean speed and the lowest hips. Cached."""
    if name in _plate:
        return _plate[name]
    kind = have(name, "wide")
    path = S.scan_path(name, kind)
    if not path:
        return None
    os.makedirs(S.CACHE, exist_ok=True)
    cache = os.path.join(S.CACHE, "%s-plate%d-%s.json" % (name, S.VERSION, kind))
    if os.path.exists(cache) and os.path.getmtime(cache) > os.path.getmtime(path):
        _plate[name] = json.load(open(cache))
        return _plate[name]
    raw = [[] for _ in range(6)]
    prev = None
    with open(path, encoding="utf-8") as f:
        head = json.loads(f.readline())
        asp, H = head["size"][0] / float(head["size"][1]), head["pitcherHeight"]
        for line in f:
            d = json.loads(line)
            if d.get("p") and not d.get("g"):
                for k in range(3):
                    raw[k].append((d["t"], d["p"][k]))
            if "q" not in d:
                continue
            ox, oy = d.get("o", (0, 0))
            now = [[((b[3 * i] - ox) * asp / H, (b[3 * i + 1] - oy) / H, b[3 * i + 2]) for i in range(15)] for b in d["q"]]
            hips = [b[8][1] for b in now if b[8][2] > 0.2]
            if hips:
                raw[5].append((d["t"], max(hips)))
            if prev and 0 < d["t"] - prev[0] < 0.25:
                wrist, body = [], []
                for b in now:
                    best = None
                    for q in prev[1]:
                        m = [math.hypot(u[0] - v[0], u[1] - v[1]) for u, v in zip(b, q) if u[2] > 0.2 and v[2] > 0.2]
                        if len(m) >= 5 and (best is None or sum(m) / len(m) < best[0]):
                            best = (sum(m) / len(m), q)
                    if best and best[0] < 1.5:
                        dt = d["t"] - prev[0]
                        body.append(best[0] / dt)
                        wrist += [math.hypot(b[i][0] - best[1][i][0], b[i][1] - best[1][i][1]) / dt
                                  for i in (4, 7) if b[i][2] > 0.3 and best[1][i][2] > 0.3]
                if body:
                    raw[4].append((d["t"], sum(body) / len(body)))
                if wrist:
                    raw[3].append((d["t"], max(wrist)))
            prev = (d["t"], now)
    end = max([r[-1][0] for r in raw if r] or [0])
    out = []
    for k, r in enumerate(raw):
        ts = [t for t, _ in r]
        mid = S.median([v for _, v in r])
        col = []
        for i in range(int(end * GRID) + 1):
            t, half = i / float(GRID), 0.05 if k < 3 else 0.1
            v = [x for _, x in r[bisect.bisect_left(ts, t - half):bisect.bisect_right(ts, t + half)]]
            v = sum(v) / len(v) if v else mid
            col.append(v if k == 5 else math.log(v / max(mid, 0.02) + 0.15, 2))
        s = sorted(col)
        m, sp = s[len(s) // 2], max((s[int(0.9 * len(s))] - s[int(0.1 * len(s))]) / 2, 0.05)
        out.append([round(max(-4.0, min(4.0, (v - m) / sp)), 3) for v in col])
    S.save(out, cache)
    _plate[name] = out
    return out


def plate_x(tr, t):
    n = len(tr[0])
    ii = [max(0, min(n - 1, int(round((t + g) * GRID)))) for g in PLATE_LAGS]
    return [c[i] for c in tr for i in ii]


def train_plate(truths, seen):
    return S.average([train_plate_once(truths, seen, o) for o in S.orders()])


def train_plate_once(truths, seen, order):
    rnd, rows = random.Random(4 + 1000 * order), []
    for n in sorted(truths):
        tr = plate_tracks(n)
        if not tr:
            continue
        marks = truths[n]["pitches"]
        for t in [p["t"] for p in marks if p.get("snapped")] + seen.get(n, []):
            rows += [(plate_x(tr, t + d), 1, 2.0) for d in (-0.05, 0, 0.05)]
            rows += [(plate_x(tr, t + s * d), 0, 1.0) for s in (-1, 1) for d in (0.3, 0.5, 0.7, 1.0, 1.5)]
        left, end = 1200, len(tr[0]) / float(GRID)
        while left:
            t = rnd.uniform(3, end - 2)
            if min(abs(t - p["t"]) for p in marks) > 2.5:
                rows.append((plate_x(tr, t), 0, 1.0))
                left -= 1
    return S.fit(rows, l2=5e-2, epochs=20, seed=1 + order)


def plate_curve(name, models):
    """How much each moment looks like a pitch arriving, from the plate only: 0 = the clip's ordinary moment, 1 = a clear one
    (its 97th percentile)."""
    tr = plate_tracks(name)
    if not tr:
        return None
    c = [S.logit(models["plate"], plate_x(tr, i / float(GRID))) for i in range(len(tr[0]))]
    s = sorted(c)
    lo, hi = s[len(s) // 2], s[int(0.97 * len(s))]
    return [(v - lo) / max(hi - lo, 1e-6) for v in c]


def plate_at(c, t):
    i = int(round(t * GRID))
    return max(c[max(0, i - 6):i + 7] or [0.0])


# ---------------------------------------------------------------- the clip teaches the models

CLEAR = 12        # clearest pitches of a clip that teach


def blend(model, own, xs):
    """Half the general model, half the clip's own, the latter brought to the general one's scale over xs."""
    a, b = [S.logit(model, x) for x in xs], [S.logit(own, x) for x in xs]
    k = S.spread(a) / S.spread(b)
    shift = sum(a) / len(a) - k * sum(b) / len(b)
    out = dict(model)
    out["w"] = [(u + k * v) / 2 for u, v in zip(model["w"], own["w"])]
    out["b"] = (model["b"] + k * own["b"] + shift) / 2
    return out


def lessons(sig, models, picks, tr, paths, heard, until):
    """Models bent toward the clip by its clearest pitches (times) before `until`."""
    m = dict(models)
    if len(picks) < 5:
        return m
    far = lambda t: min(abs(t - p) for p in picks) > 3
    step = [i / float(GRID) for i in range(50, int(until * GRID), 3)]
    if tr:
        rows = []
        for t in picks:
            rows += [(S.moment(tr, t + d), 1, 1.0) for d in (-0.05, 0, 0.05)]
            rows += [(S.moment(tr, t + d), 0, 1.0) for d in (-1.2, -0.7, -0.4, -0.25, 0.25, 0.4, 0.7, 1.2)]
        own = []
        for o in S.orders():
            rnd = random.Random(6 + 1000 * o)
            rest = [(S.moment(tr, rnd.choice(step)), 0, 1.0) for _ in range(600)]
            own.append(S.fit(rows + rest, l2=1e-2, epochs=15, seed=1 + o))
        own = S.average(own)
        m["delivery"] = blend(models["delivery"], own, [S.moment(tr, t) for t in step[::2]])
    delay = sig.get("delay", 0.0)
    for key, items in (("ball", [(b["t0"] + S.dot(models["ball"]["flight"], S.flight_x(b)), S.ball_x(b)) for b in paths or []
                                 if b["t1"] - b["t0"] >= S.SHORTEST]),
                       ("pop", [(t - delay, x) for t, x in heard or []])):
        items = [(t, x) for t, x in items if t < until]
        rows = [(x, 1, 2.0) for t, x in items if min(abs(t - p) for p in picks) <= 0.15]
        if len(rows) < 5:
            continue
        rows += [(x, 0, 1.0) for t, x in items if far(t)]
        m[key] = blend(models[key], S.fit(rows, l2=1e-1, epochs=15), [x for _, x in items])
    return m


def clearest(cands, until, count=CLEAR):
    out = []
    for c in sorted(cands, key=lambda c: -c["score"]):
        if c["score"] > 0.5 and c["t"] < until and all(abs(c["t"] - t) >= 8 for t in out):
            out.append(c["t"])
    return out[:count]


# ---------------------------------------------------------------- a clip's signals

def curve_events(c, plausible, until, top):
    """signals.deliveries' scoring, with what's ordinary and what's clear for the clip taken from before `until`."""
    ps = S.peaks(c, 3.0)
    old = [(v, t) for v, t in ps if t < until]
    good = [v for v, t in old if plausible(t)] or [v for v, _ in old]
    if len(good) < 3:
        return []
    hi, lo = sum(good[:top]) / len(good[:top]), S.median([v for v, _ in old])
    # Before the clip has shown a clear delivery its peaks are all alike: the scale is then the curve's own spread.
    scale = max(hi - lo, 1.5 * S.spread(c[:max(20, int(min(until, 1e6) * GRID))]))
    return [(t, (v - lo) / scale) for v, t in ps if v > lo]


def windup(models, tr, t):
    return round(max((S.logit(models["windup"], S.moment(tr, t - k / float(GRID))), t - k / float(GRID)) for k in range(18, 53))[1], 2)


def evaluate(name, src, models, opts=()):
    """signals.evaluate with options, plus `plate`, a curve, where asked for. models: one set of idea_models.json."""
    import pitches
    ok = lambda t: pitches.is_plausible(name, t)
    kind, bkind = have(name, track_kind(opts)), ball_kinds(opts) if S.scan_path(name, "wide") else ("scan",)
    m = dict(models)
    m["delivery"], m["windup"] = models["delivery:" + track_kind(opts)], models["windup:" + track_kind(opts)]
    m["ball"] = models["ball:" + ball_kinds(opts)[0]]
    heard = S.heard(name, src)
    if "live" in opts:
        return live(name, m, opts, kind, bkind, heard, ok)
    sig = finish({"delivery": S.deliveries(name, m, ok, kind), "ball": balls(name, m, bkind), "pop": S.pops(heard, m)})
    if "plate" in opts:
        sig["plate"] = plate_curve(name, m)
    if "learn" in opts and sig["delivery"] is not None:
        tr = S.normal(name, kind)
        picks = clearest(together(name, sig, m, ok, opts), 1e9)
        end = len(tr["here"]) / float(GRID)
        m = lessons(sig, dict(m, delivery=S.adapted(m["delivery"], tr, ok)), picks, tr, S.ball_paths(name, bkind[0]), heard, end)
        ev = curve_events(S.curve(m["delivery"], tr), ok, end, S.TOP)
        new = finish({"delivery": [{"t": t, "score": s, "windup": windup(m, tr, t)} for t, s in ev],
                      "ball": balls(name, m, bkind), "pop": S.pops(heard, m)})
        if "plate" in sig:
            new["plate"] = sig["plate"]
        sig = new
    return sig


def finish(sig):
    sig["delay"] = S.sound_delay(sig["pop"], sig["delivery"])
    sig["trust"] = dict((k, S.trust(sig, k)) for k in ("ball", "pop"))
    return sig


def upto(sig, t):
    return dict((k, [e for e in v if e["t"] < t] if isinstance(v, list) else v) for k, v in sig.items() if k != "plate")


def rescaled(tr, until):
    """normal()'s channels measured again by their spread before `until` only."""
    n, out = int(until * GRID), {"here": tr["here"]}
    for c in S.USED:
        s = sorted(tr[c][:n])
        m, sp = s[len(s) // 2], max((s[int(0.9 * len(s))] - s[int(0.1 * len(s))]) / 2, 0.02)
        out[c] = [max(-4.0, min(4.0, (v - m) / sp)) for v in tr[c]]
    return out


def live(name, m, opts, kind, bkind, heard, ok, every=60):
    """The clip a minute at a time, each minute judged by what the minutes before it taught. The first minute, before there is
    anything to learn from, is judged by its own spread and levels."""
    base = S.normal(name, kind)
    if not base:
        return finish({"delivery": None, "ball": None, "pop": S.pops(heard, m)})
    end = len(base["here"]) / float(GRID)
    paths = S.ball_paths(name, bkind[0])
    plate = plate_curve(name, m) if "plate" in opts else None
    out, parts, start = {"delivery": [], "ball": [], "pop": None if heard is None else []}, [], 0.0
    while start < end:
        past = max(start, every)
        tr = rescaled(base, past)
        cut = dict((c, v[:int(past * GRID)]) for c, v in tr.items())
        top = max(3, min(S.TOP, int(past / 60)))
        mm = dict(m, delivery=S.adapted(m["delivery"], cut, ok))
        mm["windup"] = m["windup"]
        for again in (0, 1):
            now = dict((c, v[:int((start + every + 1) * GRID)]) for c, v in tr.items())
            sig = {"delivery": [{"t": t, "score": s, "windup": windup(mm, tr, t)}
                                for t, s in curve_events(S.curve(mm["delivery"], now), ok, past, top)],
                   "ball": balls(name, mm, bkind), "pop": S.pops(heard, mm)}
            seen = finish(upto(sig, past))
            sig["delay"], sig["trust"] = seen["delay"], seen["trust"]
            if plate:
                sig["plate"] = seen["plate"] = plate
            if not again:
                mm = lessons(sig, mm, clearest(together(name, seen, mm, ok, opts), past), cut, paths, heard, past)
        inside = lambda t: start <= t < start + every
        parts.append((start, start + every, sig))
        for k in ("delivery", "ball", "pop"):
            if out[k] is not None and sig[k] is not None:
                out[k] += [e for e in sig[k] if inside(e["t"])]
        start += every
    out.update(delay=parts[-1][2]["delay"], trust=parts[-1][2]["trust"], parts=parts)
    if plate:
        out["plate"] = plate
    return out


# ---------------------------------------------------------------- together

def key(opts):
    """Which fused model an option set needs: only what changes the signals themselves."""
    return "+".join([k for k in ("follow", "fine", "ball2", "plate") if k in opts]) or "base"


def together(name, sig, models, ok, opts):
    plausible = lambda n, t: ok(t)
    if sig.get("parts"):
        out = []
        for a, b, part in sig["parts"]:
            out += [c for c in S.fused(name, part, {"fused": models["fused:" + key(opts)]}, plausible) if a <= c["t"] < b]
        return out
    return S.fused(name, sig, {"fused": models["fused:" + key(opts)]}, plausible)


def density(gaps):
    """How common a gap between two pitches is, against pitches at random: smoothed over the training clips' marks."""
    mean = sum(gaps) / len(gaps)

    def ratio(g):
        x = math.log(g)
        h = sum(math.exp(-0.5 * ((x - math.log(u)) / 0.2) ** 2) for u in gaps) / len(gaps) / (0.2 * 2.5066) / g
        return math.log((h + 1e-5) / (math.exp(-g / mean) / mean))
    return ratio


def sequence(cands, gaps, least, shortest=6.0, weight=0.5):
    """The best sequence of pitches: the sum of their scores above `least` and of how usual the gaps between them are."""
    ratio, cs, best = density(gaps), sorted(cands, key=lambda c: c["t"]), []
    for i, c in enumerate(cs):
        top = (0.0, None)
        for j in range(i - 1, -1, -1):
            g = c["t"] - cs[j]["t"]
            if g >= shortest:
                v = best[j][0] + (0.0 if g > 45 else max(-3.0, min(1.5, weight * ratio(g))))
                if v > top[0]:
                    top = (v, j)
        best.append((top[0] + c["score"] - least, top[1]))
    i = max(range(len(best)), key=lambda k: best[k][0]) if best else None
    out = []
    while i is not None and (out or best[i][0] > 0):
        out.append(cs[i])
        i = best[i][1]
    return out[::-1]


_all = None


def models_for(name):
    global _all
    if _all is None:
        with open(MODELS, encoding="utf-8") as f:
            _all = json.load(f)
    return _all["without"].get(name) or _all["all"]


def detect(name, option, src="files", models=None):
    """Pitches [{t, score, why, windup}] by one of the names in the module's text, or None without the scans it needs."""
    import pitches
    models = models or models_for(name)
    ok = lambda t: pitches.is_plausible(name, t)
    if not S.scan_path(name) or pitches.radar_pitches(name):
        return None
    opts = tuple(option.lstrip("@").split("+")) if option not in ("", "fused") else ()
    least = pitches.FUSED_MIN
    if option == "@plate":
        c = plate_curve(name, models)
        cands = [{"t": t, "score": v - 1.0, "near": {}} for v, t in S.peaks(c) if ok(t)]
        least = 0.0
    elif option[:1] == "@":
        k = "ball" if option.startswith("@ball") else "delivery"
        opts = ("follow",) if option == "@ball-follow" else opts
        sig = evaluate(name, src, models, opts)
        cands = S.fused(name, sig, {"fused": models["fused:" + key(opts)]}, lambda n, t: ok(t), (k,))
        least = 0.0
    else:
        cands = together(name, evaluate(name, src, models, opts), models, ok, opts)
    cands = [c for c in cands if c["t"] >= 0]
    if "rhythm" in opts:
        kept = sequence([c for c in cands if c["score"] > least - 2], models["gaps"], least)
    else:
        kept = []
        for c in sorted((c for c in cands if c["score"] > least), key=lambda c: -c["score"]):
            if all(abs(c["t"] - k["t"]) >= pitches.SCORED_GAP for k in kept):
                kept.append(c)
    out = []
    for c in sorted(kept, key=lambda c: c["t"]):
        d = {"t": round(c["t"], 2), "score": round(S.sigmoid(c["score"]), 2),
             "why": ", ".join("%s %.1f at %.2f" % (k, e["score"], u) for k, (u, e) in sorted(c["near"].items())) or option}
        if "delivery" in c["near"] and "windup" in c["near"]["delivery"][1]:
            d["windup"] = c["near"]["delivery"][1]["windup"]
        out.append(d)
    return out


# ---------------------------------------------------------------- training

FUSED_KEYS = ("base", "follow", "fine", "ball2", "plate", "follow+plate", "follow+ball2", "follow+ball2+plate",
              "ball2+plate", "fine+plate", "fine+ball2", "fine+ball2+plate")


def basic(job):
    names, truths = job
    import pitches
    truths = dict((n, truths[n]) for n in names)
    m = {}
    for kind in ("scan", "follow", "fine"):
        kinds = kind if all(S.scan_path(n, kind) for n in names) else "scan"
        if kinds != kind:
            m["delivery:" + kind], m["windup:" + kind] = m["delivery:scan"], m["windup:scan"]
            continue
        m["delivery:" + kind] = S.train_delivery(truths, "t", kinds)
        m["windup:" + kind] = S.train_delivery(truths, "windup", kinds)
    seen = {}
    for n in names:
        if not all(p.get("snapped") for p in truths[n]["pitches"]):
            first = {"delivery": m["delivery:scan"], "windup": m["windup:scan"]}
            seen[n] = S.near_loose(truths[n], S.deliveries(n, first, lambda t: pitches.is_plausible(n, t)) or [])
    m["ball:scan"] = S.train_ball(truths, seen)
    for kind in ("wide", "quiet"):
        m["ball:" + kind] = S.train_ball(truths, seen, kind) if all(S.scan_path(n, kind) for n in names) else m["ball:scan"]
    m["pop"] = S.train_pop(truths, dict((n, S.heard(n, "files")) for n in names), seen)
    m["plate"] = train_plate(truths, seen)
    m["gaps"] = []
    for n in names:
        ts = sorted(p["t"] for p in truths[n]["pitches"])
        m["gaps"] += [round(b - a, 2) for a, b in zip(ts, ts[1:]) if b - a > 3]
    return names, m


def level2(job):
    """A clip's signals for every fused model, each part worked out once."""
    n, m = job
    import pitches
    ok = lambda t: pitches.is_plausible(n, t)
    dels, ball, out = {}, {}, {}
    pop, plate = S.pops(S.heard(n, "files"), m), plate_curve(n, m)
    for k in FUSED_KEYS:
        opts = tuple(k.split("+"))
        d, b = track_kind(opts), ball_kinds(opts)
        if d not in dels:
            dels[d] = S.deliveries(n, {"delivery": m["delivery:" + d], "windup": m["windup:" + d]}, ok, have(n, d))
        if b not in ball:
            ball[b] = balls(n, dict(m, ball=m["ball:" + b[0]]), b if S.scan_path(n, "wide") else ("scan",))
        out[k] = finish({"delivery": dels[d], "ball": ball[b], "pop": pop})
        if "plate" in opts:
            out[k]["plate"] = plate
    return out


def level3(job):
    truths, sigs = job
    import pitches
    return dict(("+".join(u), S.train_fused(truths, sigs, pitches.is_plausible, u))
                for u in (("delivery",), ("ball", "pop"), ("delivery", "pop"), ("delivery", "ball"), S.SIGNALS))


def tuning_truths():
    import pitches
    out = {}
    for n, kind in bench.split().items():
        p = os.path.join(pitches.TRUTH_DIR, n + ".json")
        if kind == "tune" and os.path.exists(p) and S.scan_path(n):
            t = json.load(open(p, encoding="utf-8"))
            if t.get("pitchesComplete") and t.get("pitches"):
                out[n] = t
    return out


def warm(n):
    for kind in ("scan", "follow", "fine"):
        if S.scan_path(n, kind):
            S.normal(n, kind)
    for kind in ("scan", "wide", "quiet"):
        if S.scan_path(n, kind):
            S.ball_paths(n, kind)
    plate_tracks(n), S.heard(n, "files")


def pool():
    return multiprocessing.Pool(max(1, min(8, (os.cpu_count() or 2) - 1)))


def train():
    truths = tuning_truths()
    names = sorted(truths)
    sets = [tuple(names)] + [tuple(x for x in names if x != a) for a in names]
    sets += [tuple(x for x in names if x not in (a, b)) for i, a in enumerate(names) for b in names[i + 1:]]
    p = pool()
    p.map(warm, names, 1)
    base = dict(p.map(basic, [(s, truths) for s in sets], 1))
    outer = sets[:len(names) + 1]
    jobs = [(s, n) for s in outer for n in s]
    parts = p.map(level2, [(n, base[tuple(x for x in s if x != n)]) for s, n in jobs], 1)
    groups = [(s, k) for s in outer for k in FUSED_KEYS]
    sigs = dict((g, {}) for g in groups)
    for (s, n), e in zip(jobs, parts):
        for k in FUSED_KEYS:
            sigs[s, k][n] = e[k]
    for (s, k), f in zip(groups, p.map(level3, [(dict((n, truths[n]) for n in s), sigs[s, k]) for s, k in groups], 1)):
        base[s]["fused:" + k] = f
    p.close()
    out = {"clips": names, "all": base[outer[0]], "without": dict((a, base[tuple(x for x in names if x != a)]) for a in names)}
    trim = lambda o: dict((k, trim(v)) for k, v in o.items()) if isinstance(o, dict) else \
        [trim(v) for v in o] if isinstance(o, list) else float("%.4g" % o) if isinstance(o, float) else o
    with open(MODELS, "w", encoding="utf-8") as f:
        json.dump(trim(out), f, sort_keys=True)
        f.write("\n")
    print("Learned from %s; wrote %s" % (", ".join(names), os.path.relpath(MODELS)))


def one(job):
    return job, detect(*job)


def tune(options):
    """Scores on the tuning clips only: exact clips within 0.25 and 0.5 s, loose ones within 2 s."""
    import pitches
    truths = tuning_truths()
    p = pool()
    got = dict(p.map(one, [(n, o) for o in options for n in truths], 1))
    p.close()
    for o in options:
        cells, tot = [], {}
        for n in truths:
            exact = any(q.get("snapped") for q in truths[n]["pitches"])
            for m in (0.25, 0.5) if exact else (2.0,):
                pitches.set_match(m)
                k, f, _, x, _ = pitches.score(truths[n], got[n, o] or [])
                a = tot.setdefault(m, [0, 0, 0])
                a[0], a[1], a[2] = a[0] + f, a[1] + k, a[2] + (x or 0)
                if m != 0.25:
                    cells.append("%s %d+%d" % (n, f, x or 0))
        pitches.set_match(0.5)
        print("%-24s %s | %s" % (o, "  ".join("±%g %d/%d +%d" % ((m,) + tuple(a)) for m, a in sorted(tot.items())), " ".join(cells)))


EVERY = ("fused",) + ALONE + OPTIONS + ("ball2+learn", "ball2+plate", "fine+ball2", "fine+ball2+learn", "fine+ball2+plate",
                                        "fine+ball2+plate+learn", "fine+ball2+plate+live",
                                        "fine+ball2+plate+learn+rhythm")

if __name__ == "__main__":
    if sys.argv[1:2] == ["train"]:
        train()
    elif sys.argv[1:2] == ["tune"]:
        tune(sys.argv[2:] or EVERY)
    else:
        sys.exit(__doc__)
