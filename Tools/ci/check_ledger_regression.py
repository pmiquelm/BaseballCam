#!/usr/bin/env python3
"""Fails when the detection code's bench run is worse than the one before it in docs/TestResults.md.

The summary table has the newest fingerprint at the top, so in a pull request the row below this code's row is
the code on main. They are compared only when both were scored on the same ground truth (same number of plays and
of scored clips): fewer plays caught, or more false cuts, fails. A run whose note contains "[accepted]" is a
deliberate trade-off (say one more miss for far fewer false cuts) and only gets a warning.

    check_ledger_regression.py <fingerprint> [ledger]
"""
import re
import sys


def rows(text):
    out = []
    for line in text.split("\n"):
        cells = [c.strip() for c in line.strip().strip("|").split("|")]
        if len(cells) < 10 or not re.fullmatch(r"`[0-9a-f]{10}`", cells[1]):
            continue
        caught = re.fullmatch(r"(\d+)/(\d+)", cells[3])
        scored = re.search(r"(\d+) scored", cells[8])
        if not caught or not scored:
            continue
        out.append({"fp": cells[1].strip("`"), "caught": int(caught[1]), "plays": int(caught[2]),
                    "false": int(cells[5]), "scored": int(scored[1]), "note": cells[9]})
    return out


def check(fp, text):
    """Returns (ok, message)."""
    table = rows(text)
    i = next((k for k, r in enumerate(table) if r["fp"] == fp), None)
    if i is None:
        return False, f"no bench run for {fp}"
    if i + 1 >= len(table):
        return True, "first bench run: nothing to compare with"
    new, old = table[i], table[i + 1]
    if (new["plays"], new["scored"]) != (old["plays"], old["scored"]):
        return True, (f"not compared: scored on different ground truth ({new['plays']} plays in {new['scored']} clips,"
                      f" before {old['plays']} in {old['scored']})")
    worse = []
    if new["caught"] < old["caught"]:
        worse.append(f"caught {new['caught']}/{new['plays']}, was {old['caught']}/{old['plays']}")
    if new["false"] > old["false"]:
        worse.append(f"false cuts {new['false']}, was {old['false']}")
    if not worse:
        return True, (f"no worse than {old['fp']}: caught {new['caught']}/{new['plays']} (was {old['caught']}),"
                      f" false cuts {new['false']} (was {old['false']})")
    msg = f"worse than {old['fp']}: " + "; ".join(worse)
    if "[accepted]" in new["note"]:
        return True, msg + " (marked [accepted] in the note)"
    return False, msg + ". If that's a deliberate trade-off, re-run the bench with a note that says [accepted] and why."


if __name__ == "__main__":
    fp = sys.argv[1]
    ok, msg = check(fp, open(sys.argv[2] if len(sys.argv) > 2 else "docs/TestResults.md").read())
    print(("" if ok else "::error::") + f"Bench run {fp}: {msg}")
    sys.exit(0 if ok else 1)
