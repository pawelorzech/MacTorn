#!/usr/bin/env bash
#
# check-view-guardrails.sh — enforce SwiftUI view size ceilings and block duplicated
# CountdownSchedule status badges outside Views/Components/.
#
# Zero external dependencies (macOS bash 3.2+ and Linux bash compatible).
# Usage: bash scripts/check-view-guardrails.sh

set -euo pipefail

VIEWS_ROOT="MacTorn/MacTorn/Views"
DEFAULT_MAX_LINES=500

if [[ ! -d "$VIEWS_ROOT" ]]; then
  echo "view-guardrails: views directory not found: $VIEWS_ROOT" >&2
  exit 2
fi

# Shrinking baseline allowlist for untouched legacy view files.
# These files may not grow past their recorded line counts; shrink or remove entries
# once a file is decomposed below DEFAULT_MAX_LINES.
legacy_line_budget() {
  case "$1" in
    "MacTorn/MacTorn/Views/WatchlistView.swift") echo 629 ;;
    "MacTorn/MacTorn/Views/CompanionViews.swift") echo 513 ;;
    "MacTorn/MacTorn/Views/Components/NextUpSection.swift") echo 482 ;;
    *) echo "$DEFAULT_MAX_LINES" ;;
  esac
}

# Non-badge views outside Views/Components/ that legitimately use CountdownSchedule
# for non-player-status timers (bank investment maturity and OC 2.0 readiness).
is_allowed_countdown_view() {
  case "$1" in
    MacTorn/MacTorn/Views/Components/*) return 0 ;;
    "MacTorn/MacTorn/Views/MoneyView.swift") return 0 ;;
    "MacTorn/MacTorn/Views/OC2StatusView.swift") return 0 ;;
    *) return 1 ;;
  esac
}

failed=0
checked=0

while IFS= read -r file; do
  checked=$((checked + 1))
  lines="$(wc -l < "$file" | tr -d '[:space:]')"
  budget="$(legacy_line_budget "$file")"

  if [[ "$lines" -gt "$budget" ]]; then
    if [[ "$budget" -eq "$DEFAULT_MAX_LINES" ]]; then
      printf 'FAIL  %s has %d lines (limit: %d)\n' "$file" "$lines" "$budget" >&2
    else
      printf 'FAIL  %s has %d lines (legacy baseline ceiling: %d)\n' "$file" "$lines" "$budget" >&2
    fi
    failed=1
  fi

  if ! is_allowed_countdown_view "$file"; then
    if grep -qE 'CountdownSchedule\(' "$file"; then
      printf 'FAIL  %s instantiates CountdownSchedule outside %s/Components/ — reuse PlayerStatusCountdownBadge or move the shared component into Views/Components/\n' "$file" "$VIEWS_ROOT" >&2
      failed=1
    fi
  fi
done < <(find "$VIEWS_ROOT" -type f -name '*.swift' | LC_ALL=C sort)

if [[ "$checked" -eq 0 ]]; then
  echo "view-guardrails: no Swift files found under $VIEWS_ROOT" >&2
  exit 2
fi

if [[ "$failed" -ne 0 ]]; then
  echo "view-guardrails: FAILED" >&2
  exit 1
fi

echo "view-guardrails: PASSED ($checked SwiftUI view files checked, ceiling ${DEFAULT_MAX_LINES} lines)"
