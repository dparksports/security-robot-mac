#!/bin/bash
# Double-clickable: arm the recording.
# With the armed agent installed this restarts it; without, it records in
# this window (closing the window stops the session — that is the deal).
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$SCRIPT_DIR"
[ "$(basename "$SCRIPT_DIR")" = "launchers" ] && ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$ROOT"
ARM_CMD="./arm"; [ -x ./cli/arm ] && ARM_CMD="./cli/arm"
RUN_TL="./run_timelapse.sh"; [ -x ./cli/run_timelapse.sh ] && RUN_TL="./cli/run_timelapse.sh"
LABEL="com.securityrobot.armed"
if launchctl print "gui/$(id -u)/$LABEL" >/dev/null 2>&1; then
  "$ARM_CMD"
  echo ""
  echo "Armed via the always-on agent. Press Enter to close this window."
  read
else
  echo "Armed agent not installed — recording in this window (Ctrl+C stops it)."
  echo "Install the agent with: ./cli/install_arm_agent.sh"
  echo ""
  "$RUN_TL"
fi
