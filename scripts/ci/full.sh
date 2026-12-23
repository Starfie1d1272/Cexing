#!/usr/bin/env bash
# Run only in a trusted clean checkout with an authorized official SDK.
set -euo pipefail
cd "$(dirname "$0")/../.."
if [ -n "$(git status --porcelain --untracked-files=normal)" ]; then
  echo 'Full requires a clean committed checkout so its recorded tree matches all inputs' >&2
  exit 1
fi
# Clear old success before any toolchain preflight; failure never inherits a HAP.
rm -rf cexing/dist/ci
rm -f cexing/entry/build/default/outputs/default/entry-default-unsigned.hap
source scripts/env.sh
python3 scripts/ci/check-toolchain.py
python3 scripts/update-routing-rules.py --verify
node scripts/ci/source-check.cjs
python3 scripts/ci/test-private-stderr.py
python3 scripts/ci/test-release.py
if [ -f third_party/zashboard/source.json ]; then
  python3 scripts/ci/timed.py zashboard bash scripts/ci/prepare-zashboard.sh
fi
CI_BUILD_ROOT="$(mktemp -d)"
trap 'chmod -R u+w "$CI_BUILD_ROOT"; rm -rf "$CI_BUILD_ROOT"' EXIT
export GOMODCACHE="$CI_BUILD_ROOT/mod" GOCACHE="$CI_BUILD_ROOT/go-build"
export GOTOOLCHAIN=local GOFLAGS=-mod=readonly
export HVIGOR_USER_HOME="$CI_BUILD_ROOT/hvigor"
export npm_config_cache="$CI_BUILD_ROOT/npm"
source scripts/ci/go-download-cache.sh
ci_seed_go_download_cache
# Optional seed is ONLY public wrapper/tools; never copy accounts or settings.
if [ -n "${CI_HVIGOR_WRAPPER_TOOLS:-}" ]; then
  mkdir -p "$HVIGOR_USER_HOME/wrapper"
  cp -R "$CI_HVIGOR_WRAPPER_TOOLS" "$HVIGOR_USER_HOME/wrapper/tools"
else
  # The vendor wrapper logs its pin but invokes floating `npm install pnpm`.
  # Seed that public tool with an integrity lock, without modifying the SDK.
  WRAPPER_PNPM="$(python3 -c 'import json; print(json.load(open("scripts/ci/toolchain.json"))["pnpm"])')"
  WRAPPER_TOOLS="$HVIGOR_USER_HOME/wrapper/tools/$WRAPPER_PNPM"
  mkdir -p "$WRAPPER_TOOLS"
  cp scripts/ci/hvigor-wrapper/package*.json "$WRAPPER_TOOLS/"
  python3 scripts/ci/timed.py wrapper-pnpm npm ci --prefix "$WRAPPER_TOOLS" --ignore-scripts --no-audit --no-fund
fi
python3 scripts/ci/timed.py go-download bash -c 'cd core && go mod download && go mod verify'
ci_save_go_download_cache
python3 scripts/ci/timed.py license-inventory python3 scripts/ci/license-inventory.py "$CI_BUILD_ROOT/GO-NOTICES.txt" > "$CI_BUILD_ROOT/licenses.json"
for test in scripts/test-*.cjs; do node "$test"; done
python3 scripts/ci/timed.py ohpm bash -c 'cd cexing && "$CLT_ROOT/ohpm/bin/ohpm" install'
python3 scripts/ci/timed.py mihomo-smart bash scripts/build-core.sh
(cd core && go mod verify)
python3 scripts/ci/timed.py geoip bash scripts/prepare-geodata.sh
python3 scripts/ci/timed.py napi-arkts-hap env VARIANT=default bash scripts/build-hap.sh
HAP=cexing/entry/build/default/outputs/default/entry-default-unsigned.hap
REPORT=cexing/dist/ci
python3 scripts/ci/timed.py hap-validation python3 scripts/ci/verify-hap.py "$HAP" "$REPORT"
python3 tests/smart/hap_gate.py
python3 tests/smart/source_gate.py
cp "$HAP" "$REPORT/entry-default-unsigned.hap"
python3 scripts/ci/timed.py napi-arkts-hap-no-acl env VARIANT=no-acl bash scripts/build-hap.sh
NO_ACL_HAP="${HAP%entry-default-unsigned.hap}entry-no-acl-unsigned.hap"
python3 scripts/ci/timed.py hap-validation-no-acl python3 scripts/ci/verify-hap.py "$NO_ACL_HAP" "$CI_BUILD_ROOT/no-acl" no-acl
cp "$NO_ACL_HAP" "$REPORT/entry-no-acl-unsigned.hap"
python3 - "$REPORT" "$CI_BUILD_ROOT/no-acl" <<'PYCODE'
import json, pathlib, sys
default_path, compat_path = [pathlib.Path(path) / "build-identity.json" for path in sys.argv[1:]]
default, compat = [json.loads(path.read_text()) for path in (default_path, compat_path)]
shared = {k: v for k, v in default.items() if k not in ("hapVariant", "hapSha256", "entries")}
if shared != {k: v for k, v in compat.items() if k not in ("hapVariant", "hapSha256", "entries")}:
    raise SystemExit("HAP variants have different source/build inputs")
def native_files(identity):
    return [e for e in identity["entries"] if e["path"].startswith("libs/")]
if sorted(native_files(default), key=lambda e: e["path"]) != sorted(native_files(compat), key=lambda e: e["path"]):
    raise SystemExit("HAP variants have different native libraries")
default["hapArtifacts"] = {
    "entry-default-unsigned.hap": default["hapSha256"],
    "entry-no-acl-unsigned.hap": compat["hapSha256"],
}
default_path.write_text(json.dumps(default, indent=2) + "\n")
PYCODE
python3 scripts/ci/check-toolchain.py --after-build
cp "$CI_BUILD_ROOT/licenses.json" "$REPORT/module-notices.json"
cp "$CI_BUILD_ROOT/GO-NOTICES.txt" "$REPORT/GO-NOTICES.txt"
if [ -n "$(git status --porcelain --untracked-files=normal)" ]; then
  echo 'Full changed tracked inputs or generated untracked files; review before accepting identity' >&2
  exit 1
fi
echo "PASS: Full unsigned build; reports in $REPORT; no signing, publishing or device operations"
