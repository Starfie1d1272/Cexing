#!/usr/bin/env python3
"""Download the reviewed CLT archive without logging its bearer query string."""

import hashlib
import json
import os
import pathlib
import posixpath
import subprocess
import tarfile
import tempfile
import urllib.parse
import zipfile


def require(condition, message):
    if not condition:
        raise SystemExit(message)


def reviewed_url(value):
    parsed = urllib.parse.urlsplit(value)
    # Each host must be reviewed. Never accept arbitrary archives or auth cookies.
    return (
        parsed.scheme == "https"
        and parsed.hostname
        in {
            "developer.huawei.com",
            "update.dbankcdn.com",
            "update.hicloud.com",
            "download.developer.huawei.com",
            "box.nju.edu.cn",
            "github.com",
            "release-assets.githubusercontent.com",
        }
        and parsed.port in (None, 443)
        and not parsed.username
        and not parsed.password
        and not parsed.fragment
        and "\n" not in value
        and "\r" not in value
    )


def verify_zip_archive(archive):
    with zipfile.ZipFile(archive) as z:
        require(len(z.namelist()) == len(set(z.namelist())), "Duplicate CLT ZIP paths")
        for entry in z.infolist():
            p = pathlib.PurePosixPath(entry.filename)
            require(
                not p.is_absolute()
                and ".." not in p.parts
                and "\\" not in entry.filename
                and p.parts
                and p.parts[0] == "command-line-tools",
                "Unsafe CLT ZIP path",
            )
            if (entry.external_attr >> 16) & 0o170000 == 0o120000:
                target = z.read(entry).decode()
                resolved = posixpath.normpath(
                    posixpath.join(posixpath.dirname(entry.filename), target)
                )
                require(
                    not target.startswith("/")
                    and resolved.startswith("command-line-tools/")
                    and "\\" not in target,
                    "Unsafe CLT ZIP symlink",
                )
        require(z.testzip() is None, "CLT ZIP CRC mismatch")


def verify_tar_archive(archive):
    seen = set()
    try:
        with tarfile.open(archive, "r:gz") as tar:
            for member in tar:
                p = pathlib.PurePosixPath(member.name)
                require(
                    not p.is_absolute()
                    and ".." not in p.parts
                    and "\\" not in member.name
                    and p.parts
                    and p.parts[0] == "command-line-tools",
                    "Unsafe CLT TAR path",
                )
                require(member.name not in seen, "Duplicate CLT TAR paths")
                seen.add(member.name)
                if member.issym():
                    target = member.linkname
                    resolved = posixpath.normpath(
                        posixpath.join(posixpath.dirname(member.name), target)
                    )
                    require(
                        not target.startswith("/")
                        and resolved.startswith("command-line-tools/")
                        and "\\" not in target,
                        "Unsafe CLT TAR symlink",
                    )
                elif member.islnk():
                    target = member.linkname
                    resolved = posixpath.normpath(target)
                    require(
                        not target.startswith("/")
                        and resolved.startswith("command-line-tools/")
                        and "\\" not in target,
                        "Unsafe CLT TAR hardlink",
                    )
                else:
                    require(
                        member.isfile() or member.isdir(),
                        "Unsafe CLT TAR member type",
                    )
                if member.isfile():
                    file = tar.extractfile(member)
                    require(file is not None, "CLT TAR member unreadable")
                    while file.read(1024 * 1024):
                        pass
    except (tarfile.TarError, EOFError, OSError) as error:
        require(False, "Invalid CLT TAR archive: " + type(error).__name__)
    require(bool(seen), "CLT TAR archive is empty")


def verify_archive(archive, expected, archive_format):
    with archive.open("rb") as f:
        digest = hashlib.file_digest(f, "sha256").hexdigest()
    require(digest == expected, "Pinned CLT SHA-256 mismatch; no extraction performed")
    if archive_format == "zip":
        verify_zip_archive(archive)
    else:
        verify_tar_archive(archive)
    return digest


def download_parts(parts, archive, work):
    total = 0
    digest = hashlib.sha256()
    with archive.open("wb") as output:
        for index, part in enumerate(parts):
            file = work / f"part-{index}"
            # stdin keeps the signed URL out of command arguments, process lists and logs.
            config = "url = " + json.dumps(part["url"]) + "\n"
            result = subprocess.run(
                [
                    "curl",
                    "--config",
                    "-",
                    "--proto",
                    "=https",
                    "--proto-redir",
                    "=https",
                    "--location",
                    "--max-redirs",
                    "5",
                    "--silent",
                    "--fail",
                    "--retry",
                    "3",
                    "--connect-timeout",
                    "30",
                    "--max-time",
                    "1200",
                    "--output",
                    str(file),
                ],
                input=config,
                text=True,
                capture_output=True,
            )
            require(
                result.returncode == 0,
                "Pinned CLT download failed (URL withheld); renew authorization/URL in the reviewed source",
            )
            require(
                file.stat().st_size == part["bytes"],
                "CLT download is incomplete or redirected; expected part size differs",
            )
            with file.open("rb") as source:
                while chunk := source.read(1024 * 1024):
                    digest.update(chunk)
                    output.write(chunk)
                    total += len(chunk)
            file.unlink()
    return total, digest.hexdigest()


def main():
    pin = json.loads(pathlib.Path("scripts/ci/toolchain.json").read_text())
    download = json.loads(pathlib.Path("scripts/ci/sdk-download.json").read_text())
    require(
        download["clt"] == pin["clt"], "Download pin differs from the build toolchain"
    )
    archive_format = download.get("format", "zip")
    require(archive_format in {"zip", "tar.gz"}, "Unsupported CLT archive format")
    expected = download["sha256"]
    require(
        os.environ.get("AUTHORIZED_SDK") == "true",
        "BLOCKED: official SDK license must be accepted for this build environment",
    )
    require(
        type(download["bytes"]) is int and download["bytes"] > 0,
        "Invalid pinned CLT archive size",
    )
    require(
        len(expected) == 64 and all(c in "0123456789abcdef" for c in expected),
        "Invalid pinned CLT SHA-256",
    )
    override = os.environ.get("HARMONYOS_CLT_URL")
    if override:
        parts = [{"url": override, "bytes": download["bytes"]}]
    elif "parts" in download:
        parts = download["parts"]
    else:
        parts = [{"url": download["url"], "bytes": download["bytes"]}]
    require(isinstance(parts, list) and bool(parts), "CLT download parts are missing")
    for part in parts:
        require(
            isinstance(part, dict)
            and isinstance(part.get("url"), str)
            and reviewed_url(part["url"])
            and type(part.get("bytes")) is int
            and part["bytes"] > 0,
            "CLT URL must use an explicitly reviewed HTTPS host and positive part size",
        )
    require(
        sum(part["bytes"] for part in parts) == download["bytes"],
        "CLT part sizes differ from the pinned archive size",
    )
    destination = pathlib.Path(os.environ["RUNNER_TEMP"]) / "harmonyos-clt"
    require(not destination.exists(), "Refusing to reuse an unverified installed CLT")
    with tempfile.TemporaryDirectory(dir=os.environ["RUNNER_TEMP"]) as directory:
        work = pathlib.Path(directory)
        archive = work / ("clt.tar.gz" if archive_format == "tar.gz" else "clt.zip")
        total, digest = download_parts(parts, archive, work)
        require(
            total == download["bytes"] and digest == expected,
            "Pinned CLT SHA-256 mismatch; no extraction performed",
        )
        verify_archive(archive, expected, archive_format)
        destination.mkdir()
        if archive_format == "tar.gz":
            subprocess.run(
                ["tar", "-xzf", str(archive), "-C", str(destination)], check=True
            )
        else:
            subprocess.run(
                ["unzip", "-q", str(archive), "-d", str(destination)], check=True
            )
    clt = destination / "command-line-tools"
    require(
        "Version: " + pin["clt"] in (clt / "version.txt").read_text(),
        "Unexpected CLT release",
    )
    provenance = pathlib.Path(os.environ["RUNNER_TEMP"]) / "sdk-provenance.json"
    provenance.write_text(
        json.dumps(
            {
                "clt": pin["clt"],
                "archiveSha256": digest,
                "archiveFormat": archive_format,
                "archiveParts": len(parts),
                "originHost": urllib.parse.urlsplit(parts[0]["url"]).hostname,
                "checksumSource": download["checksumSource"],
                "licenseSha256": hashlib.sha256(
                    (clt / "LICENSE.txt").read_bytes()
                ).hexdigest(),
                "sdkCached": False,
                "sourceKind": download.get(
                    "sourceKind",
                    "community-mirror"
                    if urllib.parse.urlsplit(parts[0]["url"]).hostname
                    == "box.nju.edu.cn"
                    else "vendor-download",
                ),
            },
            indent=2,
        )
        + "\n"
    )
    with open(os.environ["GITHUB_ENV"], "a") as f:
        f.write(f"HARMONYOS_CLT_ROOT={clt}\nCI_SDK_PROVENANCE={provenance}\n")
    print(
        "PASS: pinned CLT archive SHA-256, archive paths and release; no SDK cache or redistribution"
    )


if __name__ == "__main__":
    main()
