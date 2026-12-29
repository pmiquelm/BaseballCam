#!/bin/bash
# The pitch scan: `directorlab pitchscan` over every clip in Tools/Bench/clips.tsv (every frame: ball candidates, mound
# and plate motion; the pitcher's pose 10 times a second). Needs each clip's analysis.jsonl from run.sh, whose
# newest run folder it writes to: <run>/<clip>/pitchscan.jsonl. About 20 minutes a clip on the 2-core Intel Mac.
#
#   Tools/Bench/scan.sh [clip ...]        default: all clips, saved ones first, then the streamed ones
#
# Clips already scanned are skipped, so it can be stopped and started again. A clip's result is kept only if it was
# read to the end. On battery it waits for the charger before each clip (SCAN_ON_BATTERY=1 to go ahead anyway).
# For a quick check: SCAN_SECONDS=5 SCAN_OUT=<folder> scans the first seconds of each clip into another folder.
# It stops the scan if the disk falls under SCAN_MIN_FREE_GB (default 8) or the kernel holds over SCAN_MAX_KERNEL_GB
# (default 4): frame buffers that aren't released pile up there, and swap then fills the disk.
set -u
cd "$(dirname "$0")/../.."
BENCH_DIR=${BENCH_DIR:-$HOME/DirectorLab/bench}
CLIPS_DIR=${CLIPS_DIR:-$HOME/DirectorLab/videos/clips}
FFMPEG=${FFMPEG:-$(command -v ffmpeg || echo "$HOME/DirectorLab/bin/ffmpeg")}
export PATH="$PATH:$(dirname "$FFMPEG")"
run=$(ls -td "$BENCH_DIR"/runs/*/ | head -1); run=${run%/}
out=${SCAN_OUT:-$run}
mkdir -p "$out"
lab=$out/directorlab-scan
if [ -n "${SCAN_LAB:-}" ]; then cp "$SCAN_LAB" "$lab"; else
  swiftc -O -wmo -num-threads 4 -target x86_64-apple-macos12.0 -swift-version 5 -module-name DirectorLab -o "$lab.new" \
    Tools/DirectorLabSources/*.swift BaseballCam/Director/*.swift BaseballCam/Shared/*.swift 2> "$out/scan-build.log" \
    || { tail -20 "$out/scan-build.log"; exit 1; }
  mv "$lab.new" "$lab"
fi

saved=(); streamed=()
while IFS=$'\t' read -r name youtube start dur rest; do
  case $name in ''|'#'*) continue ;; esac
  if [ $# -gt 0 ]; then case " $* " in *" $name "*) ;; *) continue ;; esac; fi
  if [ -s "$CLIPS_DIR/$name.mp4" ]; then saved+=("$name:$dur"); else streamed+=("$name:$dur"); fi
done < Tools/Bench/clips.tsv

healthy() {  # false, with the reason, when the Mac is running out of disk or memory
  local free kernel
  free=$(df -g "$BENCH_DIR" | awk 'NR==2 {print $4}')
  kernel=$(top -l 1 -stats pid,mem | awk '$1=="0" {v=$2+0; print ($2 ~ /G/) ? int(v) : 0}')
  if [ "${free:-0}" -lt "${SCAN_MIN_FREE_GB:-8}" ]; then echo "STOPPED: only ${free} GB of disk free"; return 1; fi
  if [ "${kernel:-0}" -ge "${SCAN_MAX_KERNEL_GB:-4}" ]; then echo "STOPPED: the kernel holds ${kernel} GB"; return 1; fi
}
child=
trap '[ -n "$child" ] && kill $child 2>/dev/null; exit 1' INT TERM

failed=0
for item in ${saved[@]+"${saved[@]}"} ${streamed[@]+"${streamed[@]}"}; do
  c=${item%%:*}; want=${SCAN_SECONDS:-${item##*:}}
  if [ -s "$out/$c/pitchscan.jsonl" ]; then echo "$c: already scanned"; continue; fi
  if [ ! -s "$run/$c/analysis.jsonl" ]; then echo "$c: no analysis yet (run.sh)"; failed=1; continue; fi
  if [ -z "${SCAN_ON_BATTERY:-}" ] && ! pmset -g batt | grep -q "AC Power"; then
    echo "$c: waiting for the charger"
    until pmset -g batt | grep -q "AC Power"; do sleep 20; done
  fi
  src=files; [ -s "$CLIPS_DIR/$c.mp4" ] || src=stream
  media=$(python3 Tools/Bench/bench.py media "$c" video --source $src) || { echo "$c: FAILED, no video"; failed=1; continue; }
  tmp=$out/$c/scan-partial; mkdir -p "$tmp"
  limit=(); [ -n "${SCAN_SECONDS:-}" ] && limit=(--duration "$SCAN_SECONDS")
  began=$SECONDS
  healthy || exit 1
  "$lab" pitchscan "$media" --analysis "$run/$c/analysis.jsonl" --out "$tmp" ${limit[@]+"${limit[@]}"} \
    > "$out/$c/pitchscan.log" 2>&1 &
  child=$!
  caffeinate -i -w $child &
  ticks=0
  while kill -0 $child 2>/dev/null; do
    sleep 1; ticks=$((ticks + 1))
    if [ $((ticks % 15)) -eq 0 ] && ! healthy; then kill $child; wait $child 2>/dev/null; exit 1; fi
  done
  wait $child; code=$?
  child=
  last=$(tail -1 "$tmp/pitchscan.jsonl" 2>/dev/null | sed -n 's/.*"t":\([0-9.]*\).*/\1/p' | cut -d. -f1)
  if [ $code -eq 0 ] && [ "${last:-0}" -ge $((want - 3)) ]; then
    mv "$tmp/pitchscan.jsonl" "$out/$c/pitchscan.jsonl"; rmdir "$tmp" 2>/dev/null
    echo "$c: scanned to ${last} s ($src) in $(( (SECONDS - began) / 60 )) min $(( (SECONDS - began) % 60 )) s"
  else
    echo "$c: FAILED at ${last:-0} of $want s (exit $code; $out/$c/pitchscan.log)"; failed=1
  fi
done
exit $failed
