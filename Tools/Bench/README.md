# Test bench

How the auto director is tested: a fixed set of 10-minute clips from public YouTube games, ground truth for each
(which plays happened, when they started and ended), and a ledger of results for every version of the detection
code.

| File | What it is |
| --- | --- |
| `clips.tsv` | The test set: clip name, YouTube id, start and length, camera |
| `split.tsv` | Which clips tune the detectors (20) and which are held out to test them (10) |
| `truth/<clip>.json` | Ground truth for a clip, marked by a person |
| `bench.py` | What every tool shares: the clip list, each clip's time base, and the switch between saved files and YouTube streams |
| `clip0.tsv` | Where clip time 0 really is on YouTube, for clips saved before cuts were exact (`align.py` measures it) |
| `fetch.sh` | Saves clips into `~/DirectorLab/videos/clips/` (video is never committed); only needed to work from files |
| `check_clip.sh` | Checks a candidate clip by streaming it: camera cuts, field sound, three stills |
| `pitches.py` | The pitch detector prototype and its score (see `docs/briefs/pitch-detector.md`) |
| `run.sh` | Runs the director over every clip, scores it, writes `docs/TestResults.md` |
| `ledger.py` | Writes one run into `docs/TestResults.md` (called by `run.sh`) |
| `draft.py` | Drafts ground truth for a clip from a run, to be corrected |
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
- `kind`: `inPlay` (ball hit into play, outs included) or `live` (steal, wild pitch, passed ball, pickoff): the
  director must cut to wide. `walk` or `unsure`: either is fine. Pitches with no action need no entry.
- `complete`: someone watched the whole clip, so any time not inside a play really was quiet. A cut to wide there
  is a false cut.
- `pitches`: every pitch, at the moment the ball reaches the plate (into the mitt, off the bat, past the catcher).
  `kind: "warmup"` = a pitch with no batter. `from: "detector"` = accepted from the pitch detector's proposal
  rather than marked by hand (left out when measuring the detector's timing). `pitchesComplete`: every pitch in
  the clip is marked, so a detector pitch that matches none is a false one.

### The labelling page

Double-click `Tools/Bench/Label.command` in Finder (or run `python3 Tools/Bench/label.py`). It opens the page in
the browser; leave the Terminal window open while you work. Pick a clip from the list at the top: the video, its
ground truth and the pitch detector's proposals load by themselves, and it starts where you left off. **Every
change is saved a moment later** into `Tools/Bench/truth/<clip>.json` (the status line says when). `Z` undoes.
The list shows each clip's progress; clips not downloaded yet are greyed out (`Tools/Bench/fetch.sh <name>`).

A clip with no ground truth yet starts from a draft: each stretch the newest bench run spent on the wide camera,
as a play marked "to check" (what `draft.py` does by hand).

Two passes per clip work best:

1. **Pitches**, at 1.5× or 2× with the sound on: `P` at each pitch (the pop of the mitt, the crack of the bat).
   The time is moved back for your reaction. To fix one, pause on the right frame (`,` `.` step one frame) and
   press `P` again: a pitch within 0.6 s is moved, not doubled. `W` = a warm-up pitch, `X` deletes the nearest.
   If the detector has run, its pitches show as grey ticks under yours: `N` jumps to the next one you haven't
   checked, `A` accepts it, `M` jumps to a pitch it missed (red). Tick *Marked every pitch* at the end.
2. **Plays**, at 3×. A 10-minute clip takes about 4 minutes. Fix each proposed play (`Enter` when it's right,
   `1`–`4` for the kind, `E` to set the end, delete false ones), add the plays the director missed (`S` at the
   moment of contact), and tick *Watched the whole clip for plays*.

Then commit the truth files and run the bench again (it only re-scores).

Until "I watched the whole clip" is ticked, plays still marked "to check" are left out of the score, so an
unchecked draft doesn't score the director against itself. Once it's ticked, every play left in the file counts as
confirmed.

## Scoring (`directorlab score`)

- **Caught**: the director was on the wide camera at some point between 1 s before the play's start and its end.
- **Cut to wide**: seconds from the play's start to the cut (0 if it was already wide).
- **Back to zoom**: seconds from the play's end to the next cut back (negative = it left while the play was on).
- **False cut**: a cut to wide not within 1 s before to 2 s after any labelled play, `walk` and `unsure` included.

## Adding a clip

Pick a stretch of live play, 10 minutes, from a camera unlike the ones already in the set. It must be one
continuous camera: no cuts to other angles, replays or adverts (the director decides from a single fixed view).
Check with `ffmpeg -i <video> -an -vf "select='gt(scene,0.35)',showinfo" -f null - 2>&1 | grep pts_time`: no cut
may fall inside the window (or use `check_clip.sh` below). Add a line to `clips.tsv`, then make its ground
truth as above. Saving it with `Tools/Bench/fetch.sh <name>` is optional: everything can stream.

To check a candidate without downloading it, `Tools/Bench/check_clip.sh <youtube-id> <start>` streams the
window at 360p and prints the cuts in it, how much field sound there is, and three stills to look at (cookies:
see *Files or streams*). Adding a clip changes no fingerprint: the next bench run includes it.
