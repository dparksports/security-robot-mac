#!/bin/bash
# Build the SecurityRobotMac GUI app without Xcode — same approach as the
# repo's CLI recorders (swiftc + embedded Info.plist), assembled into a
# proper .app bundle. With Xcode installed, opening SecurityRobotMac.xcodeproj
# builds the same sources normally.
#
# Usage:
#   ./build_app.sh            # build SecurityRobotMac/build/SecurityRobotMac.app
#   ./build_app.sh --check    # typecheck only (fast, used by ci.sh)

set -uo pipefail
cd "$(dirname "$0")"

SRC_DIR="SecurityRobotMac"
APP_NAME="SecurityRobotMac"
BUILD_DIR="build"
APP_DIR="$BUILD_DIR/$APP_NAME.app"

sources=$(find "$SRC_DIR" -name '*.swift' | sort)

if [ "${1:-}" = "--check" ]; then
    echo "swiftc -typecheck $APP_NAME"
    if ! swiftc -typecheck -target "$(uname -m)-apple-macos14.0" $sources; then
        echo "FAIL: $APP_NAME typecheck"
        exit 1
    fi
    exit 0
fi

mkdir -p "$APP_DIR/Contents/MacOS"
mkdir -p "$BUILD_DIR/logs"

echo "Compiling $APP_NAME.app ($(echo $sources | wc -w | tr -d ' ') sources)…"
if ! swiftc -O -target "$(uname -m)-apple-macos14.0" $sources \
        -o "$APP_DIR/Contents/MacOS/$APP_NAME" \
        -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker Info-Mac.plist \
        2> "$BUILD_DIR/logs/compile.log"; then
    echo "FAIL: compile errors (see $BUILD_DIR/logs/compile.log)"
    tail -30 "$BUILD_DIR/logs/compile.log"
    exit 1
fi

cp Info-Mac.plist "$APP_DIR/Contents/Info.plist"
printf 'APPL????' > "$APP_DIR/Contents/PkgInfo"

# App icon (regenerate with: swiftc make_icon.swift -o build/make_icon &&
# ./build/make_icon && iconutil -c icns build/AppIcon.iconset -o AppIcon.icns)
mkdir -p "$APP_DIR/Contents/Resources"
if [ -f AppIcon.icns ]; then
    cp AppIcon.icns "$APP_DIR/Contents/Resources/AppIcon.icns"
fi

# Bundle the menu-bar helper so drag-and-drop installs/upgrades it on first launch.
mkdir -p "$APP_DIR/Contents/Helpers"
if [ -f ../cli/src/menu_bar.swift ] && [ -f ../cli/Info-menu.plist ]; then
    echo "Compiling bundled SecurityRobotMenuBar helper…"
    if swiftc -O -target "$(uname -m)-apple-macos14.0" -emit-object ../cli/src/menu_bar.swift -o "$BUILD_DIR/.menubar.o" \
            2>> "$BUILD_DIR/logs/compile.log" \
       && clang "$BUILD_DIR/.menubar.o" -o "$APP_DIR/Contents/Helpers/SecurityRobotMenuBar" \
            -Wl,-sectcreate,__TEXT,__info_plist,../cli/Info-menu.plist \
            2>> "$BUILD_DIR/logs/compile.log"; then
        chmod +x "$APP_DIR/Contents/Helpers/SecurityRobotMenuBar"
    else
        echo "WARN: bundled SecurityRobotMenuBar failed to compile (see $BUILD_DIR/logs/compile.log)"
    fi
    rm -f "$BUILD_DIR/.menubar.o"
fi

# The linker's ad-hoc signature covers only the executable — Gatekeeper then
# reports a quarantined download as "damaged/incomplete" because the bundle
# has no resource seal. Re-sign the whole bundle ad-hoc now that Info.plist
# and PkgInfo are in place, and verify the seal.
if ! codesign --force --deep --sign - "$APP_DIR" 2>> "$BUILD_DIR/logs/compile.log"; then
    echo "FAIL: codesign (see $BUILD_DIR/logs/compile.log)"
    tail -10 "$BUILD_DIR/logs/compile.log"
    exit 1
fi
if ! codesign --verify --deep --strict "$APP_DIR"; then
    echo "FAIL: bundle signature verification"
    exit 1
fi

# Double-clickable installer for downloads: strips the quarantine flag that
# makes Gatekeeper reject unsigned apps, then opens the app.
cat > "$BUILD_DIR/Install Security Robot.command" <<'EOF'
#!/bin/bash
cd "$(dirname "$0")"
xattr -cr SecurityRobotMac.app
open SecurityRobotMac.app
EOF
chmod +x "$BUILD_DIR/Install Security Robot.command"

echo "Built: $APP_DIR"
echo "Zip (with installer): ditto/zip from $BUILD_DIR — see README install steps"
echo "Run:   open $APP_DIR   (grant Camera + Microphone access on first launch)"
