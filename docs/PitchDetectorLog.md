# Pitch detector: log of ideas tried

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
- Proposed default: `fine+ball2+plate`. Not switched: that's the owner's call.
