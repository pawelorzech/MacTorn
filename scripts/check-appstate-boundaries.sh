#!/usr/bin/env bash
#
# check-appstate-boundaries.sh — enforce AppState decomposition and polling-ownership
# invariants so AppState stays a thin composition root and views stay decoupled.
#
# Invariants checked:
#   1. MacTorn/MacTorn/ViewModels/AppState.swift is <= 250 lines.
#   2. Zero AppState+*.swift extension files exist under MacTorn/MacTorn/.
#   3. Zero @Environment(AppState.self) usages exist under MacTorn/MacTorn/Views/.
#   4. Zero references to pollTimer, forumTimer, priceAlertTimer, foreignStockTimer,
#      or stakeoutTimer exist outside PollingSessionCoordinator.swift under MacTorn/MacTorn/.
#
# Usage: bash scripts/check-appstate-boundaries.sh [repo-root]
#
# Requires: bash, find, grep, wc, tr (standard POSIX/macOS/Linux utilities; no external deps).

set -euo pipefail

ROOT="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
APP_DIR="$ROOT/MacTorn/MacTorn"
APPSTATE_FILE="$APP_DIR/ViewModels/AppState.swift"
VIEWS_DIR="$APP_DIR/Views"
POLLING_FILE="$APP_DIR/ViewModels/PollingSessionCoordinator.swift"
MAX_APPSTATE_LINES=250

if [[ ! -f "$APPSTATE_FILE" ]]; then
  echo "check-appstate-boundaries: AppState.swift not found at $APPSTATE_FILE" >&2
  exit 2
fi

echo "AppState boundary check"
echo "-------------------------------------------------------------------------"

failed=0

# 1. AppState.swift line ceiling
line_count="$(wc -l < "$APPSTATE_FILE" | tr -d '[:space:]')"
if (( line_count > MAX_APPSTATE_LINES )); then
  printf 'FAIL     AppState.swift line count: %s (> %s)\n' "$line_count" "$MAX_APPSTATE_LINES" >&2
  failed=1
else
  printf 'ok       AppState.swift line count: %s (<= %s)\n' "$line_count" "$MAX_APPSTATE_LINES"
fi

# 2. Zero AppState+*.swift files
ext_files="$(find "$APP_DIR" -type f -name 'AppState+*.swift' | sort)"
if [[ -n "$ext_files" ]]; then
  echo "FAIL     Found forbidden AppState+*.swift extension files:" >&2
  sed 's/^/           /' <<<"$ext_files" >&2
  failed=1
else
  echo "ok       Zero AppState+*.swift extension files"
fi

# 3. Zero @Environment(AppState.self) in Views/
env_hits="$(grep -rn '@Environment(AppState\.self)' "$VIEWS_DIR" || true)"
if [[ -n "$env_hits" ]]; then
  echo "FAIL     Found @Environment(AppState.self) under Views/:" >&2
  sed 's/^/           /' <<<"$env_hits" >&2
  failed=1
else
  echo "ok       Zero @Environment(AppState.self) under Views/"
fi

# 4. Zero polling timer references outside PollingSessionCoordinator.swift
timer_pattern='\b(pollTimer|forumTimer|priceAlertTimer|foreignStockTimer|stakeoutTimer)\b'
timer_hits="$(
  find "$APP_DIR" -type f -name '*.swift' ! -path "$POLLING_FILE" -print0 \
    | xargs -0 grep -nE "$timer_pattern" 2>/dev/null \
    | grep -vE '^[^:]+:[0-9]+:[[:space:]]*//' \
    || true
)"
if [[ -n "$timer_hits" ]]; then
  echo "FAIL     Found polling timer references outside PollingSessionCoordinator.swift:" >&2
  sed 's/^/           /' <<<"$timer_hits" >&2
  failed=1
else
  echo "ok       Polling timers encapsulated in PollingSessionCoordinator.swift"
fi

echo "-------------------------------------------------------------------------"
if [[ "$failed" -ne 0 ]]; then
  echo "check-appstate-boundaries: FAILED" >&2
  exit 1
fi
echo "check-appstate-boundaries: PASSED"
