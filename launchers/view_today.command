#!/bin/bash
# Double-clickable: bring the viewer up to date and open it.
#
# Runs detection, the coverage report and the per-run players (reusing videos
# that have not changed), then opens night_playback/index.html — the viewer —
# through the local server that makes video scrubbing work.
#
# If install_view_server.sh has installed the always-on server, this script
# notices it is already running and just opens the page.
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$SCRIPT_DIR"
[ "$(basename "$SCRIPT_DIR")" = "launchers" ] && ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$ROOT"
DETECT_CMD="./detect.sh"; [ -x ./analysis/detect.sh ] && DETECT_CMD="./analysis/detect.sh"
PLAYER_PY="session_player.py"; [ -f ./analysis/session_player.py ] && PLAYER_PY="analysis/session_player.py"
"$DETECT_CMD" --play
.venv/bin/python "$PLAYER_PY" --serve --open
echo ""
echo "The viewer is open in your browser. Keep this window open while you watch;"
echo "closing it stops the server (unless install_view_server.sh is installed)."
read
