# Pitch detector: log of ideas tried

The versions' names (V1 Rules to V4 Full) are in [Tools/Bench/README.md](../Tools/Bench/README.md#versions): below, "best mix" is V4 Full, `plate` V4 Lite, and `fused` V3 Pitcher
(V2 Signals before `mound.py`).

**Since Dec 31, 08:11 every idea is judged live** (`live.py`: nothing from later is known, calls at most 2.5 s after the ball) on all ten marked clips, 212
pitches, each by models that never saw the clip, and by what it costs to run. Those rows are in the second table, *Live*. The first table was judged
with the whole clip known:

One row per idea. Scores are found + false within 0.5 s on the six **tuning** clips (126 pitches), each judged by models that
never saw the clip. The held-out clips (edR, EHYt, SDBM, 4uVR) are scored once, at the end, and never used to choose.
"Best mix" is `fine+ball2+plate`. Two sets of random orders are given as a / b where both were run.

A second test, because the tuning clips are nearly full: six **unmarked** cameras (EmlD, ayNC, kwIR, pitv, s0SX, xXKA) where every
moment that any version proposed was looked at in pictures and judged: 116 real pitches, warm-ups included. It is only as good as that: a pitch
no version found isn't counted, and some calls behind the net of s0SX are guesses. These clips were used to choose, so they count as tuning too.

| Date | Idea | Why | Result | Kept? | Variants tried |
|---|---|---|---|---|---|
| Dec 31 | Find the pitcher from the whole clip (`mound.py`): everybody's standing places, each read as if it were the mound, scored by deliveries, sounds at the plate after them, and presence | The analysis's pitcher was wrong on 4 of 32 clips and missing on 1; on elON and 4uVR the detector watched the wrong person | elON 2+14 → 20+2. The place chosen beats the next one clearly on every marked clip | Kept | 2 (weight on presence added for ayNC, a softball clip) |
| Dec 31 | A pitch is plausible with two of umpire, batter and catcher in place; the pitcher isn't asked for | The filter dropped 13 of elON's 20 pitches where the analysis lost the pitcher | Keeps 124 of 126 marked pitches (was 105), rules out a quarter of the time (was 41%) | Kept | 14 rules compared on the tuning clips |
| Dec 31 | When two places are close, the analysis's own pitcher gets a point | On xXKA a third-base coach's spot won by a hair | xXKA right again; no other clip changes. 31 of 32 boxes right by eye, I63g (net, dusk) wrong and marked unsure | Kept | 1 |
| Dec 31 | Same, after blurring the picture so that the net disappears, or trying a grid of places on I63g and s0SX | The net hides people from the person finder | Fewer people found, no place on the grid stands out | Dropped | 3 blurs, 27 places |
| Dec 31 | Look for the pitcher in the first T seconds only | A live version can't see the whole clip | Right on 17 of 17 clips from the first 60 s, 13 of 17 from 30 s | For later | 4 lengths |
| Dec 31 | Hard negatives: the 30 best wrong moments of each clip teach what isn't a pitch | Pitchers walking about are taken for pitches | 125+7 / 125+8, against 126+8 / 126+12 | Dropped | 1 |
| Dec 31 | Sound and plate alone, for a camera without a pitcher | I63g has none | 42+34 of 126 | Dropped | 1 |
| Dec 31 | What each signal is worth: the best mix with one taken away | To know what may be missing | Without sound 125+8, without ball 125+7, without plate 125+9, without delivery 84+21 | – | – |
| Dec 31 | The pitcher stands in his usual spot 1 to 2.2 s before the pitch (`on_rubber`) | Many false ones are somebody walking over the mound | Tuning the same 126+8; unmarked cameras 91+38 → 91+37 before the row below; two weights more | Kept, small | 2 cut-offs |
| Dec 31 | More weight on the plate: added to the score, or everything learned in one regression | Nobody is set at the plate in most false ones | One regression: 124+4 but 70 of 91 on unmarked cameras. Extra weight: trades found for false | Dropped | 7 |
| Dec 31 | A small neural net for the delivery | It can learn combinations | Picks 98 to 102 of 126 where the linear model picks 104 | Dropped | 6 sizes |
| Dec 31 | **The plate helps to choose the ten deliveries that teach the clip's own pitcher**, three rounds instead of two | Learning the clip's pitcher is the biggest step (104 → 119 of 126 for delivery alone), and it goes wrong when somebody walking about is among the ten | Tuning 126+7 / 125+8, as before. Unmarked cameras **92+35 → 114+23** / 84+30 → 109+19. Softball (EmlD) 18 → 30 of 30 | **Kept** | 13, the best few with 3 seeds |
| Dec 31 | The same trick turned round (the clip teaches the plate too), or each part of the clip its own pitcher | Two pitchers per clip | Plate: more false ones. Parts: better on tuning, worse on unmarked | Dropped | 6 |
| Dec 31 | The clip's own pitcher by joint positions instead of angles | Within a clip there's no need to generalise | More false ones | Dropped | 5 |
| Dec 31 | Learning only from what came before, with the plate's choice (`live`) | A live version | 125+16 / 124+18, and about 89+36 on unmarked cameras; the three ways tried are alike | As it was | 3 |
| Dec 31 | Confident pitches on the clips without marks teach the delivery model. Six clips read by the first version, then 14 read by the better one | More cameras to learn from | First try: 124+9 against 126+8. Second: whole clip 126+6 / 126+7, but fewer found on the unmarked cameras (108 / 106 against 114 / 109). Live: 125+16 → **126+11** / 120+18 → **125+11** | Kept for `live` only | 5 |
| Dec 31 | Warm-ups told from pitches by how many people are at the plate | Only the catcher is there | Splits them cleanly on five of six tuning clips (pitches 1.7 people or more, warm-ups 1.7 or fewer), but on some unmarked cameras only one body can be read during real pitches too | For later; needs exact warm-up marks | 2 |
| Dec 31 | Options `follow`, `learn` and `rhythm` | Earlier ideas | `learn` 125+6 / 124+10 against 126+8 / 126+12; `follow` is part of `fine`; `rhythm` never helped | Removed | – |
| Dec 31 | Leave out bodies more than 1.6 times the pitcher's size. Thought of after seeing SDBM's false ones (below), tried on tuning and unmarked cameras only | On SDBM and s0SX a batter or umpire walking between camera and mound is read as the pitcher | Tuning 126+9 against 126+7; unmarked 109+25 against 114+23 | Dropped | 1 |
| Dec 31 | Round 3, on the tuning and unmarked tuning clips only. Find the pitcher live: judged every 30 s by what came before (`mound.py live`) | A game has no "whole clip" | From 60 s on right on all 6 marked clips and 18 of 20 in all, 20 of 20 by 9 minutes. EmlD (softball) takes 7 to 8 minutes, ayNC 2, and s0SX changes its mind from 2.5 to 6. Cost on the marked clips: the 9 pitches of the first minute, 116 of 126 found | Kept, as a replay | 1 |
| Dec 31 | `live` takes the pitcher's sizes and usual place in his box from the past too | They came from the whole clip | Tuning 126+10 → 125+12 | Kept: it's what a live version would see | 1 |
| Dec 31 | Live finder: less for a place out of line with the plate; or hold on to the place chosen; or trust the analysis's pitcher more | EmlD, ayNC and s0SX start on the wrong place | Right choices out of 260 / 240: 234 as it is, 237 at best with the line; 221 as it is, 219 at best with holding on or trusting more | Dropped | 6 + 11 |
| Dec 31 | Of all the bodies in the pitcher's box, take the one that fits his usual place and size; or read nobody if all are far too big | On s0SX the batter in the box is read as the pitcher (the box itself is right: earlier I took it for too big) | On the same reading of the video: tuning 126+7 against 125+6, live 125+14 against 124+12, six unmarked cameras 109+36 against 106+37. When the batter is read, the pitcher beside him is seen in only 49 of 1041 frames | Dropped | 2 |
| Dec 31 | Read the pitcher twice, from boxes a hair apart, and average | On the hard cameras a hair's difference in the box changes the result: 114+23 on one reading, 106+37 on another. Part of that is that the marks by eye came from the first | 106+28 averaged | Dropped | 1 |
| Dec 31 | Brighten dark pictures before looking for people | I63g and s0SX are dark | s0SX's pitcher seen in 14 and 11 of 50 pictures, 14 without | Dropped | 2 |
| Dec 31 | Take the net out of the picture (thin dark lines filled from beside them) before looking for people | s0SX, xXKA and I63g are behind nets | Looks right to the eye, but s0SX's pitcher is seen in 10 and 8 of 50 pictures against 14, xXKA's in 28 and 2 against 35 | Dropped | 4 |

## The final score, Dec 31

Design fixed in 5b2a38e, then the held-out clips scored, once. Found + false within 0.5 s:

| | Tuning (126) | Held out (86) |
|---|---|---|
| Before: `fused` (the default) | 102+21 | 63+20 |
| Before: best mix with `learn` | 108+16 | 63+15 |
| `fused` now | 121+9 | 81+13 |
| **Best mix now** | **126+7** | **80+11** |
| Best mix as if live (whole-clip pitcher place and sizes, learning only from the past) | 126+10 | 78+11 |

- Nearly all the gain on the held-out clips is 4uVR (4+12 → 22+2), where the detector now watches the right person. edR 21+1 → 21+0,
  EHYt 23+0 → 23+0. **SDBM got worse: 15+2 → 14+9.** It is silent, and a batter stepping in front of the camera is read as the
  pitcher delivering.
- On the held-out clips the best mix is no better than `fused`, or `plate` alone added to it (80+7): differences of that size are chance.
  Its case rests on the tuning clips and the unmarked cameras.
- `fine+ball2+plate` is the default since c945b2a (the owner's decision).

## Live

Found + false of 212 within 0.5 s, then the average and the worst camera (F1), then minutes of an M4 iMac per 10 minutes of video (a phone: up to 2).

The first three rows are the Python version, and slightly generous: when the detector changed its mind about where the pitcher stands, it read the new place back to the start of the clip, which a camera can't. From *Strict* on, every score is the Swift code the phone runs, playing the clip live; Python only trains the models and compares the calls with the marks.

| Date | Idea | Why | Result | Kept? | Variants tried |
|---|---|---|---|---|---|
| Dec 31 | Play each clip as a game: past only, a call 2.2 s after the ball, never taken back | The owner's rule: it has to work live | V4 Full 187+24, 87%, 48% (SDBM), 9.6 min. The same models with the whole clip: 202+13. Cut short at three moments, every call stays the same (45 checks) | Kept: the way everything is judged | 1 |
| Dec 31 | The same for the options | Which mix is best live? | V4 Lite 186+26 (8.6 min), `ball2` 184+34, V3 Pitcher 181+36, `fine` 176+43. V4 Lite is as good as V4 Full within chance, and cheaper | V4 Lite is the starting point for a light version | 11 options |
| Dec 31 | The pitcher's box from a whole-clip reading, used only once the live choice had found him | One reading per clip instead of one per place chosen | 73+12 against 70+10 on 4 clips; but the box itself knows the future | Dropped | 1 |
| Dec 31 | *Strict*: a place knows only what was read there since it was first followed, and is silent until that is 10 s. Pitcher search in Swift | Python read a new place back to the start | V4 Full **174+55**, 79%, 55%. V4 Lite **170+60**, 77%, 54%. Of the drop from 187+24, the rule makes 182+45 (Swift reading where the Python search looked), the Swift search the rest, nearly all on QmSA and keR0 | The rule kept; the search to be improved | 1 |
| Dec 31 | What happens at a change: wait 10 or 20 s, learn again sooner, forget the earlier readings | Half the false calls come in the first minute after a start or change | V4 Lite on Tke, EHYt, SDBM (59 pitches): 49+15, 47+13, 47+13, 49+14, 49+14, 49+15 | Within chance: the simplest, wait 10 s | 6 |
| Dec 31 | *Video model*: a small network (3 million multiplications a picture) sees the mound and the plate 15 times a second. Trained in Python, run in plain Swift. Alone | It needs nothing learned during the game | 146+32, 70%, 14%: 2 of 17 on SDBM, 2 of 22 on 4uVR | Not alone | 1 |
| Dec 31 | *Video model* with V4 Full, and with V4 Lite: a weighted sum, weights and threshold learned on the other nine clips | It makes few false calls where the other signals make many | V4 Full + video model 176+10, 88%, 69%. **V4 Lite + video model 180+15, 88%, 76%**. With the first way of setting the threshold, V4 Full + video model gave 179+17 | V4 Lite + video model frozen as the candidate for V5; it must first keep up when timed alone | 2 ways of setting the threshold, 5 waits |

Two limits of the last row's scores. Each clip's video model never saw it, but the video models that read the other nine clips, from which the weights are learned, did. And the way of setting the threshold was picked after seeing scores on these ten clips. It isn't tuned on them again: the fair test is the next clip marked among those kept apart.

The sound reached the Swift detector 0.1 s late in every score above, where it starts with the picture (`directorlab sound-selftest` fails before the fix and passes after). The detector learns each camera's sound delay, which had hidden most of it. With the sound on time and everything else as it was, weights learned again the same way:

| | Late sound | Sound on time |
|---|---|---|
| V4 Full | 174+55, 79%, 55% | 176+55, 79%, 55% |
| V4 Lite | 170+60, 77%, 54% | 165+63, 74%, 47% |
| Video model alone | 146+32, 70%, 14% | the same, it doesn't listen |
| V4 Full + video model | 176+10, 88%, 69% | 174+12, 86%, 67% |
| V4 Lite + video model, the candidate for V5 | 180+15, 88%, 76% | **174+15, 85%, 56%** |

Every difference is within chance: on SDBM, which has no sound, the candidate went from 11 to 7 of 17 only because the weights changed. The candidate is frozen again with the sound on time.

**The new pitcher search** (Dec 31). It also looks for everybody in the whole picture, 5 s before each choice, and stops once the place chosen is clearly a mound. Found + false, average and worst camera, with the sound on time:

| | Search from the app's analysis alone | With the look for everybody |
|---|---|---|
| V4 Full | 176+55, 79%, 55% | 182+50, 82%, 50% |
| V4 Lite | 165+63, 74%, 47% | 176+48, 80%, 54% |
| Video model alone | 146+32, 70%, 14% | 145+38, 69%, 20% |
| V4 Full + video model | 174+12, 86%, 67% | 187+15, 89%, 62% |
| **V4 Lite + video model**, the candidate for V5 | 174+15, 85%, 56% | **189+12, 90%, 67%** |

Tried on the way:

| Idea | Result | Kept? |
|---|---|---|
| Look for everybody every 6, 12 or 30 s | V4 Full on keR0, QmSA, zRQc (62): 53+17, 54+15; every 30 s as good as every 12 on two of them | Every 30 s |
| Stop searching at a grade of 5 from 60 s on, or never | V4 Full + video model, old weights: 183+12 against 184+11. All ten clips stop after 1 to 2.5 minutes | Stop |
| Only the video model calls until the place has a grade of 2, or of 3 | 178+10, 176+9 against 184+11 | No |
| The video model's pitches count toward the place's grade (with the rule above) | 181+10 against 178+10 | No |
| After a change of place wait 20 s, or learn sooner too | V4 Lite + video model: 186+12, 189+12 against 189+12 | No |

**Less work for V4 Lite + video model** (Dec 31, frozen weights and mix, ten clips from saved readings). It needed 121 to 128 s for 10 minutes of video, and the limit is 120:

| Idea | Result | Kept? |
|---|---|---|
| Bodies at the plate 10, 5, 3.3 or 0 times a second | 189+12, 189+13, 190+14, 190+13. The video model sees the plate itself; without the bodies it's about 38 s less | None |
| Pitcher's body 5 times a second, not 10 | 180+13 | No |
| Places looked at 2.5 or 1.7 times a second while searching, not 5 | 188+10, 164+20: too close to the edge for a few seconds | No |

**Calls never wait for the look for everybody.** It counts from when it's done, at the next choice of the pitcher's place. Done at once or 3 s late the calls are the same on all ten clips; 6 s late, so after the choice it was meant for, 187+11 instead of 190+13.

**Searching again** (V4 Lite + video). The search stops for good once it's sure, so it has to begin again when the camera is moved (five looks in a row, 10 s, that don't match the first picture but match each other), or after 5 minutes without a call; then the last place is kept unless another is clearly a mound. On a clip joined from two cameras, Tke's first 5 minutes and then EHYt (a video model that saw neither):

| | First camera, of 13 | Second camera, of 23 | |
|---|---|---|---|
| Never again | 11+0 | 0+0 | |
| After 5 minutes without a call | 11+0 | 6+0 | place found 6 min 20 s after the change |
| When the camera is moved, too | 11+0 | 22+0 | place found 20 s after the change |

The ten clips stay as they were: 190+12 against 190+13. Kept.

**Every idea is scored on two readings** (from Dec 31, evening). Read again without its first frame, a clip shows the same game, yet every reading falls on another frame. That alone moves the score by several pitches, so an idea has to help on both. As filmed, then shifted by one frame, V4 Lite + video, of 212:

| | As filmed | Shifted | Average | Kept? |
|---|---|---|---|---|
| The phone build, 9973621 | 190+13 | 183+10 | 186.5+11.5 | |
| Searching again | 190+12 | 182+9 | 186+10.5 | Yes, for when the camera moves |
| Keep the place it has while no place has a grade of 1 | 190+10 | 184+10 | 187+10 | No: chance |
| When the camera is back in a view it knows, go on with the place found there | 190+13 | 183+10 | 186.5+11.5 | Yes. Only SDBM's camera moves: it zooms in at 5:30 and back at 7:50 |
| **The video model watches every place followed, and its three clearest moments count twice in the grade** | 192+12 | 186+10 | **189+11** | Yes. elON 19 of 20 on both, 17 before |
| The same, counting 1, 3 or 4 times | 192+13, 192+12, 186+17 | 186+10, 186+10, 187+8 | 189+11.5, 189+11, 186.5+12.5 | |
| A model of its own for that, which only sees the mound and learned from 80 wrong places too | 192+12 | 187+11 | 189.5+11.5 | No: another model, no better |
| A second video model for each clip, trained on the pictures the app cut from the other clips too, in place of the first | 189+11 | 189+11 | 189+11 | No: chance, though the same on both |
| Both models, averaged | 191+10 | 186+8 | 188.5+9 | No: chance |
| The weighing learned again on both readings, for one model, the other, both | 192+11, 189+10, 190+15 | 185+9, 189+9, 187+9 | 188.5+10, 189+9.5, 188.5+12 | No: chance |
| **The video model's pictures cut straight from the frame** (Lanczos on its grey plane), not by Core Image | 192+12 | 188+10 | **190+11** | Yes: 0.3 ms instead of 1.7 a place |

| **A call 7.5 s after the last at the soonest, was 8; from 2.5 s on if it scores 0.5 more** | 194+13 | 191+11 | **192.5+12** | Yes: elON has two pitches 7.9 s apart, and a false call no longer hides the pitch after it. The same with 7, or with 0.3 or 1 |
| The video model can't pull a moment down as far (floor -5, -3 instead of -8) | 192+13, 193+20 | 188+10, 189+18 | 190+11.5, 191+19 | No: for 4uVR's clear pitches it says no to, but the false calls come back |
| It calls alone at the likely places before there is a pitcher | | | | No, by its readings: 4 of the 5 pitches come before a place is watched; 1 or 2 won, 1 to 3 false |
| Batter seen at the plate, to tell warm-ups from pitches | | | | No, by its readings: at half the pitches of EHYt and elON none is seen either |
| **The search reads only the places that are among the likeliest 6 at its last look** | 193+13 | 191+10 | **192+11.5** | Yes: elON 118 to 84 s, its busiest minute 36 to 19 s. It read up to 18 |
| Warm-up throws taught to the video model as no pitch, instead of left out | 192+12 | 191+11 | 191.5+11.5 | No: it still calls 39 of the 102 warm-ups on both readings, was 40 |

Clean timing of the version before the last five rows, 10 minutes of video on the M4 iMac, everything but the app's own analysis: Tke 67 s, zRQc 84 s, elON 118 s (phone build: Tke 73 s, elON 112 s).
Once the search has stopped it's 5 s a minute. elON's busiest minute, in the middle of its search, is 36 s.

What's still lost on either reading: 5 pitches in the first 25 s, before there's a place; 7 or 8 in SDBM, silent, at night and zooming; the rest one or two a clip.
Of the false calls, two in QmSA are marked pickoffs, one in elON a warm-up throw, and QmSA at 258.7 s looks like a pitch that isn't marked.

**From Jan 1 QmSA's pitch at 258.7 s is marked: 213 pitches.** Everything above counts 212; every run that was kept and scored again has one more found and one fewer false on each reading. The version now: 194+12 and 192+9, 193+10.5 on average; the phone build's rules 191+12 and 184+9.

**Would more marked clips help the video model?** (Jan 1, 213 pitches.) Learned from 3, 6 or 9 of the other marked clips, picked at random, 1500 steps; the rest of the detector as it is, which learns from 9 throughout.

| The video model learned from | As filmed | Shifted | Average |
|---|---|---|---|
| 3 marked clips | 172+8 | 170+7 | 171+7.5 |
| 6 | 184+7 | 188+6 | 186+6.5 |
| 9 | 189+12 | 190+8 | 189.5+10 |
| 9, and 14 clips marked by an earlier version, 2500 steps (the one in use) | 194+12 | 192+9 | 193+10.5 |

Much better from 3 to 6; from 6 to 9 three more found and three more false, which is chance. Each step up in size comes with one random pick of clips, so it's a rough curve.

**Stronger variety in the video model's training** (Jan 1, 213 pitches). Light, zoom, shifts, tilt, mirroring and people in front were in it already; this is how strong they are. Each row is a training of its own for all ten clips, with its own random start.

| Variety | As filmed | Shifted | Average |
|---|---|---|---|
| 1, in V5 | 194+12 | 192+9 | 193+10.5 |
| 1, another start | 192+12 | 194+13 | 193+12.5 |
| 1.6 | 199+13 | 197+10 | 198+11.5 |
| 1.6, another start | 197+17 | 196+17 | 196.5+17 |
| 2.2 | 198+15 | 197+15 | 197.5+15 |

About 4 more found and 3 more false than at 1: a trade, not a gain. V5 stays as it is. From one start to another the false calls move by up to 5.

**V5's final number** (main, 9434308): a third reading, without the first two frames, finds 191 with 9 false. Over the three readings: **192.3 of 213 found, 10 false**. Through the filming path at normal speed Tke makes the same 19 calls as its clip test; elON finds the same 20 pitches with 2 false instead of 3.

The grade of 5 was set after looking at these ten clips, so it needs a clip from those kept apart like the rest.
