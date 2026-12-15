#!/bin/bash
# Re-run the census behind a locale's navigation-free records and say whether Logic still shows
# the same strings. ADR-019 D7 contract: exit 0 the records still hold, 1 they do not, 2 a
# precondition was not met (Logic not running, wrong locale, no record to compare against).
#
#   Scripts/observations/locale-census.sh <locale> --record <record-id>
#   Scripts/observations/locale-census.sh <locale> --dump     # also print the fresh census path
#
# It reads and never actuates. Disagreement is reported per surface with the strings that appeared
# and disappeared, because "the labels moved" is only actionable if it says which.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
[ "$#" -gt 0 ] || { echo "usage: $0 <locale> [--record ID] [--dump]"; exit 2; }
exec python3 "$HERE/label-census.py" compare "$@"
