#!/usr/bin/env bash
# 构建 HAP(未签名) — 用法: bash scripts/build-hap.sh [release]
set -e
VARIANT="${VARIANT:-default}"
case "$VARIANT" in
  default|no-acl) export VARIANT ;;
  *) echo "[build-hap] Unsupported variant: $VARIANT" >&2; exit 2 ;;
esac
source "$(dirname "$0")/env.sh"
python3 "$REPO_ROOT/scripts/update-routing-rules.py" --verify --prepare-notices
bash "$REPO_ROOT/scripts/ci/prepare-zashboard.sh"
[ -f "$PROJECT_ROOT/entry/src/main/resources/rawfile/geodata/geoip.metadb" ] || {
  echo '[build-hap] Missing GeoIP snapshot; run bash scripts/prepare-geodata.sh first' >&2
  exit 1
}
# GeoData notices and license texts are part of the HAP; rebuild from current sources each build.
GEODATA_NOTICES="$PROJECT_ROOT/entry/src/main/resources/rawfile/geodata-notices"
rm -rf "$GEODATA_NOTICES"
mkdir -p "$GEODATA_NOTICES"
cp -R "$REPO_ROOT/third_party/geodata/." "$GEODATA_NOTICES/"
cd "$PROJECT_ROOT"
# This entry owns the single required clean for both direct builds and Full.
python3 "$REPO_ROOT/scripts/ci/timed.py" hvigor-clean hvigorw clean --no-daemon
MODE="${1:-debug}"
if [ "$MODE" = "release" ]; then
  hvigorw assembleHap -p buildMode=release --no-daemon
else
  hvigorw assembleHap --no-daemon
fi
HAP="$PROJECT_ROOT/entry/build/default/outputs/default/entry-default-unsigned.hap"
python3 "$REPO_ROOT/scripts/zashboard-assets.py" verify "$HAP"
if [ "$VARIANT" = no-acl ]; then
  mv "$HAP" "${HAP%entry-default-unsigned.hap}entry-no-acl-unsigned.hap"
  HAP="${HAP%entry-default-unsigned.hap}entry-no-acl-unsigned.hap"
fi
ls -lh "$HAP"
