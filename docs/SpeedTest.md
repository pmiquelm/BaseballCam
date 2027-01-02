# Speed test: can the phone detect pitches live?

**Settings › Speed test** in the app runs the real live pitch detector, V4 Lite, V4 Full or V4 Lite + video, on top of everything the app does in a game.
One run gives both answers: which pitches it calls, and if the phone keeps up. The calls are only listed there; the stream doesn't show them.

It looks for the pitcher too (`PitcherSearch.swift`): people stand in a few places, the likeliest are watched at 5 looks a second, and the one
where somebody keeps making deliveries is the mound. It still picks the wrong person on some cameras for the first minutes; the scores are in
[PitchDetectorLog.md](PitchDetectorLog.md#live).

## On the phone

1. **On a saved clip, cameras filming** (the default). The clip is played at normal speed into the detector while the phone records as in a
   game, so a real game is analysed under the full load. Work that isn't done in time is left out, as it would be in a game, and counted.
   A short clip repeats; the calls listed are those of the first time through.
   Only the new system runs, and only on the clip: its own light analysis of the field (`FieldSight.swift`) instead of the old auto director,
   whichever director is chosen for games. Nothing analyses what the cameras film. Until build 270101.2314.16 the old director ran twice here,
   on the clip and on the cameras, and only the first was timed.
2. **On a saved clip, cameras off.** The same as fast as the phone can, leaving nothing out, on up to 10 minutes of the clip. For comparing with
   the iMac. Before it, Vision is timed on crops of fixed sizes on each part of the chip.
3. **On the cameras' picture.** Films as in a game and detects in the wide camera's picture, with the director chosen in Settings. Unplug the phone.
   Run *Filming only* for the same time too: the difference between the two is what the detection costs.

Every 5 seconds the tests that film note how much was done in time, the heat, the frames the cameras lost, the battery and what the app lowered
because of the heat, and how long each step took.

**Heat.** The result lists, to within 5 seconds, when the phone and its cameras got warm or hot and when the app lowered or restored something. iOS
tells only these levels (normal, warm, hot, critical), not a temperature. Then it has a line for each minute (each 2 minutes in a test of over an hour,
and so on) with the heat, the battery, the work done in time and the lost frames. The time of the pitcher's body, the video model, the field and the auto director
is there too: each does the same work every time, so if it takes longer once the phone is hot, iOS has slowed the chip down. The app lowers quality one
thing at a time, at least 45 s apart, as long as the phone is hot (`ThermalGovernor.swift`). A test with one camera says so: a game films with two. Results of older builds show all but the step times.

**Stalls.** The list also says when the app stood still (the samples came late) and when iOS asked for memory back. Lost camera frames have iOS's own
reason: *the app was busy* (the last frame wasn't dealt with yet), *no free picture memory* (too many frames held at once) or *the camera skipped*.
A clip costs work that a game doesn't have, because it must be decoded. If it falls more than 10 s behind, its score says little: use the cameras' picture.

Every result also has the detector's work minute by minute, with the heaviest minute and, while filming, the one where the least was done in time.
The average says little about the first minutes, when it also looks for the pitcher.

The auto director is listed apart from the detector: its time per look, or, on the cameras' picture, the time from a frame to its answer. The system
may start its people search on a slow part of the chip, which makes it take several times as long; compare with *People search, 480x270* on each part.

The detector needs about 10 seconds to see where the pitcher stands and 20 more to learn what is ordinary for him; it calls nothing before that,
and learns again every minute for 10 minutes. A call comes about 2.3 seconds after the ball.

**Score.** A clip with the name of a labelled one (`Tke.mp4`) also gets a score by the lab's rule: within 0.5 s of the mark, called at most 2.5 s after
the ball. It is judged by the models that never saw that clip.

Results: Copy gives a text to paste in a chat; Share sends the file (also in Files › On My iPhone › BaseballCam › SpeedTest).

## On the Mac

    Tools/directorlab speedtest <clip> --detector lite --out imac.json
    python3 Tools/Bench/speed_compare.py phone.json imac.json

It is the same code. `--live` plays the clip at normal speed into the code used while filming. Run nothing else at the same time.

## The code

| File in `BaseballCam/Shared` | What | In the lab |
|---|---|---|
| `PitchGame.swift` | reads the pictures and sound, says where the pitcher is | `PitchScan.swift` |
| `PitcherSearch.swift` | finds the pitcher | `mound.py` |
| `PitchNet.swift` | the video model (lab only so far) | – |
| `PitchReadings.swift` | saved readings, so that a clip needn't be read twice (lab only) | – |
| `PitchVision.swift` | crops, ball candidates, bodies, camera movement | shared with `PitchScan.swift` |
| `SpeedHeat.swift` | when it got hot and what that did, for the result's text | `directorlab speedtest --live` (no cameras) |
| `PitchMicrophone.swift` | sound to 16 kHz and its loudness | ffmpeg, `pitches.py` |
| `PitchSignals.swift` | the pitcher's track, the plate, ball paths, sharp sounds | `signals.py`, `ideas.py` |
| `PitchDetector.swift` | learning from the game, and the calls | `live.py` |
| `PitchMath.swift` | the learning itself, with Python's random numbers | `signals.py` |

`directorlab calls` runs the last four on readings that `live.py` saved: they make the same calls as the Python. Known differences:

- `live.py` reads a new place back from the start of the recording; here a place knows only what was read there since it was first followed, says
  nothing until that is 10 s, and learns from it at once.
- The lab reads bodies 30 times a second for V4 Lite and uses every third; the app reads 10.
- After 10 minutes it stops learning, as the lab does; the clips are that long.

## The video model

*V4 Lite + video* also cuts two small grey pictures (80×64 of the mound, 72×72 of the plate) 15 times a second and gives them to a small network that runs on the processor (`PitchNet.swift`). `Tools/Bench/video_model` holds its weights in half precision, 0.6 MB a set, 7 MB in all: `all.f16` learned from all ten marked clips, and one set for each marked clip learned without it. A marked clip that keeps its name gets its own set, so its score is fair; any other video gets `all.f16`. `mix.json` says how each set is weighed with the other signals.

## In the lab

`directorlab speedtest clip.mp4 --detector video --analysis <folder>` takes the app's own analysis from saved readings, which leaves the detector's work alone to be timed. The detector's people and body requests ask for the Neural Engine, in the app too; without that, the look for everybody ran up to 6 times slower in 5 of 8 starts. The auto director's requests do so only in the lab.
