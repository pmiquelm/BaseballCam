# Porting the live pitch detector (V4 Lite and V4 Full)

What the lab's Python does, in order, for whoever writes it again in Swift. The code is the reference: this says where each step is,
how often it runs, what it keeps and what the file formats are. `V4 Lite` is the code id `plate`, `V4 Full` is `fine+ball2+plate`.
Both are frozen: new ideas come in as separate options, and the seeds and the order of the random draws don't change without a word
to whoever ports them.

**The Swift is the reference now** (Dec 31, 2026): `BaseballCam/Shared/Pitch*.swift` is what the phone runs and what every score comes from.
The Python below is where V4 Lite and V4 Full came from. Where the two differ, *What the Swift does otherwise* says so.

## Files

| What | Where |
|---|---|
| The live rules, the order of things, the calls | `Tools/Bench/live.py` |
| Delivery, ball, sound, mixing, learning (`fit`, `adapted`) | `Tools/Bench/signals.py` (`S.` in live.py) |
| The plate, what the clip teaches (`lessons`), options | `Tools/Bench/ideas.py` |
| Finding the pitcher | `Tools/Bench/mound.py` |
| Sound envelope and onsets, `is_plausible`'s constants | `Tools/Bench/pitches.py` |
| Reading the picture | `Tools/DirectorLabSources/PitchScan.swift` (camera moves: `cameraPlaces`) |
| Models | `Tools/Bench/idea_models.json`; `Tools/Bench/signal_models.json` only for finding the pitcher |

In both model files use `"all"` (`"without"` holds the ones that never saw a clip, for scoring that clip). A model is `{"w", "b"}`:
score = w · features + b. `delivery:*` also has `each`, the six it is the average of, which the learning needs. A ball model also has
`flight`, a w without b for when the ball arrives.

| | V4 Lite | V4 Full |
|---|---|---|
| Delivery and windup model | `delivery:scan`, `windup:scan` | `delivery:fine`, `windup:fine` |
| Pitcher's poses used | every 3rd one found (10 a second) | every one (30 a second), each joint the median of three (`steadier`) |
| Ball lists and models | `b` with `ball:scan` | `b` with `ball:wide`, and `c` with `ball:quiet` |
| Mixing | `fused:plate` | `fused:fine+ball2+plate` |
| Sound, plate | `pop`, `plate` | the same |

V4 Lite never uses `c`, so it can skip that finder. "Every 3rd one found" counts poses that Vision returned, not frames.

## What the Swift does otherwise

**Nothing is read back.** A place is read from the moment the search follows it, and a region from the moment it's chosen, as on a phone. The Python
had already read both from the clip's first second, and its scores are slightly generous for it.

**The search** (`PitcherSearch`, instead of step 3):
1. It looks for everybody in the whole picture at 5, 15 and 25 s, then every 30 s. A look counts from when it's done, and no call waits for it.
2. Up to 6 likely places are followed: motion in every frame, a body 5 times a second.
3. At 10 and 20 s it takes the app's own pitcher. From 30 s, every 30 s, the place with the best grade: how clear its deliveries are × how much of
   the time somebody is there + 4 × how often a sharp sound follows + 2 × the share of looks it was seen in, + 1 near the app's pitcher, + 0.5 if it's in use.
   With the video model also 2 × the mean of its three clearest moments there, each plus 1 and between 0 and 5.
4. It stops at a grade of 5 from 60 s on, at the latest after 660 s, and lets go of what it followed.
5. It begins again when the camera shows another view, or after 5 minutes without a call. Another view is five looks in a row, 2 s apart, that don't
   match the first picture but match each other. In a view it had before, it goes on with the place it found there after two looks.

**A new region in the middle of a game.**
- *Readings*: none are carried over from the old region. If the search already followed the new place, its motion and bodies are, from when it began to.
- *Learning*: the pitcher's and the clip's lessons start from those readings. No call is made until there are 10 s of them.
- *Pending calls*: the old region is read 3 s more, so a pitch that was under way is still judged by it. Nothing called is taken back.

**Memory**: the last 660 s are kept, older readings go.

**V4 Lite + video** (`PitchNet`): V4 Lite without the bodies at the plate, plus a small network that sees two little pictures, the mound (80 x 64) and the plate
(72 x 72), 15 times a second. It judges a moment 1.6 s later. Its number is mixed with V4 Lite's (`mix.json`).

## 1. Read all the time

All positions are fractions of the frame, x right and y down, from the top left. A body is 15 joints as x, y, confidence, in the order nose,
neck, right shoulder, elbow, wrist, left shoulder, elbow, wrist, root, right hip, knee, ankle, left hip, knee, ankle; a joint Vision gives
0.1 or less is -1, -1, 0. Joints count from confidence 0.2 up.

- **The app's own analysis**, 10 a second: which of umpire, batter and catcher are at the plate (`r`), and everybody's box with its role
  (`b`: P, B, C, U, F). File `analysis.jsonl`.
- **Everybody in the picture**, every 3 s, one people detection on the whole frame. File `people.jsonl`.
- **Has the camera moved?** One small picture every 2 s against the first. `moves_from`: the median of three such looks must be more than 0.01
  away from the place in use, and counts from 0.5 s after the last look. Everything in step 4 is then shifted by it (`o`).
- **Sound**, 16 kHz mono: `envelope`, 100 values a second, 1 to 6 kHz in dB. `audio_onsets(env, 4.5, 8.0)`: sharp rises. `spectra`: the
  features of each. The background is the median of 2 s *around* a moment and is worked out every 0.25 s, so an onset is complete 1.5 s later.

## 2. When things are decided

- `LEARN`: 0, 20, 40, 60, 90, 120 s, then every minute to 600. Everything learned from the clip is learned again then, from what came before.
  A new region starts a block too. Between two such moments nothing learned changes.
- `FIRST`, 10 and 20 s: the region comes from the analysis's own pitcher, the median P box, if it has one.
- `CHOOSE`, every 30 s from 30 s: the pitcher's place is judged again (step 3).
- A pitch at t is called at t + `DECIDE` (2.2 s). Nothing later than that is used, and nothing said is taken back.

## 3. Where the pitcher is (`Clip._choose`)

1. `mound.places`: groups everybody seen so far into places, most used first. `mound.tries`: the likeliest few that are farther than the plate.
2. Each is followed from the start: 5 poses a second and the motion in its box (`places/*.jsonl`).
3. `mound.evidence` and `grade`: how much its clearest deliveries look like deliveries (the `delivery` model of `signal_models.json`), how often a
   sharp sound follows them, how much of the time somebody is there, a point for the analysis's own pitcher. The best wins; the one in use
   gets `STAY`, 0.5.
4. `mound.regions`: the three boxes below. They only change if they differ enough (`same_view`).

**Where the lab is kinder than a phone.** The lab has already read the followed places, and the region that is chosen, from the clip's
first second. A phone starts reading a place when it is first tried, and a region when it is chosen. It never sees the future either way,
but the lab knows more of the past. How much that is worth is being measured.

## 4. Read in the region (`PitchScan.run`, `wide`)

| Box | Around | Size read | What | How often |
|---|---|---|---|---|
| mound | the pitcher: 0.9 heights to each side, 0.35 above, 0.25 below | up to 96 px wide, grey | `m`: motion: mean change, its centre x and y, top half, bottom half | every frame |
| mound | | full resolution crop | `j`: the body nearest the box's centre | 30 a second |
| plate | batter, catcher and umpire's median boxes and a margin | up to 96 px wide, grey | `p`: motion: all, top, bottom | every frame |
| plate | | full resolution crop | `q`: every body with 6 joints or more | 10 a second |
| corridor | from above the pitcher to the plate | up to 720 px wide, grey | `b`: up to 12 blobs that changed against both of the last two frames | every frame |
| corridor | | | `c`: up to 24 blobs that differ from the pixel's own last 0.25 s by 5 times its usual noise | every frame, V4 Full |

A blob is x, y, area in pixels, peak difference, elongation, score. `g` marks a frame where most of the corridor changed at once: its `m`,
`p` and blobs are left out. State kept: three frames of each grey picture, and for `c` two floats a pixel. A camera move clears all of it.
The first line of a scan is a header: `fps`, `size`, `regions`, `pitcherHeight`.

## 5. Signals of a block (`live.part`)

`past` is the block's start. Everything "usual" below is measured before `past`. The grid is 20 values a second (`GRID`).

1. **Pitcher's channels** (`as_tracks`, then `rescaled`): nine from the pose (leg lift, knee, stride, bend, drop, lean, highest and lowest
   wrist, speed), in body heights, filled in between poses up to 0.6 s apart and otherwise the usual value; `here`, whether there was a pose;
   three from the mound's motion. Then each minus its median, over half its 10 to 90% range, kept within ±4.
2. **Delivery model bent to this pitcher** (`S.adapted`): each of the six parts, three rounds: the 10 clearest deliveries so far against the rest of
   the clip, `fit`, half and half with what it was, each over its own spread. With fewer than 10 the model stays.
3. **Delivery events** (`S.curve`, `live.events`): the model at every grid moment, from 15 moments of each channel, 2.4 s before to 0.4 s after. Its
   peaks, scored so that 0 is this clip's ordinary peak and 1 its clearest. Complete 1.6 s after.
4. **Ball** (`S.paths_in`, `scored_paths`): blobs near the pitcher's hand linked into smooth falling paths. The arrival is the path's start plus the
   `flight` estimate. Complete 0.2 s after the path's end.
5. **Pops** (`S.pops`): the sound's features through `pop`. Complete 1.5 s after.
6. **Plate** (`plate_rows`, `in_own_spread`, `likeness`): six channels (three of motion, fastest wrist, mean speed, lowest hips), 2.0 s before to 1.2 s
   after; 0 is the clip's ordinary moment, 1 its 97th percentile. `plate_at` reads it only up to 1.35 s before now.
7. **What the clip shows about its signals**: `sound_delay` (how late the pops are heard), `trust` in ball and pop (how much more often they are there
   at the clearest deliveries than by chance), `usual_place` (where he stands before a delivery, for `on_rubber`).
8. **Lessons**, from 60 s on (`ideas.lessons`): the 12 clearest pitches so far (`clearest`) teach the delivery, ball and pop models, and 3 to 7 run once
   more with them. With fewer than 5 nothing changes.

## 6. Calls

1. `live.candidates`: every event over a floor is a candidate. Around it (`S.candidates`, 0.4 s) the best event of each other signal counts, if it
   is complete in time. `S.fused` scores it: `delivery` and `support` together, or ball and pop alone where both are trusted and agree. `refine` gives the time.
   This is done twice, for 2.2 s and for 1.6 s after (`early`).
2. `live.choose`: in order of time. A candidate is called if it scores over `FUSED_MIN` (0.5), is 8 s or more after the last call, and nothing within
   the next 0.6 s already had a better `early` score.

## Random numbers

The learning in 5.2 and 5.8 draws from Python's `random.Random(seed)` (Mersenne Twister): `shuffle`, `uniform`, `choice`. Same seeds, same order:

| Where | Seed | Draws |
|---|---|---|
| `adapted_once`, part `o` | 5 + 1000 o, one generator for its three rounds | `elsewhere`: `uniform(2.5, end)`, again until it is far enough from the clearest |
| its `fit` | 1 + o | `shuffle` of all rows, each of 20 epochs |
| `lessons`, part `o` | 6 + 1000 o | `choice(step)`, 600 times |
| its `fit` | 1 + o | `shuffle`, 15 epochs |
| `lessons`, ball and pop | 1 + o, `fit` without a seed is the average of the six | `shuffle`, 15 epochs |

`o` is 0 to 5. Rows must be in the same order before the shuffle. Sums in another order change the last digits; the comparison allows 0.0002.

## Checking a port

`Tools/Bench/portcheck/invented.json.gz` is a made-up game of 135 s: ten pitches, a camera that gets bumped at 70 s, a pitcher the analysis
finds, a ball, and a mitt heard 0.4 s late. Its numbers come from a script with a fixed seed and go through the real Python. It has the inputs and, for both
versions, the regions, the sounds' features, for each block the adapted and taught weights, events, delay, trust, usual place, plate curve and
candidates, and the calls. The text at the top of `portcheck.py` says how it is laid out.

```bash
python3 Tools/Bench/portcheck.py compare Tools/Bench/portcheck/invented.json.gz results.json
```

`results.json` is the port's own `{"plate": {…}, "fine+ball2+plate": {…}}` in the same shape. It prints where the two part and ends with 1 if
they do. A part that is missing counts as different.

The first 152 s of two real clips, Tke and 4uVR, are on the iMac in `~/DirectorLab/bench/portcheck`. They are never committed.
