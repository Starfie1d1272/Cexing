#!/usr/bin/env python3
"""Build-source release packaging and fail-closed publication; no tag writes or signing."""

import concurrent.futures
import hashlib
import json
import os
import pathlib
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import urllib.request
import zipfile

REPO = "Starfie1d1272/Cexing"
API = "repos/" + REPO
TAG = re.compile(r"v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\Z")
SHA = re.compile(r"[0-9a-f]{40}\Z")
HAP = "entry-default-unsigned.hap"
HAP_NO_ACL = "entry-no-acl-unsigned.hap"

BASE = {
    HAP,
    "build-identity.json",
    "module-notices.json",
    "GO-NOTICES.txt",
    "HOKIT-QUICKSTART.md",
    "THIRD_PARTY_NOTICES.md",
    "LICENSE",
}
EXTRA = {
    "release-provenance.json",
    "release-notes.md",
    "SOURCE-NOTICES.md",
    "cexing-sources.tar.gz",
    "GEOIP-CC-BY-SA-4.0.txt",
    "CHACHA20-LICENSE.txt",
    "GO-RUNTIME-LICENSE.txt",
    "LLVM-RUNTIME-NOTICE.txt",
    "NATIVE-RUNTIME-NOTICE.txt",
}
FILES = BASE | EXTRA


def require(ok, message):
    if not ok:
        raise ValueError(message)


def command(args, cwd=None, env=None):
    result = subprocess.run(args, cwd=cwd, env=env, capture_output=True)
    # Do not echo remote redirect URLs or credentials from tool errors.
    require(result.returncode == 0, "Command failed: " + args[0] + " " + args[1])
    return result.stdout


def git(*args):
    return command(["git", *args]).decode().strip()


def digest(path):
    h = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def version(tag, app):
    match = TAG.fullmatch(tag)
    require(match is not None, "Only vMAJOR.MINOR.PATCH release tags are accepted")
    require(app["versionName"] == tag[1:], "Tag differs from versionName")
    code = app["versionCode"]
    require(
        type(code) is int and 0 < code <= 2147483647,
        "versionCode must be a positive int32",
    )
    require(app["buildVersion"] == str(code), "buildVersion differs from versionCode")
    require(app["bundleName"] == "com.starfie1d.cexing", "Unexpected bundleName")
    return tuple(map(int, match.groups()))


def source_identity(tag, sha):
    require(TAG.fullmatch(tag) and SHA.fullmatch(sha), "Invalid tag or full commit SHA")
    require(
        git("rev-parse", f"refs/tags/{tag}^{{commit}}") == sha, "Tag commit mismatch"
    )
    command(["git", "merge-base", "--is-ancestor", sha, "refs/remotes/origin/main"])
    app = json.loads(git("show", sha + ":cexing/AppScope/app.json5"))["app"]
    current = version(tag, app)
    for prior in git("tag", "--merged", sha, "--list", "v*").splitlines():
        match = TAG.fullmatch(prior)
        if not match or tuple(map(int, match.groups())) >= current:
            continue
        old = json.loads(git("show", f"{prior}:cexing/AppScope/app.json5"))["app"]
        require(
            app["versionCode"] > old["versionCode"],
            "versionCode must increase over ancestor release tags",
        )
    return {
        "tag": tag,
        "sha": sha,
        "tree": git("rev-parse", sha + "^{tree}"),
        "version_code": str(app["versionCode"]),
    }


def resolve():
    require(os.environ["GITHUB_REPOSITORY"] == REPO, "Wrong repository")
    event, ref = os.environ["GITHUB_EVENT_NAME"], os.environ["GITHUB_REF"]
    tag, expected = os.environ["RELEASE_TAG"], os.environ["EXPECTED_SHA"]
    require(
        (event == "push" and ref == "refs/tags/" + tag)
        or (event == "workflow_dispatch" and ref == "refs/heads/main"),
        "Unsupported release trigger",
    )
    require(SHA.fullmatch(expected), "Expected SHA must be a full commit SHA")
    # Annotated tag pushes may report a tag object; peel it, never change the ref.
    sha = git("rev-parse", expected + "^{commit}") if event == "push" else expected
    identity = source_identity(tag, sha)
    with open(os.environ["GITHUB_OUTPUT"], "a") as output:
        for key, value in identity.items():
            output.write(f"{key}={value}\n")
    print(json.dumps(identity))


def checksums(folder, names):
    (folder / "SHA256SUMS").write_text(
        "".join(digest(folder / n) + "  " + n + "\n" for n in sorted(names))
    )


def verify_mrs_materials(folder, identity):
    prefix = "core/rulecatalog/data/mrs/"
    metadata = identity["geodata"]
    hashes = identity["inputs"]
    manifest_path = prefix + "manifest.json"
    source_path = "third_party/routing-rules/mrs-sources.json"
    files = dict(metadata["rules"])
    require(
        set(files)
        == {
            "cexing-ai",
            "cexing-anthropic",
            "cexing-cn",
            "cexing-cn-ip",
            "cexing-gemini",
            "cexing-google-cn",
            "cexing-local-ip",
            "cexing-openai",
            "cexing-youtube",
        },
        "Unexpected offline MRS files",
    )
    for name in (HAP, HAP_NO_ACL):
        with zipfile.ZipFile(folder / name) as hap:
            manifest = hap.read("resources/rawfile/routing-rules/mrs-manifest.json")
            inputs = hap.read("resources/rawfile/routing-rules/mrs-sources.json")
            require(
                hashlib.sha256(manifest).hexdigest()
                == metadata["manifestSha256"]
                == hashes[manifest_path]
                and json.loads(manifest) == files,
                "Packaged offline MRS manifest mismatch",
            )
            require(
                hashlib.sha256(inputs).hexdigest() == hashes[source_path],
                "Packaged offline sources mismatch",
            )
            require(
                "resources/rawfile/geodata/geoip.metadb" not in hap.namelist(),
                "Unexpected legacy GeoIP",
            )
            for name_in_hap, source in (
                (
                    "geodata-notices/licenses/gaoyifan-MIT.txt",
                    "third_party/geodata-candidate/inputs/gaoyifan-LICENSE",
                ),
                ("routing-rules/LICENSE", "third_party/routing-rules/LICENSE"),
                ("geodata-notices/NOTICE.md", "third_party/routing-rules/NOTICE.md"),
            ):
                data = hap.read("resources/rawfile/" + name_in_hap)
                require(
                    hashlib.sha256(data).hexdigest() == hashes[source],
                    "Offline data notice differs: " + source,
                )
                if name_in_hap.endswith("NOTICE.md"):
                    require(
                        data in (folder / "SOURCE-NOTICES.md").read_bytes(),
                        "Missing offline rules notice",
                    )
    with tarfile.open(folder / "cexing-sources.tar.gz", "r:gz") as bundle:
        source = bundle.extractfile("sources/Cexing.tar.gz")
        require(source is not None, "Missing core source archive")
        with tarfile.open(fileobj=source, mode="r:gz") as archive:
            for path in json.loads(inputs) + [source_path, manifest_path]:
                require(path in hashes, "Unbound offline source: " + path)
                stream = archive.extractfile(path)
                require(
                    stream is not None
                    and hashlib.sha256(stream.read()).hexdigest() == hashes[path],
                    "Wrong offline source bytes: " + path,
                )
            for name, binding in files.items():
                path = prefix + name + ".mrs"
                stream = archive.extractfile(path)
                require(stream is not None, "Missing MRS source: " + name)
                data = stream.read()
                require(
                    len(data) == binding["bytes"]
                    and hashlib.sha256(data).hexdigest()
                    == binding["sha256"]
                    == hashes[path]
                    == identity["coreBuild"]["inputs"][path],
                    "Unbound MRS source: " + name,
                )


def verify_geodata_materials(folder, identity):
    geo = identity["geodata"]
    if geo.get("policy") == "fixed-mrs":
        return verify_mrs_materials(folder, identity)

    require(
        geo["expectedSha256"] == geo["downloadedSha256"],
        "GeoData expected and built identities differ",
    )
    with zipfile.ZipFile(folder / HAP) as hap:
        for name, expected in [
            ("geoip.metadb", geo["downloadedSha256"]),
        ]:
            require(
                hashlib.sha256(
                    hap.read("resources/rawfile/geodata/" + name)
                ).hexdigest()
                == expected,
                "Packaged GeoData differs from build identity: " + name,
            )
        source_manifest = hap.read(
            "resources/rawfile/geodata-notices/source-materials.json"
        )
        require(
            hashlib.sha256(source_manifest).hexdigest()
            == identity["inputs"]["third_party/geodata/source-materials.json"],
            "GeoData source manifest differs from build identity",
        )
        source_files = json.loads(source_manifest)
        require(
            isinstance(source_files, list)
            and source_files
            and len(source_files) == len(set(source_files))
            and all(
                isinstance(p, str)
                and not p.startswith("/")
                and ".." not in pathlib.PurePosixPath(p).parts
                for p in source_files
            ),
            "Invalid GeoData source manifest",
        )
        notice = hap.read("resources/rawfile/geodata-notices/NOTICE.md")
        require(
            bool(notice) and notice in (folder / "SOURCE-NOTICES.md").read_bytes(),
            "GeoData notice absent from release materials",
        )
        for name in [
            "GEOIP-CC-BY-SA-4.0.txt",
            "GPL-3.0.txt",
            "gfwlist-LGPL-2.1.txt",
            "v2fly-MIT.txt",
            "custom-MIT.txt",
            "dnsmasq-WTFPL-2.txt",
            "windows-spy-MIT.txt",
            "DBIP-CC-BY-4.0.txt",
        ]:
            require(
                bool(hap.read("resources/rawfile/geodata-notices/licenses/" + name)),
                "Missing bundled GeoData license: " + name,
            )
    with tarfile.open(folder / "cexing-sources.tar.gz", "r:gz") as archive:
        for label in ["metacubex-geo"]:
            index_name = "sources/tool-modules/" + label + ".json"
            members = [m for m in archive.getmembers() if m.name == index_name]
            require(
                len(members) == 1 and members[0].isfile(),
                "Missing GeoData tool module inventory",
            )
            stream = archive.extractfile(members[0])
            records = json.load(stream) if stream is not None else []
            require(
                isinstance(records, list) and records,
                "Empty GeoData tool module inventory",
            )
            seen = set()
            for record in records:
                name = record["path"] + "@" + record["version"]
                require(
                    name not in seen
                    and not name.startswith("/")
                    and ".." not in pathlib.PurePosixPath(name).parts,
                    "Unsafe or duplicate GeoData tool module",
                )
                seen.add(name)
                for suffix in [".zip", ".mod", ".info"]:
                    path = "sources/tool-modules/" + label + "/" + name + suffix
                    files = [m for m in archive.getmembers() if m.name == path]
                    require(
                        len(files) == 1 and files[0].isfile(),
                        "Missing GeoData tool module source",
                    )
                    if suffix == ".zip":
                        data = archive.extractfile(files[0])
                        require(
                            data is not None
                            and hashlib.sha256(data.read()).hexdigest()
                            == record["zipSha256"],
                            "GeoData tool module source digest mismatch",
                        )
        for path in source_files:
            members = [
                m
                for m in archive.getmembers()
                if m.name == "sources/geodata-build/" + path
            ]
            require(
                len(members) == 1 and members[0].isfile(),
                "Missing GeoData build source: " + path,
            )
            stream = archive.extractfile(members[0])
            require(
                stream is not None
                and hashlib.sha256(stream.read()).hexdigest()
                == identity["inputs"][path],
                "GeoData build source digest mismatch: " + path,
            )
        for name, expected in [
            ("geoip.dat", geo["geoipSource"]["sha256"]),
        ]:
            members = [
                m for m in archive.getmembers() if m.name == "sources/geodata/" + name
            ]
            require(
                len(members) == 1 and members[0].isfile(),
                "Missing or duplicate GeoData source: " + name,
            )
            source = archive.extractfile(members[0])
            require(source is not None, "Unreadable GeoData source: " + name)
            h = hashlib.sha256()
            for chunk in iter(lambda: source.read(1024 * 1024), b""):
                h.update(chunk)
            require(
                h.hexdigest() == expected, "GeoData source digest mismatch: " + name
            )


def hap_assets(tag):
    # The release controller can rebuild immutable pre-1.0 tags.
    match = TAG.fullmatch(tag)
    require(match is not None, "Invalid release tag")
    return {HAP, HAP_NO_ACL} if int(match[1]) >= 1 else {HAP}


def verify_haps(folder, tag, identity):
    names = hap_assets(tag)
    reported = identity.get("hapArtifacts", {HAP: identity["hapSha256"]})
    require(
        set(reported) == names and reported[HAP] == identity["hapSha256"],
        "Wrong HAP variant identities",
    )
    for name in names:
        require(
            digest(folder / name) == reported[name],
            "HAP differs from build report: " + name,
        )
    return reported


def verify(folder, expected):
    require(folder.is_dir() and not folder.is_symlink(), "Missing release directory")
    files = FILES | hap_assets(expected["tag"])
    paths = list(folder.iterdir())
    require(
        all(p.is_file() and not p.is_symlink() for p in paths),
        "Unexpected directory or symlink",
    )
    require(
        {p.name for p in paths} == files | {"SHA256SUMS"}, "Unexpected release file set"
    )
    hashes = {}
    for line in (folder / "SHA256SUMS").read_text().splitlines():
        match = re.fullmatch(r"([0-9a-f]{64})  ([A-Za-z0-9_.-]+)", line)
        require(match is not None, "Malformed checksum line")
        sha, name = match.groups()
        require(
            name in files and name not in hashes,
            "Unexpected or duplicate checksum filename",
        )
        require(digest(folder / name) == sha, "Asset digest mismatch: " + name)
        hashes[name] = sha
    require(set(hashes) == files, "Incomplete checksums")
    identity = json.loads((folder / "build-identity.json").read_text())
    provenance = json.loads((folder / "release-provenance.json").read_text())
    version(expected["tag"], identity["app"])
    for key in ["commit", "tree"]:
        require(identity[key] == expected[key], "Wrong build " + key)
    require(
        identity["signed"] is False and identity["deviceValidated"] is False,
        "Expected unsigned unvalidated build",
    )
    verify_haps(folder, expected["tag"], identity)
    require(
        provenance == {**expected, "signed": False, "deviceValidated": False},
        "Wrong controller/run/source identity",
    )
    verify_geodata_materials(folder, identity)
    require(
        identity["github"]["GITHUB_RUN_ID"] == expected["runId"]
        and identity["github"]["GITHUB_RUN_ATTEMPT"] == expected["runAttempt"]
        and identity["github"]["GITHUB_SHA"] == expected["commit"],
        "Wrong build run",
    )
    hashes["SHA256SUMS"] = digest(folder / "SHA256SUMS")
    return hashes


def expected_identity(tag, sha, tree):
    require(
        TAG.fullmatch(tag) and SHA.fullmatch(sha) and SHA.fullmatch(tree),
        "Invalid identity",
    )
    controller = os.environ["CONTROLLER_SHA"]
    require(SHA.fullmatch(controller), "Invalid controller SHA")
    return {
        "tag": tag,
        "commit": sha,
        "tree": tree,
        "controllerCommit": controller,
        "repository": REPO,
        "runId": os.environ["GITHUB_RUN_ID"],
        "runAttempt": os.environ.get("BUILD_ATTEMPT", os.environ["GITHUB_RUN_ATTEMPT"]),
    }


def module_sources(identity, dest):
    env = dict(
        os.environ,
        GOTOOLCHAIN="local",
        GOFLAGS="-mod=readonly",
        GOMODCACHE=str(dest / "cache"),
        GOPATH=str(dest / "gopath"),
    )
    # Reuse only the public archives Full already verified; never its extracted or patched modules.
    cache = os.environ.get("CI_GO_DOWNLOAD_CACHE")
    if cache and pathlib.Path(cache).is_dir():
        shutil.copytree(cache, dest / "cache/cache/download", dirs_exist_ok=True)

    def fetch(dep):
        dep = dep.get("Replace", dep)
        name = dep["Path"] + "@" + dep["Version"]
        info = json.loads(
            command(["go", "mod", "download", "-json", name], cwd=dest, env=env)
        )
        require(info.get("Sum") == dep["Sum"], "Source module sum mismatch")
        # Never turn module paths into shell code or unchecked filesystem paths.
        require(
            not name.startswith("/") and ".." not in pathlib.PurePosixPath(name).parts,
            "Unsafe module path",
        )
        target = dest / "sources/go-modules" / name
        target.parent.mkdir(parents=True, exist_ok=True)
        for key, suffix in [("Zip", ".zip"), ("GoMod", ".mod"), ("Info", ".info")]:
            shutil.copyfile(info[key], str(target) + suffix)
        return {
            "path": dep["Path"],
            "version": dep["Version"],
            "goSum": dep["Sum"],
            "zipSha256": digest(pathlib.Path(info["Zip"])),
        }

    deps = identity["core"]["Deps"]
    with concurrent.futures.ThreadPoolExecutor(max_workers=6) as pool:
        records = list(pool.map(fetch, deps))
    (dest / "sources/GO-SOURCES.json").write_text(json.dumps(records, indent=2) + "\n")


def tool_module_sources(dest):
    # The fixed GeoIP generator has a separate Go module graph from core.
    # Include the public source archive verified by its go.sum.
    sources = [
        (
            "metacubex-geo",
            pathlib.Path("third_party/geodata-candidate/inputs/metacubex-geo.tar.gz"),
        ),
    ]
    env = dict(
        os.environ,
        GOTOOLCHAIN="local",
        GOFLAGS="-mod=readonly -buildvcs=false",
        GOMODCACHE=str(dest / "tool-cache"),
        GOPATH=str(dest / "tool-gopath"),
    )
    cache = os.environ.get("CI_GO_DOWNLOAD_CACHE")
    if cache and pathlib.Path(cache).is_dir():
        shutil.copytree(cache, dest / "tool-cache/cache/download", dirs_exist_ok=True)
    for label, source_archive in sources:
        tree = dest / ("tool-source-" + label)
        tree.mkdir()
        with tarfile.open(source_archive, "r:gz") as archive:
            archive.extractall(tree, filter="data")
        roots = list(tree.iterdir())
        require(
            len(roots) == 1 and roots[0].is_dir(), "Invalid GeoData tool source archive"
        )
        root = roots[0]
        before = (root / "go.sum").read_bytes()
        target_package = "./" if label == "domain-list-community" else "./cmd/geo"
        stream = command(
            ["go", "list", "-deps", "-json", target_package], cwd=root, env=env
        ).decode()
        require((root / "go.sum").read_bytes() == before, "GeoData tool go.sum changed")
        allowed = {line.strip() for line in before.decode().splitlines()}
        decoder = json.JSONDecoder()
        modules = {}
        while stream.strip():
            item, index = decoder.raw_decode(stream.lstrip())
            stream = stream.lstrip()[index:]
            module = item.get("Module")
            if not module or module.get("Main"):
                continue
            require(
                not module.get("Replace")
                and module.get("Path")
                and module.get("Version"),
                "Unexpected GeoData tool module replacement",
            )
            modules[(module["Path"], module["Version"])] = True
        records = []
        for path, version in sorted(modules):
            name = path + "@" + version
            require(
                not name.startswith("/")
                and ".." not in pathlib.PurePosixPath(name).parts,
                "Unsafe module path",
            )
            module = json.loads(
                command(["go", "mod", "download", "-json", name], cwd=root, env=env)
            )
            require(
                not module.get("Error")
                and all(module.get(k) for k in ["Sum", "Zip", "GoMod", "Info"]),
                "Incomplete GeoData tool module source",
            )
            require(
                path + " " + version + " " + module["Sum"] in allowed,
                "GeoData tool module sum mismatch",
            )
            target = dest / "sources/tool-modules" / label / name
            target.parent.mkdir(parents=True, exist_ok=True)
            for key, suffix in [("Zip", ".zip"), ("GoMod", ".mod"), ("Info", ".info")]:
                shutil.copyfile(module[key], str(target) + suffix)
            records.append(
                {
                    "path": path,
                    "version": version,
                    "goSum": module["Sum"],
                    "zipSha256": digest(pathlib.Path(module["Zip"])),
                }
            )
        require(records, "Empty GeoData tool module graph")
        (dest / "sources/tool-modules" / (label + ".json")).write_text(
            json.dumps(records, indent=2) + "\n"
        )


def package():
    tag, sha = os.environ["RELEASE_TAG"], os.environ["SOURCE_SHA"]
    resolved = source_identity(tag, sha)
    require(git("rev-parse", "HEAD") == sha, "Build checkout changed")
    controller = os.environ["CONTROLLER_SHA"]
    expected = expected_identity(tag, sha, resolved["tree"])
    report = pathlib.Path("cexing/dist/ci")
    identity = json.loads((report / "build-identity.json").read_text())
    require(
        identity["commit"] == sha and identity["tree"] == resolved["tree"],
        "Wrong Full output",
    )
    require(
        identity["signed"] is False and identity["deviceValidated"] is False,
        "Wrong Full signing/device state",
    )
    hap_hashes = verify_haps(report, tag, identity)
    target = pathlib.Path("cexing/dist/release")
    require(not target.exists(), "Release staging already exists")
    target.mkdir()
    for name in BASE | hap_hashes.keys():
        shutil.copyfile(report / name, target / name)
    for name in ["GEOIP-CC-BY-SA-4.0.txt", "CHACHA20-LICENSE.txt"]:
        (target / name).write_bytes(
            command(["git", "show", controller + ":third_party/release/" + name])
        )
    clt = pathlib.Path(os.environ.get("HARMONYOS_CLT_ROOT", "command-line-tools"))
    native = clt / "sdk/default/openharmony/native"
    for src, name in [
        (native / "llvm/NOTICE", "LLVM-RUNTIME-NOTICE.txt"),
        (native / "NOTICE.txt", "NATIVE-RUNTIME-NOTICE.txt"),
        (
            pathlib.Path(command(["go", "env", "GOROOT"]).decode().strip()) / "LICENSE",
            "GO-RUNTIME-LICENSE.txt",
        ),
    ]:
        shutil.copyfile(src, target / name)
    (target / "release-provenance.json").write_text(
        json.dumps({**expected, "signed": False, "deviceValidated": False}, indent=2)
        + "\n"
    )
    notices = f"""# 对应源码与补充声明\n\n项目 GPL-3.0，无担保。cexing-sources.tar.gz 在同一 Release 免费提供：\n项目全部受跟踪源码、构建脚本和补丁（{sha}），实际链接 Go 模块的原始\n源码 ZIP/go.mod/版本元数据（Go Sum 与构建身份逐项匹配），以及锁定 Zashboard 源码。\n源码包另含本次固定输入生成的 geoip.dat，摘要与构建身份匹配；\n数据来源快照和转换脚本在 geodata-build 下。\n源码 ZIP 保留各组件许可；Go 标准运行库按本次工具链版本和附带 BSD 正文提供，\n官方下载 https://go.dev/dl/ 。按项目 docs/how-to/build.md、docs/how-to/zashboard.md 重建，\nAlpha 兼容、inbound-policy 与 gVisor 补丁由 prepare-core-patches.py 统一应用并记录身份；不宣称 HAP 逐字节可复现。\n发行控制脚本来自单独的 {controller}，也在源码包内；未改写 tag 或原构建报告。\n\nSmart 统计策略按上游项目 GPL 声明（统计组显式关闭 LightGBM 模型与联网下载，构建不包含 Model.bin）；\n项目补丁与完整 GPL 正文随包。Zashboard MIT、Fira Sans SIL OFL、纹理 CC BY\n归属和离线规则 MIT 正文保留在 HAP、锁定源码及第三方声明中。\nmetacubex/chacha 的 chacha/ 保留 Andreas Auernhammer 版权，补充 aead/chacha20\n的 MIT 正文（CHACHA20-LICENSE.txt）；fork 修改保留在精确模块源码。\nlibc++_shared.so 的 LLVM Apache-2.0 with LLVM Exceptions 与 native notices 随包。\n仅分发声明文本及所需运行库，不分发 SDK/NDK/工具、签名材料或用户配置。\nmodule-notices 中 graph-only 模块不在二进制实际链接列表。CI 的 distributionApproved\n等原值保留；来源清单和构建成功不是许可授权或法律认证。\n"""
    # Reuse the exact notice included in the HAP; preserve unresolved source limits.
    fixed_mrs = identity["geodata"].get("policy") == "fixed-mrs"
    if fixed_mrs:
        notices = notices.replace(
            "源码包另含本次固定输入生成的 geoip.dat，摘要与构建身份匹配；\n数据来源快照和转换脚本在 geodata-build 下。",
            "源码包包含固定 MRS、源码生成器、原始快照和各自许可；摘要与构建身份匹配。",
        )
    notice = (
        "third_party/routing-rules/NOTICE.md"
        if fixed_mrs
        else "third_party/geodata/NOTICE.md"
    )
    notices += "\n" + pathlib.Path(notice).read_text()
    (target / "SOURCE-NOTICES.md").write_text(notices)
    with tempfile.TemporaryDirectory() as temp:
        temp = pathlib.Path(temp)
        sources = temp / "sources"
        sources.mkdir()
        (sources / "Cexing.tar.gz").write_bytes(
            command(["git", "archive", "--format=tar.gz", sha])
        )
        (sources / "release-controller.tar.gz").write_bytes(
            command(
                [
                    "git",
                    "archive",
                    "--format=tar.gz",
                    controller,
                    ".github/workflows",
                    "scripts/ci/release.py",
                    "third_party/release",
                ]
            )
        )
        if not fixed_mrs:
            geo = identity["geodata"]
            source_inputs = pathlib.Path("cexing/dist/geodata-inputs")
            geo_sources = sources / "geodata"
            geo_sources.mkdir()
            for name, expected_sha in [
                ("geoip.dat", geo["geoipSource"]["sha256"]),
            ]:
                input_path = source_inputs / name
                require(
                    input_path.is_file() and digest(input_path) == expected_sha,
                    "Wrong GeoData source input: " + name,
                )
                shutil.copyfile(input_path, geo_sources / name)
            (geo_sources / "identity.json").write_text(json.dumps(geo, indent=2) + "\n")
            for path in json.loads(
                pathlib.Path("third_party/geodata/source-materials.json").read_text()
            ):
                source = pathlib.Path(path)
                require(
                    not source.is_absolute()
                    and ".." not in source.parts
                    and source.is_file()
                    and digest(source) == identity["inputs"][path],
                    "Wrong GeoData build source: " + path,
                )
                destination = sources / "geodata-build" / source
                destination.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(source, destination)
            tool_module_sources(temp)
        module_sources(identity, temp)
        z = json.loads(pathlib.Path("third_party/zashboard/source.json").read_text())
        require(
            z["repository"] == "https://github.com/Starfie1d1272/zashboard"
            and SHA.fullmatch(z["sha"]),
            "Unexpected panel source",
        )
        (sources / "Zashboard.tar.gz").write_bytes(
            command(["gh", "api", "repos/Starfie1d1272/zashboard/tarball/" + z["sha"]])
        )
        shutil.copyfile(target / "SOURCE-NOTICES.md", sources / "README.md")
        with tarfile.open(
            target / "cexing-sources.tar.gz", "w:gz", compresslevel=1
        ) as archive:
            archive.add(sources, arcname="sources")
    hap_notes = f"HAP SHA-256：`{identity['hapSha256']}`"
    if HAP_NO_ACL in hap_hashes:
        hap_notes = f"""- `{HAP}`：适用于签名 Profile 已获 `KEEP_BACKGROUND_RUNNING_SYSTEM` 授权的设备，可尝试计算任务模式；不保证深睡不断线或免于系统回收。SHA-256：`{hap_hashes[HAP]}`
- `{HAP_NO_ACL}`：兼容包，不需要此受限 ACL；普通签名仍须满足平台要求，深睡或低流量时实况窗可能被系统撤销。SHA-256：`{hap_hashes[HAP_NO_ACL]}`

两包包名相同，不可并存。覆盖升级前须确保应用签名身份一致。"""
    if fixed_mrs:
        notes = f"""策星是为 HarmonyOS 打造的原生智能分流客户端。导入自己的订阅，即可开启日常连接与独立 AI 出口。

### 主要功能

- **智能分流与自动选线**：保留订阅中的可用节点与代理提供者，Mihomo Smart 搭配内置离线域名和中国大陆 IPv4/IPv6 规则，无需手动配置 YAML 或下载规则。
- **独立 AI 出口**：通用出口组覆盖 ChatGPT / OpenAI、Claude、Gemini、Copilot 等服务，可自动选线、固定节点或暂停。OpenAI、Claude、Gemini 可分别设置；固定节点失效时会提示重新选择。
- **原生界面与内置 Zashboard**：连接、订阅和设置使用原生 ArkUI，支持桌面卡片。在内置面板查看实时流量、连接、节点延迟、规则命中和日志，切换节点、管理策略。
- **后台运行与恢复**：针对 Wi-Fi 与蜂窝切换、锁屏及订阅更新做了优化。可通过系统后台任务支持连接，意外中断时按设置尝试恢复；主动断开后保持断开。

### 下载与安装

- **优先下载 `{HAP}`**：签名 Profile 获得计算任务权限后，可使用计算任务模式。
- **兼容包 `{HAP_NO_ACL}`**：若签名工具提示缺少 `KEEP_BACKGROUND_RUNNING_SYSTEM` 权限，改用此包。深睡或低流量时，实况窗可能被系统撤销。

两种 HAP 均需在本地签名后安装，选其一即可。覆盖升级请使用原安装的签名身份。

- [签名与安装指南](https://github.com/{REPO}/blob/{sha}/docs/how-to/device.md) · [文件校验（SHA256SUMS）](https://github.com/{REPO}/releases/download/{tag}/SHA256SUMS)
- [对应源码和补充声明](https://github.com/{REPO}/releases/download/{tag}/cexing-sources.tar.gz) · [分流规则来源与许可](https://github.com/{REPO}/releases/download/{tag}/SOURCE-NOTICES.md)
- [构建记录](https://github.com/{REPO}/actions/runs/{expected["runId"]})
"""
    else:
        notes = f"""策星 Cexing {tag}

ARM64 未签名 HAP；包名 `com.starfie1d.cexing`，版本 {tag[1:]} / {identity["app"]["versionCode"]}。

选择适用的 HAP 并下载 `SHA256SUMS`，核对摘要后使用本地签名工具安装。

{hap_notes}

[GeoIP 来源与许可声明](https://github.com/{REPO}/releases/download/{tag}/SOURCE-NOTICES.md)；
[对应源码和补充声明](https://github.com/{REPO}/releases/download/{tag}/cexing-sources.tar.gz)。
源码提交 [{sha}](https://github.com/{REPO}/tree/{sha})，构建记录 [CI {expected["runId"]}](https://github.com/{REPO}/actions/runs/{expected["runId"]})。
"""
    (target / "release-notes.md").write_text(notes)
    checksums(target, FILES | hap_hashes.keys())
    verify(target, expected)
    print("PASS: source/notice release bundle matches the clean tag build")


def api(path, method="GET", payload=None, optional=False):
    args = ["gh", "api", path, "--method", method]
    if payload is not None:
        args += ["--input", "-"]
    result = subprocess.run(
        args,
        input=None if payload is None else json.dumps(payload).encode(),
        capture_output=True,
    )
    try:
        value = json.loads(result.stdout)
    except json.JSONDecodeError:
        raise ValueError("Non-JSON GitHub API response") from None
    if optional and result.returncode and value.get("status") == "404":
        return None
    require(result.returncode == 0, "GitHub API failed; publication stopped")
    return value


def find_release(tag):
    # GET /releases/tags/{tag} omits drafts, even with the current owner connection.
    # List all pages, including drafts; never confuse an API error with absence.
    matches = []
    for page in range(1, 101):
        rows = api(API + f"/releases?per_page=100&page={page}")
        require(
            isinstance(rows, list) and all(isinstance(row, dict) for row in rows),
            "Invalid release listing",
        )
        matches.extend(row for row in rows if row.get("tag_name") == tag)
        if len(rows) < 100:
            break
    else:
        raise ValueError("Release listing exceeded pagination limit")
    require(
        len(matches) <= 1, "Multiple releases use this tag; manual inspection required"
    )
    return matches[0] if matches else None


def remote_commit(tag):
    obj = api(API + "/git/ref/tags/" + tag)["object"]
    # Support lightweight and annotated tags without altering them.
    for _ in range(5):
        if obj["type"] == "commit":
            return obj["sha"]
        require(
            obj["type"] == "tag" and SHA.fullmatch(obj["sha"]), "Unexpected tag object"
        )
        obj = api(API + "/git/tags/" + obj["sha"])["object"]
    raise ValueError("Tag indirection limit exceeded")


def reconcile(remote, folder, hashes):
    """Check the entire existing set before any mutation; never replace a file."""
    names = [a["name"] for a in remote["assets"]]
    require(
        len(names) == len(set(names)) and set(names) <= set(hashes),
        "Unexpected/duplicate existing assets",
    )
    for asset in remote["assets"]:
        name = asset["name"]
        require(
            asset["size"] == (folder / name).stat().st_size
            and asset.get("digest") == "sha256:" + hashes[name],
            "Existing asset differs: " + name,
        )
    require(
        remote["draft"] or set(names) == set(hashes), "Incomplete published release"
    )
    require(not remote["prerelease"], "Existing release is prerelease")
    return set(hashes) - set(names)


def publish(folder):
    tag, sha, tree = (
        os.environ["RELEASE_TAG"],
        os.environ["SOURCE_SHA"],
        os.environ["SOURCE_TREE"],
    )
    os.environ["CONTROLLER_SHA"] = os.environ["GITHUB_WORKFLOW_SHA"]
    expected = expected_identity(tag, sha, tree)
    hashes = verify(folder, expected)
    identity = json.loads((folder / "build-identity.json").read_text())
    app = identity["app"]
    require(
        str(app["versionCode"]) == os.environ["VERSION_CODE"],
        "Wrong preflight versionCode",
    )
    require(remote_commit(tag) == sha, "Live tag changed; refusing publication")
    latest = api(API + "/releases/latest", optional=True)
    if latest is not None:
        prior = TAG.fullmatch(latest["tag_name"])
        current = TAG.fullmatch(tag)
        require(
            prior is not None
            and tuple(map(int, prior.groups())) <= tuple(map(int, current.groups())),
            "A newer or unrecognized latest Release exists; refusing to downgrade",
        )
    release_title = (
        "Cexing " + tag[1:]
        if identity["geodata"].get("policy") == "fixed-mrs"
        else "策星 Cexing " + tag
    )
    remote = find_release(tag)
    if remote is not None:
        require(remote["tag_name"] == tag, "Wrong existing release")
        missing = reconcile(remote, folder, hashes)
    else:
        missing = set(hashes)
        remote = api(
            API + "/releases",
            "POST",
            {
                "tag_name": tag,
                "target_commitish": sha,
                "name": release_title,
                "draft": True,
                "prerelease": False,
                "body": (folder / "release-notes.md").read_text(),
            },
        )
    require(remote_commit(tag) == sha, "Live tag changed before asset upload")
    for name in sorted(missing):
        require(remote["draft"], "Cannot add files to published release")
        command(["gh", "release", "upload", tag, str(folder / name), "--repo", REPO])
    remote = api(API + "/releases/" + str(remote["id"]))
    require(not reconcile(remote, folder, hashes), "Incomplete upload")
    require(remote_commit(tag) == sha, "Live tag changed before publication")
    if remote["draft"]:
        remote = api(
            API + "/releases/" + str(remote["id"]),
            "PATCH",
            {
                "draft": False,
                "prerelease": False,
                "make_latest": "true",
                "name": release_title,
                "body": (folder / "release-notes.md").read_text(),
            },
        )

    # Anonymous public byte verification, not only server-side digest metadata.
    def public_check(asset):
        h = hashlib.sha256()
        with urllib.request.urlopen(
            asset["browser_download_url"], timeout=120
        ) as stream:
            for chunk in iter(lambda: stream.read(1024 * 1024), b""):
                h.update(chunk)
        require(
            h.hexdigest() == hashes[asset["name"]], "Public download digest mismatch"
        )

    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
        list(pool.map(public_check, remote["assets"]))
    latest = api(API + "/releases/latest")
    require(
        latest["id"] == remote["id"]
        and not latest["draft"]
        and not latest["prerelease"],
        "Latest API mismatch",
    )
    require(remote_commit(tag) == sha, "Live tag changed after publication")
    summary = {
        "release": remote["html_url"],
        "tagCommit": sha,
        "latest": True,
        "publicAssetSha256": hashes,
        "hap": next(
            a["browser_download_url"] for a in remote["assets"] if a["name"] == HAP
        ),
    }
    with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as output:
        output.write("```json\n" + json.dumps(summary, indent=2) + "\n```\n")
    print("PASS: exact tag, ordinary latest Release and every public asset digest")


if __name__ == "__main__":
    try:
        if sys.argv[1:] == ["resolve"]:
            resolve()
        elif sys.argv[1:] == ["package"]:
            package()
        elif len(sys.argv) == 3 and sys.argv[1] == "publish":
            publish(pathlib.Path(sys.argv[2]))
        else:
            raise ValueError("Expected resolve, package or publish DIRECTORY")
    except (ValueError, KeyError, OSError, json.JSONDecodeError):
        # Never print auth errors, redirect URLs or untrusted artifact values.
        raise SystemExit(
            "Release validation/operation failed; no tag or asset is replaced. Inspect the failed step."
        ) from None
