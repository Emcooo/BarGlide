#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

echo "==> [1/3] xcodegen generate"
xcodegen generate

echo "==> [2/3] xcodebuild build (BarGlide)"
xcodebuild \
  -project BarGlide.xcodeproj \
  -scheme BarGlide \
  -configuration Debug \
  -destination "platform=macOS" \
  build

echo "==> [3/3] xcodebuild test (BarGlideTests)"
xcodebuild \
  -project BarGlide.xcodeproj \
  -scheme BarGlide \
  -configuration Debug \
  -destination "platform=macOS" \
  test

echo "==> Alle lokalen Prüfungen für BarGlide erfolgreich abgeschlossen."
