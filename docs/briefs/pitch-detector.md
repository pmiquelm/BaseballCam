# Brief: find every pitch (DirectorLab on the Mac)

You're picking up work from a Claude Code session in the cloud. It couldn't get the test clips (YouTube refuses
downloads there), so nothing here has run on real footage yet. You're on the owner's Mac (2019 Intel, macOS 12)
with the clips, so **build it, run it, check it yourself, and iterate**. Ask the owner only for what only they can
give: pitch labels for a clip, or a judgement call.

Read this whole brief first.

## 1. Why

The auto director decides frame by frame today, from motion and player roles, with a veto to undo false cuts
(`docs/HowItWorks.md`, Part 4). The plan is to make it decide **once per pitch**: a game is a series of pitches, and
the only question is whether each one leads to something the zoom shot would miss (ball in play, steal, wild pitch).
The stream runs 5 s behind, so the director can look at ~2.5 s after each pitch before choosing, and back-date a
wide cut to the pitch.

**Where the cut lands (the owner's rule):** right after bat contact, never before. A cut to wide while the ball
is still on its way tells viewers something is about to happen: a spoiler. The pitch time you find (the ball
reaching the plate) is therefore also the cut point, so its precision matters: a crack of the bat pins it to a
few hundredths of a second; the delivery alone only roughly. Report how often your time is *later* than the
owner's and how often *earlier*: earlier is the worse error. For a steal or wild pitch (no contact), the cut
goes at the moment the ball reaches the plate too, not when the runner breaks.

That all depends on finding the pitches. **Your job is that first step only, and to measure it.** It decides whether
the per-pitch director is worth building:

- **Goal:** on most cameras in the test set, ≥ 95% of the pitches the owner marked are found within ±0.5 s, with
  few extra (false) pitches.
- If only some camera angles get there, that's a useful answer too: the per-pitch director would then only run where
  the detector is confident, with today's director underneath.

Don't change the app (`BaseballCam/Director/`, `BaseballCam/Shared/`). That changes the code fingerprint and needs a
6 h bench run. This is a lab experiment until the numbers say otherwise.

## 2. What exists

- `Tools/Bench/` (read its `README.md`): ten 10-minute test clips (`clips.tsv`, video in
  `~/DirectorLab/videos/clips/<clip>.mp4`), ground truth in `Tools/Bench/truth/<clip>.json`, bench runs in
  `~/DirectorLab/bench/runs/<fingerprint>/<clip>/` with each clip's `analysis.jsonl` (per-frame features, ~10/s).
- **The labeller**: `Tools/Bench/Label.command`. The owner marks pitches with `P` ("the moment the ball reaches the
  plate: into the mitt, off the bat, past the catcher"). They're saved in the truth file:

  ```json
  "pitchesComplete": true,
  "pitches": [ {"t": 12.31}, {"t": 33.8, "from": "detector"}, {"t": 301.05, "kind": "warmup"} ]
  ```

  `from: "detector"` = accepted from your proposal rather than marked independently: count it for found/missed,
  but leave it out of timing error. `warmup` = no batter: neither found nor extra. Only score extras when
  `pitchesComplete` is true.
- The labeller already **shows your detector's output** if you write it to
  `~/DirectorLab/bench/pitches/<clip>.json`:

  ```json
  { "clip": "SDBM", "pitches": [ {"t": 12.28, "score": 0.91, "why": "audio pop + set-up break"} ] }
  ```

  Grey ticks under the owner's, a live "found N of M, median timing" panel, and keys to jump to unchecked or missed
  pitches. Keep that format (extra fields are fine).

**Check first whether pitches are labelled.** If no truth file has `pitches`, ask the owner to mark pitches in two
or three clips with different cameras (about 10 minutes each at 1×, with the sound on) before you tune anything.
Without labels, all you can do is look at frames, and that's how the director got into trouble.

## 3. Signals to try

Use what's cheap first and measure each one alone before combining:

1. **Audio.** The ball reaching the plate is a sharp, loud, short sound: the catcher's mitt (a pop) or the bat (a
   crack). Look for onsets in a high band (roughly 1–6 kHz) that stand well above the local background, spaced like
   pitches (15–30 s apart, never < ~5 s). Many test clips have field sound; some may have none or crowd/PA noise.
   Report per clip.
2. **The set-up breaking**, from `analysis.jsonl` (`scene`: `pitcher`, `pitcherOnMound`, `pitcherSpeed`, `batter`,
   `batterAtPlate`, `batterSpeed`, ...): pitcher and batter set and still, then the pitcher moves while the batter
   stays. The pitch arrives ~0.5–1.5 s after the delivery starts. Learn that offset from the labels rather than
   guessing it.
3. **Both together:** an audio onset inside the window the set-up break predicts is a confident pitch; either alone
   is a weaker one (`score`).

Whole-frame motion near the plate may help too. Don't add Vision passes or re-run `analyze` unless the logged
features clearly can't do it: re-analysis takes hours on this Mac.

## 4. How to work

- Prototype in **Python with only the standard library** plus `~/DirectorLab/bin/ffmpeg` (for example
  `ffmpeg -i clip.mp4 -ac 1 -ar 16000 -f s16le -`). The Mac's Python is 3.8: no `match`, no `str.removeprefix`.
  Put it in `Tools/Bench/pitches.py`: run it on all clips (or named ones), write `~/DirectorLab/bench/pitches/`,
  and print a table: per clip, pitches marked / found / missed / extra, median and 90th-percentile timing error,
  plus a total. Score with the same rule as the labeller: pair each marked pitch with the nearest unused detected
  one within 0.5 s, closest pairs first.
- It must take seconds per clip, not minutes, so you can iterate.
- **Hold out clips.** Tune on the labelled clips from some cameras and check on one you didn't look at. Report both.
- Look at what you miss: for each miss and each extra, note what happened (no sound, crowd noise, catcher's throw
  back, pickoff, warm-up). Pull a frame or two with ffmpeg if it helps.
- If it works, porting it to Swift (DirectorLab first, then the app) is the next step. Not this task.

## 5. When you're done

- Commit on the branch, push, and say in the pull request (#31, or a new one if that has merged) what the numbers
  are per clip, what worked, what didn't, and what's left. Add a row to `docs/AlgorithmEvolution.md` (newest
  first, the commit id as on the branch).
- Tell the owner plainly whether the 95% goal was met, and on which cameras.
