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
| 2026-11-30 | `f4da92e41f` | 2c4edfe | 0/0 | — | 0 | — | — | 6 run, 0 scored (0 with complete truth) | First bench run (6 clips, before ground truth) |

## Runs, clip by clip

### 2026-11-30 · `f4da92e41f` · 2c4edfe · First bench run (6 clips, before ground truth)

| Clip | Caught | Missed (clip time) | False cuts | Cut to wide | Back to zoom |
| --- | --- | --- | --- | --- | --- |
| SDBM | no ground truth | | 9 cuts to wide | | |
| keR0 | no ground truth | | 2 cuts to wide | | |
| Tke | no ground truth | | 6 cuts to wide | | |
| UZQ | no ground truth | | 8 cuts to wide | | |
| edR | no ground truth | | 8 cuts to wide | | |
| 5KA | no ground truth | | 6 cuts to wide | | |
