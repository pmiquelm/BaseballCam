# Test bench

How the auto director is tested: a fixed set of 10-minute clips from public YouTube games, ground truth for each
(which plays happened, when they started and ended), and a ledger of results for every version of the detection
code.

| File | What it is |
| --- | --- |
| `clips.tsv` | The test set: clip name, YouTube id, start and length, camera |
| `truth/<clip>.json` | Ground truth for a clip, marked by a person |
| `fetch.sh` | Downloads clips into `~/DirectorLab/videos/clips/` (video is never committed) |
| `run.sh` | Runs the director over every clip, scores it, writes `docs/TestResults.md` |
| `ledger.py` | Writes one run into `docs/TestResults.md` (called by `run.sh`) |
| `draft.py` | Drafts ground truth for a clip from a run, to be corrected |
| `label.html` | The labelling page: open a clip and its draft, correct, save |

## The rule

Any change to `BaseballCam/Director/` (detection, roles, the director) needs a bench run before it merges:

1. Commit the change.
2. On the Mac with the clips: `Tools/Bench/run.sh --note "what changed"` (about 6 h for ten clips; two analyses
   at a time).
3. Commit the updated `docs/TestResults.md` to the same pull request.

CI checks it: `.github/workflows/test-ledger.yml` takes the fingerprint of `BaseballCam/Director/` (its git tree
hash) and fails the pull request if `docs/TestResults.md` has no row for it. The check doesn't block the build, so
the change still reaches TestFlight to try on the phone while the bench runs. Changes that don't touch
`BaseballCam/Director/` keep the fingerprint and pass.

`run.sh` also renders a small annotated video of every clip (480p, 3x speed) into
`~/DirectorLab/bench/runs/<fingerprint>/videos/`, to watch what changed. Running it again on the same code skips
the analyses: it rebuilds DirectorLab, re-scores (after ground truth was corrected, say) and replaces that row.

## Ground truth

`truth/<clip>.json`, in clip time (seconds from the start of the clip file):

```json
{ "clip": "SDBM", "complete": true,
  "plays": [ { "start": 19.2, "end": 41.0, "kind": "inPlay", "note": "grounder to short" } ] }
```

- `start`: the moment the play starts: bat contact, the runner breaking on a steal, the wild pitch getting away.
- `end`: the play is over: ball back to the pitcher, players walking back to their places.
- `kind`: `inPlay` (ball hit into play, outs included) or `live` (steal, wild pitch, passed ball, pickoff): the
  director must cut to wide. `walk` or `unsure`: either is fine. Pitches with no action need no entry.
- `complete`: someone watched the whole clip, so any time not inside a play really was quiet. A cut to wide there
  is a false cut.

Making it, for a new clip:

1. Run the bench once (it runs clips without ground truth too), then draft from that run:
   `Tools/Bench/draft.py ~/DirectorLab/bench/runs/<fingerprint>/<clip> > Tools/Bench/truth/<clip>.json`.
   Every stretch the director spent on the wide camera becomes a proposed play marked "to check".
2. Open `Tools/Bench/label.html` in a browser, open the clip and the draft. At 3x, a 10-minute clip takes
   about 4 minutes to watch. Fix each proposed play (`Enter` when it's right, `1`–`4` for the kind, `E` to set
   the end, delete false ones), add the plays the director missed (`S` at the moment of contact), tick
   "I watched the whole clip", save, and put the file in `Tools/Bench/truth/`.
3. Commit it and run the bench again (it only re-scores).

Until "I watched the whole clip" is ticked, plays still marked "to check" are left out of the score, so an
unchecked draft doesn't score the director against itself. Once it's ticked, every play left in the file counts as
confirmed.

## Scoring (`directorlab score`)

- **Caught**: the director was on the wide camera at some point between 1 s before the play's start and its end.
- **Cut to wide**: seconds from the play's start to the cut (0 if it was already wide).
- **Back to zoom**: seconds from the play's end to the next cut back (negative = it left while the play was on).
- **False cut**: a cut to wide not within 1 s before to 2 s after any labelled play, `walk` and `unsure` included.

## Adding a clip

Pick a stretch of live play, 10 minutes, from a camera unlike the ones already in the set. It must be one
continuous camera: no cuts to other angles, replays or adverts (the director decides from a single fixed view).
Check with `ffmpeg -i <video> -an -vf "select='gt(scene,0.35)',showinfo" -f null - 2>&1 | grep pts_time`: no cut
may fall inside the window. Add a line to
`clips.tsv`, run `Tools/Bench/fetch.sh <name>` (`COOKIES=chrome` if YouTube asks to confirm you're not a bot),
then make its ground truth as above. Adding a clip changes no fingerprint: the next bench run includes it.
