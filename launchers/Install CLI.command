#!/bin/bash
# One double-click setup for the Terminal toolkit (./arm · ./disarm · ./status).
# Downloads of the release zip land here: this prepares everything the CLI
# needs, then offers the always-on armed agent. You only run it once.
set -u
cd "$(dirname "$0")"
xattr -cr . 2>/dev/null    # strip the download quarantine so the scripts it runs aren't blocked
# In the repo, this sits in launchers/; step up to repo root.
[ "$(basename "$PWD")" = "launchers" ] && [ -d ../cli ] && cd ..
# The zip keeps the Terminal toolkit in cli/ — when this installer sits at the
# zip root next to the app, step into cli/ if we're in a release zip (flat cli/),
# or stay at repo root if cli/src/ exists.
if [ ! -e ./install_arm_agent.sh ] && [ -e ./cli/install_arm_agent.sh ] && [ ! -d ./cli/src ]; then
    cd cli
    xattr -cr . 2>/dev/null
fi
CLI_DIR="."; [ -d ./cli/src ] && CLI_DIR="./cli"
SRC_DIR="$CLI_DIR"; [ -d "$CLI_DIR/src" ] && SRC_DIR="$CLI_DIR/src"

say() { echo; echo "── $1 ──────────────────────────────"; }

say "checking Xcode Command Line Tools (swiftc)"
if ! xcode-select -p >/dev/null 2>&1; then
    echo "not installed — macOS will prompt you now (takes a few minutes)."
    echo "Re-run this installer after it finishes."
    xcode-select --install 2>/dev/null
    read -n 1 -s -r -p "Press any key to close…"
    exit 1
fi
echo "ok: $(xcode-select -p)"

say "checking ffmpeg (the review viewer needs it — ./arm records without it)"
if command -v ffmpeg >/dev/null 2>&1 || [ -x ./ffmpeg ]; then
    echo "ok"
elif [ -f "$CLI_DIR/ffmpeg-mac.zip" ]; then
    "$CLI_DIR/install_ffmpeg.sh" || echo "⚠️  ffmpeg install failed — ./arm can still record."
else
    echo "not bundled in this download."
    if command -v brew >/dev/null 2>&1; then
        read -p "install via Homebrew now? [y/N] " f
        if [ "${f:-N}" = "y" ] || [ "${f:-N}" = "Y" ]; then
            brew install ffmpeg && echo "ok" || echo "⚠️  brew install failed — run it later; ./arm can still record."
        fi
    else
        echo "  later: brew install ffmpeg   — or copy ffmpeg-mac.zip from the repository here and run ./install_ffmpeg.sh"
    fi
fi

say "setting up the python environment (review suite)"
if [ -x .venv/bin/python ] && .venv/bin/python -c "import numpy" >/dev/null 2>&1; then
    echo "ok: .venv ready"
else
    python3 -m venv .venv && .venv/bin/python -m pip install --quiet numpy pillow \
        && echo "ok: .venv created" \
        || echo "⚠️  venv setup failed — detection tools need it; recording still works."
fi

say "compiling the recorders (first build takes ~30 s)"
# Direct two-step build — never ./run_timelapse.sh --help here: the launcher's
# restart loop doesn't exit after --help and would hang this installer.
swiftc -emit-object "$SRC_DIR/timelapse.swift" -o .itl.o \
  && clang .itl.o -o timelapse -Wl,-sectcreate,__TEXT,__info_plist,"$CLI_DIR/Info.plist" \
  && rm -f .itl.o \
  && echo "ok: timelapse builds" \
  || echo "⚠️  timelapse build failed — see the message above."
swiftc "$SRC_DIR/security_auth.swift" -o security_auth 2>/dev/null && echo "ok: security_auth (Touch ID disarm)" \
    || echo "⚠️  security_auth build failed — ./disarm needs it."

say "always-on armed agent"
if launchctl print "gui/$(id -u)/com.securityrobot.armed" >/dev/null 2>&1; then
    echo "already installed and loaded."
else
    read -p "install it now? Recording survives crashes, logouts and reboots; stopping is ./disarm [y/N] " a
    [ "${a:-N}" = "y" ] || [ "${a:-N}" = "Y" ] && "$CLI_DIR/install_arm_agent.sh"
fi

say "menu-bar toggle (🟢/🔴 in the top menu bar)"
if launchctl print "gui/$(id -u)/com.securityrobot.menubar" >/dev/null 2>&1; then
    echo "already installed."
else
    read -p "install it now? Arm/disarm from the menu bar, no Terminal needed [y/N] " m
    [ "${m:-N}" = "y" ] || [ "${m:-N}" = "Y" ] && "$CLI_DIR/install_arm_agent.sh" menubar
fi

say "ready"
cat <<'EOF'
  Easiest control: the 🟢/🔴 toggle at the right end of the top menu bar.
  Terminal commands (from this folder):
    ./arm        start recording (camera-verified before it claims success)
    ./disarm     stop — Touch ID, an audit photo, a journal entry
    ./status     one-glance state: armed? agent? today's journal
    open night_playback/index.html     the multi-day review viewer
    view_today.command                 refresh + open the viewer
  The GUI app (SecurityRobotMac.app) is separate — same folder, its own arming.
EOF
read -n 1 -s -r -p "Press any key to close…"
