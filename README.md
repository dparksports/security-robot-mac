# Security Robot for Mac

**Turn any Mac into a private, smart security camera for your dorm, apartment, house, or office.**

Get instant alerts with a photo when motion, a person, or a loud sound is detected — unlock with your **4-digit PIN or Touch ID (fingerprint)**, and review hours of video in seconds with the fast footage viewer.

**Works with your built-in Mac camera — or plug in any USB webcam for a Mac mini or Mac Studio.** No extra hubs, no monthly fees, no cloud uploads. Everything stays on your Mac.

<p align="center">
  <img src="docs/infographic-overview.png" alt="Turn Your Mac Into a Smart Security Camera: motion, person & sound alerts, 4-digit PIN lock & unlock, and fast footage viewer" width="840">
</p>

---

## Why Use Security Robot?

- **Built for Everyday Spaces & Any Mac** — Point your MacBook or iMac at your dorm door, apartment entryway, living room, nursery, or office desk. On a **Mac mini or Mac Studio** (which don't have a built-in camera), just plug in any standard **USB webcam**.
- **Detects People, Motion & Sound** — Knows the difference between a person walking in, general movement, and a loud noise.
- **Instant Alerts (Mac + Phone)** — When armed, any trigger starts a short countdown for you to enter your PIN. If no PIN is entered, you get a notification with a **snapshot photo** of the room — on your Mac and optionally on your phone while you're away.
- **PIN Code & Touch ID Lock / Unlock** — Disarm the Mac app with your **4-digit PIN**, or use **Touch ID (fingerprint)** via the 🟢/🔴 menu-bar toggle (`Install CLI.command` / `./disarm`). Every clip is locked with Apple's hardware tamper protection.
- **Fast Security Footage Viewer** — Never scrub through hours of empty video again. Jump straight to motion, person, or sound pins on one clean timeline.
- **Screen Sleeps to Save Battery** — Your Mac's display turns off while armed so it blends into the room and runs **20–30+ hours on battery** (or indefinitely plugged in). When disarmed, the camera and microphone are **100% off**.

<p align="center">
  <img src="docs/infographic-how-it-works.png" alt="How It Works: 4 Simple Steps" width="840">
</p>

---

## Quick Start (2 Minutes, No Coding Required)

### 1. Download & Open
1. Download the latest Mac app:
   - **[Download SecurityRobotMac (v2026.12.20)](https://github.com/dparksports/security-robot-mac/releases/download/v2026.12.20/robot-mac-gui-v2026.12.20-macos-arm64.zip)** *(Apple Silicon Macs, macOS 14 Sonoma or later)*
2. Double-click the downloaded `.zip` file to unzip it.
3. Double-click **`Install Security Robot.command`** inside the folder.
   > *Why this step?* Because the app is free and independent (not sold through the Mac App Store), macOS blocks unsigned downloads until you approve them once. Running the installer script clears that warning and opens the app for you.
4. When macOS asks for **Camera** and **Microphone** permission, click **Allow** for both.

<details>
<summary>Optional: Terminal install & checksum verification</summary>

```bash
shasum -a 256 -c SHA256SUMS.txt
unzip robot-mac-gui-v2026.12.20-macos-arm64.zip
xattr -cr SecurityRobotMac.app
open SecurityRobotMac.app
```

</details>

### 2. Set Your Personal 4-Digit PIN (or Use Touch ID)
- **In the Mac App (`SecurityRobotMac`)**: The app starts with a temporary factory PIN (**`1234`**). You'll see a yellow reminder at the top of the **Status** screen — click **Change passcode…** right away to set your own 4-digit PIN. Entering 4 digits submits automatically, and your PIN is stored securely on your Mac.
- **Prefer Touch ID (Fingerprint)?** Run **`Install CLI.command`** from the unzipped folder to add the **🟢/🔴 menu-bar toggle** (or use `./arm` and `./disarm` in Terminal). Disarming asks for **Touch ID** — no password needed — and saves an audit photo of the room. If someone fails or cancels Touch ID, it keeps recording and sends a photo alert to your phone.

### 3. Position Your Camera, Arm & Walk Out
1. Angle your MacBook/iMac toward the door or room — or if you're on a **Mac mini or Mac Studio**, plug in a **USB webcam** (macOS picks it up automatically).
2. Click **ARM**. A **5-second countdown** gives you time to step out of view (or click Cancel if you change your mind).
3. Leave your Mac plugged in, or let the screen go to sleep on battery — monitoring keeps running even with the display off.

> **Tip:** Keep the MacBook lid **open**! Closing the lid puts a Mac to sleep, which pauses the camera. In **System Settings → Lock Screen**, you can let the display turn off after 1–2 minutes while keeping the Mac awake.

---

## Setting Up Phone Alerts (When You're Away)

Want a photo sent to your iPhone or Android phone whenever someone enters your room?

1. Open **Settings → Sleep interruptions → Set up push notifications…** inside the app.
2. The app creates a private, random notification channel and shows a **QR code**.
3. Install the free **ntfy** app on your phone ([iOS](https://apps.apple.com/app/ntfy/id1625396347) / [Android](https://play.google.com/store/apps/details?id=io.heckel.ntfy)) and scan the QR code.
4. Click **Send Test Push** in the Mac app to make sure your phone buzzes right away.

---

## How the PIN Alarm Works

When the camera is **Armed** and detects a person, motion, or loud sound:

1. **Grace Countdown (10 / 30 / 60 seconds)** — A passcode prompt appears across the app so you can disarm it when you walk back into your own room.
2. **Instant Alert + Photo** — If the countdown finishes without your PIN, the app fires a **macOS notification with a photo of the moment** (visible even on your lock screen) and sends a push alert to your phone if enabled.
3. **Repeats Until Disarmed** — Alerts repeat every 60 seconds until you enter your 4-digit PIN.

---

## Fast Security Footage Viewer

You shouldn't have to watch 8 hours of an empty room to check if anything happened. Security Robot gives you two fast ways to review footage:

<p align="center">
  <img src="docs/infographic-viewer.png" alt="Fast Security Footage Viewer timeline with clickable event pins and three recording modes" width="840">
</p>

### Option A: Built-In Recordings Tab (Inside the App)
Open the **Recordings** tab in `SecurityRobotMac`:
- **Daily Summary** — Instantly see `"10 h 14 m recorded · 3 events · no unexpected gaps"`.
- **Hourly Grid** — Green blocks are quiet hours; dotted blocks show where events happened; red blocks highlight any time the Mac was asleep.
- **One Continuous Scrubber** — Drag anywhere along the timeline and the player jumps straight to that exact moment, playing seamlessly from hour to hour.
- **Clickable Event Pins** — Tap any **Person**, **Motion**, or **Sound** pin to jump right to the action.
- **Tamper Badges** — Every clip is verified against Apple's Secure Enclave so you know nothing was deleted or altered.

### Option B: Full-Screen Fast Web Viewer (`launchers/view_today.command`)
For reviewing multiple days or scrubbing at lightning speed in your browser:
- Double-click **`launchers/view_today.command`** to open the **Night Playback Viewer**.
- **Activity Only (`A`)** — Plays *only* the moments with motion, people, or sound and skips everything else.
- **Skip Gaps (`G`)** — Jumps automatically over empty or asleep periods.
- **Fast Keyboard Shortcuts**:
  - `Space` — Play / Pause
  - `←` / `→` — Step 1 second (`Shift` + arrow for 60 seconds)
  - `↑` / `↓` or `[` / `]` — Jump to Previous / Next Event
- **One-Click Cleanup** — Click **Delete…** on any old day's viewer copy to free up disk space (your original recordings stay safe).

---

## Choosing a Recording Mode

Pick the mode that fits your space in **Settings → Recording**:

| Mode | What It Does | Best For |
|---|---|---|
| **Event Clips** *(Recommended)* | Records a 60-second video clip whenever a person, motion, or sound triggers. | Dorms, apartments, offices, saving disk space |
| **Continuous** | Records non-stop like a dashcam so every single second is saved. | Plugged-in Macs where you want 100% continuous footage |
| **Monitor Only** | Sends alerts and saves event thumbnails without saving video clips. | Instant notifications with minimal disk usage |

> **Need 5–7 days on battery without a charger?** See the **Extended Battery Mode** under [Advanced / Command-Line Tools](#advanced-command-line-tools) below.

---

## Frequently Asked Questions

<details>
<summary><strong>Does my Mac's screen have to stay on?</strong></summary>

No! By design, the app has no live camera preview window so your display can go to sleep. Recording and detection continue normally with the screen dark, saving battery and keeping your Mac discreet.

</details>

<details>
<summary><strong>What happens if someone closes my MacBook lid or presses the power button?</strong></summary>

macOS forces the Mac to sleep when the lid closes or the power button is pressed, but Security Robot cushions the interruption:
1. It immediately saves and seals the video recorded up to that second.
2. It logs the interruption and sends a phone push alert (if enabled).
3. As soon as the Mac wakes up and is unlocked, recording resumes automatically — no need to re-arm.
4. The viewer marks that exact window as **system sleep** so you know why there was a pause.

</details>

<details>
<summary><strong>Where are my recordings saved, and will they fill up my hard drive?</strong></summary>

Recordings from the Mac app are saved privately on your Mac in:
`~/Library/Application Support/SecurityRobotMac/Recordings/`

The app monitors free disk space and automatically manages storage (capping older sessions) so your Mac won't run out of space.

</details>

<details>
<summary><strong>How do I know nobody deleted or edited a clip?</strong></summary>

Every finished video segment is stamped with the wall-clock time and cryptographically signed using your Mac's **Secure Enclave** (or Keychain). The **Verify** tab and **Recordings** browser automatically check every clip and flag any missing, reordered, or modified files.

</details>

<details>
<summary><strong>Is anything uploaded to the internet?</strong></summary>

No. All video, audio, person detection, and PIN checks happen 100% locally on your Mac. The only optional network traffic is if *you* choose to enable phone push alerts (via ntfy.sh or your own server).

</details>

---

## Advanced: Command-Line Tools & 5–7 Day Battery Mode

For developers, power users, or anyone who wants to run Security Robot from Terminal (or use the ultra-low-power **5–7 day battery mode**), the repository includes full CLI tools and Python analysis scripts.

<details>
<summary><strong>Extended Battery Mode (5–7 Days on MacBook Battery)</strong></summary>

The CLI `timelapse_security` mode keeps the camera **completely off** (~0.3 W) and listens continuously with the microphone. Whenever sound crosses your threshold, the camera wakes up for 60 seconds, records video + audio, and powers back off.

<p align="center">
  <img src="docs/infographic-pipeline.png" alt="Security mode pipeline: continuous hourly audio chunks and sound-triggered video clips" width="840">
</p>

```bash
# Compile and run with defaults (-30 dB threshold, 60s clip)
./cli/run_security.sh

# More sensitive threshold and 2-minute clips
./cli/run_security.sh --threshold -40 --duration 120
```

| Flag | Default | Description |
|---|---|---|
| `--threshold <dB>` | `-30` | Sound level to trigger camera recording |
| `--duration <seconds>` | `60` | Clip length per trigger |
| `--audio-chunk <minutes>` | `60` | Continuous audio file duration |
| `--min-battery <percent>` | `5` | Auto-shutdown battery level |

</details>

<details>
<summary><strong>Interactive Feature Menu & Building from Source</strong></summary>

### Requirements
- **macOS 14 (Sonoma) or later**
- **Xcode Command Line Tools**: `xcode-select --install`

### Build the Mac GUI App from Source
```bash
./SecurityRobotMac/build_app.sh
open SecurityRobotMac/build/SecurityRobotMac.app
```

### Interactive CLI Menu
Not sure which script does what? Run the interactive menu:
```bash
python3 analysis/menu.py          # interactive prompts
python3 analysis/menu.py --list   # list all tools and options
```

### Continuous CLI Timelapse & Touch ID Arming
```bash
# Compile CLI recorder
swiftc -emit-object cli/src/timelapse.swift -o timelapse.o
clang timelapse.o -o timelapse -Wl,-sectcreate,__TEXT,__info_plist,cli/Info.plist

# Run continuously (saves hourly segments into recordings/<day>/)
./cli/run_timelapse.sh

# Always-on LaunchAgent with Touch ID disarm & audit photo
./cli/install_arm_agent.sh
./cli/disarm                 # Touch ID gated; saves room audit photo
./cli/arm                    # idempotent re-arm
```

**30-second arming grace:** capture begins ~30 s after arming — the camera stays
off during the wait so you can leave home without being filmed. A disarm during the
grace cancels before anything is captured; the journal records armed-at vs
capture-from times. Disable with `--grace 0`.

</details>

<details>
<summary><strong>CLI Intrusion Detection, Coverage Verification & Local Viewer Server</strong></summary>

```bash
# Install local FFmpeg binaries (no Homebrew needed)
./cli/install_ffmpeg.sh

# Run intrusion + coverage/watermark detection on all recordings
./analysis/detect.sh
./analysis/detect.sh --play --serve    # also build & serve the web viewer

# Decode burned-in timestamps to verify frame integrity
swiftc cli/src/stamp_templates.swift -o stamp_templates
.venv/bin/python analysis/detect_gaps.py --decode

# Optional background LaunchAgents for the web viewer & daily analysis
./analysis/install_view_server.sh      # keeps local viewer server running
./analysis/install_daily_view.sh       # runs ./analysis/detect.sh --play daily at 09:00
```

Key scripts in `analysis/`:
- `detect_intrusion.py` / `scene_scan.py` / `detect_roi.py` — motion, presence, lighting, sound, and ROI event detection
- `detect_gaps.py` — coverage gap map + burned-in timestamp decoder (`--decode`)
- `session_player.py` — stitches runs into `night_playback/` with `index.html` viewer
- `recover_mov.py` / `repair_mov.py` — recovers `.mov` files missing `moov` atoms after hard power loss

</details>

---

Copyright © 2026 Dan Park.
Released under the [Apache License 2.0](LICENSE).
Made with ❤️ in California.
