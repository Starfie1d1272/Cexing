#!/usr/bin/env bash
# Build fixed GeoIP data (geoip.metadb); domain rules are compiled into core.
set -euo pipefail
source "$(dirname "$0")/env.sh"
python3 "$REPO_ROOT/scripts/ci/prepare-geodata.py"
