#!/usr/bin/env bash
# Run Go module verification, shared core patch preparation, controller contracts and all Go tests in an isolated cache.
set -euo pipefail
cd "$(dirname "$0")/.."
bash scripts/test-smart-loader.sh
SMART_TEST_CACHE="$(mktemp -d)"
trap 'chmod -R u+w "$SMART_TEST_CACHE"; rm -rf "$SMART_TEST_CACHE"' EXIT
export GOMODCACHE="$SMART_TEST_CACHE/mod" GOFLAGS=-mod=readonly
source scripts/ci/go-download-cache.sh
ci_seed_go_download_cache
cd core
go mod download
go mod verify
ci_save_go_download_cache
python3 ../scripts/ci/prepare-core-patches.py "$GOMODCACHE"
python3 ../scripts/ci/check-controller-contract.py
python3 ../scripts/ci/test-controller-contract.py
go test ./... -count=1
python3 ../scripts/ci/prepare-core-patches.py "$GOMODCACHE" restore
go mod verify
