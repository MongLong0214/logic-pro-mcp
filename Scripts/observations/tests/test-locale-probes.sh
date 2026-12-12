#!/bin/bash
# Compile both AX entry points without running them. Only the offline fixture executes.
set -euo pipefail
cd "$(dirname "$0")/.."
scratch=$(mktemp -d "${TMPDIR:-/tmp}/locale-probes.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
for kind in census nav; do
  mkdir "$scratch/$kind"
  ln -s "$PWD/locale-$kind.swift" "$scratch/$kind/main.swift"
  sources=("$scratch/$kind/main.swift" locale_probe_identity.swift)
  if [[ $kind == nav ]]; then sources+=(locale_surface_identity.swift); fi
  swiftc -typecheck "${sources[@]}"
done
swiftc tests/LocaleProbeTests.swift locale_probe_identity.swift locale_surface_identity.swift -o "$scratch/fixture"
"$scratch/fixture"
