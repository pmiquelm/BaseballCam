#!/bin/bash
# The pitch scan: `directorlab pitchscan` over every clip in Tools/Bench/clips.tsv (every frame: ball candidates, mound
# and plate motion; the pitcher's pose 10 times a second). Needs each clip's analysis.jsonl from run.sh, whose
# newest run folder it writes to: <run>/<clip>/pitchscan.jsonl. About 20 minutes a clip on the 2-core Intel Mac, one
# minute a saved clip on an M4 iMac.
#
#   Tools/Bench/scan.sh [clip ...]        default: all clips, saved ones first, then the streamed ones
#
# How many clips it scans at once depends on the Mac (streams: 4 at most); SCAN_JOBS=<n> overrides it:
#   Apple Silicon: the fast cores + 2, up to 8. Measured on an M4 iMac (4 fast cores): 6 at once did all the clips
#                  2.7 times sooner than one, with identical output; 8 were no faster.
#   Intel:         half the cores, at least 1: one on the 2-core MacBook. More than one is untested there.
# A scan mostly waits for the GPU and needs about 0.1 GB of memory. The time printed for a clip is its own, longer
# when it shares the Mac: use SCAN_JOBS=1 to time clips.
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
# SCAN_WIDE=1: the second scan (follows the pitcher when the camera moves, bodies at the plate, a ball finder for grainy
# pictures), into a folder of its own beside the runs.
wide=(); [ -n "${SCAN_WIDE:-}" ] && { wide=(--wide); run_out=$BENCH_DIR/scan2; }
out=${SCAN_OUT:-${run_out:-$run}}
mkdir -p "$out"
lab=$out/directorlab-scan
if [ "$(sysctl -n hw.optional.arm64 2>/dev/null)" = 1 ]; then
  arch=arm64; jobs=$(( $(sysctl -n hw.perflevel0.physicalcpu 2>/dev/null || echo 4) + 2 )); [ $jobs -gt 8 ] && jobs=8
else
  arch=x86_64; jobs=$(( $(sysctl -n hw.physicalcpu) / 2 )); [ $jobs -lt 1 ] && jobs=1
fi
jobs=${SCAN_JOBS:-$jobs}
case $jobs in ''|*[!0-9]*|0) echo "SCAN_JOBS must be a number from 1 up" >&2; exit 1 ;; esac
echo "$(sysctl -n machdep.cpu.brand_string): $jobs clip(s) at a time"
if [ -n "${SCAN_LAB:-}" ]; then cp "$SCAN_LAB" "$lab"; else
  swiftc -O -wmo -num-threads 4 -target $arch-apple-macos12.0 -swift-version 5 -module-name DirectorLab -o "$lab.new" \
    Tools/DirectorLabSources/*.swift BaseballCam/Director/*.swift BaseballCam/Shared/*.swift 2> "$out/scan-build.log" \
    || { tail -20 "$out/scan-build.log"; exit 1; }
  mv "$lab.new" "$lab"
fi
[ -n "${SCAN_BUILD:-}" ] && exit 0      # only the program, for mound.py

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

scan_clip() {  # clip, seconds wanted, files|stream; runs in a subshell of its own
  local c=$1 want=$2 src=$3 child= media tmp began code last limit
  trap '[ -n "$child" ] && kill $child 2>/dev/null; exit 1' INT TERM
  media=$(python3 Tools/Bench/bench.py media "$c" video --source $src) || { echo "$c: FAILED, no video"; return 1; }
  tmp=$out/$c/scan-partial; mkdir -p "$tmp"
  limit=(); [ -n "${SCAN_SECONDS:-}" ] && limit=(--duration "$SCAN_SECONDS")
  began=$SECONDS
  "$lab" pitchscan "$media" --analysis "$run/$c/analysis.jsonl" --out "$tmp" ${limit[@]+"${limit[@]}"} ${wide[@]+"${wide[@]}"} \
    > "$out/$c/pitchscan.log" 2>&1 &
  child=$!
  caffeinate -i -w $child &
  wait $child; code=$?
  child=
  last=$(tail -1 "$tmp/pitchscan.jsonl" 2>/dev/null | sed -n 's/.*"t":\([0-9.]*\).*/\1/p' | cut -d. -f1)
  if [ $code -eq 0 ] && [ "${last:-0}" -ge $((want - 3)) ]; then
    mv "$tmp/pitchscan.jsonl" "$out/$c/pitchscan.jsonl"; rmdir "$tmp" 2>/dev/null
    echo "$c: scanned to ${last} s ($src) in $(( (SECONDS - began) / 60 )) min $(( (SECONDS - began) % 60 )) s"
  else
    echo "$c: FAILED at ${last:-0} of $want s (exit $code; $out/$c/pitchscan.log)"; return 1
  fi
}

pids=(); failed=0
stop() { [ ${#pids[@]} -gt 0 ] && kill "${pids[@]}" 2>/dev/null; wait; exit 1; }
trap stop INT TERM
ticks=0
room_for() {  # waits until fewer than $1 clips are being scanned, checking the Mac's health every 15 s
  local left p
  while :; do
    left=()
    for p in ${pids[@]+"${pids[@]}"}; do
      if kill -0 $p 2>/dev/null; then left+=($p); else wait $p || failed=1; fi
    done
    pids=(${left[@]+"${left[@]}"})
    [ ${#pids[@]} -lt $1 ] && return
    sleep 1; ticks=$((ticks + 1))
    if [ $((ticks % 15)) -eq 0 ] && ! healthy; then stop; fi
  done
}

started=$SECONDS
for item in ${saved[@]+"${saved[@]}"} ${streamed[@]+"${streamed[@]}"}; do
  c=${item%%:*}; want=${SCAN_SECONDS:-${item##*:}}
  if [ -s "$out/$c/pitchscan.jsonl" ]; then echo "$c: already scanned"; continue; fi
  if [ ! -s "$run/$c/analysis.jsonl" ]; then echo "$c: no analysis yet (run.sh)"; failed=1; continue; fi
  src=files; n=$jobs
  if [ ! -s "$CLIPS_DIR/$c.mp4" ]; then src=stream; [ $n -gt 4 ] && n=4; fi
  room_for $n
  if [ -z "${SCAN_ON_BATTERY:-}" ] && ! pmset -g batt | grep -q "AC Power"; then
    echo "$c: waiting for the charger"
    until pmset -g batt | grep -q "AC Power"; do sleep 20; done
  fi
  healthy || stop
  scan_clip "$c" "$want" $src &
  pids+=($!)
done
room_for 1
echo "Finished in $(( (SECONDS - started) / 60 )) min $(( (SECONDS - started) % 60 )) s, $jobs at a time"
exit $failed
