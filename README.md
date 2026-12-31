# BaseballCam

Proof-of-concept iPhone app for recording and live-streaming baseball games from a
tripod behind home plate. It records the **wide** and **zoom (telephoto)** cameras at
the same time, uses on-device Vision to decide which shot is live, saves both
full-length videos plus the switch data, and can stream the auto-switched feed to YouTube.

For a step-by-step explanation of how everything works, from the basics up to the auto-switching rules, see
**[docs/HowItWorks.md](docs/HowItWorks.md)**. Each change to people detection and the director, and what it did
to the tests, is logged in **[docs/AlgorithmEvolution.md](docs/AlgorithmEvolution.md)**. Scores on the test clips for
every version of that code are in **[docs/TestResults.md](docs/TestResults.md)** (how: [Tools/Bench](Tools/Bench/README.md)).

## Install with TestFlight

Every pull request and every merge to `main` is signed in CI and uploaded to TestFlight (see
[How changes ship](#how-changes-ship)). After Apple finishes processing it (usually 5–15 minutes), the TestFlight
app on the iPhone offers the update. Signing uses an App Store Connect team API key with Admin access, stored as the
repository secrets `ASC_KEY_ID`, `ASC_ISSUER_ID` and `ASC_KEY_P8`, plus `APPLE_TEAM_ID` (the 10-character Team ID
from the Apple Developer site, Membership details). Bundle ID `com.pmiquelm.baseballcam`.

## How changes ship

Every change is tried on the phone before it reaches `main`.

1. **Work on a branch and open a pull request.** Nothing is pushed straight to `main`.
2. **Every push to the pull request is built, checked, and uploaded to TestFlight.** A newer push cancels the
   older run, so only the latest commit is uploaded. Documentation-only changes don't build.
3. **Try it on the phone.** In the TestFlight app, the build's *What to Test* says where it came from:
   `PR #12: <title>`, the branch and commit, and "Not on main yet". If something's wrong, push a fix to the same
   pull request and a new build follows.
4. **When it works, merge the pull request** (a merge commit, so commit ids stay valid). The merge builds and
   uploads once more, labelled `main`, so the phone ends up on `main` again.

Build numbers are the UTC time of the run, `YYMMDD.HHMM.SS` (e.g. `261129.1532.7`), so they always go up
whichever branch they come from. To change the version people see, edit `MARKETING_VERSION` in a pull request.
TestFlight builds expire after 90 days; **Actions → Build → Run workflow** on `main` makes a fresh one.

**One-time settings** (only the repo owner can change them):
- App Store Connect → the app → TestFlight → your internal group → turn on **Automatic Distribution**, so every
  upload reaches the phone without adding it by hand.
- GitHub → Settings → Branches → **Add branch ruleset** for `main`: *Require a pull request before merging*
  (0 approvals) and *Require status checks to pass* (the `build` check). Under Settings → General, tick
  **Automatically delete head branches**.

## Install without a Mac (free)

Every CI run produces **BaseballCam.ipa**. Install it with SideStore and a free Apple ID. A computer is needed only
once, for the SideStore setup. See **[docs/SideStore.md](docs/SideStore.md)**.

## Build (on a Mac)

Requirements: Xcode 26+, an iPhone with a telephoto lens (designed for iPhone 17 Pro / Pro Max),
and an Apple ID for signing. Multi-camera capture does **not** work in the Simulator.

```bash
brew install xcodegen
cd BaseballCam
xcodegen            # generates BaseballCam.xcodeproj from project.yml
open BaseballCam.xcodeproj
```

In Xcode, open **BaseballCam target › Signing & Capabilities**, choose your Team, and change
the bundle identifier if it's taken. Then build to your phone. Xcode fetches
[HaishinKit](https://github.com/HaishinKit/HaishinKit.swift) (RTMP streaming) via Swift Package Manager.

**CI:** GitHub Actions (`.github/workflows/build.yml`) builds the iOS app and DirectorLab for every pull request and
merge to `main` on a macOS runner, and uploads the app to TestFlight. It also runs DirectorLab end to end on a generated test video, checks the Smart Coach
login against test vectors, and tests `ble_decode.py`. A green check means it compiles. It doesn't mean it has been tested on a phone.

## Using it

1. Mount the phone behind home plate in landscape (USB-C port on the **right**). The app is locked to that orientation.
2. Frame the field: the full-screen view is the live ("program") shot, the small view is the other camera.
   In Settings you can add digital zoom on either lens, e.g. so the zoom shot frames pitcher and batter tightly.
3. Tap **Record**. Both cameras record at the best format the phone can sustain on both at once.
4. Mode: **Auto** (Vision director), or **Wide** / **Zoom** to force a shot. Tapping the small view also forces that camera.
   **Single camera:** Settings › Cameras › **Record** › *Wide only* or *Zoom only* records just that camera, full
   screen. You get one file (`wide.mov` or `tele.mov`), roughly half the storage and less heat, and the best format one
   camera can sustain. There's no switching, and the director's analysis is off. The stream and the pitch-speed graphic
   work the same. *Both* brings back two cameras with auto switching. It can't be changed while recording or streaming.
5. **Go live**: first sign in with Google in **Settings › YouTube live** (the phone then gets its own stream key on your
   channel by itself, and each game gets its own video: see [Game titles on YouTube](#game-titles-on-youtube)), or paste a
   *Stream URL* and *Stream key* from YouTube Studio › Go Live › Stream there instead.
   Going live also starts recording (if it isn't already), so every stream is saved: the recording can't be stopped
   while live, and keeps going after *End stream* until you stop it. A dropped stream reconnects automatically.
6. Recordings are saved to **Files › On My iPhone › BaseballCam › Recordings** (AirDrop the folder to your Mac), or use the folder button in the app.

**When a stream doesn't work:** every step is logged in **Files › On My iPhone › BaseballCam › Stream Logs**
(`stream-YYYY-MM-DD.jsonl`, one JSON line per event, kept whether or not the phone records): going live, YouTube's
answers and errors, the connection, and what YouTube says about the video and the stream key 20 s and 60 s after going
live and every 2 minutes after. If the video still hasn't started after a minute, the camera screen says why: YouTube
isn't receiving this phone's stream, or it is but hasn't started the video. A video the app made that never went live
is deleted on End stream (the log says so). Stream keys are logged by their last 4 characters only. While recording,
the same events go into the recording's `events.jsonl` (kind `stream`).

## Live score from PitchTracker

The stream can show the game situation from [PitchTracker](https://github.com/pmiquelm/PitchTracker), top left:
both teams' runs (a yellow edge on the team batting), the runners, the outs, the inning and the count, and under it
the pitcher with their pitch count and the batter with what they've done so far (`0-1, Strikeout`, then `1-2, K, 1B`).
For a few seconds after each pitch the radar's speed sits in its own yellow cell beside the count. As on TV, the
speed appears once the ball has reached the catcher (1 s after the radar's reading) and the new count 1.5 s after
that, timed from the radar (Pitch radar settings change both). Only pitches are shown: the ball off the bat or the
throw back right after is saved in `radar.jsonl` but not shown. A ball in play, a strikeout or a walk keeps the
scorer's timing, so the graphic never gives away how a play ends. Without a live
score, the speed alone is shown in the same style, also top left.

1. In PitchTracker, tick **Live score on the stream** on **New game**. The scorer keeps the runs and the runners up to
   date there (walks, home runs and the third out move them by themselves).
2. In PitchTracker, **Settings › Camera (BaseballCam) › Share camera code**, and get that code to the camera phone.
3. Here, **Settings › Live score**: turn it on, **Paste** the code, and check the **sheet code** matches the one in
   PitchTracker's Settings. (A team dashboard link works too, but only reads: no speeds or video go to the sheet.) *Now* shows what's coming in, and a small copy of the graphic appears on the camera screen.

**Live BP** works the same way: tick **Live on the stream** on PitchTracker's Live BP setup (or **☰ › Turn on live
graphic** during the session). The graphic is then smaller: *LIVE BP*, the team and the count on top (the speed
beside it after each pitch), and the pitcher and the batter with what they've done in this session underneath. No
score, inning, outs or runners. Between at-bats the last batter stays up with their new line until the next is picked.

How it gets here: after every tap, PitchTracker sends the whole situation to its Google sheet script, which keeps it
in memory (not in the sheet). This phone keeps a request open to the script (with the camera code's key), and the script answers it as soon as a newer situation arrives, so a tap gets here a moment after the script
has it (usually 1–3 s after the tap). A change is dated back (to 2.5 s after the pitch's radar reading, or
else to the scorer's tap), as far as the stream delay allows, so on the delayed stream the count changes right
after the pitch. That needs the tap to reach this phone within about *stream delay − 3 s* of the pitch: with a
slow scorer or script, raise the stream delay. If a request fails, the
graphic keeps the last situation; it comes down when the scorer turns live off, or after 45 minutes without news.

- **The small copy on the camera screen** shows the pitch speed when the stream does (Pitch radar › *Show on
  stream*), at the moment it appears before the stream delay.
- **On the stream only, by default.** *Also in recordings* burns it into every frame of the files while a game is
  live (more GPU work and heat). The pitch speed goes into the files as before (Pitch radar › *Show speed in saved video*).
- Every change is logged in `events.jsonl` (`"kind": "live"`) with the whole situation and `tapToCamera`, the
  seconds from the scorer's tap to this phone.
- The pitch radar settings still decide whether the speed is on the stream and in the files.
- **Pitch speeds go to the sheet by themselves.** With the radar connected, each reading matched to a pitch of the
  live score is written to the sheet's **PitchSpeeds** tab with that pitch (the live score carries its id), and the
  team dashboard shows them (*Pitch speed* on the Pitchers tab). They wait on this phone until the sheet confirms
  them: **To the sheet** in Settings › Live score shows how many are waiting and sent.
- **The game's video goes on the team dashboard by itself.** Streaming to a YouTube video (signed in with Google)
  while a game is live, this phone writes which video it is and when it started into the sheet's **Videos** tab, and
  the dashboard works out every at-bat's time in it. **To the sheet › Game video** says when it's linked. Live BP
  works the same. See [HowItWorks 14.7](docs/HowItWorks.md#147-pitch-speeds-and-the-games-video-to-the-sheet).
- The code is remembered (only deleting the app forgets it). If someone replaces the camera code in PitchTracker,
  paste the new one.
- How it all works, step by step: [HowItWorks.md, Part 14](docs/HowItWorks.md#part-14-live-score-from-pitchtracker).

## Heat

When the phone gets hot, it lowers quality automatically. It reads iOS's thermal state and the cameras'
system-pressure level, and uses whichever is worse. At *serious*, it takes one step, waits 45 s to see whether that
helped, then takes the next step. At *critical* it waits only 10 s. The steps, in order:

1. Savings that don't affect the footage: Vision analysis at half rate, and a dimmer screen.
2. Frame rate, **zoom camera first, then wide**: 60 → 30 → 24 fps.
3. Resolution, zoom camera first, then wide: for example 4K → 1080p → 720p.

The lowest frame rate and resolution are set in Settings. After 3 minutes at *nominal*, or 10 minutes at *fair*,
it undoes one step at a time in reverse order. The HUD shows each camera's current format in orange while
reduced. Every change is logged to `events.jsonl` with its time on the video timeline.

**Frame-rate drops stay in the same file. A resolution drop starts a new file** for that camera, for example
`wide.mov` (4K) and then `wide-2.mov` (1080p). The footage is stored at its real size, never upscaled, so you get the
full heat and storage savings. All files sit on the shared timeline: file-local time 0 of `wide-2.mov` is the moment
it started. `segments.jsonl` (crash-safe) and `switches.json` → `videoSegments` list which file covers which stretch
of time. DirectorLab (`analyze`, `retune --render`, `export`) reads each camera's files as one continuous video. The
upload export comes out seamless, at the size of the first file.

Shade and airflow still matter most. Keep the phone out of direct sun (a white cover helps), don't use a thick
case, and power it with a cable rather than a battery pack strapped to it.

## Speed test (pitch detection)

**Settings › Speed test** runs the live pitch detector (V4 Lite or V4 Full) on a saved clip or while filming, lists the pitches it calls and
measures if this phone keeps up. The stream doesn't show them. What it measures, what's missing and how to compare with the Mac: [docs/SpeedTest.md](docs/SpeedTest.md).

## Recording to an external SSD

Pro iPhones can write straight to a USB-C SSD, which avoids filling the phone and avoids copying afterwards.

1. **Connect the drive.** Format it exFAT (works on Mac and Windows) or APFS. Use a **USB-C hub with Power Delivery
   passthrough**, so the phone charges while the SSD is connected. Charger → hub, SSD → hub, hub → iPhone.
2. **Choose the folder.** Settings › **Recording location** › *Choose drive folder…*, pick a folder on the SSD, and
   turn on *Record to external drive*. You only do this once; the app remembers the folder. Recordings go into
   `BaseballCam Recordings/<date>/` there.
3. **Check the HUD.** It shows the free space and where the app is recording (drive or iPhone).

- **If the drive isn't plugged in when you start,** the app records to the iPhone and tells you.
- **If the drive is unplugged mid-game,** recording **continues on the iPhone**:
  - New files go to `Recordings/<date>-continued/`, on the same timeline, with logs named `*-continued.jsonl`.
  - The files on the drive keep everything up to their last 10-second save.
  - Afterwards, plug the drive back in and use **Recordings › Move to drive**. That copies the rest of the game into
    the drive folder, and `directorlab export` then treats it as one game.
- **Test it at home first:** pull the cable during a short test recording, then move the files back.
- **Tape or strap the cable** to the tripod.

## Getting the files off the phone

Everything stays inside the app. **Nothing is saved to Photos**, and the fragments every 10 s are internal to each file.
They let a file survive a crash; they don't create separate clips. Ways to get a game off the phone:

| Method | Speed | How |
|---|---|---|
| **Mac, USB-C cable** | Fast with a USB 3 cable (10 Gb/s). The cable that comes with the iPhone is USB 2 (≈40 MB/s, ~35 min for 80 GB) | Finder › your iPhone › **Files** tab › BaseballCam › drag the `Recordings` folder to the Mac |
| **External SSD on the phone** | Fast, no computer needed | Record straight to it (see above), or copy afterwards: Files app › On My iPhone › BaseballCam › Recordings › long-press › Copy › paste onto the SSD |
| **AirDrop** | Fine for a single game, slower for many | Files app › select the folder › Share › AirDrop |

USB 3 speeds need a Pro iPhone and a cable that supports them. The cable must be labelled USB 3 / 10 Gb/s or be Thunderbolt.

## Scheduled start

Set the phone up early, frame the shot, then tap the **clock** button and pick a start time. Choose record,
or record and stream (a stream is always recorded too), and optionally an auto-stop after 1.5–4 h. Then tap **Arm**.

- **Standby while waiting.** Until warm-up the cameras are off and the screen is black and dim, with a countdown.
  Waiting 30 minutes costs almost no battery and builds up no heat. *Wake now* turns the cameras on early, to check
  the framing.
- **Warm-up.** The cameras come back on a few minutes before the start (3 by default), so focus and exposure settle.
- **At the start time,** recording and/or streaming start on their own. The schedule then disarms itself.
- **The app must stay open on screen.** iOS doesn't let apps use the camera in the background. Screen auto-lock is
  turned off while armed. If the phone gets locked or you switch apps anyway, notifications at warm-up and start
  ask you to open the app. If it's opened within 15 minutes of the start time, it starts right away.
- **Checks before arming:** battery level and charging, and free space for the planned duration.

For the stream, sign in with Google so arming creates the game on YouTube with its own title (next section).
Otherwise either use YouTube's default "Stream now" key, or schedule the broadcast in YouTube Studio for the
same time with *Auto-start* on. Viewers see the game after the stream delay (5 s by default).

## Game titles on YouTube

Signed in with Google, each game streams to its own YouTube video. Either make the videos ahead of time in
YouTube Studio (so you can share the links days before), or let the app make one when you go live.

- **Go live** lists your live and upcoming YouTube videos, plus **New video…**. Pick the game. A new video asks
  for the title, filled in from the live score's team names when PitchTracker has a game live, otherwise with
  the last title used. A few seconds after it goes live, the app sets its thumbnail: a frame from the stream with
  the title and date on it (**Settings › YouTube live › Thumbnail from the camera**; the channel needs custom
  thumbnails allowed, i.e. a verified phone number). Videos made in YouTube Studio keep their own thumbnail.
- **Scheduled start** has the same choice. Picking a game made in YouTube Studio sets the start time to the
  game's. A new video is created on YouTube when you arm; changing the schedule replaces it, cancelling deletes it.
- **Picking a game** ties that video to the phone's stream key, turns its auto-start on and auto-stop off, and
  unties any other upcoming game from the key, so YouTube can't start game 2 of a double-header instead of game 1.
  If another phone is already streaming to that game, it says so and doesn't start.
  The app never deletes a video you made in YouTube Studio.
- **End stream** ends the YouTube video. YouTube's own auto-stop is left off on purpose: it would end the video
  if the connection dropped for a moment, and the rest of the game would go nowhere. If the app is killed
  mid-game, end it in YouTube Studio.
- Privacy (public, unlisted or private) and a description for every game are in **Settings › YouTube live**.
- **The stream key is automatic, one per phone.** Signed in, each phone makes its own key on the channel
  (*BaseballCam · iPhone · 3F2A9C* in YouTube Studio) and streams there. So several phones, say one per team on
  different fields, can be live on the same channel at once: each just picks its own game under **Go live**, and
  nobody copies keys. Deleting and reinstalling the app makes a new key; the old one can be deleted in YouTube Studio.
  The **Stream key** picker in Settings can choose one of the channel's other keys by hand instead (*Automatic*
  goes back). After signing in with another
  account, the old channel's key is replaced by the new channel's default, and signing out clears it, so the app
  can never stream to a channel you're no longer signed in to. Before every game the key is checked against the
  signed-in channel again.
- If YouTube can't be reached when you go live, the stream starts anyway with the stream key's own settings.

**Double-header, set up days ahead (on a computer).** In YouTube Studio: **Create › Go live › Manage ›
Schedule stream** (or the calendar icon). Make one per game with its title, time, privacy and thumbnail. The
stream key and the auto-start/auto-stop settings don't matter: the app sets them when you pick the game. Share
the two links. At the field: **Go live** › game 1. After it, **End stream**, then **Go live** › game 2.

**Set up.** Open **Settings › YouTube live**, tap **Sign in with Google** (at the top) and sign in with the
Google account of the channel you stream to. Google says the app isn't verified: tap **Advanced › Go to
BaseballCam (unsafe)**, then allow access to the YouTube account. That's all: the app's Google client ID is built
in, so anyone with the TestFlight build can sign in with their own channel. Up to 100 Google accounts in total can
sign in while the project is unverified, and all of them share its free daily allowance (10,000 units, about 200
per game).

**Your own Google Cloud project (optional).** The built-in client ID belongs to the owner's Google Cloud project,
which is set up as below. Someone who'd rather not depend on it can make their own, the same way, and paste its
client ID under **Settings › YouTube live › Advanced: your own Google project**. The steps take about 10 minutes,
on a computer or in Safari on the phone, and are free:

1. Go to [console.cloud.google.com](https://console.cloud.google.com), signed in with the Google account that
   owns the YouTube channel. Create a project, e.g. *BaseballCam*.
2. **APIs & Services › Library**: search for **YouTube Data API v3** and tap **Enable**.
3. **Google Auth Platform** (or *OAuth consent screen*): start it, app name *BaseballCam*, your email,
   audience **External**.
4. **Audience**: tap **Publish app** (to *In production*). Left in *Testing*, Google throws the sign-in away
   every 7 days. You don't need Google's verification for your own use: when signing in, Google says the app
   isn't verified. Tap **Advanced › Go to BaseballCam (unsafe)**. That warning only means Google hasn't reviewed
   your own project.
5. **Clients › Create client**: type **iOS**, bundle ID `com.pmiquelm.baseballcam`. Copy the **Client ID**
   (it ends in `.apps.googleusercontent.com`).
6. In the app: **Settings › YouTube live › Advanced: your own Google project**, paste the client ID, then tap
   **Sign in with Google** and allow access to your YouTube account.

The sign-in is kept in the phone's Keychain. A client ID isn't secret: it only names the project to Google, and
can't do anything without someone signing in.

## Output files

Each recording is a folder named `YYYY-MM-DD_HH-mm-ss/`:

| File | Contents |
|---|---|
| `wide.mov` | Full-length wide camera (HEVC + mic audio). Followed by `wide-2.mov`… if the phone got hot and its resolution dropped |
| `tele.mov` | Full-length zoom camera (HEVC + mic audio). Followed by `tele-2.mov`… likewise |
| `segments.jsonl` | Which file covers which part of the timeline (crash-safe) |
| `switches.json` | Final switch list and segments (written when you stop) |
| `switches.jsonl` | The same switch events, written as they happen. This survives a crash. |
| `analysis.jsonl` | Vision and motion features for every analysed frame (≈10/s), for tuning the director offline |
| `radar.jsonl` | Pitch speeds from the radar gun, if one is connected |
| `session.json` | Devices, format, hardware cost, director settings |
| `events.jsonl` | Notable events on the timeline: heat steps, and every live score change (`"kind": "live"`) |

**All video files share one timeline.** Their sessions start at the same host-clock instant, so
`t = 12.5 s` in `wide.mov` is the same moment as `t = 12.5 s` in `tele.mov`. The files are
written in 10-second fragments, so a crash or dead battery loses at most the last few seconds.

`switches.json`:

```json
{
  "version": 1,
  "files": { "wide": "wide.mov", "tele": "tele.mov" },
  "video": { "width": 3840, "height": 2160, "fps": 30 },
  "duration": 7342.1,
  "initialCamera": "tele",
  "switches": [
    { "t": 61.82, "detectedAt": 62.41, "camera": "wide", "reason": "ballInPlay:runners", "confidence": 0.74, "source": "auto" },
    { "t": 75.10, "detectedAt": 76.60, "camera": "tele", "reason": "deadBall", "confidence": 0.62, "source": "auto" }
  ],
  "segments": [
    { "start": 0, "end": 61.82, "camera": "tele" },
    { "start": 61.82, "end": 75.10, "camera": "wide" }
  ]
}
```

- `t` is where an edit should cut. For automatic switches it's **back-dated** to when the action began,
  because the director only becomes confident a few hundred milliseconds later.
- `detectedAt` is when the live stream actually switched.
- `segments` is the ready-made edit decision list (EDL).
- In `switches.jsonl` only, a line with `"source": "veto"` means the previous auto switch was cancelled as a
  false alarm, so drop that switch. Vetoed switches never appear in `switches.json`.

## How the auto director works

### Who is who (no setup)

The analyzer also works out who each person is, with nothing to mark by hand (`RoleClassifier`). It's built to
work from any camera behind the plate: low behind a backstop, high and far back, a wide-angle lens right behind
the umpire, day or night.

1. **It learns the field.** Between plays, when nobody is running, the biggest person standing still with someone
   beside them is the umpire, nearest the camera. Home plate is in line with them, at the depth of the people
   beside them (catcher, batter). The height of a standing person there (the batter) is the yardstick for
   everything else, so it doesn't matter whether the umpire looks 1.2× or 2.5× bigger. The biggest still person
   well under half that size, above the plate and roughly in line with it, is the pitcher: their feet are the mound.
   All of this is the median of the last 300 samples, so a wrong start (people on the field before the game) is
   forgotten within a minute or so, and it starts again whenever most of the picture changes at once (the camera
   was moved or bumped).
2. **It assigns roles.** The umpire is the person behind the plate who looks clearly bigger than a batter there
   (nobody that big: no umpire in view, as in some youth games). The catcher is in front of the umpire, crouched or
   small for that depth (half hidden behind the umpire). The batter stands at the plate's depth, full size, beside
   the catcher/umpire column, or clearly in front of the umpire when the camera is high. Never the only person in
   the column: an unknown is better than a wrong batter. The person on the mound is the pitcher. Everyone else is a
   runner while running, otherwise a fielder. *Crouched* and *hands up* come from Vision's body pose.
3. **Roles stick to the person.** The tracker keeps an id per person, and the role stays with that id, so the batter
   is still the batter while running to first. A catcher hidden behind the umpire is kept for up to 4 s.

Roles are logged with every frame (`scene` in `analysis.jsonl`) and the director uses them (below). Turn them off
in Settings (*Identify players*) to skip the body-pose analysis and the role-based switching.

`FrameAnalyzer` runs on wide-camera frames, throttled to 10 per second, off the capture thread:

- **Motion:** frame-differencing on a 96×54 luma grid. The top 20% of the frame (sky, stands) is ignored.
  A change in overall brightness (auto-exposure, a cloud) is removed first. If more than half the frame changes at
  once, it's the camera (shake, an exposure or focus jump), not a play, and the director ignores that frame.
- **People:** Vision `VNDetectHumanRectanglesRequest`. Vision shrinks its input, so on a whole 16:9 frame it misses
  most players; it runs on two overlapping halves instead, plus a crop around the plate and one around the mound
  once they're learned. A body pose that no box explains also counts as a person. A tracker follows each person
  from frame to frame (on their predicted position) and measures their speed over about 0.4 s, in **body heights
  per second** (their own box height). That means the same near the plate and in the outfield: walking ≈ 0.8,
  jogging ≈ 1.7, sprinting ≈ 4.5. Running counts from 1.5.
- **Tele motion:** the same differencing on the zoom camera. It's logged but not used for decisions yet.

`DirectorEngine` is a two-state machine:

- **resting → action (switch to Wide):** wide-camera motion stays above *N ×* the learned calm baseline over a
  big enough area, or at least two people are running, for 0.5 s; or the batter runs for 0.3 s right after a pitch.
- **action → resting (switch to Zoom):** things stay calm for 3 s, or the pitcher is back on the mound and a batter
  in the box, both still, for 1.5 s; and the wide shot has lasted at least 5 s.
- **A ball in play needs a pitch:** when the pitcher and batter haven't been set up in the last 12 s (a mound visit,
  a pitching change, between innings, warm-up pitches with nobody batting), motion and runners need twice the
  evidence. This only applies while the roles are reliable (the full set-up seen in the last 2.5 minutes);
  otherwise the director goes by motion and runners alone.
- **Baseline:** the 60th percentile of motion while resting, over a rolling 45 s window, so it adapts to wind, flags and crowd movement.
- **Anti-flicker:** there are at least 2 s between any two cuts.
- **Dropouts:** a gap of up to 0.3 s, such as Vision losing a runner for a frame, doesn't restart the trigger or calm
  timer. At least 60% of the frames in the streak must still count.
- **Hindsight veto:** if a "ball in play" dies out within 1.5 s of the switch (catcher's throw back, pickoff move,
  a coach walking out), the switch is erased as if it never happened.

### Delayed live stream (hindsight switching)

By default the stream runs **5 s behind real time**. `StreamDelayBuffer` keeps both cameras, scaled to the stream size,
for that long, and only decides which camera to send when a frame leaves the buffer. So the live stream gets the same
benefits as the recorded edit:

- Cuts to wide land where the play actually started, back-dated about 0.8 s, not when the director became sure.
- Vetoed false alarms are never shown on the stream.

The delay has to cover how far back the director looks. Settings warns you if it's set too short. That's about 2.6 s
with the default settings: trigger hold + cut lead + veto window. The live score needs more: a score change is dated
back to the scorer's tap, by up to the delay minus 0.5 s, so 5 s hides even a slow trip through the sheet script.
The buffer holds uncompressed frames of both cameras at the stream size: about 187 MB per second of delay at
1080p30, so about 930 MB for 5 s (twice that at 60 fps; at 720p, about 410 MB). Frames are copied into the app's own memory, so the cameras' capture buffers
are never held up. Set the delay to 0 to stream in real time; the stream then cuts when the director decides.
The on-screen preview is always real time, and the HUD shows which camera is on air on the stream.

Because a delay makes hindsight cheap, you can also raise *Trigger hold*, for fewer false triggers, without the cut
coming later, as long as the delay still covers it.

All thresholds can be changed in Settings, and every analysed frame is saved to `analysis.jsonl`.
That means you can record a game and retune the thresholds offline, or later train a Core ML
classifier on the recorded games, without recording again.

## Testing the switching before the season

You don't need a live game to test the switching. **DirectorLab** is a Mac command-line tool that replays video files
through the *same* `FrameAnalyzer` and `DirectorEngine` code the app runs. It writes `switches.json`, and it can render
the switched result as a video you can watch, with a debug overlay. The test videos and results so far are in
[docs/AlgorithmEvolution.md](docs/AlgorithmEvolution.md). The test bench ([Tools/Bench](Tools/Bench/README.md)) runs
it over a fixed set of clips with ground truth, and every change to the detection code must record its scores in
[docs/TestResults.md](docs/TestResults.md) (CI checks).

```bash
Tools/directorlab analyze ~/Movies/last-season-game.mov --render
open ~/Movies/last-season-game-lab/program.mov
```

The first run generates the Xcode project and builds the tool, which needs XcodeGen and Xcode. Later runs reuse the build.

**No Xcode, or an older Mac?** Every CI run also produces a ready-made **DirectorLab-mac.zip**: GitHub › Actions ›
the latest *Build* run › Artifacts. It runs on macOS 12 or later, on Intel and Apple Silicon. Unzip it, then:

```bash
cd ~/Downloads/DirectorLab-mac
xattr -cr .                  # clear the "downloaded from the internet" flag so macOS lets it run
./directorlab help
```

Use `./directorlab` wherever these docs say `Tools/directorlab`. You don't need git or the source code.

**Straight from YouTube.** `analyze` also takes a YouTube link. Put it in quotes:

```bash
./directorlab analyze "https://www.youtube.com/watch?v=VIDEO_ID" --start 600 --duration 300 --render
open ~/Movies/DirectorLab/VIDEO_ID-lab/program.mov
```

- The first run downloads the video (up to 1080p) to `~/Movies/DirectorLab/VIDEO_ID.mp4`. Later runs reuse that file.
- It uses yt-dlp, which is included in DirectorLab-mac.zip. If you built DirectorLab yourself, install it with
  `brew install yt-dlp`. If YouTube downloads start failing, update it: `./yt-dlp -U`.
- With ffmpeg installed, the sound is downloaded too. Without it, the video is downloaded without sound, which the
  analysis doesn't need.
- If YouTube says *"Sign in to confirm you're not a bot"*, add `--cookies-from-browser safari` (or `chrome`,
  `firefox`) to use the browser where you're signed in to YouTube. Safari may ask you to give Terminal Full Disk Access.
- Videos that are still live don't work. Wait until the stream has ended.
- **Don't use a stream that BaseballCam itself switched.** It cuts between the wide and zoom cameras, and the
  director only understands the wide shot. A zoomed-in pitcher looks like a huge burst of motion. To check the
  app's own decisions, use the recording folder from the phone instead: `analysis.jsonl` there is all `retune` needs.
  A stream with the camera forced to **Wide** is fine.

**What footage works.** Anything shot from a fixed camera behind home plate:

- **Best:** your own phone videos from past seasons, shot from behind the backstop.
- **Good:** "full game" uploads of youth or amateur games filmed from behind the backstop.
  For your own testing only; for example `yt-dlp -f "bv*[height<=1080]+ba" <url>`.
- **Won't work:** TV broadcasts. They are already edited (cuts and pans look like action) and shot from center field.

**Simulated zoom camera.** With only one wide video, the zoom shot is simulated by cropping the middle of the frame.
Adjust the crop with `--fake-tele x,y,w,h` (normalised, top-left origin) until it frames the pitcher and batter:

```bash
Tools/directorlab analyze game.mov --start 600 --duration 300 --render --fake-tele 0.4,0.32,0.2,0.2
```

In `analyze` and `detect`, the analyser also gets that simulated zoom picture, as the app gets the real one (it
finds people there too). It's cut from the video at full resolution, so from a 4K video it has real extra detail,
like a zoom lens. `--tele-nominal x,y,w,h` starts the analyser from a deliberately wrong guess of where the zoom
picture is, to check it finds the right place (see How It Works 4.3).

`--start` and `--duration` let you iterate on one inning instead of the whole game. x and y are the crop's top-left
corner, w and h its size, all as fractions of the frame: raise x to move right, raise y to move down, and keep w = h.
`program.mov` draws the crop as a rectangle on the wide shot, so you can see straight away whether it frames them.
The crop doesn't change the cuts, so try new values with a fast re-render instead of a new analysis:

```bash
Tools/directorlab retune game-lab/analysis.jsonl --render --video game.mov --start 600 --duration 60 --fake-tele 0.3,0.35,0.2,0.2
```

**Reading the output (`<input>-lab/`):**

| File | What it's for |
|---|---|
| `program.mov` | The debug view: the wide camera with an overlay that explains every shot (see below). `--no-overlay` renders the switched video instead |
| `summary.txt` | Cut list with timecodes, so you can scrub straight to each cut and check it |
| `switches.json` | Same format as the app writes |
| `analysis.jsonl` | Features for every analysed frame |
| `vetoes.json` | False alarms the director cancelled |
| `director.json` | The exact settings used for this run |

Add `--live-timing` to render what a zero-delay stream would look like: cuts at detection time, vetoes visible.

**The debug view explains every shot.** The picture is always the wide camera, because that's all the director
looks at. Which camera is on air is drawn on top of it:

- **Frame border and chip:** orange = Wide, blue = Zoom.
- **Zoom shot:** the `--fake-tele` crop is drawn as a blue rectangle. While the zoom shot is on air, the rectangle is
  solid and everything outside it is dimmed. While wide is on air, it's dashed. With a real `tele.mov`, a banner
  says the zoom camera is on air.
- **People:** a box around everyone Vision finds. Orange with *RUNNING 3.2* (body heights per second) when they
  count as running, white with their speed when tracked but slower, dashed grey while too new to measure.
  The top band the director ignores is shaded.
- **Who is who:** each box is labeled PITCHER, CATCHER, UMPIRE, BATTER, RUNNER or fielder, in its own colour, with a
  stick figure from Vision's body-pose detection. A batter running to first reads *BATTER RUNNING 4.1*. Home plate
  (◆) and the mound (●) are marked where the app learned them, and the *Players* row lists who it found.
- **Top left, why this camera:** the reason in words, with the numbers the director saw when it decided. For example
  *BALL IN PLAY: PLAYERS RUNNING, 3 people running faster than 1.5 body heights/s (trigger: 2) for 0.5 s*, or
  *PLAY OVER, calm for 3.0 s… the play lasted 9 s*. Below that: how long it's been on air, how far the cut was
  back-dated, and the confidence.
- **Bottom, what the director sees right now:** motion against the calm and play thresholds, runners against the
  trigger count, and the trigger or calm timer filling up. A red line says when a switch is due but held back
  (*min wide shot 3.2 / 5.0 s*), and a yellow one when a frame is ignored for camera shake.
- **Timeline:** 10 s either side of now, with each shot, every cut (white line), vetoed false alarms (red ✕), and
  the play signal (orange) and calm signal (blue) for every analysed frame.
- **Flashes:** a big *CUT TO WIDE* on every cut, and *FALSE ALARM IGNORED* when a play is vetoed.

People boxes come from `analyze`. A `retune` of an analysis from an older version, or of a recording from the
app, has no boxes (the app doesn't log them, to keep `analysis.jsonl` small), so the rest of the overlay is
shown without them. To get boxes for an app recording, run `analyze` on its folder.

`summary.txt` gives the same reason in words under each cut. The app logs the director's reasoning in
`analysis.jsonl`, so `export --overlay` shows it for real games too. For recordings from older versions, the
director is replayed with the settings from `session.json`.

**Fast tuning loop.** `retune` skips the video and re-runs only the director over a saved `analysis.jsonl`.
Each run takes seconds:

```bash
Tools/directorlab retune game-lab/analysis.jsonl --set actionMotionRatio=3.5 --set triggerHold=0.8
Tools/directorlab retune game-lab/analysis.jsonl --config my-director.json --render --video game.mov
Tools/directorlab config > my-director.json     # all settings, to edit
```

It works the same on a real recording folder from the app, which uses the real `tele.mov` instead of a crop:
`Tools/directorlab retune ~/Downloads/2026-04-12_10-03-22 --set settleHold=4 --render`.
When you find good values, enter them in the app's Settings, or change the defaults in `DirectorConfig`.

**Checking who is who: `detect`.** To work on people detection and roles, look at stills instead of a video.
`detect` analyses only sampled moments (each with the 2 s before it, so the tracker and roles behave as in the
app) and writes, per moment, the frame with boxes, roles, stick figures and the learned plate and mound, a zoomed
crop of the plate area, contact sheets of 12, `detect.json` and a summary (people per frame, roles found,
analysis time per frame):

```bash
Tools/directorlab detect game.mov --start 600 --duration 600 --every 10     # every 10 s
Tools/directorlab detect game.mov --times 612.4,640,10:41 --save-frames      # exact moments, keep the raw frames
Tools/directorlab detect game.mov --times-file my-test-moments.txt --warmup 6
```

**Upload-quality edit for YouTube.** A live stream's saved copy is only as good as what got streamed, and YouTube
can't replace the file of an existing video. For the good version, export the edit from the full-quality recordings
and upload it as a new video:

```bash
Tools/directorlab export ~/Downloads/2026-04-12_10-03-22        # → program-export.mov
```

- Uses `wide.mov`, `tele.mov` and the recording's own `switches.json`, with the back-dated cuts.
- Keeps full resolution and the original audio, encoded as HEVC at about 37 Mbps for 4K30.
- `--switches` uses a retuned list instead, for example `<folder>-lab/switches.json`.
- Other options: `--codec h264`, `--bitrate 50`, `--size 1920x1080`, `--overlay`.
- If the app was killed before you stopped the recording, the export rebuilds the cuts from `switches.jsonl`.

**Testing the whole app on the phone without a game.** Put the phone on its tripod in front of a TV or monitor that's
playing behind-the-plate footage, full screen. This tests both cameras, recording, switching and the YouTube stream
together. Set the YouTube stream to *Unlisted* or *Private* first. Screen flicker adds some motion noise, so expect
it to trigger a little more easily than on a real field. A scrimmage or batting practice is the next step up.

## Pitch radar (Pocket Radar Smart Coach)

The Smart Coach doesn't use normal Bluetooth pairing. There's no PIN, and it never shows up in iOS Settings ›
Bluetooth. Its own app logs in over Bluetooth LE instead. The password is in the radar's advertisement, and a key
exchange then sets up AES-128 encryption. Until that login is done, the radar sends nothing useful. BaseballCam now
does the login itself. The protocol was worked out from the official Android app by
[python-pocketradar-smartcoach](https://github.com/laszlof/python-pocketradar-smartcoach); details are in
[HowItWorks › Part 11](docs/HowItWorks.md#part-11-pitch-radar).

**Set up (once):**

1. **Force-quit the Pocket Radar app.** The radar takes one phone at a time. If it's connected elsewhere, the scan
   list shows *in use by another phone*.
2. Switch the radar on. Open **Settings › Pitch radar**, leave *Radar type* on **Pocket Radar Smart Coach**, and
   open **Find radar**. Tap **Scan for devices**, then tap the **SC-…** device (marked *Smart Coach*).
3. The status goes *Connecting → Logging in → Connected*, and the battery level appears. Tap
   **Use SC-… as my radar**. That also turns on **Use radar**.
4. Test it: throw a ball past the radar (or tap **Start measuring**). The speed appears under the buttons.

The main screen shows the radar's state under the stream status: green *Radar connected · battery 80%*, yellow
while connecting, red *Radar not connected* (tap it to look for the radar again). Check it before the first pitch.

After that, the app looks for the radar every time it starts, and again whenever the connection drops, so you just
switch the radar on. For games, use the radar's **Constant-on** mode (hold MODE until the screen shows `Con`), so it
measures every pitch without a button press. Run it from a USB power pack: AAA batteries won't last a game.

**If it won't connect:**

- *Logging in to SC-…* stays on, or it says the radar rejected the login: switch the radar off and on. The app
  scans again and retries with the new password by itself.
- *Looking for SC-…* stays on: the radar is off, out of range, or connected to another phone.
- If speeds never appear, start a **capture** in Find radar (below) while you throw a few balls, and share the file.
  The capture logs each message both as received and decrypted (`"kind": "decrypted"`).

### Other radars (or if the Smart Coach protocol changes)

Set *Radar type* to **Other (custom decoder)**. The explorer then subscribes to every characteristic and decodes speeds
with settings you find from a capture:

**1. Capture.** Force-quit the radar's own app, open **Settings › Pitch radar › Bluetooth explorer** and scan. Then:

- Connect to the radar and tap *Use … as my radar*.
- Tap **Start capture**. The app subscribes to every characteristic and logs every byte.
- Throw balls past the radar; a wall works. After each one, type the speed the radar's screen shows and tap **Log**.
  Ten or more different speeds work best.
- Stop the capture and use *Share capture file* to send it to the Mac. It's also in Files › BaseballCam › BLE Logs.

**2. Decode.**

```bash
python3 Tools/ble_decode.py ble-2026-03-01_14-02-11.jsonl
```

The script tries every characteristic, byte offset, number format and scale (tenths, km/h, m/s, …) against your logged
speeds. It prints the settings to enter: speed characteristic, format, offset, scale and, if needed, a packet prefix.

**3. Enter the settings** in Settings › Pitch radar › *Radar decoder* and turn on **Use radar**. The explorer's
*Decoded with current settings* box confirms it works.

**If nothing changes when the radar measures,** the radar probably waits for a "start" command or a login from its
app, as the Smart Coach does. Capture the official app's traffic and copy its writes:

- **iPhone:** install Apple's Bluetooth logging profile from developer.apple.com, then record with PacketLogger
  (in *Additional Tools for Xcode*) while the radar's app connects and measures.
- **Android:** turn on *Developer options › Bluetooth HCI snoop log*, then open the bug report's log in Wireshark
  with the filter `btatt`.

Look for ATT *Write Request* or *Write Command* packets right after it connects. Try them with the explorer's
**Write** section. Once the radar starts sending, add them as **start-up writes** in Settings. Fixed writes can't
replay an encrypted login like the Smart Coach's.

**What you get:**

- Every pitch is logged to `radar.jsonl` in the recording, on the shared video timeline.
- The HUD shows the last pitch.
- On the live stream, a yellow "PITCH 72 mph" graphic appears top left right after the pitch, inside the score
  graphic when there's a live score. With a stream delay, viewers see it at the right moment.
- **Show speed in saved video** (on by default) draws the same graphic into both cameras' files (`wide.mov` and
  `tele.mov`), so it's there in any player or editor. It can't be removed afterwards. Turn it off to keep the footage
  clean. Only the frames that show a speed are copied and drawn on, a few seconds per pitch.
- `directorlab export` and `--render` draw a speed graphic (their own, bottom left) for pitches that aren't already
  in the video. Use `--no-radar` to leave it out.

## Code map

```
BaseballCam/
  App/        BaseballCamApp, AppModel (pipeline orchestration), AppSettings (+Keychain for stream key),
              SpeedTestRunner (Settings > Speed test),
              LiveScore (PitchTracker live score: link, long-polling client)
  Capture/    CameraDiscovery (find wide+tele pair), FormatSelector, MultiCamController (AVCaptureMultiCamSession)
  Recording/  CameraFileWriter (AVAssetWriter per camera), RecordingSession
  Director/   FrameAnalyzer (Vision + motion), DirectorEngine (state machine)
  Shared/     CameraRole, switch-log types, ScoreBug (score + speed graphic), the live pitch detector (Pitch*.swift, see
              docs/SpeedTest.md) and its SpeedTest (shared by the app and DirectorLab)
  Radar/      RadarManager (CoreBluetooth: Smart Coach login, explorer, capture log, configurable speed decoder)
  Streaming/  YouTubeStreamer (HaishinKit RTMP, program feed + audio), StreamDelayBuffer (hindsight switching),
              OverlayTimeline (score and speed graphic, for the stream and the files),
              YouTubeAccount (Google sign-in, YouTube Data API: one titled broadcast per game)
  UI/         ContentView (HUD), DualPreviewView (program + PiP), SettingsView, RecordingsView
Tools/
  directorlab     build-and-run wrapper
  ble_decode.py   finds the radar's speed encoding from a Bluetooth capture
  DirectorLabSources/  Mac tool: video replay, retuning, program rendering
```

Pipeline: every frame from both cameras and the mic arrives on one serial queue (`MultiCamController.dataQueue`).
From there:

- Each frame goes to its own `AVAssetWriter`, and the audio goes into both files.
- Wide frames, plus tele frames for motion, are sent to the analyzer, which drops frames when it's busy.
- For the stream, both cameras and the audio go into the delay buffer. The buffer releases each frame a few seconds
  later, keeps only the program camera's frames, draws the score/speed graphic for that frame's time, and sends them
  to HaishinKit's H.264/AAC encoder and then to YouTube over RTMP. Even with no delay the frames go through the
  buffer, which scales both cameras to the stream size.

## Known limitations and things to test

- **Format "Max":** the phone tries each 16:9 format, best first (resolution × fps, up to 4K60), and keeps the first one
  whose multi-cam `hardwareCost` is ≤ 1. Check **Settings › Device info** to see what it picked. If you see frame drops or
  "HOT", switch to 1080p60 or 1080p30.
- **Storage:** 4K30 on both cameras is roughly 25–30 GB per hour. Settings shows an estimate and the free space.
- **Heat and battery:** two cameras, three encoders and Vision running for 2–3 hours in the sun is a lot.
  Use external power and keep the phone shaded.
- **The live stream** encodes 1080p (or 720p) H.264 from the program camera, with hard cuts and no transition effect.
- **Heuristics:** the director uses rules, not a trained model. Expect false triggers, such as a catcher's throw back
  to the pitcher, pickoffs or a coach walking out, and some late cuts. The logged features are there so this can be improved.
- **Audio:** the built-in mic's back-facing beam.
