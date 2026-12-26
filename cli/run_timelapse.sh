#!/bin/bash

# Keep the recording alive: compile, run, and restart the recorder whenever
# it exits — crash, kill, Ctrl+C, sleep teardown. Every exit is journaled
# (code + runtime) into recordings/<day>/events.jsonl so "why did it stop"
# never depends on stdout being alive.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$SCRIPT_DIR"
[ "$(basename "$SCRIPT_DIR")" = "cli" ] && [ -d "$SCRIPT_DIR/../cli/src" ] && ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$ROOT" || exit 1

# Name of your swift script
SWIFT_SCRIPT="$SCRIPT_DIR/src/timelapse.swift"
[ -f "$SWIFT_SCRIPT" ] || SWIFT_SCRIPT="$SCRIPT_DIR/timelapse.swift"
BINARY="timelapse"
INFO_PLIST="$SCRIPT_DIR/Info.plist"

# Any flags go to the recorder: ./run_timelapse.sh --rotation 1800  (a file
# every 30 minutes; default is hourly). --help lists the recorder's options.

# Stamp the build: revision (when this checkout is a git repo) + build time,
# written as version.txt next to the binary — the recorder reads it at
# runtime and journals it with every session_start / start_failed event, so
# any recording can be traced to the exact code that made it.
REV="$(git describe --always --dirty 2>/dev/null || echo unknown)"
printf 'rev:%s built:%s\n' "$REV" "$(date '+%Y-%m-%d %H:%M:%S')" > version.txt

# Compile in two steps: the macOS 27 linker rejects the old one-shot
# `swiftc -Xlinker -sectcreate` plist embedding (ld: unknown file type), so
# Help mode: print usage and exit WITHOUT entering the restart loop — the
# loop would otherwise relaunch the recorder forever after its exit(0)
# (found by the v2026.12.26.4 installer's compile check hanging).
case " $* " in
  *" --help "*|*" -h "*)
    swiftc -emit-object "$SWIFT_SCRIPT" -o "${BINARY}.o"
    clang "${BINARY}.o" -o "$BINARY" \
      -Wl,-sectcreate,__TEXT,__info_plist,"$INFO_PLIST"
    rm -f "${BINARY}.o"
    ./"$BINARY" --help
    exit 0
    ;;
esac

# emit the object with swiftc, then let clang link and embed the Info.plist
# (camera/mic permission prompts identify the recorder by it).
echo "[$(date '+%F %T')] --- Compiling $SWIFT_SCRIPT (build: rev ${REV%% *}) ---"
swiftc -emit-object "$SWIFT_SCRIPT" -o "${BINARY}.o"
if [ $? -ne 0 ]; then
    echo "Compilation failed. Exiting."
    exit 1
fi
clang "${BINARY}.o" -o "$BINARY" \
  -Wl,-sectcreate,__TEXT,__info_plist,"$INFO_PLIST"
LINK_STATUS=$?
rm -f "${BINARY}.o"
if [ $LINK_STATUS -ne 0 ]; then
    echo "Link failed. Exiting."
    exit 1
fi

# Keep the agent's stdout log from growing without bound: rolled copies stay
# alongside, so a year-old history never tempts anyone into deleting it.
if [ -f armed_session.log ] && [ "$(stat -f %z armed_session.log 2>/dev/null || echo 0)" -gt 10485760 ]; then
    mv -f armed_session.log "armed_session.log.$(date +%Y%m%d-%H%M%S)"
    echo "[$(date '+%F %T')] --- rotated armed_session.log (10 MB cap; old copy kept) ---"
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

# Append one event to the day's events.jsonl — the same journal the recorder
# writes. Shell-side events (child_exit) and recorder-side events (start /
# rotate / stop / snapshots) interleave into one timeline per day, independent
# of stdout.
journal_event() {
    local event="$1"; shift
    local day dir pairs="" kv k v
    day="$(date +%Y-%m-%d)"
    dir="$PWD/recordings/$day"
    mkdir -p "$dir"
    for kv in "$@"; do
        k="${kv%%:*}"
        v="${kv#*:}"
        pairs+=",\"${k//\"/\\\"}\":\"${v//\"/\\\"}\""
    done
    printf '{"ts":"%s","event":"%s"%s}\n' \
        "$(date '+%Y-%m-%dT%H:%M:%S%z')" "${event//\"/\\\"}" "$pairs" >> "$dir/events.jsonl"
}

# Block idle sleep while armed (covers the battery-profile 1-minute timer).
# NOTE: this does NOT block an explicit sleep — power button,  Sleep, lid
# close. Those are handled by the recorder's banner + push notification
# ("the cushion"). Keep the Mac on AC for a true all-day session.
if command -v caffeinate >/dev/null 2>&1; then
    WRAP="caffeinate -is"
else
    WRAP=""
fi

echo "[$(date '+%F %T')] Starting time-lapse recording loop. Press [Ctrl+C] to exit the loop completely."
echo "--- Session log: $LOG ---"

while true; do
    echo "[$(date '+%F %T')] --- Launching $BINARY ---"
    STARTED=$SECONDS

    if [ -n "$WRAP" ]; then
        $WRAP ./"$BINARY" "$@" 2>&1 | tee -a "$LOG"
        STATUS=${PIPESTATUS[0]}
    else
        ./"$BINARY" "$@" 2>&1 | tee -a "$LOG"
        STATUS=${PIPESTATUS[0]}
    fi

    # The exit code is the recorder's (caffeinate propagates it); 143 =
    # SIGTERM, 137 = SIGKILL, 0 = clean stop. Journaled so a restart loop
    # running unattended still leaves the answer behind.
    RAN_FOR=$((SECONDS - STARTED))
    echo "[$(date '+%F %T')] --- Recorder exited code=$STATUS after ${RAN_FOR}s; restarting in 3 seconds... ---"
    journal_event child_exit "code:$STATUS" "uptime_s:$RAN_FOR"

    # Wait for 3 seconds before the next iteration
    sleep 3
done
