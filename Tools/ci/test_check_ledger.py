"""Tests for check_ledger_regression.py: a bench run worse than main's fails the pull request."""
import os
import sys

sys.path.insert(0, os.path.dirname(__file__))
from check_ledger_regression import check  # noqa: E402

HEAD = "| Date | Detection code | Commit | Caught | Missed | False cuts | Cut to wide | Back to zoom | Clips | Note |\n| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |\n"


def row(fp, caught, plays, false, scored=4, note=""):
    return f"| 2026-12-10 | `{fp}` | abc1234 | {caught}/{plays} | — | {false} | +0.0 s | +0.0 s | 30 run, {scored} scored (3 with complete truth) | {note} |\n"


def ledger(*rows):
    return "# Test results\n\n## Summary\n\n" + HEAD + "".join(rows)


NEW, OLD = "aaaaaaaaaa", "bbbbbbbbbb"
cases = [
    ("same or better passes", ledger(row(NEW, 11, 14, 7), row(OLD, 10, 14, 7)), True),
    ("fewer caught fails", ledger(row(NEW, 9, 14, 7), row(OLD, 10, 14, 7)), False),
    ("more false cuts fails", ledger(row(NEW, 10, 14, 8), row(OLD, 10, 14, 7)), False),
    ("[accepted] trade-off passes", ledger(row(NEW, 9, 14, 2, note="[accepted] 5 fewer false cuts"), row(OLD, 10, 14, 7)), True),
    ("different ground truth isn't compared", ledger(row(NEW, 5, 20, 9, scored=6), row(OLD, 10, 14, 7)), True),
    ("first run passes", ledger(row(NEW, 0, 0, 0)), True),
    ("missing row fails", ledger(row(OLD, 10, 14, 7)), False),
]
for name, text, expected in cases:
    ok, msg = check(NEW, text)
    assert ok == expected, f"{name}: got {ok} ({msg})"
# The real ledger parses, and its current row is found.
text = open(os.path.join(os.path.dirname(__file__), "..", "..", "docs", "TestResults.md")).read()
assert "f4da92e41f" in text and check("f4da92e41f", text)[0], check("f4da92e41f", text)
print(f"check_ledger_regression OK ({len(cases)} cases)")
