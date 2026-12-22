#!/bin/bash
# Double-clickable: bring the viewer up to date and open it.
#
# Runs detection, the coverage report and the per-run players (reusing videos
# that have not changed), then opens night_playback/index.html — the viewer —
# through the local server that makes video scrubbing work.
#
# If install_view_server.sh has installed the always-on server, this script
# notices it is already running and just opens the page.
cd "$(dirname "$0")"
./detect.sh --play
.venv/bin/python session_player.py --serve --open
echo ""
echo "The viewer is open in your browser. Keep this window open while you watch;"
echo "closing it stops the server (unless install_view_server.sh is installed)."
read
