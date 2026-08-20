#!/bin/bash
# Builds MeetingScribe.app. Run ./build.sh, then open build/MeetingScribe.app
set -euo pipefail
cd "$(dirname "$0")"

CONFIG="${1:-release}"
APP="build/MeetingScribe.app"

echo "==> swift build ($CONFIG)"
swift build -c "$CONFIG"
BIN="$(swift build -c "$CONFIG" --show-bin-path)/MeetingScribe"

echo "==> assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/MeetingScribe"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

# An ad-hoc signature is enough for local use, but it must be present or macOS
# will not hand out microphone and screen-recording permissions.
#
# Deliberately NOT --options runtime. The hardened runtime blocks microphone
# access unless the app carries com.apple.security.device.audio-input, so
# enabling it without entitlements gets the app denied before TCC even offers
# a prompt — the app never even appears in the Microphone list. Hardened
# runtime is only needed for notarization, which a local build does not do.
#
# The explicit designated requirement is what lets permission grants survive
# rebuilds. Without one, TCC falls back to the binary's cdhash as the app's
# identity, so every rebuild looks like a brand-new app: the toggles in System
# Settings stay on while TCC silently denies the new binary ("Failed to match
# existing code requirement" in tccd's log). With an identifier-based
# requirement, any build of this app satisfies the stored grant.
echo "==> codesign"
codesign --force --sign - --identifier se.gradientvibe.meetingscribe \
    -r='designated => identifier "se.gradientvibe.meetingscribe"' "$APP"

# Grants made before the designated requirement existed (or after signing
# changes) are keyed to a stale identity and silently deny. Resetting turns
# that confusing silent denial back into an ordinary permission prompt.
# 'All' is scoped to this bundle id and covers Microphone, ScreenCapture and
# AudioCapture — the system-audio service, which the old per-service list
# missed.
if [ "${RESET_TCC:-0}" = "1" ]; then
    echo "==> clearing permission grants (RESET_TCC=1)"
    tccutil reset All se.gradientvibe.meetingscribe >/dev/null 2>&1 || true
    echo "    macOS will ask for microphone and screen recording again on next record."
fi

echo "==> done: $APP"
