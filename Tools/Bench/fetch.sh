#!/bin/bash
# Saves test clips listed in Tools/Bench/clips.tsv into ~/DirectorLab/videos/clips/<name>.mp4: the same window
# BENCH_SOURCE=stream reads, written to disk (see bench.py). Only needed to work from files.
#
#   Tools/Bench/fetch.sh [name ...]           (no names: every clip that's missing)
#
# Each clip is cut exactly at its clip0 and re-encoded to H.264 (macOS 12 can't decode YouTube's VP9 4K), at the
# resolution in clips.tsv, so a saved clip and its stream share one time base. Reads at playback speed by default
# (BENCH_READRATE=0: as fast as YouTube allows). Cookies, when YouTube asks: see bench.py.
set -e
cd "$(dirname "$0")/../.."
BIN=${BIN:-$HOME/DirectorLab/bin}
CLIPS_DIR=${CLIPS_DIR:-$HOME/DirectorLab/videos/clips}
mkdir -p "$CLIPS_DIR"

while IFS=$'\t' read -r name youtube start dur format camera; do
  case $name in ''|'#'*) continue ;; esac
  if [ $# -gt 0 ] && ! printf '%s\n' "$@" | grep -qx "$name"; then continue; fi
  out=$CLIPS_DIR/$name.mp4
  if [ -e "$out" ]; then echo "$name: already there"; continue; fi
  height=${format%%p*}
  vin=(); ain=()
  while IFS= read -r l; do vin+=("$l"); done < <(python3 Tools/Bench/bench.py ffmpeg-input "$name" video --source stream --height "$height" < /dev/null)
  while IFS= read -r l; do ain+=("$l"); done < <(python3 Tools/Bench/bench.py ffmpeg-input "$name" audio --source stream < /dev/null)
  if [ ${#vin[@]} -eq 0 ] || [ ${#ain[@]} -eq 0 ]; then echo "$name: no stream (see above)"; continue; fi
  echo "$name: saving $youtube from clip0 for $dur s ($format)"
  "$BIN/ffmpeg" -nostdin -v error -stats -y "${vin[@]}" "${ain[@]}" -map 0:v:0 -map 1:a:0 \
    -c:v libx264 -preset medium -crf 18 -pix_fmt yuv420p -c:a aac -b:a 160k -movflags +faststart "$out.part.mp4"
  mv "$out.part.mp4" "$out"
  echo "$name: $(du -h "$out" | cut -f1)"
done < Tools/Bench/clips.tsv  # (nothing in the loop may read stdin: it is this list)
