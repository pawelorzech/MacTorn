#!/usr/bin/env bash
#
# package-dmg.sh — package a verified Release MacTorn.app bundle into a compressed
# UDZO disk image and write its SHA-256 checksum file.
#
# Usage: scripts/package-dmg.sh <version-or-tag> [app-path] [output-dir]
#   Example: scripts/package-dmg.sh v2.0.2

set -euo pipefail

VERSION="${1:?usage: package-dmg.sh <version-or-tag> [app-path] [output-dir]}"
APP_PATH="${2:-DerivedData/Release/Build/Products/Release/MacTorn.app}"
OUTPUT_DIR="${3:-build/release}"

if [[ "$VERSION" == *"/"* || "$VERSION" == *".."* ]]; then
  echo "package-dmg: invalid version or tag: $VERSION" >&2
  exit 1
fi

if [[ ! -d "$APP_PATH" ]]; then
  echo "package-dmg: app bundle not found: $APP_PATH (run 'make release' first)" >&2
  exit 2
fi

command -v hdiutil >/dev/null 2>&1 || {
  echo "package-dmg: hdiutil is required (macOS only)" >&2
  exit 1
}

command -v shasum >/dev/null 2>&1 || {
  echo "package-dmg: shasum is required" >&2
  exit 1
}

mkdir -p "$OUTPUT_DIR"

DMG_NAME="MacTorn-${VERSION}.dmg"
DMG_PATH="${OUTPUT_DIR}/${DMG_NAME}"
SHA_PATH="${DMG_PATH}.sha256"

hdiutil create \
  -volname MacTorn \
  -srcfolder "$APP_PATH" \
  -ov \
  -format UDZO \
  "$DMG_PATH"

(
  cd "$OUTPUT_DIR"
  shasum -a 256 "$DMG_NAME" > "${DMG_NAME}.sha256"
  shasum -a 256 -c "${DMG_NAME}.sha256"
)

echo "Packaged DMG: $DMG_PATH"
echo "SHA-256 file: $SHA_PATH"
