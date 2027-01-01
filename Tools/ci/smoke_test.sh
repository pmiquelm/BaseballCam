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

# The live pitch detector (the app's speed test): both ways end to end, every step timed. The video has no pitcher, so it is
# told where one would be.
"$LAB" speedtest "$OUT/test.mov" --detector full --pitcher 0.5,0.45,0.12 --out "$OUT/speed-clip.json"
"$LAB" speedtest "$OUT/test.mov" --detector video --pitcher 0.5,0.45,0.12 --duration 45 --live --out "$OUT/speed-live.json"
# The same on the per-pitch director's own analysis, without the old director's.
"$LAB" speedtest "$OUT/test.mov" --detector video --pitcher 0.5,0.45,0.12 --rule field --out "$OUT/speed-field.json"
"$LAB" speedtest "$OUT/test.mov" --detector video --pitcher 0.5,0.45,0.12 --duration 45 --live --field --out "$OUT/speed-field-live.json"
test -s "$OUT/speed-field.json.field.jsonl"
python3 - "$OUT/speed-field.json" "$OUT/speed-field-live.json" <<'PY'
import json, sys
for p in sys.argv[1:]:
    stages = {s["stage"] for s in json.load(open(p))["mix"]}
    assert "field" in stages and "director" not in stages, stages
PY
python3 Tools/Bench/speed_compare.py "$OUT/speed-clip.json" "$OUT/speed-clip.json"
python3 - "$OUT/speed-clip.json" "$OUT/speed-live.json" <<'PY'
import json, sys
clip, live = (json.load(open(p)) for p in sys.argv[1:])
stages = {s["stage"] for s in clip["mix"]}
assert clip["finished"] and clip["pitcher"] and {"crops", "ball", "ballNoise", "pitcher", "plate", "camera", "deciding", "learning", "director"} <= stages, stages
assert live["finished"] and live["pitcher"] and live["video"]["seconds"] > 44 and any(w["stage"] == "pitcher" and w["due"] > 50 for w in live["work"]), live["work"]
assert {"videoCrops", "video"} <= {s["stage"] for s in live["mix"]}, live["mix"]
for r in clip, live:
    m = r["minutes"]
    # Of a clip that repeats, as in the live test, the minutes are those of the first time through.
    assert m and m[0]["work"] > 0 and abs(sum(x["seconds"] for x in m) - clip["video"]["seconds"]) < 2, m
assert 0 < live["minutes"][0]["inTime"] <= 1, live["minutes"]
for r in clip, live:
    # What each step took, sample by sample: all together as much as in the whole test.
    took = [x for s in r["samples"] for x in s.get("took") or []]
    assert all(x["count"] > 0 and x["ms"] >= 0 for x in took), took
assert len(live["samples"]) > 8 and sum(x["count"] for s in live["samples"] for x in s.get("took") or [] if x["stage"] == "pitcher") > 50, live["samples"]
PY
