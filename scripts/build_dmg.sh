#!/usr/bin/env bash
# Package a built Velora.app into a clean drag-to-Applications compressed .dmg.
# Usage: scripts/build_dmg.sh <path/to/Velora.app> <output.dmg> [volume_name]
set -euo pipefail

APP_PATH="${1:?Usage: $0 <path/to/Velora.app> <output.dmg> [volume_name]}"
OUT_DMG="${2:?Usage: $0 <path/to/Velora.app> <output.dmg> [volume_name]}"
VOL_NAME="${3:-Velora}"

if [ ! -d "$APP_PATH" ]; then
  echo "App bundle not found: $APP_PATH" >&2
  exit 1
fi

STAGING="$(mktemp -d)"
trap 'rm -rf "$STAGING"' EXIT

ditto "$APP_PATH" "$STAGING/Velora.app"
ln -s /Applications "$STAGING/Applications"

mkdir -p "$(dirname "$OUT_DMG")"
rm -f "$OUT_DMG"

hdiutil create \
  -volname "$VOL_NAME" \
  -srcfolder "$STAGING" \
  -ov \
  -format UDZO \
  -imagekey zlib-level=9 \
  "$OUT_DMG"

shasum -a 256 "$OUT_DMG"
echo "Created DMG: $OUT_DMG"
