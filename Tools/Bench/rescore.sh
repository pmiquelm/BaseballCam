#!/bin/bash
# Rescore every pitch-detector option, old and new, on the marks as they are now. One command:
#
#     Tools/Bench/rescore.sh "more exact marks"            learn again, score everything, add a run to the results page
#     Tools/Bench/rescore.sh --trial "just checking"       the same into a throwaway history; held-out scores aren't shown
#
# 1. Scans labelled clips that don't have the pitch scan or the wide scan yet (~3 min a clip, several at once).
#    Finds the pitcher on each (mound.py), and scans again where that isn't the person the analysis took.
# 2. Learns the models again, from the tuning clips' marks only (split.tsv): signals.py, then ideas.py.
# 3. Scores each labelled clip by each signal, the detector before them, the default and each option alone and added to fused, within
#    0.25, 0.5 and 2 s. A clip may have only some exact marks: the narrow windows then count just those.
# 4. Scores every earlier run in the history again on these marks (history.py), so that all runs compare.
#
# About 22 minutes for ten clips on an M4 iMac: everything is learned six times and averaged (ORDERS in signals.py).
# Needs the clips in ~/DirectorLab/videos/clips. Commit first, so the run names a commit that has the code it used.
set -eu
cd "$(dirname "$0")/../.."
export BENCH_DIR=${BENCH_DIR:-$HOME/DirectorLab/bench}
trial=
if [ "${1:-}" = "--trial" ]; then trial=1; shift; fi
note=${1:?say what changed, in quotes}

need=() ; wide=()
for f in "${TRUTH_DIR:-Tools/Bench/truth}"/*.json; do
  c=$(basename "$f" .json)
  grep -q '"t":' "$f" && grep -q "^$c	" Tools/Bench/clips.tsv || continue
  ls "$BENCH_DIR"/runs/*/"$c"/pitchscan.jsonl > /dev/null 2>&1 || need+=("$c")
  [ -s "$BENCH_DIR/scan2/$c/pitchscan.jsonl" ] || wide+=("$c")
done
if [ ${#need[@]} -gt 0 ]; then echo "Pitch scan: ${need[*]}"; Tools/Bench/scan.sh "${need[@]}"; fi
if [ ${#wide[@]} -gt 0 ]; then echo "Wide scan: ${wide[*]}"; SCAN_WIDE=1 Tools/Bench/scan.sh "${wide[@]}"; fi

labelled=() ; for f in "${TRUTH_DIR:-Tools/Bench/truth}"/*.json; do
  c=$(basename "$f" .json); grep -q '"t":' "$f" && grep -q "^$c	" Tools/Bench/clips.tsv && labelled+=("$c"); done
python3 Tools/Bench/mound.py find "${labelled[@]}"   # where the pitcher stands; clips already looked at are skipped

if [ -n "$trial" ]; then
  # Trial models and results go to a folder of their own; the ones in the repository stay as they are.
  dir=$(mktemp -d "${TMPDIR:-/tmp}/rescore.XXXXXX")
  export PITCH_HISTORY=$dir/pitch_results.jsonl SIGNAL_MODELS=$dir/signal_models.json IDEA_MODELS=$dir/idea_models.json
  echo "Trial: everything goes to $dir"
fi
python3 Tools/Bench/signals.py train
python3 Tools/Bench/ideas.py train
python3 Tools/Bench/pitches.py --record "$note" --options
python3 Tools/Bench/history.py
