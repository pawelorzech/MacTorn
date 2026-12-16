#!/usr/bin/env bash
#
# Xcode build phase: put GoogleService-Info.plist into the app bundle when the machine has it.
#
# The plist is not in the (public) repository. It lives in ~/.config/mactorn/ (override with
# MACTORN_FIREBASE_PLIST). Without it the build still passes and the bundle simply has no
# Firebase config, which makes CrashReporting.startIfPossible() a no-op.

set -eu

SRC="${MACTORN_FIREBASE_PLIST:-$HOME/.config/mactorn/GoogleService-Info.plist}"
DEST_DIR="${TARGET_BUILD_DIR}/${UNLOCALIZED_RESOURCES_FOLDER_PATH}"
DEST="$DEST_DIR/GoogleService-Info.plist"

if [[ -f "$SRC" ]]; then
  mkdir -p "$DEST_DIR"
  cp "$SRC" "$DEST"
  echo "note: Firebase config copied into the bundle, crash reporting can start in Release"
else
  rm -f "$DEST"
  echo "note: no Firebase config at $SRC, crash reporting stays off in this build"
fi
