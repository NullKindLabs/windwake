#!/usr/bin/env bash
# Noisy-room voice release gate.
# Generates deterministic spoken requests (macOS say + afconvert) and room noises in a temporary
# folder, replays them invisibly into the real microphone code and recognizers (max 2 parallel),
# verifies zero on-screen windows, and fails when slow or wrong.
#
# Usage:
#   scripts/check-rooms.sh [--quick] [--all] [--only ROOM REQUEST] [--repeat N]
#                          [--app PATH] [--binary PATH] [--whisper-only]
#                          [--max-action-s N] [--max-phrase-end-s N] [--max-quiet-s N]
#                          [--tail-s N] [--max-wait-s N] [--self-test] [--verbose] [--keep-tmp]
#
# Exit codes:
#   0  all checks passed
#   1  one or more checks failed (or an on-screen window appeared)
#   2  bad arguments
#   3  SKIPPED (speech engine, model, or required macOS tool missing)
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd -P)"
cd "$root"

if ! command -v python3 >/dev/null 2>&1; then
  echo "SKIPPED: python3 not available"
  exit 3
fi

exec python3 "$root/scripts/check-rooms.py" \
  --repo-root "$root" \
  --requests "$root/Tests/SpeechTests/rooms/requests.tsv" \
  "$@"
