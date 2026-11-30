#!/bin/bash
# The test bench: runs the auto director over every clip in Tools/Bench/clips.tsv, scores each clip that has
# ground truth (Tools/Bench/truth/<clip>.json), renders small annotated videos, and records the result in
# docs/TestResults.md under the detection code's fingerprint. Needs a Mac (Vision, AVFoundation) and the clips.
#
#   Tools/Bench/run.sh [--note "what changed"] [--no-videos]
#
# The fingerprint is the git tree hash of BaseballCam/Director/ (the detection and director code): any change
# there gives a new one, and CI fails a pull request whose fingerprint has no row in docs/TestResults.md.
# Results go to $BENCH_DIR/runs/<fingerprint>/ (default ~/DirectorLab/bench). Running again on the same code
# skips the analyses and only re-scores (after correcting ground truth, say) and updates that row.
# Takes ~6 h for ten 10-minute clips on a 2019 Intel Mac (two analyses at a time).
set -e
cd "$(dirname "$0")/../.."
REPO=$PWD
BENCH_DIR=${BENCH_DIR:-$HOME/DirectorLab/bench}
CLIPS_DIR=${CLIPS_DIR:-$HOME/DirectorLab/videos/clips}
FFMPEG=${FFMPEG:-$(command -v ffmpeg || echo "$HOME/DirectorLab/bin/ffmpeg")}
note=""; videos=1
while [ $# -gt 0 ]; do
  case $1 in
    --note) note=$2; shift 2 ;;
    --no-videos) videos=0; shift ;;
    *) sed -n 2,12p "$0"; exit 1 ;;
  esac
done

if ! git diff --quiet HEAD -- BaseballCam/Director; then
  echo "BaseballCam/Director has uncommitted changes: commit first, so the results belong to a fingerprint." >&2
  exit 1
fi
fp=$(git rev-parse HEAD:BaseballCam/Director | cut -c1-10)
commit=$(git rev-parse --short HEAD)
out=$BENCH_DIR/runs/$fp
mkdir -p "$out"
echo "Detection code $fp (commit $commit) -> $out"

# DirectorLab built from this checkout (rebuilt every time: the scorer may have changed even when the
# detection code hasn't).
lab=$out/directorlab
swiftc -O -target x86_64-apple-macos12.0 -swift-version 5 -module-name DirectorLab -o "$lab.new" \
  Tools/DirectorLabSources/*.swift BaseballCam/Director/*.swift BaseballCam/Shared/*.swift 2> "$out/build.log" \
  || { tail -20 "$out/build.log"; exit 1; }
mv "$lab.new" "$lab"

clips=()
while IFS=$'\t' read -r name youtube start dur format camera; do
  case $name in ''|'#'*) continue ;; esac
  clips+=("$name")
done < Tools/Bench/clips.tsv

analyse() {  # one clip, unless already done
  local c=$1
  [ -e "$out/$c/switches.json" ] && return 0
  if [ ! -e "$CLIPS_DIR/$c.mp4" ]; then echo "  $c: no clip at $CLIPS_DIR/$c.mp4 (Tools/Bench/fetch.sh $c)"; return 0; fi
  "$lab" analyze "$CLIPS_DIR/$c.mp4" --out "$out/$c" > "$out/$c.log" 2>&1 && echo "  $c analysed" \
    || echo "  $c FAILED (see $out/$c.log)"
}
i=0
while [ $i -lt ${#clips[@]} ]; do  # two at a time: more makes a 16 GB Mac swap
  analyse "${clips[$i]}" & [ $((i + 1)) -lt ${#clips[@]} ] && analyse "${clips[$((i + 1))]}" & wait
  i=$((i + 2))
done

for c in "${clips[@]}"; do
  [ -e "$out/$c/switches.json" ] || continue
  if [ -e "Tools/Bench/truth/$c.json" ]; then
    "$lab" score "$out/$c" --truth "Tools/Bench/truth/$c.json" --json "$out/$c/score.json" > "$out/$c/score.txt"
  else
    rm -f "$out/$c/score.json" "$out/$c/score.txt"
  fi
  # Small annotated video to watch: 480p, 3x speed, 30 fps.
  if [ $videos = 1 ] && [ ! -e "$out/videos/$c.mp4" ]; then
    mkdir -p "$out/videos"
    ln -sf "$CLIPS_DIR/$c.mp4" "$out/$c/wide.mov"
    "$lab" export "$out/$c" --overlay --size 854x480 --codec h264 --bitrate 1 --out "$out/$c/overlay-480.mov" >> "$out/$c.log" 2>&1
    "$FFMPEG" -v error -y -i "$out/$c/overlay-480.mov" -an -vf "setpts=PTS/3,fps=30" \
      -c:v libx264 -preset veryfast -crf 30 -pix_fmt yuv420p "$out/videos/$c.mp4"
    rm -f "$out/$c/overlay-480.mov" "$out/$c/wide.mov"
  fi
done

python3 Tools/Bench/ledger.py "$out" "$fp" "$commit" "$note"
for c in "${clips[@]}"; do [ -e "$out/$c/score.txt" ] && cat "$out/$c/score.txt"; done
echo "Recorded in docs/TestResults.md. Commit it with the change. Videos: $out/videos/"
