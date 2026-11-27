# Installing BaseballCam for free with SideStore

GitHub builds the app (`BaseballCam.ipa`) on every change. [SideStore](https://docs.sidestore.io/) signs it on your
iPhone with a **free Apple Account** and keeps it working. You need a computer **once**, to install SideStore itself.
Its FAQ says: "You only need a computer once during installation". After that, installing, updating and refreshing
happen on the phone.

> **Be aware.** Free signing relies on tools that Apple doesn't support. Apple's servers sometimes change and break
> sign-in for a few days until SideStore and iloader ship a fix. That happened several times in Oct–Nov 2026.
> **Refresh the app at home the day before a game.** Don't do your first-ever install on game day.

Based on the official docs at [docs.sidestore.io](https://docs.sidestore.io/) (prerequisites, install, pairing
file, FAQ, troubleshooting, error codes), read in Nov 2026, plus SideStore's and iloader's GitHub release notes.

---

## No computer at all (iOS 27 or later only)

First check **Settings › General › About › iOS Version**.

- **On iOS 27 or later,** the community tool **[SideInstaller](https://github.com/FrizzleM/SideInstaller)** can set
  everything up on the phone. Its companion **[siboot](https://github.com/FrizzleM/siboot)** pairs the iPhone with
  itself, so no pairing file from a computer is needed.
- **On iOS 26.x, this doesn't work.** SideInstaller's own docs say iOS 26.4–26.x needs a remote pairing file made on
  a computer. Use Part 1 with your Mac instead, or update to iOS 27 first.

> SideInstaller and siboot are **unofficial, very new, one-developer projects**. In Nov 2026 they were being updated
> almost daily. They're open source, but you type your Apple Account password into them.
> - **Use a separate free Apple Account** made just for sideloading.
> - **Only use the official sources:** [sideinstaller.net](https://sideinstaller.net/) and
>   [github.com/FrizzleM](https://github.com/FrizzleM). The project itself warns that a fake *sideinstaller.com*
>   exists, and that malicious copies can steal Apple Account credentials.
> - Skip the "legacy enterprise certificate" installs offered for older iOS. Those certificates belong to someone
>   else and get revoked.

Steps, summarised from SideInstaller's README (follow [sideinstaller.net](https://sideinstaller.net/) for the exact,
current version):

1. **Install three free apps** from the App Store: **rootshell**, **Open Minis** and **LocalDevVPN**. Make sure
   **Developer Mode** is on.
2. **Pair in rootshell.**
   - Turn on rootshell's *Settings › Location Diary Mode › Session Only*.
   - Open **Local Shell** and run the three commands the README lists. They download `siboot-pair` and run it.
   - Then go to **Settings › Privacy & Security › Developer Mode**, tap **Pair with siboot**, and enter your passcode
     and the code rootshell shows. Leave rootshell open.
3. **Install SideInstaller from Open Minis.**
   - Connect LocalDevVPN.
   - Open Minis's **Shell Terminal** and run the one-line install command from the README.
   - Enter the transfer code from rootshell, then your Apple Account email, password and 2FA code.
   - Trust the account in **Settings › General › VPN & Device Management**.
4. **Open SideInstaller.** With LocalDevVPN on, sign in and tap **Install SideStore**.
5. Continue with **Part 1 step 6** of this guide (sign in to SideStore and refresh it), then **Part 2** to install
   BaseballCam.

If any step fails, fall back to Part 1 with the Mac. Monterey is fine for iloader.

---

## Part 1: One-time setup (needs a computer)

### What you need (official requirements)

- **iPhone** with a passcode, on iOS 15.0 or later.
- **A computer, for the first install only.** Any of these works:
  - **macOS High Sierra (10.13) or later.**
    - **macOS 10.12 Sierra is one version too old**, but High Sierra runs on the same Macs as Sierra and is a free
      upgrade from Apple. On an old Mac, upgrade to 10.13 and use that.
    - macOS already includes `usbmuxd`.
  - **Windows 8 or later, 64-bit.** Windows 10 on ARM isn't supported. Install **iTunes from Apple's website**
    (recommended) or the Microsoft Store first.
  - **Linux, 64-bit.** Needs `usbmuxd`, which is often preinstalled.
    - Builds: `.deb` (Ubuntu/Debian), `.rpm` (Fedora/openSUSE), and an AppImage for other distributions.
    - An **Ubuntu live USB** on the old Mac works too.
  - **A Chromebook** with the Linux development environment enabled.
- **iloader**, the official SideStore installer. Download it **only** from
  [github.com/nab138/iloader/releases](https://github.com/nab138/iloader/releases) or iloader.app.
- **A USB cable.**
- **An Apple Account.**
  - It doesn't have to be the one signed in on the iPhone, so a **separate free account just for sideloading**
    is a good idea.
  - The email/username is **case-sensitive**.
  - Use **device-based two-factor codes**. iloader's notes say SMS codes are unreliable right now.
- **Wi-Fi.** The docs say a mobile-data connection is "not suitable".
- **On the iPhone, from the App Store: LocalDevVPN.**
  - **It must be connected any time you install, update or refresh apps in SideStore.**
  - It's a local VPN. It doesn't send your traffic anywhere and doesn't drain the battery.

### Steps

1. **iPhone:** install **LocalDevVPN** and tap **Connect**. If it asks to "Allow VPN Configurations", tap **Allow**.
2. **Computer:** install **iloader**. On Windows, install iTunes first. Then plug in the iPhone and tap **Trust** on
   the phone.
3. **In iloader:** sign in with your Apple Account, select your iPhone, and choose **Install SideStore (Stable)**.
4. **iPhone (iOS 18 or later):** go to **Settings › General › VPN & Device Management**, tap your Apple Account
   under *Developer App*, tap **Trust**, then **Allow & Restart**, and enter your passcode.
5. Go to **Settings › Privacy & Security** and turn on **Developer Mode** at the bottom. The phone restarts.
6. Open **LocalDevVPN** and tap **Connect**. Then open **SideStore** and sign in with the **same Apple Account**.
7. In SideStore, go to **My Apps** and **tap the "7 DAYS" counter next to SideStore** to refresh it.
   - Do this **before installing anything else**. It finishes setup.
   - If it asks to revoke or create a signing certificate, tap **Yes** or **Refresh Now**.
   - When it works, SideStore jumps to the Home Screen with a notification, then comes back a few seconds later.

That's the last time you need the computer, unless the pairing file breaks (see the end of this guide).

---

## Part 2: Install BaseballCam (phone only)

1. In Safari on the iPhone, open the repo on GitHub and sign in. Go to **Actions**, then **Build**, then the latest
   run with a green check.
2. Under **Artifacts**, tap **BaseballCam-ipa-N** to download it. You get a `.zip` file.
3. In the **Files** app, go to Downloads and tap the zip. It unzips to **BaseballCam.ipa**.
4. Connect **Wi-Fi** and **LocalDevVPN**. Open **SideStore**, go to **My Apps**, tap **+**, and pick
   **BaseballCam.ipa**. SideStore signs and installs it.
5. Open BaseballCam and allow **Camera**, **Microphone**, **Bluetooth** and **Notifications**.

**Updating** to a newer build works the same way: install the new `.ipa` from SideStore over the old one. Your data
and recordings stay. Artifacts are kept for 30 days.

---

## Part 3: Keeping it working

- **Apps signed with a free account expire 7 days after signing.**
  - The counter in **My Apps** shows the days left. Tap it to refresh that app. SideStore also refreshes in the
    background when it can.
  - **Refreshing needs Wi-Fi and LocalDevVPN.** So **refresh at home before a game**. At the ballpark the app runs
    fine without either; it just must not have expired.
- **Free-account limits:**
  - **3 apps at once, including SideStore**, so there's room for BaseballCam plus one more.
  - **10 app IDs per 7 days.** Updating BaseballCam doesn't use new ones.
- **The pairing file** is what lets SideStore work without the computer. It **can expire after an iOS update or
  reset, and sometimes at random**; the docs call that "Apple's fault". The fix needs the computer again (see below).

### When something breaks

From SideStore's troubleshooting and error-code pages, plus iloader's release notes:

| Problem | Fix |
|---|---|
| **"No Wi-Fi/StosVPN" (1414)**, **AFC error (27)**, or "AFC Connection Failure" | Make sure Wi-Fi **and** LocalDevVPN are connected. Turn off any DNS/ad blocker. Restart SideStore, then LocalDevVPN. If it still fails, **replace the pairing file** (next row). **On iOS 26.4 or later**, error 27 means updating SideStore to the nightly build. |
| **Pairing file expired**, or SideStore can't talk to the phone | On the computer, open iloader (update it if asked) and connect the iPhone. Click **Delete Stored Pairing**, click the device, and tap **Trust** on the phone. Then go to **Manage Pairing File** › **Place** next to SideStore. |
| **Can't sign in / 503 / anisette errors (1412, 3021)** | Usually Apple or the anisette server. In SideStore Settings, change the **Anisette URL** to another official server, and keep SideStore and iloader up to date (iloader v2.4.2 as of 20 Nov 2026). SideStore 0.6.4 and older can't sign in any more, and 0.7.0 fixes it. Only use official anisette servers: old shared ones have caused Apple Account locks. |
| **"You cannot register more than 10 App IDs" (1009)** | Wait until the 7-day window passes. Avoid installing and deleting lots of different apps. |
| SMS two-factor code fails | Use a trusted-device code instead. |
| **SideStore hangs while installing** | Restart, Clear Cache, then change anisette server. If that fails: restart the phone, then recreate the pairing file, then reinstall SideStore with iloader. |
| **BaseballCam won't open** ("Unable to verify app" or expired) | It wasn't refreshed in time. On Wi-Fi with LocalDevVPN on, tap its counter in **My Apps**. |

Help: SideStore's Discord, linked from [docs.sidestore.io](https://docs.sidestore.io/), handles SideStore problems.
iloader problems go to the *idevice* Discord.

### If it gets too fiddly

The Apple Developer Program ($99/year) replaces all of this with **TestFlight**. GitHub signs and uploads each build,
you install from the TestFlight app, and no computer, VPN or weekly refresh is needed. The project can switch to that
with one extra CI step.
