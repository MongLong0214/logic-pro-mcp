#!/bin/bash
# Reverify 2026-09-09-no-attribute-value-anywhere-carries-a-track-colour.
#
# The record's claim is an ABSENCE, so the probe must be able to find something before its silence
# means anything. It reports the element count too, and this refuses a run that visited implausibly
# few — a sweep that reached nothing would otherwise report "no colour" and read as a confirmation.
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 2
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT

swiftc -O Scripts/livekit/ax_colour_value_sweep.swift -o "$WORK/sweep" 2>"$WORK/build.err" || {
  echo "REVERIFY FAIL: the sweep probe did not compile"; cat "$WORK/build.err"; exit 1; }
"$WORK/sweep" > "$WORK/out.txt" 2>&1 || {
  echo "REVERIFY INCONCLUSIVE: the sweep could not read the application"; cat "$WORK/out.txt"; exit 1; }

# Require exactly one numeric reading per counter. Missing evidence cannot
# establish absence, even when the rest of the tree was large enough.
count() {
  awk -v label="$1" 'NF {
    value = $NF
    $NF = ""
    if ($0 == label " ") {
      if (value !~ /^(0|[1-9][0-9]*)$/ || ++seen != 1) exit 1
      print value
    }
  } END { if (seen != 1) exit 1 }' "$WORK/out.txt"
}

if ! VISITED=$(count "elements visited") ||
   ! HEADERS=$(count "project track headers") ||
   ! UNREADABLE=$(count "child lists unreadable") ||
   ! TRUNCATED=$(count "subtrees truncated") ||
   ! FAILED=$(count "attribute reads failed") ||
   ! TEXT=$(count "values mentioning colour") ||
   ! PALETTE=$(count "palette window labels") ||
   ! EXTRA=$(count "additional colour candidates") ||
   ! COLLECTIONS=$(count "collection colour candidates") ||
   ! CGCOLOR=$(count "attributes of CGColor type"); then
  echo "REVERIFY INCONCLUSIVE: missing or malformed sweep counts"
  exit 1
fi
if [ "$CGCOLOR" != 0 ]; then
  echo "REVERIFY FAIL: $CGCOLOR attribute(s) of CGColor type found"
  exit 1
fi
if [ "$COLLECTIONS" != 0 ]; then
  echo "REVERIFY INCONCLUSIVE: $COLLECTIONS collection(s) contain possible colour evidence"
  exit 1
fi
if [ "$EXTRA" != 0 ]; then
  echo "REVERIFY INCONCLUSIVE: $EXTRA native or attributed colour candidate(s) require inspection"
  exit 1
fi
if [ "$HEADERS" = 0 ]; then
  echo "REVERIFY INCONCLUSIVE: no track headers reached in a saved project window"
  exit 1
fi
if [ "$VISITED" -lt 200 ] || [ "$UNREADABLE" != 0 ] || [ "$TRUNCATED" != 0 ] || [ "$FAILED" != 0 ]; then
  echo "REVERIFY INCONCLUSIVE: $VISITED elements, $UNREADABLE unreadable child lists, $TRUNCATED truncated subtrees, $FAILED failed attribute reads"
  exit 1
fi
if [ "$TEXT" != "$PALETTE" ] || { [ "$PALETTE" != 0 ] && [ "$PALETTE" != 2 ]; }; then
  echo "REVERIFY INCONCLUSIVE: $TEXT colour mentions, $PALETTE palette window labels"
  exit 1
fi
echo "REVERIFY PASS — $VISITED elements, project track headers reached: $HEADERS, no colour type or unexplained colour text"
