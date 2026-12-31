#!/usr/bin/env python3
"""Pitches found as in a live game: every step uses only what came up to the moment of the decision, and a call is never changed.

    python3 Tools/Bench/live.py prepare [clip ...]    reads the clips the way a live game would (~10 min each); needs run.sh and mound.py
    python3 Tools/Bench/live.py score [option ...]    scores on the marked clips, each by models learned without it
    python3 Tools/Bench/live.py check [clip ...]      cuts clips short and tests that the calls up to there stay the same

Models learned on other clips may have seen those whole. Of the clip itself:
- Camera: its movement is measured against the clip's first picture, by the median of the last three readings.
- Pitcher and plate: mound.py's choice every 30 s from what came before; until 30 s, whoever the analysis calls the pitcher.
  When the choice changes, the new place is read back from the recording, as a phone could.
- Levels, spreads, the pitcher's own model, the sound's delay and how far ball and sound can be trusted: learned again at each
  of LEARN from everything before.
- A pitch is called DECIDE s after its ball reached the plate, from signals complete by then, unless something in the next
  LOOK s already looks better or a call was made less than GAP s ago.

Each clip has a folder in ~/DirectorLab/bench/live. `check` copies it with every file cut at some second, works everything out
again from the copy, and compares."""
import array
import bisect
import json
import math
import multiprocessing
import os
import shutil
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import bench    # noqa: E402
import ideas    # noqa: E402
import mound    # noqa: E402
import pitches  # noqa: E402
import signals as S  # noqa: E402

DIR = os.environ.get("LIVE_DIR", os.path.join(bench.BENCH_DIR, "live"))      # another folder: notes thinned out, to try a cheaper reading
FIRST = (10, 20)                               # s: the analysis's own pitcher, if it has one
CHOOSE = tuple(range(30, 601, 30))             # s: when the pitcher's place is judged again
LEARN = (0, 20, 40, 60, 90) + tuple(range(120, 601, 60))
DECIDE, LOOK, GAP = 2.2, 0.6, 8.0
LATEST = pitches.LATEST                        # s after the ball: a later call doesn't count
STAY = 0.5                                     # how much better another place must look
DONE = {"delivery": 1.6, "pop": 1.5}           # s after its own time until a signal is complete (a ball: when its path ends)


def median(v):
    return sorted(v)[len(v) // 2]


# ---------------------------------------------------------------- a clip's folder

def rows_of(path):
    with open(path, encoding="utf-8") as f:
        return [json.loads(line) for line in f]


def moves_from(seen, h=0.06):
    """[[from second, dx, dy]] against the first picture. seen: [[t, x, y]] every 2 s, each measured from pictures up to t + 0.5."""
    out, now = [], (0.0, 0.0)
    for i in range(2, len(seen)):
        dx, dy = median([s[1] for s in seen[i - 2:i + 1]]), median([s[2] for s in seen[i - 2:i + 1]])
        if abs(dx) < 0.3 and abs(dy) < 0.3 and math.hypot((dx - now[0]) * 16 / 9, dy - now[1]) > h / 6:
            now = (dx, dy)
            out.append([seen[i][0] + 0.5, round(dx, 4), round(dy, 4)])
    return out


def key(p):
    return "%.4f_%.4f_%.4f" % tuple(p[:3])


class Clip(object):
    """A clip's folder: what was seen and heard, never read past the time asked for."""

    def __init__(self, name, folder=None):
        self.name, self.dir = name, folder or os.path.join(DIR, name)
        self.moves = moves_from(rows_of(self.path("camera.json"))[0])
        self.boxes = rows_of(self.path("analysis.jsonl"))          # t, umpire/batter/catcher there, [x, y, w, h, role]
        self.people = rows_of(self.path("people.jsonl"))
        self.models = S.models_for(name)
        self.end = self.boxes[-1]["t"]
        self._place, self._heard, self._read, self._tried, self._known = {}, None, {}, {}, []
        self._chosen, self._own = None, {}

    def path(self, *p):
        return os.path.join(self.dir, *p)

    def still(self, t):
        return ([(0, 0)] + [m[1:] for m in self.moves if m[0] <= t])[-1]

    # ---- who stands where
    def everybody(self, until):
        own, theirs, last = [], [], -9
        for d in self.people:
            if d["t"] + 0.3 <= until:
                dx, dy = self.still(d["t"])
                own += [(d["t"], x + w / 2 - dx, y + h - dy, h) for x, y, w, h, _ in d["p"]]
        for d in self.boxes:
            if d["t"] - last >= 3 and d["t"] <= until:
                last = d["t"]
                dx, dy = self.still(d["t"])
                theirs += [(d["t"], b[0] + b[2] / 2 - dx, b[1] + b[3] - dy, b[3], b[4]) for b in d["b"]]
        return own, theirs, until / 3.0

    def roles(self, until):
        """{role: its median box so far}, where it was seen at all often."""
        got = {}
        for d in self.boxes[::3]:
            if d["t"] > until:
                break
            dx, dy = self.still(d["t"])
            for b in d["b"]:
                if b[4] in "PCBU":
                    got.setdefault(b[4], []).append((b[0] - dx, b[1] - dy, b[2], b[3]))
        return dict((k, [median([r[i] for r in v]) for i in range(4)]) for k, v in got.items() if len(v) >= 10)

    def heard(self):
        """[(t, features)] of every sharp sound, or None without sound."""
        if self._heard is None:
            pcm, env = array.array("h"), array.array("f")
            for a, f in ((pcm, "sound.s16"), (env, "sound.env")):
                if os.path.exists(self.path(f)):
                    with open(self.path(f), "rb") as g:
                        a.frombytes(g.read())
            self.env = env if len(env) and max(env) >= 1.0 else None
            self._heard = [] if self.env is None else S.spectra(pcm, env, pitches.background(env), pitches.audio_onsets(env, 4.5, 8.0))
        return self._heard if self.env is not None else None

    def places_to_read(self, until):
        """mound.tries at `until`. A place already being read keeps the spot it was first given, so its poses go on."""
        for t in CHOOSE:
            if t <= until and t not in self._tried:
                ps, home = mound.tries(self.name, t, self.everybody(t))
                for i, p in enumerate(ps):
                    same = [q for q in self._known if mound.near((0,) + q, (0,) + p[:3], 0.35, 0.25, 1.25)]
                    if not same:
                        self._known.append(tuple(p[:3]))
                    ps[i] = (same or [tuple(p[:3])])[0] + (p[3],)
                self._tried[t] = ps, home
        return self._tried[until]

    def place_tracks(self, p, until):
        if key(p) not in self._place:
            self._place[key(p)] = S.read_poses(self.path("places", key(p) + ".jsonl"), "scan")
        return S.as_tracks(before(self._place[key(p)], until), until)

    def choices(self):
        """[(second, region)]: where the pitcher and the plate are taken to be from then on."""
        if self._chosen is None:
            self._chosen = self._choose()
        return self._chosen

    def _choose(self):
        pops = self.heard()
        sounds = sorted(p["t"] for p in S.pops(pops, self.models) or [] if p["score"] >= S.TRUSTED["pop"])
        now, out = None, []
        for t in FIRST + CHOOSE:
            if t > self.end:
                break
            roles, best = self.roles(t), []
            old = roles.get("P")
            old = old and (old[0] + old[2] / 2, old[1] + old[3], old[3])
            home = None
            if t in FIRST:
                place = old
            else:
                ps, home = self.places_to_read(t)
                for p in ps:
                    tr = self.place_tracks(p, t)
                    if not tr["here"]:
                        continue
                    own = bool(old) and mound.near((0,) + p[:3], (0,) + old, 0.6, 0.5, 1.4)
                    e = dict(mound.evidence(self.name, tr, [s for s in sounds if s + 1.5 <= t], t), share=p[3], analysis=own)
                    best.append((mound.grade(e) + (STAY if now and mound.alike(p, now["place"]) else 0), p[:3]))
                place = max(best)[1] if best else now["place"] if now else old
            if not place:
                continue
            plates = [v for k, v in roles.items() if k != "P"]
            x, feet, h = place
            if not plates:
                plates = [[home[0] - 0.6 * home[2], home[1] - home[2], 1.2 * home[2], home[2]]] if home else \
                    [[x - 1.5 * h, feet - 0.2 * h, 3 * h, 2 * h]]      # nobody known at the plate: below the pitcher
            new = dict(mound.regions(x, feet, h, plates), place=[round(v, 4) for v in place])
            if not now or not same_view(now, new):
                now = new
                out.append((t, new))
        return out

    # ---- reading a region
    def scan(self, region):
        return self.path("scans", view(region), "pitchscan.jsonl")

    def reader(self, region):
        k = view(region)
        if k not in self._read:
            self._read[k] = Reader(self, self.scan(region))
        return self._read[k]

    def seen_at_plate(self, t, upto=None):
        """pitches.is_plausible, from what was seen until `upto`, or DECIDE s after t."""
        upto = t + DECIDE if upto is None else upto
        if not hasattr(self, "_sums"):
            self._times, sums = [d["t"] for d in self.boxes], [[0, 0, 0]]
            for d in self.boxes:
                sums.append([a + b for a, b in zip(sums[-1], d["r"])])
            self._sums = sums
            self._there = []
            for i, u in enumerate(self._times):
                lo = bisect.bisect_left(self._times, u - pitches.READY_WINDOW)
                got = [a - b for a, b in zip(sums[i + 1], sums[lo])]
                self._there.append(sum(x / float(i + 1 - lo) >= pitches.READY_SHARE for x in got) >= 2)
        k = bisect.bisect_right(self._times, upto)
        if not k or sorted(self._sums[k])[1] < pitches.READY_SEEN * k:
            return True                                                # the analysis can't judge this clip so far
        a = bisect.bisect_left(self._times, t - pitches.READY_SLACK)
        b = bisect.bisect_right(self._times, min(upto, t + pitches.READY_SLACK + pitches.READY_WINDOW / 2))
        return any(self._there[a:b])


def before(poses, until):
    p, mt, mv, kind = poses
    k = bisect.bisect_right(mt, until)
    return [q for q in p if q[0] <= until], mt[:k], mv[:k], kind


def view(region):
    import hashlib
    what = [region[k] for k in ("mound", "plate", "corridor", "pitcherHeight")]
    return hashlib.md5(json.dumps(what).encode()).hexdigest()[:10]


def same_view(a, b):
    """Near enough that reading the picture again isn't worth it."""
    if not mound.near((0,) + tuple(a["place"]), (0,) + tuple(b["place"]), 0.3, 0.2, 1.25):
        return False
    p, q = a["plate"], b["plate"]
    w = min(p[0] + p[2], q[0] + q[2]) - max(p[0], q[0])
    h = min(p[1] + p[3], q[1] + q[3]) - max(p[1], q[1])
    both = max(0, w) * max(0, h)
    return both > 0.6 * (p[2] * p[3] + q[2] * q[3] - both)


class Reader(object):
    """One region's scan, with everything whose value depends only on a moment and what is around it worked out once."""

    def __init__(self, clip, path):
        self.clip, self.poses = clip, {}
        self.path = path
        self.paths = {}
        self.plate = ideas.plate_rows(path)
        self.at = S.roots_in(path)

    def tracks(self, kind, until):
        if kind not in self.poses:
            self.poses[kind] = S.read_poses(self.path, kind)
        tr = S.as_tracks(self.poses[kind], until)
        return ideas.rescaled(tr, until)

    def balls(self, kind):
        if kind not in self.paths:
            self.paths[kind] = S.paths_in(self.path, kind)
        return self.paths[kind]


# ---------------------------------------------------------------- signals, learned from the past

def scored_paths(m, paths):
    out = []
    for b in paths:
        if b["t1"] - b["t0"] >= S.SHORTEST:
            out.append({"t": b["t0"] + S.dot(m["flight"], S.flight_x(b)), "score": S.logit(m, S.ball_x(b)), "done": b["t1"] + 0.2})
    return out


def part(clip, region, m, opts, start, end):
    """The signals for pitches between start and end, by what the clip showed before start."""
    rd, ok, past = clip.reader(region), clip.seen_at_plate, float(start)
    kind = ideas.track_kind(opts)
    mm = dict(m, delivery=m["delivery:" + kind], windup=m["windup:" + kind], ball=m["ball:" + ideas.ball_kinds(opts)[0]])
    if "taught" in opts:
        mm["delivery"] = m["delivery:taught"]
    tr = rd.tracks(kind, past)
    n = int((end + 1.2) * S.GRID)
    now, cut = dict((c, v[:n]) for c, v in tr.items()), dict((c, v[:int(past * S.GRID)]) for c, v in tr.items())
    paths = [b for k in ideas.ball_kinds(opts) for b in rd.balls(k)]
    heard = clip.heard()
    top = max(3, min(S.TOP, int(past / 60)))
    if "same" not in opts:
        own = (rd.path, kind, "taught" in opts, start)    # the same for every option with the same poses
        if own not in clip._own:
            clip._own[own] = S.adapted(mm["delivery"], cut, ok)
        mm["delivery"] = clip._own[own]
    else:
        mm["delivery"] = S.average(mm["delivery"]["each"])
    plate = ideas.likeness(ideas.in_own_spread(rd.plate[0], min(rd.plate[1], end + 4), past), m, past) if "plate" in opts else None
    for again in (0, 1):
        curve = S.curve(mm["delivery"], now)
        sig = {"delivery": [{"t": t, "score": s} for t, s in events(curve, ok, past, top)] if curve else [],
               "ball": scored_paths(mm["ball"], paths), "pop": S.pops(heard, mm)}
        seen = ideas.upto(sig, past)
        seen["delay"] = S.sound_delay(seen["pop"], seen["delivery"])
        seen["trust"] = dict((k, S.trust(seen, k)) for k in ("ball", "pop"))
        seen["rubber"] = S.usual_place([a for a in rd.at if a[0] <= past], seen["delivery"])
        if seen["rubber"]:                       # the place is learned from the past; where he stands now is seen now
            seen["rubber"].update(at=rd.at, ts=[a[0] for a in rd.at])
        for k in ("delay", "trust", "rubber"):
            sig[k] = seen[k]
        if plate:
            sig["plate"] = seen["plate"] = plate
        if not again and "same" not in opts and start >= 60:
            mm = ideas.lessons(sig, mm, ideas.clearest(ideas.together(clip.name, seen, dict(m, **mm), ok, model_opts(opts)), past), cut,
                               rd.balls(ideas.ball_kinds(opts)[0]), heard, past)
    for k in ("delivery", "ball", "pop"):
        if sig[k] is not None:
            sig[k] = [e for e in sig[k] if start - 5 <= e["t"] < end + 3]
            for e in sig[k]:
                e.setdefault("done", e["t"] + DONE.get(k, 0))
    for e in sig["delivery"]:
        e["windup"] = ideas.windup(mm, tr, e["t"])
    return sig


def events(c, plausible, until, top):
    """[(t, score)] of the delivery curve's peaks. A higher one within 3 s hides a lower one only if it came first."""
    ps = [(v, i) for i, v in enumerate(c) if v == max(c[max(0, i - 10):i + 11])]
    kept = []
    for v, i in ps:
        if not kept or i - kept[-1][1] >= 3 * S.GRID or v > kept[-1][0]:
            kept.append((v, i))
    old = sorted(((v, i / float(S.GRID)) for v, i in kept if i < until * S.GRID), reverse=True)
    good = [v for v, t in old if plausible(t)] or [v for v, _ in old]
    if len(good) < 3:
        return []
    hi, lo = sum(good[:top]) / len(good[:top]), S.median([v for v, _ in old])
    scale = max(hi - lo, 1.5 * S.spread(c[:max(20, int(until * S.GRID))]))
    return [(i / float(S.GRID), (v - lo) / scale) for v, i in kept if v > lo]


def model_opts(opts):
    return tuple(o for o in opts if o in ideas.OPTIONS and o != "live")


# ---------------------------------------------------------------- calls

def calls(clip, option):
    """[{t, said, score, why}]: `said` is when the call is made."""
    alone = option[1:] if option[:1] == "@" else None
    if option == "scored":
        return scored(clip)
    opts = tuple(option.replace("@", "").split("+")) if not alone else ("fine", "ball2", "plate")
    m, regions, out = ideas.models_for(clip.name), clip.choices(), []
    clip.regions = regions
    cands = []
    marks = sorted(set(t for t in LEARN if t < clip.end) | set(t for t, _ in regions))
    for a, b in zip(marks, marks[1:] + [clip.end + 1]):
        region = [r for t, r in regions if t <= a][-1:]
        if region:
            sig = part(clip, region[0], m, opts, a, b)
            cands += candidates(clip, sig, m, opts, alone, a, b) if sig else []
    return choose(cands, 0.0 if alone else pitches.FUSED_MIN)


def candidates(clip, sig, m, opts, alone, start, end):
    """[{t, score at the time of its decision, others: what else was known then}]"""
    if alone == "plate":
        c = sig["plate"]
        ev = [(i / float(S.GRID), v - 1.0) for i, v in enumerate(c) if v == max(c[max(0, i - 10):i + 11])]
        return [{"t": t, "score": s, "early": s, "why": "plate"} for t, s in ev if start <= t < end and clip.seen_at_plate(t)]
    use = (alone,) if alone else S.SIGNALS
    fused = {"fused": m["fused:" + ideas.key(model_opts(opts))]}

    def judged(slack):
        """Every candidate, by the events complete `slack` s after its own time."""
        got = {}
        there = lambda n, t, upto=None: clip.seen_at_plate(t, upto or t + slack)
        for x in S.fused(clip.name, dict(sig, slack=slack), fused, there, use):
            if start <= x["t"] < end and (round(x["t"], 3) not in got or x["score"] > got[round(x["t"], 3)]["score"]):
                got[round(x["t"], 3)] = x
        return got
    full, early = judged(DECIDE), judged(DECIDE - LOOK)
    out = []
    for t, c in sorted(full.items()):
        d = {"t": c["t"], "score": c["score"], "early": early[t]["score"] if t in early else -9.0,
             "why": ", ".join("%s %.1f at %.2f" % (k, e["score"], u) for k, (u, e) in sorted(c["near"].items()))}
        if "delivery" in c["near"]:
            d["windup"] = c["near"]["delivery"][1].get("windup")
        out.append(d)
    return out


def choose(cands, least):
    """One pass in time order; nothing said is taken back."""
    cands = sorted(cands, key=lambda c: c["t"])
    out = []
    for i, c in enumerate(cands):
        if c["score"] <= least or (out and c["t"] - out[-1]["t"] < GAP):
            continue
        if any(d["early"] > c["score"] for d in cands[i + 1:i + 200] if d["t"] <= c["t"] + LOOK):
            continue
        out.append(dict((k, v) for k, v in c.items() if k != "early"))
        out[-1].update(t=round(c["t"], 2), said=round(c["t"] + DECIDE, 2), score=round(S.sigmoid(c["score"]), 2))
    return out


def scored(clip):
    """pitches.py's `scored`, the detector before the learned signals: the sound's height, the quiet before it and the mound's motion."""
    clip.heard()
    clip.regions = clip.choices()
    env, out = clip.env, []
    if env is None:
        return []
    bg = pitches.background(env)
    for t, prom in pitches.audio_onsets(env):
        i = int(t * pitches.FPS)
        pre = max(0.0, max(env[max(0, i - 150):i - 5]) - bg[i]) if i > 160 else 0.0
        region, mo = [r for u, r in clip.regions if u <= t][-1:], 0.0
        rd = clip.reader(region[0]) if region else None
        if rd:
            if "scan" not in rd.poses:
                rd.poses["scan"] = S.read_poses(rd.path, "scan")
            _, mt, mv, _ = rd.poses["scan"]
            a, b = bisect.bisect_left(mt, t - 1.2), bisect.bisect_right(mt, t)
            med = max(median([v[0] for v in mv[:b]]), 0.01) if b else 1.0
            mo = math.log(max(max([v[0] for v in mv[a:b]] or [med]) / med, 0.5), 2)
        s = prom - pitches.PRE_WEIGHT * pre + pitches.MOTION_WEIGHT * mo - (0 if clip.seen_at_plate(t) else pitches.NOT_PLAUSIBLE)
        out.append({"t": t, "score": (s - pitches.SCORED_MIN) / 10.0, "early": (s - pitches.SCORED_MIN) / 10.0, "why": "pop %.0f dB" % prom})
    return choose(out, 0.0)


# ---------------------------------------------------------------- preparing the folders

def lab():
    p = os.environ.get("LAB") or os.path.join(bench.BENCH_DIR, "scan2", "directorlab-scan")
    if not os.path.exists(p):
        subprocess.check_call([os.path.join(bench.BENCH, "scan.sh")], env=dict(os.environ, SCAN_WIDE="1", SCAN_BUILD="1"))
    return p


def in_place(path, data, mode="w"):
    with open(path + ".part", mode) as f:
        f.write(data)
    os.replace(path + ".part", path)


def prepare(name):
    c, video = os.path.join(DIR, name), bench.video_path(name)
    os.makedirs(os.path.join(c, "places"), exist_ok=True)
    os.makedirs(os.path.join(c, "scans"), exist_ok=True)
    quiet = dict(stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    if not os.path.exists(os.path.join(c, "camera.json")):
        subprocess.check_call([lab(), "moves", video, "--out", os.path.join(c, "camera.json")], **quiet)
    if not os.path.exists(os.path.join(c, "people.jsonl")):
        mound.look(name, lab())
        lines = open(os.path.join(mound.DIR, "people", name + ".jsonl"), encoding="utf-8").read().splitlines()[1:]
        in_place(os.path.join(c, "people.jsonl"), "\n".join(lines) + "\n")
    if not os.path.exists(os.path.join(c, "analysis.jsonl")):
        out = []
        for d in rows_of(pitches.analysis_path(name)):
            f = d.get("features", {})
            s = f.get("scene", {})
            out.append(json.dumps({"t": d["t"], "r": [int(bool(s.get(k))) for k in ("umpire", "batterAtPlate", "catcher")],
                                   "b": [[b["x"], b["y"], b["w"], b["h"], b["role"]] for b in f.get("personBoxes", [])]}))
        in_place(os.path.join(c, "analysis.jsonl"), "\n".join(out) + "\n")
    if not os.path.exists(os.path.join(c, "sound.env")):
        env = pitches.envelope(name, "files")
        if env:
            in_place(os.path.join(c, "sound.s16"), S.read_pcm(name, "files").tobytes(), "wb")
        in_place(os.path.join(c, "sound.env"), (env or array.array("f")).tobytes(), "wb")
    clip = Clip(name)
    if clip.end < 30:
        return
    moves = os.path.join(c, "moves.json")
    in_place(moves, json.dumps(clip.moves))
    want = {}
    for t in CHOOSE:
        for p in clip.places_to_read(t)[0] if t <= clip.end else []:
            if not os.path.exists(clip.path("places", key(p) + ".jsonl")):
                want[key(p)] = p[:3]
    if want:
        tmp, ps = clip.path("places", "part"), sorted(want.values())
        subprocess.check_call([lab(), "places", video, "--places", ";".join("%.4f,%.4f,%.4f" % p for p in ps), "--moves", moves, "--pose-rate", "5", "--out", tmp], **quiet)
        for i, p in enumerate(ps):
            os.replace(os.path.join(tmp, "place%d.jsonl" % i), clip.path("places", key(p) + ".jsonl"))
    regions = clip.choices()
    for i, (t, r) in enumerate(regions):
        out = clip.path("scans", view(r))
        if not os.path.exists(out):
            os.makedirs(out + ".part", exist_ok=True)
            in_place(os.path.join(out + ".part", "region.json"), json.dumps(r))
            subprocess.check_call([lab(), "pitchscan", video, "--regions", os.path.join(out + ".part", "region.json"), "--wide", "--moves", moves,
                                   "--out", out + ".part"], **quiet)
            os.rename(out + ".part", out)
    in_place(clip.path("ready"), "")
    print("%-5s %d places read; pitcher: %s" % (name, len(os.listdir(clip.path("places"))),
          "  ".join("%ds %s" % (t, key(r["place"])) for t, r in regions)), flush=True)


# ---------------------------------------------------------------- the test: nothing reads the future

def cut_copy(name, at, folder):
    """The clip's folder with everything after `at` seconds gone."""
    src = os.path.join(DIR, name)
    os.makedirs(os.path.join(folder, "places"))
    os.makedirs(os.path.join(folder, "scans"))
    for f in ("people.jsonl", "analysis.jsonl"):
        in_place(os.path.join(folder, f), "".join(json.dumps(d) + "\n" for d in rows_of(os.path.join(src, f)) if d["t"] <= at))
    in_place(os.path.join(folder, "camera.json"), json.dumps([s for s in rows_of(os.path.join(src, "camera.json"))[0] if s[0] + 0.5 <= at]))
    for f, each in (("sound.s16", 2 * S.RATE), ("sound.env", 4 * pitches.FPS)):
        if os.path.exists(os.path.join(src, f)):
            with open(os.path.join(src, f), "rb") as g:
                in_place(os.path.join(folder, f), g.read(int(at * each) // 4 * 4), "wb")

    def cut(a, b):
        with open(a, encoding="utf-8") as f, open(b, "w", encoding="utf-8") as g:
            for i, line in enumerate(f):
                if i and json.loads(line)["t"] > at:
                    break
                g.write(line)
    for p in os.listdir(os.path.join(src, "places")):
        if p.endswith(".jsonl"):
            cut(os.path.join(src, "places", p), os.path.join(folder, "places", p))
    for p in os.listdir(os.path.join(src, "scans")):
        if not p.endswith(".part"):
            os.makedirs(os.path.join(folder, "scans", p))
            cut(os.path.join(src, "scans", p, "pitchscan.jsonl"), os.path.join(folder, "scans", p, "pitchscan.jsonl"))


def check_one(job):
    name, option, at = job
    folder = os.path.join(DIR, "cut", "%s-%s-%g" % (name, option, at))
    shutil.rmtree(folder, ignore_errors=True)
    os.makedirs(folder)
    try:
        cut_copy(name, at, folder)
        short = [c for c in calls(Clip(name, folder), option) if c["said"] <= at]
    finally:
        shutil.rmtree(folder, ignore_errors=True)
    whole = [c for c in calls(Clip(name), option) if c["said"] <= at]
    return name, option, at, short == whole, len(whole), [c for c in short + whole if c not in short or c not in whole][:4]


def check(names, options, cuts=(47.3, 151.9, 333.3)):
    p = ideas.pool()
    bad = 0
    for name, option, at, same, n, diff in p.imap_unordered(check_one, [(n, o, at) for o in options for n in names for at in cuts], 1):
        bad += not same
        print("%-5s %-24s cut at %5.1f s: %2d calls, %s" % (name, option, at, n, "the same" if same else "DIFFERENT %s" % diff), flush=True)
    p.close()
    sys.exit("%d differ" % bad if bad else 0)


# ---------------------------------------------------------------- scores

def one(job):
    name, options = job
    return name, dict((o, kept_calls(name, o)) for o in options)


def on_time(found, truth):
    """Calls made more than LATEST s after the ball reached the plate don't count as finding that pitch."""
    out = []
    for c in found:
        p = min(truth["pitches"], key=lambda p: abs(p["t"] - c["t"]))
        late = p.get("snapped") and abs(p["t"] - c["t"]) <= 0.5 and c["said"] - p["t"] > LATEST
        out.append(dict(c, late=bool(late)))
    return out


def judge(truth, found, skip=0.0, match=0.5):
    """(pitches, found, false, [time errors], [delays]); pitches and calls before `skip` left out."""
    found = on_time(found, truth)
    truth = dict(truth, pitches=[p for p in truth["pitches"] if p["t"] >= skip])
    found = [c for c in found if c["t"] >= skip]
    pitches.set_match(match)
    k, f, _, x, _ = pitches.score(truth, [c for c in found if not c["late"]])
    err, delay = [], []
    for p in truth["pitches"]:
        near = [c for c in found if abs(c["t"] - p["t"]) <= match and not c["late"]]
        if near and p.get("snapped"):
            c = min(near, key=lambda c: abs(c["t"] - p["t"]))
            err.append(c["t"] - p["t"])
            delay.append(c["said"] - p["t"])
    pitches.set_match(0.5)
    return k, f, (x or 0) + sum(c["late"] for c in found), err, delay


def pct(v, q):
    return sorted(v)[min(len(v) - 1, int(q * len(v)))] if v else 0.0


def f1(k, f, x):
    return 2.0 * f / max(1, k + f + x)


def table(option, got, truths):
    for skip in (0, 60):
        rows = dict((n, judge(truths[n], got[n], skip)) for n in truths)
        k, f, x = (sum(r[i] for r in rows.values()) for i in range(3))
        fs = dict((n, f1(*r[:3])) for n, r in rows.items())
        worst = min(fs, key=lambda n: fs[n])
        err, delay = [abs(e) for r in rows.values() for e in r[3]], [d for r in rows.values() for d in r[4]]
        print("%-24s %s %d/%d +%-3d F1 %.3f, cameras avg %.3f, worst %s %.2f | off by %.2f/%.2f s, said after %.1f/%.1f s | %s" % (
            option, "from 60 s" if skip else "all      ", f, k, x, f1(k, f, x), sum(fs.values()) / len(fs), worst, fs[worst], pct(err, .5), pct(err, .9),
            pct(delay, .5), pct(delay, .9), " ".join("%s %d/%d+%d" % (n, r[1], r[0], r[2]) for n, r in sorted(rows.items()))), flush=True)


def marked():
    truths = ideas.tuning_truths()
    return dict((n, t) for n, t in truths.items() if os.path.exists(os.path.join(DIR, n, "ready")))


# The results history's name of each detector scored live, the default first.
EVERY = ("combined", "delivery", "ball", "pop", "opt:@plate", "opt:before", "opt:fused", "opt:fine", "opt:ball2", "opt:plate", "opt:fine+ball2")
CALLED = {"combined": pitches.BEST, "delivery": "@delivery", "ball": "@ball", "pop": "@pop", "opt:before": "scored", "opt:fused": "base"}


def called(name, criterion):
    """A clip's calls by one of EVERY; None where the clip hasn't been read the live way."""
    if not os.path.exists(os.path.join(DIR, name, "ready")):
        return None
    return kept_calls(name, CALLED.get(criterion, criterion.replace("opt:", "")))


_open = {}


def kept_calls(name, option):
    """calls(), kept with the clip for as long as the code and the models stay the same: a clip takes minutes."""
    import hashlib
    h = hashlib.md5()
    for p in (__file__, S.__file__, ideas.__file__, mound.__file__, ideas.MODELS, S.MODELS):
        with open(p, "rb") as f:
            h.update(f.read())
    path = os.path.join(DIR, name, "calls", "%s-%s.json" % (option, h.hexdigest()[:10]))
    if not os.path.exists(path):
        os.makedirs(os.path.dirname(path), exist_ok=True)
        if name not in _open:
            _open.clear()
            _open[name] = Clip(name)
        in_place(path, json.dumps(calls(_open[name], option)))
    with open(path, encoding="utf-8") as f:
        return json.load(f)


OPTIONS = ("fine+ball2+plate", "fine+ball2", "fine", "base", "@delivery", "@ball", "@pop", "@plate", "scored")

if __name__ == "__main__":
    what, args = sys.argv[1:2], sys.argv[2:]
    if what == ["prepare"]:
        from multiprocessing.pool import ThreadPool
        lab()
        names = args or sorted(ideas.tuning_truths())
        p = multiprocessing.Pool(int(os.environ.get("LIVE_JOBS") or 3))
        p.map(prepare, names, 1)
    elif what == ["score"]:
        truths = marked()
        options = args or OPTIONS
        p = ideas.pool()
        got = {}
        for n, c in p.imap_unordered(one, [(n, options) for n in truths], 1):
            got[n] = c
        for o in options:
            table(o, dict((n, got[n][o]) for n in truths), truths)
        p.close()
    elif what == ["check"]:
        names = [a for a in args if os.path.isdir(os.path.join(DIR, a))]
        check(names or sorted(marked()), [a for a in args if a not in names] or ("fine+ball2+plate",))
    else:
        sys.exit(__doc__)
