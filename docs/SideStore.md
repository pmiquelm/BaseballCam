# Installing BaseballCam for free with SideStore

GitHub builds the app (`BaseballCam.ipa`) on every change. [SideStore](https://github.com/SideStore/SideStore) signs
it on your iPhone with a **free Apple ID** and keeps it working. You need a computer **once**, for about 30 minutes,
to install SideStore itself. After that, installing, updating and refreshing all happen on the phone.

> **Be aware.** Free signing relies on tools that Apple doesn't support. Apple's servers sometimes change and break
> sign-in for a few days until SideStore and iloader ship a fix. That happened several times in Oct–Nov 2026.
> **Refresh the app the day before a game.** Don't do your first-ever install on game day.

---

## Part 1: One-time setup (needs a computer)

### What you need

- **A computer that runs [iloader](https://github.com/nab138/iloader).** It's the official SideStore installer.
  - Builds exist for **macOS** (universal app) and **Linux** (AppImage, .deb, .rpm). iloader's README also mentions
    Windows: it needs iTunes there.
  - A macOS 10.12 Mac is very likely too old for the Mac version. Two ways round that:
    - Borrow any recent Mac, Windows or Linux PC.
    - Boot the old Mac from an **Ubuntu live USB stick** and run iloader's Linux AppImage. Nothing gets installed on
      the Mac.
  - Download iloader **only** from [github.com/nab138/iloader/releases](https://github.com/nab138/iloader/releases)
    or iloader.app. Those are the only official sources.
- **A USB cable** for the iPhone.
- **An Apple ID.** A free one is fine.
  - Consider making a **separate Apple ID just for sideloading**, so your main account never goes into third-party tools.
  - Use **device-based two-factor codes** (the code pops up on your iPhone or Mac). iloader's notes say SMS codes
    are currently unreliable.
- **On the iPhone, from the App Store:** **LocalDevVPN**. It's the local "VPN" that lets SideStore sign apps on the
  phone. It doesn't send your traffic anywhere.

### Steps

1. Install **LocalDevVPN** from the App Store on the iPhone.
2. On the computer, install and open **iloader**.
   - On Linux, iloader needs `usbmuxd`. Ubuntu usually has it already; otherwise run `sudo apt install usbmuxd`.
3. Plug the iPhone in. Unlock it and tap **Trust** when it asks.
4. In iloader, **sign in with your Apple ID** and choose **Install SideStore**. iloader installs SideStore and puts
   the **pairing file** on the phone. The pairing file is what lets SideStore work without the computer later.
5. On the iPhone, go to **Settings › General › VPN & Device Management**, tap your Apple ID under Developer App,
   then tap **Trust**.
6. If iOS asks, turn on **Settings › Privacy & Security › Developer Mode**. The phone restarts.
7. Open **LocalDevVPN** and connect. Then open **SideStore** and sign in with the **same Apple ID**.

That's the last time you need the computer, unless something breaks (see the end of this guide).

---

## Part 2: Install BaseballCam (phone only)

1. In Safari on the iPhone, open the repo on GitHub and sign in. Go to **Actions**, then **Build**, then the latest
   run with a green check.
2. Under **Artifacts**, tap **BaseballCam-ipa-N** to download it. You get a `.zip` file.
3. In the **Files** app, go to Downloads and tap the zip. It unzips to **BaseballCam.ipa**.
4. Open **SideStore**, make sure LocalDevVPN is connected, go to **My Apps**, tap **+**, and pick **BaseballCam.ipa**.
   SideStore signs and installs it.
5. Open BaseballCam and allow **Camera**, **Microphone**, **Bluetooth** and **Notifications**.

**Updating** to a newer build works the same way: download the new artifact and install it from SideStore over
the old one. Your recordings stay, because they live in the app's own folder. Artifacts are kept for 30 days.

---

## Part 3: Keeping it working

- **Apps signed with a free Apple ID expire 7 days after signing.**
  - SideStore refreshes them in the background on Wi-Fi when LocalDevVPN is on. Newer versions can also refresh on
    cellular, using a Shortcut.
  - To refresh by hand: **SideStore › My Apps › Refresh All**.
  - **Before every game, refresh and check the expiry date shown in SideStore.**
- **Free-account limits:**
  - **3 sideloaded apps** at a time. SideStore and BaseballCam use 2 of them.
  - **10 new app IDs per 7 days.** Updating BaseballCam doesn't use new ones.

### When something breaks

Fixes from SideStore's and iloader's release notes, Oct–Nov 2026:

| Problem | Fix |
|---|---|
| **503 / "Service Temporarily Unavailable"** when signing in, in iloader or SideStore | Apple changed something on its servers. Update iloader to the latest release (v2.4.2 as of 20 Nov 2026), and update SideStore to the version iloader installs. SideStore 0.6.4 and older can't sign in any more, and 0.7.0 fixes it. In iloader, try the other anisette server in its list. |
| SMS two-factor code fails | Use a trusted-device code instead. |
| VPN errors after updating to **iOS 26.4 or later** | Reinstall SideStore with iloader (needs the computer again). |
| SideStore says it can't connect or pair, especially after an iOS update or phone reset | The pairing file needs redoing: run iloader again. |
| BaseballCam won't open: "Unable to verify app" or an expiry message | It wasn't refreshed in time. Connect LocalDevVPN, then **Refresh All** in SideStore. |

### If it gets too fiddly

The Apple Developer Program ($99/year) replaces all of this with **TestFlight**. GitHub signs and uploads each build,
you install from the TestFlight app, builds last 90 days, and you never need a computer. The project can switch to
that with one extra CI step.
