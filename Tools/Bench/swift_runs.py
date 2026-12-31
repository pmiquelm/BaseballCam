#!/usr/bin/env python3
"""Scores the Swift pitch detector, the code the phone runs, live over the marked clips, for the results page.

    LAB=<directorlab> python3 Tools/Bench/swift_runs.py "what changed" [--versions "V4 Lite,V4 Full"] [--clips Tke,keR0]
                      [--parallel 4] [--read-again] [--costs <file>] [--readings <folder>] [--shifts 2] [--trial]

directorlab does everything that detects: it plays each clip from start to end, finds the pitcher, learns and calls, with models
that never learned from that clip. What it reads from the video is kept (~/DirectorLab/bench/swift/readings), so trying another
rule takes seconds; a replay is given the readings in the same order and never looks ahead. --read-again reads the video anew
and checks that its calls are the same as the replay's. --readings: use readings kept in another folder.

--shifts 2 reads each clip again without its first frame, and without its first two. Nothing in the game changes, yet a score moves by
several pitches, so the average says more than one reading. The readings are kept beside the others, as <clip>-1 and <clip>-2. This script only compares the calls with the marks and adds a line per
clip and version to pitch_results.jsonl. --trial prints the scores and records nothing.

Compute times aren't measured here, where several clips run at once: time a clip alone with nothing else running, and give the
minutes per 10 minutes of video in costs-swift.json. A version that isn't in it shows as not measured."""
import argparse
import datetime
import json
import multiprocessing.pool
import os
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, HERE)
import bench      # noqa: E402
import history    # noqa: E402
import pitches    # noqa: E402

DETECTOR = {"V4 Lite": "lite", "V4 Full": "full", "V4 Lite + video": "video"}
LAB = os.environ.get("LAB", os.path.join(ROOT, "Tools", "directorlab"))
KEPT = os.path.join(bench.BENCH_DIR, "swift")


def play(version, clip, readings, out, skip=0):
    """One clip through directorlab; its result."""
    os.makedirs(os.path.dirname(out), exist_ok=True)
    os.makedirs(readings, exist_ok=True)
    p = subprocess.run([LAB, "speedtest", bench.video_path(clip), "--detector", DETECTOR[version], "--readings", readings, "--out", out] + (["--rule", "skip=%d" % skip] if skip else []),
                       cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if p.returncode:
        raise RuntimeError("%s on %s failed: %s" % (version, clip, p.stderr.decode()[-300:]))
    with open(out, encoding="utf-8") as f:
        return json.load(f)


def calls(result):
    return [dict(t=c["t"], said=round(c["t"] + c["late"], 2)) for c in result["calls"]]


def criterion(version):
    """The name a version's rows have in the history: the default is "combined" (versions.json)."""
    with open(os.path.join(HERE, "versions.json"), encoding="utf-8") as f:
        v = json.load(f)
    return "combined" if version == v["default"] else "opt:" + next(x["id"] for x in v["versions"] if x["name"] == version)


def row(version, clip, det, truth, common, cost):
    real = [p for p in truth["pitches"] if p.get("kind") != "warmup"]
    r = dict(common, engine="Swift", match=pitches.MATCH, source="files", clip=clip, set="tune", available=True, criterion=criterion(version),
             marked=len(real), exact=sum(1 for p in real if p.get("snapped")), detected=len(det), minutes=round(bench.clip(clip).get("duration", 600) / 60.0, 2),
             times=[d["t"] for d in det], at=pitches.in_windows(truth, det))
    if r["exact"]:
        r["exactAt"] = pitches.in_windows(pitches.exact_only(truth), det)
    r.update(r["at"]["%g" % pitches.MATCH])
    r.update(pitches.live_extra(truth, det))
    if cost:
        r["cost"] = cost
    return r


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("note")
    ap.add_argument("--versions", default=",".join(DETECTOR))
    ap.add_argument("--clips")
    ap.add_argument("--parallel", type=int, default=4)
    ap.add_argument("--read-again", action="store_true")
    ap.add_argument("--costs", default=os.path.join(HERE, "costs-swift.json"))
    ap.add_argument("--readings", default=os.path.join(KEPT, "readings"))
    ap.add_argument("--shifts", type=int, default=0)
    ap.add_argument("--trial", action="store_true")
    a = ap.parse_args()
    truths, marks = history.marks()
    names = a.clips.split(",") if a.clips else sorted(truths)
    versions = [v.strip() for v in a.versions.split(",")]
    costs = json.load(open(a.costs, encoding="utf-8")) if os.path.exists(a.costs) else {}
    git = lambda *x: subprocess.run(["git", "-C", ROOT] + list(x), stdout=subprocess.PIPE).stdout.decode().strip()
    at = datetime.datetime.now()
    common = {"run": at.strftime("%Y-%m-%dT%H:%M:%S"), "commit": git("rev-parse", "--short", "HEAD"), "note": a.note, "marks": marks,
              "dirty": bool(git("status", "--porcelain", "--", "BaseballCam", "Tools"))}
    if a.clips:
        common["partial"] = True
    folder = os.path.join(KEPT, at.strftime("%Y%m%d-%H%M%S"))

    def one(job):
        version, clip, skip = job
        kept = clip + ("-%d" % skip if skip else "")
        name = os.path.join(folder, DETECTOR[version], kept)
        det = calls(play(version, clip, os.path.join(a.readings, kept), name + ".json", skip))
        if a.read_again:
            again = calls(play(version, clip, os.path.join(folder, "readings", DETECTOR[version], kept), name + "-again.json", skip))
            if again != det:
                raise RuntimeError("%s on %s: reading the video again gives other calls" % (version, clip))
        r = row(version, clip, det, truths[clip], common, costs.get(version))
        if skip:
            r["skip"] = skip
        return r
    rows = multiprocessing.pool.ThreadPool(a.parallel).map(one, [(v, c, k) for v in versions for k in range(a.shifts + 1) for c in names], 1)
    for v, k in [(v, k) for v in versions for k in range(a.shifts + 1)]:
        mine = [r for r in rows if r["criterion"] == criterion(v) and r.get("skip", 0) == k]
        print("%s, live, Swift, %s: %d of %d found, %d false | %s" % (v, "%d frames left out" % k if k else "as filmed", sum(r["found"] for r in mine), sum(r["marked"] for r in mine), sum(r["extra"] for r in mine),
              "  ".join("%s %d/%d+%d" % (r["clip"], r["found"], r["marked"], r["extra"]) for r in mine)))
    if not a.trial:
        with open(pitches.HISTORY, "a", encoding="utf-8") as f:
            for r in rows:
                f.write(json.dumps(r, sort_keys=True) + "\n")
        print("Recorded as %s in %s" % (common["run"], pitches.HISTORY))


if __name__ == "__main__":
    main()
