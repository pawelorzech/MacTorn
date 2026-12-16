#!/usr/bin/env bash
#
# Xcode build phase: upload dSYMs to Crashlytics. Release builds with the Firebase config only,
# and never fails the build (an upload that cannot run is a warning, not a broken release).

set -u

[[ "${CONFIGURATION:-}" == "Release" ]] || { echo "note: dSYM upload runs in Release only"; exit 0; }
[[ -f "${TARGET_BUILD_DIR}/${UNLOCALIZED_RESOURCES_FOLDER_PATH}/GoogleService-Info.plist" ]] \
  || { echo "note: no Firebase config in the bundle, dSYM upload skipped"; exit 0; }

RUN="${BUILD_DIR%/Build/*}/SourcePackages/checkouts/firebase-ios-sdk/Crashlytics/run"
if [[ ! -x "$RUN" ]]; then
  RUN="$(find "${HOME}/Library/Developer/Xcode/DerivedData" "${SRCROOT}/.." -path '*checkouts/firebase-ios-sdk/Crashlytics/run' -print -quit 2>/dev/null || true)"
fi
if [[ -z "$RUN" || ! -x "$RUN" ]]; then
  echo "warning: Crashlytics run script not found, dSYMs were not uploaded"
  exit 0
fi

"$RUN" || echo "warning: Crashlytics dSYM upload failed, upload the dSYM by hand before relying on symbolicated reports"
exit 0
