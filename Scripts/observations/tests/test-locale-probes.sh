#!/bin/bash
# Compile both AX entry points without running them. Only the offline fixture executes.
set -euo pipefail
cd "$(dirname "$0")/.."
scratch=$(mktemp -d "${TMPDIR:-/tmp}/locale-probes.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
# Run each real entry point up to its first AX call, substituting only process
# discovery and the application path. No AX requests reach the computer.
sed -e 's/NSRunningApplication/FixtureApplication/g' \
    -e 's|"/Applications/Logic Pro.app"|CommandLine.arguments[1]|' \
    locale_probe_identity.swift > "$scratch/Identity.swift"
cat > "$scratch/FixtureApplication.swift" <<'SWIFT'
import Foundation
struct FixtureApplication {
    let isTerminated = false
    let processIdentifier = Int32(CommandLine.arguments[2])!
    let launchDate: Date? = Date()
    let bundleIdentifier: String? = "com.apple.logic10"
    let bundleURL: URL? = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    var executableURL: URL? { bundleURL?.appendingPathComponent("Contents/MacOS/fixture") }
    static func runningApplications(withBundleIdentifier: String) -> [Self] { [Self()] }
}
SWIFT
for kind in census nav; do
  mkdir "$scratch/$kind"
  ln -s "$PWD/locale-$kind.swift" "$scratch/$kind/main.swift"
  sources=("$scratch/$kind/main.swift" locale_probe_identity.swift)
  if [[ $kind == nav ]]; then sources+=(locale_surface_identity.swift); fi
  swiftc -typecheck "${sources[@]}"
  sed '/^let ax = AXUIElementCreateApplication/,$d' "locale-$kind.swift" > "$scratch/main.swift"
  fixture_sources=("$scratch/main.swift" "$scratch/Identity.swift" "$scratch/FixtureApplication.swift")
  if [[ $kind == nav ]]; then fixture_sources+=(locale_surface_identity.swift); fi
  swiftc "${fixture_sources[@]}" -o "$scratch/$kind-start"
done
swiftc tests/LocaleProbeTests.swift locale_probe_identity.swift locale_surface_identity.swift -o "$scratch/fixture"
"$scratch/fixture" "$scratch/census-start" "$scratch/nav-start"
