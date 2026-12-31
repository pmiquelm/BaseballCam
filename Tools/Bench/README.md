# Test bench

How the auto director is tested: a fixed set of 10-minute clips from public YouTube games, ground truth for each
(which plays happened, when they started and ended), and a ledger of results for every version of the detection
code.

| File | What it is |
| --- | --- |
| `clips.tsv` | The test set: clip name, YouTube id, start and length, camera |
| `split.tsv` | Which clips tune the detectors (20) and which are held out to test them (12) |
| `truth/<clip>.json` | Ground truth for a clip, marked by a person |
| `bench.py` | What every tool shares: the clip list, each clip's time base, and the switch between saved files and YouTube streams |
| `scan.sh` | Runs `directorlab pitchscan` over every clip (ball candidates, motion and pitcher's pose, frame by frame) for the next pitch detector; resumable, about 20 minutes a clip |
| `clip0.tsv` | Where clip time 0 really is on YouTube, for clips saved before cuts were exact (`align.py` measures it) |
| `fetch.sh` | Saves clips into `~/DirectorLab/videos/clips/` (video is never committed); only needed to work from files |
| `check_clip.sh` | Checks a candidate clip by streaming it: camera cuts, field sound, three stills |
| `pitches.py` | The pitch detector prototype and its score (see `docs/briefs/pitch-detector.md`) |
| `signals.py`, `signal_models.json` | The detector's learned signals (the pitcher's delivery, the ball's path, the pop) and what they learned from the tuning clips' marks: see *The learned signals* |
| `ideas.py`, `idea_models.json` | Options on top of those signals, each a switch: see *Options, and rescoring them all* |
| `history.py` | Scores every recorded run again on the current marks; `rescore.sh` runs it |
| `mound.py` | Finds the pitcher from the whole clip, for the pitch scans |
| `rescore.sh` | One command: learns again and scores every option, old and new, for the results page |
| `pitch_results.jsonl`, `pitches.html` | History of the pitch detector's scores, one line per run, clip and criterion (delivery, ball, pop, the older sound and vision, radar, combined), each within ±0.25, ±0.5 and ±2 s, added by `pitches.py --record "what changed"`; shown on the labeller's *Pitch results* page (http://127.0.0.1:8765/pitches): per video, across videos, and over time |
| `build_site.py` | Makes the copy of that page on https://pmiquelm.github.io/BaseballCam/, to see from any device. `.github/workflows/results-page.yml` publishes it when recorded results reach a pull request or `main` (runs that are only on a branch are included) |
| `run.sh` | Runs the director over every clip, scores it, writes `docs/TestResults.md` |
| `ledger.py` | Writes one run into `docs/TestResults.md` (called by `run.sh`) |
| `Label.command`, `label.py`, `label.html` | The labelling page: pick a clip, label, everything saves itself |

## The rule

Any change to `BaseballCam/Director/` (detection, roles, the director) needs a bench run before it merges:

1. Commit the change.
2. On the Mac with the clips: `Tools/Bench/run.sh --note "what changed"` (about 6 h for ten clips; two analyses
   at a time).
3. Commit the updated `docs/TestResults.md` to the same pull request.

CI checks it: `.github/workflows/test-ledger.yml` takes the fingerprint of `BaseballCam/Director/` (its git tree
hash) and fails the pull request if `docs/TestResults.md` has no row for it, or if that row is worse than the one
below it (the code on main): fewer plays caught or more false cuts, when both were scored on the same ground truth
(`Tools/ci/check_ledger_regression.py`). A deliberate trade-off passes if the note says so: `--note "[accepted]
one more miss for 5 fewer false cuts"`. The check doesn't block the build, so
the change still reaches TestFlight to try on the phone while the bench runs. Changes that don't touch
`BaseballCam/Director/` keep the fingerprint and pass.

`run.sh` also renders a small annotated video of every clip (480p, 3x speed) into
`~/DirectorLab/bench/runs/<fingerprint>/videos/`, to watch what changed. Running it again on the same code skips
the analyses: it rebuilds DirectorLab, re-scores (after ground truth was corrected, say) and replaces that row.

## Files or streams

Every tool can read a clip from the file saved by `fetch.sh` or straight from YouTube, with nothing saved. The
switch is `BENCH_SOURCE=files` (the default) or `BENCH_SOURCE=stream`; `run.sh`, `pitches.py` and `align.py` also
take `--source files|stream`, and the labelling page has a *Play from* menu. Everything else stays the same:
ground truth, analyses and scores are all in clip time, so they hold for either source.

How it fits together (`bench.py`):

- **Time base.** Clip time 0 is `clip0` s into the YouTube video. For clips saved before cuts were exact
  (the first ten), `clip0.tsv` holds the measured value; `python3 Tools/Bench/align.py` measures the ones marked
  `?` by matching the saved video against the stream. Every other clip starts exactly at `start`. Until a saved
  clip is measured, streaming it may be a few seconds off its labels (the tools warn).
- **Streams.** `yt-dlp -g` gives a direct link to the video or the sound (cached in `~/DirectorLab/bench/urls/`
  until it nearly expires). DirectorLab reads a link written as `<link>#t=<clip0>,<clip0 + 600>` like a 10-minute
  file: ffmpeg decodes it and pipes the frames in (`Tools/DirectorLabSources/StreamSource.swift`), so `analyze`
  and `export --video` work unchanged. Streams are read no faster than playback (sound alone at 4x);
  `BENCH_READRATE` overrides that (0 = as fast as YouTube sends).
- **Signing in.** When YouTube says "confirm you're not a bot", export cookies once:
  `~/DirectorLab/bin/yt-dlp --cookies-from-browser chrome --cookies ~/DirectorLab/yt-cookies.txt --skip-download
  <any video id>`. Every tool uses that file if it exists (or `$COOKIES_FILE`). YouTube rotates cookies while the
  browser keeps using the session, so they stop working after a while: exporting from a Chrome profile used for
  nothing else lasts longer (`--cookies-from-browser "chrome:Profile 2"`).
- **What differs.** Streamed analyses read at most 1080p and decode with ffmpeg instead of AVFoundation, so they
  aren't bit-identical to file ones (people counts agreed on 3 frames in 4 in a test): compare runs from the same
  source. `run.sh` writes the source next to each analysis and marks streamed ledger rows `[streamed]`.
- **The labelling page** plays a clip without a saved file (or with *Play from: YouTube*) in an embedded YouTube
  player behind the same keys. YouTube goes up to 2x, and frame steps are approximate: the saved file is still
  the better choice for exact pitch timing.

`fetch.sh` is the stream written to disk: cut exactly at `clip0` and re-encoded to H.264, so a newly saved clip
and its stream share one time base.

## Ground truth

`truth/<clip>.json`, in clip time (seconds from the start of the clip file):

```json
{
  "clip": "SDBM",
  "complete": true,
  "plays": [
    {"start": 19.2, "end": 41.0, "kind": "inPlay", "note": "grounder to short"}
  ],
  "pitchesComplete": true,
  "pitches": [
    {"t": 12.31},
    {"t": 33.8, "from": "detector"},
    {"t": 301.05, "kind": "warmup"}
  ]
}
```

- `start`: the moment the play starts: bat contact, the runner breaking on a steal, the wild pitch getting away.
- `end`: the play is over: ball back to the pitcher, players walking back to their places.
- `kind`: `inPlay` (ball hit into play, outs included), `steal`, `wildPitch` (passed balls too) or `pickoff`: the
  director must cut to wide. `walk` (hit by pitch too) or `unsure`: either is fine. `live` is the older label for
  steals, wild pitches and pickoffs together. Pitches with no action need no entry.
- `checked: false`: a play nobody has given a type yet; it isn't scored. (Older files also have director guesses
  marked this way, with a note starting `director:`. The labelling page leaves those out.)
- `complete`: someone watched the whole clip, so any time not inside a play really was quiet. A cut to wide there
  is a false cut.
- `pitches`: every pitch, at the moment the ball reaches the plate (into the mitt, off the bat, past the catcher).
  `kind: "warmup"` = a pitch with no batter. `from: "detector"` = accepted from the pitch detector's proposal
  rather than marked by hand (left out when measuring the detector's timing). `pitchesComplete`: every pitch in
  the clip is marked, so a detector pitch that matches none is a false one. `windup`: the pitcher's first move from
  set. `snapped: true`: `t` was set on the exact frame, not by reaction while watching.

### The labelling page

Double-click `Tools/Bench/Label.command` in Finder (or run `python3 Tools/Bench/label.py`). It opens the page in
the browser; leave the Terminal window open while you work. Pick a clip from the list at the top: the video, its
ground truth and the pitch detector's proposals load by themselves, and it starts where you left off. **Every
change is saved a moment later** into `Tools/Bench/truth/<clip>.json` (the status line says when). `Z` undoes.
The row of clips shows what's done and what's left in each; clips that aren't downloaded play from YouTube.

**The page shows only your own labels.** *Compare with the auto labels* (`C`) adds what the director did in the
newest bench run and what the pitch detector found, and lists where they disagree with you. It never changes your
labels. Label a clip first and compare afterwards, so the guesses don't steer you.

Two passes per clip work best:

1. **Pitches**, at 1.5× or 2× with the sound on: `P` at each pitch (the pop of the mitt, the crack of the bat).
   The time is moved back for your reaction. To fix one, pause on the right frame (`,` `.` step one frame) and
   press `P` again: a pitch within 0.6 s is moved, not doubled. `W` = a warm-up pitch, `X` deletes the nearest.
   Tick *I marked every pitch* at the end.
2. **Plays**, at 3×: `S` at the moment of contact, `1`–`6` for what it was, `E` when it's over (`B` moves the
   start). Starts are moved back for your reaction, like pitches; a ball in play starts at its pitch's time. The number and colour show on the timeline and in the list; a dashed `?` still needs a type. Tick
   *I watched the whole clip* at the end.

While comparing: `N` jumps to the detector's next pitch you haven't marked, `M` to one it missed, `A` accepts its
pitch.

**Fine-tune the pitches** (`F`), once they're marked: the picture fills the window and steps frame by frame. `←` `→`
one frame (hold to run, `⇧` for ten), `Enter` sets the moment it asks for (first the windup start, then the ball in
the mitt or on the bat) and goes on to the next; `1` and `2` set either one directly. `[` `]` change pitch, `\` goes
to the next one not done, `Space` plays slowly, `Z` undoes, `F` closes. The exact frames come from a short video
`label.py` cuts around each pitch, saved or streamed, kept in the temporary folder (the newest 16).

Then commit the truth files and run the bench again (it only re-scores).

Until *I watched the whole clip* is ticked, wide shots outside your plays still count as false cuts, but the
ledger marks the clip's truth as incomplete.

## The learned signals

`pitches.py` finds pitches with three signals learned from the marks (`signals.py`) and puts them together (`fused`).
Since Dec 31 the default, `best`, adds three options to that (below): 30 poses a second, a second ball finder and what happens at the plate:

- **delivery**: the pitcher's body over the 2.4 s before the ball arrives, from the pitch scan. It adapts to each clip's
  pitcher from the clip's own clearest deliveries, and also gives the windup's start.
- **ball**: small moving dots linked into one smooth path from the pitcher's hand. Works where the ball stands out from
  the picture's noise.
- **pop**: whether a sharp sound is like a mitt or a bat.

Ball and sound count only as far as a clip shows they can be trusted: how often they are there at its clearest
deliveries. How late the sound arrives is measured the same way. Neither uses the clip's marks. A clip with no pitch scan
(`scan.sh`) falls back to the older `scored` signal, and one without the wide scan (`SCAN_WIDE=1 scan.sh`) to `fused`.

Every tuning clip is scored by models learned without it, so its own marks never help its score. The held-out clips
are never learned from. Only exact marks (`snapped`) make ±0.5 s a fair test: the others can be a second or more off,
so the results page tags a clip without them *loose marks*. Every marked pitch has been exact since Dec 30. A warm-up mark that isn't exact covers
2 s: a detection there isn't counted as false.

### Options, and rescoring them all

`ideas.py` holds options that can be switched on on top of `fused`; its first lines say what each one is. `fine+ball2+plate`
is the default. They read a second scan (`SCAN_WIDE=1 Tools/Bench/scan.sh`, into `~/DirectorLab/bench/scan2/`), which moves its
boxes along when the camera moves, reads the bodies at the plate and has a ball finder for grainy pictures.

Where the pitcher stands comes from `mound.py`: it reads every place where somebody often stands as if it were the mound, and keeps the one
with the clearest deliveries and with sounds at the plate just after them. The analysis's own pitcher was wrong on 4 of 32 clips and missing on
one; this is right on 31, and says so when it isn't sure (I63g, s0SX). `mound.py find <clip>` does it for a new clip, about 5 minutes.

After marking more pitches, commit, then:

```bash
Tools/Bench/rescore.sh "what changed"
```

It scans labelled clips that still need it, learns every model again from the tuning clips, scores every option on every
labelled clip within 0.25, 0.5 and 2 s, and adds the run to the results page, in the table *Every option compared*. A clip
may have only some exact marks: the exact ones teach and are scored on their own within 0.25 and 0.5 s, and a detection
near a loose one counts neither way there. With `--trial` first, everything goes to a throwaway folder and the held-out
clips' scores aren't shown. To try options on the tuning clips only: `python3 Tools/Bench/ideas.py tune plate
ball2+plate`.

**Chance.** Learning starts from random draws: the order of the examples, and which moments without a pitch are used. So
everything is learned six times and averaged (`ORDERS` in `signals.py`), the delivery models after each has adapted to the
clip, since adapting magnifies small differences. That steadies the results but doesn't remove chance: another set of draws
(`ORDER_SET=1 Tools/Bench/rescore.sh --trial "other orders"`) still moves an option by up to about 5 pitches of 170. The whole
command takes about 22 minutes on an M4 iMac.

**When the marks change**, `rescore.sh` also scores every earlier run again (`history.py`), so the results page compares all
runs on the same marks and says which. Only the scoring is new: an old run keeps its detections, from models learned on the
marks of its day. A clip marked later isn't in the older runs, so runs are compared only on the clips they share. So scores written down earlier, in `docs/AlgorithmEvolution.md` for example, differ from the page's.

**The run of Dec 31, 05:20**, on 212 exact marks in 10 clips (found, false within 0.5 s). Every idea tried on the way, kept or not, is in
[PitchDetectorLog.md](../../docs/PitchDetectorLog.md).

| | Tuning (126) | Held out (86) |
|---|---|---|
| before the learned signals (`scored`) | 83, 56 | 46, 27 |
| `delivery` alone | 110, 9 | 79, 10 |
| `ball` alone | 63, 10 | 12, 6 |
| `pop` alone | 81, 80 | 58, 23 |
| `@fine`: delivery, 30 poses a second | 119, 10 | 78, 10 |
| `@ball2`: ball, both finders | 78, 12 | 15, 6 |
| `@plate`: the plate alone | 52, 88 | 40, 47 |
| `fused` (the default until then) | 121, 9 | 81, 13 |
| `fine` | 125, 10 | 78, 12 |
| `ball2` | 122, 8 | 81, 13 |
| `plate` | 124, 5 | 80, 7 |
| `fine+ball2` | 126, 9 | 78, 12 |
| **`fine+ball2+plate`** (`best`, the default since) | **126, 7** | **80, 11** |
| `fine+ball2+plate+live` | 126, 10 | 78, 11 |

| Clip | `fused` before | `fused` | `fine+ball2+plate` |
|---|---|---|---|
| keR0 (18) | 17, 2 | 18, 1 ✓ | 18, 1 ✓ |
| Tke (19) | 19, 0 ✓ | 19, 0 ✓ | 19, 0 ✓ |
| QmSA (26) | 22, 2 | 23, 3 | 26, 1 ✓ |
| h3fV (25) | 25, 0 ✓ | 25, 0 ✓ | 25, 0 ✓ |
| zRQc (18) | 17, 1 | 17, 3 | 18, 2 |
| elON (20) | 2, 16 | 19, 2 | 20, 3 |
| edR (held out) (24) | 21, 1 | 22, 0 | 21, 0 |
| EHYt (held out) (23) | 23, 0 ✓ | 23, 0 ✓ | 23, 0 ✓ |
| SDBM (held out) (17) | 14, 3 | 14, 11 | 14, 9 |
| 4uVR (held out) (22) | 5, 16 | 22, 2 | 22, 2 |

"Before" is the run of 00:46, which watched the wrong person on elON and 4uVR.

**Running live.** `fused` and the options need the whole clip. `live` learns only from what came before and judges the first minute by that
minute. Since the run above it also takes the pitcher's sizes from the past only: 125, 12 on the tuning clips instead of 126, 10. His box is
still the whole clip's. `mound.py live` replays what a live version would choose from the past: right from 60 s on for all 6 marked tuning
clips and 18 of 20 tuning clips in all; EmlD (softball) takes 7 to 8 minutes. On the marked clips that costs only the 9 pitches of the first minute.
It has to read every likely place, up to six, all along. `plate` needs 1.2 s after the pitch. Nothing here has been tried on a phone; following the pitcher's body 30 times a second and
the bodies at the plate 10 times is most of the work.

## Scoring (`directorlab score`)

- **Caught**: the director was on the wide camera at some point between 1 s before the play's start and its end.
- **Cut to wide**: seconds from the play's start to the cut (0 if it was already wide).
- **Back to zoom**: seconds from the play's end to the next cut back (negative = it left while the play was on).
- **False cut**: a cut to wide not within 1 s before to 2 s after any labelled play, `walk` and `unsure` included.

## Adding a clip

Pick a stretch of live play, 10 minutes, filmed **from behind home plate**, like the owner's own games: no centre
field, dugout or side-on cameras. It must be one
continuous camera: no cuts to other angles, replays or adverts (the director decides from a single fixed view).
Check with `ffmpeg -i <video> -an -vf "select='gt(scene,0.35)',showinfo" -f null - 2>&1 | grep pts_time`: no cut
may fall inside the window (or use `check_clip.sh` below). Add a line to `clips.tsv`, then make its ground
truth as above. Saving it with `Tools/Bench/fetch.sh <name>` is optional: everything can stream.

To check a candidate without downloading it, `Tools/Bench/check_clip.sh <youtube-id> <start>` streams the
window at 360p and prints the cuts in it, how much field sound there is, and three stills to look at (cookies:
see *Files or streams*). Adding a clip changes no fingerprint: the next bench run includes it.
