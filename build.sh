#!/bin/bash
# Build Kotha (Release), install into /Applications, and launch it.
set -e
cd "$(dirname "$0")"

APP_NAME="Kotha.app"
DEST="/Applications/$APP_NAME"

if [ ! -d "Kotha.xcodeproj" ] || [ project.yml -nt Kotha.xcodeproj ]; then
  echo "→ Generating Xcode project…"
  xcodegen generate
fi

echo "→ Building Release…"
xcodebuild -project Kotha.xcodeproj -scheme Kotha -configuration Release \
  -derivedDataPath build build -quiet

BUILT="build/Build/Products/Release/$APP_NAME"
if [ ! -d "$BUILT" ]; then
  echo "✗ Build product not found at $BUILT" >&2
  exit 1
fi

echo "→ Quitting any running instance…"
pkill -x Kotha 2>/dev/null || true
sleep 0.5

echo "→ Installing to ${DEST}…"
rm -rf "$DEST"
cp -R "$BUILT" "$DEST"

# Re-sign with a stable identity so Accessibility/Mic permission persists across
# rebuilds. Prefers an Apple-issued certificate (Developer ID, then Apple
# Development), then the self-signed one from setup-signing.sh; override with
# KOTHA_SIGN_IDENTITY. Falls back to the ad-hoc signature.
IDENTITIES=$(security find-identity -v -p codesigning 2>/dev/null)
for candidate in ${KOTHA_SIGN_IDENTITY:+"$KOTHA_SIGN_IDENTITY"} \
                 "Developer ID Application" "Apple Development" "Kotha Code Signing"; do
  MATCH=$(grep -F "\"$candidate" <<<"$IDENTITIES" | head -1 || true)
  [ -n "$MATCH" ] && break
done

if [ -n "$MATCH" ]; then
  HASH=$(awk '{print $2}' <<<"$MATCH")        # SHA-1 avoids ambiguous name matches
  NAME=$(sed -E 's/^[^"]*"(.*)"$/\1/' <<<"$MATCH")
  echo "→ Signing with '$NAME'…"

  # Hardened runtime everywhere (required for notarization). Developer ID builds
  # also get a secure timestamp, which notarization requires.
  FLAGS=(--force --options runtime --sign "$HASH")
  [[ "$NAME" == "Developer ID Application"* ]] && FLAGS+=(--timestamp)

  # Sign nested code inside-out (no --deep), per Sparkle's code-signing docs.
  SPARKLE="$DEST/Contents/Frameworks/Sparkle.framework"
  codesign "${FLAGS[@]}" "$SPARKLE/Versions/B/XPCServices/Installer.xpc"
  codesign "${FLAGS[@]}" --preserve-metadata=entitlements "$SPARKLE/Versions/B/XPCServices/Downloader.xpc"
  codesign "${FLAGS[@]}" "$SPARKLE/Versions/B/Autoupdate"
  codesign "${FLAGS[@]}" "$SPARKLE/Versions/B/Updater.app"
  codesign "${FLAGS[@]}" "$SPARKLE"
  codesign "${FLAGS[@]}" --entitlements Sources/App/Kotha.entitlements "$DEST"
  codesign --verify --deep --strict "$DEST"
else
  echo "ℹ︎ No stable identity found — run ./setup-signing.sh once so Accessibility"
  echo "  permission stops resetting on every build."
fi

echo "→ Launching…"
open "$DEST"
echo "✓ Kotha installed to /Applications and running in the menu bar."
