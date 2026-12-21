#!/usr/bin/env python3
"""Build fixed GeoIP inputs and record their exact identities."""

import hashlib
import json
import pathlib
import shutil
import subprocess
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[2]
DIST = ROOT / "cexing/dist"
OUT = ROOT / "cexing/entry/src/main/resources/rawfile/geodata"
GEOIP_SOURCE_SHA = "02ec4566b23662b3508b481c4a35136fa9d2b56436775dd87a0c11860f89b001"
GEOIP_SHA = "378a5083bde959a7c487f2c8f2dcd439bad5a48a23142f1f1d4e194d511f67c5"
HTTPDNS_SOURCE_SHA = "1f22f942384e2f71ead423d3fbd02703734c17f93762975d74556ebcade89b86"


def sha(path):
    with path.open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


def require(condition, message):
    if not condition:
        raise SystemExit(message)


(DIST / "geodata-identity.json").unlink(missing_ok=True)
with tempfile.TemporaryDirectory() as temporary:
    work = pathlib.Path(temporary)
    require(
        sha(ROOT / "third_party/geodata/sources/HTTPDNS.Block.list")
        == HTTPDNS_SOURCE_SHA,
        "HTTPDNS source digest mismatch",
    )
    subprocess.run(
        [
            "bash",
            str(ROOT / "third_party/geodata-candidate/build.sh"),
            str(work / "ip"),
        ],
        check=True,
    )
    ip_input, ip = work / "ip/geoip.dat", work / "ip/geoip.metadb"
    require(
        sha(ip_input) == GEOIP_SOURCE_SHA and sha(ip) == GEOIP_SHA,
        "GeoIP fixed build digest mismatch",
    )
    OUT.mkdir(parents=True, exist_ok=True)
    (OUT / "geosite.dat").unlink(missing_ok=True)
    inputs = DIST / "geodata-inputs"
    inputs.mkdir(parents=True, exist_ok=True)
    (inputs / "geosite.dat").unlink(missing_ok=True)
    for src, dest in [
        (ip, OUT / "geoip.metadb"),
        (ip_input, inputs / "geoip.dat"),
    ]:
        pending = dest.with_name(dest.name + ".pending")
        shutil.copyfile(src, pending)
        pending.replace(dest)
    identity = {
        "policy": "fixed-source",
        "repository": "Cexing",
        "expectedSha256": GEOIP_SHA,
        "downloadedSha256": sha(ip),
        "bytes": ip.stat().st_size,
        "geoipSource": {"sha256": GEOIP_SOURCE_SHA, "bytes": ip_input.stat().st_size},
    }
    (DIST / "geodata-identity.json").write_text(json.dumps(identity, indent=2) + "\n")
print("PASS: fixed GeoIP inputs built and verified")
