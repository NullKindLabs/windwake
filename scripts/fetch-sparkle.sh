#!/usr/bin/env bash
# Fetches the pinned Sparkle release that puts an update in place. scripts/build-app.sh takes from it
# only what the app needs.
#   scripts/fetch-sparkle.sh [OUT]          default .build/sparkle
#   scripts/fetch-sparkle.sh --verify DIR
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd -P)"
release="2.11.2"
checksum="5bf1bedbee125ed4de7fa2499969976ba5bd8e2a5bd0c2e3a6ad8757178ac528"

# Sparkle's own signature seals every file of the framework, so a changed one is noticed here.
verify() {
	local dir="$1"
	[[ -d "$dir" && ! -L "$dir" ]] || { echo "error: not a folder: $dir" >&2; exit 1; }
	[[ "$(cat "$dir/RELEASE" 2>/dev/null)" == "$release $checksum" ]] || { echo "error: $dir is not Sparkle $release; run scripts/fetch-sparkle.sh" >&2; exit 1; }
	[[ -f "$dir/LICENSE" ]] || { echo "error: missing LICENSE in $dir" >&2; exit 1; }
	codesign --verify --deep --strict "$dir/Sparkle.framework" || { echo "error: $dir was changed" >&2; exit 1; }
}

if [[ "${1:-}" == "--verify" ]]; then
	verify "${2:?folder}"
	exit 0
fi

out="${1:-$root/.build/sparkle}"
if [[ -e "$out" ]]; then
	verify "$out"
	echo "already there: $out"
	exit 0
fi
mkdir -p "$(dirname "$out")"
work="$(mktemp -d "${TMPDIR:-/tmp}/windwake-sparkle.XXXXXX")"
trap 'rm -rf "$work"' EXIT
curl -fsSL --retry 2 --proto '=https' -o "$work/sparkle.tar.xz" \
	"https://github.com/sparkle-project/Sparkle/releases/download/$release/Sparkle-$release.tar.xz"
echo "$checksum  $work/sparkle.tar.xz" | shasum -a 256 -c --quiet -
mkdir "$work/in" "$work/out"
tar -xJf "$work/sparkle.tar.xz" -C "$work/in"
cp -R "$work/in/Sparkle.framework" "$work/in/LICENSE" "$work/out/"
echo "$release $checksum" > "$work/out/RELEASE"
mv "$work/out" "$out"
verify "$out"
echo "ready: $out"
