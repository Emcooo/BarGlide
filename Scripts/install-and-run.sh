#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

echo "==> [1/4] Laufendes BarGlide beenden (falls aktiv)"
killall BarGlide 2>/dev/null || true

echo "==> [2/4] Projekt erzeugen, bauen und testen"
bash Scripts/verify-local.sh

echo "==> [3/4] BarGlide.app nach /Applications/BarGlide.app installieren"
BUILD_SETTINGS="$(xcodebuild -project BarGlide.xcodeproj -scheme BarGlide -configuration Debug -showBuildSettings)"
TARGET_DIR="$(printf '%s\n' "$BUILD_SETTINGS" | awk '/^[[:space:]]*TARGET_BUILD_DIR = /{print $3; exit}')"
PRODUCT_NAME="$(printf '%s\n' "$BUILD_SETTINGS" | awk '/^[[:space:]]*FULL_PRODUCT_NAME = /{print $3; exit}')"
BUILT_APP="${TARGET_DIR}/${PRODUCT_NAME}"

if [[ ! -d "$BUILT_APP" ]]; then
  echo "Fehler: Gebaute App wurde nicht gefunden unter: $BUILT_APP" >&2
  exit 1
fi

rm -rf "/Applications/BarGlide.app"
cp -R "$BUILT_APP" "/Applications/BarGlide.app"

echo "==> [4/4] /Applications/BarGlide.app starten"
open "/Applications/BarGlide.app"

echo ""
echo "Fertig! BarGlide läuft jetzt aus /Applications/BarGlide.app."
echo "Tipp: Falls nach einem neuen Build keine Live-Icons oder kein Original-Hintergrund erscheinen,"
echo "kurz unter Systemeinstellungen -> Datenschutz & Sicherheit -> Bildschirmaufnahme & Bedienungshilfen"
echo "den Schalter für BarGlide einmal aus- und wieder einschalten."
