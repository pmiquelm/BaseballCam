# Test bench

How the auto director is tested: a fixed set of 10-minute clips from public YouTube games, ground truth for each
(which plays happened, when they started and ended), and a ledger of results for every version of the detection
code.

| File | What it is |
| --- | --- |
| `clips.tsv` | The test set: clip name, YouTube id, start and length, camera |
| `split.tsv` | Which clips are for development (26) and which are kept aside for a fair test (6) |
| `truth/<clip>.json` | Ground truth for a clip, marked by a person |
| `bench.py` | What every tool shares: the clip list, each clip's time base, and the switch between saved files and YouTube streams |
| `scan.sh` | Runs `directorlab pitchscan` over every clip (ball candidates, motion and pitcher's pose, frame by frame) for the next pitch detector; resumable, about 20 minutes a clip |
| `clip0.tsv` | Where clip time 0 really is on YouTube, for clips saved before cuts were exact (`align.py` measures it) |
| `fetch.sh` | Saves clips into `~/DirectorLab/videos/clips/` (video is never committed); only needed to work from files |
| `check_clip.sh` | Checks a candidate clip by streaming it: camera cuts, field sound, three stills |
| `pitches.py` | The pitch detector prototype and its score (see `docs/briefs/pitch-detector.md`) |
| `signals.py`, `signal_models.json` | The detector's learned signals (the pitcher's delivery, the ball's path, the pop) and what they learned from the marked clips: see *The learned signals* |
| `ideas.py`, `idea_models.json` | Options on top of those signals, each a switch: see *Options, and rescoring them all* |
| `history.py` | Scores every recorded run again on the current marks; `rescore.sh` runs it |
| `mound.py` | Finds the pitcher from the whole clip, for the pitch scans |
| `live.py` | Reads and scores clips as a live game would, with nothing known from later: see *Judged live* |
| `versions.json` | The versions' names and which code ids and recorded runs they are: see *Versions* |
| `cost.py`, `costs.json` | What each version costs to run, and whether a phone could: see *What it costs to run* |
| `rescore.sh` | One command: learns again and scores every option live, for the results page (`--whole`: with the whole clip known) |
| `pitch_results.jsonl`, `pitches.html` | History of the pitch detector's scores, one line per run, clip and criterion (delivery, ball, pop, the older sound and vision, radar, combined), each within ±0.25, ±0.5 and ±2 s, added by `pitches.py --record "what changed"`; shown on the labeller's *Pitch results* page (http://127.0.0.1:8765/pitches): per video, across videos, and over time |
| `build_site.py` | Makes the copies of that page and of the labelling page on https://pmiquelm.github.io/BaseballCam/ and https://pmiquelm.github.io/BaseballCam/label/, to use from any device. `.github/workflows/results-page.yml` publishes them when recorded results reach a pull request or `main` (runs that are only on a branch are included) |
| `plays.py`, `play_model.json` | Learns which pitches lead to a play worth the wide shot: see *Opening wide after a pitch* |
| `run.sh` | Runs the director over every clip, scores it, writes `docs/TestResults.md` |
| `ledger.py` | Writes one run into `docs/TestResults.md` (called by `run.sh`) |
| `Label.command`, `label.py`, `label.html` | The labelling page: pick a clip, label, everything saves itself. The same page is online: see *On the phone* |
| `auto_labels.json` | What the online page's Compare shows from the bench runs (the director's wide shots, when a pitch is plausible); `label.py --export` writes it on the Mac that has them |

**Writing the live detector again elsewhere (Swift):** `docs/briefs/live-port.md` goes through V4 Lite and V4 Full step by step, and
`portcheck.py` compares another program's numbers with the Python's, on a made-up game (`portcheck/invented.json.gz`).

**These files are also in the app:** `idea_models.json`, `truth/` and `video_model/` are packed into it (`project.yml`), for the pitch detector
and its speed test. `build.yml` ignores this folder, so a change to them alone makes no new build: put a new model in a change that builds.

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

### On the phone

https://pmiquelm.github.io/BaseballCam/label/ is this same page, published (`build_site.py`): there is one `label.html`, and a
phone gets another layout of the same controls. Differences, because no Mac is behind it:

- **Video** comes from YouTube, except on a computer that has the clips saved: *Use saved videos* there and picking
  `DirectorLab/videos/clips` plays those files (they are read in the browser, nothing is uploaded), and clips that aren't
  there still play from YouTube. Chrome remembers the folder; Safari asks again at every visit. YouTube's player stops on the exact frame asked for (checked in a computer browser, on a
  60 fps clip), so fine-tuning works on it directly. Two clips, edR and xXKA, only play from saved files: their owners don't allow playing them
  outside YouTube.
- **Saving**: marks are kept on the device at once and committed to `main` half a minute after the last change, when changing
  clip and when leaving the page. That needs a GitHub key made once per device (tap the status line at the top): a
  fine-grained token for this repository only, with *Contents: read and write*. It is kept in that browser only. If the
  same clip was marked elsewhere meanwhile, both sets of marks are kept. On a Mac, pull before labelling and push after.
- **Compare** shows the recorded runs, and what `python3 Tools/Bench/label.py --export` last wrote into `auto_labels.json`.
- On the picture: tap plays and pauses, pinch zooms. Drag the strip under it to move through time, frame by frame in *Exact*.

**Links to a moment**: `https://pmiquelm.github.io/BaseballCam/label/?clip=EHYt&t=1:23.4` opens a clip at that time (clip time,
as `m:ss.s` or seconds). `&tab=exact` (or `plays`, `compare`) picks the phone's tab, `&compare=1` shows the detectors. The same
works on the Mac's page. *Copy link* makes one.

A test clip (`split.tsv`) shows nothing in Compare, on either page, until every pitch in it is marked.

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

Every clip is scored by models learned without it, so its own marks never help its score. Only exact marks (`snapped`) make ±0.5 s a fair test: the others can be a second or more off,
so the results page tags a clip without them *loose marks*. Every marked pitch has been exact since Dec 30. A warm-up mark that isn't exact covers
2 s: a detection there isn't counted as false.

### Versions

`versions.json` maps these names to code ids and to the runs recorded under them; the results page reads it. A score always also says **live** or
**whole clip**. A new approach that becomes a real version takes the next number; an experiment keeps a plain description.

| Version | Code id | What it is | Live | Whole clip |
|---|---|---|---|---|
| V1 Rules | `scored` | Hand-set rules: a sharp sound after movement on the mound | 110, 123 | 129, 83 |
| V2 Signals | `fused`, before `mound.py` | Learned signals: delivery, ball and pop | not scored | 165, 41 |
| V3 Pitcher | `fused`, with `mound.py` | V2 that finds the pitcher itself | 181, 36 | 202, 22 |
| V4 Lite | `plate` | V3 plus batter, catcher and umpire | 186, 26 | 204, 12 |
| V4 Full | `fine+ball2+plate` | V4 Lite, the pitcher's body 30 times a second, a second ball finder | 187, 24 | 202, 13 |
| **V5** (the default from Jan 1, 2027) | `video` | V4 Lite without the bodies at the plate, plus a small video model; Swift only. The app still calls it *V4 Lite + video* | **193, 10.5** of 213, Swift | not scored |

Found and false of 212 within 0.5 s, from the Python version except V5. In Swift, under the stricter live rule and of 213: V4 Lite 182.5, 57 and V4 Full 190, 62. The whole-clip scores of V1 to V3 and V4 Lite are from the runs of Dec 31, 00:46 and 05:20, with the models of those runs, V4 Full's with today's models.

V4 Lite and V4 Full are frozen, random draws included: a Swift port is checked against them number by number. New ideas become separate options.

**The Swift detector** (`BaseballCam/Shared`) is the one in the app, and the only one scored from Dec 31 on. `swift_runs.py "what changed" --shifts 1` plays the
clips through it and records V4 Lite, V4 Full and V5. Each clip is read twice, as filmed and without its first frame, because a few calls
always change with the frames the readings fall on. The results page shows the average and both values. `costs-swift.json` holds its compute times.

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

It scans labelled clips that still need it, learns every model again, scores every option live on every
labelled clip within 0.25, 0.5 and 2 s, and adds the run to the results page, in the table *Every option compared*. A clip
may have only some exact marks: the exact ones teach and are scored on their own within 0.25 and 0.5 s, and a detection
near a loose one counts neither way there. With `--trial` first, everything goes to a throwaway folder. To try options
with the whole clip known: `python3 Tools/Bench/ideas.py tune plate ball2+plate`.

**Chance.** Learning starts from random draws: the order of the examples, and which moments without a pitch are used. So
everything is learned six times and averaged (`ORDERS` in `signals.py`), the delivery models after each has adapted to the
clip, since adapting magnifies small differences. That steadies the results but doesn't remove chance: another set of draws
(`ORDER_SET=1 Tools/Bench/rescore.sh --trial "other orders"`) still moves an option by up to about 5 pitches of 170. On an M4 iMac
learning takes about 75 minutes, reading ten new clips live an hour or two, scoring about 15 minutes.

**When the marks change**, `rescore.sh` also scores every earlier run again (`history.py`), so the results page compares all
runs on the same marks and says which. Only the scoring is new: an old run keeps its detections, from models learned on the
marks of its day. A clip marked later isn't in the older runs, so runs are compared only on the clips they share. So scores written down earlier, in `docs/AlgorithmEvolution.md` for example, differ from the page's.

### Judged live

Since Dec 31, 2026 a clip is scored the way a game would show it (`live.py`): every step may use only what came before the moment it
decides, a call comes at most 2.5 s after the ball reached the plate (the stream runs 5 s behind), and it can't be taken back. Learning may
use other clips whole. That holds for the camera's movement, who the pitcher is, how loud or bright things usually are, how far ball and sound
can be trusted, and what the clip's own deliveries teach. Pitches before the detector is ready count as missed.

```bash
python3 Tools/Bench/live.py prepare          # reads the clips so, once; kept in ~/DirectorLab/bench/live
python3 Tools/Bench/live.py score plate      # any option, from those notes: minutes, no video read again
python3 Tools/Bench/live.py check Tke plate  # the proof: cut the clip short, and every call up to there must stay the same
```

`check` cuts at 47, 152 and 333 s. V4 Full, V4 Lite and V3 Pitcher pass on Tke, zRQc, keR0 and elON, and V4 Full on SDBM.

All ten marked clips are used for development now, always scored by models that never saw the clip. **The clips kept aside are 7pFP, S3Cg, eG63,
gWPd, n-yl and xgf2**: nobody looks at detections on them or chooses anything by them, so marks there make the next fair test.

**Live, the run of Dec 31, 12:35**, 212 pitches in 10 clips, within 0.5 s. Average and worst camera are F1: 100% is every pitch found and nothing false.
Compute is minutes of an M4 iMac to read 10 minutes of video.

| | Found | False | Average camera | Worst camera | Without the first minute (194) | Compute |
|---|---|---|---|---|---|---|
| **V4 Full** (`fine+ball2+plate`, the default then) | **187** | **24** | 87% | 48% SDBM | 178, 20 | 9.6 |
| **V4 Lite** (`plate`) | 186 | 26 | 87% | 50% SDBM | 178, 18 | 8.6 |
| V3 + second ball finder (`ball2`) | 184 | 34 | 84% | 46% SDBM | 177, 25 | 8.3 |
| **V3 Pitcher** (`fused`) | 181 | 36 | 83% | 46% SDBM | 174, 26 | 8.1 |
| V3 + 30 bodies a second, second ball finder (`fine+ball2`) | 179 | 44 | 81% | 46% SDBM | 172, 36 | 9.1 |
| V3 + 30 bodies a second (`fine`) | 176 | 43 | 81% | 46% SDBM | 169, 35 | 8.9 |
| `delivery` alone | 171 | 35 | 81% | 48% SDBM | 162, 30 | 8.1 |
| `pop` alone | 115 | 128 | 51% | 0% SDBM | 106, 124 | under 0.1 |
| **V1 Rules** (`scored`) | 110 | 123 | 50% | 0% SDBM | 99, 115 | 7.6 |
| `ball` alone | 91 | 109 | 41% | 0% edR | 84, 101 | 7.6 |
| `@plate`: the plate alone | 69 | 155 | 31% | 11% zRQc | 64, 146 | 8.6 |

| Clip | V4 Full, live | V4 Full, whole clip |
|---|---|---|
| keR0 (18) | 18, 1 | 18, 1 |
| Tke (19) | 18, 0 | 19, 0 |
| QmSA (26) | 25, 1 | 26, 1 |
| h3fV (25) | 22, 3 | 25, 0 |
| zRQc (18) | 16, 2 | 16, 4 |
| elON (20) | 14, 7 | 20, 2 |
| edR (24) | 22, 0 | 19, 1 |
| EHYt (23) | 23, 0 | 23, 0 |
| SDBM (17) | 8, 8 | 14, 3 |
| 4uVR (22) | 21, 2 | 22, 1 |
| **All (212)** | **187, 24** | **202, 13** |

The whole-clip column uses the same models. Of the 25 pitches missed live, 6 come before the pitcher is known, and 2 of elON's are called just over
0.5 s off. Every idea tried on the way, kept or not, is in [PitchDetectorLog.md](../../docs/PitchDetectorLog.md); whole-clip scores stay on the
results page, labelled so.

### What it costs to run

It has to run on an iPhone 18 Pro through a whole game, next to filming with two cameras, encoding, streaming and the director's own analysis.
`cost.py` times every step by itself on Tke and 4uVR and writes `costs.json`; each recorded live run keeps the cost of what it uses, and the
results page shows it. Until there are numbers from a phone, benchmark scores say pitch detection may take **2 minutes of an M4 iMac per 10
minutes of video, 1 to be comfortable**: up to 1 "fits", up to 2 "tight", more "too heavy".

| Step, minutes per 10 minutes of video | Tke (720p50) | 4uVR (1080p60) |
|---|---|---|
| Balls and motion, decoding included | 0.7 | 0.8 |
| The pitcher's body, 10 / 30 times a second | 0.5 / 1.2 | 0.5 / 1.4 |
| Bodies at the plate, 10 times a second | 0.4 | 0.5 |
| Second ball finder | 0.2 | 0.2 |
| Camera movement | 0.2 | 0.3 |
| Looking for everybody, every 3 s | 2.2 | 2.4 |
| Following every place the pitcher could stand, 5 times a second | 3.3 (9 places) | 5.4 (13) |
| Sound | under 0.1 | under 0.1 |
| First analysis: the app does it anyway, so not counted | 1.9 | 2.0 |

Two thirds of V4 Full's cost is finding out who the pitcher is.

## Opening wide after a pitch (`directorlab plays`)

`plays.py train` learns which pitches lead to a play, from the marked pitches and plays and a bench run's analyses, and writes
`play_model.json` (in the app too): one model for the app, and one for each clip that never saw it. `directorlab plays` plays the
clips through the Swift director that uses it, with V5's calls at the moment they were made, next to today's director:

```bash
python3 Tools/Bench/plays.py train --check
Tools/directorlab plays ~/DirectorLab/bench/runs/<run> --calls ~/DirectorLab/bench/swift/<run>/video
```

Jan 1, 2027, V5's calls of 20270101-024350 on both readings, today's director (`f4da92e41f`) on the same analyses:

| | In play (35) | Steals (7) | Wild pitches (3) | Pickoffs (8) | False cuts | Cut after the marked start |
|---|---|---|---|---|---|---|
| **Once per pitch** | **32** | 1.5 | 2 | 2 | **10** | 1.0 s |
| Today's director | 25 | 3 | 1 | 1 | 21 | 1.6 s |

Jan 2, 2027, without the old director: no cuts of its before the first pitch, and the pitches and people from `FieldSight`, which looks at
the field for the app in this mode (PR 61). Averages of both readings; each play model never saw the clip. A plan
`<every>-<whole>-<mound>-<plate>` says at which of 10 readings a second people are looked for, and at which of those looks where. `s-`: everything
at every reading while the pitcher is searched.

| Analysis | Pitches found (212) | False | Plays (45) | False cuts | Analysis + detector, s per 10 min: QmSA (4K) | Tke (720p) |
|---|---|---|---|---|---|---|
| The old one | 192 | 10.5 | 34.5 | 8 | 227 | 191 |
| **1-1-1-1**, the app's | **190** | **10.5** | **34.5** | **7.5** | **282** | **139** |
| s-2-2-1-1, when the phone is hot | 189.5 | 10.5 | 31.5 | 7.5 | 181 | 96 |
| 2-1-1-1 | 182.5 | 12 | 31.5 | 9.5 | | |
| 2-2-1-1 | 179 | 13 | 33 | 9.5 | 174 | 93 |

Each plan is judged with the play model trained on its own looks; the app has the one of 1-1-1-1. Fewer looks make the pitcher search settle later, which loses pitches; `s-` repairs that. Looking closely while more moves than usual didn't
bring the plays back (31.5 at a cost between the two). The two readings of one plan differ on 3 to 7 plays, so 2 or 3 plays may be chance.
On QmSA the app's plan costs more than the old analysis. To repeat it (one folder per reading):

```bash
Tools/directorlab speedtest <clip>.mp4 --detector video --rule field=1-1-1-1 --out <folder>/<clip>.json   # also leaves <clip>.json.field.jsonl
python3 Tools/Bench/plays.py train --field <folder0>,<folder1>
Tools/directorlab plays ~/DirectorLab/bench/runs/<run> --calls <folder0>,<folder1>
```

In the run of Jan 1, `--cut 0.2` gives 37 of the 45 and 16 false, `--cut 0.5` 31 and 7. Starts are marked about 0.8 s before contact, so a cut right
at contact shows as about 1 s. These ten clips also chose what to look at and how the rules work, so the fair test is a clip marked later.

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
