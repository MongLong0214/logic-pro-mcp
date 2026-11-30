#!/usr/bin/env bash
# One resumable command for the whole release. See "Releasing" in CONTRIBUTING.md and the stage
# list in Scripts/release_pipeline.py.
#   Scripts/release-pipeline.sh vX.Y.Z [--from STAGE] [--until STAGE] [--dry-run]
set -euo pipefail
exec python3 "$(cd "$(dirname "$0")" && pwd -P)/release_pipeline.py" "$@"
