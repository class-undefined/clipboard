#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release
APP="$(pwd)/dist/Cliplet.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
BIN_DIR="$(swift build -c release --show-bin-path)"
cp "$BIN_DIR/Cliplet" "$APP/Contents/MacOS/Cliplet"
cp scripts/Info.plist "$APP/Contents/Info.plist"
cp Sources/Cliplet/Resources/Copy.aiff "$APP/Contents/Resources/Copy.aiff"
swift scripts/make-icon.swift "$APP/Contents/Resources"
SIGNING_DIR="${CLIPLET_SIGNING_DIR:-$HOME/Library/Application Support/Cliplet/Signing}"
if [[ -n "${CLIPLET_SIGNING_IDENTITY:-}" ]]; then
    SIGNING_IDENTITY="$CLIPLET_SIGNING_IDENTITY"
elif [[ -f "$SIGNING_DIR/identity.txt" ]]; then
    SIGNING_IDENTITY="$(cat "$SIGNING_DIR/identity.txt")"
else
    SIGNING_IDENTITY="-"
fi
if [[ "$SIGNING_IDENTITY" == "-" ]]; then
    echo "Warning: ad-hoc signing; rebuilt apps may require accessibility authorization again." >&2
    codesign --force --sign - "$APP"
else
    # An invalid/missing identity must fail, never silently fall back to ad-hoc.
    codesign --force --options runtime "--timestamp=${CLIPLET_SIGNING_TIMESTAMP:-none}" --sign "$SIGNING_IDENTITY" "$APP"
fi
codesign --verify --deep --strict "$APP"
echo "Built: $APP"
