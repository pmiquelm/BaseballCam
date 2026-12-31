# Speed test: could the phone detect pitches live?

The pitch detector is a lab tool on the Mac. Before it can move into the app, it has to be shown that an iPhone can
do its work during a whole game, on top of filming, streaming and the auto director. **Settings › Speed test** in the app measures that.
It does the detector's work and throws the answers away; no pitches are detected or shown.

## On the phone

1. **On a saved clip, cameras filming** (the default). The clip is played at normal speed into the detector's work while the phone
   records as in a game, so a real game is analysed under the full load. A short clip repeats. It notes the same things as test 3.
   Reading the clip is a little extra work that a game doesn't have.
2. **On a saved clip, cameras off.** To compare with the iMac: pick a clip that's also there. It first times each step alone, on 10 seconds of the clip, and then runs
   the chosen version on up to 10 minutes of it, as fast as it can. A pose request is also timed on
   each part of the chip (Neural Engine, graphics, processor), at the crop sizes timed on the iMac.
3. **On the cameras' picture.** Records as in a game, does the work on the live picture and notes every 5 seconds how much was done in time,
   the heat, the frames the cameras lost, the battery and what the app lowered because of the heat. Unplug the phone.
   Run *Filming only* for the same time too: the difference between the two is what the detection costs.

Results: Copy gives a text to paste in a chat; Share sends the file (also in Files › On My iPhone › BaseballCam › SpeedTest).

## On the Mac

    Tools/directorlab speedtest <clip> --load middle --out imac.json
    python3 Tools/Bench/speed_compare.py phone.json imac.json

It is the same code. `--live` plays the clip at normal speed into the code used while filming. Run nothing else at the same time.

## What each version does

Guesses of Dec 31 (`PitchLoad` in `BaseballCam/Shared/SpeedTest.swift`); easy to change, and the times per step give any other mix.
Every frame, all versions: both ball finders and the motion at the mound and the plate. All versions: sound.

| | Light | Middle | Full |
|---|---|---|---|
| Pitcher's body, a second | 10 | 10, and 30 for 3 s in every 20 | 30 |
| Bodies at the plate, a second | – | 10 for 3 s in every 20 | 10 |
| People search, tiles a second (the whole picture is about 180) | 10 | 10 | 60 |
| Other places for the pitcher | – | – | 6, 5 times a second |

## What it can't tell

- The crops are where a usual camera would have them, not where your players are.
- The people search is tied to the Neural Engine. Left alone, Vision mostly runs it on the processor, several times slower; both are timed.
- The learned part (small linear models) isn't run: it takes next to nothing.
- The clip test goes flat out, so it heats the phone more than a game would. For heat, trust the test while filming, outdoors.
- iOS may give the battery in steps of 5%, so test for an hour.
