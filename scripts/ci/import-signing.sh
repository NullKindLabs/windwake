#!/usr/bin/env bash
# Release workflow only: load the shared self-signed certificate into a throwaway keychain, so
# every released build has the same identity and macOS keeps Accessibility and the saved login
# across updates. It costs nothing and is not Apple notarization: the first launch still needs
# "Open Anyway". Without the secrets (for example in a fork) the build stays ad hoc.
# In:  WINDWAKE_SIGN_P12 (base64), WINDWAKE_SIGN_PASSWORD. Out: WINDWAKE_SIGN_IDENTITY in GITHUB_ENV.
set -euo pipefail
if [[ "${GITHUB_ACTIONS:-}" != "true" || -z "${RUNNER_TEMP:-}" || -z "${GITHUB_ENV:-}" ]]; then
	echo "error: this changes the keychain search list and runs only in GitHub Actions; use scripts/setup-signing.sh on a Mac" >&2
	exit 1
fi
if [[ -z "${WINDWAKE_SIGN_P12:-}" && -z "${WINDWAKE_SIGN_PASSWORD:-}" ]]; then
	echo "::warning::No signing certificate is configured. This build is ad hoc, so users must allow Accessibility and unlock their saved login again."
	exit 0
fi
if [[ -z "${WINDWAKE_SIGN_P12:-}" || -z "${WINDWAKE_SIGN_PASSWORD:-}" ]]; then
	echo "error: set both WINDWAKE_SIGN_P12 and WINDWAKE_SIGN_PASSWORD" >&2
	exit 1
fi
umask 077
keychain="$RUNNER_TEMP/windwake-signing.keychain-db"
bundle="$RUNNER_TEMP/windwake-signing.p12"
trap 'rm -f "$bundle"' EXIT
printf '%s' "$WINDWAKE_SIGN_P12" | base64 --decode > "$bundle"
keychain_password="$(/usr/bin/openssl rand -hex 24)"
security create-keychain -p "$keychain_password" "$keychain"
security set-keychain-settings "$keychain"
security unlock-keychain -p "$keychain_password" "$keychain"
security import "$bundle" -k "$keychain" -f pkcs12 -P "$WINDWAKE_SIGN_PASSWORD" -T /usr/bin/codesign >/dev/null
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$keychain_password" "$keychain" >/dev/null
existing=()
while IFS= read -r line; do
	line="${line#*\"}"
	existing+=("${line%\"*}")
done < <(security list-keychains -d user)
security list-keychains -d user -s "$keychain" ${existing[@]+"${existing[@]}"}
identity="$(security find-identity -p codesigning "$keychain" | awk 'length($2) == 40 && $2 ~ /^[0-9A-F]+$/ { print $2; exit }')"
if [[ -z "$identity" ]]; then
	echo "error: the signing certificate has no usable code-signing identity" >&2
	exit 1
fi
echo "WINDWAKE_SIGN_IDENTITY=$identity" >> "$GITHUB_ENV"
echo "Signing with certificate $identity"
