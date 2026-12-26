#!/bin/bash
# Double-clickable: disarm (Touch ID) and keep the window open to read the result.
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$SCRIPT_DIR"
[ "$(basename "$SCRIPT_DIR")" = "launchers" ] && ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$ROOT"
DISARM_CMD="./disarm"; [ -x ./cli/disarm ] && DISARM_CMD="./cli/disarm"
"$DISARM_CMD"
echo ""
echo "Done. Press Enter to close this window."
read
