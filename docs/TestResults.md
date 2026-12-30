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
| 2026-12-30 | `f4da92e41f` | 1b114c6 | 27/44 | SDBM 8:22, keR0 4:31, keR0 8:51, Tke 2:43, Tke 3:35, edR 0:38, edR 2:16, edR 9:20, edR 9:42, QmSA 3:18, QmSA 3:56, h3fV 4:35, zRQc 1:12, zRQc 8:30, zRQc 9:14, EHYt 2:40, EHYt 5:22 | 18 | +1.5 s | +0.0 s | 32 run, 8 scored (8 with complete truth) | iMac run: 20 clips analysed from files, 12 streamed |

## Runs, clip by clip

### 2026-12-30 · `f4da92e41f` · 1b114c6 · iMac run: 20 clips analysed from files, 12 streamed

| Clip | Caught | Missed (clip time) | False cuts | Cut to wide | Back to zoom |
| --- | --- | --- | --- | --- | --- |
| SDBM | 4/5 | 8:22 | 0:21, 0:58, 5:04, 5:33, 5:49, 6:55 | +1.6 s | +3.2 s |
| keR0 | 0/2 | 4:31, 8:51 | 4:12, 7:51 | — | — |
| Tke | 5/7 | 2:43, 3:35 | 9:47 | +1.3 s | +13.4 s |
| edR | 4/8 | 0:38, 2:16, 9:20, 9:42 | 1:12, 6:01, 6:35 | +0.8 s | -1.0 s |
| QmSA | 3/5 | 3:18, 3:56 | — | +1.8 s | -5.1 s |
| tgW7 | no ground truth | | 0 cuts to wide | | |
| yfhH | no ground truth | | 2 cuts to wide | | |
| NwEP | no ground truth | | 1 cuts to wide | | |
| h3fV | 8/9 | 4:35 | 0:09, 7:28, 7:41 | +1.7 s | -0.1 s |
| I63g | no ground truth | | 0 cuts to wide | | |
| zRQc | 2/5 | 1:12, 8:30, 9:14 | 4:04, 9:30 | +0.3 s | -17.2 s |
| 7pFP | no ground truth | | 2 cuts to wide | | |
| ayNC | no ground truth | | 8 cuts to wide | | |
| xgf2 | no ground truth | | 5 cuts to wide | | |
| a3H4 | no ground truth | | 0 cuts to wide | | |
| EHYt | 1/3 | 2:40, 5:22 | 8:17 | +5.1 s | -1.4 s |
| pitv | no ground truth | | 8 cuts to wide | | |
| S3Cg | no ground truth | | 0 cuts to wide | | |
| zpsm | no ground truth | | 3 cuts to wide | | |
| JDiy | no ground truth | | 0 cuts to wide | | |
| n-yl | no ground truth | | 5 cuts to wide | | |
| obuj | no ground truth | | 1 cuts to wide | | |
| LRTh | no ground truth | | 3 cuts to wide | | |
| Smvs | no ground truth | | 8 cuts to wide | | |
| EmlD | no ground truth | | 4 cuts to wide | | |
| eG63 | no ground truth | | 1 cuts to wide | | |
| kwIR | no ground truth | | 5 cuts to wide | | |
| elON | no ground truth | | 1 cuts to wide | | |
| gWPd | no ground truth | | 7 cuts to wide | | |
| s0SX | no ground truth | | 3 cuts to wide | | |
| 4uVR | no ground truth | | 5 cuts to wide | | |
| xXKA | no ground truth | | 1 cuts to wide | | |
