#!/usr/bin/env bash
# Generates a short synthetic "game" video (still scene, then a burst of motion) and runs
# DirectorLab analyze + render + retune on it. Checks the tool runs end to end and finds a cut.
set -euo pipefail
LAB="$1"
OUT=.build/smoke
rm -rf "$OUT" && mkdir -p "$OUT"

"$LAB" config > "$OUT/director.json"
"$LAB" make-test-video "$OUT/test.mov"
"$LAB" analyze "$OUT/test.mov" --out "$OUT/lab" --render --duration 30
test -s "$OUT/lab/switches.json"
test -s "$OUT/lab/program.mov"
"$LAB" retune "$OUT/lab/analysis.jsonl" --out "$OUT/retune" --set actionMotionRatio=3
cat "$OUT/lab/summary.txt"
grep -q "to wide" "$OUT/lab/summary.txt"
