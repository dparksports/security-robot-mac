#!/bin/bash

# Name of your swift script
SWIFT_SCRIPT="timelapse.swift"
BINARY="timelapse"
INFO_PLIST="Info.plist"

# Any flags go to the recorder: ./run_timelapse.sh --rotation 1800  (a file
# every 30 minutes; default is hourly). --help lists the recorder's options.

# Compile with embedded Info.plist for proper camera/mic permission prompts
echo "--- Compiling $SWIFT_SCRIPT ---"
swiftc "$SWIFT_SCRIPT" -o "$BINARY" \
  -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "$INFO_PLIST"

if [ $? -ne 0 ]; then
    echo "Compilation failed. Exiting."
    exit 1
fi

# Persist everything the recorder prints (incl. the sleep/wake interruption
# markers) so every session leaves an audit trail next to the recordings.
LOG="timelapse_session_$(date +%Y-%m-%d).log"

# Forward launcher signals to the recorder so it can finalize its MOV (write
# the moov atom) instead of dying mid-write. Terminal close (SIGHUP) reaches
# the recorder's own handler directly (whole process group); this trap makes
# the launcher exit too instead of relaunching into a dead terminal. One
# Ctrl+C now exits the loop completely, matching the recorder's banner.
stop_child() { pkill -TERM -x "$BINARY" 2>/dev/null || true; }
trap stop_child EXIT
trap 'stop_child; exit 0' INT TERM HUP

# Block idle sleep while armed (covers the battery-profile 1-minute timer).
# NOTE: this does NOT block an explicit sleep — power button,  Sleep, lid
# close. Those are handled by the recorder's banner + push notification
# ("the cushion"). Keep the Mac on AC for a true all-day session.
if command -v caffeinate >/dev/null 2>&1; then
    WRAP="caffeinate -is"
else
    WRAP=""
fi

echo "Starting time-lapse recording loop. Press [Ctrl+C] to exit the loop completely."
echo "--- Session log: $LOG ---"

while true; do
    echo "--- Launching $BINARY ---"

    if [ -n "$WRAP" ]; then
        $WRAP ./"$BINARY" "$@" 2>&1 | tee -a "$LOG"
    else
        ./"$BINARY" "$@" 2>&1 | tee -a "$LOG"
    fi

    # Wait for 3 seconds before the next iteration
    echo "--- Script terminated. Restarting in 3 seconds... ---"
    sleep 3
done
