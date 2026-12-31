#!/usr/bin/env bash
# Fetches the pinned llama.cpp release that runs the small on-device model, and keeps only what
# llama-server needs. The model itself is downloaded in Windwake's settings, never here.
#   scripts/fetch-local-ai.sh [OUT]          default .build/local-ai
#   scripts/fetch-local-ai.sh --verify DIR
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd -P)"
release="b13842"
checksum="521315441466304bd7af15533003b6f95eb5e0ef6e204c7c5f1b9327a756b3bd"
libraries=(libllama-server-impl libllama-common.1 libmtmd.1 libllama.1 libggml.1 libggml-cpu.1 libggml-blas.1 libggml-metal.1 libggml-rpc.1 libggml-base.1)

verify() {
	local dir="$1" name
	[[ -d "$dir" && ! -L "$dir" ]] || { echo "error: not a folder: $dir" >&2; exit 1; }
	[[ "$(cat "$dir/RELEASE" 2>/dev/null)" == "$release $checksum" ]] || { echo "error: $dir is not llama.cpp $release; run scripts/fetch-local-ai.sh" >&2; exit 1; }
	for name in llama-server LICENSE "${libraries[@]/%/.dylib}"; do
		[[ -f "$dir/$name" && ! -L "$dir/$name" ]] || { echo "error: missing $name in $dir" >&2; exit 1; }
	done
	(cd "$dir" && shasum -a 256 -c --quiet SHA256SUMS) || { echo "error: $dir was changed" >&2; exit 1; }
}

if [[ "${1:-}" == "--verify" ]]; then
	verify "${2:?folder}"
	exit 0
fi

out="${1:-$root/.build/local-ai}"
if [[ -e "$out" ]]; then
	verify "$out"
	echo "already there: $out"
	exit 0
fi
mkdir -p "$(dirname "$out")"
work="$(mktemp -d "${TMPDIR:-/tmp}/windwake-local-ai.XXXXXX")"
trap 'rm -rf "$work"' EXIT
curl -fsSL --retry 2 --proto '=https' -o "$work/llama.tar.gz" \
	"https://github.com/ggml-org/llama.cpp/releases/download/$release/llama-$release-bin-macos-arm64.tar.gz"
echo "$checksum  $work/llama.tar.gz" | shasum -a 256 -c --quiet -
mkdir "$work/in" "$work/out"
tar -xzf "$work/llama.tar.gz" -C "$work/in"
from="$work/in/llama-$release"
for name in llama-server LICENSE "${libraries[@]/%/.dylib}"; do
	cp -L "$from/$name" "$work/out/$name"
done
xattr -cr "$work/out"
echo "$release $checksum" > "$work/out/RELEASE"
(cd "$work/out" && shasum -a 256 llama-server LICENSE ./*.dylib > SHA256SUMS)
mv "$work/out" "$out"
verify "$out"
echo "ready: $out"
