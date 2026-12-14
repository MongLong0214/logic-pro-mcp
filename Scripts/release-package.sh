#!/usr/bin/env bash
set -euo pipefail

source_members=(
  docs/SETUP.md
  Scripts/install-keycmds.sh
  Scripts/uninstall-keycmds.sh
  Scripts/keycmd-preset.plist
  Scripts/LogicProMCP-Scripter.js
  Scripts/logic_bounce.py
  Scripts/logic_bounce_ui.py
  Scripts/logic_ui_jxa.py
  Scripts/logic_input_source.py
  Scripts/logic_variants.py
  Scripts/logic_ui_labels.py
)
if [ "${1:-}" = --list-members ]; then
  printf '%s\n' LogicProMCP ${source_members[@]+"${source_members[@]}"}
  exit 0
fi

release_version="${LOGIC_PRO_MCP_RELEASE_VERSION:-}"
source_sha="${LOGIC_PRO_MCP_RELEASE_SOURCE_SHA:-}"
if ! [[ "$release_version" =~ ^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-((0|[1-9][0-9]*|[0-9A-Za-z-]*[A-Za-z-][0-9A-Za-z-]*)(\.(0|[1-9][0-9]*|[0-9A-Za-z-]*[A-Za-z-][0-9A-Za-z-]*))*))?$ ]]; then
  echo "::error::LOGIC_PRO_MCP_RELEASE_VERSION must be strict vMAJOR.MINOR.PATCH[-prerelease]"
  exit 1
fi
if ! [[ "$source_sha" =~ ^[0-9a-f]{40}$ ]]; then
  echo "::error::LOGIC_PRO_MCP_RELEASE_SOURCE_SHA must be a lowercase 40-character commit SHA"
  exit 1
fi

binary_path="${LOGIC_PRO_MCP_PACKAGE_BINARY:-LogicProMCP}"
binary_dir=$(cd "$(dirname "$binary_path")" && pwd -P)
binary_name=$(basename "$binary_path")
binary_file="$binary_dir/$binary_name"
root_binary="$(pwd -P)/LogicProMCP"

if [ "$binary_name" != "LogicProMCP" ]; then
  echo "::error::Release binary basename must be LogicProMCP (got $binary_name)"
  exit 1
fi

if [ ! -x "$binary_file" ]; then
  echo "::error::Release binary is missing or not executable: $binary_file"
  exit 1
fi

# Read from the binary, never from a flag. "self-signed" only when the signature is valid on every
# architecture and satisfies the project requirement (Scripts/release-sign.sh); "adhoc" only when
# codesign reports an ad-hoc signature. Anything else (unsigned, invalid, another signer) stops here.
cert_sha1="$(openssl x509 -in Scripts/codesign-cert.pem -noout -fingerprint -sha1 | sed 's/.*=//; s/://g' | tr 'A-F' 'a-f')"
project_requirement="identifier \"com.monglong0214.logic-pro-mcp\" and certificate root = H\"$cert_sha1\""
if ! codesign --verify --strict --all-architectures "$binary_file" 2>/dev/null; then
  echo "::error::release binary has no valid signature"
  exit 1
fi
if codesign --verify --all-architectures -R="$project_requirement" "$binary_file" 2>/dev/null; then
  # Meeting an external requirement does not prove the binary declares it
  # as its own stable identity for privacy grants across upgrades.
  archs=$(lipo -archs "$binary_file")
  read -r -a slices <<< "$archs"
  if [ "${#slices[@]}" -eq 0 ]; then
    echo "::error::no architectures to verify"
    exit 1
  fi
  for arch in ${slices[@]+"${slices[@]}"}; do
    if ! actual=$(codesign -d --architecture "$arch" -r- "$binary_file" 2>&1 | grep '^designated') ||
       [ "$actual" != "designated => $project_requirement" ]; then
      echo "::error::unexpected designated requirement for $arch"
      exit 1
    fi
  done
  signing=self-signed
elif codesign -dv "$binary_file" 2>&1 | grep -qx "Signature=adhoc"; then
  signing=adhoc
else
  echo "::error::release binary is signed by neither the project certificate nor ad hoc"
  exit 1
fi

rm -f LogicProMCP-macOS-universal.tar.gz LogicProMCP-macOS-arm64.tar.gz LogicProMCP.mcpb SHA256SUMS.txt RELEASE-METADATA.json
rm -f release-artifacts.sha256

lipo_out=$(lipo -info "$binary_file" 2>/dev/null || true)
if [ -z "$lipo_out" ]; then
  echo "::error::lipo -info $binary_file returned no output"
  exit 1
fi

if echo "$lipo_out" | grep -q "Non-fat file"; then
  arch_field=$(echo "$lipo_out" | sed -E 's/.*architecture: ([a-zA-Z0-9_]+).*/\1/')
  if [ -z "$arch_field" ] || ! echo "$arch_field" | grep -qE '^[a-zA-Z0-9_]+$'; then
    echo "::error::Could not parse architecture from lipo output: $lipo_out"
    exit 1
  fi
  arch_json="[\"$arch_field\"]"
else
  arch_list=$(echo "$lipo_out" | sed -E 's/.*are: //' | tr ' ' '\n' | grep -v '^$' | sed 's/.*/"&"/' | paste -sd, -)
  if [ -z "$arch_list" ]; then
    echo "::error::Could not parse fat-file architectures from lipo output: $lipo_out"
    exit 1
  fi
  arch_json="[$arch_list]"
fi

python3 - "$release_version" "$source_sha" "$arch_json" "$signing" > RELEASE-METADATA.json <<'PY'
import json
import sys

version, source_sha, arch_json, signing = sys.argv[1:]
metadata = {
    "version": version,
    "source_sha": source_sha,
    "signing": signing,
    "architectures": json.loads(arch_json),
}
print(json.dumps(metadata, separators=(",", ":")))
PY

if [ "$binary_file" != "$root_binary" ]; then
  cp "$binary_file" "$root_binary"
  chmod 0755 "$root_binary"
  binary_file="$root_binary"
  binary_dir=$(pwd -P)
fi

# Ship only the declared members, not macOS AppleDouble sidecars carrying
# unauthenticated filesystem metadata alongside those exact source bytes.
COPYFILE_DISABLE=1 tar czf LogicProMCP-macOS-universal.tar.gz \
  -C "$binary_dir" LogicProMCP \
  -C "$PWD" ${source_members[@]+"${source_members[@]}"}

cp LogicProMCP-macOS-universal.tar.gz LogicProMCP-macOS-arm64.tar.gz
shasum -a 256 LogicProMCP-macOS-universal.tar.gz > SHA256SUMS.txt
shasum -a 256 LogicProMCP-macOS-arm64.tar.gz >> SHA256SUMS.txt
binary_sha=$(shasum -a 256 "$binary_file" | awk '{print $1}')
printf '%s  LogicProMCP\n' "$binary_sha" >> SHA256SUMS.txt

# Claude Desktop bundle. Not `mcpb sign`ed: with the project's self-signed certificate,
# `mcpb verify` and `mcpb info` (2.1.2) still report "Not signed", so it would show users nothing.
python3 Scripts/build_mcpb.py --binary "$binary_file" --version "$release_version" --out LogicProMCP.mcpb
mcpb_sha=$(shasum -a 256 LogicProMCP.mcpb | awk '{print $1}')
printf '%s  LogicProMCP.mcpb\n' "$mcpb_sha" >> SHA256SUMS.txt
