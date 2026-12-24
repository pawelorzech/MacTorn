#!/usr/bin/env bash
#
# verify-entitlements.sh — fail if a built MacTorn.app carries entitlements other than the
# sandbox and outgoing network. Adding one is a decision (it widens what the app may touch),
# so the list lives here and a change shows up in review.
#
# Usage: scripts/verify-entitlements.sh <path-to-MacTorn.app>

set -euo pipefail

APP="${1:?usage: verify-entitlements.sh <path-to-MacTorn.app>}"
EXPECTED=$'com.apple.security.app-sandbox\ncom.apple.security.files.user-selected.read-write\ncom.apple.security.network.client'

[[ -d "$APP" ]] || { echo "verify-entitlements: app not found: $APP" >&2; exit 2; }

PLIST="$(mktemp)"
trap 'rm -f "$PLIST"' EXIT
codesign -d --entitlements - --xml "$APP" > "$PLIST" 2>/dev/null

ACTUAL="$(plutil -convert json -o - "$PLIST" | tr ',' '\n' | grep -o '"com\.apple[^"]*"' | tr -d '"' | sort)"
if [[ "$ACTUAL" != "$EXPECTED" ]]; then
  echo "verify-entitlements: unexpected entitlements on $APP" >&2
  echo "expected:" >&2; echo "$EXPECTED" | sed 's/^/  /' >&2
  echo "actual:" >&2; echo "$ACTUAL" | sed 's/^/  /' >&2
  exit 1
fi
# Both must be switched on, not merely present.
if plutil -convert json -o - "$PLIST" | grep -q 'false'; then
  echo "verify-entitlements: an entitlement is present but false" >&2
  exit 1
fi
echo "Entitlements OK: sandbox + network client only."
