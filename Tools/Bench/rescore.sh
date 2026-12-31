#!/bin/bash
# Rescore every pitch-detector option, old and new, on the marks as they are now. One command:
#
#     Tools/Bench/rescore.sh "more exact marks"            learn again, score everything, add a run to the results page
#     Tools/Bench/rescore.sh --trial "just checking"       the same into a throwaway history; test clips' scores aren't shown
#     Tools/Bench/rescore.sh --whole "to compare"          scores with each clip read whole instead: not what a game allows
#
# 1. Scans labelled clips that don't have the pitch scan or the wide scan yet (~3 min a clip, several at once).
#    Finds the pitcher on each (mound.py), and scans again where that isn't the person the analysis took.
# 2. Learns the models again, from the tuning clips' marks only (split.tsv): signals.py, then ideas.py.
# 3. Reads each labelled clip the way a live game would (live.py prepare; kept in ~/DirectorLab/bench/live), and scores it by
#    each signal, the detector before them, the default and each option, live: every step knows only what came before, and a call
#    comes at most 2.5 s after the ball. Within 0.25, 0.5 and 2 s. A clip may have only some exact marks: the narrow windows
#    then count just those.
# 4. Scores every earlier run in the history again on these marks (history.py), so that all runs compare.
#
# On an M4 iMac with ten clips: about 75 minutes to learn (six times, averaged: ORDERS in signals.py), 1 to 2 hours to read the
# clips the first time, about an hour to score.
# Needs the clips in ~/DirectorLab/videos/clips. Commit first, so the run names a commit that has the code it used.
set -eu
cd "$(dirname "$0")/../.."
export BENCH_DIR=${BENCH_DIR:-$HOME/DirectorLab/bench}
trial= ; whole=()
while :; do case "${1:-}" in --trial) trial=1; shift ;; --whole) whole=(--whole); shift ;; *) break ;; esac; done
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
if [ ${#whole[@]} -eq 0 ]; then
  SCAN_WIDE=1 SCAN_BUILD=1 Tools/Bench/scan.sh      # the scanner as it is now
  python3 Tools/Bench/live.py prepare "${labelled[@]}"
fi
python3 Tools/Bench/pitches.py --record "$note" --options ${whole[@]+"${whole[@]}"}
python3 Tools/Bench/history.py
