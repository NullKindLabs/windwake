#!/usr/bin/env bash
# Offline checks for the macOS accessibility helper logic. Linux-safe: compiles the pure
# Foundation helper/tests and parse-checks the AppKit-owned files without resolving AppKit.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd -P)"
cd "$root"

find_swiftc() {
  if [[ -n "${SWIFTC:-}" && -x "${SWIFTC}" ]]; then
    printf '%s\n' "${SWIFTC}"
    return 0
  fi
  local candidates=(
    "$root/../.tools/swift/usr/bin/swiftc"
    "$root/.tools/swift/usr/bin/swiftc"
  )
  local candidate
  for candidate in "${candidates[@]}"; do
    if [[ -x "$candidate" ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  command -v swiftc
}

swiftc_bin="$(find_swiftc)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/windwake-ax.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

"$swiftc_bin" -parse \
  Sources/Openfall/AXSupport.swift \
  Sources/Openfall/Desktop.swift \
  Sources/Openfall/DesktopWorld.swift

"$swiftc_bin" -swift-version 6 -o "$tmp/AXSupportTests" \
  Sources/Openfall/AXSupport.swift Tests/AXTests/AXSupportTests.swift
"$tmp/AXSupportTests"

python3 Tests/AXTests/test_ax_static.py
