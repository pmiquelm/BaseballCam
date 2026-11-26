# BaseballCam

Proof-of-concept iPhone app for recording and live-streaming baseball games from a
tripod behind home plate. It records the **wide** and **zoom (telephoto)** cameras at
the same time, uses on-device Vision to decide which shot is live, saves both
full-length videos plus the switch data, and can stream the auto-switched feed to YouTube.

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

> This code was written without access to a Mac, so expect a few small compile fixes on the first build.

## Using it

1. Mount the phone behind home plate in landscape (USB-C port on the **right**). The app is locked to that orientation.
2. Frame the field: the full-screen view is the live ("program") shot, the small view is the other camera.
   In Settings you can add digital zoom on either lens, e.g. so the zoom shot frames pitcher and batter tightly.
3. Tap **Record**. Both cameras record at the best format the phone can sustain on both at once.
4. Mode: **Auto** (Vision director), or **Wide** / **Zoom** to force a shot. Tapping the small view also forces that camera.
5. **Go live**: paste your YouTube *Stream URL* and *Stream key* (YouTube Studio › Go Live › Stream) into Settings first.
   Streaming and recording are independent, and a dropped stream reconnects automatically.
6. Recordings are saved to **Files › On My iPhone › BaseballCam › Recordings** (AirDrop the folder to your Mac), or use the folder button in the app.

## Output files

Each recording is a folder named `YYYY-MM-DD_HH-mm-ss/`:

| File | Contents |
|---|---|
| `wide.mov` | Full-length wide camera (HEVC + mic audio) |
| `tele.mov` | Full-length zoom camera (HEVC + mic audio) |
| `switches.json` | Final switch list and segments (written when you stop) |
| `switches.jsonl` | The same switch events, written as they happen. This survives a crash. |
| `analysis.jsonl` | Vision and motion features for every analysed frame (≈10/s), for tuning the director offline |
| `session.json` | Devices, format, hardware cost, director settings |

**Both videos share one timeline.** Their sessions start at the same host-clock instant, so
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

`FrameAnalyzer` runs on wide-camera frames, throttled to 10 per second, off the capture thread:

- **Motion:** frame-differencing on a 96×54 luma grid. The top 20% of the frame (sky, stands) is ignored.
- **People:** Vision `VNDetectHumanRectanglesRequest`, plus a simple tracker that turns box movement into speed in frame-widths per second.
- **Tele motion:** the same differencing on the zoom camera. It's logged but not used for decisions yet.

`DirectorEngine` is a two-state machine:

- **resting → action (switch to Wide):** wide-camera motion stays above *N ×* the learned calm baseline over a
  big enough area, or at least two people are running, for 0.5 s.
- **action → resting (switch to Zoom):** things stay calm for 3 s, and the wide shot has lasted at least 5 s.
- **Baseline:** the 60th percentile of motion while resting, over a rolling 45 s window, so it adapts to wind, flags and crowd movement.
- **Anti-flicker:** there are at least 2 s between any two cuts.
- **Hindsight veto:** if a "ball in play" dies out within 1.5 s of the switch (catcher's throw back, pickoff move,
  a coach walking out), the switch is erased as if it never happened.

### Delayed live stream (hindsight switching)

By default the stream runs **3 s behind real time**. `StreamDelayBuffer` keeps both cameras, scaled to the stream size,
for that long, and only decides which camera to send when a frame leaves the buffer. So the live stream gets the same
benefits as the recorded edit:

- Cuts to wide land where the play actually started, back-dated about 0.8 s, not when the director became sure.
- Vetoed false alarms are never shown on the stream.

The delay has to cover how far back the director looks. Settings warns you if it's set too short. That's about 2.6 s
with the default settings: trigger hold + cut lead + veto window. The buffer costs about 560 MB of RAM at 1080p30 with
3 s of delay (twice that at 60 fps). Frames are copied into the app's own memory, so the cameras' capture buffers
are never held up. Set the delay to 0 to stream in real time; the stream then cuts when the director decides.
The on-screen preview is always real time, and the HUD shows which camera is on air on the stream.

Because a delay makes hindsight cheap, you can also raise *Trigger hold*, for fewer false triggers, without the cut
coming later, as long as the delay still covers it.

All thresholds can be changed in Settings, and every analysed frame is saved to `analysis.jsonl`.
That means you can record a game and retune the thresholds offline, or later train a Core ML
classifier on the recorded games, without recording again.

## Code map

```
BaseballCam/
  App/        BaseballCamApp, AppModel (pipeline orchestration), AppSettings (+Keychain for stream key)
  Capture/    CameraDiscovery (find wide+tele pair), FormatSelector, MultiCamController (AVCaptureMultiCamSession)
  Recording/  CameraFileWriter (AVAssetWriter per camera), RecordingSession, SwitchLog (JSON/JSONL)
  Director/   FrameAnalyzer (Vision + motion), DirectorEngine (state machine)
  Streaming/  YouTubeStreamer (HaishinKit RTMP, program feed + audio), StreamDelayBuffer (hindsight switching)
  UI/         ContentView (HUD), DualPreviewView (program + PiP), SettingsView, RecordingsView
```

Pipeline: every frame from both cameras and the mic arrives on one serial queue (`MultiCamController.dataQueue`).
From there:

- Each frame goes to its own `AVAssetWriter`, and the audio goes into both files.
- Wide frames, plus tele frames for motion, are sent to the analyzer, which drops frames when it's busy.
- For the stream, both cameras and the audio go into the delay buffer. The buffer releases each frame a few seconds
  later, keeps only the program camera's frames, and sends them to HaishinKit's H.264/AAC encoder and then to YouTube
  over RTMP. With no delay, the current program camera's frames go straight to the encoder.

## Known limitations and things to test

- **Format "Max":** the phone tries each 16:9 format, best first (resolution × fps, up to 4K60), and keeps the first one
  whose multi-cam `hardwareCost` is ≤ 1. Check **Settings › Device** to see what it picked. If you see frame drops or
  "HOT", switch to 1080p60 or 1080p30.
- **Storage:** 4K30 on both cameras is roughly 25–30 GB per hour. Settings shows an estimate and the free space.
- **Heat and battery:** two cameras, three encoders and Vision running for 2–3 hours in the sun is a lot.
  Use external power and keep the phone shaded.
- **The live stream** encodes 1080p (or 720p) H.264 from the program camera, with hard cuts and no transition effect.
- **Heuristics:** the director uses rules, not a trained model. Expect false triggers, such as a catcher's throw back
  to the pitcher, pickoffs or a coach walking out, and some late cuts. The logged features are there so this can be improved.
- **Audio:** the built-in mic's back-facing beam.
