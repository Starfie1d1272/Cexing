#!/usr/bin/env python3
"""gVisor Fstat patch boundary: EPERM/EACCES fallback and fail on drift."""

from pathlib import Path
import json
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
patch = root / "core/patches/gvisor-fstat-eperm.patch"
prepare = (root / "scripts/ci/prepare-core-patches.py").read_text()
manifest = json.loads((root / "scripts/ci/core-patches.json").read_text())
original = (
    "// IsSocketFD checks if the FD is a socket.\n"
    "func IsSocketFD(fd int) (bool, error) {\n"
    "\tvar stat unix.Stat_t\n"
    "\tif err := unix.Fstat(fd, &stat); err != nil {\n"
    '\t\treturn false, fmt.Errorf("unix.Fstat(%v,...) failed: %v", fd, err)\n'
    "\t}\n"
    "\treturn (stat.Mode & unix.S_IFSOCK) == unix.S_IFSOCK, nil\n"
    "}\n"
)
padding = "// padding\n" * 472
with tempfile.TemporaryDirectory() as directory:
    root_path = Path(directory)
    target = root_path / "pkg/tcpip/link/fdbased/endpoint.go"
    target.parent.mkdir(parents=True)
    target.write_text(padding + original)
    subprocess.check_call(
        [
            "patch",
            "--batch",
            "--fuzz=0",
            "--forward",
            "-d",
            str(root_path),
            "-p1",
            "-i",
            str(patch),
        ],
        stdout=subprocess.DEVNULL,
    )
    patched = target.read_text()
    expected = padding + original.replace(
        '\tif err := unix.Fstat(fd, &stat); err != nil {\n',
        '\tif err := unix.Fstat(fd, &stat); err != nil {\n'
        "\t\tif err == unix.EPERM || err == unix.EACCES {\n"
        "\t\t\treturn false, nil // OHOS: VPN tun fd is not Fstat-able (musl/SELinux); treat as non-socket\n"
        "\t\t}\n",
    )
    assert patched == expected, patched
    assert "return false, nil" in patched and "return false, fmt.Errorf" in patched
    target.write_text(padding + original.replace("\tvar stat unix.Stat_t\n", "\tvar stat unix.Stat_t // unexpected upstream change\n"))
    drift = subprocess.run(
        [
            "patch",
            "--batch",
            "--fuzz=0",
            "--forward",
            "-d",
            str(root_path),
            "-p1",
            "-i",
            str(patch),
        ],
        capture_output=True,
        text=True,
    )
    assert drift.returncode != 0, "unexpected patch drift was accepted"
assert "core-patches.json" in prepare
assert any(item["patch"] == "core/patches/gvisor-fstat-eperm.patch" for item in manifest["patches"])
print("PASS: gVisor Fstat patch allows EPERM/EACCES and rejects drift")
