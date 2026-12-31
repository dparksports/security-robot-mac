# Security Robot for Mac

**Turn your Mac into a fast, private security camera for your dorm, apartment, house, or office.**

Lock your Mac (`⌃⌘Q`) and walk away — Security Robot **auto-arms**, watches for people, motion, and sound, and sends instant **photo alerts**. Unlock your Mac (or use **Touch ID** / **4-digit PIN**) to disarm, then **hover the menu-bar icon** to scrub through any events that happened while you were gone.

**Works with your built-in Mac camera or any USB webcam (Mac mini / Mac Studio).** No extra hubs. No monthly fees. No cloud uploads.

<p align="center">
  <img src="docs/infographic-overview.png" alt="Turn Your Mac Into a Security Camera: instant photo alerts, lock and Touch ID, and fast low-memory engine" width="840">
</p>

---

## Everyday Scenarios

| Where | How It Protects You |
|---|---|
| **Dorm & Shared Apartment** | Know immediately if a roommate, guest, or maintenance enters your room while you're in class. No drilling or extra hardware. |
| **Hotel & Travel** | Leave your MacBook on the desk with the screen asleep — get a photo pushed to your phone if anyone enters your room. |
| **Home & Office** | Plug a USB webcam into a Mac mini or Mac Studio (or use an iMac) to watch your entryway, desk, or studio 24/7. |

---

## Why Security Robot?

- **Zero-Effort Lock & Unlock** — **Auto-arms** when you lock your Mac (`⌃⌘Q`) and **auto-disarms** when you unlock (both ON by default; toggle either off in the menu bar for manual mode).
- **Menu-Bar Event Counter & Hover Scrubber** — See how many events happened while you were away right on the icon (`🔴 3`), and **hover over it** to scrub through snapshot thumbnails without even opening a window.
- **Instant Photo Alerts (Mac + Phone)** — Detects people, movement, and loud sounds. Sends a lock-screen notification with a photo, plus optional phone push alerts via QR code.
- **PIN & Touch ID Protection** — Disarm manually with **Touch ID (fingerprint)** in the menu bar or your **4-digit PIN** in the app. Every clip is tamper-protected by Apple hardware.
- **Fast, Smooth & Memory-Light** — Built natively for Apple Silicon with hardware H.264/HEVC encoding, zero live-preview overhead while armed, and a **60 fps** footage viewer that skips empty hours.
- **All-Day Battery** — Lets your Mac's display sleep while recording (**20–30+ hours** on battery, or unlimited plugged in). When disarmed, camera and mic are **100% off**.

<p align="center">
  <img src="docs/infographic-how-it-works.png" alt="4 Simple Steps: 1. Drag and Open, 2. Lock Your Mac, 3. Smart Alerts, 4. Hover and Scrub" width="840">
</p>

---

## Quick Start (2 Minutes)

### 1. Download & Open
1. Download the latest release from **[Releases](https://github.com/dparksports/security-robot-mac/releases)** (`robot-mac-gui-v…-macos-arm64.zip`, macOS 14 Sonoma or later).
2. Double-click the `.zip` file to unzip it, then drag **`SecurityRobotMac.app`** into **Applications** (or double-click **`Install Security Robot.command`** to clear macOS's download warning and launch it automatically).
3. Click **Allow** when macOS asks for **Camera** and **Microphone** access.
4. On first launch, the app **automatically installs/updates the 🟢/🔴 menu-bar helper** (showing its date version right in the menu) so you can control everything from the top bar.

<details>
<summary>Optional: Homebrew 1-line install & Terminal checksum verification</summary>

**Homebrew (installs & clears Gatekeeper automatically):**
```bash
brew tap dparksports/security-robot-mac https://github.com/dparksports/security-robot-mac
brew install --cask security-robot-mac
```

**Manual Terminal install:**
```bash
shasum -a 256 -c SHA256SUMS.txt
unzip robot-mac-gui-v*-macos-arm64.zip
xattr -cr SecurityRobotMac.app
open SecurityRobotMac.app
```

</details>

### 2. Lock to Arm — Unlock to Review
- **Automatic Mode (Default):** Just lock your Mac (`⌃⌘Q`) when you leave — it arms automatically. When you come back and unlock, it disarms, saves an audit photo, and **auto-rebuilds** your footage viewer.
- **Manual Mode:** Prefer to arm only when you want? Uncheck **`Auto-arm when Mac locks`** or **`Auto-disarm when Mac unlocks`** in the menu bar, then use **`🟢 Arm`** / **`🔴 Disarm (Touch ID)`** anytime.
- **In the Mac App (`SecurityRobotMac`):** Change the factory **`1234`** PIN using the yellow **Change passcode…** banner on the Status screen.
- **Mac mini / Mac Studio?** Plug in any standard **USB webcam** — macOS picks it up automatically.

> **Tip:** Keep a MacBook lid **open** when leaving it to watch a room! Closing the lid puts a Mac to sleep and pauses the camera.

---

## Fast Footage Viewer & Smooth Engine

<p align="center">
  <img src="docs/infographic-viewer.png" alt="Smooth Engine and Instant Scrubbing: Fast Footage Viewer timeline and Apple Silicon efficiency" width="840">
</p>

Reviewing an entire night takes seconds:
- **Menu-Bar Hover Scrubber:** Hover over the `🔴 3` badge in the top bar to scrub thumbnails of every event while you were out, then click **Open viewer** or **Mark reviewed**.
- **In-App Recordings Tab:** One continuous timeline across all hours with clickable **Person**, **Motion**, and **Sound** pins and tamper-verification badges.
- **Full-Screen Web Viewer (`launchers/view_today.command`):** Includes **Activity Only (`A`)** to skip quiet hours, **Skip Gaps (`G`)**, and instant keyboard scrubbing (`Space`, `←`/`→`, `↑`/`↓`).

---

## Phone Photo Alerts (Optional)

1. Open **Settings → Sleep interruptions → Set up push notifications…** in `SecurityRobotMac`.
2. Scan the **QR code** with the free **ntfy** app ([iOS](https://apps.apple.com/app/ntfy/id1625396347) / [Android](https://play.google.com/store/apps/details?id=io.heckel.ntfy)).
3. Click **Send Test Push** to confirm your phone buzzes right away.

---

## Frequently Asked Questions

<details>
<summary><strong>Does my Mac's screen have to stay on?</strong></summary>

No. There is no live camera preview window while armed, so your display can go to sleep to save battery and keep your Mac discreet.

</details>

<details>
<summary><strong>What happens if someone closes the lid or hits the power button?</strong></summary>

Security Robot immediately saves and seals the video recorded up to that second, sends an optional phone alert, marks the pause as **system sleep** in the timeline, and resumes automatically when the Mac wakes and unlocks.

</details>

<details>
<summary><strong>Where are recordings saved, and is anything uploaded?</strong></summary>

Everything stays 100% local on your Mac (in `~/Library/Application Support/SecurityRobotMac/Recordings/` for the app, or `recordings/` for the CLI). Nothing is uploaded unless you turn on optional phone push alerts.

</details>

---

## Advanced: Command-Line Tools & 5–7 Day Battery Mode

<details>
<summary><strong>Extended Battery Mode (5–7 Days), CLI & Repo Layout</strong></summary>

### 5–7 Day Battery Mode (Audio-First CLI)
Keeps the camera off (~0.3 W) while listening 24/7, waking the camera for 60 s only when sound crosses your threshold:
```bash
./cli/run_security.sh --threshold -40 --duration 120
```

### Build & Run from Source
```bash
./SecurityRobotMac/build_app.sh
open SecurityRobotMac/build/SecurityRobotMac.app
```

### CLI Arming, Detection & Local CI
```bash
./cli/install_arm_agent.sh menubar   # install/relaunch menu-bar supervisor
./cli/arm                            # arm recording
./cli/disarm                         # Touch ID disarm + audit photo
./cli/status --diagnose              # one-screen status & diagnostics
./analysis/detect.sh --play --serve  # intrusion + gap reports + web viewer
./ci.sh                              # run local CI checks
```

</details>

---

## Responsible & Private Use

Security Robot is designed to help you protect **your own private space** (your dorm room, apartment, home, hotel room, or personal office). Please follow local laws and consent rules — especially regarding audio recording in shared spaces or workplaces.

---

Copyright © 2026 Dan Park.
Released under the [Apache License 2.0](LICENSE).
Made with ❤️ in California.
