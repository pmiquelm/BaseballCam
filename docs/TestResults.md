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
| 2026-12-04 | `f4da92e41f` | 33c4637 | 10/14 | SDBM 8:23, SDBM 9:54, keR0 8:52, Tke 2:44 | 7 | +0.0 s | +0.0 s | 30 run, 4 scored (3 with complete truth) | The 20 new clips, streamed from YouTube [streamed] |

## Runs, clip by clip

### 2026-12-04 · `f4da92e41f` · 33c4637 · The 20 new clips, streamed from YouTube [streamed]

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
| TE6G | no ground truth | | 13 cuts to wide | | |
| O-DZ | no ground truth | | 4 cuts to wide | | |
| Asx1 | no ground truth | | 6 cuts to wide | | |
| zRQc | no ground truth | | 3 cuts to wide | | |
| SRtA | no ground truth | | 3 cuts to wide | | |
| 7pFP | no ground truth | | 3 cuts to wide | | |
| ayNC | no ground truth | | 10 cuts to wide | | |
| bbb0 | no ground truth | | 5 cuts to wide | | |
| odUk | no ground truth | | 6 cuts to wide | | |
| dpec | no ground truth | | 9 cuts to wide | | |
| xgf2 | no ground truth | | 6 cuts to wide | | |
| tyPi | no ground truth | | 4 cuts to wide | | |
| a3H4 | no ground truth | | 0 cuts to wide | | |
| vlEM | no ground truth | | 3 cuts to wide | | |
| EHYt | no ground truth | | 3 cuts to wide | | |
| pitv | no ground truth | | 6 cuts to wide | | |
| S3Cg | no ground truth | | 1 cuts to wide | | |
| 2nCP | no ground truth | | 10 cuts to wide | | |
| zpsm | no ground truth | | 4 cuts to wide | | |
| eXqu | no ground truth | | 6 cuts to wide | | |
