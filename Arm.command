#!/bin/bash
# Double-clickable: arm the recording.
# With the armed agent installed this restarts it; without, it records in
# this window (closing the window stops the session — that is the deal).
cd "$(dirname "$0")"
LABEL="com.securityrobot.armed"
if launchctl print "gui/$(id -u)/$LABEL" >/dev/null 2>&1; then
  ./arm
  echo ""
  echo "Armed via the always-on agent. Press Enter to close this window."
  read
else
  echo "Armed agent not installed — recording in this window (Ctrl+C stops it)."
  echo "Install the agent with: ./install_arm_agent.sh"
  echo ""
  ./run_timelapse.sh
fi
