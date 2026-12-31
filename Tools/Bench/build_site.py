#!/usr/bin/env python3
"""Makes the Pitch results page as one file that needs no server: pitches.html with the recorded results inside it.

    python3 Tools/Bench/build_site.py <folder>      writes <folder>/index.html

.github/workflows/results-page.yml publishes it at https://pmiquelm.github.io/BaseballCam/. The results are the ones
in this checkout, plus the runs that branches on origin have added and not merged yet, so a run shows up as soon as
it's pushed to a pull request. All are scored on this checkout's marks (history.py). Branches are only read as data: nothing in them is run.
"""
import json
import os
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import bench  # noqa: E402
import history  # noqa: E402

HISTORY = "Tools/Bench/pitch_results.jsonl"


def git(*args):
    """What git prints, or None if it fails (no such file in that commit, say)."""
    p = subprocess.run(["git", "-C", bench.REPO] + list(args), stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    return p.stdout.decode("utf-8") if p.returncode == 0 else None


def rows(text):
    return [json.loads(line) for line in (text or "").splitlines() if line.strip()]


def results():
    with open(os.path.join(bench.REPO, HISTORY), encoding="utf-8") as f:
        out = rows(f.read())
    seen = {r["run"] for r in out}
    refs = git("for-each-ref", "--sort=-committerdate", "--format=%(refname)", "refs/remotes/origin") or ""
    for ref in refs.split():
        base = (git("merge-base", "HEAD", ref) or "").strip()
        if not base:
            continue
        try:
            # Only what the branch itself added: an old branch must not bring back runs since redone or removed.
            old = {r["run"] for r in rows(git("show", "%s:%s" % (base, HISTORY)))}
            new = [r for r in rows(git("show", "%s:%s" % (ref, HISTORY))) if r["run"] not in seen | old]
        except (ValueError, KeyError, TypeError) as e:
            print("skipped %s: %s" % (ref, e), file=sys.stderr)
            continue
        out += new
        seen |= {r["run"] for r in new}
        if new:
            print("%s adds %d run(s)" % (ref, len({r["run"] for r in new})))
    return out


def main():
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    sets = bench.split()
    with open(os.path.join(bench.BENCH, "versions.json"), encoding="utf-8") as f:
        versions = json.load(f)["versions"]
    data = {"versions": versions, "results": history.rescored(results()), "clips": [dict(c, set=sets[c["name"]]) for c in bench.clips()]}
    with open(os.path.join(bench.BENCH, "pitches.html"), encoding="utf-8") as f:
        page = f.read()
    # "<" escaped, so no text in the data can end the script.
    script = "<script>window.PITCH_RESULTS = %s;</script>\n<script>" % json.dumps(data).replace("<", "\\u003c")
    if page.count("<script>") != 1:
        sys.exit("pitches.html should have exactly one <script>")
    os.makedirs(sys.argv[1], exist_ok=True)
    with open(os.path.join(sys.argv[1], "index.html"), "w", encoding="utf-8") as f:
        f.write(page.replace("<script>", script))
    print("%d runs" % len({r["run"] for r in data["results"]}))


if __name__ == "__main__":
    main()
