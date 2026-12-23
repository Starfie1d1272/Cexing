#!/usr/bin/env python3
"""Inspect the fresh unsigned HAP; emit hashes and public identity only."""

import hashlib
import json
import os
import pathlib
import re
import struct
import subprocess
import sys
import tempfile
import zipfile

from abi_contract import PROTOTYPES, check_header, check_source
from go_identity import gvisor_identity, mihomo_identity

hap, report = map(pathlib.Path, sys.argv[1:3])
variant = sys.argv[3] if len(sys.argv) > 3 else "default"
(report / "build-identity.json").unlink(missing_ok=True)
root = pathlib.Path.cwd()
sdk = pathlib.Path(os.environ["OHOS_SDK_HOME"])
readelf = sdk / "native/llvm/bin/llvm-readelf"


def require(condition, message):
    if not condition:
        raise SystemExit("HAP validation failed: " + message)


require(variant in ("default", "no-acl"), "unknown HAP variant")


def sha(data):
    return hashlib.sha256(data).hexdigest()


def metadata(file):
    return json.loads(
        subprocess.check_output(["go", "version", "-m", "-json", str(file)], text=True)
    )


mihomo_pin = mihomo_identity(root / "core")
gvisor_pin = gvisor_identity(root / "core")


def selected(dep):
    replacement = dep.get("Replace")
    if replacement:
        require(
            dep["Path"] == "github.com/metacubex/mihomo"
            and (replacement["Path"], replacement["Version"], replacement.get("Sum"))
            == (mihomo_pin["path"], mihomo_pin["version"], mihomo_pin["sum"]),
            "unexpected Go replacement",
        )
        return (replacement["Path"], replacement["Version"], replacement.get("Sum"))
    return (dep["Path"], dep["Version"], dep.get("Sum"))


def modules(info):
    return {d["Path"]: selected(d) for d in info["Deps"]}


def elf(data, file):
    require(
        data[:6] == b"\x7fELF\x02\x01"
        and struct.unpack_from("<HH", data, 16) == (3, 183),
        str(file) + " is not ARM64 little-endian ELF DYN",
    )
    symbols = subprocess.check_output(
        [str(readelf), "--dyn-syms", str(file)], text=True
    )
    return {
        line.split()[-1].split("@")[0]
        for line in symbols.splitlines()
        if re.match(r"\s*\d+:", line)
        and " UND " not in line
        and re.search(r"\bGLOBAL\b", line)
    }


header = (root / "cexing/entry/libs/arm64-v8a/libmihomo.h").read_text()
try:
    check_source(root)
    check_header(header)
except ValueError as error:
    require(False, str(error))
source = metadata(root / "cexing/entry/libs/arm64-v8a/libmihomo.so")
# Compare all embedded dependency versions AND sums with the selected module graph.
stream = subprocess.check_output(
    ["go", "list", "-m", "-json", "all"], cwd="core", text=True
)
expected, decoder = {}, json.JSONDecoder()
while stream.strip():
    item, end = decoder.raw_decode(stream.lstrip())
    stream = stream.lstrip()[end:]
    if not item.get("Main"):
        expected[item["Path"]] = selected(item)
for name, identity in modules(source).items():
    require(expected.get(name) == identity, "source module mismatch: " + name)
pin = json.loads((root / "scripts/ci/toolchain.json").read_text())
require(source["GoVersion"] == "go" + pin["go"], "Go compiler version")
settings = {s["Key"]: s["Value"] for s in source["Settings"]}
for key, value in {
    "GOOS": "android",
    "GOARCH": "arm64",
    "CGO_ENABLED": "1",
    "-buildmode": "c-shared",
    "-trimpath": "true",
}.items():
    require(settings.get(key) == value, "Go build setting " + key)
require(
    set(settings.get("-tags", "").split(","))
    == {"netgo", "ohos", "cmfa", "with_gvisor"},
    "platform tags",
)
core_record = json.loads(
    (root / "cexing/entry/libs/arm64-v8a/core-build.json").read_text()
)
require(core_record.get("schemaVersion") == 2, "core build record schema")
require(core_record.get("mihomo") == mihomo_pin, "core build upstream identity")
patch_manifest_path = "scripts/ci/core-patches.json"
patch_manifest = json.loads((root / patch_manifest_path).read_text())
require(
    patch_manifest.get("schema") == 1
    and isinstance(patch_manifest.get("patches"), list)
    and patch_manifest["patches"]
    and isinstance(patch_manifest.get("fixedInputs"), list),
    "core patch manifest",
)
expected_patches = {}
for item in patch_manifest["patches"]:
    require(
        isinstance(item, dict)
        and isinstance(item.get("name"), str)
        and item["name"] not in expected_patches
        and isinstance(item.get("module"), str)
        and isinstance(item.get("patch"), str)
        and isinstance(item.get("files"), list)
        and all(isinstance(name, str) and name for name in item["files"]),
        "core patch manifest entry",
    )
    upstream = {
        "github.com/metacubex/mihomo": mihomo_pin,
        "github.com/metacubex/gvisor": gvisor_pin,
    }.get(item["module"])
    require(upstream is not None, "unknown core patch module: " + item["module"])
    expected_patches[item["name"]] = (
        upstream,
        item["patch"],
        set(item["files"]),
    )
require(
    set(core_record.get("patches", {})) == set(expected_patches),
    "core build patch set",
)
for name, (upstream, patch, files) in expected_patches.items():
    record = core_record["patches"][name]
    require(record.get("upstream") == upstream, name + " upstream identity")
    require(record.get("patch") == patch, name + " patch path")
    require(
        record.get("patchSha256") == sha((root / patch).read_bytes()),
        name + " patch identity",
    )
    require(set(record.get("files", {})) == files, name + " source set")
require(
    core_record["librarySha256"]
    == sha((root / "cexing/entry/libs/arm64-v8a/libmihomo.so").read_bytes()),
    "core build record fresh library identity",
)
require(
    core_record["headerSha256"]
    == sha((root / "cexing/entry/libs/arm64-v8a/libmihomo.h").read_bytes()),
    "core build record ABI header identity",
)
go_inputs = {
    file.relative_to(root).as_posix()
    for file in (root / "core").rglob("*.go")
    if not file.name.endswith("_test.go")
    and "third_party" not in file.relative_to(root / "core").parts
}
require(
    go_inputs
    == {
        name
        for name in core_record["inputs"]
        if name.startswith("core/") and name.endswith(".go")
    },
    "Core production Go source set changed; rebuild core",
)
require(
    all(
        digest == sha((root / name).read_bytes())
        for name, digest in core_record["inputs"].items()
    ),
    "Core build inputs changed; rebuild core",
)
entries = []
with zipfile.ZipFile(hap) as archive, tempfile.TemporaryDirectory() as directory:
    names = archive.namelist()
    require(len(names) == len(set(names)), "duplicate ZIP paths")
    require(archive.testzip() is None, "ZIP CRC")
    for entry in archive.infolist():
        p = pathlib.PurePosixPath(entry.filename)
        require(
            not p.is_absolute() and ".." not in p.parts and "\\" not in entry.filename,
            "unsafe ZIP path",
        )
        require(not entry.flag_bits & 1, "encrypted ZIP entry")
        require((entry.external_attr >> 16) & 0o170000 != 0o120000, "ZIP symlink")
        require(
            not re.search(r"\.(p12|pfx|p7b|cer|pem|key|jks)$", entry.filename, re.I),
            "credential-shaped ZIP entry",
        )
        data = archive.read(entry)
        if data.startswith(b"-----BEGIN ") and b"PRIVATE KEY-----" in data[:100]:
            raise SystemExit("HAP validation failed: private key (value withheld)")
        entries.append(
            {"path": entry.filename, "bytes": len(data), "sha256": sha(data)}
        )
    module = json.loads(archive.read("module.json"))
    source_manifest = json.loads(
        (root / "cexing/entry/src/main/module.json5").read_text()
    )["module"]
    request_permissions = [
        item["name"] for item in module["module"].get("requestPermissions", [])
    ]
    expected_permissions = [
        item["name"] for item in source_manifest["requestPermissions"]
    ]
    acl = "ohos.permission.KEEP_BACKGROUND_RUNNING_SYSTEM"
    modes = next(
        a["backgroundModes"]
        for a in module["module"]["abilities"]
        if a["name"] == "EntryAbility"
    )
    require(
        sorted(request_permissions)
        == sorted(
            name for name in expected_permissions if variant == "default" or name != acl
        )
        and (acl in request_permissions) == (variant == "default")
        and sorted(modes)
        == (
            ["dataTransfer", "taskKeeping"]
            if variant == "default"
            else ["dataTransfer"]
        ),
        "manifest permission/background mode identity: " + variant,
    )
    app = json.loads((root / "cexing/AppScope/app.json5").read_text())["app"]
    for field in ["bundleName", "versionCode", "versionName", "buildVersion"]:
        require(module["app"][field] == app[field], "app identity: " + field)
    require(module["app"]["compileSdkVersion"] == pin["sdk"], "packaged SDK identity")
    for name in ["libmihomo.so", "libentry.so", "libc++_shared.so"]:
        data = archive.read("libs/arm64-v8a/" + name)
        file = pathlib.Path(directory) / name
        file.write_bytes(data)
        symbols = elf(data, file)
        if name != "libmihomo.so":
            native = (
                root
                / "cexing/entry/build/default/intermediates/cmake/default/obj/arm64-v8a"
                / name
            )
            stripped_native = pathlib.Path(directory) / ("fresh-" + name)
            subprocess.check_call(
                [
                    str(sdk / "native/llvm/bin/llvm-strip"),
                    "--strip-all",
                    "-o",
                    str(stripped_native),
                    str(native),
                ]
            )
            require(
                stripped_native.read_bytes() == data,
                "packaged native library differs from fresh CMake output: " + name,
            )
        if name == "libmihomo.so":
            require(set(PROTOTYPES) <= symbols, "four production C ABI exports")
            packaged = metadata(file)
            require(packaged == source, "packaged Go identity differs from fresh core")
            # Hvigor strips the native library. Compare the complete ELF after the same strip operation.
            stripped = pathlib.Path(directory) / "fresh.so"
            stripped.write_bytes(
                (root / "cexing/entry/libs/arm64-v8a/libmihomo.so").read_bytes()
            )
            subprocess.check_call(
                [str(sdk / "native/llvm/bin/llvm-strip"), "--strip-all", str(stripped)]
            )
            require(
                sha(stripped.read_bytes()) == sha(data),
                "packaged core is not the freshly built/stripped ELF",
            )
    # Every rawfile is checked; the packaged rawfile set must match tracked,
    # fixed GeoIP, third-party notices and the reviewed Zashboard manifest exactly.
    raw = root / "cexing/entry/src/main/resources/rawfile"
    expected_raw = {}

    def expect_raw(name, label, data):
        require(name not in expected_raw, "duplicate expected raw resource: " + name)
        expected_raw[name] = (label, data)

    tracked_raw = subprocess.check_output(
        ["git", "ls-files", "-z", "--", "cexing/entry/src/main/resources/rawfile"],
        cwd=root,
        text=True,
    ).split("\0")
    for rel in tracked_raw:
        if not rel:
            continue
        file = root / rel
        require(file.is_file(), "tracked raw resource missing: " + rel)
        expect_raw(
            "resources/rawfile/" + file.relative_to(raw).as_posix(),
            "tracked raw resource",
            file.read_bytes(),
        )
    rule_manifest_path = "core/rulecatalog/data/mrs/manifest.json"
    rule_manifest_bytes = (root / rule_manifest_path).read_bytes()
    notice_dir = "resources/rawfile/geodata-notices/"
    expect_raw(
        notice_dir + "NOTICE.md",
        "offline GeoData notice",
        (root / "third_party/routing-rules/NOTICE.md").read_bytes(),
    )
    expect_raw(
        notice_dir + "licenses/gaoyifan-MIT.txt",
        "CN input license",
        (root / "third_party/geodata-candidate/inputs/gaoyifan-LICENSE").read_bytes(),
    )
    for file in sorted((root / "third_party/routing-rules").rglob("*")):
        if file.is_file():
            expect_raw(
                "resources/rawfile/routing-rules/"
                + file.relative_to(root / "third_party/routing-rules").as_posix(),
                "bundled routing rule notice",
                file.read_bytes(),
            )
    expect_raw(
        "resources/rawfile/routing-rules/mrs-manifest.json",
        "offline MRS manifest",
        rule_manifest_bytes,
    )
    zashboard_manifest_bytes = (
        root / "third_party/zashboard/manifest.json"
    ).read_bytes()
    zashboard_manifest = json.loads(zashboard_manifest_bytes)
    require(
        zashboard_manifest.get("schema") == 1
        and isinstance(zashboard_manifest.get("files"), list),
        "Zashboard asset manifest",
    )
    for item in zashboard_manifest["files"]:
        require(
            isinstance(item, dict)
            and isinstance(item.get("path"), str)
            and item["path"]
            and item["path"] != "manifest.json"
            and ".." not in pathlib.PurePosixPath(item["path"]).parts
            and not item["path"].startswith("/")
            and isinstance(item.get("size"), int)
            and isinstance(item.get("sha256"), str),
            "Zashboard asset manifest entry",
        )
        raw_zashboard = raw / "zashboard" / item["path"]
        require(raw_zashboard.is_file(), "Zashboard raw asset missing: " + item["path"])
        data = raw_zashboard.read_bytes()
        require(
            len(data) == item["size"] and sha(data) == item["sha256"],
            "Zashboard manifest mismatch: " + item["path"],
        )
        expect_raw(
            "resources/rawfile/zashboard/" + item["path"], "Zashboard asset", data
        )
    expect_raw(
        "resources/rawfile/zashboard/manifest.json",
        "Zashboard manifest",
        zashboard_manifest_bytes,
    )
    packaged_raw = {name for name in names if name.startswith("resources/rawfile/")}
    require(
        not [
            n for n in names if pathlib.PurePosixPath(n).name.casefold() == "model.bin"
        ],
        "unexpected bundled Model.bin in HAP",
    )
    missing_raw = sorted(set(expected_raw) - packaged_raw)
    extra_raw = sorted(packaged_raw - set(expected_raw))
    require(
        not missing_raw and not extra_raw,
        "raw resource mismatch: missing="
        + str(missing_raw)
        + " extra="
        + str(extra_raw),
    )
    for name, (label, data) in sorted(expected_raw.items()):
        require(archive.read(name) == data, label + ": " + name)
    rule_assets = json.loads(rule_manifest_bytes)
    require(len(rule_assets) == 9, "Incomplete fixed offline rule set")
    for name, asset in rule_assets.items():
        path = "core/rulecatalog/data/mrs/" + name + ".mrs"
        data = (root / path).read_bytes()
        require(
            len(data) == asset["bytes"] and sha(data) == asset["sha256"],
            "Malformed fixed MRS: " + name,
        )
        require(
            core_record["inputs"].get(path) == asset["sha256"],
            "Unbound offline core input: " + name,
        )
    geodata = {
        "policy": "fixed-mrs",
        "manifestSha256": sha(rule_manifest_bytes),
        "rules": rule_assets,
    }

report.mkdir(parents=True, exist_ok=True)
identity = {
    "schemaVersion": 1,
    "commit": subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip(),
    "tree": subprocess.check_output(
        ["git", "rev-parse", "HEAD^{tree}"], text=True
    ).strip(),
    "toolchain": pin,
    "nativeTools": {
        name: sha((sdk / "native/llvm/bin" / name).read_bytes())
        for name in ["aarch64-unknown-linux-ohos-clang", "llvm-strip", "llvm-readelf"]
    },
    "app": {
        k: app[k] for k in ["bundleName", "versionCode", "versionName", "buildVersion"]
    },
    "hapSha256": sha(hap.read_bytes()),
    "hapVariant": variant,
    "freshCoreSha256": sha(
        (root / "cexing/entry/libs/arm64-v8a/libmihomo.so").read_bytes()
    ),
    "core": source,
    "coreBuild": core_record,
    "geodata": geodata,
    "inputs": {
        file: sha((root / file).read_bytes())
        for file in json.loads(
            (root / "third_party/routing-rules/mrs-sources.json").read_text()
        )
        + patch_manifest["fixedInputs"]
        + [item["patch"] for item in patch_manifest["patches"]]
        + [
            patch_manifest_path,
            "scripts/build-hap.sh",
            "scripts/build-core.sh",
            "scripts/env.sh",
            "cexing/entry/oh-package-lock.json5",
            "scripts/ci/package-lock.json",
            "scripts/ci/toolchain.json",
            "scripts/ci/sdk-download.json",
            "scripts/ci/setup-clt.py",
            "scripts/ci/go-download-cache.sh",
            "third_party/routing-rules/mrs-sources.json",
            "scripts/ci/hvigor-wrapper/package-lock.json",
            ".github/workflows/full.yml",
        ]
    },
    "entries": entries,
    "signed": False,
    "deviceValidated": False,
    "distributionApproved": False,
}
if os.environ.get("GITHUB_ACTIONS") == "true":
    require(
        identity["commit"] == os.environ["GITHUB_SHA"],
        "GitHub build commit differs from checkout",
    )
    identity["github"] = {
        key: os.environ[key]
        for key in [
            "GITHUB_REPOSITORY",
            "GITHUB_RUN_ID",
            "GITHUB_RUN_ATTEMPT",
            "GITHUB_SHA",
        ]
    }
if os.environ.get("CI_SDK_PROVENANCE"):
    identity["sdkProvenance"] = json.loads(
        pathlib.Path(os.environ["CI_SDK_PROVENANCE"]).read_text()
    )
# Keep optional host overlay paths out of public build evidence.
identity["core"]["Settings"] = [s for s in source["Settings"] if s["Key"] != "-overlay"]
(report / "build-identity.json").write_text(json.dumps(identity, indent=2) + "\n")
print(
    "PASS: unsigned HAP CRC, fresh native identity, ARM64/C ABI, app versions and all raw resource hashes"
)
