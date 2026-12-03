#!/bin/bash
# Checks a candidate test clip by streaming it from YouTube, without downloading the video to disk.
#
#   Tools/Bench/check_clip.sh <youtube-id> <start s> [duration s, default 600]
#   COOKIES_FILE=~/DirectorLab/yt-cookies.txt Tools/Bench/check_clip.sh ...   when YouTube asks to confirm you're not a bot
#
# Prints: camera cuts inside the window (there must be none), loudness, and sharp high-band sounds per minute
# (mitt pops and bat cracks; a game with field sound shows a few per minute spaced like pitches). Saves three
# small stills (start, middle, end) in $STILLS_DIR (default /tmp/clipcheck/<id>/) to see the camera.
set -e
id=$1; start=$2; dur=${3:-600}
[ -n "$id" ] && [ -n "$start" ] || { sed -n '2,10p' "$0"; exit 2; }
BIN=${BIN:-$HOME/DirectorLab/bin}
HERE=$(cd "$(dirname "$0")" && pwd)
cookies=(); [ -n "$COOKIES_FILE" ] && cookies=(--cookies "$COOKIES_FILE")
stills=${STILLS_DIR:-/tmp/clipcheck}/$id; mkdir -p "$stills"

urls=$("$BIN/yt-dlp" -q "${cookies[@]}" --js-runtimes "deno:$BIN/deno" -g \
  -f "bv*[height<=360]+ba/b[height<=360]/bv*[height<=480]+ba/b" -- "$id" < /dev/null)
v=$(echo "$urls" | sed -n 1p); a=$(echo "$urls" | sed -n 2p); [ -n "$a" ] || a=$v
info=$("$BIN/yt-dlp" -q "${cookies[@]}" --js-runtimes "deno:$BIN/deno" --skip-download \
  -f "bv*" --print "%(duration)s s, up to %(height)sp, %(channel)s: %(title)s" -- "$id" < /dev/null)
echo "$id: $info"

# Camera cuts (scene changes) in the window, in clip time.
cuts=$("$BIN/ffmpeg" -nostdin -hide_banner -ss "$start" -t "$dur" -i "$v" -an \
  -vf "scale=320:-2,select='gt(scene,0.35)',showinfo" -f null - 2>&1 | grep -o 'pts_time:[0-9.]*' | cut -d: -f2 | \
  awk '{printf "%.1f ", $1}')
echo "cuts: ${cuts:-none}"

for t in 5 $((dur / 2)) $((dur - 5)); do
  "$BIN/ffmpeg" -nostdin -v error -y -ss $((start + t)) -i "$v" -frames:v 1 -vf scale=480:-2 "$stills/$t.jpg" || true
done
echo "stills: $stills/"

# Sound: loudness, and sharp sounds per minute with the pitch detector's onset finder.
"$BIN/ffmpeg" -nostdin -v error -ss "$start" -t "$dur" -i "$a" -vn -ac 1 -ar 16000 \
  -af "highpass=f=1000,highpass=f=1000,lowpass=f=6000" -f s16le - | python3 -c '
import array, audioop, math, sys
sys.path.insert(0, sys.argv[1])
import pitches
pcm = sys.stdin.buffer.read()
if not pcm:
    print("sound: none"); sys.exit()
env = array.array("f", [20 * math.log10(audioop.rms(pcm[i:i + 320], 2) + 1.0) for i in range(0, len(pcm) - 319, 320)])
mins = len(env) / pitches.FPS / 60.0
on = pitches.audio_onsets(env)
gaps = sorted(b[0] - a[0] for a, b in zip(on, on[1:]))
strong = [o for o in on if o[1] >= 20]
sg = sorted(b[0] - a[0] for a, b in zip(strong, strong[1:]))
loud = sorted(env)
print("sound: median %.0f dB, quiet floor %.0f dB, %d sharp sounds (%.1f/min), median gap %s s" % (
    loud[len(loud) // 2], loud[len(loud) // 10], len(on), len(on) / mins,
    "%.1f" % gaps[len(gaps) // 2] if gaps else "-"))
print("       %d strong (>= 20 dB over background, %.1f/min), median gap %s s; pitches come every ~15-30 s" % (
    len(strong), len(strong) / mins, "%.1f" % sg[len(sg) // 2] if sg else "-"))
' "$HERE"
