# BaseballCam privacy policy

BaseballCam is a personal app for filming and live-streaming baseball games from an iPhone. It has no servers
of its own, no accounts, no ads and no analytics.

## What stays on the phone

- **Camera and microphone:** recordings are saved on the iPhone (or on an external drive you choose). They
  only leave the phone if you copy them off yourself.
- **Settings**, including the YouTube stream key and the Google sign-in, are stored on the iPhone. The stream
  key and the Google sign-in are kept in the iOS Keychain.

## What is sent, and where

- **YouTube (live stream):** when you go live, the video and sound of the game are sent to YouTube using your
  stream key.
- **Google / YouTube Data API:** if you sign in with Google, the app uses your YouTube account only to:
  - read your channel's name, stream keys, and live and upcoming broadcasts
  - create a broadcast for a game, with the title, description and privacy you choose
  - connect a broadcast to your stream key, and turn its auto-start on and auto-stop off
  - end a broadcast when you end the stream, and delete a broadcast the app created if you cancel it

  The app does not read, change or delete your uploaded videos, comments, subscribers or anything else on
  the account. The data it reads from Google is used only on the phone, for these features, and is not
  shared with anyone.
- **PitchTracker (optional):** if you turn on the live score, the app reads the game situation from your own
  PitchTracker Google Sheet, with the camera code (or read-only dashboard link) you paste. With a camera code it
  also writes to that same sheet each pitch's radar speed and the YouTube video it streams the game to. Nothing
  else, and nowhere else.
- **Pitch radar (optional):** the app talks to your radar gun over Bluetooth. Its readings go only into your
  recordings and, with a PitchTracker camera code, to your own sheet as above.

## Removing access

Sign out in **Settings › YouTube live**. This also revokes the app's access at Google. You can also remove it
at any time at [myaccount.google.com/permissions](https://myaccount.google.com/permissions). Deleting the app
deletes everything it stored on the phone.

## Contact

Questions: open an issue at [github.com/pmiquelm/BaseballCam](https://github.com/pmiquelm/BaseballCam/issues).
