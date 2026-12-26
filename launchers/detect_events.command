#!/bin/bash
# Double-clickable wrapper: macOS opens .command files in Terminal.
# Runs detect.sh (setup + intrusion/sound/gap analysis) and keeps the
# window open so the summary can be read.
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$SCRIPT_DIR"
[ "$(basename "$SCRIPT_DIR")" = "launchers" ] && ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$ROOT"
DETECT_CMD="./detect.sh"; [ -x ./analysis/detect.sh ] && DETECT_CMD="./analysis/detect.sh"
"$DETECT_CMD" "$@"
echo ""
echo "Done. Press Enter to close this window."
read
