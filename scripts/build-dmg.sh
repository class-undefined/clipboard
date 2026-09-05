#!/bin/bash
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_PATH="$PROJECT_DIR/dist/Cliplet.app"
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
trap cleanup EXIT INT TERM

"$PROJECT_DIR/scripts/build-app.sh"

mkdir -p "$(dirname "$DMG_PATH")"
/usr/bin/ditto "$APP_PATH" "$STAGING_DIR/Cliplet.app"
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
echo "Built: $DMG_PATH"
