#!/bin/bash
# Keep the recording viewer's local server running (a per-user LaunchAgent).
#
#   install_view_server.sh             install and start (port 8766)
#   install_view_server.sh 8800        … on another port
#   install_view_server.sh --print     print the launchd plist instead of installing
#   install_view_server.sh uninstall   remove the agent and stop the server
#
# The server serves night_playback/ at http://127.0.0.1:8766/ — loopback only,
# nothing leaves this Mac. Port 8765 is left to the tesla_tools dossier server. With it running, night_playback/index.html and the
# per-run players work whenever you open them, no Terminal involved. It starts
# at login and is restarted if it ever exits.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$SCRIPT_DIR"
[ "$(basename "$SCRIPT_DIR")" = "analysis" ] && ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$ROOT"
LABEL="com.securityrobot.viewserver"
PORT="8766"
ACTION="install"
for arg in "$@"; do
  case "$arg" in
    --print)    ACTION="print" ;;
    uninstall)  ACTION="uninstall" ;;
    *)          PORT="$arg" ;;
  esac
done
case "$PORT" in
  ''|*[!0-9]*) echo "❌ port must be a number, 1–65535 (got \"$PORT\") — a stray pasted argument is the usual cause"; exit 1 ;;
esac
if [ "$((10#$PORT))" -lt 1 ] || [ "$((10#$PORT))" -gt 65535 ]; then
  echo "❌ port must be 1–65535 (got \"$PORT\")"; exit 1
fi

PY="$ROOT/.venv/bin/python"
if [ ! -x "$PY" ]; then
  echo "❌ .venv not found — run ./detect.sh once first, then install again."
  exit 1
fi

PLIST="$HOME/Library/LaunchAgents/${LABEL}.plist"
LOG="$ROOT/night_playback/viewserver.log"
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
        <string>$PY</string>
        <string>$SCRIPT_DIR/session_player.py</string>
        <string>--serve</string>
        <string>$PORT</string>
    </array>
    <key>WorkingDirectory</key>
    <string>$ROOT</string>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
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
case "$ACTION" in
  print)
    write_plist
    ;;
  uninstall)
    launchctl bootout "gui/$GUI/$LABEL" 2>/dev/null || launchctl unload "$PLIST" 2>/dev/null || true
    rm -f "$PLIST"
    echo "🗑  removed $LABEL — the viewer server stops."
    echo "   Start it by hand when you want it: .venv/bin/python session_player.py --serve"
    ;;
  install)
    mkdir -p "$HOME/Library/LaunchAgents"
    write_plist > "$PLIST"
    plutil -lint "$PLIST" >/dev/null
    launchctl bootout "gui/$GUI/$LABEL" 2>/dev/null || true
    launchctl bootstrap "gui/$GUI" "$PLIST" 2>/dev/null || launchctl load -w "$PLIST"
    echo "✅ installed $LABEL — night_playback/ is served at http://127.0.0.1:$PORT/"
    echo "   It starts now and at every login. Log: night_playback/viewserver.log"
    echo "   Remove it with: $0 uninstall"
    ;;
esac
