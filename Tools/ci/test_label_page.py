#!/usr/bin/env python3
"""The labelling page writes truth files itself when it runs from the web (label.html), and label.py writes them on the Mac.
Both must write the same file for the same marks, or saving on the phone would rewrite lines nobody touched.
Runs the page's own code in node.   python3 Tools/ci/test_label_page.py"""
import json
import os
import random
import re
import subprocess
import sys

BENCH = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "Bench")
sys.path.insert(0, BENCH)
import label  # noqa: E402


def page_code():
    with open(os.path.join(BENCH, "label.html"), encoding="utf-8") as f:
        return re.search(r"// ---- truth files:.*?// ---- end of truth files ----", f.read(), re.S).group(0)


def node(body, data):
    code = page_code() + "\nconst input = JSON.parse(require('fs').readFileSync(0, 'utf8'));\n" + body
    p = subprocess.run(["node", "-e", code], input=json.dumps(data).encode(), stdout=subprocess.PIPE, check=True)
    return json.loads(p.stdout.decode("utf-8"))


def made_up(rng, i):
    plays, pitches = [], []
    for _ in range(rng.randrange(6)):
        a = round(rng.uniform(0, 590), rng.choice([0, 1, 2]))
        p = {"start": a, "end": a + rng.uniform(-1, 20), "kind": rng.choice(label.KINDS)}
        if rng.random() < .3:
            p["note"] = rng.choice(["", "1-2-3 \"double\" play", "línia → fora\\", "tab\there"])
        if rng.random() < .2:
            p["checked"] = False
        plays.append(p)
    for _ in range(rng.randrange(8)):
        t = rng.choice([rng.randrange(3, 600), rng.uniform(3, 600)])
        p = {"t": t}
        if rng.random() < .2:
            p["kind"] = rng.choice(["warmup", "pitch"])
        if rng.random() < .5:
            p["windup"] = t - rng.uniform(.5, 2)
        if rng.random() < .5:
            p["snapped"] = True
        if rng.random() < .2:
            p["from"] = "detector"
        pitches.append(p)
    return {"clip": "x%d" % i, "complete": rng.random() < .5, "plays": plays, "pitchesComplete": rng.random() < .5, "pitches": pitches}


def same_files():
    rng = random.Random(1)
    truths = [made_up(rng, i) for i in range(300)]
    texts = {}
    for f in sorted(os.listdir(label.TRUTH_DIR)):
        if f.endswith(".json"):
            with open(os.path.join(label.TRUTH_DIR, f), encoding="utf-8") as fh:
                texts[f[:-5]] = fh.read()
    truths += [json.loads(t) for t in texts.values()]
    got = node("console.log(JSON.stringify(input.map(t => { const c = cleanTruth(t.clip, t); return [formatTruth(c), summaryOf(c)]; })));", truths)
    for t, (text, counts) in zip(truths, got):
        clean = label.clean_truth(t["clip"], t)
        assert text == label.format_truth(clean), (t, text)
        assert counts["pitches"] == sum(1 for p in clean["pitches"] if "kind" not in p) and counts["plays"] == len(clean["plays"])
        if t["clip"] in texts:
            assert text == texts[t["clip"]], "%s would be rewritten" % t["clip"]
            assert counts == label.summary(t["clip"])


def merges():
    def t(pitches, plays=(), **k):
        return dict({"clip": "a", "complete": False, "plays": list(plays), "pitchesComplete": False, "pitches": [p if isinstance(p, dict) else {"t": p} for p in pitches]}, **k)
    cases = [
        # base, mine, theirs, pitches after
        (None, t([1, 2]), None, [1, 2]),
        (t([1, 2]), t([1, 2, 3]), t([1, 2, 9]), [1, 2, 3, 9]),            # both added
        (t([1, 2]), t([2]), t([1, 2, 9]), [2, 9]),                        # I deleted, they added
        (t([1, 2]), t([1, 2, 3]), t([1]), [1, 3]),                        # they deleted
        (t([1]), t([1, 5.1]), t([1, 5.3]), [1, 5.1]),                     # the same pitch marked twice: mine
        (t([1]), t([1, 5.1]), t([1, 5.1]), [1, 5.1]),                     # my own save, seen again
        (t([5]), t([5.2]), t([5, 8]), [5.2, 8]),                          # I moved one
    ]
    got = node("console.log(JSON.stringify(input.map(([b, m, t]) => mergeTruth(b, m, t))));", [c[:3] for c in cases])
    for c, g in zip(cases, got):
        assert [p["t"] for p in g["pitches"]] == c[3], (c, g)
    g = node("console.log(JSON.stringify(mergeTruth(...input)));", [t([1]), t([1], complete=True), t([1], pitchesComplete=True)])
    assert g["complete"] and g["pitchesComplete"]


if __name__ == "__main__":
    same_files()
    merges()
    print("The page and label.py write the same truth files.")
