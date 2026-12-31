#!/usr/bin/env python3
"""Pitch detector prototype: find the moment each pitch reaches the plate, and measure it against the owner's marks.

    python3 Tools/Bench/pitches.py                  every clip in clips.tsv
    python3 Tools/Bench/pitches.py SDBM tgW7        named clips
    python3 Tools/Bench/pitches.py --signal ball    one signal alone: delivery | ball | pop, the older audio | setup |
                                                    mound | both | scored, or together: fused, or best (default)
    python3 Tools/Bench/pitches.py --without ball   fused with one signal left out, to see what it adds
    python3 Tools/Bench/pitches.py --match 2        a wider scoring window (default 0.5 s, the labeller's)
    python3 Tools/Bench/pitches.py --record "what changed"
                                                    score every labelled clip by each criterion (delivery, ball, pop,
                                                    the older sound and vision, radar, combined), within 0.25, 0.5
                                                    and 2 s, and add the results to the history the pitch results
                                                    page shows (Tools/Bench/pitch_results.jsonl)
    python3 Tools/Bench/pitches.py --holdout tgW7   mark clips not used for tuning (reported apart)
    python3 Tools/Bench/pitches.py --source stream  sound streamed from YouTube instead of the saved clips
                                                    (default: $BENCH_SOURCE, else files; see bench.py)

Writes ~/DirectorLab/bench/pitches/<clip>.json (the labeller shows it) and prints, per clip: pitches marked,
found, missed, extra, median and 90th-percentile timing error, and how often the time is late vs early.

Signals (see docs/briefs/pitch-detector.md):
- audio: a sharp, short, loud onset in 1-6 kHz (mitt pop, bat crack) well above the local background.
- setup: from the newest bench run's analysis.jsonl, pitcher and batter set, then the pitcher moves while the
  batter stays; the pitch is predicted SETUP_OFFSET s after the delivery starts.
- mound: movement in a box around where the pitcher stands (from the bench run's pitcher boxes), read from the
  video at 30 fps: a delivery is stillness, then motion building to a peak at the follow-through, which comes
  within ~0.1 s of the ball reaching the plate (seen on tgW7: 50.33 vs 50.35, 30.20 vs 30.22).
- both: sound plus the best picture signal there is (mound, else setup). A sound within PAIR_WINDOW of a
  delivery is confident and timed by the sound; either alone is weaker.
- radar: the radar's pitch readings ($BENCH_DIR/radar/<clip>.jsonl, a recording's radar.jsonl with t in clip
  time), each RADAR_LEAD s later: the radar reads the ball in flight, before it reaches the plate.
- delivery, ball, pop: learned from the marks, see signals.py. delivery and ball need the clip's pitch scan (scan.sh).
- best (the default since Dec 31, 2026): fused with 30 poses a second, a second ball finder and what happens at the plate,
  `fine+ball2+plate` in ideas.py. Needs the clip's wide scan (SCAN_WIDE=1 scan.sh); a clip without it gets fused.
- fused: those three together. A delivery is the base; ball and sound add to it as far as the clip shows
  they can be trusted, and a clear ball reaching the plate as a pop is heard is a pitch by itself. Timed by the ball,
  else the pop (less the clip's sound delay), else the delivery. One pitch per SCORED_GAP s, the best scoring at least
  FUSED_MIN. A clip without a pitch scan, or with radar readings, gets `scored` instead.
- scored (the default until Dec 30, 2026): every sound scored as its prominence, minus PRE_WEIGHT x how far the loudest moment in
  the 1.5 s before it stands above the background (a pitch's pop follows a quiet wind-up; chatter and throw-backs
  don't), plus MOTION_WEIGHT x log2 of the mound motion peak in the 1.2 s before it over the clip's median (the
  delivery). One pitch per SCORED_GAP s, the best scoring at least SCORED_MIN. Without sound, mound deliveries.
  Tuned on keR0, Tke, QmSA, h3fV, zRQc (Dec 2026) with --match 2, because those clips' marks sit 0.5-1.2 s
  before the ball reaches the plate. With radar readings for the clip, each reading is a pitch, timed by the
  best sound in the RADAR_SNAP s after it (else RADAR_LEAD after it), and sounds far from any reading are kept
  as pitches the radar missed.

Every signal but the radar drops what falls outside the plausible stretches (two of umpire, batter and
catcher in place: plausible_sections), unless the analysis can't see those people in the clip. --no-plausible
turns that off.

Standard library only (the Mac's Python 3.8) plus ffmpeg. The audio envelope is cached, so reruns take seconds.
"""
import argparse
import array
import glob
import json
import os
import subprocess
import sys

try:
    import audioop
except ImportError:  # gone from Python 3.13; only reading sound needs it, not scoring (history.py, build_site.py)
    audioop = None

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import bench  # noqa: E402

TRUTH_DIR = os.path.expanduser(os.environ.get("TRUTH_DIR", os.path.join(bench.BENCH, "truth")))
BENCH_DIR = bench.BENCH_DIR
FFMPEG = bench.FFMPEG
OUT_DIR = os.path.join(BENCH_DIR, "pitches")
CACHE_DIR = os.path.join(OUT_DIR, "cache")

RATE = 16000
HOP = 160            # 10 ms envelope frames
FPS = RATE // HOP    # envelope frames per second

# Tunables (to be set from labels, not guessed further).
BAND = (1000, 6000)  # Hz
BG_WINDOW = 2.0      # s, local background = median envelope around the frame
RISE_DB = 6.0        # dB rise over 20 ms
PROM_DB = 12.0       # dB above background at the peak
DECAY_DB = 6.0       # must drop this much within DECAY_S: short, not a cheer or a horn
DECAY_S = 0.25
MIN_GAP = 4.0        # s between pitches
SETUP_OFFSET = 1.0   # s from delivery start to the ball at the plate (learn from labels)
PAIR_WINDOW = 0.8    # s around the set-up prediction where an audio onset confirms it
MOUND_PAIR = 0.35    # s between a delivery's motion peak and a sound for them to be the same pitch
MOUND_FPS = 30
MOUND_PEAK = 0.6     # smallest motion peak (mean grey-level change per pixel, 48x36 crop) that can be a delivery
MOUND_STILL = 0.35   # largest mean motion 2.0-1.2 s before the peak: the pitcher was set
MATCH = 0.5          # s, scoring window (same as the labeller)
LATEST = 2.5         # s after the ball: a live call made later than this doesn't find the pitch (`said`, live.py)
WARM_UP = 60.0       # s: live scores are also kept without the first minute, which a real game spends warming up
WARM_MATCH = 2.0     # s around an unsnapped warm-up mark where a detection isn't counted as false
PRE_WEIGHT = 0.5     # scored: dB taken off per dB the 1.5 s before a sound stands above the background
MOTION_WEIGHT = 2.0  # scored: points per doubling of mound motion before the sound
SCORED_MIN = 20.0    # scored: lowest score kept (22 before plausibility took the between-innings sounds out)
SCORED_GAP = 8.0     # scored: s, one pitch per this much
READY_WINDOW = 2.0   # s: the roles flicker from frame to frame, so "there" is judged over this long
READY_SHARE = 0.2    # of those frames
READY_SEEN = 0.05    # fewer than two of them found in this share of frames: the analysis can't judge the clip ("unseen")
READY_GAP = 2.0      # s: shorter breaks between plausible stretches are closed
_plausible = {}      # analysis path -> (mtime, sections); reading an analysis takes about a second
READY_SLACK = 1.0    # s around a plausible stretch that still counts, as marks and roles are that exact
USE_PLAUSIBLE = True # --no-plausible turns it off
NOT_PLAUSIBLE = 100.0  # scored: points off for a sound outside the plausible stretches
RADAR_DIR = os.path.join(BENCH_DIR, "radar")
RADAR_LEAD = 0.5     # s from a radar reading to the ball at the plate (60 ft 6 in at 60-80 mph)
RADAR_SNAP = 1.5     # s after a radar reading where its pitch's sound is looked for
CRITERIA = ("delivery", "ball", "pop", "sound", "vision", "radar", "combined")
WINDOWS = (0.25, 0.5, 2.0)  # s: --record scores within each
FUSED_MIN = 0.5      # fused: lowest score kept (0 = as likely as not on the tuning clips' own candidates)
SOLO_MIN = {"delivery": 0.0, "ball": 0.0, "pop": 0.0}
BEST = "fine+ball2+plate"      # the options of ideas.py that `best` is
_signals = {}        # clip -> its learned signals
HISTORY = os.environ.get("PITCH_HISTORY") or os.path.join(os.path.dirname(os.path.abspath(__file__)), "pitch_results.jsonl")


def clips():
    return [c["name"] for c in bench.clips()]


# ---------------------------------------------------------------- audio

def fresh(cache, src, name):
    """A cache is good while the saved clip it came from hasn't changed since (streams don't change)."""
    if not os.path.exists(cache):
        return False
    v = bench.video_path(name) if src == "files" else None
    return not v or os.path.getmtime(cache) >= os.path.getmtime(v)


def envelope(name, src):
    """Band-passed RMS per 10 ms frame, in dB, or None if the clip has no sound. Cached per source (a stream's
    window is checked once, then never read again)."""
    os.makedirs(CACHE_DIR, exist_ok=True)
    c = bench.clip(name)
    tag = "" if src == "files" else "-stream%.3f" % c["clip0"]
    cache = os.path.join(CACHE_DIR, "%s%s-%d-%d.env" % (name, tag, BAND[0], BAND[1]))
    if fresh(cache, src, name):
        env = array.array("f")
        with open(cache, "rb") as f:
            env.frombytes(f.read())
        return env if len(env) else None
    env = array.array("f")
    try:
        inp = bench.ffmpeg_input(name, "audio", src)
    except bench.BenchError as e:
        sys.stderr.write("  %s: %s\n" % (name, e))
        inp = None
    if inp:
        cmd = [FFMPEG, "-nostdin", "-v", "error"] + inp + ["-vn", "-ac", "1", "-ar", str(RATE),
               "-af", "highpass=f=%d,highpass=f=%d,lowpass=f=%d" % (BAND[0], BAND[0], BAND[1]),
               "-f", "s16le", "-"]
        pcm = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL).stdout
        step = HOP * 2
        log10 = __import__("math").log10
        for i in range(0, len(pcm) - step + 1, step):
            r = audioop.rms(pcm[i:i + step], 2)
            env.append(20 * log10(r + 1.0))
    part = "%s.%d" % (cache, os.getpid())   # put in place whole: another process may be reading it
    with open(part, "wb") as f:
        f.write(env.tobytes())
    os.replace(part, cache)
    return env if len(env) else None


def background(env):
    """Median of the envelope in a BG_WINDOW around each frame (computed every 0.25 s)."""
    half = int(BG_WINDOW * FPS / 2)
    stride = FPS // 4
    n = len(env)
    bg = array.array("f", [0.0]) * n
    for c in range(0, n, stride):
        w = sorted(env[max(0, c - half):c + half])
        m = w[len(w) // 2]
        for j in range(c, min(n, c + stride)):
            bg[j] = m
    return bg


def audio_onsets(env, rise=RISE_DB, least=PROM_DB):
    """Candidate pitch sounds: [(t, prominence dB)]."""
    bg = background(env)
    out = []
    n = len(env)
    decay = int(DECAY_S * FPS)
    i = 2
    while i < n - decay:
        if env[i] - env[i - 2] >= rise:
            p = max(range(i, min(n, i + 4)), key=lambda k: env[k])
            prom = env[p] - bg[p]
            if prom >= least and env[p] - min(env[p:p + decay]) >= DECAY_DB:
                # the time is the onset (the sound starts when the ball arrives), not the peak
                out.append((i / FPS, prom))
                i = p + decay
                continue
        i += 1
    return out


# ---------------------------------------------------------------- set-up break

def analysis_path(name):
    runs = sorted(glob.glob(os.path.join(BENCH_DIR, "runs", "*", name, "analysis.jsonl")), key=os.path.getmtime)
    return runs[-1] if runs else None


def percentile(xs, q):
    if not xs:
        return 0.0
    xs = sorted(xs)
    return xs[min(len(xs) - 1, int(q * len(xs)))]


def setup_breaks(name):
    """Delivery starts: pitcher and batter set and still, then the pitcher moves and the batter doesn't.
    Returns [(t of delivery start, strength 0..1)] or None if the clip has no analysis."""
    path = analysis_path(name)
    if not path:
        return None
    rows = []
    for line in open(path, encoding="utf-8"):
        d = json.loads(line)
        s = d.get("features", {}).get("scene", {})
        rows.append((d["t"], bool(s.get("pitcherOnMound")), bool(s.get("batterAtPlate")),
                     s.get("pitcherSpeed") or 0.0, s.get("batterSpeed") or 0.0))
    speeds = [r[3] for r in rows if r[1]]
    still, move = percentile(speeds, 0.5), percentile(speeds, 0.9)
    bstill = percentile([r[4] for r in rows if r[2]], 0.6)
    # The role flags flicker frame to frame, so judge "set" over the last 2 s rather than demanding every frame.
    out = []
    last = -1e9
    n = len(rows)
    lo = 0
    for i in range(n):
        t = rows[i][0]
        while rows[lo][0] < t - 2.0:
            lo += 1
        past = rows[lo:i]
        if len(past) < 10:
            continue
        mound = sum(r[1] for r in past) / len(past)
        plate = sum(r[2] for r in past) / len(past)
        calm = sum(1 for r in past if r[3] <= still) / len(past)
        now = rows[i:i + 3]
        ps = sum(r[3] for r in now) / len(now)
        bs = sum(r[4] for r in now) / len(now)
        if mound >= 0.6 and plate >= 0.5 and calm >= 0.7 and ps >= move and bs <= bstill and t - last >= MIN_GAP:
            out.append((t, round(min(1.0, (mound + plate + calm) / 3), 2)))
            last = t
    return out


# ---------------------------------------------------------------- mound motion

def mound_box(name):
    """Where the pitcher usually stands, from the newest bench run (median 'P' box), as a crop (x, y, w, h)
    in 0-1 of the frame, top-left origin, with room for the stride. None without an analysis."""
    path = analysis_path(name)
    if not path:
        return None
    xs, ys, ws, hs = [], [], [], []
    for line in open(path, encoding="utf-8"):
        for b in json.loads(line).get("features", {}).get("personBoxes", []):
            if b.get("role") == "P":
                xs.append(b["x"]); ys.append(b["y"]); ws.append(b["w"]); hs.append(b["h"])
    if len(xs) < 50:
        return None
    med = lambda v: sorted(v)[len(v) // 2]
    x, y, w, h = med(xs), med(ys), med(ws), med(hs)
    cw, ch = max(6 * w, 0.05), max(2.2 * h, 0.08)
    cx, cy = x + w / 2, y + h / 2
    return (max(0.0, cx - cw / 2), max(0.0, cy - ch / 2), min(cw, 1.0), min(ch, 1.0))


def mound_motion(name, src):
    """Mean absolute change per pixel between consecutive frames of the mound crop, at MOUND_FPS. Cached."""
    box = mound_box(name)
    if not box:
        return None
    c = bench.clip(name)
    tag = "" if src == "files" else "-stream%.3f" % c["clip0"]
    cache = os.path.join(CACHE_DIR, "%s%s-mound-%.3f-%.3f.mot" % (name, tag, box[0], box[1]))
    mot = array.array("f")
    if fresh(cache, src, name):
        with open(cache, "rb") as f:
            mot.frombytes(f.read())
        return mot if len(mot) else None
    try:
        inp = bench.ffmpeg_input(name, "video", src)
    except bench.BenchError as e:
        sys.stderr.write("  %s: %s\n" % (name, e))
        return None
    W, H = 48, 36
    vf = "crop=iw*%.4f:ih*%.4f:iw*%.4f:ih*%.4f,scale=%d:%d,format=gray,fps=%d" % (
        box[2], box[3], box[0], box[1], W, H, MOUND_FPS)
    cmd = [FFMPEG, "-nostdin", "-v", "error"] + inp + ["-an", "-vf", vf, "-f", "rawvideo", "-"]
    raw = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL).stdout
    F = W * H
    prev = None
    for i in range(0, len(raw) - F + 1, F):
        cur = raw[i:i + F]
        mot.append(0.0 if prev is None else sum(abs(x - y) for x, y in zip(cur, prev)) / float(F))
        prev = cur
    os.makedirs(CACHE_DIR, exist_ok=True)
    part = "%s.%d" % (cache, os.getpid())   # put in place whole: another process may be reading it
    with open(part, "wb") as f:
        f.write(mot.tobytes())
    os.replace(part, cache)
    return mot if len(mot) else None


def deliveries(mot):
    """[(t of the motion peak, peak, stillness before)]: stillness, then motion building to a peak."""
    n = len(mot)
    sm = [0.0] * n
    for i in range(n):  # 0.3 s centred mean
        lo, hi = max(0, i - 4), min(n, i + 5)
        sm[i] = sum(mot[lo:hi]) / (hi - lo)
    out = []
    last = -1e9
    f = MOUND_FPS
    for i in range(2 * f, n - f // 2):
        v = sm[i]
        if v < MOUND_PEAK or v > 4 or v != max(sm[i - f // 2:i + f // 2 + 1]):
            continue
        still = sum(sm[i - 2 * f:i - int(1.2 * f)]) / (int(0.8 * f))
        if still < MOUND_STILL and sm[i - f // 2] < v and i / f - last > MIN_GAP:
            out.append((i / float(f), v, still))
            last = i / float(f)
    return out


# ---------------------------------------------------------------- combine

def plausible_sections(name):
    """When a pitch is plausible: two of the umpire, the batter at the plate and the catcher, from the newest bench run's
    analysis. [[start, end], ...], None without an analysis, or "unseen". Two, not all: from behind the plate one often hides
    the other. The pitcher isn't asked for: the analysis loses him, or takes somebody else for him, on whole cameras (elON kept
    7 of its 20 pitches when he was). On the six tuning clips this holds 124 of 126 pitches and rules out a quarter of the time;
    with the pitcher on the mound it held 105 and ruled out 41% (Dec 2026)."""
    path = analysis_path(name)
    if not path:
        return None
    stamp = os.path.getmtime(path)
    if path in _plausible and _plausible[path][0] == stamp:
        return _plausible[path][1]
    rows, out, lo = [], [], 0
    sums = [0, 0, 0]  # umpire, batter at the plate, catcher
    for line in open(path, encoding="utf-8"):
        d = json.loads(line)
        s = d.get("features", {}).get("scene", {})
        rows.append((d["t"], [bool(s.get(k)) for k in ("umpire", "batterAtPlate", "catcher")]))
        t, seen = rows[-1]
        sums = [a + b for a, b in zip(sums, seen)]
        while rows[lo][0] < t - READY_WINDOW:
            sums = [a - b for a, b in zip(sums, rows[lo][1])]
            lo += 1
        if sum(x / float(len(rows) - lo) >= READY_SHARE for x in sums) >= 2:
            start = max(0.0, t - READY_WINDOW / 2)
            if out and start - out[-1][1] <= READY_GAP:
                out[-1][1] = t
            else:
                out.append([start, t])
    out = [[round(a, 1), round(b, 1)] for a, b in out if b - a >= 1.0]
    if sorted(sum(r[1][k] for r in rows) for k in (0, 1, 2))[1] < READY_SEEN * len(rows):
        out = "unseen"
    _plausible[path] = (stamp, out)
    return out


def is_plausible(name, t):
    """False only where the analysis can judge the clip and says no pitch is possible at t, give or take a second."""
    s = plausible_sections(name) if USE_PLAUSIBLE else None
    return not isinstance(s, list) or any(a - READY_SLACK <= t <= b + READY_SLACK for a, b in s)


def nms(cands, gap):
    """Keep the strongest candidate in each gap-second neighbourhood. cands: [dict with t, score]."""
    kept = []
    for c in sorted(cands, key=lambda c: -c["score"]):
        if all(abs(c["t"] - k["t"]) >= gap for k in kept):
            kept.append(c)
    return sorted(kept, key=lambda c: c["t"])


def radar_pitches(name):
    """[(t, speed)] of the radar's pitch readings for a clip, or None without a radar log."""
    path = os.path.join(RADAR_DIR, name + ".jsonl")
    if not os.path.exists(path):
        return None
    out = []
    for line in open(path, encoding="utf-8"):
        line = line.strip()
        if not line:
            continue
        r = json.loads(line)
        if r.get("role") in (None, "pitch"):
            out.append((float(r["t"]), r.get("speed")))
    return sorted(out)


def scored(name, src):
    """The 'scored' signal (see the top of the file). Returns (pitches, has sound, has picture)."""
    import math
    env = envelope(name, src)
    mot = mound_motion(name, src)
    if env and max(env) < 1.0:  # a silent upload streams as digital silence rather than no sound
        env = None
    radar = radar_pitches(name)
    if not env:
        if radar:
            return ([{"t": round(t + RADAR_LEAD, 2), "score": 0.8, "why": "radar %s, no sound" % sp}
                     for t, sp in radar], False, bool(mot))
        dels = deliveries(mot) if mot else []
        return ([{"t": round(t, 2), "score": round(min(0.6, 0.2 + pk / 5.0), 2),
                  "why": "delivery, no sound (mound motion peak %.1f)" % pk} for t, pk, _ in dels if is_plausible(name, t)],
                False, bool(mot))
    bg = background(env)
    med = 0.01
    if mot:
        v = sorted(mot)
        med = max(v[len(v) // 2], 0.01)
    cands, every = [], []
    for t, prom in audio_onsets(env):
        i = int(t * FPS)
        pre = max(0.0, max(env[max(0, i - int(1.5 * FPS)):i - 5]) - bg[i]) if i > int(1.5 * FPS) + 10 else 0.0
        mo = 0.0
        if mot:
            w = mot[max(0, int((t - 1.2) * MOUND_FPS)):int(t * MOUND_FPS) + 1]
            mo = math.log(max(max(w) / med if w else 1.0, 0.5), 2)
        sc = prom - PRE_WEIGHT * pre + MOTION_WEIGHT * mo - (0 if is_plausible(name, t) else NOT_PLAUSIBLE)
        every.append((t, sc))
        if sc >= SCORED_MIN:
            cands.append({"t": round(t, 2), "score": round(min(1.0, sc / 50.0), 2), "raw": round(sc, 1),
                          "why": "pop %.0f dB, %.0f dB before, mound x%.1f" % (prom, pre, 2 ** mo)})
    for c in cands:
        c["_s"] = c["raw"]
    kept = []
    for c in sorted(cands, key=lambda c: -c["_s"]):
        if all(abs(c["t"] - k["t"]) >= SCORED_GAP for k in kept):
            kept.append(c)
    for c in kept:
        del c["_s"]
    if radar:  # each radar reading is a pitch; the sound only times it
        fused = []
        for t, sp in radar:
            near = [(sc, u) for u, sc in every if t <= u <= t + RADAR_SNAP]
            if near:
                sc, u = max(near)
                fused.append({"t": round(u, 2), "score": 1.0, "why": "radar %s + sound %.0f" % (sp, sc)})
            else:
                fused.append({"t": round(t + RADAR_LEAD, 2), "score": 0.8, "why": "radar %s, no sound" % sp})
        fused += [c for c in kept if all(abs(c["t"] - (t + RADAR_LEAD)) >= SCORED_GAP for t, _ in radar)]
        kept = fused
    return sorted(kept, key=lambda c: c["t"]), True, bool(mot)


def learned(name, src, use):
    """Pitches from the learned signals in `use` (signals.py), or None if the clip has data for none of them."""
    import signals
    models = signals.models_for(name)
    key = (name, src, USE_PLAUSIBLE)
    if key not in _signals:
        _signals[key] = signals.evaluate(name, src, models)
    sig = _signals[key]
    use = tuple(k for k in signals.SIGNALS if k in use and sig[k] is not None)
    if not use:
        return None
    least = FUSED_MIN if len(use) > 1 else SOLO_MIN[use[0]]
    out = []
    for c in signals.fused(name, sig, models, is_plausible, use):
        if c["score"] <= least or c["t"] < 0:
            continue
        d = {"t": round(c["t"], 2), "score": round(1 / (1 + 2.718 ** -c["score"]), 2), "_s": c["score"],
             "why": ", ".join("%s %.1f at %.2f" % (k, e["score"], u) for k, (u, e) in sorted(c["near"].items()))}
        if "delivery" in c["near"]:
            d["windup"] = c["near"]["delivery"][1]["windup"]
        out.append(d)
    kept = []
    for d in sorted(out, key=lambda d: -d["_s"]):
        if all(abs(d["t"] - k["t"]) >= SCORED_GAP for k in kept):
            kept.append(d)
    for d in kept:
        del d["_s"]
    return sorted(kept, key=lambda d: d["t"])


LEARNED = ("delivery", "ball", "pop")


def detect(name, signal, src, without=()):
    if signal == "best":
        import signals
        if not without and signals.scan_path(name, "wide") and not radar_pitches(name):
            import ideas
            env = envelope(name, src)
            return ideas.detect(name, BEST, src) or [], bool(env) and max(env) >= 1.0, True
        signal = "fused"
    if signal in LEARNED + ("fused",):
        use = LEARNED if signal == "fused" else (signal,)
        import signals
        if signal == "fused" and (not signals.scan_path(name) or radar_pitches(name)):
            return scored(name, src)
        env = envelope(name, src)
        return (learned(name, src, [k for k in use if k not in without]) or [], bool(env) and max(env) >= 1.0,
                signals.scan_path(name) is not None)
    if signal == "scored":
        return scored(name, src)
    if signal == "radar":
        r = radar_pitches(name)
        return ([{"t": round(t + RADAR_LEAD, 2), "score": 0.9, "why": "radar %s" % sp} for t, sp in r or []],
                False, False)
    env = envelope(name, src) if signal in ("audio", "both") else None
    onsets = audio_onsets(env) if env else []
    mot = mound_motion(name, src) if signal in ("mound", "both") else None
    dels = deliveries(mot) if mot else None
    breaks = setup_breaks(name) if signal == "setup" or (signal == "both" and not dels) else None
    cands = []
    if signal == "mound" or (signal == "both" and dels and not onsets):
        for t, pk, still in dels or []:
            cands.append({"t": round(t, 2), "score": round(min(0.6, 0.2 + pk / 5.0), 2),
                          "why": "delivery (mound motion peak %.1f)" % pk})
    elif signal == "both" and dels:
        used = set()
        for t, pk, still in dels:
            near = [(abs(ot - t), k) for k, (ot, _) in enumerate(onsets) if abs(ot - t) <= MOUND_PAIR]
            if near:
                k = min(near)[1]
                used.add(k)
                ot, prom = onsets[k]
                cands.append({"t": round(ot, 2), "score": round(min(1.0, 0.65 + prom / 60.0), 2),
                              "why": "audio pop %.0f dB + delivery (peak %+.2f s)" % (prom, t - ot)})
            else:
                cands.append({"t": round(t, 2), "score": round(min(0.5, 0.2 + pk / 6.0), 2),
                              "why": "delivery, no sound (mound motion peak %.1f)" % pk})
        for k, (ot, prom) in enumerate(onsets):
            if k not in used:
                cands.append({"t": round(ot, 2), "score": round(min(0.45, prom / 60.0), 2),
                              "why": "audio pop %.0f dB, no delivery seen" % prom})
    elif signal == "audio" or (signal == "both" and not breaks):
        for t, prom in onsets:
            cands.append({"t": round(t, 2), "score": round(min(1.0, prom / 30.0), 2),
                          "why": "audio pop %.0f dB" % prom})
    elif signal == "setup" or (signal == "both" and not onsets):
        for t, s in breaks or []:
            cands.append({"t": round(t + SETUP_OFFSET, 2), "score": round(0.3 + 0.3 * s, 2),
                          "why": "set-up break at %.2f" % t})
    else:
        used = set()
        for t, s in breaks:
            pred = t + SETUP_OFFSET
            near = [(abs(ot - pred), k) for k, (ot, _) in enumerate(onsets) if abs(ot - pred) <= PAIR_WINDOW]
            if near:
                k = min(near)[1]
                used.add(k)
                ot, prom = onsets[k]
                cands.append({"t": round(ot, 2), "score": round(min(1.0, 0.6 + prom / 60.0), 2),
                              "why": "audio pop %.0f dB + set-up break at %.2f" % (prom, t)})
            else:
                cands.append({"t": round(pred, 2), "score": round(0.25 + 0.2 * s, 2),
                              "why": "set-up break at %.2f, no sound" % t})
        for k, (ot, prom) in enumerate(onsets):
            if k not in used:
                cands.append({"t": round(ot, 2), "score": round(min(0.55, prom / 50.0), 2),
                              "why": "audio pop %.0f dB, no set-up break" % prom})
    cands = [c for c in cands if is_plausible(name, c["t"])]
    return nms(cands, MIN_GAP), bool(env), bool(dels) or breaks is not None


# ---------------------------------------------------------------- scoring

def by_criterion(name, combined, src, without=()):
    """Each criterion's detections: the learned signals, sound (any sharp noise), vision (mound motion, else set-up
    breaks), radar, and `combined`, a signal."""
    vision = detect(name, "mound", src)[0] or detect(name, "setup", src)[0]
    return {"delivery": detect(name, "delivery", src)[0], "ball": detect(name, "ball", src)[0],
            "pop": detect(name, "pop", src)[0], "sound": detect(name, "audio", src)[0], "vision": vision, "radar": detect(name, "radar", src)[0],
            "combined": detect(name, combined, src, without)[0]}


def available(name, src):
    """Which criteria this clip has data for."""
    import signals
    env = envelope(name, src)
    heard, scan = bool(env) and max(env) >= 1.0, signals.scan_path(name) is not None
    return {"delivery": scan, "ball": scan, "pop": heard, "sound": heard, "radar": radar_pitches(name) is not None,
            "vision": analysis_path(name) is not None, "combined": True}


def set_match(m):
    global MATCH
    MATCH = m


def score(truth, det):
    """Same rule as the labeller: each marked pitch pairs with the nearest unused detected one within MATCH s,
    closest pairs first. Returns found, missed, extra (None if pitches aren't complete), timing errors (det - truth)."""
    marked = [p for p in truth.get("pitches", []) if p.get("kind") != "warmup"]
    # a warm-up pitch is neither found nor extra. Its mark is rarely exact, so an unsnapped one covers WARM_MATCH s.
    warm = [(p["t"], MATCH if p.get("snapped") else max(MATCH, WARM_MATCH))
            for p in truth.get("pitches", []) if p.get("kind") == "warmup"]
    pairs = sorted((abs(d["t"] - m["t"]), i, j) for i, m in enumerate(marked) for j, d in enumerate(det)
                   if abs(d["t"] - m["t"]) <= MATCH and d.get("said", m["t"]) - m["t"] <= LATEST)
    mi, dj, errs = set(), set(), []
    for _, i, j in pairs:
        if i in mi or j in dj:
            continue
        mi.add(i)
        dj.add(j)
        if marked[i].get("from") != "detector":
            errs.append(det[j]["t"] - marked[i]["t"])
    extra = None
    if truth.get("pitchesComplete"):
        extra = sum(1 for j, d in enumerate(det) if j not in dj and all(abs(d["t"] - w) > m for w, m in warm))
    missed = [marked[i]["t"] for i in range(len(marked)) if i not in mi]
    return len(marked), len(mi), missed, extra, errs


def fmt_err(errs):
    if not errs:
        return "-", "-", "-"
    a = sorted(abs(e) for e in errs)
    late = sum(1 for e in errs if e > 0.04)
    early = sum(1 for e in errs if e < -0.04)
    return "%.2f" % a[len(a) // 2], "%.2f" % a[min(len(a) - 1, int(0.9 * len(a)))], "%d/%d" % (late, early)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("clips", nargs="*")
    ap.add_argument("--signal", default="best",
                    choices=LEARNED + ("best", "fused", "audio", "setup", "mound", "both", "scored", "radar"))
    ap.add_argument("--without", nargs="*", default=[], choices=LEARNED, help="signals to leave out; what is left is fused, without the options")
    ap.add_argument("--holdout", nargs="*", default=None,
                    help="clips reported apart as held out (default: the test clips in split.tsv)")
    ap.add_argument("--misses", action="store_true", help="list each missed and extra pitch")
    ap.add_argument("--source", choices=bench.SOURCES, default=None)
    ap.add_argument("--record", metavar="NOTE",
                    help="score every labelled clip by each criterion and add it to the results history; "
                         "--signal is what counts as 'combined'")
    ap.add_argument("--options", action="store_true", help="with --record: also every other detector and option")
    ap.add_argument("--whole", action="store_true", help="with --record: read each clip whole, as until Dec 31, 2026, and not live (live.py)")
    ap.add_argument("--match", type=float, default=MATCH,
                    help="scoring window in s (default %.1f, the labeller's rule)" % MATCH)
    ap.add_argument("--no-plausible", action="store_true", help="keep detections when no pitch is plausible")
    a = ap.parse_args()
    global USE_PLAUSIBLE
    USE_PLAUSIBLE = not a.no_plausible
    set_match(a.match)
    src = bench.source(a.source)
    if a.holdout is None:
        a.holdout = [n for n, kind in bench.split().items() if kind == "test"]
    if a.record is not None:
        return record(a)
    names = a.clips or clips()
    os.makedirs(OUT_DIR, exist_ok=True)
    print("%-6s %-5s %-5s %6s %5s %6s %5s %6s %6s %9s" % ("clip", "sound", "setup", "marked", "found", "missed",
                                                          "extra", "med s", "p90 s", "late/early"))
    tot = {"tune": [0, 0, 0, 0, []], "holdout": [0, 0, 0, 0, []]}
    for name in names:
        if src == "files" and not bench.video_path(name):
            print("%-6s (not saved; --source stream to stream it)" % name)
            continue
        if src == "stream" and not bench.clip(name)["exact"]:
            sys.stderr.write("  %s: clip0 not measured (Tools/Bench/align.py %s): times may be off by a few s\n"
                             % (name, name))
        det, has_audio, has_setup = detect(name, a.signal, src, a.without)
        with open(os.path.join(OUT_DIR, name + ".json"), "w", encoding="utf-8") as f:
            have = available(name, src)
            json.dump({"clip": name, "signal": a.signal, "source": src, "pitches": det,
                       "criteria": {c: [d["t"] for d in dets] if have[c] else None
                                    for c, dets in by_criterion(name, a.signal, src, a.without).items()}}, f, indent=1)
        truth = {}
        try:
            truth = json.load(open(os.path.join(TRUTH_DIR, name + ".json"), encoding="utf-8"))
        except (OSError, ValueError):
            pass
        flags = ("yes" if has_audio else "no", "yes" if has_setup else "no")
        if not truth.get("pitches"):
            print("%-6s %-5s %-5s %6s %5s %6s %5s   (%d detected, no pitch labels)" % (
                (name,) + flags + ("-",) * 4 + (len(det),)))
            continue
        n, found, missed, extra, errs = score(truth, det)
        med, p90, le = fmt_err(errs)
        tag = " (held out)" if name in a.holdout else ""
        print("%-6s %-5s %-5s %6d %5d %6d %5s %6s %6s %9s%s" % (
            name, flags[0], flags[1], n, found, len(missed), "-" if extra is None else extra, med, p90, le, tag))
        t = tot["holdout" if name in a.holdout else "tune"]
        t[0] += n; t[1] += found; t[2] += len(missed); t[3] += extra or 0; t[4] += errs
        if a.misses:
            for m in missed:
                print("         missed %.2f" % m)
            for d in det:
                if all(abs(d["t"] - p["t"]) > MATCH for p in truth.get("pitches", [])):
                    print("         extra  %.2f  %s" % (d["t"], d["why"]))
    for k, t in tot.items():
        if t[0]:
            med, p90, le = fmt_err(t[4])
            print("%-18s %6d %5d %6d %5d %6s %6s %9s   found %.0f%%" % (
                "total " + k, t[0], t[1], t[2], t[3], med, p90, le, 100.0 * t[1] / t[0]))


def summary(truth, det):
    """A score within MATCH as the history keeps it."""
    _, found, missed, extra, errs = score(truth, det)
    e = sorted(abs(x) for x in errs)
    return {"found": found, "missed": len(missed), "extra": extra,
            "errMedian": round(e[len(e) // 2], 3) if e else None,
            "errP90": round(e[min(len(e) - 1, int(0.9 * len(e)))], 3) if e else None,
            "late": sum(1 for x in errs if x > 0.04), "early": sum(1 for x in errs if x < -0.04)}


def windup_error(real, det):
    """Median error in s of the windup's start, over the exact marks found within MATCH."""
    e = []
    for p in real:
        near = [d for d in det if "windup" in d and abs(d["t"] - p["t"]) <= MATCH]
        if "windup" in p and near:
            e.append(abs(min(near, key=lambda d: abs(d["t"] - p["t"]))["windup"] - p["windup"]))
    return round(sorted(e)[len(e) // 2], 3) if e else None


def exact_only(truth):
    """The truth with only its exact marks to find. A loose one counts neither way, like a loose warm-up mark."""
    return dict(truth, pitches=[p if p.get("snapped") else dict(p, kind="warmup") for p in truth["pitches"]])


def in_windows(truth, det):
    keep, at = MATCH, {}
    for m in sorted(set(WINDOWS + (MATCH,))):
        set_match(m)
        at["%g" % m] = summary(truth, det)
    set_match(keep)
    return at


def warmed_up(truth, det):
    """The score without the first minute: its pitches count neither way."""
    later = dict(truth, pitches=[p if p["t"] >= WARM_UP else dict(p, kind="warmup") for p in truth["pitches"]])
    det = [d for d in det if d["t"] >= WARM_UP]
    return {"marked": sum(1 for p in later["pitches"] if p.get("kind") != "warmup"), "at": in_windows(later, det)}


def live_extra(truth, det):
    """What a live row has besides: when the calls were made, how long after the ball, and the score after the warm-up."""
    delays = []
    for p in truth["pitches"]:
        near = [d for d in det if p.get("snapped") and abs(d["t"] - p["t"]) <= 0.5]
        if near:
            delays.append(min(near, key=lambda d: abs(d["t"] - p["t"]))["said"] - p["t"])
    return {"live": True, "said": [d["said"] for d in det], "warmedUp": warmed_up(truth, det),
            "delayMedian": round(percentile(delays, 0.5), 2) if delays else None, "delayP90": round(percentile(delays, 0.9), 2) if delays else None}


def clip_rows(job):
    """One clip's results: a row per criterion, or the row of one option of ideas.py (criterion "opt:<name>")."""
    name, option, a, common = job
    truth = json.load(open(os.path.join(TRUTH_DIR, name + ".json"), encoding="utf-8"))
    src = a.source or ("files" if bench.video_path(name) else "stream")
    if option and option[:5] == "live:":
        import live
        dets = {option[5:]: live.called(name, option[5:])}
        have = {k: v is not None for k, v in dets.items()}
        dets = {k: v or [] for k, v in dets.items()}
    elif option:
        import ideas
        det = detect(name, "scored", src)[0] if option == "before" else ideas.detect(name, option, src)
        have, dets = {"opt:" + option: det is not None}, {"opt:" + option: det or []}
    else:
        have, dets = available(name, src), by_criterion(name, a.signal, src, a.without)
    env = envelope(name, src)
    minutes = round(len(env) / FPS / 60.0, 2) if env else round(bench.clip(name).get("duration", 600) / 60.0, 2)
    real = [p for p in truth["pitches"] if p.get("kind") != "warmup"]
    exact = sum(1 for p in real if p.get("snapped"))
    rows = []
    for crit in dets if option else CRITERIA:
        det = dets[crit]
        row = dict(common, match=MATCH, source=src, clip=name, set="test" if name in a.holdout else "tune", criterion=crit,
                   available=have[crit], marked=len(real), exact=exact, detected=len(det), minutes=minutes,
                   times=[d["t"] for d in det], at=in_windows(truth, det))
        if exact:
            row["exactAt"] = in_windows(exact_only(truth), det)
        row.update(row["at"]["%g" % MATCH])
        if crit in ("delivery", "combined") or option:
            row["windupMedian"] = windup_error(real, det)
        if option and option[:5] == "live:":
            row.update(live_extra(truth, det))
            import cost
            row["cost"] = cost.cost(crit)      # what running it takes (cost.py); older rows have none: "not measured"
        rows.append(row)
    return rows


def record(a):
    """Scores every labelled clip by each criterion, and by every option of ideas.py if they are trained, and appends one
    line per clip and criterion to HISTORY ($PITCH_HISTORY: another file; the held-out clips' scores then aren't printed).
    Each clip is read from its saved file when there is one, else streamed (unless --source says otherwise)."""
    import datetime
    import multiprocessing
    import history
    here = os.path.dirname(os.path.abspath(__file__))
    git = lambda *args: subprocess.run(["git", "-C", here] + list(args), stdout=subprocess.PIPE,
                                       stderr=subprocess.DEVNULL).stdout.decode().strip()
    changed = [l for l in git("status", "--porcelain", "--", here).splitlines() if l.endswith(".py")]
    common = {"run": datetime.datetime.now().strftime("%Y-%m-%dT%H:%M:%S"), "commit": git("rev-parse", "--short", "HEAD"),
              "dirty": bool(changed), "note": a.record, "marks": history.marks()[1]}
    if a.clips:
        common["partial"] = True  # only some clips, so the results page leaves it out of the comparison over time
    names = []
    for name in a.clips or clips():
        try:
            if json.load(open(os.path.join(TRUTH_DIR, name + ".json"), encoding="utf-8")).get("pitches"):
                names.append(name)
        except (OSError, ValueError):
            continue
    options = [None]
    import live
    if not a.whole:
        options = ["live:" + o for o in (live.EVERY if a.options else live.EVERY[:1])]
    try:
        import ideas
        if a.whole and a.options and os.path.exists(ideas.MODELS):
            options += ["before"] + [o for o in ideas.EVERY if o != (BEST if a.signal == "best" else a.signal)]
    except ImportError:
        pass
    pool = multiprocessing.Pool(max(1, min(6, (os.cpu_count() or 2) - 1)))
    rows = [r for rs in pool.map(clip_rows, [(n, o, a, common) for n in names for o in options], 1) for r in rs]
    pool.close()
    with open(HISTORY, "a", encoding="utf-8") as f:
        for r in rows:
            f.write(json.dumps(r, sort_keys=True) + "\n")
    print("Exact marks within 0.25 and 0.5 s, all marks within 2 s: found/marked +false")
    for kind in ("tune", "test"):
        if kind == "test" and os.environ.get("PITCH_HISTORY"):
            print("Held-out clips: scored, not shown (trial history)")
            continue
        print({"tune": "Tuning clips", "test": "Held-out clips"}[kind])
        for crit in sorted(set(r["criterion"] for r in rows), key=lambda c: [r["criterion"] for r in rows].index(c)):
            of = [r for r in rows if r["criterion"] == crit and r["set"] == kind and r["available"]]
            cells = []
            for w in WINDOWS:
                k = "exactAt" if w < 1 else "at"
                got = [(r[k]["%g" % w], r["exact"] if w < 1 else r["marked"]) for r in of if k in r]
                cells.append("%3d/%-3d +%-3d" % (sum(g["found"] for g, _ in got), sum(m for _, m in got),
                                                sum(g["extra"] or 0 for g, _ in got)))
            print("  %-22s %s%s" % (crit, "  ".join(cells), "" if of else " (no data)"))
    print("Added %d results to %s (run %s). See them on the labeller's Pitch results page." % (
        len(rows), os.path.relpath(HISTORY), common["run"]))


if __name__ == "__main__":
    main()
