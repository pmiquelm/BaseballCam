#!/usr/bin/env python3
"""Drafts ground truth for a clip from a bench run, to be corrected by a person in Tools/Bench/label.html.

    draft.py <run folder>/<clip> > Tools/Bench/truth/<clip>.json

Each stretch the director spent on the wide camera becomes a proposed play (kind inPlay, "checked": false),
from its cut to wide to its cut back. That only finds plays the director already caught: the person labelling
watches the whole clip for the ones it missed, then ticks "I watched the whole clip".
"""
import json
import os
import sys

run = sys.argv[1].rstrip("/")
sw = json.load(open(os.path.join(run, "switches.json")))
cuts = sorted(sw["switches"], key=lambda s: s["t"])
plays = []
for i, c in enumerate(cuts):
    if c["camera"] != "wide":
        continue
    end = next((d["t"] for d in cuts[i + 1:] if d["camera"] != "wide"), sw.get("duration", c["t"] + 10))
    plays.append({"start": round(c["t"], 1), "end": round(end, 1), "kind": "inPlay",
                  "note": f"director: {c.get('reason', '')}", "checked": False})
print(json.dumps({"clip": os.path.basename(run), "complete": False, "plays": plays}, indent=2))
