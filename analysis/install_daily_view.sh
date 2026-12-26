#!/bin/bash
# Refresh the recording viewer automatically, once a day (a per-user LaunchAgent).
#
#   install_daily_view.sh               install: every day at 09:00, keep 14 days of players
#   install_daily_view.sh 08:30 30      … at 08:30, keeping 30 days of players
#   install_daily_view.sh --print       print the launchd plist instead of installing
#   install_daily_view.sh uninstall     remove the agent
#
# Runs ./detect.sh --play --retention <days>: detection, the coverage report,
# the per-run players and the viewer page (night_playback/index.html) refresh
# on their own. If the Mac is asleep at the appointed time, launchd runs the
# job on the next wake. Derived players older than the retention days are
# deleted to reclaim disk space — the timelapse recordings themselves are
# never touched. Install install_view_server.sh too, and the refreshed viewer
# is simply openable all day.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$SCRIPT_DIR"
[ "$(basename "$SCRIPT_DIR")" = "analysis" ] && ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$ROOT"
LABEL="com.securityrobot.dailyview"
ACTION="install"
TIME="${1:-09:00}"
DAYS="${2:-14}"
case "$TIME" in
  --print)   ACTION="print"; TIME="${2:-09:00}"; DAYS="${3:-14}" ;;
  uninstall) ACTION="uninstall" ;;
esac
HOUR="${TIME%%:*}"
MINUTE="${TIME##*:}"
case "$ACTION" in install|print)
  case "$HOUR" in ''|*[!0-9]*) echo "❌ time must be HH:MM (24 h), got \"$TIME\""; exit 1 ;; esac
  case "$MINUTE" in ''|*[!0-9]*) echo "❌ time must be HH:MM (24 h), got \"$TIME\""; exit 1 ;; esac
  if [ "$((10#$HOUR))" -gt 23 ] || [ "$((10#$MINUTE))" -gt 59 ]; then
    echo "❌ time must be HH:MM on a 24 h clock, got \"$TIME\""; exit 1
  fi
  case "$DAYS" in ''|*[!0-9]*) echo "❌ retention must be whole days, got \"$DAYS\""; exit 1 ;; esac
;; esac

PY="$ROOT/.venv/bin/python"
if [ ! -x "$PY" ]; then
  echo "❌ .venv not found — run ./detect.sh once first, then install again."
  exit 1
fi

PLIST="$HOME/Library/LaunchAgents/${LABEL}.plist"
LOG="$ROOT/night_playback/dailyview.log"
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
        <string>$SCRIPT_DIR/detect.sh</string>
        <string>--play</string>
        <string>--retention</string>
        <string>$DAYS</string>
    </array>
    <key>WorkingDirectory</key>
    <string>$ROOT</string>
    <key>StartCalendarInterval</key>
    <dict>
        <key>Hour</key>
        <integer>$((10#$HOUR))</integer>
        <key>Minute</key>
        <integer>$((10#$MINUTE))</integer>
    </dict>
    <key>ProcessType</key>
    <string>Background</string>
    <key>Nice</key>
    <integer>10</integer>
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
    echo "🗑  removed $LABEL — the daily refresh stops."
    echo "   Refresh by hand when you want it: open view_today.command"
    ;;
  install)
    mkdir -p "$HOME/Library/LaunchAgents"
    write_plist > "$PLIST"
    plutil -lint "$PLIST" >/dev/null
    launchctl bootout "gui/$GUI/$LABEL" 2>/dev/null || true
    launchctl bootstrap "gui/$GUI" "$PLIST" 2>/dev/null || launchctl load -w "$PLIST"
    echo "✅ installed $LABEL — every day at $TIME: ./detect.sh --play --retention $DAYS"
    echo "   Asleep at $TIME? It runs on the next wake. Log: night_playback/dailyview.log"
    echo "   Remove it with: $0 uninstall"
    ;;
esac
