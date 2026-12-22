#!/usr/bin/env python3
"""Fail closed before compiling an unchecked private router ABI. No source is copied."""

import json
from pathlib import Path
import re
import subprocess
import sys

from go_identity import mihomo_identity

ROOT = Path(__file__).resolve().parents[2]
CORE = ROOT / "core"
BINDING = (
    "//go:linkname newMihomoControllerRouter github.com/metacubex/mihomo/hub/route.router\n"
    "func newMihomoControllerRouter(bool, string, string, route.Cors) *chi.Mux"
)
SIGNATURE = "func router(isDebug bool, secret string, dohServer string, cors Cors) *chi.Mux"


def require(condition, message):
    if not condition:
        raise ValueError(message)


def check(module, source, binding, expected):
    require(
        tuple(module.get(key) for key in ("Path", "Version", "Sum"))
        == (expected["path"], expected["version"], expected["sum"]),
        "Controller private router upstream identity drift",
    )
    text = source.decode() if isinstance(source, bytes) else source
    require(SIGNATURE in text, "Controller private router signature drift")
    require(
        re.search(r"type Cors struct \{[^}]*AllowOrigins\s+\[\]string", text, re.S)
        is not None
        and re.search(r"type Cors struct \{[^}]*AllowPrivateNetwork\s+bool", text, re.S)
        is not None,
        "Controller CORS type drift",
    )
    require(
        'r.Use(authentication(secret))' in text
        and 'if secret != ""' in text,
        "Controller authentication structure drift",
    )
    require(
        "func SetEmbedMode(embed bool)" in text and "embedMode" in text,
        "Controller embed mode hook drift",
    )
    require(
        re.search(
            r'if\s+!embedMode\s*\{[^}]*r\.Mount\("/restart",\s*restartRouter\(\)\)',
            text,
            re.S,
        )
        is not None,
        "Controller restart embed guard drift",
    )
    for route in [
        'r.Get("/logs", getLogs)',
        'r.Get("/version", version)',
        'r.Mount("/configs", configRouter())',
        'r.Mount("/proxies", proxyRouter())',
        'r.Mount("/restart", restartRouter())',
        'r.Mount("/upgrade", upgradeRouter())',
    ]:
        require(route in text, "Controller router mount drift: " + route)
    require(BINDING in binding, "Controller private router wrapper signature drift")


if __name__ == "__main__":
    try:
        expected = mihomo_identity(CORE)
        import os

        os.chdir(CORE)
        module = json.loads(
            subprocess.check_output(
                ["go", "list", "-m", "-json", "github.com/metacubex/mihomo"], text=True
            )
        )["Replace"]
        source = (Path(module["Dir"]) / "hub/route/server.go").read_bytes()
        binding = (CORE / "controller_listener.go").read_text()
        check(module, source, binding, expected)
    except (ValueError, KeyError) as error:
        raise SystemExit(str(error)) from error
    print(
        "PASS: pinned Controller router identity, signature, CORS, auth and embed guards"
    )
