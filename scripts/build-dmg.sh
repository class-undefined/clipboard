#!/bin/bash
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
INFO_PLIST="$PROJECT_DIR/scripts/Info.plist"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$INFO_PLIST")"
ARCH="$(uname -m)"
DEFAULT_DMG="$PROJECT_DIR/dist/Cliplet-$VERSION-$ARCH.dmg"
DMG_PATH="${1:-$DEFAULT_DMG}"

if [[ "$DMG_PATH" != /* ]]; then
    DMG_PATH="$PROJECT_DIR/$DMG_PATH"
fi

case "$DMG_PATH" in
    *.dmg) ;;
    *)
        echo "Output path must end in .dmg: $DMG_PATH" >&2
        exit 2
        ;;
esac

STAGING_DIR="$(mktemp -d "${TMPDIR:-/tmp}/cliplet-dmg.XXXXXX")"
cleanup() {
    rm -rf "$STAGING_DIR"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

cd "$PROJECT_DIR"
swift build -c release
APP="$STAGING_DIR/Cliplet.app"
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

mkdir -p "$(dirname "$DMG_PATH")"
ln -s /Applications "$STAGING_DIR/Applications"
touch "$STAGING_DIR/.metadata_never_index"

# hdiutil replaces only the requested output file; the temporary source directory
# is removed by the trap even if image creation fails.
hdiutil create \
    -volname "Cliplet" \
    -srcfolder "$STAGING_DIR" \
    -format UDZO \
    -imagekey zlib-level=9 \
    -ov \
    "$DMG_PATH"

hdiutil verify "$DMG_PATH"

# Remove the legacy standalone build only after a verified DMG is available.
rm -rf "$PROJECT_DIR/dist/Cliplet.app"
echo "Built: $DMG_PATH"
