#!/usr/bin/env bash
# Generates a short synthetic "game" video (still scene, then a burst of motion) and runs
# DirectorLab analyze + render + retune on it. Checks the tool runs end to end and finds a cut.
set -euo pipefail
LAB="$1"
OUT=.build/smoke
rm -rf "$OUT" && mkdir -p "$OUT"

"$LAB" config > "$OUT/director.json"
"$LAB" make-test-video "$OUT/test.mov"
# /usr/bin/time -l reports peak memory. Reading frames used to leak every decoded frame (25 GB on a game),
# so check that analyze + render of the test video stays small.
/usr/bin/time -l "$LAB" analyze "$OUT/test.mov" --out "$OUT/lab" --render --duration 30 2> "$OUT/time.txt"
PEAK=$(awk '/maximum resident set size/ {print $1}' "$OUT/time.txt")
echo "Peak memory: $((PEAK / 1048576)) MB"
if [ "$PEAK" -gt $((1024 * 1048576)) ]; then
  echo "DirectorLab used more than 1 GB on a 30 s test video: a memory leak?" >&2
  exit 1
fi
test -s "$OUT/lab/switches.json"
test -s "$OUT/lab/program.mov"
"$LAB" retune "$OUT/lab/analysis.jsonl" --out "$OUT/retune" --set actionMotionRatio=3
cat "$OUT/lab/summary.txt"
grep -q "to wide" "$OUT/lab/summary.txt"

# The pitch detection speed test (also in the app): both ways end to end, with body readings timed and work done.
"$LAB" speedtest "$OUT/test.mov" --load full --duration 20 --out "$OUT/speed-clip.json"
"$LAB" speedtest "$OUT/test.mov" --load light --duration 45 --live --out "$OUT/speed-live.json"
python3 Tools/Bench/speed_compare.py "$OUT/speed-clip.json" "$OUT/speed-clip.json"
python3 - "$OUT/speed-clip.json" "$OUT/speed-live.json" <<'PY'
import json, sys
clip, live = (json.load(open(p)) for p in sys.argv[1:])
stages = {s["stage"] for s in clip["mix"]}
assert clip["finished"] and {"crops", "ball", "ballNoise", "pitcher", "plate", "places", "tiles", "director"} <= stages, stages
assert live["finished"] and live["video"]["seconds"] > 44 and any(w["stage"] == "pitcher" and w["due"] > 50 for w in live["work"]), live["work"]
PY
