#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

VERSION="$(awk '/MARKETING_VERSION:/ {gsub(/"/, "", $2); print $2; exit}' project.yml)"
if [[ -z "$VERSION" ]]; then
  VERSION="1.0.0"
fi

DIST_DIR="$ROOT_DIR/dist"
# Stage and sign inside a local temp directory outside cloud-sync FileProviders
# (e.g. Google Drive / iCloud Drive) so macOS FileProvider never injects com.apple.FinderInfo xattrs.
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/barglide-release.XXXXXX")"
DERIVED_DIR="$WORK_DIR/DerivedData"
STAGE_DIR="$WORK_DIR/dmg-root"
MNT_DIR="$WORK_DIR/mnt"
TMP_DMG="$WORK_DIR/BarGlide-${VERSION}.dmg"
TMP_ZIP="$WORK_DIR/BarGlide-${VERSION}-macOS.zip"
DMG_PATH="$DIST_DIR/BarGlide-${VERSION}.dmg"
ZIP_PATH="$DIST_DIR/BarGlide-${VERSION}-macOS.zip"
SHA_PATH="$DIST_DIR/SHA256SUMS.txt"

cleanup() {
  if [[ -d "$MNT_DIR" ]] && mount | grep -q "on $MNT_DIR "; then
    hdiutil detach "$MNT_DIR" -quiet || true
  fi
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

echo "==> [1/6] Generating Xcode project and running full local unit test suite"
xcodegen generate
xcodebuild \
  -project BarGlide.xcodeproj \
  -scheme BarGlide \
  -configuration Debug \
  -destination "platform=macOS" \
  test

echo "==> [2/6] Building BarGlide ${VERSION} (Release, clean ad-hoc distribution)"
mkdir -p "$STAGE_DIR" "$MNT_DIR" "$DIST_DIR"

if ! xcodebuild \
  -project BarGlide.xcodeproj \
  -scheme BarGlide \
  -configuration Release \
  -derivedDataPath "$DERIVED_DIR" \
  ARCHS="arm64 x86_64" \
  ONLY_ACTIVE_ARCH=NO \
  CODE_SIGN_IDENTITY="-" \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGNING_ALLOWED=NO \
  build; then
  echo "==> Universal build unavailable on this SDK; building native arm64 Release"
  xcodebuild \
    -project BarGlide.xcodeproj \
    -scheme BarGlide \
    -configuration Release \
    -derivedDataPath "$DERIVED_DIR" \
    ARCHS="arm64" \
    ONLY_ACTIVE_ARCH=YES \
    CODE_SIGN_IDENTITY="-" \
    CODE_SIGNING_REQUIRED=NO \
    CODE_SIGNING_ALLOWED=NO \
    build
fi

BUILT_APP="$DERIVED_DIR/Build/Products/Release/BarGlide.app"
if [[ ! -d "$BUILT_APP" ]]; then
  echo "Error: Release bundle not found at $BUILT_APP" >&2
  exit 1
fi

echo "==> [3/6] Staging BarGlide.app with clean privacy-safe ad-hoc signature"
ditto --norsrc "$BUILT_APP" "$STAGE_DIR/BarGlide.app"
xattr -cr "$STAGE_DIR/BarGlide.app"
# Sign embedded frameworks explicitly first, then the outer app bundle cleanly ad-hoc
if [[ -d "$STAGE_DIR/BarGlide.app/Contents/Frameworks" ]]; then
  for fw in "$STAGE_DIR/BarGlide.app/Contents/Frameworks/"*.framework; do
    [[ -d "$fw" ]] || continue
    xattr -cr "$fw"
    codesign --force --sign - "$fw"
  done
fi
codesign --force --sign - "$STAGE_DIR/BarGlide.app"

CODESIGN_INFO="$(codesign -dvv "$STAGE_DIR/BarGlide.app" 2>&1)"
echo "$CODESIGN_INFO" | grep -E 'Identifier=|Signature=|TeamIdentifier=|Authority=' || true

if ! grep -q "Signature=adhoc" <<< "$CODESIGN_INFO"; then
  echo "Error: Expected clean Signature=adhoc on distributable bundle!" >&2
  exit 1
fi
if ! grep -q "TeamIdentifier=not set" <<< "$CODESIGN_INFO"; then
  echo "Error: Unexpected TeamIdentifier embedded in distributable bundle!" >&2
  exit 1
fi
if grep -q "Authority=" <<< "$CODESIGN_INFO"; then
  echo "Error: Unexpected certificate Authority embedded in distributable bundle!" >&2
  exit 1
fi

echo "==> [4/6] Preparing Drag-to-Applications DMG layout and volume icon"
ln -s /Applications "$STAGE_DIR/Applications"
if [[ -f "$STAGE_DIR/BarGlide.app/Contents/Resources/AppIcon.icns" ]]; then
  cp "$STAGE_DIR/BarGlide.app/Contents/Resources/AppIcon.icns" "$STAGE_DIR/.VolumeIcon.icns"
  if command -v SetFile >/dev/null 2>&1; then
    SetFile -a C "$STAGE_DIR" || true
  fi
fi

echo "==> [5/6] Creating BarGlide-${VERSION}.dmg, BarGlide-${VERSION}-macOS.zip, and SHA256SUMS.txt"
hdiutil create \
  -volname "BarGlide" \
  -srcfolder "$STAGE_DIR" \
  -ov \
  -format UDZO \
  -imagekey zlib-level=9 \
  "$TMP_DMG"

ditto -c -k --norsrc --keepParent "$STAGE_DIR/BarGlide.app" "$TMP_ZIP"

echo "==> [6/6] Verifying mounted DMG image and strict bundle signature"
hdiutil attach "$TMP_DMG" -nobrowse -readonly -mountpoint "$MNT_DIR" -quiet
codesign --verify --deep --strict --verbose=2 "$MNT_DIR/BarGlide.app"
ARCH_INFO="$(lipo -archs "$MNT_DIR/BarGlide.app/Contents/MacOS/BarGlide")"
echo "Verified architectures: $ARCH_INFO"
ls -la "$MNT_DIR"
hdiutil detach "$MNT_DIR" -quiet

rm -rf "$DIST_DIR"
mkdir -p "$DIST_DIR"
cp "$TMP_DMG" "$DMG_PATH"
cp "$TMP_ZIP" "$ZIP_PATH"
(cd "$DIST_DIR" && shasum -a 256 "$(basename "$DMG_PATH")" "$(basename "$ZIP_PATH")" > "$SHA_PATH")

echo ""
echo "Release artifacts ready in $DIST_DIR:"
ls -lh "$DMG_PATH" "$ZIP_PATH" "$SHA_PATH"
cat "$SHA_PATH"
