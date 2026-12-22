#!/usr/bin/env python3
"""Apply, record and restore reviewed core patches in an isolated module cache."""

import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import zipfile

from go_identity import gvisor_identity, mihomo_identity, module_identity

ROOT = Path(__file__).resolve().parents[2]
CORE = ROOT / "core"
STATE = ".cexing-core-patch-state.json"
PATCHES = [
    {
        "name": "alphaCompat",
        "module": "github.com/metacubex/mihomo",
        "patch": "core/patches/mihomo-alpha-compat.patch",
        "files": ["adapter/adapter.go"],
    },
    {
        "name": "inboundPolicy",
        "module": "github.com/metacubex/mihomo",
        "patch": "core/patches/inbound-policy-race.patch",
        "files": ["adapter/inbound/auth.go", "adapter/inbound/ipfilter.go"],
    },
    {
        "name": "gvisorFstat",
        "module": "github.com/metacubex/gvisor",
        "patch": "core/patches/gvisor-fstat-eperm.patch",
        "files": ["pkg/tcpip/link/fdbased/endpoint.go"],
    },
]
FIXED_INPUTS = [
    "core/go.mod",
    "core/go.sum",
    "core/patches/mihomo-alpha-compat.patch",
    "core/patches/inbound-policy-race.patch",
    "core/patches/gvisor-fstat-eperm.patch",
    "scripts/build-core.sh",
    "scripts/ci/prepare-core-patches.py",
    "scripts/ci/go_identity.py",
    "scripts/ci/check-controller-contract.py",
]


def digest(data):
    return hashlib.sha256(data).hexdigest()


def file_digest(path):
    return digest(Path(path).read_bytes())


def run(args):
    return subprocess.check_output(args, text=True)


def resolve_module(cache, identity):
    query = (
        "github.com/metacubex/mihomo"
        if identity["path"] == mihomo_identity(CORE)["path"]
        else identity["path"]
    )
    module = json.loads(run(["go", "list", "-m", "-json", query]))
    if "Replace" in module:
        module = module["Replace"]
    actual = (module.get("Path"), module.get("Version"), module.get("Sum"))
    expected = (identity["path"], identity["version"], identity["sum"])
    if actual != expected:
        raise SystemExit(
            "Module identity drift for "
            + identity["path"]
            + f": {actual} != {expected}"
        )
    directory = Path(module["Dir"]).resolve()
    directory.relative_to(cache)
    return directory


def archive_originals(cache, identity, files):
    download = json.loads(
        run(
            [
                "go",
                "mod",
                "download",
                "-json",
                identity["path"] + "@" + identity["version"],
            ]
        )
    )
    with zipfile.ZipFile(download["Zip"]) as archive:
        prefix = identity["path"] + "@" + identity["version"] + "/"
        return {name: archive.read(prefix + name) for name in files}


def writable(path):
    path.parent.chmod(path.parent.stat().st_mode | 0o200)
    if path.exists():
        path.chmod(path.stat().st_mode | 0o200)


def apply(cache):
    state_path = cache / STATE
    if state_path.exists():
        state = json.loads(state_path.read_text())
        for item in PATCHES:
            record = state["patches"][item["name"]]
            directory = resolve_module(cache, record["upstream"])
            for name, expected in record["files"].items():
                if file_digest(directory / name) != expected:
                    raise SystemExit("Patched source drift: " + name)
        print("Core patches already applied")
        return
    state = {"patches": {}}
    for item in PATCHES:
        identity = (
            mihomo_identity(CORE)
            if item["module"] == "github.com/metacubex/mihomo"
            else gvisor_identity(CORE)
            if item["module"] == "github.com/metacubex/gvisor"
            else module_identity(CORE, item["module"])
        )
        directory = resolve_module(cache, identity)
        originals = archive_originals(cache, identity, item["files"])
        for name, original in originals.items():
            target = directory / name
            if not target.exists() or target.read_bytes() != original:
                raise SystemExit("Upstream source is not pristine: " + name)
            writable(target)
        patch_path = ROOT / item["patch"]
        subprocess.check_call(
            [
                "patch",
                "--batch",
                "--fuzz=0",
                "--forward",
                "-d",
                str(directory),
                "-p1",
                "-i",
                str(patch_path),
            ]
        )
        state["patches"][item["name"]] = {
            "upstream": identity,
            "patch": item["patch"],
            "patchSha256": file_digest(patch_path),
            "files": {
                name: file_digest(directory / name) for name in item["files"]
            },
        }
        state["originals"] = state.get("originals", {})
        state["originals"][item["name"]] = {
            "moduleDir": str(directory),
            "files": {name: digest(data) for name, data in originals.items()},
        }
    state_path.write_text(json.dumps(state, indent=2) + "\n")
    print("Applied " + ", ".join(item["name"] for item in PATCHES))


def restore(cache):
    state_path = cache / STATE
    if not state_path.exists():
        raise SystemExit("No applied core patch state in private module cache")
    state = json.loads(state_path.read_text())
    for item in PATCHES:
        record = state["patches"][item["name"]]
        directory = resolve_module(cache, record["upstream"])
        originals = archive_originals(cache, record["upstream"], item["files"])
        for name, data in originals.items():
            target = directory / name
            if file_digest(target) != record["files"][name]:
                raise SystemExit("Patched source changed before restore: " + name)
            writable(target)
            target.write_bytes(data)
            if file_digest(target) != state["originals"][item["name"]]["files"][name]:
                raise SystemExit("Restored source mismatch: " + name)
        record_dir = Path(state["originals"][item["name"]]["moduleDir"])
        if record_dir != directory:
            raise SystemExit("Module directory changed before restore")
    state_path.unlink()
    print("Restored pinned core module sources")


def record(cache, library):
    state_path = cache / STATE
    if not state_path.exists():
        raise SystemExit("Core patch state missing")
    state = json.loads(state_path.read_text())
    for item in PATCHES:
        record_data = state["patches"][item["name"]]
        directory = resolve_module(cache, record_data["upstream"])
        for name, expected in record_data["files"].items():
            if file_digest(directory / name) != expected:
                raise SystemExit("Patched source drift before record: " + name)
        patch_path = ROOT / record_data["patch"]
        if record_data["patchSha256"] != file_digest(patch_path):
            raise SystemExit("Patch changed before record: " + record_data["patch"])
    library = Path(library)
    identity = {
        "schemaVersion": 2,
        "mihomo": mihomo_identity(CORE),
        "patches": state["patches"],
        "librarySha256": file_digest(library),
        "headerSha256": file_digest(library.with_suffix(".h")),
        "inputs": {
            name: file_digest(ROOT / name) for name in FIXED_INPUTS
        },
    }
    identity["inputs"].update(
        {
            file.relative_to(ROOT).as_posix(): file_digest(file)
            for file in (ROOT / "core").rglob("*.go")
            if not file.name.endswith("_test.go")
            and "third_party" not in file.relative_to(ROOT / "core").parts
        }
    )
    library.with_name("core-build.pending.json").write_text(
        json.dumps(identity, indent=2) + "\n"
    )
    print("Bound fresh core library to verified patched source")


def main():
    if len(sys.argv) < 2:
        raise SystemExit("Usage: prepare-core-patches.py <GOMODCACHE> [record <lib>|restore]")
    os.chdir(CORE)
    cache = Path(sys.argv[1]).resolve()
    actual = Path(run(["go", "env", "GOMODCACHE"]).strip()).resolve()
    if cache != actual or cache.is_symlink():
        raise SystemExit("Expected explicitly supplied private GOMODCACHE")
    operation = sys.argv[2] if len(sys.argv) > 2 else "apply"
    if operation == "record":
        if len(sys.argv) != 4:
            raise SystemExit("record requires the fresh library path")
        record(cache, sys.argv[3])
    elif operation == "restore":
        restore(cache)
    elif operation == "apply":
        apply(cache)
    else:
        raise SystemExit("Unknown operation")


if __name__ == "__main__":
    main()
