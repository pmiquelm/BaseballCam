#!/usr/bin/env python3
"""Writes one bench run into docs/TestResults.md: a row in the summary table and a per-clip table, both keyed by
the detection code's fingerprint (a re-run of the same code replaces them). Called by Tools/Bench/run.sh.

    ledger.py <run folder> <fingerprint> <commit> [note]
"""
import datetime
import json
import os
import re
import statistics
import sys

LEDGER = "docs/TestResults.md"
SUMMARY_HEAD = "| Date | Detection code | Commit | Caught | Missed | False cuts | Cut to wide | Back to zoom | Clips | Note |"
SUMMARY_RULE = "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |"
RUNS_HEADING = "## Runs, clip by clip"


def clips():
    for line in open("Tools/Bench/clips.tsv"):
        if line.strip() and not line.startswith("#"):
            yield line.rstrip("\n").split("\t")[0]


def tc(t):
    t = int(round(t))
    return f"{t // 60}:{t % 60:02d}"


def secs(v):
    return "—" if v is None else f"{v:+.1f} s"


def main():
    out, fp, commit = sys.argv[1:4]
    note = sys.argv[4] if len(sys.argv) > 4 else ""
    rows, caught, plays, false_cuts, missed = [], 0, 0, 0, []
    cut_delays, return_delays, scored, analysed, complete = [], [], 0, 0, 0
    for c in clips():
        sw = os.path.join(out, c, "switches.json")
        if not os.path.exists(sw):
            rows.append(f"| {c} | not run | | | | |")
            continue
        analysed += 1
        wides = sum(1 for s in json.load(open(sw))["switches"] if s["camera"] == "wide")
        sc = os.path.join(out, c, "score.json")
        if not os.path.exists(sc):
            rows.append(f"| {c} | no ground truth | | {wides} cuts to wide | | |")
            continue
        r = json.load(open(sc))
        scored += 1
        complete += 1 if r["complete"] else 0
        caught += r["caught"]
        plays += r["plays"]
        false_cuts += len(r["falseCuts"])
        missed += [f"{c} {tc(t)}" for t in r["missed"]]
        cut_delays += [p["cutDelay"] for p in r["details"] if p.get("cutDelay") is not None]
        return_delays += [p["returnDelay"] for p in r["details"] if p.get("returnDelay") is not None]
        rows.append(f"| {c} | {r['caught']}/{r['plays']}" + ("" if r["complete"] else " (truth incomplete)")
                    + f" | {', '.join(tc(t) for t in r['missed']) or '—'}"
                    + f" | {', '.join(tc(t) for t in r['falseCuts']) or '—'}"
                    + f" | {secs(r.get('medianCutDelay'))} | {secs(r.get('medianReturnDelay'))} |")

    def med(v):
        return statistics.median(v) if v else None

    date = datetime.date.today().isoformat()
    summary = (f"| {date} | `{fp}` | {commit} | {caught}/{plays} | {', '.join(missed) or '—'} | {false_cuts}"
               f" | {secs(med(cut_delays))} | {secs(med(return_delays))}"
               f" | {analysed} run, {scored} scored ({complete} with complete truth) | {note} |")
    detail = "\n".join([f"### {date} · `{fp}` · {commit}" + (f" · {note}" if note else ""), "",
                        "| Clip | Caught | Missed (clip time) | False cuts | Cut to wide | Back to zoom |",
                        "| --- | --- | --- | --- | --- | --- |", *rows, ""])

    text = open(LEDGER).read()
    lines = text.split("\n")
    # Summary: replace this fingerprint's row, or add it at the top of the table.
    lines = [l for l in lines if not (l.startswith("| ") and f"`{fp}`" in l and l.count("|") > 9)]
    i = lines.index(SUMMARY_RULE) + 1
    lines.insert(i, summary)
    text = "\n".join(lines)
    # Clip-by-clip: replace this fingerprint's section, or add it first under the heading.
    text = re.sub(rf"### [^\n]*`{fp}`[^\n]*\n.*?(?=\n### |\Z)", "", text, flags=re.S).rstrip("\n") + "\n"
    head = text.index(RUNS_HEADING) + len(RUNS_HEADING)
    text = text[:head] + "\n\n" + detail + "\n" + text[head:].lstrip("\n")
    open(LEDGER, "w").write(text.rstrip("\n") + "\n")


if __name__ == "__main__":
    main()
