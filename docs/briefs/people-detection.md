# Brief: make people detection and player roles work (DirectorLab on the Mac)

You're picking up work from an earlier Claude Code session that ran in the cloud, with no Mac and no access to
the owner's footage. You're on the owner's Mac now, so you can build, run DirectorLab on real video, and look at
the results yourself. **Close that loop and iterate on your own.** Ask the owner only for things only they can
judge or provide.

Read this whole brief first, then work through *Setup*, *Fast loop* and *Work plan* in order.

---

## 1. The project in two minutes

**BaseballCam** is an iPhone app that films a baseball game from a tripod behind home plate. It records the wide and
zoom cameras at once, and an on-device "director" decides which shot is live: zoom between plays (pitcher and
batter), wide while the ball is in play. **DirectorLab** is a Mac command-line tool that runs *the same* director code
on video files, so it can be tested and tuned without a game.

Read these before changing code:

- `README.md`: *How the auto director works*, *Testing the switching before the season*, and *Who is who*.
- `docs/HowItWorks.md`: Part 4 (the director, the tracker, `RoleClassifier` in 4.14) and Part 13 (DirectorLab).

Code map for this task:

| File | What it does |
|---|---|
| `BaseballCam/Director/FrameAnalyzer.swift` | Per analysed frame (10/s): motion grid, Vision `VNDetectHumanRectanglesRequest` + `VNDetectHumanBodyPoseRequest`, `PersonTracker`, calls `RoleClassifier`. Produces `FrameFeatures` (incl. `personBoxes`, `scene`). |
| `BaseballCam/Director/RoleClassifier.swift` | Learns home plate and the mound automatically, assigns pitcher/catcher/umpire/batter/runner/fielder, keeps roles per tracker id. |
| `BaseballCam/Director/DirectorEngine.swift` | The switching state machine and `DirectorConfig` (all settings). Doesn't use roles yet. |
| `Tools/DirectorLabSources/Replay.swift` | `analyze` and `retune` loops (turns on `recordBoxes` so every box is logged). |
| `Tools/DirectorLabSources/Overlay.swift` | The debug overlay drawn on `program.mov`: boxes, roles, stick figures, learned plate/mound, gauges, timeline. |
| `Tools/DirectorLabSources/Renderer.swift` | Renders `program.mov` (debug view = always the wide camera) and exports. |
| `Tools/DirectorLabSources/DirectorLab.swift` | Command-line parsing and the commands. Add new commands here. |
| `Tools/directorlab` | Wrapper script: runs XcodeGen if needed, builds, runs. |
| `Tools/ci/smoke_test.sh`, `.github/workflows/build.yml` | CI: builds the iOS app and DirectorLab, smoke-tests DirectorLab on a generated video, uploads `DirectorLab-mac.zip`. |

`BaseballCam/Director` and `BaseballCam/Shared` are compiled into **both** the iPhone app and DirectorLab (see
`project.yml`). Anything you change there runs on the phone too, so it must keep compiling for iOS 17, and it must stay
fast enough for the phone (see *Constraints*).

## 2. Where things stand, and the problem

All work is on branch **`claude/eager-hawking-x2wgz2`**. Its last two commits aren't on `main` yet:

- *Debug view:* `program.mov` always shows the wide camera, the simulated zoom crop is a rectangle, and every
  person gets a box.
- *Player roles:* `RoleClassifier` and body pose. Boxes are labeled PITCHER / CATCHER / UMPIRE / BATTER / RUNNER /
  fielder, with stick figures and the learned plate (◆) and mound (●).

The owner says **the visualization is great, but the people detection is bad.** Concretely: around home plate it
mostly finds **one person, the umpire, and labels them the batter.** The batter, catcher and umpire overlap from this
camera angle, "but it isn't rocket science". The owner wants it to work, and wants iteration to be fast.

The previous session's diagnosis (verify it, don't trust it):

1. **Detection merges the plate group.** `VNDetectHumanRectanglesRequest` returns the most prominent person (the
   umpire: closest, biggest) for the overlapping trio. Partly hidden people come back at low confidence, and
   `FrameAnalyzer` drops everything below 0.3. Vision also runs on a downscaled frame, so distant fielders are tiny.
2. **The role rules make it worse.** In `RoleClassifier.assign`, the umpire is only assigned *if a catcher was found
   first*. With one detected person who isn't crouched, there's no catcher, so no umpire, and the lone standing
   person falls through to *batter*. Also, `learn()` takes home plate from the feet of the biggest still person,
   which is usually the umpire, so the learned plate sits behind the real plate.
3. **Everything is per frame.** Each frame is detected independently. Only `PersonTracker` (nearest-neighbour
   matching, no motion model) and the role memory link frames. A person hidden for a few frames is lost.

## 3. Setup

Work through these, reporting briefly to the owner as you go. Stop and ask only if you're blocked.

1. **Get the code.** The repo is private, and the owner doesn't have the GitHub CLI. Set it up yourself:
   - `command -v gh || brew install gh`. If Homebrew itself is missing, ask the owner to install it from
     https://brew.sh. Its installer needs their password, which you can't type.
   - `gh auth status`. If not logged in, run `gh auth login --hostname github.com --git-protocol https --web
     --scopes workflow`. It prints a one-time code and opens the browser. Tell the owner the code and ask them to
     approve it in the browser; that's the only step they must do. `workflow` lets you start CI builds later.
   - `gh auth setup-git`, so plain `git push` uses the same login.
   - If there's no clone yet: `mkdir -p ~/Developer && cd ~/Developer && gh repo clone pmiquelm/BaseballCam`.
     If there is one, use it (check `git status` first, and don't discard the owner's changes).
   - `cd BaseballCam && git fetch origin && git checkout claude/eager-hawking-x2wgz2 && git pull`.
2. **Check the toolchain.** Run `xcodebuild -version` (Xcode **26 or later** is needed to build) and
   `command -v xcodegen` (install it with `brew install xcodegen` if it's missing and Homebrew exists; ask before
   installing anything else).
3. **Try to build DirectorLab locally:** `Tools/directorlab help`. The first run generates the Xcode project and
   builds; later runs are incremental. If it fails, read the error; don't just retry. A missing XcodeGen or an old
   Xcode means falling back to step 4. A compile error in our code is yours to fix.
4. **If it can't be built locally, use CI's build.** CI makes a ready-to-run DirectorLab (macOS 12+, Intel and Apple
   Silicon) on every run:
   - Trigger a build of the branch: `gh workflow run build.yml --ref claude/eager-hawking-x2wgz2`, then
     `gh run list --workflow build.yml --branch claude/eager-hawking-x2wgz2 --limit 1` and
     `gh run watch <run-id>`. A run takes about 5 minutes.
   - Download it: `gh run download <run-id> --pattern 'DirectorLab-mac-*' --dir ~/DirectorLab/ci`, unzip
     `DirectorLab-mac.zip`, then `xattr -cr .` in that folder and run `./directorlab help`.
   - In this mode each code change costs a push and a CI run, so batch changes and make each run count. Tell the
     owner, because installing Xcode 26 would make the loop much faster.
5. **Get test footage.** Ask the owner where their test videos are. They said some don't have the pitcher and
   batter centred. Single-camera video from behind home plate works; so do recording folders from the app.
   `analyze` also accepts YouTube links (needs `yt-dlp`, which the CI zip includes). Keep all outputs **outside the
   repo** and never commit video. On the owner's Mac that's `~/DirectorLab/` (videos, runs, renders, tools and
   scripts; its README says what's where).
6. **Smoke-check end to end** on a short slice before changing anything:
   `Tools/directorlab analyze <video> --start <s> --duration 60 --render --out ~/DirectorLab/runs/director/baseline`.
   Look at a few frames (next section) and confirm you see what the owner described. That's your baseline.

## 4. Build the fast loop first

You can look at images (open PNG/JPEGs with the Read tool) but you can't watch video, so the loop has to produce
**stills**. Before touching detection, add a command along these lines (refine the details as you see fit):

```
directorlab detect <video> [--every 5] [--start s] [--duration s] [--times 612.4,640,...]
                   [--crop x,y,w,h] [--out dir] [--save-frames]
```

- Decodes only the sampled frames, then runs `FrameAnalyzer` on each. Important: the tracker and role memory need
  consecutive frames, so for each sample also feed the ~2 s of analysed frames before it (at 10 fps) and draw the
  last one. Otherwise you're testing a different system than the app runs.
- For each sample, writes a PNG with the same scene drawing the overlay uses (boxes, roles, stick figures, plate,
  mound): reuse `OverlayPainter.drawScene`, or factor it out so both use one implementation. Also write a contact
  sheet (a grid of, say, 12 thumbnails per image) and a **zoomed crop of the plate area** per sample, because
  that's where the problem is.
- Writes `detect.json`: per sample, the time, the boxes (with confidence, source and id) and the roles. Prints a
  summary: people per frame, how often the plate group has 1, 2 or 3 people, and how often each role is present.
- `--save-frames` also saves the raw sampled frames as JPEGs, for a fixed test set you can re-run quickly.
- It should take seconds for a whole game at `--every 10`.

Then fix a **test set**: ~30–60 sample times across 2–3 videos, mostly between pitches (pitcher set, batter in the
box, catcher down: three people at the plate), plus some plays. Write the times down in your work folder. Every
experiment is then: change code → `detect --times …` → look at the plate crops and the summary.

**The metric to beat.** Between pitches the plate group should be exactly batter + catcher + umpire, and the pitcher
should be on the mound. Count, over the test set, the samples where:
- the plate group has 3 people, and roles C, U and B are each held by the right person, and
- the pitcher is found and labeled correctly.

Check "right person" by looking at the images. Keep a small results table in your work folder (one row per
experiment) and show it to the owner when you report.

## 5. Work plan

In order. Measure after each step, and keep what helps.

1. **Fix the role rules and plate learning** (`RoleClassifier`):
   - The umpire doesn't depend on finding a catcher. Behind the plate, the person nearest the camera (biggest box,
     lowest feet, horizontally central in the plate group) is the umpire.
   - The catcher is the crouched person just in front of the umpire (higher in the image, overlapping horizontally).
   - The batter must be off to the side of the plate (left or right of the catcher/umpire column), standing. Never
     call the only person at the plate the batter without that evidence. "Unknown" is better than wrong.
   - Learn home plate from the *group*, not one person, e.g. between the catcher's feet and the umpire's, or the
     centre of the group's foot points. Show the learned plate in the debug output and check it lands on the plate.
2. **Recover the hidden people:**
   - Keep low-confidence human rectangles (e.g. ≥ 0.1) as *candidates* instead of dropping them below 0.3.
   - Use body-pose observations as a second detector: a pose with no matching box becomes a box from its joints.
     Pose often separates people that the rectangle detector merged.
   - Second pass on a zoomed crop: once home plate is learned, run detection again on a crop around the plate group,
     upscaled (`VNImageRequestHandler` with `regionOfInterest`, or crop the pixel buffer yourself), and merge the
     results with NMS (non-maximum suppression). The trio is big and distinct at that zoom. Try the same idea for
     the mound.
   - Optionally, tile the whole field (overlapping crops) for distant fielders. Measure the cost.
3. **Treat it as video:** replace `PersonTracker`'s nearest-neighbour matching with tracking-by-detection.
   - A constant-velocity Kalman filter per track, with matching on predicted positions (IoU or distance; the
     Hungarian method or greedy).
   - ByteTrack-style: match high-confidence detections first, then use the low-confidence candidates from step 2
     *only* to continue existing tracks. Never start a new track from one.
   - Let tracks coast through short occlusions on their prediction (~0.5–1 s near the plate).
   - Keep the public output the same (`[(id, speed)]` per box, speeds in body heights per second over ~0.4 s) so the
     director, `RoleClassifier` and the overlay keep working.
4. **If the plate group still drops people:** follow the plate trio between detections with Vision's
   `VNTrackObjectRequest` (one tracker per person, seeded from their box, re-seeded on each good detection), and
   assign roles from behaviour over the last few seconds rather than per frame: the one who crouches when the pitch
   comes is the catcher, and so on.
5. **Only if Vision itself is the ceiling:** propose (don't just add) a Core ML person detector, i.e. a YOLO-type
   model. Check the licence first: Ultralytics YOLO is AGPL-3.0, which matters for an app. Prefer a permissive model
   and ask the owner before adding a model file or a dependency.

The director doesn't use roles to switch yet. Don't change switching behaviour in this task. Getting detection and
roles right is the job. Once they're good, tell the owner what you'd do next (e.g. "batter running" as a
ball-in-play trigger).

## 6. Constraints

- **Phone budget.** Everything in `BaseballCam/Director` also runs in the app, on the analysis queue at 10 frames/s,
  next to two 4K recordings and a stream, in the sun. Keep per-frame Vision work bounded: a second pass on one or two
  crops is fine, tiling the whole frame 3×3 every frame isn't. If something is DirectorLab-only, guard it with a
  config flag (see `recordBoxes` and `identifyRoles`). Report the measured per-frame time on the Mac before and
  after (a Mac is much faster than the phone, so the ratio matters more than the number).
- **Compatibility.** DirectorLab targets macOS 12, the app iOS 17: check the availability of any Vision API you use.
  Keep `FrameFeatures` decoding old `analysis.jsonl` files (new fields optional), and keep `DirectorConfig`'s
  tolerant decoding (add new settings to its `init(from:)`).
- **Don't break CI.** The smoke test (`Tools/ci/smoke_test.sh`) must pass. It also fails if DirectorLab peaks above
  1 GB of memory. Push to the branch and run CI before saying something works on the phone side.
- **Git.** Commit on `claude/eager-hawking-x2wgz2` in small, described steps, and push. Don't push to `main`, open
  PRs or merge without the owner asking. Never commit video, frames from the owner's games, or anything in your work
  folder. If you add a small set of test frames to the repo for CI, ask the owner first (it's their footage).
- **Docs.** When behaviour changes, update `README.md` and `docs/HowItWorks.md` (4.3 tracker, 4.14 roles, Part 13)
  in the same plain style.

## 7. Reporting

Keep the owner in the loop without making them do the work:

- After setup: what builds, how you're running DirectorLab (local or CI), and the baseline numbers.
- After each step in the work plan: the results table row, plus 2–4 representative plate-crop images (point to
  their paths), what changed, and what you're trying next.
- Ask the owner only for footage, judgement calls ("is this the catcher?" when you can't tell), installs, or
  decisions like adding a model.
