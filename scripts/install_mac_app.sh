#!/usr/bin/env bash
# Build signed arm64 Release Velora.app and install to /Applications/Velora.app
# so Raycast / Spotlight index it and TCC Accessibility grants remain stable.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DERIVED="$ROOT/.build-xcode"
BUILT_APP="$DERIVED/Build/Products/Release/Velora.app"
TARGET_APP="/Applications/Velora.app"

cd "$ROOT"
GIT_SHA="$(git rev-parse --short HEAD 2>/dev/null || echo dev)"
xcodegen generate
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString 2.0" Apps/VeloraMac/Info.plist 2>/dev/null || \
  /usr/libexec/PlistBuddy -c "Add :CFBundleShortVersionString string 2.0" Apps/VeloraMac/Info.plist
/usr/libexec/PlistBuddy -c "Set :VeloraBuildCommit $GIT_SHA" Apps/VeloraMac/Info.plist 2>/dev/null || \
  /usr/libexec/PlistBuddy -c "Add :VeloraBuildCommit string $GIT_SHA" Apps/VeloraMac/Info.plist
XCCONFIG_ARGS=()
if [ -f "$ROOT/LocalSigning.xcconfig" ]; then
  XCCONFIG_ARGS=(-xcconfig "$ROOT/LocalSigning.xcconfig")
fi

xcodebuild -project Velora.xcodeproj \
  -scheme Velora \
  -configuration Release \
  -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath "$DERIVED" \
  -skipPackagePluginValidation \
  "${XCCONFIG_ARGS[@]}" \
  ARCHS=arm64 ONLY_ACTIVE_ARCH=YES \
  build

codesign --verify -v "$BUILT_APP"

if pgrep -fx "$TARGET_APP/Contents/MacOS/Velora" >/dev/null 2>&1; then
  osascript -e 'tell application "Velora" to quit' || true
  for _ in 1 2 3 4 5 6; do
    pgrep -fx "$TARGET_APP/Contents/MacOS/Velora" >/dev/null 2>&1 || break
    sleep 0.25
  done
fi

# Atomic-ish swap preserving code signature and bundles
STAGING="/Applications/.Velora.app.staging.$$"
ditto "$BUILT_APP" "$STAGING"
if [ -d "$TARGET_APP" ]; then
  BACKUP="/Applications/.Velora.app.old.$$"
  mv "$TARGET_APP" "$BACKUP"
  mv "$STAGING" "$TARGET_APP"
  rm -rf "$BACKUP"
else
  mv "$STAGING" "$TARGET_APP"
fi

/System/Library/Frameworks/CoreServices.framework/Versions/Current/Frameworks/LaunchServices.framework/Versions/Current/Support/lsregister -f "$TARGET_APP"
open -n "$TARGET_APP"
echo "Installed and launched: $TARGET_APP"
