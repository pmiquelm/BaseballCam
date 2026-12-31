#!/usr/bin/env python3
"""Scores every recorded run again on the marks as they are now.

    python3 Tools/Bench/history.py            rewrites pitch_results.jsonl ($PITCH_HISTORY: another file)

A run keeps the times it detected, so when the marks change its score can be worked out again. Its date, note, commit and
detections stay; only the scoring is new, and "marks" says which marks that was. An old run was still learned from the
marks of its day. A run without stored times can't be redone: it has no "marks", and the results page leaves it out.
rescore.sh runs this, and build_site.py does the same for the runs it reads from other branches.
"""
import json
import os
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import pitches  # noqa: E402


def marks():
    """The truth of every clip with marked pitches, and which marks these are: commit, pitches, exact ones, clips."""
    truths = {}
    for f in sorted(os.listdir(pitches.TRUTH_DIR)):
        if f.endswith(".json"):
            with open(os.path.join(pitches.TRUTH_DIR, f), encoding="utf-8") as fh:
                t = json.load(fh)
            if t.get("pitches"):
                truths[f[:-5]] = t
    git = lambda *a: subprocess.run(["git", "-C", pitches.TRUTH_DIR] + list(a), stdout=subprocess.PIPE,
                                    stderr=subprocess.DEVNULL).stdout.decode().strip()
    real = [p for t in truths.values() for p in t["pitches"] if p.get("kind") != "warmup"]
    return truths, {"commit": git("log", "-1", "--format=%h", "--", ".") or None, "edited": bool(git("status", "--porcelain", "--", ".")),
                    "pitches": len(real), "exact": sum(1 for p in real if p.get("snapped")), "clips": len(truths)}


def rescored(rows):
    truths, which = marks()
    keep, out = pitches.MATCH, []
    pitches.set_match(0.5)
    for r in rows:
        r, truth = dict(r), truths.get(r["clip"])
        before = r.pop("marks", None)
        if truth and r.get("times") is not None:
            det = [dict(t=t, said=s) for t, s in zip(r["times"], r["said"])] if r.get("said") else [{"t": t} for t in r["times"]]
            real = [p for p in truth["pitches"] if p.get("kind") != "warmup"]
            at = pitches.in_windows(truth, det)
            r.pop("exactAt", None)
            r.update(at["0.5"], match=0.5, marked=len(real), exact=sum(1 for p in real if p.get("snapped")), at=at, marks=which)
            if r["exact"]:
                r["exactAt"] = pitches.in_windows(pitches.exact_only(truth), det)
            if r.get("live"):
                r.update(pitches.live_extra(truth, det))
            if r.get("windupMedian") is not None and before != which:
                r["windupMedian"] = None  # the detected windups aren't stored, so this one can't be redone
        out.append(r)
    pitches.set_match(keep)
    return out


def main():
    with open(pitches.HISTORY, encoding="utf-8") as f:
        rows = rescored([json.loads(line) for line in f if line.strip()])
    temp = "%s.%d" % (pitches.HISTORY, os.getpid())
    with open(temp, "w", encoding="utf-8") as f:
        for r in rows:
            f.write(json.dumps(r, sort_keys=True) + "\n")
    os.replace(temp, pitches.HISTORY)
    m = marks()[1]
    left = len({r["run"] for r in rows if "marks" not in r})
    print("Scored %d runs on the marks of %s%s: %d pitches, %d exact, %d clips.%s" % (
        len({r["run"] for r in rows}) - left, m["commit"], " (with uncommitted changes)" if m["edited"] else "", m["pitches"],
        m["exact"], m["clips"], " %d runs have no stored times." % left if left else ""))


if __name__ == "__main__":
    main()
