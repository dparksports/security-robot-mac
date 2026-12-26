# Robot Mac Marathon

A reliable, async-signal-safe macOS command-line tool for capturing video and audio time-lapses — with a low-power security mode that listens for days on battery.

<p align="center">
  <img src="docs/infographic-modes.svg" alt="Two recording modes compared: Timelapse (continuous) and Security (low power)" width="840">
</p>

## Download

Prebuilt Apple Silicon artifacts are available on the [releases page](https://github.com/dparksports/security-robot-mac/releases):

**2026.12.20 — Mac GUI app (SecurityRobotMac)**

- [`robot-mac-gui-v2026.12.20-macos-arm64.zip`](https://github.com/dparksports/security-robot-mac/releases/download/v2026.12.20/robot-mac-gui-v2026.12.20-macos-arm64.zip) — `SecurityRobotMac.app` + `Install Security Robot.command` (SwiftUI: person/motion/sound monitoring with battery-first no-preview design, event-triggered recording, signed-chain tamper protection, PIN-gated alarm notifications with away-mode photo push, configurable arming countdown, master-timeline recordings browser with a session player for night playback, IR night capture, camera-stall reporting, sleep-interruption cushion with optional push)
- [`SHA256SUMS.txt`](https://github.com/dparksports/security-robot-mac/releases/download/v2026.12.20/SHA256SUMS.txt) — SHA-256 checksum for the zip

Older releases: v2026.12.17.4 (in-app push setup), v2026.12.17.3 (sleep cushion: seal + notify + labeled gaps), v2026.12.13.10 (recordings player crash fix), v2026.12.13.9 (coverage timeline), v2026.12.13.8 (one-tap passcode change), v2026.12.13.7 (passcode UX hardening), v2026.12.13.6 (first-arm crash fix), v2026.12.13.5 (battery mode), v2026.12.13.4 (Mac GUI app v1), v2026.12.13.3 (one-command detection suite), v2026.12.13.2 (iPad recorder), v2026.12.13.1 (timestamp watermark), v2026.12.13 (sleep-stall watchdog).

Release versions are the date (CalVer): the version string, git tag, and release title are the same string — `2026.12.17` — and a second release the same day appends `.N` (`2026.12.17.2`). One command does a release: `./release.sh "short title" [notes.md]` — the title is a few words (it names the release page, the tag, and the commit subject), and the optional markdown notes file becomes the release body and the commit body. The command stamps the date into the app, gates on `./ci.sh`, commits, tags, pushes, and publishes. Historical `v1.x-YYYY-MM-DD` tags predate the switch.

Install (the build is ad-hoc signed and unsigned — Gatekeeper rejects quarantined unsigned apps with a misleading "damaged/incomplete" error, so strip the quarantine flag once):

```bash
shasum -a 256 -c SHA256SUMS.txt          # verify the download
unzip robot-mac-gui-v2026.12.20-macos-arm64.zip
xattr -cr SecurityRobotMac.app           # remove quarantine (or double-click
open SecurityRobotMac.app                #   "Install Security Robot.command")
```

Grant Camera and Microphone access on first launch.

**Two ways to run — one download.** The release zip carries both doors:

1. **GUI app** — `Install Security Robot.command` (PIN-gated alarm, IR night capture, tamper chain).
2. **Terminal agent** — run the installer once from the unzipped folder:
   `bash "Install CLI.command"` (checks the Swift compiler, installs ffmpeg, sets up the
   review venv, offers the always-on agent and the menu-bar toggle). Then, from that folder:

```bash
./arm        # 🟢 start recording — camera-verified before it claims success
./disarm     # 🔒 stop — Touch ID, an audit photo, a journal entry (recorder journals every event)
./status     # one glance: armed? agent installed? today's journal, audit log, disk
```

No Terminal at all? `./install_arm_agent.sh menubar` puts a **🟢/🔴 toggle in the top menu
bar** — click to arm, click to disarm (Touch ID), one menu for the viewer and live status.
It is a remote control for the same scripts, so journaling and audit stay identical.

The recorder is built from source on first arm (`swiftc`, part of the setup above) — the scripts
themselves ship in the zip's `cli/` folder. `./disarm` is the only stop that leaves an audit photo;
anything else that ends a session (kill, logout, crash) is journaled with its exit code, and every
Touch ID disarm attempt — granted or denied — is photographed and logged to
`~/.securityrobot/audit.log`. See [Usage](#usage) below for the agent, the review viewer
(`view_today.command`), and the detection suite.

## Features
- Captures time-lapse frames from the default Mac camera at configurable intervals
- Synchronized audio capture from the default microphone
- Timestamp watermark burned into every video frame (wall clock, top-right)
- Graceful shutdown handles `Ctrl+C` safely to ensure valid, playable output files
- Built-in disk space monitoring (stops gracefully if free space drops below 5GB)
- Hardware-accelerated H.264 encoding

## Feature Menu

Not sure which tool does what? The interactive menu lists every feature with its options, prompts you for each setting (Enter accepts the default), and runs it:

```bash
python3 menu.py          # interactive menu
python3 menu.py --list   # print all features + options without prompts
```

It covers both recording modes, intrusion detection for either mode, coverage summaries, the calendar and player views, the recovery/muxing tools, and setup (FFmpeg install, venv creation). Each entry shows its available flags and defaults before running.

## Requirements

- **macOS 14 (Sonoma) or later** — this tool uses AVFoundation APIs that require a recent version of macOS. It will not compile or run correctly on older versions.
- **Xcode Command Line Tools** — required for the `swiftc` compiler. Install with:
  ```bash
  xcode-select --install
  ```

### FFmpeg Dependencies

The Python recovery and muxing scripts require FFmpeg binaries locally. You can instantly install them into this folder without needing Homebrew:
```bash
./install_ffmpeg.sh
```

## Permissions (Camera & Microphone)

macOS requires explicit user consent for camera and microphone access. **This is a one-time setup** — once granted, the permission persists for the compiled binary.

### How to grant access

1. **On first run**, macOS will display a permission prompt asking for camera and microphone access. Click **Allow** for both.

2. **If you accidentally denied access**, or if the prompt didn't appear, go to:
   - **System Settings → Privacy & Security → Camera** — enable access for `timelapse` (or Terminal, if running via `swift`)
   - **System Settings → Privacy & Security → Microphone** — enable access for `timelapse` (or Terminal, if running via `swift`)

3. **To reset permissions** (forces the prompt to appear again):
   ```bash
   tccutil reset Camera
   tccutil reset Microphone
   ```

> **Note:** When running with `swift timelapse.swift` (interpreted mode), macOS associates the permission with **Terminal.app** (or your terminal emulator). When running the compiled binary (`./timelapse`), the permission is associated with the binary itself.

## Usage

### 1. Compile the script

```bash
swiftc timelapse.swift -o timelapse \
  -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker Info.plist
```

This embeds the `Info.plist` into the binary so macOS can properly identify the app and show permission prompts.

### 2. Run the time-lapse
```bash
./timelapse
```
Or you can use the provided bash scripts for continuous looping:
```bash
./run_timelapse.sh
```

Segments land in `recordings/<day>/` — one folder per day, created as they are written, so reclaiming disk space is a folder per day. A new file every hour by default (`~1 GB`, `--rotation SECONDS` to change — the flag passes straight through the script); shorter rotations, e.g. `--rotation 900` for quarter-hourly files, cost more interruptions recovery only after a hard power loss. Sound-triggered sessions (below) nest under `security/`. The analysis tools find recordings in either layout, including files loose in this folder from older sessions.

### Arming & disarming

With the always-on agent installed, recording survives crashes, `kill -9`, closed Terminal windows, logouts and reboots — launchd relaunches it within seconds, at every login too:

```bash
./install_arm_agent.sh     # arm: installs the agent and starts recording now
./disarm                   # stop — gated by Touch ID (see below)
./arm                      # start again
./install_arm_agent.sh uninstall    # remove the agent entirely
```

`./disarm` asks for **Touch ID — no password**: on success an audit photo of the room is saved into `recordings/<day>/` next to the footage, then recording stops cleanly. A denied attempt (wrong finger, or cancel) saves the photo too, keeps recording, and — if you set up the push URL — notifies your phone: *disarm attempt denied, photo captured*. The photo is the evidence a forced disarm can't hide; it names nobody, it just shows the room at that second (watermark included). `./arm` re-arms without asking — it is idempotent (arming twice never discards the segment in progress) and verifies the camera is actually streaming before claiming success. `Disarm.command` / `Arm.command` are the double-clickable versions, and `security_auth --check` reports whether Touch ID is usable on this Mac.

Push notifications (opt-in via `~/.securityrobot/push_url`) fire for the whole lifecycle: **armed** (recording started), **locked** (system sleep — recording pauses), **unlocked** (wake — recording resumes), **unarmed** (stopped), plus the snapshot and denied-disarm alerts above.

### 3. Graceful Exit
Press `Ctrl+C` once to gracefully terminate recording. The script will safely finalize the `moov` container atom to ensure the `.mov` file is valid and playable before exiting.

### System sleep during a session (power button,  Sleep, lid close)

An explicit sleep — including an **accidental power-button press after arming** — cannot be vetoed by the app: the camera stops within seconds and the Mac freezes. The recorder cushions this by notifying at every moment the user can still be reached:

1. **Immediately** (the ~30 s grace window): a notification banner with sound, a terminal bell, and a loud `!!! SLEEP REQUESTED` line in the session log. Footage captured so far is finalized and safe.
2. **On wake**: a follow-up banner — *"Recording resumes (paused 9 h 58 min). Camera starts once the Mac is unlocked."* It queues while the Mac is locked and appears the moment you unlock. The launcher loop restarts the recording automatically; no need to re-arm.
3. **Remote push** (opt-in): a phone/desktop push via an ntfy.sh-style endpoint — the only channel that reaches you *while* the Mac sleeps. Enable it with:
   ```bash
   mkdir -p ~/.securityrobot
   echo "https://ntfy.sh/your-private-topic-name" > ~/.securityrobot/push_url
   ```
   Push is sent only on sleep/wake events; remove the file to disable.
4. **Coverage-gap marker**: if a session is interrupted and never resumes in-process (the Mac stays asleep, or you reboot), the next arm prints *"Previous armed session was interrupted by system sleep at HH:MM:SS — there is a coverage gap."*

The launcher also writes a daily session log (`timelapse_session_YYYY-MM-DD.log`) capturing every banner, watchdog event and frame count, and wraps the loop in `caffeinate -is` so the *idle* sleep timer (e.g. the 1-minute battery profile) cannot end a session on its own. Explicit sleep still ends a recording — keep the Mac lid-open and on AC for a true all-day session.

## Fixing Corrupted Files

If you have older recordings from a previous version of the script that crashed or failed to save properly (resulting in files missing the `moov` atom), a recovery script is included:

```bash
# Requires ffmpeg and a short "reference" recording created by the fixed script
python3 recover_mov.py
```

## Intrusion Detection

### One command: `./detect.sh`

After any recording session, this single command sets up everything it needs (FFmpeg, the Python venv with numpy/pillow — first run only) and produces both reports:

```bash
./detect.sh                    # everything found: intrusion report + coverage report
./detect.sh latest             # only the newest security session (or timelapse)
./detect.sh --gaps-only        # coverage/watermark report only
./detect.sh --no-gaps          # intrusion report only
./detect.sh --play --serve     # … and refresh the viewer page (see Viewing your days)
./detect.sh --threshold 20     # other flags pass through to detect_intrusion.py
```

Events are also written to `intrusion_report.json` beside the report, for the [session player](#session-player-the-whole-run-as-one-video) and for anything else that wants them.

For a double-clickable version, open `detect_events.command` in Finder — it runs `detect.sh` in a Terminal window and keeps it open so you can read the summary.

`detect_intrusion.py` analyzes recordings from either mode and flags potential intrusions. It requires the local FFmpeg binaries (`./install_ffmpeg.sh`) and a Python virtualenv:

```bash
python3 -m venv .venv
.venv/bin/pip install numpy pillow
```

### Security sessions (sound-triggered clips)

Run from the folder containing your session folders (`security/<name>/`, or `security_*/` from older sessions):

```bash
.venv/bin/python detect_intrusion.py
```

Each trigger clip is scored with three signals, then clustered:

- **Motion & presence** — 12 evenly-spaced frames are extracted per clip and compared pixel-by-pixel. *Movement* (pixels changing between consecutive frames) catches someone walking through; *presence* (pixels deviating from the clip's median frame) catches someone standing still.
- **Audio correlation** — the continuous hourly `.m4a` recordings are scanned with `silencedetect` for loud periods; a trigger clip whose timestamp falls inside one is marked audio-confirmed. Since the mic records independently of the trigger pipeline, this is real corroboration, not the trigger echoing itself.
- **File size (corroborating only)** — HEVC targets a fixed bitrate, so a size anomaly (>12% from the session median) only flags a clip when the audio confirms it too.
- **Event clustering** — flagged clips within 5 minutes of each other are grouped into a correlated intrusion event; isolated clips are more likely one-off noise.

### Timelapse recordings (continuous camera)

```bash
.venv/bin/python detect_intrusion.py --timelapse timelapse_YYYY-MM-DD_HH-MM-SS.mov
.venv/bin/python detect_intrusion.py --timelapse timelapse_*.mov      # a whole run, every file
```

**Every frame is analyzed.** The recorder writes about one a second; keeping one in thirty (the older method) could not see anything shorter than half a minute. Each frame is reduced to 320 px wide — enough for person-sized change, and a long recording is streamed to disk rather than shrunk further — and scored in three lanes:

- **Activity** — *movement* (pixels changing between consecutive frames) and *presence* (pixels differing from a rolling background of the empty scene). A burst counts when it lasts a couple of frames or is large in one, and bursts a few seconds apart are one event. In a lit scene, a lasting difference that nothing moved into is reported as an *exposure change* — the camera's exposure or the light shifting — not as someone standing there; in a dark one it is a light.
- **Lighting** — lights on and off, brightness steps, saturated bursts (headlights, a torch), runs of pure black (camera covered or off), and a **light in an otherwise dark room**: the one thing a camera can see at night, reported as one event from the first frame the room brightens to the last lit one.
- **Visibility** — the share of frames too dark to see in. It is printed with the results because "no events" on a blind camera means nothing was visible, not that nothing happened; an infrared illuminator is what fixes that.

Each event's thumbnail is taken from its most informative frame (the busiest of a movement, the brightest of a light). A frame too dark to make out is brightened for the thumbnail and the card says so — it is for looking at, not for judging how bright the moment was. The thresholds live at the top of `scene_scan.py`, which also holds synthetic self-tests: `python3 scene_scan.py --selftest`.

**Times follow the frames.** The recorder burns the wall clock into every frame, and the analyzer reads it back — two frames per recording, with the same reader as `detect_gaps.py --decode` (it needs the glyph templates described under [Watermark verification](#watermark-verification-reading-the-wall-clock-back---decode); without them the file's own timeline is used). A healthy recording agrees to within a second or two. One from the recorder before it wrote real timestamps was stamped at a fixed 1 fps while capturing slightly slower, so its own timeline fell 21 minutes behind over a single night; for such a file, event times follow the clock on its frames and the report says so. Where the reader cannot make out the stamp (white digits on a pale wall), later times are flagged as less certain.

The recording's own audio track is also scanned for loud periods and reported as **🔊 sound events** with wall-clock times (derived from the filename start time), alongside the presence events in the CLI summary and the HTML dashboard.

### Options

| Flag | Default | Description |
|---|---|---|
| `--threshold <pct>` | `15` | Changed-pixel % to flag motion/presence |
| `--size-threshold <pct>` | `12` | File-size anomaly % (audio-corroborated only) |
| `--cluster-window <sec>` | `300` | Gap below which flagged clips form one event |
| `--timelapse <mov...>` | — | Continuous timelapse files to analyze |
| `--tl-interval <sec>` | `1` | Keep one frame per N seconds (`1` = every frame) |
| `--tl-width <px>` | `320` | Width frames are reduced to before scoring |
| `--no-audio` | — | Skip the sound-event scan of timelapse audio tracks |
| `--sessions <dir...>` | auto | Specific `security_*` folders |
| `--no-motion` | — | Skip frame analysis (file-size/audio only) |
| `--output <html>` | `intrusion_report.html` | Report path (events go to the matching `.json`) |

Both modes can be combined in one report. The output is an HTML dashboard with summary cards, thumbnails for every flagged event, filterable event lists, per-session file-size timelines, and the timelapse deviation chart.

### Session player: each run as one video

A run is a handful of hourly files. `session_player.py` joins each run into one scrubbable video with a timeline bar for the whole run: what was recorded, where the gaps are, and when events happened.

```bash
.venv/bin/python session_player.py                    # every timelapse_*.mov here, one player per run
.venv/bin/python session_player.py --serve --open     # … and open the viewer page in the browser
.venv/bin/python session_player.py --quality original # lossless full-resolution copy
./detect.sh --play --serve                            # detect first, then refresh the viewer
```

- **Lossless.** Every recording shares one encoding, so the files are joined without re-encoding (`-c copy`): every frame is the recorded one. `--quality original` keeps that full-resolution copy; the default, `--quality proxy`, re-encodes a small 480 px copy that is still one keyframe a second, so seeking is instant.
- **Gaps are shown, not skipped.** Where the recorder was down for 30 s or more (`--gap-threshold`), a black clip with a red border fills the hole, so the bar stays true to wall-clock time and "no footage" cannot be mistaken for "a dark room". That holds for recordings from the earlier recorder too, whose own timeline ran behind the wall clock: the bar spreads them over the time they really covered, and the page says so.
- **Events on the bar.** Events from the detector (`--events intrusion_report.json`, written by every run) are pinned on the bar and listed beside it; click one to jump to its busiest or brightest second. *Skip gaps* and *Activity only* play the night through without the empty parts.
- **Keyboard.** `Space` play/pause · `←`/`→` 1 s (`Shift`: 60 s) · `↑`/`↓` or `[`/`]` previous/next event · `A` activity only · `G` skip gaps · `Home`/`End` start/end of the run.

Each run gets its own folder under `night_playback/` (ignored by git), named by when it started — recordings more than an hour apart (`--run-gap`) are separate runs, so a folder holding several nights gets one player per night. A run's folder holds the video, `session.json` (the timeline as stitched) and `session_player.html`. Every build ends by writing **`night_playback/index.html`**, the viewer: one card per run — its window, what was recorded, the gaps, event counts, size — with links to each player and to the two reports. The recordings themselves are never modified; each video is a derived copy, rebuilt only when the set of recordings changes (`--force` to rebuild anyway).

**Armed sessions of the Mac app play here too.** The player also builds one scrubbable video per armed session of the Mac GUI app, from `~/Library/Application Support/SecurityRobotMac/Recordings/session-*/` (`--app-sessions [dir]`; with no recordings named on the command line they are included automatically, and `--no-app-sessions` skips them). One armed period is one player: segment times come from the signed sidecars the app writes beside each `rec-*.mov` — the same source the app's own Recordings browser trusts — the app's person/motion/sound events are pinned on the bar with their thumbnails, and segments still being written (an armed session's open segment) join on a later rebuild. The sessions are read-only — nothing is written into their folders, which the app treats as tampering. In *Event clips* mode the camera records only at triggers, so most of the bar reads as no-footage by design; the card says the mode.

### Viewing your days

- **Any time:** open `night_playback/index.html`. Scrubbing video needs a local server; the page checks for one and shows the command if it's down: `.venv/bin/python session_player.py --serve`.
- **One double-click:** `view_today.command` refreshes detection, the reports, the players and the viewer, then opens the page (reusing the always-on server if it is installed, otherwise starting one for the session).
- **One button:** on a served page, **🔄 Reconsolidate yesterday + today** rebuilds the last two days right from the viewer — unchanged videos are reused, newly sealed segments join their armed sessions, and events and thumbnails refresh. Older days whose player is missing are left out (the daily job's full pass builds those). The same scoping is on the command line: `session_player.py --days 2`.
- **Automatically:** two optional per-user LaunchAgents, each removed by running it with `uninstall` and previewable with `--print`:
  - `install_view_server.sh [port]` keeps the viewer's server running (loopback only; restarts at login and if it ever exits). With it installed, the viewer is simply always openable — no Terminal.
  - `install_daily_view.sh [HH:MM] [days]` (default 09:00, keep 14 days) runs `./detect.sh --play --retention <days>` once a day. If the Mac is asleep at the appointed time, launchd runs it on the next wake. Analysis takes minutes and grows with how many recordings are kept.
- **Disk space:** `--retention <days>` deletes derived players older than that at each rebuild (default: never). The viewer's **Delete…** button frees a single run — its size is on the card, and the page updates as it goes. Only `night_playback/` copies are ever deleted: the `timelapse_*.mov` recordings — and the app's armed sessions in Application Support — are never touched, and a deleted player is rebuilt from them the next time it is asked for (unless the app has pruned that session under its 5 GB cap). The delete button exists only on a page served by the local server, and the server accepts deletion requests only for its own run folders.

## Coverage Gaps & Watermark Integrity

`detect_gaps.py` answers a different question than intrusion detection: **was anything missed?**

### Coverage gaps (metadata level)

Every recording self-describes its coverage — the filename encodes the start time and `ffprobe` reads the true duration — so the tool can merge all recordings into a coverage map and flag every uncovered stretch:

- **Timelapse recordings** are the continuous channel: their intervals *are* the expected coverage. A gap means the Mac slept, the recorder loop died, or footage was deleted.
- **Security sessions** are sound-triggered, so camera-off periods are by design. Coverage there is measured on the hourly `audio_*.m4a` chunks instead — the always-on channel. Video gaps inside a session are never flagged.

Gaps above `--gap-threshold` (default 60s) are reported; smaller holes between consecutive files are expected relaunch overhead and shown as amber "routine" markers on the timeline. Deleted footage shows up as a hole in the timeline — no in-file analysis can catch that, only this cross-file view can.

### Watermark presence (pixel level)

For each timelapse recording, frames are sampled and the v1.2.0 burned-in timestamp region (top-right, geometry replicated from the recorder) is checked for white stamp pixels:

| Verdict | Meaning |
|---|---|
| `stamp ok` | Every sampled frame carries the watermark |
| `STAMP GAPS` | Some frames lack it — frames written by a broken or modified recorder |
| `no watermark` | Recorded before v1.2.0, or the stamp was removed |

This is a presence heuristic, not a full read-back of the timestamp — for that, see the next section.

### Watermark verification: reading the wall clock back (`--decode`)

`--decode` goes further and **reads the burned-in timestamp from the pixels**, then cross-checks it. The stamp always contains exactly 18 visible glyphs in a fixed pattern (`DDDD-DD-DD DD:DD:DD`); the decoder thresholds the stamp region, segments the glyphs, rejects anything that doesn't match the expected 18-glyph layout, and classifies the digit slots against reference templates rendered by `stamp_templates.swift` — the same font (`monospacedDigitSystemFont`) and the same size formula the recorder uses.

Build the template generator once, next to the analysis tools:

```bash
swiftc stamp_templates.swift -o stamp_templates
```

`detect_gaps.py --decode` then samples ~25 frames per recording and applies three cross-checks:

| Cross-check | Verdict | Catches |
|---|---|---|
| decoded time vs filename + PTS, per sample | `VERIFIED` (max Δ ≤ `--stamp-tolerance`, default 2s) | nothing wrong — the healthy case, proven |
| consistent Δ ≠ 0 across all samples | `CLOCK OFFSET +Xs` | system clock changed after recording — the stamp shifts, container timing doesn't |
| Δ varies between samples | `SPLICE SUSPECTED` | frames inserted or replaced inside a file (e.g. frozen-frame inserts, which freeze the stamp while PTS advances) |
| last stamp of file N vs first of file N+1, vs the gap map | `boundary verified` / `boundary conflict` | renamed or replaced files that look contiguous — filenames can lie, pixels can't |

```bash
.venv/bin/python detect_gaps.py --decode
```

Limits, stated plainly: this verifies **self-consistency, not cryptographic authenticity** — it catches accidents and naive tampering (deletions, renames, splices from tools without the recorder), not footage re-stamped by someone controlling the recorder itself. At aggressive bitrates glyphs can blur; the decoder never guesses — undecodable samples are reported as unreadable, never as a wrong time.

### Usage

```bash
.venv/bin/python detect_gaps.py                                  # auto-discover everything
.venv/bin/python detect_gaps.py --timelapse timelapse_*.mov      # specific files
.venv/bin/python detect_gaps.py --sessions security_* --no-stamp
```

Output: `coverage_report.html` — a visual timeline per mode (green recorded / amber relaunch holes / red gaps), a gap table with wall-clock times, and the per-file watermark verdicts.

### Options

| Flag | Default | Description |
|---|---|---|
| `--sessions <dir...>` | auto | Security session folders |
| `--timelapse <mov...>` | auto | Timelapse recordings |
| `--gap-threshold <sec>` | `60` | Uncovered seconds that count as a gap |
| `--stamp-samples <n>` | `9` | Frames sampled per file for the watermark check |
| `--no-stamp` | — | Skip the watermark presence check |
| `--decode` | — | Decode the burned-in wall clock and cross-check timestamps |
| `--decode-samples <n>` | `25` | Frames sampled per file in `--decode` mode |
| `--stamp-tolerance <sec>` | `2` | Decoded-vs-expected drift that still verifies |
| `--templates <dir>` | `templates` | Directory for `stamp_templates` glyph output |
| `--output <html>` | `coverage_report.html` | Report path |

## Mac GUI App (SecurityRobotMac)

A native SwiftUI macOS app that turns the recorder into a battery-first security monitor: **person/motion/sound detection**, an **event feed**, a **session browser with playback**, a **PIN-gated alarm**, and **tamper-evident recording** — with **no live preview** (the display is the biggest battery draw, and the capture pipeline doesn't need it).

### Features

- **Status dashboard** — arm state, recording status, detection numbers (motion %, person count, sound dB) as cheap text updates, and the event feed. No camera preview by design: detections keep running with the display asleep, and while disarmed the **camera and mic are completely off** (zero sensor draw).
- **Detection events** — person (Vision framework, ~1 Hz), motion (strided luma diff), and sound (RMS dBFS) each trigger events with thumbnails, persisted per session as `events.jsonl`. In *Event clips* mode a trigger also starts (or extends) a 60 s HEVC clip; *Continuous* mode rotates segments like the iPad app; *Monitor only* records nothing.
- **Alarm with PIN gate** — home-alarm semantics, on by default: while armed, any trigger starts a grace countdown (10/30/60 s, configurable) with a passcode banner across the app. Enter the passcode to cancel; otherwise a **macOS notification with a photo of the moment** is sent (shown even on the lock screen or another display), repeating on a 60 s cooldown until you disarm or enter the PIN. Same passcode as disarm (default 1234).
- **Recordings browser with master timeline** — every retained session opens onto a **coverage summary** ("18 h 24 m recorded · 2 events · no gaps ≥ 30 s"), a **per-hour grid** (green = recorded + quiet, dot-counted = events, amber = partial, red = uncovered gaps in continuous mode; camera-off hours in event-clip mode are shown as by-design), and a **master scrubber** spanning every segment: drag to any wall-clock moment and the right file loads and seeks automatically, playback auto-advances across segment boundaries, and event pins are clickable. The per-segment list below carries the integrity badges — timeline blocks take the same colors, doubling as an integrity map.
- **Tamper protection** — every finished segment gets a SHA-256 + metadata record signed by a **Secure Enclave P-256 key** (falls back to Ed25519 in the Keychain on machines without an enclave). Segments are chained into a signed per-session `manifest.jsonl`; the manifest is re-signed after every append. The Verify tab (and the integrity badges in the Recordings browser) detects:

  | Tamper | Detected by |
  |---|---|
  | Modified clip bytes | digest mismatch vs sidecar |
  | Deleted segment | manifest chain break / missing file |
  | Reordered / inserted clips | chain hash + unlisted-file check |
  | Rebuilt manifest | signature over manifest digest |
  | Frozen-frame splices | burned-in stamp presence check |

  The private key never leaves the Secure Enclave. **Limits, stated plainly:** this proves integrity against anyone without that key — it cannot detect footage re-signed by someone running this app on this Mac after tampering. Export the public key (Verify tab) and keep a copy elsewhere to verify recordings on another machine. The burned-in watermark stays byte-compatible with `detect_gaps.py --decode` (`StampGeometry.swift` mirrors the CLI recorder's geometry), so pixel-level decode cross-checks still work.

### Build & run

With **Xcode**: open `SecurityRobotMac/SecurityRobotMac.xcodeproj`, select your team in Signing & Capabilities, Run.

Without **Xcode** (command line tools only):

```bash
./SecurityRobotMac/build_app.sh
open SecurityRobotMac/build/SecurityRobotMac.app
```

Grant Camera and Microphone access on first launch. Recordings live in
`Application Support → SecurityRobotMac → Recordings/session-*/` (one folder
per armed period: `rec-*.mov` segments, `.mov.sig.json` sidecars, signed
`manifest.jsonl` + `manifest.sig`, `events.jsonl`, `thumbnails/`).

### Arming

Same flow as the iPad app: **ARM** → 5 s countdown (cancel from the toolbar) → armed. While armed the app records per the selected mode, prevents idle **system** sleep, and gates its own networking. **DISARM** requires the passcode (default **1234**). While disarmed the capture session is fully stopped — camera and mic draw nothing.

### System sleep while armed (accidental power button)

An explicit sleep — power button,  Sleep, lid close — is a demand macOS doesn't let an app veto: the camera stops within seconds and the whole Mac freezes. The app cushions the mistake instead of preventing it:

- **Immediately**: the open segment is **sealed** (pre-sleep footage stays valid), a notification banner with sound fires, and a `sleep` record is appended to the session's signed manifest.
- **On wake**: capture restarts right away (no stall-watchdog wait), a second banner reports the pause length, and it appears the moment you unlock — frames only flow again after unlock. The launcher-less app resumes on its own; no re-arm needed.
- **In the Recordings browser**: the resulting hole is labeled **system sleep** (timeline tooltip + coverage summary) instead of reading as unexplained data loss.
- **Optional remote push** — Settings → Sleep interruptions → **Set up push notifications…**: a guided flow that generates a random ntfy.sh topic on-device, shows a **QR code** to subscribe your phone (or accepts a custom/self-hosted POST endpoint), and **sends a test push** through the same gated path as real ones so you confirm the chain works. The push host is allowlisted through the armed network gate; the CLI recorder reads the same `~/.securityrobot/push_url` (mirrored by the setup's "share with CLI" toggle).

Idle sleep is still prevented outright while armed (`SleepKeeper`); this cushion covers the explicit-sleep paths that no assertion can block.

### Camera passcode

The passcode guards disarm and alarm cancellation, and it's **checked locally — nothing leaves the Mac**. Hardening: it's stored only as a salted PBKDF2 hash (never readable digits), changing it requires confirming the current one, every passcode field explains what it's for, and entry auto-submits at 4 digits. While the factory default is still active, an amber warning shows on the Status dashboard with a **one-tap "Change passcode…"** action — the warning never displays the actual default digits, and the change works while armed too (it verifies the current code, like any alarm panel).

### Battery: 24 hours vs 7 days

Removing the live preview is what makes battery recording viable — a rendering display costs several watts and buys nothing (detections and encoding read sample buffers directly, not the screen).

| While armed | Power behavior |
|---|---|
| Display | **May sleep** (only idle *system* sleep is prevented) — recording continues untouched |
| Camera + encode | Configurable **1/2/5 fps** while armed (Settings → Recording; default 2 fps) |
| Disarmed | Camera + mic **completely off**, session stopped |

Honest math for a ~50–60 Wh laptop battery:

- **24 hours: yes.** Display asleep + 1–2 fps ≈ 1.5–2.5 W blended → roughly 20–30+ hours.
- **7 days: not with the camera on.** ~0.3 W average is mic-only territory. For a 5–7 day run, use the CLI [Security Mode](#security-mode-extended-battery) (`timelapse_security` — camera off, hourly audio chunks, sound-triggered clips); a matching low-power mode inside the GUI app is on the roadmap.

Tip: put the Mac somewhere it can idle to display sleep (System Settings → Lock Screen), arm, and leave it. The alarm notifications still arrive with the screen asleep.

## Security Mode (Extended Battery)



A low-power security recording mode designed to run for **5–7+ days** on a MacBook Air battery.

<p align="center">
  <img src="docs/infographic-pipeline.svg" alt="What one security session records: hourly audio chunks and sound-triggered video clips" width="840">
</p>

### How it works

- **Microphone records continuous hourly audio** (~0.3W) — the camera is **fully off**
- When sound exceeds a configurable dB threshold → camera turns on → records video for 60 seconds (with audio) → camera turns off
- Audio is saved continuously in 1-hour chunks (e.g. `audio_2026-09-14_06-54-57.m4a`)
- Screen brightness is set to 0 on launch to save power
- Battery level is logged every 10 minutes; auto-shuts down at 5%
- Video is encoded in HEVC at 500 Kbps and Audio in AAC at 32 Kbps for minimal file size

### Usage

```bash
# Compile and run with defaults
./run_security.sh

# Custom threshold (more sensitive) and longer recording
./run_security.sh --threshold -40 --duration 120

# All options
./timelapse_security --help
```

### Options

| Flag | Default | Description |
|---|---|---|
| `--threshold <dB>` | `-30` | Sound level to trigger recording |
| `--duration <seconds>` | `60` | How long to record per trigger |
| `--audio-chunk <minutes>` | `60` | Continuous audio chunk size in minutes |
| `--min-battery <percent>` | `5` | Auto-shutdown battery level |

### Power Budget

| State | Power Draw | Description |
|---|---|---|
| Background audio (always on) | ~0.3 W | Camera fully off, screen off, saving audio to disk |
| Recording (burst) | ~5 W | Camera + HEVC encoding + audio |
| Blended average | ~0.35 W | Assumes ~5% recording time |

> **Tip:** In a quiet environment (few video triggers), expect ~6 days of battery while recording continuous audio 24/7. In a noisy environment, battery life decreases proportionally to camera recording time.

---

Copyright © 2026 Dan Park.
Released under the [Apache License 2.0](LICENSE).
Made with ❤️ in California.
