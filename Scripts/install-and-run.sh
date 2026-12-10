#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

echo "==> [1/4] Stopping running BarGlide instance (if active)"
killall BarGlide 2>/dev/null || true

echo "==> [2/4] Generating Xcode project, building, and running unit tests"
bash Scripts/verify-local.sh

echo "==> [3/4] Installing BarGlide.app to /Applications/BarGlide.app"
BUILD_SETTINGS="$(xcodebuild -project BarGlide.xcodeproj -scheme BarGlide -configuration Debug -showBuildSettings)"
TARGET_DIR="$(printf '%s\n' "$BUILD_SETTINGS" | awk '/^[[:space:]]*TARGET_BUILD_DIR = /{print $3; exit}')"
PRODUCT_NAME="$(printf '%s\n' "$BUILD_SETTINGS" | awk '/^[[:space:]]*FULL_PRODUCT_NAME = /{print $3; exit}')"
BUILT_APP="${TARGET_DIR}/${PRODUCT_NAME}"

if [[ ! -d "$BUILT_APP" ]]; then
  echo "Error: Built app bundle not found at: $BUILT_APP" >&2
  exit 1
fi

rm -rf "/Applications/BarGlide.app"
cp -R "$BUILT_APP" "/Applications/BarGlide.app"

# Sign with a stable local Apple Development identity if available so macOS TCC
# grants (Accessibility & Screen Recording) persist across rebuilds instead of resetting per ad-hoc hash.
SIGN_HASH="${BARGLIDE_SIGN_IDENTITY:-}"
if [[ -z "$SIGN_HASH" ]]; then
  SIGN_HASH="$(security find-identity -v -p codesigning 2>/dev/null \
    | awk 'tolower($0) ~ /apple development:.*emcooo/ {print $2; exit}')"
fi
if [[ -z "$SIGN_HASH" ]]; then
  SIGN_HASH="$(security find-identity -v -p codesigning 2>/dev/null \
    | awk 'tolower($0) ~ /apple development:/ {print $2; exit}')"
fi
if [[ -n "$SIGN_HASH" ]]; then
  echo "==> Signing /Applications/BarGlide.app with local Apple Development identity"
  codesign --force --deep --options runtime \
    --entitlements "$ROOT_DIR/Resources/BarGlide.entitlements" \
    --sign "$SIGN_HASH" "/Applications/BarGlide.app"
fi

touch "/Applications/BarGlide.app"

echo "==> [4/4] Launching /Applications/BarGlide.app"
open "/Applications/BarGlide.app"

echo ""
echo "Done! BarGlide is now running from /Applications/BarGlide.app."
echo "Tip: If live 1:1 icons or the native wallpaper backdrop do not appear after a fresh build,"
echo "toggle BarGlide off and back on under System Settings -> Privacy & Security -> Screen Recording & Accessibility."
