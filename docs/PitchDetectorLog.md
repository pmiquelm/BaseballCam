# Pitch detector: log of ideas tried

One row per idea. Scores are found + false within 0.5 s on the six **tuning** clips (126 pitches), each judged by models that
never saw the clip. The held-out clips (edR, EHYt, SDBM, 4uVR) are scored once, at the end, and never used to choose.
"Best mix" is `fine+ball2+plate`.

| Date | Idea | Why | Result | Kept? | Variants tried |
|---|---|---|---|---|---|
| Dec 31 | Find the pitcher from the whole clip (`mound.py`): everybody's standing places, each read as if it were the mound, scored by deliveries, sounds at the plate after them, and presence | The analysis's pitcher was wrong on 4 of 32 clips and missing on 1; on elON and 4uVR the detector watched the wrong person | elON 2+14 → 20+2. The place chosen beats the next one clearly on every marked clip | Kept | 2 (weight on presence added for ayNC, a softball clip) |
| Dec 31 | A pitch is plausible with two of umpire, batter and catcher in place; the pitcher isn't asked for | The filter dropped 13 of elON's 20 pitches where the analysis lost the pitcher | Keeps 124 of 126 marked pitches (was 105), rules out a quarter of the time (was 41%) | Kept | 14 rules compared on the tuning clips |
