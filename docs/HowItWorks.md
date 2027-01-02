# How BaseballCam works

This document explains the whole app, from "what is a video frame" up to the exact rules that decide when the
live shot cuts from the zoom camera to the wide camera and back. It assumes you are comfortable with logic and
a bit of code, but not that you know iOS, AVFoundation or video engineering.

Read it top to bottom the first time. Each part builds on the one before. The longest part is
[Part 4: the auto director](#part-4-the-auto-director-auto-switching), because that's where the interesting decisions live.

**Contents**

- [Part 0: What problem are we solving?](#part-0-what-problem-are-we-solving)
- [Part 1: Fundamentals](#part-1-fundamentals)
- [Part 2: The big picture](#part-2-the-big-picture)
- [Part 3: Getting frames out of two cameras](#part-3-getting-frames-out-of-two-cameras)
- [Part 4: The auto director (auto-switching)](#part-4-the-auto-director-auto-switching)
- [Part 5: Recording to disk](#part-5-recording-to-disk)
- [Part 6: The delayed live stream (hindsight switching)](#part-6-the-delayed-live-stream-hindsight-switching)
- [Part 7: Sending the stream to YouTube](#part-7-sending-the-stream-to-youtube)
- [Part 8: Staying cool: the thermal governor](#part-8-staying-cool-the-thermal-governor)
- [Part 9: External drive and failover](#part-9-external-drive-and-failover)
- [Part 10: Scheduled start](#part-10-scheduled-start)
- [Part 11: Pitch radar](#part-11-pitch-radar)
- [Part 12: Settings](#part-12-settings)
- [Part 13: DirectorLab: the same brain, offline](#part-13-directorlab-the-same-brain-offline)
- [Part 14: Live score from PitchTracker](#part-14-live-score-from-pitchtracker)
- [Part 15: YouTube games: the Data API and Google sign-in](#part-15-youtube-games-the-data-api-and-google-sign-in)
- [Appendix A: Threads and locks](#appendix-a-threads-and-locks)
- [Appendix B: Every director setting](#appendix-b-every-director-setting)
- [Appendix C: Glossary](#appendix-c-glossary)

---

## Part 0: What problem are we solving?

Picture a youth or amateur baseball game. A parent puts an iPhone on a tripod behind home plate and wants two things:

1. **A recording of the whole game**, good enough to cut highlights from later.
2. **A live stream on YouTube** that's pleasant to watch.

A single fixed shot is a poor fit for both. Zoomed in on pitcher and batter, you see each pitch well, but when the
ball is hit you lose the play. Zoomed out on the whole field, you see every play, but the pitcher and batter are
tiny for the 90% of the game that is "between plays".

TV solves this with a human director who cuts between cameras: tight shot during the pitch, wide shot when the ball
is in play, back to tight once the play is over. BaseballCam does the same thing automatically, using two of the
iPhone's back cameras at once:

| Shot | Lens | When it's "live" |
|---|---|---|
| **Zoom** (called `tele` in code) | the telephoto lens (e.g. 4×) | between plays: pitcher and batter |
| **Wide** | the 1× main lens (or 0.5× ultra wide) | while the ball is in play |

The phone records **both** cameras in full, all game, and separately decides which one is "on air". The decision
is saved as a list of cuts, so the edit can be redone later with different rules, without re-recording.

---

## Part 1: Fundamentals

Skip any of these you already know.

### 1.1 A video is a sequence of still images

A camera produces a still image (a **frame**) many times per second: 30 or 60 **fps** (frames per second). Each
frame comes with a **timestamp**: the instant it was captured. Playback shows the frames at their timestamps.

### 1.2 Pixels, luma and NV12

A frame is a grid of pixels: 3840 × 2160 for 4K, 1920 × 1080 for 1080p. Cameras don't deliver red/green/blue.
They deliver **YUV**: one brightness value per pixel (**luma**, "Y") plus colour information (**chroma**, "UV")
stored at lower resolution, because the eye is much more sensitive to brightness than to colour.

The format the app asks for is called **NV12** (`420YpCbCr8BiPlanar` in Apple's names). It has two "planes":

```
plane 0: Y  (one byte per pixel, 0 = black, 255 = white)   ← the motion detector reads only this
plane 1: UV (interleaved, half width and half height)
```

This matters because the motion detector only needs brightness. Reading plane 0 directly is very cheap: no colour
conversion, just bytes.

On Apple platforms a frame in memory is a `CVPixelBuffer`. A frame together with its timestamp and format
description is a `CMSampleBuffer`. You'll see both names in the code. Audio also arrives as `CMSampleBuffer`s,
each holding a few milliseconds of samples.

### 1.3 One clock for everything

Every timestamp in the app, from both cameras, the microphone and the radar, is on the same clock: the **host
clock** (`CMClockGetHostTimeClock()`), a monotonic clock that counts seconds since the phone booted. That's what
makes everything line up. A wide frame stamped `12345.600` and a tele frame stamped `12345.600` were captured at
the same instant.

When the app writes files, it converts host time to **file time** by subtracting `t0`, the timestamp of the first
recorded frame. So `t = 0` is the start of the recording, and `t = 61.8` means 61.8 seconds in, in *every* file.

### 1.4 Encoding and containers

A raw 4K frame is about 12 MB. At 30 fps that's 360 MB per second, per camera, which is far too much to store. So
frames go through an **encoder** (a dedicated chip on the iPhone) that compresses them:

- **HEVC** (H.265) for recordings: better quality per bit.
- **H.264** for the live stream: what YouTube ingests most reliably.

Encoded video is put into a **container** file, here `.mov`, together with the encoded audio track.
`AVAssetWriter` is Apple's class that does "encode + write into a container".

Encoders compress by describing most frames as "the previous frame, plus these changes". Every so often they emit a
**keyframe**, a frame that stands on its own. You can only start decoding at a keyframe, which is why streams need
one every couple of seconds.

### 1.5 Live streaming with RTMP

YouTube Live accepts a stream over **RTMP**, a long-lived TCP connection to which you push encoded video and audio.
You get a server URL and a secret **stream key** from YouTube Studio. The app uses the open-source library
[HaishinKit](https://github.com/HaishinKit/HaishinKit.swift) for the RTMP part.

### 1.6 Queues (threads)

A phone has several CPU cores. iOS code runs work on **dispatch queues**. A **serial** queue runs one job at a time,
in order. The app uses a few of them so that slow work (Vision, disk) never holds up time-critical work (receiving
camera frames). If a frame isn't taken from the camera in time, it's dropped. Appendix A lists every queue.

### 1.7 Computer vision, the light version

"Is the ball in play?" sounds like a hard AI problem. The app does it with two cheap signals instead of a trained
model:

1. **Motion**: how much of the picture changed since a moment ago.
2. **People running**: Apple's Vision framework finds rectangles around people; tracking how fast those rectangles
   move tells you who is running.

Between pitches, a baseball field is remarkably still: players stand, the pitcher sets. When the ball is hit,
suddenly several people sprint at once. That contrast is what the director exploits.

---

## Part 2: The big picture

```
                    ┌──────────────────────── AVCaptureMultiCamSession ────────────────────────┐
                    │  wide lens ──► wide frames ─┐                                             │
                    │  tele lens ──► tele frames ─┼──►  dataQueue (one serial queue)            │
                    │  microphone ─► audio ───────┘                                             │
                    └───────────────────────────────────────────┬──────────────────────────────┘
                                                                │  AppModel (delegate)
                ┌───────────────────────────────┬───────────────┼──────────────────────────────────┐
                ▼                               ▼                                                  ▼
       RecordingSession                  FrameAnalyzer                                   StreamDelayBuffer
       wide.mov + tele.mov               (analysis queue, ~10/s)                         (both cameras, held ~5 s)
       + logs (.jsonl)                         │ FrameFeatures                                     │
                ▲                              ▼                                                  │ program frames
                │                        DirectorEngine ── DirectorDecision ──► addCut ──────────►│
                └──── record(decision) ◄───────┘                                                  ▼
                                                                                          YouTubeStreamer
                                                                                          (HaishinKit → RTMP)
```

In words:

1. The camera session delivers every frame from both cameras, plus audio, on **one serial queue**.
2. `AppModel` hands each frame to three consumers:
   - the **recorder**, which writes every frame of both cameras to disk;
   - the **analyzer**, which looks at about 10 wide frames per second;
   - the **stream buffer**, which holds both cameras for a few seconds.
3. The analyzer turns a frame into a few numbers (`FrameFeatures`) and gives them to the **director**.
4. When the director decides to cut, it emits a `DirectorDecision`. That decision goes to the recorder (saved as a
   switch) and to the stream buffer (which uses it to pick which camera's frames to send).
5. On the side: the **thermal governor** lowers quality when the phone gets hot, the **scheduler** starts
   everything at a set time, the **radar** adds pitch speeds, and the **live score** from PitchTracker adds the
   game situation. Speeds and score are drawn as one graphic over the stream (and optionally the files), from the
   **overlay timeline** (Part 14).

Where the code lives:

```
BaseballCam/
  App/        BaseballCamApp, AppModel (the wiring), AppSettings, ThermalGovernor, GameScheduler,
              LiveScore (PitchTracker link, polling)
  Capture/    CameraDiscovery, FormatSelector, MultiCamController
  Director/   FrameAnalyzer (motion + Vision), DirectorEngine (the decision rules)
  Recording/  CameraFileWriter, RecordingSession, StorageLocation
  Streaming/  StreamDelayBuffer, YouTubeStreamer, OverlayTimeline (what's drawn over the video, when)
  Radar/      RadarManager
  Shared/     CameraRole, SwitchLog (file formats), Radar, SmartCoach, SpeedBadge, ScoreBug (the graphic)
  UI/         SwiftUI screens
Tools/
  DirectorLabSources/  Mac tool that runs the same analyzer + director over video files or YouTube streams
```

---

## Part 3: Getting frames out of two cameras

### 3.1 Two cameras at once: `AVCaptureMultiCamSession`

Normally an iOS app uses one camera at a time. Since iPhone XS, `AVCaptureMultiCamSession` can run several cameras
together, but only certain *combinations*, and only within a hardware budget (bandwidth from the sensors, image
signal processor time, power).

### 3.2 Finding a pair (`CameraDiscovery.swift`)

The app asks iOS for all back cameras, and also for `supportedMultiCamDeviceSets`, the list of camera combinations
that are allowed to run together. Then it tries pairs in order of preference:

```swift
var candidates: [(AVCaptureDevice?, AVCaptureDevice?)] = [
    (preferredWide, tele),   // e.g. 1x main + 4x telephoto
    (otherWide, tele),       // 0.5x ultra wide + telephoto
    (ultra, main),           // no telephoto: 0.5x as "wide", 1x as "zoom"
]
...
if let w, let t, canRunTogether(w, t) { return CameraPair(wide: w, tele: t) }
```

The pair also computes how much more the tele lens magnifies than the wide one, from the two fields of view:
`tan(fovWide/2) / tan(fovTele/2)`. It's saved in `session.json` for reference.

### 3.3 Picking a resolution and frame rate (`FormatSelector.swift`)

Each camera offers dozens of **formats** (resolution × max frame rate × pixel format). The app:

1. Lists every 16:9, 8-bit, multi-cam-capable format up to 4K on each camera, as **tiers** like 4K60, 4K30,
   1080p60…
2. Keeps the tiers *both* cameras support, at 30 fps or more, sorted by pixels per second (`width × height × fps`).
3. Tries them best first. For each, it applies the format to both cameras and reads `session.hardwareCost`, iOS's
   estimate of how much of the multi-cam budget is used (1.0 = all of it). It keeps the **first tier whose cost is
   ≤ 1.0**.

```swift
for tier in tiers {
    guard let wf = FormatSelector.format(on: pair.wide, matching: tier),
          let tf = FormatSelector.format(on: pair.tele, matching: tier) else { continue }
    try apply(wf, fps: tier.fps, to: pair.wide)
    try apply(tf, fps: tier.fps, to: pair.tele)
    if session.hardwareCost <= 1.0 { return FormatChoice(...) }   // the best one that fits
}
throw CaptureError.noFormatFits
```

When several formats match a tier, it prefers full-range colour, then **binned** formats (the sensor combines
neighbouring pixels, which is cheaper), then the format with the lowest max fps (usually cheaper too).

Both cameras start at the same tier so their files line up frame for frame. (The thermal governor can later change
them independently: see Part 8.)

### 3.4 Wiring the session (`MultiCamController.swift`)

A normal capture session connects inputs to outputs automatically. A multi-cam session needs **manual
connections**, because iOS can't guess which camera should feed which output. For each camera the app creates:

- an input (the lens),
- a **video data output**, which hands every frame to our code,
- a **preview layer**, which draws the live picture on screen,

and connects them explicitly:

```swift
session.addInputWithNoConnections(input)
output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
output.alwaysDiscardsLateVideoFrames = true        // drop a late frame rather than build a backlog
output.setSampleBufferDelegate(self, queue: dataQueue)
session.addOutputWithNoConnections(output)

let connection = AVCaptureConnection(inputPorts: [port], output: output)
session.addConnection(connection)
connection.preferredVideoStabilizationMode = .off  // on a tripod, stabilisation only crops and adds latency
```

The microphone is wired the same way, preferring the back-facing mic beam (pointing at the field).

**The key design choice:** both video outputs and the audio output deliver to the **same serial queue,
`dataQueue`**. Every piece of media arrives one at a time, in order, on one thread. The recorder therefore never
needs to synchronise between cameras.

Autofocus and auto exposure stay continuous. Dropped frames are counted per camera (`DropCounter`) and shown in
the HUD.

### 3.5 The fan-out (`AppModel`)

`AppModel` is the delegate that receives every frame. This is the heart of the pipeline, and it's short:

```swift
func multiCam(_ controller: MultiCamController, didOutputVideo sampleBuffer: CMSampleBuffer, role: CameraRole) {
    recording.get()?.appendVideo(sampleBuffer, role: role)   // 1. every frame to disk
    analyzer.submit(sampleBuffer, role: role)                 // 2. maybe analysed (throttled, never blocks)
    if let buffer = delayBuffer.get() {
        buffer.pushVideo(sampleBuffer, role: role)            // 3a. stream: keep both cameras, pick later
    } else if role == liveProgram.get() {
        streamer.appendVideo(sampleBuffer)                    // 3b. fallback: send the program camera directly
    }
}
```

Each consumer must return quickly, because the next frame is already on its way. That's why the analyzer only
*schedules* its work on another queue.

---

## Part 4: The auto director (auto-switching)

This is the part that replaces the human director. It's split into two classes with a clean boundary:

- **`FrameAnalyzer`** looks at pixels and produces numbers. It knows nothing about baseball.
- **`DirectorEngine`** looks at numbers and decides cuts. It never sees a pixel.

The boundary is the `FrameFeatures` struct. Because features are logged to `analysis.jsonl`, you can re-run the
director over a recorded game with different settings in seconds (Part 13).

```swift
struct FrameFeatures: Codable {
    var hostTime: Double            // when the frame was captured
    var wideMotion: Double          // average brightness change, 0...1
    var wideActiveFraction: Double  // fraction of the picture that changed noticeably, 0...1
    var teleMotion: Double          // same as wideMotion, for the zoom camera (logged, not used yet)
    var people: Int                 // people Vision found in the wide frame
    var movers: Int                 // of those, how many are running
    var maxPersonSpeed: Double      // fastest person, in body heights per second
    var brightnessShift: Double?    // overall brightness change removed before measuring motion
    var globalChange: Bool?         // most of the picture changed at once: ignore this frame
}
```

### 4.1 The idea in one picture

The director is a **state machine** with just two states:

```
              sustained burst of motion, or ≥ 2 people running, for 0.5 s
          ┌──────────────────────────────────────────────────────────────────┐
          │                                                                  ▼
   ┌─────────────┐                                                   ┌──────────────┐
   │   RESTING   │                                                   │    ACTION    │
   │  zoom shot  │                                                   │  wide shot   │
   └─────────────┘                                                   └──────────────┘
          ▲                                                                  │
          └──────────────────────────────────────────────────────────────────┘
              calm for 3 s, and the wide shot has lasted ≥ 5 s
              (or: calm again within 1.5 s of the switch → VETO, as if it never happened)
```

Everything else is detail: how "motion", "running" and "calm" are measured, and timing rules that stop the shot
from flickering.

### 4.2 Measuring motion: `MotionGrid`

The simplest way to detect motion is **frame differencing**: compare this frame to the previous one, pixel by
pixel. Where nothing moved, the difference is near zero. Where something moved, it's large.

Comparing 8 million pixels ten times a second would be wasteful, so the frame is first shrunk to a **96 × 54
grid** of cells (16:9, like the video). Each cell's brightness is the average of 4 sample points from the luma
plane:

```
one cell (e.g. 40 × 40 pixels of a 4K frame)
┌───────────────┐
│   a       b   │     a, b, d, e sit at 1/4 and 3/4 of the cell's width and height
│               │     cell value = (a + b + d + e) / 4
│   d       e   │
└───────────────┘
```

```swift
let a = Int(ptr[(y0 + cellH / 4) * stride + x0 + cellW / 4])
let b = Int(ptr[(y0 + cellH / 4) * stride + x0 + 3 * cellW / 4])
let d = Int(ptr[(y0 + 3 * cellH / 4) * stride + x0 + cellW / 4])
let e = Int(ptr[(y0 + 3 * cellH / 4) * stride + x0 + 3 * cellW / 4])
current[r * columns + c] = UInt8((a + b + d + e) / 4)
```

That's 5,184 cells × 4 reads, about 20,000 memory reads per frame, which is trivial. Then, for each cell, it takes
the signed difference from the same cell in the previous analysed frame (0.1 s earlier).

Before measuring, it removes any change of **overall brightness**. When auto-exposure adjusts, or a cloud covers
the sun, every cell gets brighter or darker by about the same amount. A play only changes a minority of cells, so
the **median** signed difference is that shift, and it's subtracted from every cell:

```swift
let shift = diffs.sorted()[diffs.count / 2]     // the change most of the picture shares
for d in diffs {
    let diff = abs(d - shift)
    sum += diff
    if diff > cellThreshold { active += 1 }     // cellThreshold = 14 out of 255
}
return Result(motion: Double(sum) / count / 255.0,          // wideMotion: mean change, 0...1
              activeFraction: Double(active) / count,       // wideActiveFraction: share of cells that changed
              brightnessShift: Double(shift) / 255.0)
```

Why two numbers? They catch different things:

- **`wideMotion`** (the mean) goes up when *anything* changes, a little or a lot. It's sensitive, but a camera
  shake or a cloud passing over the sun also raises it.
- **`wideActiveFraction`** counts only cells that changed by more than 14/255. Sensor noise and gentle lighting
  changes stay under that, while a running player clears it easily. It answers "is a real chunk of the picture
  changing?"

The top 20% of the frame (`ignoreTopFraction`) is ignored, because from behind home plate that's mostly sky,
stands and the backstop net: things that move without meaning anything.

If more than half the cells changed even after that (`globalChangeFraction`, 0.5), it isn't a play: no play changes
most of the picture at once. It's the camera itself: the tripod shaking, a focus or exposure jump. The frame is
marked `globalChange`, and the director ignores it (4.6).

The zoom camera gets the same treatment on a coarser 48 × 27 grid (`teleMotion`). It's logged but the director
doesn't use it yet. It's there for future tuning (for example, "the batter swung").

### 4.3 Finding people who run: Vision + `PersonTracker`

Motion alone can't tell a sprinting runner from a flag in the wind. So the analyzer also runs Apple's
`VNDetectHumanRectanglesRequest`. It returns a **bounding box** for each person, in normalised coordinates
(0…1 across and up the frame).

**Where to look.** Vision shrinks whatever it's given to a small square before looking. On a whole 1920×1080 frame
that makes players so small that it often finds nobody at all, even the umpire filling a third of the frame. On a
crop of the same frame it finds them. So the analyzer runs it on crops (`personTiles`, `plateZoom`):

- two **halves** of the frame that overlap by 10%. A person on the seam is cut by one half's inner edge; that
  partial box is dropped, because the other half sees them whole;
- once home plate is learned (4.14), a **plate crop** about 2.6 batter-heights tall around it;
- a **mound crop** about six pitcher-heights tall on the learned mound. Before the mound is learned, the line above
  the plate is scanned at three scales, one crop per frame, because how small the pitcher looks next to the batter
  depends on the lens and how far back the camera is (about 1/3 from behind a backstop, 1/10 with a wide-angle
  lens right behind the umpire).

Boxes from all crops are merged with **non-maximum suppression**: of two boxes that are mostly the same person,
the more confident one stays. A small box inside a big one is kept (the pitcher can stand "inside" the batter's
box from this angle). Body pose runs on the plate crop, and a pose that no box explains becomes a person too.
Boxes below `personMinConfidence` (0.3), or whose centre is in the ignored top band, are dropped.

Crops are cheaper than the whole frame, but there are more of them: on an Intel Mac the analysis went from about
240 to 370 ms per frame.

**The zoom camera helps (`teleDetect`, `TeleView`).** The phone already films the zoom shot. Seen from behind the
plate it usually frames the mound, where people are smallest in the wide frame. So people are detected on the
zoom camera's latest frame too and placed in the wide frame. Where the mound (or plate) crop is inside the zoom
picture, that crop is skipped: one detection instead of two, on a sharper picture.

Placing them needs to know where the zoom picture sits in the wide one. Both lenses point the same way, so the
app starts from a centred rectangle sized from the lenses' fields of view and the zoom settings
(`TeleView.nominalRegion`, set by `AppModel` at camera setup and on every zoom change). That's only approximate:
the lenses are a centimetre or two apart and not perfectly parallel. `TeleView` corrects it from people seen by
both cameras at the same moment:

- a person in the zoom picture is matched to a wide-frame box (from the halves, plate or mound crop) in about the
  same place, of about the same size **and shape**. A box around two people standing together is wider and its
  centre sits between them, which used to pull the estimate sideways; only unambiguous matches count;
- where that person's centre is in each picture says where the zoom picture is, and their height (and the distance
  between two people) says how big it is. Medians over the last 60 keep a bad match from moving it.

**Until 10 people have been matched, the zoom picture's boxes aren't used** (they could land beside the right
person and become phantom players), and the crops run as without it. So a zoom camera framed somewhere useless,
or a wrong starting estimate, costs one detection per frame and nothing else. In DirectorLab, from a starting
guess shifted by 3% of the frame and 10% too small, it found the true position to within 0.3% and the size to
within 3% in about ten seconds of play.

**Fewer wide-frame passes (`wideTileEvery`).** The two halves can run only every Nth analysed frame; the tracker
carries people through the frames in between, while the plate crop, mound crop and zoom picture still run every
frame. With the zoom camera and `wideTileEvery = 3`, detection costs about 3.7 Vision requests per frame instead
of 5. On five test videos (1080p, zoom picture simulated) the roles were found as often or more (the pitcher on
one night game went from 10 to 16 of 16), at about 25% less analysis time. It's off (1) by default until its effect
on the director has been checked.

Boxes don't come with identities: Vision doesn't say "this is the same person as last frame". `PersonTracker`
keeps a short **track** per person and matches boxes to tracks one to one, closest pairs first, against where each
track *should* be now (its last position plus its velocity over the last 0.4 s):

```swift
// every (track, box) pair that could be the same person, closest to the prediction first
pairs.sort { $0.distance < $1.distance }
for p in pairs where !trackTaken.contains(p.track) && !boxTaken.contains(p.box) {
    // this box continues this track; each track and each box is used once
}
```

A pair is only allowed if the box is a similar size (within a factor of 2) and no further away than the person
could have run since the track was last seen. A box with no match starts a new track. A track with no box
**coasts** for 0.8 s, so Vision missing someone for a few frames doesn't lose them. A still person whose last box is
mostly covered by a much bigger one (the crouched catcher behind the umpire) is *hidden*, not gone, and coasts for
up to 4 s. A hidden person is picked up again only within 1.5 body heights of where they were hidden: they were
standing still, so a box further off is someone else (the pitcher, the moment their own track lapses). Coasting people are passed on to the roles at their last box. If most of the picture changes at once
(the camera was moved, or the video cut), all tracks are dropped.

**Speed is measured in body heights per second**, using the person's own box height:

```swift
// positions and heights are all in frame-height units
return hypot(last.x - first.x, last.y - first.y) / (last.t - first.t) / meanHeight
```

Why not frame-widths? Perspective. From behind home plate, an outfielder is tiny and a runner near the plate is
big. A sprinting outfielder crosses only a sliver of the frame per second, while a catcher standing up moves a lot
of pixels. Dividing by the person's own height cancels that out: walking is about 0.8, jogging about 1.7,
sprinting about 4.5, near or far. Anyone at **1.5** or more (`runnerSpeed`) counts as a **mover**, except someone
far bigger than a batter at the plate (`nearCameraFactor`): they're walking past right in front of the camera.

Speed is measured over the track's last **0.4 s**, not from one frame to the next, and only once a track has at
least 0.25 s of history. Vision's boxes jitter by a few pixels from frame to frame. On a small, distant player,
that jitter alone used to look like running. Over 0.4 s it averages out.

### 4.4 Never slowing down the cameras: throttling

The analyzer is called for every frame (60 per second per camera at 60 fps), but analyses only about 10 wide
frames per second (`analysisFPS`), and **never queues up work**:

```swift
func submit(_ sampleBuffer: CMSampleBuffer, role: CameraRole) {
    let t = sampleBuffer.presentationTimeStamp.seconds
    let interval = 1.0 / config.analysisFPS
    lock.lock()
    switch role {
    case .wide:
        guard !busy, t - lastWideAnalysis >= interval else { lock.unlock(); return }   // skip
        busy = true
        lastWideAnalysis = t
    ...
    }
    lock.unlock()
    queue.async {                                  // the work happens on the analysis queue
        defer { self.lock.lock(); self.busy = false; self.lock.unlock() }
        let features = self.analyzeWideFrame(pixelBuffer, time: t)
        self.onFeatures?(features)                 // → AppModel.handleFeatures → DirectorEngine.process
    }
}
```

If Vision is still busy with the previous frame, the new one is simply skipped. The worst case is that the
director sees fewer frames per second; the cameras and the recording are never held up. When the phone gets hot,
the thermal governor halves `analysisFPS` (Part 8).

Important consequence for the director: **frames arrive at irregular intervals**. That's why every rule below is
written in *seconds* (`t - since >= 0.5`), never in "number of frames".

### 4.5 What counts as "normal": the adaptive baseline

How much motion is "a lot"? It depends completely on the day. On a still day with an empty field, `wideMotion`
might be 0.003 between plays. On a windy day with trees, flags and a busy crowd, it might be 0.012. A fixed
threshold would either never trigger on the first day or always trigger on the second.

So the director learns what "calm" looks like, continuously. While it's resting (and the current frame isn't hot),
it adds `wideMotion` to a rolling list covering the last 45 seconds (`baselineWindow`). The baseline is the **60th
percentile** of that list:

```swift
private func currentBaseline(at t: Double) -> Double {
    guard baselineSamples.count >= 10 else { return max(config.baselineFloor, 0.01) }  // not enough data yet
    let sorted = baselineSamples.map { $0.v }.sorted()
    let p = sorted[Int(Double(sorted.count - 1) * 0.6)]
    return max(config.baselineFloor, p)
}
```

Why these choices?

- **Only while resting.** If the baseline also learned during plays, a long rally would raise "normal" until plays
  no longer looked unusual.
- **Percentile, not average.** A single gust or a camera bump makes a huge spike. The average would jump; the 60th
  percentile barely moves.
- **A floor (`baselineFloor` = 0.004).** In a perfectly still scene the baseline could approach zero, and dividing
  by it would make sensor noise look like a huge ratio.

Everything is then expressed as a **ratio**: `ratio = wideMotion / baseline`. A ratio of 1 means "as busy as a
normal calm moment". A ratio of 3 means "three times busier than usual".

### 4.6 Hot, calm, and the gap in between

With the ratio in hand, each analysed frame is classified:

```swift
let motionHot  = ratio >= config.actionMotionRatio            // ≥ 2.5 × baseline
              && f.wideActiveFraction >= config.actionActiveFraction   // and ≥ 3% of the picture changing
let runnersHot = f.movers >= config.actionMovers              // or ≥ 2 people running
let isHot  = motionHot || runnersHot
let isCalm = ratio <= config.calmMotionRatio && f.movers == 0 // ≤ 1.5 × baseline and nobody running
```

A frame marked `globalChange` (camera shake, exposure jump, 4.2) is neither hot nor calm, and isn't used to learn
the baseline.

Two things to notice:

1. **Two independent ways to be hot.** Motion catches plays where Vision misses the players (far away, small,
   partly hidden). Runners catch plays where overall motion is modest but people are clearly sprinting.
   `motionHot` also requires the active fraction, so a uniform brightness change (the sun coming out) doesn't
   count.
2. **Hot and calm don't touch.** A frame with ratio 2.0 is *neither* hot nor calm. This gap is **hysteresis**, the
   same trick a thermostat uses: switch the heating on at 19 °C, off at 21 °C, so it doesn't click on and off at
   20 °C. Without it, a motion level hovering near a single threshold would make the shot cut back and forth.

### 4.7 The transitions, in code

Here is the core of `DirectorEngine.process(_:)`, slightly trimmed. It runs once per analysed frame.

**Resting → action (cut to wide):**

```swift
case .resting:
    if !isHot && !ignored { addBaselineSample(f.wideMotion, at: t) }   // learn "calm" only from quiet frames

    hot.update(on: isHot, at: t, tolerance: config.dropoutTolerance)  // the stopwatch (below)
    if let since = hot.since, isHot, t - since >= config.triggerHold, hot.isSolid {
        if !canSwitch { trace.blocker = "min shot length …" }       // due, but too soon after the last cut
        else {
            state = .action
            actionStartedAt = since
            decision = autoSwitch(to: actionCamera, at: t,
                                  cutAt: since - config.cutLeadTime,      // ← back-dated cut (4.9)
                                  reason: "ballInPlay:\(runnersHot ? "runners" : "motion")",
                                  confidence: confidence)
            ...
        }
    }
```

The stopwatch idea: being hot once isn't enough. It has to stay hot for `triggerHold` (0.5 s). But Vision drops a
runner for a frame now and then, and one missed frame shouldn't restart the clock. So the stopwatch is a
**`Streak`** that tolerates short gaps:

- A gap of up to `dropoutTolerance` (0.3 s, three analysed frames) doesn't reset it. A longer one does.
- At least **60%** of the frames since it started must be hot (`isSolid`), so a flicker of hot frames with gaps
  in between doesn't count.
- The current frame must be hot, so a cut never fires in the middle of a gap.

This still filters out short glitches (a bird, a camera bump, a compression artefact) without making real plays
start late.

**Action → resting (cut back to zoom):**

```swift
case .action:
    // (veto check first, see 4.10)
    if isCalm {
        if calmSince == nil { calmSince = t }
        if let since = calmSince,
           t - since >= config.settleHold,                 // calm for 3 s…
           t - actionStartedAt >= config.minWideDuration,  // …and the wide shot has been up ≥ 5 s…
           canSwitch {                                     // …and the last cut was ≥ 2 s ago
            state = .resting
            decision = autoSwitch(to: config.restingCamera, at: t,
                                  cutAt: since + 0.5 * config.settleHold,  // back-dated to mid-calm
                                  reason: "deadBall", confidence: ...)
        }
    } else {
        calmSince = nil
    }
```

The calm timer is the same kind of `Streak`, so one jittery box or one noisy frame doesn't keep the camera on wide
for another 3 seconds. Leaving the action state is deliberately slower than entering it. A play has pauses: the ball is fielded, there's
a beat, then a throw to first. 3 seconds of calm means the play is really over. `minWideDuration` (5 s) guarantees
the viewer has time to take in the wide shot even after a short play.

### 4.8 Anti-flicker

One more global rule, `canSwitch`:

```swift
let canSwitch = t - lastSwitch >= config.minShotDuration   // 2 s
```

No two automatic cuts less than 2 seconds apart, whatever the other rules say. Cutting faster than that looks
broken to a viewer.

### 4.9 Back-dating: cutting where the action *started*

Here's a subtle problem. The director becomes sure the ball is in play only after it has stayed hot for 0.5 s.
By the time it decides, the play started at least half a second ago, more if you count the moment before motion
became strong. If the video cut at the moment of the decision, every cut to wide would come late: you'd miss the
swing and contact.

So each decision carries **two times**:

```swift
struct DirectorDecision {
    let camera: CameraRole
    let hostTime: Double      // when the director decided ("detectedAt")
    let cutHostTime: Double   // where the edit should cut ("t"), possibly in the past
    ...
}
```

For a cut to wide, `cutHostTime = hotSince - cutLeadTime`: the first hot frame, minus another 0.3 s for good
measure. With the defaults, the cut lands about **0.8 s before** the decision.

For a cut back to zoom, `cutHostTime = calmSince + 0.5 × settleHold`: halfway through the calm period, about 1.5 s
before the decision. It's not back-dated all the way to `calmSince` because you want the end of the play (the
throw arriving, the runner reaching the base) to stay on screen.

Two safety rules in `autoSwitch` keep back-dated cuts sane:

```swift
let cut = max(cutAt, lastSwitch + 0.05)   // never before the previous cut
return switchTo(camera, at: t, cutAt: min(cut, t), ...)   // never in the future
```

A recording can obviously use a time in the past: the edit is applied afterwards. A *live* stream can only use
it if the stream is delayed. That's exactly what the delay buffer does (Part 6).

### 4.10 The hindsight veto

The most common false alarm: the pitch is caught, the catcher throws the ball back to the pitcher, and maybe the
catcher stands up and takes a step. For half a second that looks like a play. Others: a pickoff throw, a coach
jogging out to the mound, an umpire walking.

What these have in common: the activity **dies out almost immediately**. A real ball in play keeps going for
several seconds. So, right after a cut to wide, the director watches a short **veto window**:

```swift
case .action:
    if config.vetoWindow > 0, t - actionDetectedAt <= config.vetoWindow {   // within 1.5 s of the decision
        if isCalm {
            if vetoCalmSince == nil { vetoCalmSince = t }
            if let since = vetoCalmSince, t - since >= config.vetoCalmHold {  // calm for 0.5 s
                decision = veto(at: t)
                break
            }
        } else {
            vetoCalmSince = nil
        }
    }
```

A pitch and a swing (with a foul tip, or the catcher chasing the ball a step) don't always calm the whole frame
in time, though: the batter is still waggling the bat and the catcher is standing up. So with the roles
(`roleVeto`, on by default) the window also counts as "calm" when, right after a pitch, the pitcher and batter
have stayed set (4.15) since before the "play" started, nobody counts as running and the batter isn't
running. A real ball in play breaks that almost at once: the batter leaves the box. A play started by the
batter running (`ballInPlay:batter`) is never vetoed this way. On five test videos this vetoed seven false
cuts (swings, a foul tip, between batters, someone walking past the camera) and no real play.

A veto returns to resting and produces a special decision:

```swift
private func veto(at t: Double) -> DirectorDecision? {
    state = .resting
    ...
    programCamera = config.restingCamera
    lastSwitch = lastSwitchBeforeAction   // the false cut doesn't count against minShotDuration
    return DirectorDecision(camera: config.restingCamera, hostTime: t,
                            cutHostTime: actionCutAt,       // ← the time of the cut being cancelled
                            reason: "veto", confidence: 1, isManual: false, isVeto: true)
}
```

The trick is `cutHostTime: actionCutAt`. The veto says "switch back to zoom, starting at the exact moment of the
false cut". In any timeline, a cut to zoom at the same moment as the cut to wide cancels it: the wide shot lasts
zero seconds. Each consumer handles this naturally:

- **The recording** removes the false switch from the list (Part 5.4).
- **The delayed stream** erases the cut from its timeline before any viewer sees it (Part 6.3).

### 4.11 Manual control and settings changes

The user can override the director with the **Auto / Wide / Zoom** picker, or by tapping the small preview.

```swift
func setMode(_ newMode: DirectorMode, at time: Double) -> DirectorDecision? {
    mode = newMode
    switch newMode {
    case .auto:
        hotSince = nil; calmSince = nil
        let target = state == .action ? actionCamera : config.restingCamera
        return switchTo(target, at: time, cutAt: time, reason: "auto-resume", confidence: 1, manual: true)
    case .wide: return switchTo(.wide, at: time, cutAt: time, reason: "manual", ...)
    case .tele: return switchTo(.tele, at: time, cutAt: time, reason: "manual", ...)
    }
}
```

Manual cuts are never back-dated: you cut when you tap. While in manual mode, the state machine **keeps
running** (it keeps tracking resting/action and learning the baseline), but `autoSwitch` returns nil, so it
doesn't cut. When you return to Auto, it jumps straight to whichever shot matches the current state.

If you change which shot is the resting shot in Settings while resting, the change is stored in `pendingCamera`
and applied on the next analysed frame, as a "settings" cut.

### 4.12 A worked example

Defaults: `triggerHold` 0.5, `cutLeadTime` 0.3, `settleHold` 3, `minWideDuration` 5, `vetoWindow` 1.5,
`vetoCalmHold` 0.5. Analysed frames every 0.1 s.

**A ground ball to short.**

| Time (s) | What happens on the field | Director |
|---|---|---|
| 99.9 | Pitch arrives, batter swings | resting; ratio 1.8: neither hot nor calm |
| 100.1 | Contact; batter starts running; fielders move | ratio 3.4 and 6% active → **hot**, `hotSince = 100.1` |
| 100.2–100.5 | Batter running, short charging | still hot; `movers` = 2 |
| 100.6 | | hot for 0.5 s → **cut to wide**. `detectedAt = 100.6`, `t = 100.1 − 0.3 = 99.8` |
| 101.6 | Short fields the ball (pause) | not hot, not calm (ratio 2.1): veto window passes without a veto |
| 102.4 | Throw to first, batter out | movers again |
| 104.0 | Players walk back | **calm**, `calmSince = 104.0` |
| 107.0 | | calm 3 s, wide shot up 6.9 s ≥ 5 → **cut to zoom**. `detectedAt = 107.0`, `t = 104 + 1.5 = 105.5` |

In the recorded edit (and on a delayed stream), the wide shot runs from 99.8 to 105.5: from just before contact
until shortly after the out.

**A catcher's throw back to the pitcher.**

| Time (s) | What happens on the field | Director |
|---|---|---|
| 200.0 | Catcher stands and throws | hot (motion), `hotSince = 200.0` |
| 200.5 | Ball arrives at the pitcher | hot 0.5 s → cut to wide, `t = 199.7`, `detectedAt = 200.5` |
| 200.8 | Everyone still | calm, `vetoCalmSince = 200.8` |
| 201.3 | | calm 0.5 s, only 0.8 s since the decision (≤ 1.5) → **veto**, `cutHostTime = 199.7` |

The recording ends up with no switch at all. The 3-second-delayed stream never shows it either: at 201.3, viewers
are watching 198.3, and the cut at 199.7 is erased before it's reached.

### 4.13 From decision to everything else

When `process` returns a decision, `AppModel.apply` sends it everywhere at once:

```swift
private func apply(_ decision: DirectorDecision) {
    liveProgram.set(decision.camera)                                          // zero-delay stream fallback
    delayBuffer.get()?.addCut(at: decision.cutHostTime, camera: decision.camera)  // delayed stream
    recording.get()?.record(decision)                                         // switches.json(l)
    DispatchQueue.main.async {
        self.programCamera = decision.camera                                  // on-screen preview swaps
        if self.isRecording { self.switchCount += decision.isVeto ? -1 : 1 }
    }
}
```

The on-screen preview (`DualPreviewView`) shows the program camera full screen and the other as a small
picture-in-picture. Swapping is just exchanging the two preview layers' frames, animated over 0.2 s. The preview is
always real time, so it shows false alarms before they're vetoed; the HUD separately shows what's on air on the
delayed stream.

Every analysed frame is also written to `analysis.jsonl` with the director's state and program camera, which is
what makes offline retuning possible.

### 4.14 Who is who: `RoleClassifier`

The analyzer also labels each tracked person as pitcher, catcher, umpire, batter, runner or fielder, without any
setup. From a camera behind home plate this is mostly a question of *where* someone is and *how big* they look,
plus a little body pose. It has to work from very different cameras: low behind a backstop, high and far back,
a wide-angle lens right behind the umpire, or off to one side. So nothing is measured in pixels or frame
fractions; everything is relative to a size learned from the game itself.

**The yardstick.** The umpire's size isn't a good one: they look 1.2× a batter's size from a camera far back, and
2.5× from right behind them. The height of a **standing person at the plate** (the batter) is. Everything below is
in units of that height, `S`.

**Learning the field.** Only frames where nobody is running are used:

```swift
let still = people.filter { ($0.speed ?? .infinity) < 0.6 }      // standing still, speed known
guard let near = still.max(by: { $0.box.height < $1.box.height })  // biggest = nearest the camera
let partners = still.filter { /* beside `near`, within about a body height */ }
```

Someone alone (a coach or groundskeeper) isn't the plate group, so a sample needs partners. If `near` looks clearly
bigger than the partners (1.1×), they're the umpire, and home plate is in line with them at the depth of the
partners' feet. If not, there's no umpire in view (some youth games, a camera off to the side), and home plate is
where the group stands. `S` is the height of the tallest standing partner. The mound is the feet of the biggest still
person who is well under half of `S` (much further away; a batter is about `S`), above the plate and roughly in line
with it. All of these are the **median of the last 300 samples**: a wrong frame doesn't move them, and a wrong start
(the field crew before the game, warm-ups) is forgotten within a minute or so of play. When most of the picture
changes at once (the camera was moved or bumped, or the video cut), everything is learned again. Roles start once
each has 10 samples; the overlay calls them learned at 30.

**Body pose.** `VNDetectHumanBodyPoseRequest` runs on the plate crop. Each pose goes to the box that contains most
of its joints. Two things are read from it:

- the **knee angle** (hip–knee–ankle, with x scaled by the frame's aspect so the angle is true to life). Below
  115° is crouched: the catcher, and often the umpire. Without a visible leg, a box about as wide as it is tall
  counts as crouched;
- **hands high**: both wrists together and above mid-chest, as in a batting stance or the pitcher's set.

A box cut off by the bottom of the frame (the umpire, with the camera right behind them) is extended to a standing
person's usual shape first, so they don't look crouched and their feet aren't taken as the frame's edge.

**Assigning roles in a frame:**

- **Umpire:** in line with the plate, nearer the camera, and clearly bigger than a batter there (at least 1.1 `S`);
  the biggest such. It doesn't need a catcher to be found first.
- **Catcher:** in the umpire's column, at the plate's depth, in front of the umpire, and crouched or small for that
  depth (under 0.8 `S`: half hidden behind the umpire).
- **Batter:** standing at the plate's depth, full size for it (0.82 to 1.5 `S`; a catcher's crouch is at most about
  0.75), beside the catcher/umpire column, or clearly in front of the umpire (from a high camera they line up).
  Never the only person in the column: an unknown is better than a wrong batter.
- **Pitcher:** the person whose feet are within 1.2 body heights of the mound, and not much bigger than the pitcher
  usually looks.
- Everyone else: **runner** while running, otherwise **fielder**.

**Memory.** Roles are kept per tracker id. Each frame, a remembered role survives unless the evidence keeps saying
otherwise (this person computed as another role, or someone else computed as this role) for more than 10 frames.
Only then does the role move. That's what keeps "batter" on the batter running to first, and moves it to the
next batter when they step in. And someone who has been the catcher or umpire for 2 s never becomes the batter or
the pitcher: when the catcher stands up after a play, they're at the batter's depth and full size, but they're
still the catcher. The reverse mistake is undone quickly: someone labelled catcher for under 2 s who then stands at
full size at the plate for 0.4 s was a batter half hidden behind the umpire, and loses the label before it
counts. Each fixed role is held by one person at a time.

The result is logged as `scene` in every analysis line (with whether the batter is at the plate and the pitcher on
the mound), and DirectorLab draws it. The director uses it (4.15).

**How it was tested.** `directorlab detect` (Part 13) on sampled moments from six videos: a night game under lights
from low behind a backstop, a daytime game from high and far back with a pre-game crew and cutaways, a wide-angle
camera clamped right behind the umpire, a handheld camera at dusk, a fixed fisheye security camera, and a youth game
filmed from off to the side with no umpire behind the plate.

**Where it struggles:** a catcher fully hidden behind the umpire for a long time; a catcher standing up between
pitches can be taken for the batter; a camera that pans and zooms (the learned plate goes stale until relearned).

### 4.15 Using the roles: `GameContext`

The director's motion and runner triggers can't tell a play from everything else that moves on a ball field. The
roles can, with one idea: **a ball in play needs a pitch**, and a pitch needs a pitcher on the mound and a batter at
the plate. `GameContext` turns each frame's `scene` into three things for the director:

- **Pitch likely:** the set-up (pitcher on the mound and a batter at the plate, in 3 of the last 5 frames) was seen
  within `pitchContextWindow` (12 s). Otherwise, motion must be `offPitchFactor` (2×) above its trigger and twice as
  many people must be running before the director calls it a play. That's what stops cuts to wide on a mound visit,
  a pitching change, the teams swapping between innings, warm-up pitches with nobody batting, or a timeout.
  A batter hidden behind the umpire and catcher (common from a backstop camera) doesn't stop it: the pitcher on
  the mound with the catcher and umpire at the plate counts as the set-up too, as long as a batter was seen at
  the plate in the last 45 s. Whether the roles are reliable at all still needs the batter found.
- **Batter running:** the batter faster than `runnerSpeed` for `batterRunHold` (0.3 s) right after a pitch is the
  clearest sign of a ball in play, and it fires before whole-frame motion does (reason `ballInPlay:batter`).
  The batter has to have left the plate (feet at least 0.8 batter heights from it), so stepping out of the box
  doesn't count. If the batter's feet move more than 5 batter heights a second (twice a sprint), the label has
  jumped onto someone else: running is ignored for half a second, and a jump away from the plate also restarts
  the clock.
- **Pitcher fielding:** the pitcher sprinting off the mound (faster than `runnerSpeed`, starting within 1.5 s of
  standing on it) for `pitcherRunHold` (0.5 s) right after a pitch starts a play too (reason `ballInPlay:pitcher`).
  That's a bunt, a comebacker or the pitcher covering first, and it works even when the batter was hidden behind
  the umpire and catcher and never found. Between pitches a pitcher walks; one jogging off after the third out
  has walked off the mound first. Turn it off with `pitcherFielding`. On five test videos it added two real plays
  the other rules missed and no false ones.
- **Settled:** after a play, the pitcher back on the mound, a batter in the box and the umpire behind the plate,
  all still, for `setReturnHold` (1.5 s), ends it (reason `deadBall:set`), even while fielders and runners are
  still jogging back and the motion never quite calms down.
- **Wait for the next pitch:** with the roles reliable (`returnNeedsSet`), that set-up is the *only* way a play
  ends. A calm picture doesn't end it, because a runner the detector has lost (small, dark, blurred) or fielders
  holding the ball look calm while the play is still on. Only after `setReturnFallback` (30 s) does calm end it
  as usual: that covers inning changes, timeouts, umpires talking and warm-up throws with nobody batting, when no
  set-up comes. The catcher isn't required, because it's the role found least often (with all four, many plays
  wouldn't end within a minute). Neither is the umpire with `returnNeedsUmpire` off. On five test videos, wide
  shots after real plays went from 3–9 s to 12–26 s, ending when the next batter and pitcher were ready.

Roles can be wrong or missing, so all of this only applies while they're **reliable**: the plate and mound are
learned, and the full set-up has been seen within `contextReliableWindow` (150 s). On a camera angle where the
roles don't work, or early in a game, the director works exactly as before, from motion and runners. `useRoles`
turns it off. The overlay's status panel says what the context is on every frame.

### 4.16 Deciding once per pitch: `PitchDirector` (a trial, off by default)

Everything above decides frame by frame. With *Decide once per pitch* on (Settings, Auto director), the director asks one
question per pitch instead: did it lead to something the zoom shot would miss?

1. The pitch detector (V5, `Shared/PitchGame.swift`) says when a ball reached the plate, about 2.2 s later.
2. At 2.5 s, `PlayJudge` describes those seconds with what `FieldSight` saw (below): how much moves, how fast people
   run, whether the batter left the plate and the pitcher the mound, all against the 3 s before the pitch. A small model
   learned from the marked clips (`Tools/Bench/plays.py`) turns that into a chance of a play.
3. From a chance of 1 in 3, the shot opens wide, back-dated to 0.15 s after the ball reached the plate. Never before it: that
   would give the play away. 1 in 3 means that a false cut counts half as much as a missed play.
4. It goes back to zoom when pitcher, batter and umpire are set again, as today, or 1.5 s before the next pitch if that
   was missed.

Without a pitch it stays on zoom, so pickoffs aren't shown wide. Until the first pitch is called (the detector first has to
find the pitcher) it stays on zoom too. The chance of every pitch is saved in the recording's events.

**It runs without the director above.** That director and its analysis (`FrameAnalyzer`) are off while it records. `Shared/FieldSight.swift`
looks at the field instead, 10 times a second and only in the wide picture: how much moves, and who stands or runs where, from
people found in the two halves of the field and in closer crops of the plate and the mound. It reuses the motion grid, the
tracker and the roles (4.14), but reads no body poses and no zoom picture. When the phone is hot it looks 5 times a second, and at
the whole field at every second look, except while the pitcher's place isn't sure: the search for it needs every look.

On the ten marked clips, each judged by a model that never saw it: see `directorlab plays` in `Tools/Bench/README.md`.

### 4.17 Known weaknesses

This is a rule-based director, not a trained model. Expect:

- **False triggers** that last longer than the veto window when the roles aren't reliable: a coach walking slowly
  to the mound, warm-up throws between innings, players jogging on and off the field (4.15 handles these when the
  roles work).
- **Late cuts back** after long plays with lots of walking at the end.
- **Missed plays** where little moves: a bunt, or a pop-up caught by the catcher.

The tools to improve it are already in place: every game logs its features, DirectorLab can retune and re-render in
seconds, and the same logs could train a classifier later.

---

## Part 5: Recording to disk

### 5.1 One writer per camera (`CameraFileWriter.swift`)

Each camera gets an `AVAssetWriter` producing a `.mov` with one HEVC video track and one AAC audio track. Two
settings matter:

```swift
writer.movieFragmentInterval = CMTime(seconds: 10, preferredTimescale: 600)
videoInput.expectsMediaDataInRealTime = true
```

A normal `.mov` is only playable once the writer finishes and writes its index at the end. If the app crashes or
the battery dies in the 7th inning, the whole file is lost. **Fragmented** writing adds a small index every 10
seconds, so a killed recording is playable up to its last fragment.

The encoder settings come from iOS (`recommendedVideoSettings`), which are tuned for the selected format. When a
new file is started at a different size (Part 8), the app computes its own: HEVC at about 0.12 bits per pixel,
a keyframe at least every 2 s.

If the encoder isn't ready for a frame, the frame is counted as skipped rather than waited for.

### 5.2 A shared time zero

The first video frame from *either* camera defines `t0`, and both writers start their session at that same instant:

```swift
if t0 == nil {
    t0 = pts
    writers.values.forEach { $0.start(at: pts) }   // startSession(atSourceTime: t0) on both
}
```

Since both cameras use the host clock, a frame at host time `T` lands at file time `T − t0` in its file. So
`t = 12.5 s` in `wide.mov` is the same moment as `t = 12.5 s` in `tele.mov`. An editor can stack the two files and
they're in sync without any alignment work.

The microphone audio goes into **both** files, so each file stands on its own.

### 5.3 Crash-safe logs

Alongside the videos, `RecordingSession` writes several **JSON Lines** files: one JSON object per line, appended
as things happen.

| File | One line per… |
|---|---|
| `switches.jsonl` | director decision (including vetoes) |
| `analysis.jsonl` | analysed frame (features + director state) |
| `segments.jsonl` | video file started |
| `radar.jsonl` | pitch speed |
| `events.jsonl` | thermal step, storage failover… |

Each line is written immediately (on a small background queue), so even if the app is killed, everything up to
that moment is on disk. On stop, the app also writes `switches.json`, the final, clean summary.

### 5.4 Turning decisions into switch events

`RecordingSession.record(_:)` converts host times to file times and appends a `SwitchEvent`:

```swift
var event = SwitchEvent(
    t: max(0, decision.cutHostTime - base),          // where the edit cuts
    detectedAt: max(0, decision.hostTime - base),    // when the director decided
    camera: decision.camera, reason: decision.reason, confidence: decision.confidence,
    source: decision.isManual ? "manual" : "auto")
if let previous = switches.last, event.t <= previous.t {
    event.t = min(previous.t + 0.05, event.detectedAt)   // keep cuts in order
}
switches.append(event)
```

A veto removes the previous switch if it was an automatic cut to the other camera, and logs a `"veto"` line to
`switches.jsonl` so that anyone rebuilding from the crash-safe log (like `directorlab export` after a crash) can
undo it too:

```swift
if decision.isVeto {
    if let last = switches.last, last.source == "auto", last.camera != decision.camera {
        switches.removeLast()
    }
    log.write(SwitchEvent(..., source: "veto"))
    return
}
```

### 5.5 From switches to an edit decision list

On stop, the switches are turned into **segments**: "from 0 to 61.82 use tele, from 61.82 to 75.10 use wide…".
That's an edit decision list (EDL) any tool can follow:

```swift
static func segments(initial: CameraRole, switches: [SwitchEvent], duration: Double) -> [SwitchSegment] {
    var current = initial, start = 0.0
    for s in switches.sorted(by: { $0.t < $1.t }) {
        let t = min(max(s.t, 0), duration)
        if s.camera == current { continue }
        if t > start { result.append(SwitchSegment(start: start, end: t, camera: current)) }
        current = s.camera; start = t
    }
    if duration > start { result.append(SwitchSegment(start: start, end: duration, camera: current)) }
    return result
}
```

---

## Part 6: The delayed live stream (hindsight switching)

### 6.1 The problem

A recording can use back-dated cuts and vetoes because the edit is applied afterwards. A live stream seemingly
can't: by the time the director decides "cut to wide, starting 0.8 s ago", those 0.8 s have already been sent.

### 6.2 The solution: hold both cameras for a few seconds

`StreamDelayBuffer` keeps the last few seconds (5 by default) of **both** cameras in memory, and decides which
camera to send only when a frame is *released* from the buffer. By then, the director has had that many seconds of
hindsight. (The picture below uses 3 s.)

```
  capture time ─────────────────────────────────────────────────────────────►
                                          now − 3 s                         now
  wide  frames  ▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓│▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓│
  tele  frames  ▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓│▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓│
                    already sent            │◄────── held in buffer ──────►│
                                            ▲
                          release point: look up "which camera at this time?"
                          in the cut timeline, send that camera's frame,
                          throw away the other camera's frame
```

Each incoming frame is copied, scaled to the stream size (1080p by default), into the buffer's own memory pool.
Copying means the camera's capture buffers are released immediately (capture has a small, fixed number of them),
and scaling means both cameras arrive at the encoder at the same size even if the thermal governor has put them at
different resolutions.

### 6.3 The cut timeline

The buffer keeps a small sorted list of cuts plus a `baseCamera` (the camera before the first cut):

```swift
func addCut(at t: Double, camera: CameraRole) {
    timelineLock.lock()
    cuts.removeAll { $0.t >= t }                          // a cut earlier than existing ones replaces them
    let previous = cuts.last?.camera ?? baseCamera
    if previous != camera { cuts.append(Cut(t: t, camera: camera)) }
    timelineLock.unlock()
}

private func camera(at t: Double) -> CameraRole {
    var cam = baseCamera
    for cut in cuts { if cut.t <= t { cam = cut.camera } else { break } }
    return cam
}
```

That first line, "a later-arriving cut at an earlier time wins", is all it takes to make **vetoes** work. Walk
through the catcher's-throw example:

1. Decision at 200.5: `addCut(at: 199.7, camera: .wide)`. Timeline: `[tele …, 199.7 → wide]`.
2. Veto at 201.3: `addCut(at: 199.7, camera: .tele)`. `removeAll { t >= 199.7 }` deletes the wide cut. The
   previous camera is now tele, the same as the new cut, so nothing is appended. Timeline: `[tele …]`.
3. At 202.7, frames from 199.7 reach the release point. The timeline says tele. Viewers never saw the false cut.

### 6.4 Releasing frames

Every time a new frame arrives, `drain` releases everything older than `now − delay`:

```swift
private func drain(now: Double) {
    let cutoff = now - delay
    // collect frames of both cameras with pts <= cutoff, sorted by time
    ...
    timelineLock.lock()
    let picks = released.map { camera(at: $0.pts) }
    if let last = released.last { _onAirCamera = camera(at: last.pts) }   // for the HUD
    pruneTimeline(before: cutoff)                                         // fold past cuts into baseCamera
    timelineLock.unlock()

    for (frame, pick) in zip(released, picks) where frame.role == pick {
        // draw the graphic (score and/or pitch speed) for this frame's time, if any (Part 14)
        onVideo?(frame.sb)                                                // → YouTubeStreamer
    }
    // audio older than cutoff goes out too, so sound stays in sync with the delayed picture
}
```

Frames of the camera that isn't on air at their time are simply dropped. Audio is delayed by the same amount.

### 6.5 How long does the delay need to be?

The delay must cover the furthest back any decision can reach. `AppModel` computes it:

```swift
var requiredStreamDelay: Double {
    let d = settings.director
    let ballInPlayLookback = d.triggerHold + d.cutLeadTime + d.vetoWindow   // 0.5 + 0.3 + 1.5 = 2.3
    let deadBallLookback = 0.5 * d.settleHold                               // 1.5
    return max(ballInPlayLookback, deadBallLookback) + 0.3                  // 2.6 s with the defaults
}
```

A veto can arrive as late as `vetoWindow` after the decision, and it reaches back to a cut that was itself
`triggerHold + cutLeadTime` before the decision. Settings warns if the stream delay is shorter.

The live score (Part 14) is the other reason for a longer delay: a score change is drawn from the scorer's tap, at
most `delay − 0.5 s` back. The default of 5 s covers the trip through PitchTracker's sheet script even when the signal
is poor; with 3 s, a trip over 2.5 s would show the count late.

**If the delay is too short, it degrades gracefully.** Cuts already folded into `baseCamera` can't be undone, so a
late cut simply takes effect at the release point (a slightly late cut), and a late veto becomes a quick cut back
(the false alarm flashes on screen briefly). With a delay of **0**, the stream cuts exactly when the director
decides, like a live TV director with slow reflexes.

### 6.6 Memory

Holding frames costs RAM: delay × fps × 2 cameras, at stream size. The frames are kept uncompressed, because the
camera to send is only chosen as each frame leaves, and a cut can land on any frame. At 1080p NV12 a frame is
1920 × 1080 × 1.5 bytes ≈ 3.1 MB, so each second of delay at 30 fps is 60 frames, about **187 MB**: 3 s is about
560 MB, the default 5 s about **930 MB** (at 720p, 1.4 MB a frame: about 410 MB). The recording's resolution doesn't
matter: frames are scaled to the stream size as they come in. Holding 4K frames would take four times as much
(about 3.7 GB for 5 s at 30 fps). The pool has an
allocation cap (`kCVPixelBufferPoolAllocationThresholdKey`); if it's full, new frames are dropped instead of
growing memory without bound.

---

## Part 7: Sending the stream to YouTube

`YouTubeStreamer` wraps HaishinKit's `RTMPConnection` and `RTMPStream`. HaishinKit normally runs its own camera
capture, but that can't share our multi-cam session, so the app feeds it frames itself.

- **Encoder:** H.264 High profile, 1080p by default, 6 Mbps, a keyframe at least every 2 s (YouTube wants one every
  2–4 s), AAC audio at 128 kbps.
- **Which video it becomes:** the stream itself only carries the stream key. Choosing the YouTube video (its
  title, privacy, start and end) happens separately, over YouTube's Data API: see
  [Part 15](#part-15-youtube-games-the-data-api-and-google-sign-in).
- **Hand-off:** frames are pushed into an `AsyncStream` with room for 90 items (`bufferingNewest(90)`). A single
  consumer task appends them to HaishinKit in order. If the network is slow and the queue fills, the oldest frames
  are dropped, so the capture side is never blocked by the network.
- **Monotonic timestamps:** encoders require timestamps to increase. Right after a camera switch, the new camera's
  first frame can be a few milliseconds older than the last frame sent, so it's skipped:

  ```swift
  guard acceptingMedia, pts > lastVideoPTS else { lock.unlock(); return }
  ```

- **Reconnect:** a watcher task listens for the connection closing. The run loop then reconnects, waiting 2, 4,
  6… up to 10 seconds between attempts. Recording is completely independent: a dropped stream never affects it.
- **Audio** is converted from capture buffers into `AVAudioPCMBuffer` + `AVAudioTime` (what HaishinKit's AAC
  encoder takes), keeping the host-clock timestamp so it stays in sync with video.

---

## Part 8: Staying cool: the thermal governor

Two cameras, two HEVC encoders, an H.264 encoder and Vision, for three hours, possibly in the sun: the phone *will*
get hot. If it gets too hot, iOS throttles it hard or shuts the camera down. `ThermalGovernor` steps quality down
before that happens.

### 8.1 Signals

Two sources, and the worse one wins:

- `ProcessInfo.thermalState`: the whole phone (nominal / fair / serious / critical).
- Each camera's `systemPressureState`: the camera system's own view, which can be worse than the phone's.

The governor re-evaluates every 5 seconds and whenever the pressure changes.

### 8.2 Steps, cheapest first

```swift
private func nextStep() -> Step? {
    if !applied.contains(.reduceAnalysis) { return .reduceAnalysis }   // 1. Vision at half rate
    if !applied.contains(.dimScreen) { return .dimScreen }             // 2. screen brightness ≤ 30%
    // 3. frame rate, the camera with the higher fps first (zoom on ties): 60 → 30 → 24
    // 4. resolution, the camera with more pixels first (zoom on ties): e.g. 4K → 1080p → 720p
}
```

The order reflects cost to the footage: first things viewers never see, then frame rate (motion is less smooth),
then resolution (less detail). The zoom camera goes first on ties because the wide shot matters most during plays.
The minimums (24 fps, 720p by default) are set in Settings.

### 8.3 Timing

- At **serious**: take one step, then wait 45 s to see whether it helped before taking the next.
- At **critical**: wait only 10 s between steps.
- **Recovery**: after 3 minutes at nominal (or 10 at fair), undo the most recent step, then wait again. Steps are
  undone in reverse order.

### 8.4 What a format change does to the files

Changing a camera's format happens live (`MultiCamController.setFormat`), inside a session configuration block.
Frame-rate changes keep the same file. A **resolution** change starts a new file for that camera, because the
writer is set up for a fixed frame size and upscaling would waste the savings:

```swift
let w = Int32(CVPixelBufferGetWidth(image)), h = Int32(CVPixelBufferGetHeight(image))
if w != current.width || h != current.height {
    startNewSegment(role: role, width: w, height: h, at: pts, t0: t0, sampleBuffer: sampleBuffer)
}
```

The new file (`wide-2.mov`, …) starts its session at that frame's timestamp, so its local time 0 is the moment it
started. `segments.jsonl` and `switches.json → videoSegments` record which file covers which stretch of the
shared timeline, and DirectorLab reads a camera's files as one continuous video. Every step is logged to
`events.jsonl`.

---

## Part 9: External drive and failover

Pro iPhones can write directly to a USB-C SSD.

- **Choosing the folder.** The Files picker returns a *security-scoped URL*: permission to write there that lasts
  only for that session. The app saves a **bookmark** for it, which can be turned back into a URL (and the
  permission) after a relaunch, as long as the same drive is plugged in (`StorageLocation`).
- **Starting.** If the drive is chosen but not available, recording goes to the iPhone with a warning.
- **Unplugged mid-game.** Two ways to notice: the HUD timer checks every 0.5 s that the recording folder still
  exists, or a writer fails. Either way, on the next frame `performFailover` runs on the data queue:
  - new writers for both cameras in `Recordings/<date>-continued/` on the iPhone, continuing the numbering and the
    timeline (`wide-2.mov`, …);
  - new logs named `*-continued.jsonl`, with the switches so far repeated so the folder stands alone;
  - the old writers on the drive are **abandoned, not finished**: finishing would try to write to a missing disk.
    Their files are still good up to the last 10-second fragment.
- **Afterwards.** *Recordings › Move to drive* copies the continued files into the drive folder, so DirectorLab
  sees one game.

---

## Part 10: Scheduled start

iOS only lets an app use the camera while it's on screen. So a scheduled start means "the app sits open on the
tripod and starts by itself". `GameScheduler.tick()` runs every 0.5 s and moves through phases:

```
idle ──arm──► standby ──(start − warm-up)──► warmingUp ──(start time)──► fire ──► running/idle
              cameras off, screen at 5%        cameras on, focus settles   record and/or stream
```

- Standby turns the cameras off, which saves battery and heat while waiting.
- Warm-up (3 minutes by default) gives autofocus and exposure time to settle, and the motion baseline time to learn.
- If the app isn't open at the start time, notifications ask you to open it; it still starts if you're within 15
  minutes.
- An optional auto-stop ends recording and streaming after a set number of hours.
- With streaming on and Google signed in, the YouTube video is chosen or created when you arm, not at the start
  time (see [15.9](#159-with-a-scheduled-start)).

---

## Part 11: Pitch radar

### The Smart Coach login

The Pocket Radar Smart Coach (SR1100) doesn't use Bluetooth pairing or bonding. It has its own login on top of plain
BLE, so an app that only subscribes to its characteristics gets nothing. `SmartCoach.swift` (in `Shared/`, so
DirectorLab can test it) implements it. It was worked out from the official Android app by
[python-pocketradar-smartcoach](https://github.com/laszlof/python-pocketradar-smartcoach):

1. **Advertisement.** The radar advertises as `SC-…`. Its manufacturer data has company ID `0xCDAB`, then a status
   byte (`1` = free, otherwise another phone has it), then a **9-byte password**. The password is only in the
   advertisement, so the app scans before every connection, reconnects included. It can't just reconnect from the
   saved device ID. The status byte stays "in use" after the app is closed without logging out, so the saved
   radar is tried once even when it says it's in use (usually it's this phone's own old connection). After a
   failed try the app waits for the radar to say it's free; a good login allows one try again.
   The app also lets go of the radar when it goes to the background (the radar has no log-out message, so
   closing the link is the log-out) and reconnects when it comes back.
2. **Channel.** Service `6E0FFFF0-19C8-039B-B046-B395E3A2A3B4`. The radar notifies on `…FFF1` and takes commands
   on `…FFF2`. Every message is 16 bytes: byte 2 is the type, byte 3 the subtype. Only `FFF1` is touched before
   the login. Reading other characteristics could trigger an iOS pairing prompt the radar doesn't use.
3. **Key exchange.** Turn on `FFF1` notifications, wait about 0.4 s, then write `[0,0,37,0,0, password…, 0,0]`.
   The radar answers with three type-7 messages (subtypes 0, 1, 2), each carrying 8 bytes at offsets 6–13. The app
   acknowledges the first two with type 14/5 and 14/6. Type 12 means wrong password.
4. **Session key.** The 24 bytes go through a 3-branch Feistel network with AES-128-ECB decryption as the round
   function: 12 rounds under a key built into the official app, with a round counter XOR'd into byte 7. The last
   8-byte branch must come out as a fixed magic value, which checks the derivation. The other two branches are the
   16-byte session key. The app then sends 14/7, encrypted.
5. **Session.** From then on every message, both ways, is AES-128-ECB with the session key. The app sends an
   encrypted status request (type 1) every second, otherwise the radar drops the link. Type 1/0 carries the speed
   in byte 13, in the radar's display unit. Type 3/0 is status: battery (byte 10), USB power (11), unit (12:
   0 = mph, 1 = km/h), and measuring/idle (13). Type 9 pushes changes (byte 13: 1 measuring, 2 idle, 3 mph,
   4 km/h). Type 3/1 and 3/2 start and stop measuring.

`SmartCoachSession` is the phone's side as a plain state machine: notifications in, writes and events out. There's
no Bluetooth in it, so CI can test it. `Tools/ci/make_smartcoach_vectors.py` is an independent Python version. It
also plays the radar's side (the key derivation run backwards) and writes `smartcoach_vectors.json`, and
`DirectorLab smartcoach-selftest` checks the Swift code against those vectors.

A speed message that repeats exactly is treated as the same reading. A new pitch is a changed message, or any reading
after a zero. If two pitches in a row really are the same speed, and the radar sends identical messages for them
without a zero in between, the second is missed. A capture logs every decrypted message, so this can be checked.

### Other radars

For anything else (*Radar type* › *Other*), `RadarManager` is both the reader and a tool for working the protocol
out:

- **Explorer.** Connect to any device, subscribe to every notifying characteristic, read every readable one, and
  log every byte with host-clock timestamps.
- **Markers.** While capturing, you type in the speed the radar displayed. `Tools/ble_decode.py` then searches every
  characteristic, byte offset, number format and scale for the one that matches your markers.
- **Decoding.** The result is entered in Settings as a `RadarDecoderConfig` (format, offset, scale, prefix, unit,
  valid range), and `decode(_:)` applies it to each packet. No code change needed.
- **De-duplication.** Radars repeat a reading in several packets; the same speed within 2 s is ignored (this applies
  to the Smart Coach too).

Each reading is logged to `radar.jsonl` on the shared timeline. `PitchTiming` (`Shared/PitchTiming.swift`) decides
whether it's a pitch, and `AppModel.handleRadar` puts pitches on the **overlay timeline** *Speed appears … s after
the reading* (1 s by default) for *Show speed for … s* (6 s by default). A new pitch replaces the previous one.

**Why a delay.** The radar reports while the ball is still in the air (60 ft 6 in takes about 0.5–0.7 s at 60–80 mph),
so drawing the speed from the reading gave the speed away before the pitch arrived. TV shows it once the pitch is
over: Statcast knows the speed about 0.25 s after release, but the broadcast puts it up as the ball reaches the
catcher or just after. One second after the reading lands about there.

**Which readings are pitches.** All are logged, with a `role`; only `pitch` is shown:

| role | what | why it isn't shown |
|---|---|---|
| `pitch` | the first in-range reading of a burst | (shown, `shownAt` is when) |
| `followUp` | within 5 s after another reading | the ball off the bat (exit velocity, usually < 1.5 s later) or the catcher's throw back |
| `outOfRange` | under 25 or over 110 mph | a lob, a glove, noise |
| `outlier` | over 1.15 × the fastest of this pitcher's recent pitches (once 3 are known) | the radar missed the pitch and caught the hit. The same speed twice in a row is believed: a harder thrower came in. The history restarts when the live score shows a new pitcher |

A reading that isn't shown still starts a burst, so a throw right after an outlier isn't taken for a pitch. The stream and the files then draw it as part of the top-left graphic: a yellow "PITCH 72 mph" cell
beside the count when there's a live score, or the same yellow box on its own when there isn't. How that works,
for the score and the speed together, is in [Part 14](#part-14-live-score-from-pitchtracker).

*Show speed on live stream* and *Show speed in saved video* (Pitch radar settings) decide where the speed appears. Readings drawn into
the files get `"burnedIn": true` in `radar.jsonl`, so DirectorLab exports don't draw them a second time
(DirectorLab still draws its own, older badge: bottom left, "PITCH 72 mph" on white). Re-analysing such a
recording with DirectorLab means the director sees the graphic in the top-left corner for a few seconds after each
pitch.

---

## Part 12: Settings

`AppSettings` is one `Codable` struct saved as JSON in `UserDefaults`, and saved again after every change, so
everything in Settings survives app restarts and TestFlight updates (only deleting the app wipes it). That
includes the PitchTracker camera code for the live score. Its key can only read the live score and write pitch speeds
and the stream's video link, and PitchTracker can replace it at any time, so it stays in the JSON.
Two details:

- **The stream key goes into the Keychain**, not `UserDefaults`, and is blanked out of the JSON copy. So does the
  Google refresh token ([15.5](#155-tokens-short-lived-and-long-lived)); the client ID isn't secret and stays in the JSON.
- **Tolerant decoding.** Each section is decoded separately and falls back to its defaults if missing or changed.
  A new version that adds a field doesn't wipe your saved settings.

When settings change, `AppModel.settingsChanged` pushes only what changed: director thresholds to the analyzer and
director (live, mid-game), zoom to the cameras, thermal limits to the governor, the link to the live score client,
and which graphics go on the stream and into the files to the overlay timeline. Lens or quality changes rebuild the
camera session, but only when not recording.

---

## Part 13: DirectorLab: the same brain, offline

`Tools/DirectorLabSources` is a Mac command-line tool built from the app's own `BaseballCam/Director` and
`BaseballCam/Shared` folders (see `project.yml`). It's the same code, not a copy, so what you tune on the Mac is what
runs on the phone.

[AlgorithmEvolution.md](AlgorithmEvolution.md) logs every change to detection, roles and the director, the test
videos, and what each change did to the results. The test bench ([Tools/Bench](../Tools/Bench/README.md)) scores
every version of the code against ground truth on 32 clips (13.2); [TestResults.md](TestResults.md) has the scores, and CI
fails a pull request that changes `BaseballCam/Director/` without a recorded run.

- **`score`** compares a run's cuts with a clip's ground truth (`Tools/Bench/truth/<clip>.json`): plays caught and
  missed, false cuts, and the delays of the cut to wide and the cut back.

- **`analyze`** decodes a video, feeds wide frames to the analyzer at the app's analysis rate, feeds features to
  the director, and collects decisions exactly as `RecordingSession` does:

  ```swift
  while let frame = wide.next() {
      guard frame.t - lastAnalysis >= interval - 0.001 else { continue }
      lastAnalysis = frame.t
      let features = analyzer.analyzeWideFrame(pb, time: frame.t)
      if let d = director.process(features) { collector.add(d) }
  }
  ```

  With only a single video, the zoom shot is simulated by cropping (`--fake-tele`). In `analyze` and `detect` the
  analyser gets that zoom picture too, cut from the video at full resolution, so a 4K video gives it real extra
  detail (the wide frame is scaled down to 1080p, as the app records it). `--tele-nominal` gives the analyser a
  different starting guess of where it is, to check `TeleView` finds the right place (logged as
  `features.teleRegion`). A recording from the app uses its real `tele.mov` and the lens ratio in `session.json`.
- **`retune`** skips the video entirely and replays a saved `analysis.jsonl` through a new `DirectorEngine` with
  different settings. A whole game takes seconds, which is what makes tuning thresholds practical.
- **`--render` / `export`** build the switched video from the full-quality files and the switch list: a debug
  version with an overlay (`program.mov`), or an upload-quality edit (`program-export.mov`).
  The debug view always shows the wide camera, since that's what the director watches. People are labeled with
  their role and drawn as stick figures, and the learned home plate and mound are marked. The zoom crop is drawn as a
  rectangle, and DirectorLab turns on `FrameAnalyzer.recordBoxes`, so every person box and its tracker id and speed
  is logged (`personBoxes`) and drawn, moved smoothly between analysed frames by id. The overlay (`Overlay.swift`)
  says why each camera is on air. After every frame, `DirectorEngine` stores a
  `DirectorTrace`: the ratio and baseline, which conditions are on, how long the trigger or calm timer has run,
  and a `blocker` if a switch is due but held back. The app logs it in `analysis.jsonl` as `why`. The overlay turns
  the trace at each cut's `detectedAt` into a sentence with numbers, draws live gauges from the current trace, and
  shows a ±10 s timeline of shots, cuts, vetoes and signals. `--live-timing` uses
  `detectedAt` instead of `t`, to show what a zero-delay stream would have looked like.
- After a crash, `export` rebuilds the cuts from `switches.jsonl`, applying the `"veto"` lines.
- **`detect`** is the fast loop for people detection and roles. It decodes only sampled moments (`--every`,
  `--times`, `--times-file`), feeds the analyzer the 2 s of analysed frames before each one (`--warmup`), so the
  tracker and role memory are warm as in the app, and keeps one analyzer across all moments in time order, so the
  learned plate and mound build up as over a game. For each moment it draws the same scene as the overlay
  (`OverlayPainter.sceneImage`) on the frame and saves it, plus a zoomed plate crop, contact sheets of 12, a
  `detect.json` with every box (confidence and which detector found it) and role, and a summary: people per frame,
  how often each role is found, and the analyzer's time per frame. It exists because a person can't watch hours of
  video to judge a change, but can look at a contact sheet in seconds.
- **`scorebug-sample <folder>`** draws the live score graphic (`Shared/ScoreBug.swift`) for a few made-up
  situations, at 1080p and 720p, as PNGs, after checking it decodes the JSON PitchTracker sends. CI runs it on every
  build and keeps the PNGs as the `scorebug-samples-<run>` artifact, so a change to the graphic can be looked at
  without a phone.

### 13.1 Where the video comes from: four ways in

`analyze`, `detect` and `export` read their picture through one interface (`FrameSource`: "give me the next frame
and its time"), so the detection and the director never know where the frames came from. There are four ways in:

| Input | Example | How it's read | Saved to disk |
| --- | --- | --- | --- |
| **A video file** | `analyze game.mp4` | AVFoundation decodes it (`AVAssetReader`) | the file is already there |
| **A recording from the app** | `analyze <recording folder>` | `wide.mov` and the real `tele.mov`; `session.json` gives the lens ratio and the settings the game was recorded with | the folder is already there |
| **A YouTube link** | `analyze "https://youtu.be/…" --start 900 --duration 600` | yt-dlp downloads the video once (up to 1080p) into `~/Movies/DirectorLab/`, then it's read as a file | yes, the whole video |
| **A YouTube stream window** | `analyze "https://…googlevideo.com/…#t=895,1495"` | ffmpeg reads just that window from YouTube and pipes raw frames in (`StreamSource.swift`) | nothing |

The first two are how real games get analysed. The last two are for testing on other people's games, which is
how the test bench (13.2) gets its clips.

**How streaming works.** A stream window is a direct video link from YouTube with `#t=from,to` on the end (the
web's own way to name part of a video). You don't build these by hand: `Tools/Bench/bench.py media <clip> video
--source stream` asks yt-dlp for the link (`yt-dlp -g`) and adds the window. `StreamPipe` then runs:

```
ffmpeg -reconnect 1 -readrate 1 -ss <from> -t <length> -i <link>
       -vf "showinfo,scale=…,format=nv12" -f rawvideo -
```

and turns each block of bytes into a `CVPixelBuffer` in the same NV12 format the phone's camera gives (1.2). The
details that matter:

- **Read at playback speed** (`-readrate 1`). To YouTube it looks like someone watching the video, not a download.
  A 10-minute clip takes 10 minutes at least (the analysis is slower than that on this Mac anyway).
  `STREAM_READRATE` changes it; the bench reads sound-only streams at 4×.
- **Each frame keeps its own time.** ffmpeg's `showinfo` filter prints every frame's timestamp, and `StreamPipe`
  uses it instead of counting frames, so a dropped or repeated frame doesn't shift everything after it. Tested
  against the same 30 s as a file: the same 300 frames at the same times (the first one aside).
- **Not bit-identical to a file.** ffmpeg and AVFoundation decode slightly differently, so people counts agree on
  about 75% of frames between the two. A ledger row run from streams says `[streamed]` (13.2).
- **The sound isn't copied into rendered videos** from a stream window (`export` renders the picture only).
- **YouTube can refuse.** Asking for a link sometimes needs a signed-in session ("confirm you're not a bot").
  Cookies come from `~/DirectorLab/yt-cookies.txt`; the most durable ones come from a Chrome profile used for
  nothing else, so the browser never replaces them. Links last about six hours and are cached until then.

### 13.2 The test bench: saved clips or streams, one switch

The bench (`Tools/Bench`) runs the director over 32 ten-minute clips of real games found on YouTube, all filmed from behind home plate (26 for
development, 6 kept aside to test, in `split.tsv`) and scores it against ground truth labelled by hand. Every bench tool
reads its clips through `bench.py`, so where they come from is one setting:

```
BENCH_SOURCE=files    (default) the clips saved in ~/DirectorLab/videos/clips by fetch.sh
BENCH_SOURCE=stream   each clip's window streamed from YouTube; nothing saved
```

(`run.sh`, `pitches.py` and `align.py` also take `--source files|stream`, and the labeller has a *Play from*
menu.)

What makes the switch safe is a shared **time base**. Ground truth, analyses and pitch times are all in clip time,
and clip time 0 is a fixed point in the YouTube video (`clip0`). Clips saved by today's `fetch.sh` are cut exactly
there. The first ten were saved by an older version that cut at the nearest earlier keyframe, up to 10 s early.
`align.py` measured where each one really starts, by matching where the picture changes in the saved file against
the stream frame by frame (`clip0.tsv`). A label made on the saved file therefore lands on the same moment when the
clip is streamed.

Each tool, from files or a stream:

| Tool | What it does |
| --- | --- |
| `run.sh` | runs `directorlab analyze` on every clip, scores it, records the row in [TestResults.md](TestResults.md) |
| `pitches.py` | finds pitches (below) and writes them for the labeller's compare view |
| `Label.command` | the labelling page: a saved clip plays in a normal video player, a streamed one in an embedded YouTube player behind the same keys. Shows only hand-made labels until *Compare* is on |
| `check_clip.sh` | vets a candidate clip by streaming it: camera cuts, field sound, stills |
| `fetch.sh` | saves a clip exactly at `clip0`, for when working offline or at 3× speed in the labeller is worth the disk space |

**Finding pitches** (`pitches.py`, a prototype on the Mac, not in the app yet). It looks for the moment the ball
reaches the plate, with signals learned from the marked clips:

- **Delivery**: the pitcher's body over the 2.4 s before that moment, 30 times a second. It adapts to each clip's pitcher from
  the clip's own clearest deliveries. Which person is the pitcher is worked out by reading every place where somebody often stands
  (`mound.py`), again every 30 s.
- **Ball**: small moving dots that link into one smooth path from the pitcher's hand to the plate.
- **Pop**: whether a sharp sound is like a mitt or a bat.
- **Plate**: what the batter, the catcher and the umpire do around that moment.

A delivery is the base; the others add to it as far as the clip shows they can be trusted. The best moment in each 8 s, if it
scores enough, is a pitch. A clip without the scans these need falls back to an older detector that uses fewer of them. How it was
learned, and its scores: [Tools/Bench/README.md](../Tools/Bench/README.md).

It is judged **as a live game**: a clip is scored by what was seen and heard up to each moment, a call comes at most 2.5 s after the ball
and can't be taken back (`live.py`). Today's version, V4 Full, finds 187 of 212 pitches live with 24 false; with the whole clip known it was 202 and 13. It takes about
9.6 minutes of an M4 iMac per 10 minutes of video, and a phone can probably spare 1 to 2, so a lighter version is the next step.

**Plausibility** comes first: a pitch is only possible while two of umpire, batter and catcher are in place (judged over
2 s, from `analysis.jsonl`). The rest is dropped. That keeps 124 of the 126 pitches marked on the tuning clips. In a clip where the
analysis can't find those people, nothing is dropped.

It's scored like the labeller (paired within 0.5 s unless `--match` says otherwise; late and early counted separately,
since early is worse). `--record` keeps each run's results and detections. The labeller's *Compare* shows them on the
timeline, one lane each for vision, radar, sound and combined, plus when a pitch is plausible, for the latest detections
or any recorded run.

---

## Part 14: Live score from PitchTracker

[PitchTracker](https://github.com/pmiquelm/PitchTracker) is the team's pitch-by-pitch scoring app (a web app on
another phone). In a game marked **live**, it sends the whole game situation after every tap, and BaseballCam draws
it over the stream. This part follows one tap from the scorer's finger to the viewers' screen.

### 14.1 What's on screen

`ScoreBug` (`Shared/ScoreBug.swift`) draws one picture, top left:

```
┌────────────┬────────┬───────┬──────────┐
│▌SKY      1 │   ◇    │  ▲3   │  PITCH   │   ▌ = yellow edge on the team batting
│ FLA      2 │ ◇   ◆  │  1-2  │  72 mph  │   ◆ = runner; two dots under the bases = outs
│            │  ● ○   │       │          │   the yellow PITCH cell shows for a few seconds after a pitch
├────────────┴────────┴───────┴──────────┤
│ P   Goll Leander  54 P                 │   pitcher and their pitch count
│ AB  #12 Granowski Henri  1-2, K, 1B    │   batter and what they've done so far (yellow)
└────────────────────────────────────────┘
```

- Sizes are in units of the frame height (`s = height / 1080`), so it looks the same at 720p and 1080p.
- It's **opaque, square-cornered and placed on even pixels**. The frames are YUV 4:2:0 (NV12): colour is stored once
  per 2×2 pixels, and CoreImage writes the picture straight into the frame without blending. A transparent corner
  would come out black, and an odd edge would smear colour into the next pixel.
- Without a live score, only the speed is drawn, as the same yellow box.
- It's drawn with CoreGraphics and CoreText only (no UIKit), so the Mac tool DirectorLab compiles it too
  (`scorebug-sample`, Part 13).

The data is a `ScoreBugState`: exactly what PitchTracker's `buildLiveState` sends (team names and short names, runs,
inning and half, outs, balls, strikes, runners, the pitcher and pitch count, the batter, number and line, and a few
times). Every field is optional, so an older or newer PitchTracker never breaks decoding. All the baseball rules
(the count, the batter's line, who's batting) stay in PitchTracker: BaseballCam only draws.

### 14.2 From the scorer's tap to this phone

```
 scorer taps ──► PitchTracker ──POST {action: live, token, state}──► sheet script ──► script cache (not the sheet)
                                                                                         │
 BaseballCam ◄──── answer as soon as a newer state is there ◄── POST {action: liveState, key, since, wait: 20}
```

1. **PitchTracker sends.** After every tap in a live game (pitch, result, run, runner, undo), it sends the whole
   situation to the Google sheet script with its upload token. The script keeps it in its **cache** (up to 6 h), not
   in the sheet, with no lock, so it never waits for a pitch upload. It stamps it with `receivedAt`, always later
   than the state it replaces.
2. **BaseballCam asks, and the script waits.** `LiveScoreClient` (`App/LiveScore.swift`) sends
   `{action: "liveState", key, since, wait: 20}`: `since` is the `receivedAt` of the newest state it already has.
   The script checks its cache every 0.2 s and answers **as soon as there's something newer**, or after 20 s with
   the same state. BaseballCam then asks again at once. This is called *long polling*: a tap reaches the camera about
   as soon as the script has it, without asking hundreds of times a minute.
   - The first request (`wait: 0`) is answered at once, so the status shows straight away.
   - A script from before long polling (version < 12) answers at once every time; the client then asks once a
     second.
   - After a failed request it waits 2 s. A failure keeps the graphic as it was: a dropped request shouldn't take
     it down.
   - Apps Script answers a web app request with a redirect to the real reply. `RedirectAsGet` follows it with a plain
     GET, as browsers do, so the body isn't sent twice. The request timeout (40 s) is longer than the wait.
3. **Only real changes count.** PitchTracker resends the same state every minute (so the camera knows it's still
   there). `ScoreBugState.content` leaves out the delivery times, and a state whose content hasn't changed is ignored.

**The key.** BaseballCam reads with the **camera key** from PitchTracker's camera code (Settings › Camera there),
never the upload token: it reads the live score and writes only pitch speeds and the stream's video link (14.7),
never pitches. A team dashboard link's **viewer key** works too, read-only. `ViewerLink.parse` accepts the same forms
as PitchTracker's `js/connect.js`: `cam=<deployment id>.<key>` or `camera=<base64 JSON>` (`isCamera`), and
`#v=<deployment id>.<key>` or `#view=<base64 JSON>` for a dashboard link, and only exact Apps Script addresses.
`sheetCode` shows the same 6-letter code as PitchTracker's Settings (the first 30 bits of a SHA-256 of the script
address), so you can check the link points at your sheet.

**How long it takes.** Roughly: the scorer's tap (1–3 s after the pitch, a person), PitchTracker → script (1–3 s:
Apps Script is slow to answer), script → camera (a fraction of a second, thanks to the held request). Settings ›
Live score › Now shows *Tap to this phone* for the last change, and every change is logged with it (14.5).

### 14.3 Lining the change up with the picture

The stream runs a few seconds behind real time (Part 6). If a new count were drawn from the moment it arrived, it
would appear on the delayed picture a few seconds after the pitch. Instead, each change is **dated back**, as far as
the delay allows. On TV the count changes a second or two after the speed, once the umpire has called it; here
the aim is the same, timed from the radar.

`LiveScoreClient` works out when the scorer tapped (`changedAt`, their phone's clock) on this phone's host clock and
hands both times to `AppModel`, which asks `PitchTiming` (Part 11) when to show it:

| the change | shown from | `timedFrom` |
|---|---|---|
| a plain ball, strike or foul (pitch count +1, same batter, nothing else changed), with a radar reading of it | reading + *Speed appears after* + *Count follows* (1 + 1.5 s by default) | `radar` |
| the same, but the radar missed the pitch, once 3 pitches have taught the scorer's usual tap delay | tap − usual delay + 2.5 s | `estimated` |
| anything else: a ball in play, its result, a strikeout, a walk, a run, a correction; or nothing learned yet | the tap | `tap` |
| no tap time | when it arrived | `arrival` |

A ball in play, a strikeout or a walk keeps the scorer's timing on purpose: shown 2.5 s after the pitch, the outs
or runners would change while the ball is still in play. The reading of the pitch is the newest unused one up to
12 s before the tap (1 s after, for clock differences); every pitch uses one up, with any older ones, so a later
pitch the radar missed never borrows an old reading.

```swift
let timing = pitchTiming.liveChange(state, tapTime: tapTime, now: now)
let maxBackdate = isStreaming ? max(0, stream.delaySeconds - 0.5) : 0
overlay.setLive(state, at: max(timing.at, now - maxBackdate))
```

It can't be dated back further than the delay: frames older than that have already gone out. So the count lands
2.5 s after the pitch only if the scorer's tap reaches this phone within about *stream delay − 3 s* of the pitch;
otherwise it appears as soon as it can. The two phones' clocks are both set from the network, so they agree to well
under a second. When not streaming, nothing is dated back.

### 14.4 One timeline, two destinations

`OverlayTimeline` (`Streaming/OverlayTimeline.swift`) holds everything that's drawn over the video, on the host
clock: live states from their (dated-back) time on, and pitch speeds for a few seconds each. Anyone with a frame asks
it *what should be on this frame?*:

```swift
func image(at t: Double, height: Int, layers: Layers) -> CIImage?
```

- `layers` says what this destination shows. The stream and the files each have their own, set from Settings:
  stream = live score if on, speed if *Show speed on live stream*; files = live score only with *Also in recordings*, speed
  if *Show speed in saved video*.
- The picture is drawn once per change (cached by frame height, live state and speed), not once per frame.
- **The stream:** `StreamDelayBuffer` asks for each frame as it leaves the buffer, with that frame's own time, and
  draws the answer into its own scaled copy of the frame (never the camera's buffer).
- **The files:** `RecordingSession` asks for each frame as it arrives, and `CameraFileWriter` hands the answer to
  `BadgeStamper`, which copies the full-size frame into its own pool, draws on the copy, and encodes the copy. The
  camera's buffer is shared with the preview, the director and the stream, so it's never drawn on. If the pool is
  exhausted the frame is written without the graphic, rather than dropped. With *Also in recordings* that's every
  frame while a game is live: more GPU work and heat, which is why it's off by default.

It's thread-safe (a lock): live states and speeds come in on the main queue, frames ask on the data queue.

### 14.5 What gets logged

Every change goes into `events.jsonl` while recording, at the time it was shown from:

```json
{"t": 1834.2, "kind": "live", "message": "SKY 1 – FLA 2 · ▲3 · 1-2, 1 out",
 "live": { ...the whole state... }, "tapToCamera": 2.4, "timedFrom": "radar", "pitchT": 1831.7}
```

`tapToCamera` is the seconds from the scorer's tap to this phone, `timedFrom` what the time was set from (14.3) and
`pitchT` the radar reading it was matched to. The whole state is there, so the score could be
added to an edited video later even if it wasn't burned in.

### 14.6 When it goes away

- PitchTracker turns live off (from its menu): it sends a last state with `off: true`, and the graphic comes down.
- No message from the scorer for **45 minutes** (`staleAfter`): the game is taken as over.
- Turning the live score off in Settings, or a different link.

Leaving the game in PitchTracker, or its phone locking, doesn't take it down: the last situation stays until one of
the above.

---

### 14.7 Pitch speeds and the game's video, to the sheet

With a camera code, this phone writes two things to PitchTracker's sheet: each pitch's radar speed, and the YouTube
video it streams the game to. Both go through `SheetOutbox` (`App/SheetOutbox.swift`), one request
`{action: "camera", key, speeds, video}` with the camera key; the script checks every item and writes only the
**PitchSpeeds** and **Videos** tabs.

1. **Which pitch.** PitchTracker's live state carries `pitchId`: the id of the pitch the last tap recorded, the same
   id as its row in the sheet's Pitches tab. `PitchTiming.liveChange` already matches each new pitch to its radar
   reading to time the graphic (14.3); it returns that reading as `reading` (host time and mph) for every pitch it
   matched, also a ball in play, a strikeout or a walk, which keep the scorer's timing. `AppModel.sendToSheet` hands
   it to the outbox as `{pitchId, gameId, mph, measuredAt}`. A pitch the radar missed, or whose tap came more than
   12 s after it, has no speed; a reading is never used for two pitches.
2. **When the video starts.** `YouTubeStreamer` calls `onFirstFrame` with the first frame of each connection. Its
   presentation time is on the host clock and is when it was *filmed* (the stream delay holds frames back but keeps
   their times), so `AppModel` turns it into a date: that's second 0 of the YouTube video. After a reconnect to the
   same video the earlier start is kept. Only a stream with a known YouTube video (`currentBroadcastID`, i.e. signed
   in with Google) is reported, and only with a live game (not turned off) to link it to:
   `{id, startedAt (ms), gameId}`.
3. **Nothing is lost.** The outbox keeps everything on disk (`Application Support/sheet-outbox.json`), per sheet,
   until the script confirms it, and sends again after a failure (5 s, 10 s, 20 s… up to 2 minutes), a restart or a
   new code. A speed sent twice just rewrites its own row in the sheet. A video is sent once, and again only if it
   changes. Up to 200 speeds go in one request. Anything for a sheet not used in 30 days is dropped.
4. **What it says.** **Settings › Live score › To the sheet** shows the status, the speeds waiting and sent, and
   whether the game's video was linked (or the game already had another video, which the sheet keeps). A replaced
   camera code stops the sending until the new one is pasted; a sheet script from before the camera key says it's
   out of date.

The dashboard works out each at-bat's second in the video from when its first pitch was recorded, minus 10 s, and
shows the speeds on its Pitchers and Hitters tabs. The sheet side is in PitchTracker's guide, sections 7.8, 9.5 and 9.8.

**Before the camera key**, this phone had only the dashboard link's read-only key: it added the video to its live
score reads, the script kept it in its cache, and the scorer's next live update wrote it. That relay is gone.

## Part 15: YouTube games: the Data API and Google sign-in

Parts 6 and 7 get the pictures to YouTube. This part is about the paperwork around them: which YouTube video the
stream turns into, with what title, and how the app is allowed to arrange that on your channel. The code is
`Streaming/YouTubeAccount.swift` (everything that talks to Google), `UI/YouTubeAccountSection.swift` (the settings),
and `goLive` / `startStreaming` / `stopStreaming` in `AppModel`. Setting it up is in the README under
*Game titles on YouTube*.

### 15.1 Two separate pipes

Streaming to YouTube uses two completely separate connections, and it helps to keep them apart:

```
                 ┌─────── RTMP (Part 7): video + sound, ~6 Mbps, all game long ───────┐
                 │        rtmp://a.rtmp.youtube.com/live2/<stream key>                 ▼
  BaseballCam ───┤                                                         YouTube ingest server
                 │                                                                     │
                 └─── HTTPS (this part): a few small JSON requests per game ───┐       │ "data is arriving
                          https://www.googleapis.com/youtube/v3/...            ▼       │  on stream key X"
                                                                         YouTube Data API
                                                                                 │
                                                       "the video for key X is 'Tigers vs Bears'"
```

- **The RTMP pipe** only knows the stream key. A stream key is like a mail slot: whatever is pushed through it
  arrives at your channel, but the key says nothing about which video it should become, its title or its privacy.
  Before this feature, that was all the app had, so YouTube used whatever the key's default settings were.
- **The Data API pipe** is YouTube's normal programming interface: the same one YouTube Studio uses behind the
  scenes. Through it the app can say "make a video called *Tigers vs Bears*, unlisted, and when data arrives on
  my stream key, show it in that video".

The stream works without the Data API (that's what happens when you're not signed in). The Data API without the
stream just produces an empty video that's waiting. Together, each game gets its own video.

### 15.2 YouTube's two objects: streams and broadcasts

YouTube models a live video with two kinds of object, and the app uses both.

**A `liveStream` is a stream key.** It's the input side: an ingest address (`rtmp://a.rtmp.youtube.com/live2`) and a
key (`streamName`). It's reusable: the same key can feed one game after another. Your channel has at least one,
"Default stream key" (`snippet.isDefaultStream`), and you can create more in YouTube Studio or through the API.
Signed in, the app takes care of the key itself (`ensureStream`):

- **Each phone has its own key.** After signing in, the app looks for a key titled `BaseballCam · iPhone · 3F2A9C`
  (the last part comes from the app's identifier for this phone, `identifierForVendor`) and creates it on the channel
  if there isn't one (`liveStreams.insert`, `createOwnStream`). That's the key in Settings from then on.
- Why: a key is like a mail slot, and a game is bound to one (below). If two phones pushed into the same slot,
  YouTube would get two feeds for one input, and picking a game on one phone would untie the game waiting on the
  other's (15.7). With a key per phone, several phones can stream different games of the same channel at once,
  and picking a game only ever moves games on that phone's own key. Nobody has to copy keys between phones.
- The identifier changes when the app is deleted and installed again, or on a phone restored from another phone's
  backup. Either way a new key is made, so two phones never end up sharing one. Old keys stay in YouTube Studio
  (harmless; delete them there if you like).
- If the key can't be made (live streaming not enabled on the channel, say), the channel's default is used, as
  before.
- The **Stream key** picker in Settings offers *Automatic (this phone's own)* and the channel's other keys (other
  phones' keys are left out); picking one copies its address and key into the stream settings and keeps it
  (`streamKeyByHand`) until you pick Automatic again or sign in to another channel.
- Signing out clears the key, so nothing can be streamed to a channel you're no longer signed in to.
- Before every game (15.7) the check runs again on a fresh list.

The rule behind all of these: **the stream only ever goes to the signed-in channel.** Without signing in, you
paste a Stream URL and key from YouTube Studio by hand instead.

**A `liveBroadcast` is the video viewers see.** It's the output side: title, description, scheduled time, privacy,
thumbnail, the watch link you share. A broadcast made in YouTube Studio (Create › Go live › Manage › Schedule
stream) is one of these, and so is one the app creates. Each has a **lifecycle**:

```
 created ──► ready ──► (testing) ──► live ──► complete
 made, no     tied to a   optional      viewers    ended: becomes a normal
 stream yet   stream key  preview       see it     video on the channel
```

**Binding** ties a broadcast to a stream (`liveBroadcasts.bind`). The broadcast records it as `boundStreamId`. Many
broadcasts can be bound to the same stream key, which is why a double-header needs care (15.7).

Two switches on a broadcast (its `contentDetails`) matter here:

- **`enableAutoStart`**: when data starts arriving on the bound stream key, go live by yourself. Without it,
  someone has to press "Go live" in YouTube Studio.
- **`enableAutoStop`**: when data stops arriving, end the broadcast. The app always turns this **off**. A
  reconnect after a dropped connection (Part 7) would otherwise arrive at a broadcast that has already ended, and
  the rest of the game would be lost. The app ends the broadcast itself instead (15.8).

There's one special broadcast: YouTube's **"Stream now"** broadcast, which belongs to the default stream key and
has no scheduled time. It's what you see as "*Your name* Live Stream" with no date in the upcoming list. Streaming
to it works, but with YouTube's default title.

### 15.3 Why the app needs permission: OAuth

Reading the stream key list or creating a video on your channel is acting *as you*. Google never lets an app see
your password. Instead it uses **OAuth 2.0**, a standard where you sign in on Google's own page, Google asks you
whether this app may do a specific thing, and if you agree it hands the app a **token**: a long random string that
means "the holder may do *this* on *this account*, for a while". Four parties are involved:

| Party | Here | Role |
|---|---|---|
| You (the *resource owner*) | your Google account and its YouTube channel | decides whether to allow it |
| The *authorization server* | `accounts.google.com`, `oauth2.googleapis.com` | shows the sign-in, hands out tokens |
| The *resource server* | `www.googleapis.com/youtube/v3` | accepts requests that carry a valid token |
| The *client* | BaseballCam on the phone | asks for permission, then uses the token |

**The scope** is the "specific thing". The app asks for exactly one:
`https://www.googleapis.com/auth/youtube`, "manage your YouTube account". That's the narrowest scope that allows
creating and ending live broadcasts. It's what the consent screen lists, and what you can revoke later.

**The Google Cloud project** is how Google knows *which app* is asking. Every app that uses Google sign-in must be
registered, and the registration is a Cloud project. BaseballCam's (the owner's) holds three things:

1. **The YouTube Data API, enabled.** Requests from a project that hasn't enabled it are refused.
2. **The consent screen (Google Auth Platform › Branding and Audience):** the name, email, homepage and privacy
   policy Google shows when you sign in, and whether the app is in *Testing* or *In production* (15.5).
3. **A client (Clients):** the app's identity, the **client ID**
   (`1234…-abc….apps.googleusercontent.com`). It's of type **iOS** and names the bundle ID
   `com.pmiquelm.baseballcam`.

That client ID is **built into the app** (`YouTubeSettings.builtInClientID`). It isn't a secret: it only says
"this is the BaseballCam registration", and can't do anything without a person signing in. So anyone with the app
taps Sign in and uses their own Google account and channel. What they share is the project: its name on the
consent screen, its limit of 100 accounts while unverified, and its daily quota (15.6).

Someone who'd rather have their own registration can make a Cloud project the same way and paste its client ID
under **Settings › YouTube live › Advanced: your own Google project**. `trimmedClientID` then uses that one
instead; clearing it goes back to the built-in one. Changing the client ID signs you out, because tokens belong
to the client they were issued to.

### 15.4 The sign-in, step by step

Tapping **Sign in with Google** runs `YouTubeAccount.signIn()`. The flow is OAuth's *authorization code flow with
PKCE*, the one Google prescribes for phone apps:

```
 BaseballCam                          Google sign-in page                    oauth2.googleapis.com
     │ 1. make verifier (random) and challenge = SHA-256(verifier)
     │ 2. open accounts.google.com/o/oauth2/v2/auth?client_id=…&scope=youtube
     │       &code_challenge=…&state=…&redirect_uri=com.googleusercontent.apps.…:/oauth2redirect
     │ ─────────────────────────────────────►│
     │                                       │ 3. you sign in, pick the channel,
     │                                       │    "unverified app" › Advanced, Allow
     │ 4. redirect: com.googleusercontent.apps.…:/oauth2redirect?code=…&state=…
     │ ◄─────────────────────────────────────│
     │ 5. check state, then POST code + verifier ──────────────────────────────────►│
     │                                                                              │ 6. SHA-256(verifier)
     │ 7. access token (1 h) + refresh token  ◄─────────────────────────────────────│    == challenge? yes
```

1. **Verifier and challenge.** The app makes a random secret, the *code verifier*, and sends only its SHA-256
   hash, the *code challenge*, in the sign-in link.
2. **The sign-in page** opens in an `ASWebAuthenticationSession`: a Safari sheet inside the app that shares
   Safari's cookies (so if you're already signed in to Google in Safari, it may skip straight to the account
   choice). The app can't see or touch what you type there. `state` is another random value, to recognise the
   answer as the one to *this* request.
3. **You** sign in and agree. This is where Google shows the scope and the "unverified app" warning.
4. **The redirect.** Google sends the browser to `redirect_uri` with a one-time **authorization code**. That
   address isn't a website: it's a custom URL scheme, the client ID written backwards
   (`com.googleusercontent.apps.<number>-<id>`). iOS hands it back to the waiting sign-in session, which closes
   the sheet. Google only redirects to that scheme for an **iOS** client, and only for the bundle ID on the client:
   that's why the client type and bundle ID in Cloud Console have to be exactly right
   (otherwise "redirect_uri_mismatch").
5. **The exchange.** The app checks `state`, then posts the code *and the original verifier* to
   `oauth2.googleapis.com/token`.
6. **PKCE check.** Google hashes the verifier and compares it to the challenge from step 2.
7. **Tokens.** If they match, Google returns an **access token** and a **refresh token**.

Why PKCE (steps 1 and 6)? A web server can hold a secret password for its client, but an app can't: anything in an
app can be extracted from it. So an iOS client has *no* secret. Instead, the code from step 4 is useless on its own:
only whoever holds the verifier, which never left the phone, can turn it into tokens. If another app intercepted
the redirect, it would get a code it can't use.

### 15.5 Tokens: short-lived and long-lived

| Token | Lasts | Kept | Used for |
|---|---|---|---|
| **Access token** | 1 hour | in memory only | sent with every API request as `Authorization: Bearer <token>` |
| **Refresh token** | until revoked (see below) | iOS Keychain, `youtube-refresh-token` | getting a new access token |

Every API call goes through `validAccessToken()`. If the access token has less than a minute left, it first posts
the refresh token to `oauth2.googleapis.com/token` (`grant_type=refresh_token`) and gets a fresh one. That's why
you sign in once, not every game. The refresh token is in the Keychain next to the stream key (Part 12), never in
the settings JSON.

A refresh token stops working when:

- **You sign out in the app.** `signOut()` sends it to `oauth2.googleapis.com/revoke` and deletes it.
- **You remove BaseballCam at [myaccount.google.com/permissions](https://myaccount.google.com/permissions).**
- **The project is in *Testing*.** Google expires them after 7 days. That's why the setup has you **Publish app**
  (*In production*).

When that happens, Google answers the refresh with `invalid_grant`. The app then deletes the token and shows
"The Google sign-in has expired. Sign in again" in Settings. A game in progress isn't affected: the RTMP stream
doesn't use tokens at all. Only creating or ending a broadcast needs one.

**"In production" but unverified.** Publishing only means "not a test anymore". Verification is a separate review
by Google that this project never went through, so Google shows the warning screen and allows at most 100 accounts
in total to sign in. For your own channel neither matters. (README › Game titles on YouTube explains what
verification would involve.)

### 15.6 The requests the app makes

All requests go to `https://www.googleapis.com/youtube/v3/` with the access token. Each one costs **quota units**
from the project's free daily allowance of 10,000:

| Request | When | Units |
|---|---|---|
| `GET channels?mine=true` | after sign-in: the channel name | 1 |
| `GET liveStreams?mine=true` | after sign-in and before each game: the stream keys | 1 |
| `POST liveStreams` | once per phone: makes its own stream key (15.2) | 50 |
| `GET liveStreams?id=…` (status) | picking a game tied to another key: is another phone streaming to it? | 1 |
| `GET liveBroadcasts?broadcastStatus=active` and `=upcoming` | Go live, Scheduled start, Settings: the game list | 1 each |
| `POST liveBroadcasts` | **New video**: creates it, with auto-start on and auto-stop off | 50 |
| `POST liveBroadcasts/bind` | ties a game to the stream key, or unties another one | 50 |
| `PUT liveBroadcasts` (contentDetails) | turns auto-start on / auto-stop off on a game made in Studio | 50 |
| `POST liveBroadcasts/transition?broadcastStatus=complete` | **End stream** | 50 |
| `DELETE liveBroadcasts` | cancelling a scheduled start whose video the app made | 50 |
| `GET liveBroadcasts?id=…` (snippet) | the title for the thumbnail of a video the app made | 1 |
| `POST thumbnails/set` (to `…/upload/youtube/v3/`) | the thumbnail of a video the app made (15.8) | 50 |

A game costs about 200 units at most, so the allowance covers dozens of games a day.

One rule of this API matters for the `PUT`: **an update replaces the whole part**. Sending only
`{"enableAutoStart": true}` would wipe everything else in `contentDetails` (DVR, latency, the monitor stream…). So
`prepare` reads the broadcast's `contentDetails`, changes only the two switches, removes the fields YouTube manages
itself (`boundStreamId`, `boundStreamLastUpdateTimeMs`), and sends all of it back.

### 15.7 Getting a game ready: `prepare`

Whether you pick a game made in YouTube Studio or the app creates one, it ends up in `prepare(id, on: stream)`:

1. **Find the stream key.** This phone's own key (or the one picked by hand) is looked up among the channel's
   `liveStream`s, and made if it's missing (`ensureStream`, 15.2), so the stream and the game are on the same
   channel. Only when no key exists and none can be made does it stop here, with a message.
2. **Read the broadcast.** If it has already ended, stop. If it's already live (the app was restarted mid-game),
   leave it as it is. If it's bound to another key and video is arriving on that key right now
   (`streamStatus` `active`), another phone is streaming this game: stop with a message rather than cut it off.
3. **Bind** it to the stream key, if it isn't already. A game made in Studio may have been bound to a different
   key: that doesn't matter, the app moves it to its own.
4. **Auto-start on, auto-stop off** (15.2), with the whole-part update from 15.6, if they aren't already.
5. **Untie the other games.** Every other *upcoming* broadcast bound to the same stream key is unbound (`bind`
   with no stream). This is for double-headers. If game 1 and game 2 were both bound to the same key with
   auto-start on, YouTube wouldn't know which one the incoming data is for, and could start game 2. After
   `prepare`, only the chosen game is waiting on the key. Game 2 is bound again when you pick it later. Since
   every phone has its own key, this never touches a game another phone has picked.

**New video…** (`createBroadcast`) first creates the broadcast with the title you typed, the privacy and
description from Settings, the scheduled time, and auto-start on / auto-stop off. Then it runs the same
`prepare`. If that fails, it deletes what it just created, so a failed attempt leaves nothing behind.

### 15.8 Going live, and ending

**Going live.** The app starts the RTMP stream (Part 7). The stream delay (Part 6) means data reaches YouTube a few
seconds later. YouTube sees data arriving on the stream key, finds the one broadcast bound to it with auto-start,
and switches it to *live*. That usually takes 10–30 seconds. The app doesn't wait or check: from here on it's only
pushing video.

**The thumbnail.** YouTube has no setting that makes a frame of the stream the thumbnail: without one, a live
video shows the channel's picture. So for a video the app made (New video, or a scheduled start's new video), 10 s
after the first frame goes out, `makeThumbnail` asks the delay buffer for the next frame it sends (graphic
included, as viewers see it), draws the video's title and date across the bottom (`Thumbnail.jpeg`, 1280×720) and
uploads it with `thumbnails/set`. Once per video: a reconnect doesn't redo it. A video made in YouTube Studio keeps
its own thumbnail. YouTube only accepts custom thumbnails from a channel with a verified phone number (YouTube
Studio › Settings › Channel › Feature eligibility); otherwise the message says it wasn't set. Off with **Settings ›
YouTube live › Thumbnail from the camera**.

**If YouTube can't be reached** when you tap Go live:

- **New video:** the stream starts anyway, without a title (the key's defaults). A missed title is better than a
  missed game.
- **A game you picked:** nothing starts, and the message says why. Streaming anyway could put the game into the
  wrong video.

**Ending.** End stream stops the RTMP stream, then calls `end(id)`:

- If the broadcast is *live*, it's moved to *complete* (`transition`). It becomes a normal video on the channel,
  with the recording of the stream.
- If it never went live (*created* or *ready*), it's deleted, **but only if the app created it**. A video you made
  in YouTube Studio is never deleted, by any path. The app tracks this with an "owned" flag
  (`currentBroadcastOwned`, and `ownsBroadcast` for a scheduled start).

**After a failed connection.** If reconnecting gives up (Part 7), the broadcast is kept for 20 minutes: tapping Go
live again in that time carries on in the same video. After that it's considered an earlier game, is ended, and the
next Go live asks again.

**If the app is killed mid-game,** nobody ends the broadcast (auto-stop is off). End it in YouTube Studio.

### 15.9 With a scheduled start

Arming (Part 10) does the YouTube part immediately, not at the start time, so problems show up while you're still
standing next to the phone:

- **A game from YouTube Studio:** `prepare` runs when you tap Arm, and **Start at** was already set to that game's
  time when you picked it.
- **New video:** created when you tap Arm, with the start time as its scheduled time. It then shows under
  *Upcoming* in YouTube Studio, with its watch link, straight away.

The broadcast's id is saved in the schedule (`broadcastID`). At the start time, `fire` passes it to
`startStreaming`, and from there it's the same as a manual Go live. Cancelling deletes the video if the app made it;
re-arming with a different choice replaces it the same way. If you tap Go live by hand while a schedule is armed,
the app uses the schedule's game rather than making another.

### 15.10 When something goes wrong

| What you see | What happened |
|---|---|
| Orange "isn't an iOS client ID" under Advanced | the pasted text doesn't end in `.apps.googleusercontent.com` |
| Google: "redirect_uri_mismatch" or "request is invalid" | the Cloud client isn't type iOS, or its bundle ID differs (15.4) |
| "YouTube: YouTube Data API v3 has not been used in project…" | the API isn't enabled in *the same project* as the client |
| "This Google account has no YouTube channel" | signed in with an account (or picked a channel) that isn't the team's |
| "Couldn't set up a stream key on this channel" | live streaming isn't enabled on the channel yet: open Create › Go live once in YouTube Studio |
| "Another phone is streaming to that game right now" | the same game was picked on two phones: pick the right game, or end the other phone's stream |
| "The Google sign-in has expired" | refresh token revoked or expired (15.5): sign in again |
| "No title set (…). Live on the stream key's own settings." | New video couldn't be created; the stream started anyway (15.8) |
| "Not live: …" | a picked game couldn't be prepared; nothing started (15.8) |
| A game stays "Upcoming" while you're streaming | it wasn't bound to the key with auto-start: pick it from the app rather than only in Studio |

---

## Appendix A: Threads and locks

| Queue | What runs there | Rule |
|---|---|---|
| `baseballcam.session` | configuring, starting and stopping the camera session, format and zoom changes | slow calls allowed |
| `baseballcam.data` | every video and audio frame: recorder, analyzer submit, delay buffer push and drain | must return fast |
| `baseballcam.analysis` | motion grid, Vision, tracker, `DirectorEngine.process` | may be slow; frames are skipped while busy |
| main | UI, HUD timer (0.5 s), thermal governor, scheduler, Bluetooth, live score state | UI state lives here |
| live score task | `LiveScoreClient`'s request loop (mostly waiting on the network) | hands each answer to main |
| YouTube API tasks | `YouTubeAccount`'s sign-in, token refresh and broadcast requests (a few per game) | publish state on main; never touch frames |
| per-file JSONL queues | appending log lines | fire and forget |
| HaishinKit task | encoding and sending | fed through an `AsyncStream` |

Shared state is protected by small locks: `Locked<T>` boxes in `AppModel` (current recording, live program
camera, delay buffer), `directorLock` around the director (decisions on the analysis queue, manual mode changes
on main), `timelineLock` in the delay buffer (cuts added from the analysis queue, read on the data queue), and the
`OverlayTimeline` lock (live states and speeds added on main, read for every frame on the data queue).

## Appendix B: Every director setting

All are in `DirectorConfig` and can be changed in Settings or with `directorlab retune --set name=value`.

| Setting | Default | Meaning |
|---|---|---|
| `analysisFPS` | 10 | wide frames analysed per second |
| `ignoreTopFraction` | 0.2 | top share of the frame ignored (sky, stands, net) |
| `baselineWindow` | 45 s | how far back the calm baseline looks |
| `baselineFloor` | 0.004 | lowest allowed baseline |
| `actionMotionRatio` | 2.5 | motion must be ≥ this × baseline to be hot… |
| `actionActiveFraction` | 0.03 | …and at least this share of the picture must be changing |
| `runnerSpeed` | 1.5 | body heights per second for a person to count as running (walk ≈ 0.8, sprint ≈ 4.5) |
| `actionMovers` | 2 | this many runners alone is hot |
| `triggerHold` | 0.5 s | hot this long before cutting to wide |
| `dropoutTolerance` | 0.3 s | a gap this short doesn't restart the trigger or calm timer |
| `calmMotionRatio` | 1.5 | motion ≤ this × baseline, with nobody running, is calm |
| `settleHold` | 3 s | calm this long before cutting back to zoom |
| `minWideDuration` | 5 s | the wide shot stays up at least this long |
| `minShotDuration` | 2 s | no two automatic cuts closer than this |
| `cutLeadTime` | 0.3 s | extra back-dating of a cut to wide, before the first hot frame |
| `vetoWindow` | 1.5 s | how long after a cut to wide a veto is still possible (0 = off) |
| `vetoCalmHold` | 0.5 s | calm this long inside the window to veto |
| `globalChangeFraction` | 0.5 | more than this share of the picture changing at once is the camera, not a play: frame ignored (1 = off) |
| `identifyRoles` | on | work out who is who (4.14); adds body pose |
| `personMinConfidence` | 0.3 | person boxes below this confidence are dropped |
| `personTiles` | on | detect people on two halves of the frame instead of the whole frame (4.3) |
| `plateZoom` | on | also detect on crops around the learned plate and mound (4.3) |
| `teleDetect` | on | also detect people in the zoom camera's picture, once its place in the wide frame is learned (4.3) |
| `wideTileEvery` | 1 | detect on the wide frame's two halves only every this many analysed frames (4.3) |
| `useRoles` | on | let the roles steer the director (4.15) |
| `pitchContextWindow` | 12 s | a play needs a pitch set-up seen within this long |
| `offPitchFactor` | 2 | with no pitch set up recently, motion and runners need this many times the evidence |
| `contextReliableWindow` | 150 s | the roles count as reliable while the set-up was seen within this long |
| `batterRunHold` | 0.3 s | the batter running this long right after a pitch starts a play |
| `pitcherFielding` | on | the pitcher sprinting off the mound right after a pitch starts a play |
| `pitcherRunHold` | 0.5 s | how long that sprint must last |
| `setReturnHold` | 1.5 s | pitcher, batter and umpire set and still this long ends a play |
| `returnNeedsSet` | on | with reliable roles, a play ends only on that set-up (not on calm) |
| `setReturnFallback` | 30 s | after this long, calm ends a play as usual (no set-up coming) |
| `returnNeedsUmpire` | on | the umpire must be found for the set-up that ends a play |
| `nearCameraFactor` | 3 | someone this many batter-heights tall is in front of the camera: not a runner |
| `roleVeto` | on | the hindsight veto also fires when the pitcher and batter stayed set and nobody runs (4.10) |
| `restingCamera` | tele | the shot between plays |

Rules of thumb for tuning:

- **Too many false cuts to wide:** raise `actionMotionRatio` or `triggerHold`. With a stream delay, raising
  `triggerHold` doesn't make cuts later, as long as the delay still covers it (6.5).
- **Missed plays:** lower `actionMotionRatio` or `actionMovers`, or lower `runnerSpeed` if Vision sees the runners
  but they don't count as running.
- **Cutting back too early in plays with pauses:** raise `settleHold`.
- **Lingering on wide after the play:** lower `settleHold` or `minWideDuration`.

## Appendix C: Glossary

| Term | Meaning |
|---|---|
| **Program** | the shot that's "on air" (TV term) |
| **Wide / tele (zoom)** | the two shots, `CameraRole.wide` and `.tele` |
| **Resting / action** | the director's two states: between plays, ball in play |
| **Host clock** | the phone's monotonic clock; every timestamp in the app uses it |
| **File time, `t0`** | seconds since the first recorded frame (`host − t0`) |
| **`t` vs `detectedAt`** | where the edit cuts (back-dated) vs when the director decided |
| **Baseline** | 60th percentile of recent calm motion; "normal" for today's conditions |
| **Hysteresis** | separate thresholds for entering and leaving a state, to avoid flicker |
| **Veto** | cancelling a cut to wide that turned out to be a false alarm |
| **Hardware cost** | iOS's estimate of the multi-cam budget used (≤ 1.0 required) |
| **Tier** | a resolution × frame-rate combination, e.g. 4K30 |
| **Segment** | one video file of a camera's recording (new file after a resolution change) |
| **Fragment** | a 10-second piece inside a `.mov`, so a crashed file stays playable |
| **EDL** | edit decision list: which camera to use for which stretch of time |
| **RTMP** | the protocol used to push a live stream to YouTube |
| **Stream key / `liveStream`** | YouTube's input: where the RTMP data goes. Reusable from game to game |
| **Broadcast / `liveBroadcast`** | YouTube's output: the video viewers see, with its title, time and privacy |
| **Bind** | tie a broadcast to a stream key, so data on that key appears in that video |
| **Data API** | YouTube's HTTPS interface for managing the channel (what YouTube Studio uses too) |
| **OAuth** | the standard by which you let an app act on your Google account without giving it your password |
| **Client ID** | the app's registration in a Google Cloud project; built in, not secret |
| **Scope** | what the app is allowed to do; here `youtube` ("manage your YouTube account") |
| **Access / refresh token** | the 1-hour pass sent with each request / the long-lived one used to get new passes |
| **PKCE** | the check that makes an intercepted sign-in code useless to anyone but the app that asked |
| **Quota units** | the YouTube API's daily allowance per project (10,000 free) |
| **NV12 / luma** | the camera's pixel format; the brightness plane the motion detector reads |
| **Score bug** | the score graphic in a corner of a sports broadcast; here `ScoreBug` |
| **Long polling** | a request the server holds open until there's news, instead of being asked over and over |
| **Viewer key** | PitchTracker's read-only key, in its team dashboard link |
| **Camera key** | PitchTracker's key for this phone, in its camera code: reads the live score, writes pitch speeds and the stream's video link |
