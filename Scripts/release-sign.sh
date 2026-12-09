#!/usr/bin/env bash
# Sign the release binary so macOS privacy grants survive upgrades.
#
# An ad-hoc signature's designated requirement is its cdhash, so TCC (Accessibility, Automation)
# forgets the grant on every new build. Signing every release with the project's own certificate
# and a fixed identifier gives the same requirement each time:
#   identifier "com.monglong0214.logic-pro-mcp" and certificate root = H"<sha1 of Scripts/codesign-cert.pem>"
#
# Identity, first match wins:
#   LPM_CODESIGN_P12 (base64) + LPM_CODESIGN_P12_PASSWORD   CI secrets; imported into a temporary keychain
#   LPM_CODESIGN_IDENTITY=<sha1>                            an identity already in a local keychain
#   neither                                                 ad-hoc (grants reset on each upgrade)
# Prints the signing mode on stdout: "self-signed" or "adhoc". Never claims more than it did.
set -euo pipefail

binary="${1:-LogicProMCP}"
repo="$(cd "$(dirname "$0")/.." && pwd -P)"
identifier="com.monglong0214.logic-pro-mcp"
entitlements="$repo/Scripts/LogicProMCP.entitlements"
cert_sha1="$(openssl x509 -in "$repo/Scripts/codesign-cert.pem" -noout -fingerprint -sha1 | sed 's/.*=//; s/://g' | tr 'A-F' 'a-f')"
identity="${LPM_CODESIGN_IDENTITY:-}"
keychain=""
saved_search_list=()

cleanup() {
  if [ -n "$keychain" ]; then
    if [ ${#saved_search_list[@]} -gt 0 ]; then security list-keychains -d user -s "${saved_search_list[@]}" >/dev/null 2>&1 || true; fi
    security delete-keychain "$keychain" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

if [ -n "${LPM_CODESIGN_P12:-}" ]; then
  : "${LPM_CODESIGN_P12_PASSWORD:?LPM_CODESIGN_P12 is set without LPM_CODESIGN_P12_PASSWORD}"
  work="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/lpm-sign.XXXXXX")"
  keychain="$work/sign.keychain-db"
  kc_password="$(openssl rand -hex 16)"
  printf '%s' "$LPM_CODESIGN_P12" | base64 --decode > "$work/sign.p12"
  security create-keychain -p "$kc_password" "$keychain" >&2
  security set-keychain-settings -lut 3600 "$keychain" >&2
  security unlock-keychain -p "$kc_password" "$keychain" >&2
  security import "$work/sign.p12" -k "$keychain" -P "$LPM_CODESIGN_P12_PASSWORD" -T /usr/bin/codesign >&2
  security set-key-partition-list -S apple-tool:,apple: -s -k "$kc_password" "$keychain" >/dev/null 2>&1
  rm -f "$work/sign.p12"
  # codesign finds identities only in the search list, so add the temporary keychain to it.
  while IFS= read -r entry; do
    entry="${entry#"${entry%%[![:space:]]*}"}"; entry="${entry%\"}"; entry="${entry#\"}"
    if [ -n "$entry" ]; then saved_search_list+=("$entry"); fi
  done < <(security list-keychains -d user)
  security list-keychains -d user -s "$keychain" ${saved_search_list[@]+"${saved_search_list[@]}"}
  identity="$cert_sha1"
fi

if [ -n "$identity" ]; then
  codesign --force --sign "$identity" --identifier "$identifier" \
    --options runtime --entitlements "$entitlements" --timestamp=none "$binary" >&2
  expected="designated => identifier \"$identifier\" and certificate root = H\"$cert_sha1\""
  actual="$(codesign -d -r- "$binary" 2>&1 | grep '^designated')"
  if [ "$actual" != "$expected" ]; then
    echo "::error::designated requirement is not the project one: $actual" >&2
    exit 1
  fi
  echo self-signed
else
  codesign --force --sign - --identifier "$identifier" \
    --options runtime --entitlements "$entitlements" "$binary" >&2
  echo adhoc
fi
