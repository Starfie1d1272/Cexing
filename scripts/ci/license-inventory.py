#!/usr/bin/env python3
"""Inventory available module notices; existence does not establish distribution compliance."""

import hashlib
import json
import os
import pathlib
import subprocess
import sys

from go_identity import mihomo_identity

mihomo_pin = mihomo_identity("core")
text = subprocess.check_output(
    ["go", "list", "-m", "-json", "all"], cwd="core", text=True
)
linking_env = dict(os.environ, GOOS="android", GOARCH="arm64", CGO_ENABLED="1")
linked = set()
for line in subprocess.check_output(
    [
        "go",
        "list",
        "-deps",
        "-tags",
        "netgo ohos cmfa with_gvisor",
        "-f",
        "{{if not .Standard}}{{with .Module}}{{.Path}}|{{.Version}}|{{with .Replace}}{{.Path}}|{{.Version}}{{end}}{{end}}{{end}}",
        "./...",
    ],
    cwd="core",
    text=True,
    env=linking_env,
).splitlines():
    fields = line.strip().split("|")
    if len(fields) >= 2 and fields[0]:
        linked.add((fields[0], fields[1]))
        if len(fields) >= 4 and fields[2]:
            linked.add((fields[2], fields[3]))
decoder = json.JSONDecoder()
modules, missing, not_downloaded, nested_only = [], [], [], []
graph_without_notice = []
notice_texts = []
while text.strip():
    obj, end = decoder.raw_decode(text.lstrip())
    text = text.lstrip()[end:]
    if obj.get("Main"):
        continue
    selected_key = (obj["Path"], obj.get("Version"))
    if obj.get("Replace"):
        replacement = obj["Replace"]
        if (
            obj["Path"],
            replacement["Path"],
            replacement["Version"],
            replacement.get("Sum"),
        ) != (
            "github.com/metacubex/mihomo",
            mihomo_pin["path"],
            mihomo_pin["version"],
            mihomo_pin["sum"],
        ):
            raise SystemExit("Unreviewed module replacement: " + obj["Path"])
        obj = replacement
    is_linked = selected_key in linked or (obj["Path"], obj.get("Version")) in linked
    if not obj.get("Dir"):
        not_downloaded.append({"path": obj["Path"], "version": obj["Version"]})
        continue
    directory = pathlib.Path(obj["Dir"])
    notices = []
    for file in sorted(directory.rglob("*")):
        if file.is_file() and file.name.lower().startswith(
            ("license", "licence", "copying", "notice")
        ):
            notices.append(
                {
                    "name": file.relative_to(directory).as_posix(),
                    "sha256": hashlib.sha256(file.read_bytes()).hexdigest(),
                }
            )
            if len(sys.argv) > 1:
                notice_texts.append(
                    f"\n===== {obj['Path']}@{obj['Version']}: {file.relative_to(directory).as_posix()} =====\n"
                    + file.read_text(errors="replace")
                )
    if not notices:
        if is_linked:
            missing.append(obj["Path"])
        else:
            graph_without_notice.append(
                {"path": obj["Path"], "version": obj["Version"]}
            )
    elif all("/" in n["name"] for n in notices):
        nested_only.append(obj["Path"])
    modules.append(
        {
            "path": obj["Path"],
            "version": obj["Version"],
            "sum": obj.get("Sum"),
            "linked": is_linked,
            "notices": notices,
        }
    )
print(
    json.dumps(
        {
            "modules": modules,
            "missingNotice": missing,
            "nestedNoticesOnly": nested_only,
            "graphModulesNotDownloaded": not_downloaded,
            "graphModulesWithoutNotice": graph_without_notice,
            "distributionApproval": False,
        },
        indent=2,
    )
)
if missing:
    raise SystemExit("Missing module notices: " + ", ".join(missing))
if len(sys.argv) > 1:
    pathlib.Path(sys.argv[1]).write_text(
        "Available public Go module license/notice texts; inventory exclusions remain in module-notices.json.\n"
        + "\n".join(notice_texts)
    )
