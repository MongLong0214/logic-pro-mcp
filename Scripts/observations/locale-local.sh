#!/bin/bash
# From the Aqua session, prepare one stamped binary and check the selected
# languages in disposable worktrees. No drift agent, commits or publication.
set -euo pipefail
cd "$(dirname "$0")/../.."
case "${1:-}" in
  en-US) locales=(en-US) ;;
  remaining) locales=(ja-JP de-DE es-ES fr-FR it-IT pt-BR zh-CN zh-TW ko-KR) ;;
  *) echo "usage: $0 en-US|remaining" >&2; exit 2 ;;
esac
unset LPM_CAMPAIGN_PLAN LPM_CAMPAIGN_REPO LPM_OBSERVATIONS_DIR LPM_LIVE_LOCK_INHERITED
: "${LPM_LIVE_LOCK:?Run under the coordinator with its absolute live lock}"
# Only scripts can differ from HEAD. Never stamp uncommitted product changes.
changes=$(git status --porcelain -uall -- . ':(exclude)Scripts')
if [ -n "$changes" ]; then echo "$changes" >&2; exit 1; fi
stamp=$(mktemp)
trap 'rm -f "$stamp"' EXIT
head=$(git rev-parse HEAD)
printf '%s' "$head" > "$stamp"
swift build -c release -j 4 --product LogicProMCP --force-resolved-versions \
    -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __lpm_commit -Xlinker "$stamp"
# A missing pair starts a first reading. Reject malformed or incomplete inputs up front.
python3 -B - "${locales[@]}" <<'PY'
import sys
sys.path.insert(0, 'Scripts/observations')
from locale_campaign import Campaign
missing = []
for locale in sys.argv[1:]:
    campaign = Campaign(locale, local=True, push=False)
    _, _, reason = campaign.atlas_inputs()
    if reason:
        missing.append(reason)
    if campaign.atlas_directory:
        campaign.atlas_directory.cleanup()
if missing:
    sys.exit("\n".join(missing))
PY
status=0
for locale in "${locales[@]}"; do
    if Scripts/observations/locale-campaign.sh "$locale" --navigate --local-check; then
        continue
    else
        rc=$?
        [ "$rc" = 10 ] || exit "$rc"
        status=10
    fi
done
exit "$status"
