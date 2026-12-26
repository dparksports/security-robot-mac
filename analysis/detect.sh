#!/bin/bash
# One-command post-recording analysis.
#
# Sets up everything the detection tools need (FFmpeg, Python venv with
# numpy+pillow), then runs:
#   - detect_intrusion.py  → movement/presence/sound events → intrusion_report.html
#   - detect_gaps.py       → coverage gaps + timestamp-watermark checks → coverage_report.html
#   - session_player.py    → with --play: each recording run as one scrubbable video,
#                            plus the viewer page night_playback/index.html
#
# Usage:
#   ./detect.sh                    analyze everything found (both modes, both reports)
#   ./detect.sh latest             analyze only the newest security session (or timelapse)
#   ./detect.sh --gaps-only        coverage/watermark report only
#   ./detect.sh --no-gaps          intrusion report only
#   ./detect.sh --play             … and refresh the viewer (night_playback/index.html),
#                                    including the Mac app's armed sessions
#   ./detect.sh --play --open      flags after --play go to the player, not the detector
#   ./detect.sh --threshold 20 …   any other flags pass through to detect_intrusion.py
#
# Recordings live in recordings/<day>/ (the recorders file them there as they
# are written); sessions from the sound-triggered recorder live under security/.
# Files loose in this folder — from older sessions — are still found.

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$SCRIPT_DIR"
[ "$(basename "$SCRIPT_DIR")" = "analysis" ] && ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$ROOT"

GAPS_ONLY=0
NO_GAPS=0
PLAY=0
PLAY_ONLY=0                  # --play with no CLI recordings: skip the analyzers, still play
MODE="all"

# Leading special args, in any order; first non-special arg stops the scan
while [ $# -gt 0 ]; do
  case "$1" in
    --gaps-only) GAPS_ONLY=1; shift ;;
    --no-gaps)   NO_GAPS=1; shift ;;
    latest|all)  MODE="$1"; shift ;;
    *) break ;;
  esac
done

# The rest go to detect_intrusion.py — except that --play may appear among them,
# and everything after it belongs to session_player.py.
# (bash 3.2 with `set -u` refuses to expand an empty array, hence the `${x[@]+…}`.)
INTR_ARGS=()
PLAY_ARGS=()
while [ $# -gt 0 ]; do
  if [ "$1" = "--play" ]; then PLAY=1; shift; PLAY_ARGS=("$@"); break; fi
  INTR_ARGS+=("$1"); shift
done

PY=".venv/bin/python"

# ── 1. FFmpeg ─────────────────────────────────────────────────────────────
if [ ! -x ./ffmpeg ] && ! command -v ffmpeg >/dev/null 2>&1; then
  FFMPEG_ZIP="$ROOT/cli/ffmpeg-mac.zip"
  [ -f "$FFMPEG_ZIP" ] || FFMPEG_ZIP="$SCRIPT_DIR/ffmpeg-mac.zip"
  INSTALL_FFMPEG="$ROOT/cli/install_ffmpeg.sh"
  [ -x "$INSTALL_FFMPEG" ] || INSTALL_FFMPEG="$SCRIPT_DIR/install_ffmpeg.sh"
  if [ -f "$FFMPEG_ZIP" ] && [ -x "$INSTALL_FFMPEG" ]; then
    echo "--- FFmpeg not found — installing from the bundled zip ---"
    "$INSTALL_FFMPEG" || exit 1
  else
    echo "❌ ffmpeg not found and ffmpeg-mac.zip is missing."
    echo "   Install ffmpeg (e.g. 'brew install ffmpeg') and re-run."
    exit 1
  fi
fi

# ── 2. Python venv (first run only) ──────────────────────────────────────
if [ ! -x "$PY" ]; then
  echo "--- Creating Python venv with numpy + pillow (first run only) ---"
  python3 -m venv .venv || { echo "❌ venv creation failed."; exit 1; }
  "$PY" -m pip install --quiet --upgrade pip
  "$PY" -m pip install --quiet numpy pillow || { echo "❌ pip install failed."; exit 1; }
fi

# ── 3. Target selection ──────────────────────────────────────────────────
shopt -s nullglob
SESS=()
TL=()

# Newest file or folder by the timestamp in its name, across globs (recording
# names sort chronologically, so a plain string compare picks the latest)
newest_of() {
  local best="" bestbase="" candidate base
  for candidate in "$@"; do
    [ -e "$candidate" ] || continue
    base="${candidate%.mov}"; base="${base%/}"; base="${base##*/}"
    if [ -z "$best" ]; then best="$candidate"; bestbase="$base"
    elif [ "$base" \> "$bestbase" ]; then best="$candidate"; bestbase="$base"
    fi
  done
  printf '%s' "$best"
}

if [ "$MODE" = "latest" ]; then
  newest_session="$(newest_of security/*/security_* security_*/)"
  newest_tl="$(newest_of recordings/*/timelapse_*.mov timelapse_*.mov)"
  if [ -n "$newest_session" ]; then
    SESS=("$newest_session")
  elif [ -n "$newest_tl" ]; then
    TL=("$newest_tl")
  else
    echo "❌ No recordings found in this folder."
    exit 1
  fi
else
  for d in security/*/security_* security_*/; do SESS+=("${d%/}"); done
  for f in recordings/*/timelapse_*.mov timelapse_*.mov; do TL+=("$f"); done
  if [ ${#SESS[@]} -eq 0 ] && [ ${#TL[@]} -eq 0 ] && [ "$GAPS_ONLY" -eq 0 ]; then
    if [ "$PLAY" -eq 1 ]; then
      echo "ℹ️  No timelapse recordings or security sessions to analyze — the player will still show the app's armed sessions."
      PLAY_ONLY=1
    else
      echo "❌ No recordings found (recordings/<day>/ folders, security/ sessions, or loose)."
      echo "   Run from the recordings folder, or pass --sessions / --timelapse flags."
      exit 1
    fi
  fi
fi

# One flag, then all the names. Both tools take a list after --sessions /
# --timelapse, and repeating the flag replaces the list instead of adding to
# it — so one file per flag analyzed only the last one.
INTR=()
GAPS=()
if [ ${#SESS[@]} -gt 0 ]; then
  INTR+=(--sessions "${SESS[@]}")
  GAPS+=(--sessions "${SESS[@]}")
fi
if [ ${#TL[@]} -gt 0 ]; then
  INTR+=(--timelapse "${TL[@]}")
  GAPS+=(--timelapse "${TL[@]}")
fi
INTR+=(${INTR_ARGS[@]+"${INTR_ARGS[@]}"})

# ── 4. Run the tools ─────────────────────────────────────────────────────
if [ "$GAPS_ONLY" -eq 1 ]; then
  exec "$PY" "$SCRIPT_DIR/detect_gaps.py" "${GAPS[@]}"
fi

if [ "$PLAY_ONLY" -eq 0 ]; then
  "$PY" "$SCRIPT_DIR/detect_intrusion.py" "${INTR[@]}" || true

  if [ "$NO_GAPS" -eq 0 ]; then
    echo ""
    echo "======================================================================="
    "$PY" "$SCRIPT_DIR/detect_gaps.py" "${GAPS[@]}"
  fi
fi

# ── 5. Session player ────────────────────────────────────────────────────
if [ "$PLAY" -eq 1 ]; then
  echo ""
  echo "======================================================================="
  PLAY_FILES=("${TL[@]}")
  EVENTS="intrusion_report.json"
  # An explicit --timelapse list or --output on the command line applies here too
  taking=0
  previous=""
  for arg in ${INTR_ARGS[@]+"${INTR_ARGS[@]}"}; do
    case "$arg" in
      --timelapse) taking=1; PLAY_FILES=() ;;
      --*)         taking=0 ;;
      *)           if [ "$taking" -eq 1 ]; then PLAY_FILES+=("$arg"); fi ;;
    esac
    if [ "$previous" = "--output" ]; then EVENTS="${arg%.*}.json"; fi
    previous="$arg"
  done
  # The app's armed sessions (Application Support) play beside the timelapse runs;
  # --no-app-sessions passed after --play turns that off.
  skip_app=0
  for arg in ${PLAY_ARGS[@]+"${PLAY_ARGS[@]}"}; do
    [ "$arg" = "--no-app-sessions" ] && skip_app=1
  done
  APP_ROOT="$HOME/Library/Application Support/SecurityRobotMac/Recordings"
  if [ ${#PLAY_FILES[@]} -eq 0 ] && [ "$skip_app" -eq 0 ] && ! compgen -G "$APP_ROOT/session-*" >/dev/null; then
    echo "ℹ️  Nothing to play — no timelapse recordings here, and no armed app sessions yet."
  else
    "$PY" "$SCRIPT_DIR/session_player.py" ${PLAY_FILES[@]+"${PLAY_FILES[@]}"} --app-sessions --events "$EVENTS" \
      ${PLAY_ARGS[@]+"${PLAY_ARGS[@]}"}
  fi
fi
