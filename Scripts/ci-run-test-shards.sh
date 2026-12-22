#!/usr/bin/env bash
# Run exact serial test shards from the test-build runtime.
# Usage: GATE=build|source-smoke ci-run-test-shards.sh INDEX...
# Called by .github/workflows/ci.yml: test-shards (one index per job) and test-build (source smoke: 0 2).
set -euo pipefail
runtime="$RUNNER_TEMP/test-runtime"
test "$TEST_SHARD_COUNT" = 4
test "$(cat "$runtime/candidate-sha.txt")" = "$GITHUB_SHA"
# Integration runs each of the four shards in its own test-shards job, next to the exact
# release executable. A source PR runs shards 0 and 2 one after another in test-build.
indices=("$@")
if [ "$GATE" = build ]; then
  test "$(cat "$RUNNER_TEMP/release-runtime/candidate-sha.txt")" = "$GITHUB_SHA"
  test "${#indices[@]}" = 1
else
  test "$GATE" = source-smoke
  test "${indices[*]}" = "0 2"
fi

# AX fixtures write checkout-relative Resources. Give each shard a clean
# checkout and scratch directory with the exact locally built runtime.
run_serial_shard() (
  set -euo pipefail
  SHARD=$1
  primary="$GITHUB_WORKSPACE"
  checkout="$RUNNER_TEMP/checkout-$SHARD"
  git worktree add --quiet --detach "$checkout" "$GITHUB_SHA"
  trap 'git -C "$primary" worktree remove --force "$checkout"' EXIT
  cd "$checkout"
  export GITHUB_WORKSPACE="$PWD"
  scratch="$PWD/.build"
  tar -xzf "$runtime/runtime.tar.gz"
  if [ "$GATE" = build ]; then
    mkdir -p .build/release
    cp "$RUNNER_TEMP/release-runtime/LogicProMCP" .build/release/LogicProMCP
    chmod +x .build/release/LogicProMCP
    test -x .build/release/LogicProMCP
  fi
  test "$SHARD" -ge 0
  test "$SHARD" -lt "$TEST_SHARD_COUNT"
  out="$RUNNER_TEMP/test-shard-results/shard-$SHARD"
  xunit_dir="$out/xunit"
  PROFRAW_DIR="$RUNNER_TEMP/logicpromcp-profraw-$SHARD"
  COVERAGE_LOG="$out/test.log"
  export TMPDIR="$RUNNER_TEMP/tmp-$SHARD/"
  mkdir -p "$xunit_dir" "$PROFRAW_DIR" "$TMPDIR"
  triple_debug=$(readlink "$scratch/debug")
  test -x "$scratch/$triple_debug/LogicProMCPPackageTests.xctest/Contents/MacOS/LogicProMCPPackageTests"
  test -x "$scratch/$triple_debug/LogicProMCP"
  swift test list --skip-build --scratch-path "$scratch" > "$RUNNER_TEMP/inventory-$SHARD-raw.txt"
  LC_ALL=C sort "$RUNNER_TEMP/inventory-$SHARD-raw.txt" > "$RUNNER_TEMP/inventory-$SHARD.txt"
  cmp "$runtime/inventory.txt" "$RUNNER_TEMP/inventory-$SHARD.txt"
  test -s "$runtime/shard-$SHARD.txt"
  test -s "$runtime/shard-$SHARD.filter"

  export LLVM_PROFILE_FILE="$PROFRAW_DIR/%m-%p.profraw"
  swift test --skip-build --enable-code-coverage --no-parallel --scratch-path "$scratch" \
    --xunit-output "$xunit_dir/results.xml" --filter "$(cat "$runtime/shard-$SHARD.filter")" \
    2>&1 | tee "$COVERAGE_LOG"
  python3 Scripts/ci-test-shard-manifest.py verify-xunit \
    --expected "$runtime/shard-$SHARD.txt" \
    --xunit-directory "$xunit_dir" \
    --actual "$out/actual-shard-$SHARD.txt" \
    --not-run Tests/not-run-on-hosted.json
  find "$scratch" -type f -path '*/debug/codecov/default.profdata' \
    > "$RUNNER_TEMP/profiles-$SHARD.txt"
  test "$(grep -c . "$RUNNER_TEMP/profiles-$SHARD.txt")" = 1
  cp "$(cat "$RUNNER_TEMP/profiles-$SHARD.txt")" "$out/shard-$SHARD.profdata"
)
failed=0
for index in "${indices[@]}"; do
  # Wait immediately. A separate process keeps errexit active inside
  # the function even though we collect failures to run every shard.
  run_serial_shard "$index" &
  wait "$!" || failed=1
done
test "$failed" = 0
