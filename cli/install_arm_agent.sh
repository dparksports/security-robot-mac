#!/bin/bash
# Keep the armed session running, whatever happens (a per-user LaunchAgent).
#
#   install_arm_agent.sh              install and start recording now
#   install_arm_agent.sh disarm       stop recording (agent stays installed)
#   install_arm_agent.sh arm          start recording again
#   install_arm_agent.sh --print      print the launchd plist instead of installing
#   install_arm_agent.sh uninstall    remove the agent entirely
#
# launchd relaunches the session whenever it dies — crash, kill -9, Ctrl+C,
# closed Terminal, logout — and starts it again at every login. Stopping is
# therefore deliberate: ./disarm (Touch ID) or this script's disarm.
# The recorder itself still handles sleep: camera stops, footage finalizes,
# and it resumes on wake.
#
# Camera note: the recorder carries its own bundle identity, so its existing
# camera grant applies from launchd. The install verifies frames actually
# flow and tells you if the Mac refuses (then the GUI app — a real .app —
# is the always-armed fallback).
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$SCRIPT_DIR"
[ "$(basename "$SCRIPT_DIR")" = "cli" ] && [ -d "$SCRIPT_DIR/../cli/src" ] && ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$ROOT"
case "$ROOT" in
  "$HOME/Downloads"/*|"$HOME/Downloads"|"$HOME/Desktop"/*|"$HOME/Desktop"|"$HOME/Documents"/*|"$HOME/Documents")
    echo "⚠️  Warning: $ROOT is inside a macOS-protected folder (Downloads/Desktop/Documents)."
    echo "   Background launchd agents may be blocked by macOS; move this folder to ~/Applications/SecurityRobot/ if arming fails."
    ;;
esac
LABEL="com.securityrobot.armed"
ACTION="install"

# One line per install/arm/disarm/uninstall into ~/.securityrobot/audit.log.
# This script's disarm path stops recording with NO Touch ID photo, so this
# line is the only human-side record that it happened (2026-12-22 17:14).
audit() {
  mkdir -p "$HOME/.securityrobot"
  printf '{"ts":"%s","cmd":"install_arm_agent %s","user":"%s","result":"%s"}\n' \
    "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$ACTION" "$(id -un)" "$1" >> "$HOME/.securityrobot/audit.log"
}

case "${1:-}" in
  "")        ;;
  --print)   ACTION="print" ;;
  disarm)    ACTION="disarm" ;;
  arm)       ACTION="arm" ;;
  uninstall) ACTION="uninstall" ;;
  menubar)   ACTION="menubar" ;;
  all)       ACTION="all" ;;
  *) echo "usage: $0 [--print|disarm|arm|uninstall|menubar|all]"; exit 1 ;;
esac

PY="$ROOT/.venv/bin/python"
PLIST="$HOME/Library/LaunchAgents/${LABEL}.plist"
LOG="$ROOT/armed_session.log"
mkdir -p "$ROOT/night_playback"

write_plist() {
  cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>$LABEL</string>
    <key>ProgramArguments</key>
    <array>
        <string>$SCRIPT_DIR/run_timelapse.sh</string>
    </array>
    <key>WorkingDirectory</key>
    <string>$ROOT</string>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>ThrottleInterval</key>
    <integer>10</integer>
    <key>ProcessType</key>
    <string>Adaptive</string>
    <key>StandardOutPath</key>
    <string>$LOG</string>
    <key>StandardErrorPath</key>
    <string>$LOG</string>
</dict>
</plist>
EOF
}

GUI="$(id -u)"
load() {
  launchctl bootout "gui/$GUI/$LABEL" 2>/dev/null || true
  launchctl bootstrap "gui/$GUI" "$PLIST" 2>/dev/null || launchctl load -w "$PLIST"
}
unload() {
  launchctl bootout "gui/$GUI/$LABEL" 2>/dev/null || launchctl unload "$PLIST" 2>/dev/null || true
}

case "$ACTION" in
  print)
    write_plist
    ;;
  uninstall)
    unload
    rm -f "$PLIST"
    launchctl bootout "gui/$(id -u)/com.securityrobot.menubar" 2>/dev/null || true
    rm -f "$HOME/Library/LaunchAgents/com.securityrobot.menubar.plist" \
          "$HOME/Applications/SecurityRobotMenuBar"
    echo "🗑  removed $LABEL — no auto-arm; recording is started by hand: ./run_timelapse.sh"
    audit "uninstalled"
    ;;
  all)
    # ONE background app: install the supervisor and retire the three
    # LaunchAgents it replaces (armed recorder, daily view job, view server).
    MENU_SRC="$SCRIPT_DIR/src/menu_bar.swift"
    [ -f "$MENU_SRC" ] || MENU_SRC="$SCRIPT_DIR/menu_bar.swift"
    swiftc -emit-object "$MENU_SRC" -o "${ROOT}/.mb.o"
    clang "${ROOT}/.mb.o" -o "${ROOT}/SecurityRobotMenuBar" \
      -Wl,-sectcreate,__TEXT,__info_plist,"${SCRIPT_DIR}/Info-menu.plist"
    rm -f "${ROOT}/.mb.o"
    [ -x "${ROOT}/SecurityRobotMenuBar" ] || { echo "❌ supervisor build failed — legacy agents left in place"; exit 1; }
    mkdir -p "$HOME/Applications"
    cp -f "${ROOT}/SecurityRobotMenuBar" "$HOME/Applications/SecurityRobotMenuBar"
    MP="$HOME/Library/LaunchAgents/com.securityrobot.menubar.plist"
    cat > "$MP" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>com.securityrobot.menubar</string>
    <key>ProgramArguments</key><array>
        <string>$HOME/Applications/SecurityRobotMenuBar</string>
    </array>
    <key>WorkingDirectory</key>
    <string>$ROOT</string>
    <key>EnvironmentVariables</key>
    <dict>
        <key>SECURITY_ROBOT_ROOT</key>
        <string>$ROOT</string>
    </dict>
    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key><true/>
</dict>
</plist>
EOF
    plutil -lint "$MP" >/dev/null
    # Migration: carry the current armed state into the state file BEFORE the
    # legacy agents are retired, so the supervisor resumes exactly where the
    # launchd agents left off.
    mkdir -p "$HOME/.securityrobot"
    if pgrep -x timelapse >/dev/null 2>&1; then
      printf 'armed %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" > "$HOME/.securityrobot/armed"
    else
      printf 'disarmed %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" > "$HOME/.securityrobot/armed"
    fi
    launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
    launchctl bootout "gui/$(id -u)/com.securityrobot.dailyview" 2>/dev/null || true
    launchctl bootout "gui/$(id -u)/com.securityrobot.viewserver" 2>/dev/null || true
    rm -f "$HOME/Library/LaunchAgents/com.securityrobot.armed.plist" \
          "$HOME/Library/LaunchAgents/com.securityrobot.dailyview.plist" \
          "$HOME/Library/LaunchAgents/com.securityrobot.viewserver.plist"
    launchctl bootout "gui/$(id -u)/com.securityrobot.menubar" 2>/dev/null || true
    sleep 1
    launchctl bootstrap "gui/$(id -u)" "$MP"
    echo "🟢🔴 SecurityRobotMenuBar installed as the single supervisor:"
    echo "   recording · viewer · daily build · arming grace — all behind one menu icon."
    echo "   Retired: com.securityrobot.armed · com.securityrobot.dailyview · com.securityrobot.viewserver."
    echo "   Re-arm later anytime: ./arm (the supervisor picks it up)."
    audit "supervisor installed (all agents folded)"
    ;;
  menubar)
    # The 🟢/🔴 menu-bar toggle: a remote control that shells out to ./arm and
    # ./disarm, so Touch ID, audit photos and journaling keep one implementation.
    MENU_SRC="$SCRIPT_DIR/src/menu_bar.swift"
    [ -f "$MENU_SRC" ] || MENU_SRC="$SCRIPT_DIR/menu_bar.swift"
    swiftc -emit-object "$MENU_SRC" -o "${ROOT}/.menubar.o"
    clang "${ROOT}/.menubar.o" -o "${ROOT}/SecurityRobotMenuBar" \
      -Wl,-sectcreate,__TEXT,__info_plist,"${SCRIPT_DIR}/Info-menu.plist"
    rm -f "${ROOT}/.menubar.o"
    mkdir -p "$HOME/Applications"
    cp -f "${ROOT}/SecurityRobotMenuBar" "$HOME/Applications/SecurityRobotMenuBar"
    MP="$HOME/Library/LaunchAgents/com.securityrobot.menubar.plist"
    cat > "$MP" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>com.securityrobot.menubar</string>
    <key>ProgramArguments</key><array>
        <string>$HOME/Applications/SecurityRobotMenuBar</string>
    </array>
    <key>WorkingDirectory</key>
    <string>$ROOT</string>
    <key>EnvironmentVariables</key>
    <dict>
        <key>SECURITY_ROBOT_ROOT</key>
        <string>$ROOT</string>
    </dict>
    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key><true/>
</dict>
</plist>
EOF
    plutil -lint "$MP" >/dev/null
    launchctl bootout "gui/$(id -u)/com.securityrobot.menubar" 2>/dev/null || true
    sleep 1
    launchctl bootstrap "gui/$(id -u)" "$MP"
    echo "🟢🔴 menu-bar toggle installed — look for it at the right end of the top menu bar."
    audit "menubar installed"
    ;;
  disarm)
    unload
    sleep 2
    pkill -TERM -x timelapse 2>/dev/null || true
    echo "🔒 Disarmed — recording stopped (file finalized)."
    echo "   Re-arm with: $0 arm   · the agent stays installed for the next login."
    audit "disarmed method=unload (no Touch ID photo on this path)"
    PLAYER_PY="$ROOT/analysis/session_player.py"
    [ -f "$PLAYER_PY" ] || PLAYER_PY="$ROOT/session_player.py"
    if [ -x "$ROOT/.venv/bin/python" ] && ! pgrep -f "session_player.py" >/dev/null 2>&1; then
      nohup "$ROOT/.venv/bin/python" "$PLAYER_PY" --days 2 >/dev/null 2>&1 &
    fi
    ;;
  arm)
    [ -f "$PLIST" ] || { echo "❌ not installed — run: $0"; exit 1; }
    load
    launchctl kickstart -k "gui/$GUI/$LABEL" 2>/dev/null || true
    echo "🟢 Armed — recording restarted."
    audit "armed method=kickstart (SIGKILLs the running recorder — new segment starts)"
    ;;
  install)
    [ -x "$ROOT/.venv/bin/python" ] || { echo "❌ .venv not found — run ./detect.sh once first."; exit 1; }
    mkdir -p "$HOME/Library/LaunchAgents"
    write_plist > "$PLIST"
    plutil -lint "$PLIST" >/dev/null
    unload
    load
    echo "✅ installed $LABEL — the armed session now survives kills, closed windows, logouts and reboots."
    echo "--- checking the camera flows from launchd (6 s)…"
    sleep 6
    if grep -q "Camera access denied" "$LOG" 2>/dev/null; then
      echo "⚠️  the camera was DENIED from the agent — see armed_session.log."
      echo "    Fallback: the GUI app (a real .app) holds its own camera grant: open SecurityRobotMac/build/SecurityRobotMac.app"
      audit "installed camera-denied"
    elif grep -q "Time-lapse started" "$LOG" 2>/dev/null; then
      echo "🎥 verified: frames are flowing. Disarm with Touch ID: ./disarm   · re-arm: $0 arm"
      echo "    Log: armed_session.log · recordings land in recordings/<day>/"
      audit "installed verified"
      read -p "also install the menu-bar toggle (🟢/🔴 in the top menu bar)? [y/N] " mb
      [ "${mb:-N}" = "y" ] || [ "${mb:-N}" = "Y" ] && "$0" menubar
    else
      audit "installed unverified (still starting)"
      echo "ℹ️  still starting — check armed_session.log in a moment for 'Time-lapse started'."
    fi
    echo "    Remove it with: $0 uninstall"
    ;;
esac
