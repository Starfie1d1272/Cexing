#!/usr/bin/env python3
"""Resolve pinned module identities from core/go.mod and core/go.sum."""

import re
from pathlib import Path


def _lines(path):
    return path.read_text().splitlines()


def _go_sum_hash(path, module_path, version):
    prefix = f"{module_path} {version} "
    matches = [
        line[len(prefix) :].strip()
        for line in _lines(path)
        if line.startswith(prefix) and not line.startswith(prefix[:-1] + "/go.mod")
    ]
    if len(matches) != 1 or not matches[0].startswith("h1:"):
        raise ValueError(f"Missing go.sum hash for {module_path} {version}")
    return matches[0]


def module_identity(core_dir, module_path):
    core_dir = Path(core_dir)
    mod = core_dir / "go.mod"
    lines = _lines(mod)
    replacements = {}
    for line in lines:
        match = re.match(r"^replace\s+(\S+)\s*=>\s*(\S+)\s+(\S+)\s*$", line.strip())
        if match:
            replacements[match.group(1)] = (match.group(2), match.group(3))
    selected_path, version = replacements.get(module_path, (module_path, None))
    if version is None:
        for line in lines:
            match = re.match(
                rf"^\s*{re.escape(module_path)}\s+(v\S+)\s*(?://.*)?$", line
            )
            if match:
                version = match.group(1)
                break
    if version is None:
        raise ValueError(f"Missing go.mod version for {module_path}")
    return {
        "path": selected_path,
        "version": version,
        "sum": _go_sum_hash(core_dir / "go.sum", selected_path, version),
    }


def mihomo_identity(core_dir):
    return module_identity(core_dir, "github.com/metacubex/mihomo")


def gvisor_identity(core_dir):
    return module_identity(core_dir, "github.com/metacubex/gvisor")
