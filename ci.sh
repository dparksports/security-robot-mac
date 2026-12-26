#!/bin/bash
# Local CI — the gate for commit/push/release. Run: ./ci.sh
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

fail=0
run() {
  local name="$1"; shift
  printf '=== %s ... ' "$name"
  local log; log="$(mktemp)"
  if "$@" >"$log" 2>&1; then
    echo "PASS"
  else
    echo "FAIL"; cat "$log"; fail=1
  fi
  rm -f "$log"
}

echo "--- Local CI ---"

# Swift: real build of the timelapse recorder (same two-step flags as
# run_timelapse.sh — the macOS 27 linker rejects the old one-shot
# -Xlinker -sectcreate plist embedding).
run "build timelapse" bash -c '
  set -e
  swiftc -emit-object cli/src/timelapse.swift -o timelapse.o
  clang timelapse.o -o timelapse \
    -Wl,-sectcreate,__TEXT,__info_plist,'"$(pwd)"'/cli/Info.plist
  rm -f timelapse.o
  otool -s __TEXT __info_plist timelapse | grep -q "Contents of"
'
run "typecheck timelapse_security" swiftc -typecheck cli/src/timelapse_security.swift
run "typecheck clock" swiftc -typecheck cli/src/clock.swift
run "build stamp_templates" swiftc cli/src/stamp_templates.swift -o stamp_templates
run "build security_auth" swiftc cli/src/security_auth.swift -o security_auth
# Menu-bar toggle: two-step build (the macOS 27 linker rejects one-shot -sectcreate)
run "build menu bar toggle" bash -c '
  set -e
  swiftc -emit-object cli/src/menu_bar.swift -o .menubar.o
  clang .menubar.o -o SecurityRobotMenuBar \
    -Wl,-sectcreate,__TEXT,__info_plist,'"$(pwd)"'/cli/Info-menu.plist
  rm -f .menubar.o
'

# Mac GUI app: typecheck via the swiftc path (works with command line tools);
# full .app assembly is SecurityRobotMac/build_app.sh.
run "typecheck mac gui app" ./SecurityRobotMac/build_app.sh --check

# iPad + Mac app Xcode builds (no signing needed).
# The command-line-tools xcodebuild stub exists on PATH but exits non-zero,
# so probe that it actually runs before attempting the builds.
if command -v xcodebuild >/dev/null 2>&1 && xcodebuild -version >/dev/null 2>&1; then
  run "build ipad app" xcodebuild \
    -project SecurityRobotiPad/SecurityRobotiPad.xcodeproj \
    -scheme SecurityRobotiPad \
    -configuration Debug \
    -destination 'generic/platform=iOS Simulator' \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
    -derivedDataPath SecurityRobotiPad/build/DerivedData \
    -quiet
  run "build mac gui app" xcodebuild \
    -project SecurityRobotMac/SecurityRobotMac.xcodeproj \
    -scheme SecurityRobotMac \
    -configuration Debug \
    -destination 'generic/platform=macOS' \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
    -derivedDataPath SecurityRobotMac/build/DerivedData \
    -quiet
else
  echo "=== build ipad app ... SKIP (no xcodebuild)"
  echo "=== build mac gui app ... SKIP (no xcodebuild)"
fi

# Info.plist
run "lint Info.plist" plutil -lint cli/Info.plist
run "lint Info-menu.plist" plutil -lint cli/Info-menu.plist
run "lint mac app plist" plutil -lint SecurityRobotMac/Info-Mac.plist

# Shell scripts: syntax only
for f in *.sh cli/*.sh analysis/*.sh; do [ -e "$f" ] && run "bash -n $f" bash -n "$f"; done
for f in launchers/*.command; do [ -e "$f" ] && run "bash -n $f" bash -n "$f"; done
for f in cli/arm cli/disarm cli/status; do [ -e "$f" ] && run "bash -n $f" bash -n "$f"; done
run "bash -n build_app.sh" bash -n SecurityRobotMac/build_app.sh

# Python: compile without executing
for f in analysis/*.py; do run "py_compile $f" python3 -I -m py_compile "$f"; done

# Detection tools: import cleanly, and the frame analyzer's synthetic self-test
# (both need the venv's numpy; a fresh clone without one reports SKIP)
PY=".venv/bin/python"
if [ -x "$PY" ] && "$PY" -c "import numpy" >/dev/null 2>&1; then
  run "import detection tools" env PYTHONPATH=analysis "$PY" -c "import detect_intrusion, detect_gaps, scene_scan, session_player, detect_roi"
  run "scene_scan selftest" "$PY" analysis/scene_scan.py --selftest
  run "detect_roi door-state selftest" "$PY" analysis/detect_roi.py --selftest
else
  echo "=== import detection tools ... SKIP (no .venv with numpy)"
  echo "=== scene_scan selftest ... SKIP (no .venv with numpy)"
fi

rm -rf __pycache__ analysis/__pycache__

if [ "$fail" -eq 0 ]; then
  echo "--- ALL CHECKS PASSED ---"
else
  echo "--- CI FAILED ---"
fi
exit "$fail"
