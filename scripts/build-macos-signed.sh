#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

: "${MACOS_SIGN_IDENTITY:?Developer ID Application identity is missing}"
: "${MACOS_SIGN_P12_BASE64:?Developer ID certificate and private key export is missing}"
: "${MACOS_SIGN_P12_PASSWORD:?PKCS#12 import password is missing}"
: "${MACOS_NOTARY_KEY_BASE64:?Notarization API key is missing}"
: "${MACOS_NOTARY_KEY_ID:?Notarization API key ID is missing}"
: "${MACOS_NOTARY_ISSUER_ID:?Notarization API issuer ID is missing}"
umask 077
SIGN_TEMP="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/claudelink-sign.XXXXXX")"
export MACOS_SIGN_KEYCHAIN="$SIGN_TEMP/claudelink.keychain-db"
export MACOS_NOTARY_KEY="$SIGN_TEMP/notary.p8"
cleanup() {
  security delete-keychain "$MACOS_SIGN_KEYCHAIN" >/dev/null 2>&1 || true
  rm -f "$SIGN_TEMP/developer.p12" "$MACOS_NOTARY_KEY"
  rmdir "$SIGN_TEMP" || true
}
trap cleanup EXIT
printf '%s' "$MACOS_SIGN_P12_BASE64" | /usr/bin/base64 -D > "$SIGN_TEMP/developer.p12"
printf '%s' "$MACOS_NOTARY_KEY_BASE64" | /usr/bin/base64 -D > "$MACOS_NOTARY_KEY"
KEYCHAIN_PASSWORD="$(openssl rand -hex 32)"
security create-keychain -p "$KEYCHAIN_PASSWORD" "$MACOS_SIGN_KEYCHAIN"
security set-keychain-settings -lut 3600 "$MACOS_SIGN_KEYCHAIN"
security unlock-keychain -p "$KEYCHAIN_PASSWORD" "$MACOS_SIGN_KEYCHAIN"
security import "$SIGN_TEMP/developer.p12" -k "$MACOS_SIGN_KEYCHAIN" -f pkcs12 -P "$MACOS_SIGN_P12_PASSWORD" -T /usr/bin/codesign
security set-key-partition-list -S apple-tool:,apple: -s -k "$KEYCHAIN_PASSWORD" "$MACOS_SIGN_KEYCHAIN" >/dev/null
security find-identity -v -p codesigning "$MACOS_SIGN_KEYCHAIN" | grep -F "\"$MACOS_SIGN_IDENTITY\"" >/dev/null
rm -f "$SIGN_TEMP/developer.p12"
unset MACOS_SIGN_P12_BASE64 MACOS_SIGN_P12_PASSWORD MACOS_NOTARY_KEY_BASE64 KEYCHAIN_PASSWORD

bash scripts/build-macos.sh "$1"
