# Algorithm evolution: people detection, roles and the director

A log of each change to people detection, player roles and the auto director, and what it did to the tests.
Newest first. Add a row with every change that affects detection or cuts.

In two days (Nov 27–28, 2026), detection went from almost nobody (0.2 people per frame) to naming the
pitcher, catcher, umpire and batter in most frames on six different cameras. The director now catches
plays the old version missed and drops most pitch-and-swing false cuts.

## How changes are tested

- **The bench** ([Tools/Bench/README.md](../Tools/Bench/README.md)), for every change to `BaseballCam/Director/`:
  `Tools/Bench/run.sh` runs the director over ten 10-minute clips and scores it against ground truth marked by a
  person: plays caught and missed, false cuts, how late the cut to wide and how early or late the cut back.
  Each run is a row in [TestResults.md](TestResults.md), keyed by the detection code's fingerprint; CI fails a
  pull request whose fingerprint has no row. It also renders a small annotated video of every clip (480p, 3×
  speed) to watch.
- **Detection and roles** (`FrameAnalyzer`, `RoleClassifier`, tracking), while working on a change:
  `directorlab detect` samples 16 between-pitch moments per video. Each role is checked by eye on contact
  sheets: is the box on the right person? Results are written **P/C/U/B** = pitcher/catcher/umpire/batter
  right, out of 16. Cost is ms per frame on the Intel Mac; the phone is much faster, but the ratios carry over.
- **Director** (`DirectorEngine`, `GameContext`), while working on a change: `directorlab retune` replays a
  logged analysis with new rules in seconds.

Rows below Nov 30 were tested before the bench existed: on the full videos at the slices listed, cuts checked
by eye on stills, so their times are video times, not clip times.

## Test set

Public YouTube games, picked to differ in angle, height, light and lens. The list with exact clip start times is
[Tools/Bench/clips.tsv](../Tools/Bench/clips.tsv); each clip is 10 minutes from its start. Video and frames
are never committed.

| Name | YouTube id | Camera | Clip (video time) |
| --- | --- | --- | --- |
| SDBM | SDBMQAUSGys | Night, low behind the backstop | 497–1097 s |
| keR0 | keR0cS2m9LA | Day, high and far, with cutaways | 900–1500 s |
| Tke | TkeUMDakwx8 | Wide angle right behind the umpire | 600–1200 s |
| edR | edRaHp1Kv2U | Fixed fisheye, high | 1400–2000 s |
| QmSA | QmSAwPEseaE | 4K fixed wide cam behind the backstop (also used for the zoom-camera tests) | 900–1500 s |
| tgW7 | tgW7YjmGhSc | Adult league, fixed camera raised behind the backstop | 1500–2100 s |
| yfhH | yf-hHTYHRks | 4K adult league: raised fixed camera behind the backstop | 2100–2700 s |
| NwEP | NwEPB0ulI-I | 4K adult league: filming through the backstop fence | 2100–2700 s |
| h3fV | h3fVm-UKoE8 | Adult over-35: low camera right behind the plate | 2100–2700 s |
| I63g | I63g9oGAelo | Adult league, behind the netting, night under lights | 3300–3900 s |

## Timeline

| Date | Commit | Change | Effect on tests |
| --- | --- | --- | --- |
| Jan 2 | fa6c5c9 | The per-pitch trial runs without today's director: `FieldSight` looks for motion and people in its place, and `PitchDirector` makes every cut, staying on zoom until the first pitch. `PlayJudge` learned again from what `FieldSight` sees. Today's director is unchanged and still the default. | Ten marked clips, average of two readings. Pitches of 212: 190, 10.5 false (with today's analysis 192, 10.5). Plays of 45: 34.5, 7.5 false cuts (today's analysis 34.5, 8; today's director 29, 21). M4 iMac, analysis and detector for 10 minutes: QmSA 227 → 282 s, Tke 191 → 139 s. Looking for people half as often: 31.5 plays. |
| Jan 1 | 818f1aa | Opening wide is decided once per pitch (`PitchDirector`, `PlayJudge`), a trial that is off by default: 2.5 s after each pitch V5 calls, a small model on how people move says if there's a play. Today's director is unchanged and still cuts until the first pitch is called. | Ten marked clips, each by a model that never saw it, V5's live calls, two readings: 35.5 of 45 plays (in play 32 of 35, steals 1.5 of 7, wild pitches 2 of 3), 10 false cuts. Today's director on the same analyses: 29 of 45, 21 false. Motion of the whole picture alone and sound added little; looking longer than 2.5 to 3 s didn't help. |
| Dec 30 | a1f2354 | Pitch detector prototype: three signals learned from the exact marks (`Tools/Bench/signals.py`) and put together as the new default, `fused`. Delivery: the pitcher's pose and mound motion over 2.4 s, adapted to each clip's pitcher. Ball: moving dots linked into one path from the hand to the plate. Pop: spectrum of each sharp sound. Ball and sound weigh as much as they agree with the clip's clearest deliveries, and the sound's delay is measured the same way. A ball arriving with a pop is a pitch even if the delivery wasn't recognised. | Now scored within ±0.5 s, on exactly marked clips; each tuning clip by models that never saw it. Tuning (keR0, Tke, QmSA): 36 → 59 of 64 found, 33 → 6 extra, median error 0.13 → 0.05 s. Held out (edR): 17 → 18 of 25, 9 → 1 extra, 0.46 → 0.04 s; within ±0.25 s 1 → 18. Loosely marked clips, ±2 s: tuning (h3fV, zRQc) 32 → 42 of 43, 6 → 4 extra; held out (EHYt, SDBM) 15 → 32 of 40, 1 → 4 extra. Alone, tuning ±0.5 s: delivery 46 found, 5 extra; ball 36, 8; pop 31, 60. Without delivery 38, 2; without ball 52, 8; without pop 49, 4. The ball can't be followed on keR0, zRQc, edR, EHYt or SDBM; on edR and EHYt leaving it out would have found 2 more each. The 95% goal is met on keR0 and Tke only. |
| Dec 30 | 5f887e4 | Pitch detector prototype: seven options on top of `fused`, all off by default (`Tools/Bench/ideas.py`), and one command that learns and scores them all again (`rescore.sh`). A second scan follows the camera when it moves (matching the background), tracks bodies 30 times a second and at the plate, and finds the ball against each pixel's own noise. Also: a second look taught by the clip's own clearest pitches, the same looking only back, and the best whole sequence by the usual gaps. | Tuning clips only, each by models that never saw it; held-out clips scanned but not scored. Exact marks ±0.5 s, then loose ones ±2 s: `fused` 59 of 64 with 6 extra, 42 of 43 with 4. Best mix (30 poses, ball finder, plate, learning) 63 with 4, 42 with 2: the two missing marks lie at or past the clip's end. The same looking only back: 62 with 6, 41 with 3. No single option gains more than noise, and the mix is the best of about 40 variants, so new marks are the real test. The first version followed the pitcher's label instead of the camera and lost 5 pitches on zRQc when an umpire was labelled. |
| Dec 30 | dd9a7d9 | No change to the detector: every option learned and scored again on corrected marks (zRQc, QmSA, Tke), with the first look at the options on the held-out clips. | Found, false. Tuning exact ±0.5 s (63), then loose ±2 s (43): `fused` 56, 5 and 43, 2; best mix (30 poses, ball finder, plate, learning) 63, 2 and 43, 2. Held out, edR ±0.5 s (24) / EHYt ±2 s (23) / SDBM ±2 s (17): `fused` 20, 0 / 21, 0 / 9, 10; best mix 19, 2 / 23, 0 / 15, 3; the same without learning 24, 0 / 23, 0 / 16, 4. The random order of learning alone moves `fused` by about 5 pitches: keR0's drop from 18 to 15 is that. Over four orders the held-out clips give `fused` 48 to 53 of 64 and the mixes 57 to 63. |
| Dec 30 | 0ed60bf | Everything learned six times and averaged, to take chance out; learned and scored on 170 exact marks (all 8 clips). | Found, false within ±0.5 s, tuning (106) / held out (64). Before the learned signals 69, 38 / 32, 10; `fused` 101, 3 / 58, 8; best mix 105, 7 / 56, 6. `fused` has caught up with the mixes on the held-out clips, so it stays the default. Another set of random draws still moves a score by up to about 5. 95% goal: keR0, Tke, h3fV, EHYt met; QmSA, zRQc, edR, SDBM not. |
| Dec 31 | 1657b04 | Two more clips with exact marks: 4uVR (held out) and elON (tuning), 212 pitches in 10 clips. No change to the detector. | Fair test before learning again, found, false within ±0.5 s: `fused` 4, 20 of 22 on 4uVR and 2, 16 of 20 on elON; the older `scored` 13, 12 and 4, 9. The scan watches the wrong person on both clips. After learning again, tuning (126) / held out (86): `scored` 73, 47 / 45, 22; `fused` 102, 21 / 63, 20; best mix 108, 16 / 63, 15. On the 8 older clips `fused` and the mixes moved within chance. `fused` stays the default. |
| Dec 31 | 5b2a38e | Pitch detector prototype: the pitcher is found from the whole clip (`mound.py`) instead of taken from the analysis; a pitch is plausible with two of umpire, batter and catcher in place; what happens at the plate helps to choose the ten deliveries that teach each clip's pitcher; the pitcher's usual spot on the mound counts. `follow`, `learn` and `rhythm` removed. | Right pitcher on 31 of 32 clips by eye, was 27. Found, false within ±0.5 s, tuning (126) / held out (86, scored once): `fused` 102, 21 / 63, 20 → 121, 9 / 81, 13; best mix 108, 16 / 63, 15 → 126, 7 / 80, 11. Six unmarked cameras judged by eye: 92 → 114 of 116, false 35 → 23. SDBM got worse: 15, 2 → 14, 9. `fused` stays the default until the owner decides; `fine+ball2+plate` is proposed. Every idea tried: [PitchDetectorLog.md](PitchDetectorLog.md). |
| Dec 31 | c945b2a | Pitch detector prototype: the best mix (30 poses a second, second ball finder, plate) is the default, `best`. Clips without the wide scan fall back to `fused`, the default until now. | The same scores as in the row above, now under Combined: 206 of 212 with 18 false (tuning 126, 7; held out 80, 11). |
| Dec 31 | ccae523 | Pitch detector prototype: `mound.py live` replays finding the pitcher from the past only; `live` takes his sizes from the past too. No change to the other options. | Right place from 60 s on for all 6 marked tuning clips and 18 of 20 tuning clips in all. `live` on tuning (126), ±0.5 s: 126, 10 → 125, 12; 116 found without the first minute. Held-out clips not scored again. |
| Dec 31 | 8adea07 | Pitch detector prototype: judged live (`Tools/Bench/live.py`). Every step uses only what came before, a call comes at most 2.5 s after the ball and stays. Models learned with all ten marked clips, each clip scored without itself. The compute time of every step is measured (`cost.py`). No change to what the options do; the default stays. | Found, false within ±0.5 s of 212: V4 Full (`fine+ball2+plate`, the default) 187, 24 live (202, 13 with the whole clip); without the first minute 178, 20 of 194. V4 Lite (`plate`) 186, 26; V3 Pitcher (`fused`) 181, 36; V1 Rules (`scored`) 110, 123. Names: `Tools/Bench/versions.json`. Average camera 87%, worst 48% (SDBM). Calls typically 2.2 s after the ball. Default 9.6 min of an M4 iMac per 10 min of video, 6.6 of them to find the pitcher; a phone can spare an estimated 1 to 2. |
| Dec 31 | 436b816 | Pitch detector in Swift, end to end (`BaseballCam/Shared`: pitcher search, live rule, readings), and the only one scored from here on; the Python version trains and compares. *Strict* live rule: a place knows only what was read there since it was first followed, and is silent until that is 10 s. New in the lab: a small video model of mound and plate, alone or weighed with the other signals. | Found, false within ±0.5 s of 212, live: V4 Full 174, 55; V4 Lite 170, 60 (the Python version's 187, 24 and 186, 26 were slightly generous: it read a new place back to the start). V4 Lite + video model 180, 15, average camera 88%, worst 76%: candidate for V5, compute time still to be measured. Limits of that score: `docs/PitchDetectorLog.md`. |
| Dec 31 | 8ef173f | Pitcher search in Swift: looks for everybody in the whole picture at 5, 15 and 25 s and every 30 s, follows up to 6 places, and stops once the place's grade is 5, from 60 s on. | Found, false within ±0.5 s of 212, live: V4 Lite 170, 60 → 176, 48; V4 Full 174, 55 → 182, 50; V4 Lite + video 189, 12. All ten clips stop searching after 1 to 2.5 minutes. |
| Dec 31 | 9973621 | V4 Lite + video runs in the app (0e72a3b), without the bodies at the plate (2ce2c64); no call waits for the look for everybody; a lower camera resolution doesn't start the game over. The build for the phone test. | 190, 13. Work for 10 minutes of video on the M4 iMac: Tke 123 → 73 s, elON 161 → 112 s; limit 120. |
| Dec 31 | df7648a | The search begins again when the camera shows another view, or after 5 minutes without a call; in a view it knows it goes on at once (e6242ac). Every idea is scored on two readings from here on, as filmed and shifted by one frame. | A clip joined from two cameras: 0 → 22 of 23 pitches after the change. The ten clips: 190, 12 and 182, 9; the build before 190, 13 and 183, 10. |
| Dec 31 | a7a5260 | The video model watches every place the search follows, and its three clearest moments count in the choice (155fa3b); its pictures are cut straight from the frame, 0.3 ms instead of 1.7. | 192, 12 and 188, 10: 190, 11 on average, was 186.5, 11.5. Tke 67 s, zRQc 84 s, elON 118 s. After the search 5 s a minute, was 6. |
| Dec 31 | dda75aa | The search reads only the places it still judges, at most 6. A call may come 7.5 s after the last, was 8, or sooner if it scores clearly higher. | 193, 13 and 191, 10: 192, 11.5 on average, was 190, 11. elON 118 → 84 s, its busiest minute 36 → 19 s. |
| Dec 29 | 99a9026 | Pitch detector prototype (`Tools/Bench/pitches.py`, lab only, not in the app): new default `scored` signal. Each sharp 1–6 kHz sound scores its prominence, minus half how loud the 1.5 s before it was (a pop follows a quiet wind-up), plus 2 points per doubling of mound motion in the 1.2 s before it (the delivery); one pitch per 8 s, score ≥ 22. Silent clips fall back to mound deliveries. | Scored with `--match 2` (±2 s), because the hand marks sit 0.5–1.2 s before the ball reaches the plate (checked on frames: QmSA 108.1 vs 108.8, h3fV 63.6 vs 64.6). Tuning: keR0 9/18 (28 extra, crowd noise), Tke 12/20 (1), QmSA 21/26 (0), h3fV 21/25 (1), zRQc 13/18 (4): 71%, 34 extra. Held out, run once: edR 18/25 (14 extra), EHYt 7/23 (0, wind hides the pops), SDBM 0/17 (silent; ran before the silent fallback was fixed). No camera reaches 95%. Sound alone at ±2 s: 86% found but 310 extra; mound motion alone 12%; set-up break alone 1%. A model fit on all signals, scored on each clip left out of its training, did no better (78–81% with 100–170 extra). |
| Dec 29 | 08dc10c | Pitch detector prototype: detections count only while a pitch is plausible (umpire there, pitcher on the mound, batter or catcher in place, over 2 s); lowest score kept 22 → 20. Clips where the analysis can't find the umpire or pitcher (JDiy, I63g) aren't gated. | Scored with `--match 2`. Tuning: 76 → 77 of 107 found, 34 → 30 extra. Held out: 27 → 32 of 65, 19 → 12 extra (edR 18/25, EHYt 13/23, SDBM 1/17). Sound alone, tuning: 92 → 90 found, 310 → 230 extra. Asking for umpire, batter and catcher together would hold only 36% of the marked pitches; this rule holds 93% (90% held out). |
| Nov 29 | 5937f36 | Tracker: a hidden, still person (catcher behind the umpire) is picked up again only within 1.5 body heights of where they hid, not anywhere a box appears. Roles: a catcher label under 2 s old is dropped once that person stands at full size at the plate for 0.4 s (a half-hidden batter). | Full analyses, every frame, vs the previous code: every real play kept on all five games; UZQ gains a real batter hit at 39:00.3 that was missed; keR0 adds a 2 s cut at 23:11.9, a walk (ball four, the batter jogs to first), which the old code skipped only because it had the batter labelled catcher. Tried and dropped: limiting a box's size change between frames to 1.5×. Box and pose boxes of one person differ by up to 1.7×, so it broke real batter tracks (lost Tke 10:57.9, 14:42.4, keR0 23:47.6). Dropping a new catcher label on one full-size frame lost keR0 23:47.6 (a track flipping between the overlapping catcher and batter). |
| Nov 28 | 0ba59f1 | A pitch is coming even when the batter is hidden: pitcher on the mound with catcher and umpire at the plate counts as the set-up, if a batter was seen at the plate in the last 45 s (keeps warm-ups between innings out). Reliability still needs the full set-up. | SDBM (fresh analysis with b25f2d2's roles): 11:29.7 hit caught again; before, its "set-up" had come from the catcher mislabelled batter, which b25f2d2 fixed. keR0, Tke, edR unchanged; UZQ: one cut during a stoppage 4 s earlier. |
| Nov 28 | b25f2d2 | Someone who was the catcher or umpire for 2 s never becomes the batter or pitcher (the catcher standing up after a play, at the batter's depth and size). | Six-video role check, the 11 frames that changed, checked by eye: 4 better (SDBM 648.8 and Tke 540: umpire no longer "batter"; Tke 600: batter no longer "catcher"; UZQ 1919.9: crouched catcher found), 1 worse (Tke 780: standing catcher right in front of the camera now "batter"), the rest neutral. Present counts within ±2 per role. |
| Nov 28 | 996f6c9 | Plays end only when the next pitch is set up: pitcher on the mound, batter in the box, umpire behind the plate, all still for 1.5 s. Calm alone no longer ends a play, except after 30 s (stoppages). | Wide after real plays: SDBM 3–6 s → 21–26 s (9:32.6, 10:05.0, 11:29.7); keR0 23:47.6 1 → 15 s; Tke 3–11 → 12–25 s; UZQ 4 → 13–20 s; edR 2–4 → 12–22 s. edR's return-then-recut at 28:27/28:30 became one shot. A UZQ stoppage (umpires talking, warm-ups, handheld camera) stays wide 30–36 s. Requiring the catcher too was tried: all four together often never came within 60 s. Without the umpire, two real plays (keR0 23:47.6, edR 29:18.7) returned after 1–2 s. |
| Nov 28 | 358ff25 | Pitcher fielding: the pitcher sprinting off the mound for 0.5 s right after a pitch starts a play, even when the batter is hidden. | SDBM +1 real play (11:29.7, a hit with the batter hidden behind umpire and catcher); UZQ +1 real play (38:15.8). keR0, Tke, edR unchanged; no false cuts. The SDBM play returns after 3 s while the batter is still running: the runner is lost (blurred, dark), see open questions. |
| Nov 28 | e1bd6d1 | Detect people in the zoom camera's picture too; the zoom's place in the wide frame is learned from people seen in both. Optional `wideTileEvery` searches the wide frame only every Nth frame. | SDBM pitcher 10 → 15. Other cameras equal or better. Every 3rd frame: about 25% less Mac time (1600 → 1200 ms). 4K far cam: same roles at 40% less time (1097 → 641 ms). Calibration converges from a wrong guess to within 0.3% (position) and 3% (scale). Every-3rd made one SDBM cut 1.7 s late, so it stays off. |
| Nov 28 | 32fb0dc | Role-aware hindsight veto: undo a cut if the pitcher and batter stay set and nobody runs. | 7 false cuts removed (Tke 3, edR 2, UZQ 1, plus one between batters); no real play lost. SDBM, keR0 unchanged. |
| Nov 28 | 96154ae | Batter must be ≥ 0.8 batter heights from the plate to count as running; feet moving > 5 heights/s are a label jump, not a sprint. | keR0 false play at 21:26 removed; real play at 23:47.6 kept. SDBM unchanged. |
| Nov 28 | 025f52d | No umpire unless clearly bigger than the catcher (≥ 1.1×); ignore boxes cut by the frame's side. | SDBM 10/6/14/12, keR0 10/3/13/13, Tke 17/4/15/17, UZQ 12/7/12/17, edR 16/2/14/13. 5KA roles stand down (batter 3). |
| Nov 28 | 98d7c87 | Roles across cameras: multi-scale mound scan, batter height as yardstick, plate placed from its neighbours, catcher/batter size limits. Tracking through occlusion. Director uses roles (batter running = ball in play; pitcher and batter set = play over). | Tke batter 9 → 17, UZQ batter 10 → 15, keR0 catcher 1 → 4. SDBM: +2 real plays (9:32.6, 10:05.0), returns 1–1.7 s sooner. Tke +2, UZQ +1 real plays; edR returns 1–7 s sooner. One new keR0 false play (fixed in 96154ae). |
| Nov 28 | 0ffd308 | Find the people Vision misses: detect on two halves of the frame, a zoomed plate crop and pose boxes. New umpire, catcher and batter rules. Drop boxes cut by tile seams. | SDBM 0.2 → 2.6 people per frame; roles 0/0/0/0 → 8/4/16/11; 239 → 347 ms per frame. |
| Nov 28 | 549df1b | `directorlab detect`, a fast still-frame loop for detection tests. | Tooling. Baseline SDBM: 0.2 people per frame, no role right (4 "batters" were the umpire). |
| Nov 27 | ca2e023 | First automatic roles (pitcher, catcher, umpire, batter, runners). | Starting point. |
| Nov 27 | f1d4a4f | Debug view: always the wide camera, zoom crop as a rectangle, boxes around tracked people. | Tooling. |

The biggest single jump was 0ffd308. Vision's person detector finds almost nobody on a whole 1920×1080
frame, but crops about 0.4×0.5 of the frame work.

## Open questions

- [ ] `wideTileEvery=3` isn't safe yet. Full analyses of all five games: searching the wide frame every 3rd frame
  missed real plays (UZQ 38:15.8, keR0 23:47.6) and cut SDBM 9:13.3 1.7 s late. An adaptive version (every frame
  while motion was 2× its usual level or someone ran, and for 3 s after) brought those back with the old tracker,
  but after 5937f36 it still missed UZQ 38:15.8 and 39:00.3 and keR0 23:47.6. The misses start before the motion:
  roles found only by the wide pass (pitcher, batter-runner) flicker between pitches. Not committed.
- [ ] A walk looks like a hit: the batter jogs to first (keR0 23:11.9, a 2 s cut). Telling them apart needs to
  know whether the ball was hit (bat contact, fielders moving) or a slower jog.
- [ ] Speed is measured against a guessed (coasted) position after a person is hidden, so a real sprint can read
  as 7.9 heights/s and be thrown away as a label jump (SDBM 11:29). Measure from the last real sighting instead.
- [ ] Ending a play on the set-up depends on the batter being found at the plate; on cameras where the batter is
  hard to see, plays fall back to the 30 s limit.
- [ ] A catcher standing right in front of the camera (Tke 780) can still be labelled batter when their track is new.
- [ ] Catcher is the weakest role (2–7 of 16 on most cameras); a catcher fully hidden behind the umpire
  isn't found by any crop.
- [ ] With no batter at the plate, a standing catcher can be labelled batter (Tke 16:20).
- [ ] Nothing is tested on real iPhone footage yet; the zoom camera is simulated by cutting it from 4K video.

## Annotated videos

An annotated video is the `program.mov` that `--render` writes into a run's `-lab` folder. It shows the
wide camera with every person boxed and labelled, stick figures, plate and mound marks, and which camera is
on air. `summary.txt` beside it lists each cut's timecode. Renders stay on the Mac that made them (about
0.6 GB per 5 minutes); on the owner's Mac they're in `~/DirectorLab/renders/`, with the test videos, runs and
scripts alongside (see that folder's README). Any test run can be rendered from its log without re-analysis:

```
Tools/directorlab retune <run>/analysis.jsonl --render --video <source video> --start 497 --duration 300
```
