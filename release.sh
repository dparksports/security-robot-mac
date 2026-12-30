#!/bin/bash
# One-command release: stamp the CalVer version (today's date), gate on
# local CI, commit, tag, push, and publish the GitHub release.
#
#   ./release.sh "what this release does" [path/to/notes.md]
#
# Versioning (CalVer): the version string, git tag, and release title are
# all the release date — 2026.12.17. A second release the same day appends
# .N (2026.12.17.2, .3, …). See README.md "Releases & versioning".
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

DESC="${1:-}"
if [ -z "$DESC" ]; then
    echo "usage: ./release.sh "short title" [notes.md]" >&2
    exit 1
fi
# The release TITLE is a few words — it names the page, the tag, and the
# commit subject. Long explanations belong in a notes file: it becomes the
# release body and the commit message body, not the title.
if [ ${#DESC} -gt 72 ] || [[ "$DESC" == *". "* ]] || [[ "$DESC" == *"; "* ]]; then
    cat >&2 <<'EOF'
❌ keep the release title short — a few words, no sentences:

     ./release.sh "Menu-bar arm/disarm toggle" release-notes.md

Put the detail in a markdown notes file; it becomes the release body and the
commit message body.
EOF
    exit 1
fi
NOTES_FILE="${2:-}"

# Pick the date, uniquifying same-day re-releases against existing tags.
VERSION="$(date +%Y.%m.%d)"
TAG="v${VERSION}"
while git rev-parse -q --verify "refs/tags/${TAG}" >/dev/null 2>&1; do
    n=2
    while git rev-parse -q --verify "refs/tags/${TAG}.${n}" >/dev/null 2>&1; do n=$((n+1)); done
    VERSION="${VERSION}.${n}"
    TAG="v${VERSION}"
done
echo "--- Version: ${VERSION} (tag ${TAG}) ---"

# 1. Stamp the date into the app version fields (Mac GUI app).
sed -i '' "/CFBundleShortVersionString/{N;s|<string>[0-9.]*</string>|<string>${VERSION}</string>|;}" \
    SecurityRobotMac/Info-Mac.plist
sed -i '' "/CFBundleVersion/{N;s|<string>[0-9.]*</string>|<string>${VERSION}</string>|;}" \
    SecurityRobotMac/Info-Mac.plist
sed -i '' "/CFBundleShortVersionString/{N;s|<string>[0-9.]*</string>|<string>${VERSION}</string>|;}" \
    cli/Info-menu.plist
sed -i '' "s/MARKETING_VERSION = [0-9.]*;/MARKETING_VERSION = ${VERSION};/g" \
    SecurityRobotMac/SecurityRobotMac.xcodeproj/project.pbxproj

# 2. Local CI is the gate — nothing releases red.
./ci.sh

# 3. Commit pending work (implementation + the version stamp) if any.
git add -A
if ! git diff --cached --quiet; then
    if [ -n "$NOTES_FILE" ] && [ -f "$NOTES_FILE" ]; then
        git commit -m "Release ${VERSION}: ${DESC}" -m "$(cat "$NOTES_FILE")"
    else
        git commit -m "Release ${VERSION}: ${DESC}"
    fi
fi

# 4. Push, integrating remote work first if someone else moved main.
git pull --rebase origin main
git push origin main

# 5. Tag + push the tag.
git tag -a "${TAG}" -m "${VERSION} — ${DESC}"
git push origin "${TAG}"

# 6. Build the downloadable artifacts: ad-hoc-signed .app + installer,
# zipped and checksummed (SHA256SUMS.txt feeds the README verify step).
STAGE="$(mktemp -d)/robot-mac-gui-${TAG}"
mkdir -p "${STAGE}/cli"
ASSET_ARGS=""
if ./SecurityRobotMac/build_app.sh; then
    cp -R SecurityRobotMac/build/SecurityRobotMac.app "${STAGE}/"
    cp "SecurityRobotMac/build/Install Security Robot.command" "${STAGE}/"
    # The Terminal toolkit rides in the same zip: ./arm · ./disarm · ./status
    # and the review suite — the GUI door and the CLI door from one download.
    CLI_FILES=(
        cli/arm cli/disarm cli/status
        cli/install_arm_agent.sh cli/install_ffmpeg.sh
        cli/run_timelapse.sh cli/run_security.sh
        cli/src/timelapse.swift cli/src/timelapse_security.swift
        cli/src/security_auth.swift cli/src/menu_bar.swift
        cli/Info.plist cli/Info-menu.plist
        launchers/Arm.command launchers/Disarm.command launchers/view_today.command
        analysis/detect.sh analysis/install_view_server.sh analysis/install_daily_view.sh
        analysis/session_player.py analysis/detect_intrusion.py analysis/detect_gaps.py
        analysis/detect_roi.py analysis/scene_scan.py analysis/gen_player.py
        analysis/summarize_coverage.py analysis/update_calendar.py
        ci.sh
    )
    for f in "${CLI_FILES[@]}"; do cp "$f" "${STAGE}/cli/" 2>/dev/null || echo "WARN: cli file missing: $f"; done
    cp -R templates "${STAGE}/cli/templates" 2>/dev/null || true
    cp "launchers/Install CLI.command" "${STAGE}/" 2>/dev/null || echo "WARN: Install CLI.command missing"
    # Scripts must carry their exec bit into the zip — a 644 .command gives
    # downloaders "permission denied" (the v2026.12.26.2 packaging bug).
    chmod +x "${STAGE}/cli/"* "${STAGE}/Install CLI.command" 2>/dev/null
    for f in "Install CLI.command" cli/arm cli/disarm cli/status; do
        [ -e "${STAGE}/${f}" ] && [ -x "${STAGE}/${f}" ] || { echo "FAIL: staged ${f} is not executable — aborting packaging"; exit 1; }
    done
    (cd "${STAGE}" \
        && zip -qry "robot-mac-gui-${TAG}-macos-arm64.zip" SecurityRobotMac.app "Install Security Robot.command" "Install CLI.command" cli \
        && shasum -a 256 "robot-mac-gui-${TAG}-macos-arm64.zip" > SHA256SUMS.txt)
    ASSET_ARGS="${STAGE}/robot-mac-gui-${TAG}-macos-arm64.zip ${STAGE}/SHA256SUMS.txt"
    echo "--- Artifacts: ${ASSET_ARGS} ---"
else
    echo "WARN: app build failed — publishing release without artifacts"
fi

# 7. Publish the GitHub release with the artifacts attached.
if command -v gh >/dev/null 2>&1; then
    if [ -n "${NOTES_FILE}" ] && [ -f "${NOTES_FILE}" ]; then
        # shellcheck disable=SC2086
        gh release create "${TAG}" --title "${VERSION} — ${DESC}" --notes-file "${NOTES_FILE}" ${ASSET_ARGS}
    else
        # shellcheck disable=SC2086
        gh release create "${TAG}" --title "${VERSION} — ${DESC}" --notes "${DESC}" ${ASSET_ARGS}
    fi
else
    echo "gh not found — tag ${TAG} pushed; publish release + artifacts manually:"
    echo "  upload: ${ASSET_ARGS}"
fi

echo "--- Released ${VERSION} ---"
