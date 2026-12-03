#!/bin/bash
# Downloads test clips listed in Tools/Bench/clips.tsv from YouTube into ~/DirectorLab/videos/clips/<name>.mp4.
#
#   Tools/Bench/fetch.sh [name ...]           (no names: every clip that's missing)
#   COOKIES=chrome Tools/Bench/fetch.sh ...   when YouTube asks to "confirm you're not a bot"
#   COOKIES_FILE=~/DirectorLab/yt-cookies.txt Tools/Bench/fetch.sh ...   the same, from cookies exported once
#
# Needs yt-dlp, ffmpeg and deno (yt-dlp needs a JS runtime to see 4K formats); by default the copies in
# ~/DirectorLab/bin. 4K arrives as VP9, which macOS 12 can't decode, so it's re-encoded to H.264 at high quality;
# other clips are cut without re-encoding.
set -e
cd "$(dirname "$0")/../.."
BIN=${BIN:-$HOME/DirectorLab/bin}
CLIPS_DIR=${CLIPS_DIR:-$HOME/DirectorLab/videos/clips}
mkdir -p "$CLIPS_DIR"
cookies=(); [ -n "$COOKIES" ] && cookies=(--cookies-from-browser "$COOKIES")
[ -n "$COOKIES_FILE" ] && cookies=(--cookies "$COOKIES_FILE")

while IFS=$'\t' read -r name youtube start dur format camera; do
  case $name in ''|'#'*) continue ;; esac
  if [ $# -gt 0 ] && ! printf '%s\n' "$@" | grep -qx "$name"; then continue; fi
  out=$CLIPS_DIR/$name.mp4
  if [ -e "$out" ]; then echo "$name: already there"; continue; fi
  case $format in
    2160*) sel="bv*[height<=2160]+ba/b" ;;
    1080*) sel="bv*[height<=1080][vcodec^=avc1]+ba/bv*[height<=1080]+ba/b" ;;
    *)     sel="bv*[height<=720][vcodec^=avc1]+ba/bv*[height<=720]+ba/b" ;;
  esac
  tmp=$(mktemp -d "$CLIPS_DIR/.fetch-XXXXXX")
  echo "$name: downloading $youtube from $start s for $dur s ($format)"
  "$BIN/yt-dlp" -q "${cookies[@]}" --js-runtimes "deno:$BIN/deno" --ffmpeg-location "$BIN/ffmpeg" -f "$sel" \
    --download-sections "*$start-$((start + dur))" -o "$tmp/clip.%(ext)s" -- "$youtube" < /dev/null
  src=$(ls "$tmp"/clip.* | head -1)
  if "$BIN/ffmpeg" -nostdin -i "$src" 2>&1 | grep -q "Video: \(vp9\|av1\)"; then
    "$BIN/ffmpeg" -nostdin -v error -y -i "$src" -c:v libx264 -preset medium -crf 18 -pix_fmt yuv420p -c:a aac "$out"
  else
    "$BIN/ffmpeg" -nostdin -v error -y -i "$src" -c copy "$out"
  fi
  rm -rf "${tmp:?}"
  echo "$name: $(du -h "$out" | cut -f1)"
done < Tools/Bench/clips.tsv  # (yt-dlp and ffmpeg must not read stdin: it is this list, and "q" quits ffmpeg)
