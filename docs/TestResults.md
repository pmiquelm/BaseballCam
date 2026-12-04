# Test results

Every version of the detection and director code (`BaseballCam/Director/`) that reaches `main` has a row here:
how the auto director did on the test clips, scored against ground truth. `Tools/Bench/run.sh` writes the rows;
nobody edits them by hand. How the bench works, and how to add clips or ground truth: `Tools/Bench/README.md`.
What each change was for, and what was tried and dropped: [AlgorithmEvolution.md](AlgorithmEvolution.md).

**Detection code** is a fingerprint: the git tree hash of `BaseballCam/Director/`, so any change there gives a new
one. CI fails a pull request whose fingerprint isn't in this table (`.github/workflows/test-ledger.yml`).

How to read a row:

- **Caught**: plays the director cut to wide for, of the plays that need it (balls in play, steals, wild pitches).
- **Missed**: those it didn't, as clip and time in the clip.
- **False cuts**: cuts to wide when nothing was happening.
- **Cut to wide**: median delay from the start of a play (bat contact) to the cut.
- **Back to zoom**: median time from the end of a play to the cut back (negative = it went back while the play
  was still on).
- Clips without ground truth yet are run but not scored.

## Summary

| Date | Detection code | Commit | Caught | Missed | False cuts | Cut to wide | Back to zoom | Clips | Note |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 2026-12-04 | `f4da92e41f` | aad0b97 | 10/14 | SDBM 8:23, SDBM 9:54, keR0 8:52, Tke 2:44 | 7 | +0.0 s | +0.0 s | 10 run, 4 scored (3 with complete truth) | Adds the four adult-league clips (yfhH, NwEP, h3fV, I63g) |

## Runs, clip by clip

### 2026-12-04 · `f4da92e41f` · aad0b97 · Adds the four adult-league clips (yfhH, NwEP, h3fV, I63g)

| Clip | Caught | Missed (clip time) | False cuts | Cut to wide | Back to zoom |
| --- | --- | --- | --- | --- | --- |
| SDBM | 3/5 | 8:23, 9:54 | 0:21, 0:58, 5:04, 5:33, 5:49, 6:55 | +0.0 s | +0.0 s |
| keR0 | 2/3 | 8:52 | — | +0.0 s | +0.1 s |
| Tke | 5/6 | 2:44 | 9:47 | +0.0 s | +0.0 s |
| edR | 0/0 (truth incomplete) | — | — | — | — |
| QmSA | no ground truth | | 4 cuts to wide | | |
| tgW7 | no ground truth | | 0 cuts to wide | | |
| yfhH | no ground truth | | 2 cuts to wide | | |
| NwEP | no ground truth | | 2 cuts to wide | | |
| h3fV | no ground truth | | 9 cuts to wide | | |
| I63g | no ground truth | | 0 cuts to wide | | |
| TE6G | not run | | | | |
| O-DZ | not run | | | | |
| Asx1 | not run | | | | |
| zRQc | not run | | | | |
| SRtA | not run | | | | |
| 7pFP | not run | | | | |
| ayNC | not run | | | | |
| bbb0 | not run | | | | |
| odUk | not run | | | | |
| dpec | not run | | | | |
| xgf2 | not run | | | | |
| tyPi | not run | | | | |
| a3H4 | not run | | | | |
| vlEM | not run | | | | |
| EHYt | not run | | | | |
| pitv | not run | | | | |
| S3Cg | not run | | | | |
| 2nCP | not run | | | | |
| zpsm | not run | | | | |
| eXqu | not run | | | | |
