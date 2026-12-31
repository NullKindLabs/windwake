#!/usr/bin/env bash
# Start the packaged app (not the checkout) with its windows drawn off screen,
# and check that it works on the system's own python3 as an installed one would.
set -euo pipefail
desktop="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
dist="$desktop/dist/linux"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
unset PYTHONPATH PYTHONHOME

(cd "$dist" && sha256sum -c SHA256SUMS.txt)

check() {
  echo "Starting $1"
  dbus-run-session -- env QT_QPA_PLATFORM=offscreen "$1" --self-check "$tmp/report.json"
  cat "$tmp/report.json"
  /usr/bin/python3 - "$tmp/report.json" <<'PY'
import json, sys
report = json.load(open(sys.argv[1], encoding="utf-8"))
assert report["platform"]["adapter"] == "linux", "the Linux adapter was not selected"
found = {item["id"] for item in report["capabilities"]}
assert {"control", "input", "observation", "hotkey"} <= found, f"capabilities missing: {found}"
assert report["ui"]["start_ms"] > 0, "the windows did not open"
PY
}

mkdir "$tmp/tar" "$tmp/deb"
tar -xzf "$dist/Windwake-linux-x86_64.tar.gz" -C "$tmp/tar"
check "$tmp/tar/Windwake-linux-x86_64/windwake"

for deb in "$dist"/*.deb; do
  [ -e "$deb" ] || continue
  dpkg-deb -x "$deb" "$tmp/deb"
  for path in usr/bin/windwake usr/share/applications/windwake.desktop usr/share/icons/hicolor/256x256/apps/windwake.png; do
    [ -e "$tmp/deb/$path" ] || [ -L "$tmp/deb/$path" ] || { echo "error: $path is missing in $deb" >&2; exit 1; }
  done
  cmp "$tmp/deb/opt/windwake/windwake" "$tmp/tar/Windwake-linux-x86_64/windwake"
done
echo "PASS Linux package"
