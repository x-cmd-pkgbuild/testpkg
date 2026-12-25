#!/usr/bin/env python3
"""把上游的预编译产物封成 conda 的 .conda 包。

.conda = 一个 zip 容器：
    metadata.json         {"conda_pkg_format_version": 2}
    info-<name>.tar.zst   info/ 目录（index.json / paths.json / files / about.json）
    pkg-<name>.tar.zst    包内容（bin/<name>）

为什么要自己写：rattler-build 要交叉编译工具链才能出 linux-64；
我们的产物本来就是编好的静态二进制 —— 只要打包，不需要编译。
格式按 conda 的 .conda v2 规范，产物由 pixi / conda / mamba 实测验过。

这是**产物构建器**（.conda 打包），属母版仓：产物归各 pkg 仓 / 频道，
conda-pkg 仓只留 metadata（清单与索引）。

用法：
    python3 tools/build_conda.py manifest/zhhz.yml --out-dir channel
    python3 tools/build_conda.py manifest/zhhz.yml --out-dir channel \
            --only linux-64 --asset-dir /tmp/assets     # 用本地已有资产，不联网
"""

import argparse
import hashlib
import io
import json
import os
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time
import urllib.request
import zipfile

try:
    import yaml
except ImportError:
    sys.exit("需要 PyYAML：pip3 install pyyaml")

try:
    import zstandard
except ImportError:
    sys.exit("需要 zstandard：pip3 install zstandard")


# 同一平台的变体（gnu / musl / any）—— conda 取 gnu（生态是 glibc）
VARIANT_PRIORITY = {"any": 0, "gnu": 1, "musl": 2}

# x-cmd tree 标识 → conda subdir
TREE_TO_SUBDIR = {
    "darwin.arm64": "osx-arm64",
    "darwin.x64": "osx-64",
    "linux.arm64": "linux-aarch64",
    "linux.x64": "linux-64",
    "win.x64": "win-64",
    "windows.x64": "win-64",
    "win.arm64": "win-arm64",
    "windows.arm64": "win-arm64",
}

# subdir → (platform, arch)
SUBDIR_INFO = {
    "linux-64": ("linux", "x86_64"),
    "linux-aarch64": ("linux", "aarch64"),
    "osx-64": ("osx", "x86_64"),
    "osx-arm64": ("osx", "arm64"),
    "win-64": ("win", "x86_64"),
    "win-arm64": ("win", "aarch64"),
    "noarch": ("noarch", "noarch"),
}

WIN_EXT = ".exe"


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def md5_file(path):
    h = hashlib.md5()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def variant_of(tree):
    """tree 的第三段是变体（gnu / musl / any）；旧的「.0」当 any。"""
    parts = tree.split(".")
    if len(parts) < 3:
        return "any"
    v = parts[2]
    return "any" if v in ("0", "") else v


def fetch_asset(asset, asset_dir, base_url=None):
    """取资产到本地：优先用 asset_dir 里已有的（省得联网），否则下载。

    资产可以有两种写法：
      {url, sha256}            —— 直接给地址
      {file, sha256} + base_url —— 给文件名 + 基础地址（打包器用这个）
    """
    url = asset.get("url")
    if not url:
        if not base_url:
            raise SystemExit("资产没有 url，也没有给 base_url")
        url = base_url.rstrip("/") + "/" + asset["file"]
    name = url.rsplit("/", 1)[-1]
    if asset_dir:
        cand = os.path.join(asset_dir, name)
        if os.path.exists(cand):
            return cand
    if url.startswith("file://"):
        return url[len("file://"):]
    out = os.path.join(tempfile.mkdtemp(prefix="conda-asset-"), name)
    log(f"download {url}")
    with urllib.request.urlopen(url, timeout=120) as r, open(out, "wb") as f:
        shutil.copyfileobj(r, f)
    return out


def extract_binary(archive_path, pkg_name, is_win):
    """从上游产物里挑出那个可执行文件，返回 (二进制内容, 包内路径)。

    支持三种上游布局：
      bin/<name>            —— 常规
      <dir>/<name>          —— 顶层一个目录（spinip）
      <name>                —— 顶层单个文件（token-actuary）
    也支持 zip 资产（spinip 的 Windows 包是 zip）。
    """
    work = tempfile.mkdtemp(prefix="conda-unpack-")
    want_names = {pkg_name, pkg_name + WIN_EXT} if is_win else {pkg_name}

    if archive_path.endswith(".zip"):
        with zipfile.ZipFile(archive_path) as zf:
            infos = [i for i in zf.infolist() if not i.is_dir()]
            picked = None
            for i in infos:
                if os.path.basename(i.filename) in want_names:
                    picked = i
                    break
            if picked is None:
                cands = [i for i in infos if (i.external_attr >> 16) & 0o111]
                if not cands:
                    cands = infos
                if not cands:
                    sys.exit(f"{archive_path} 里找不到可执行文件")
                picked = max(cands, key=lambda i: i.file_size)
            data = zf.read(picked)
    else:
        with tarfile.open(archive_path) as tf:
            members = [m for m in tf.getmembers() if m.isfile()]
            picked = None
            for m in members:
                if os.path.basename(m.name) in want_names and m.mode & 0o111:
                    picked = m
                    break
            if picked is None:
                cands = [m for m in members if m.mode & 0o111 and m.size > 0]
                if not cands:
                    cands = members
                if not cands:
                    sys.exit(f"{archive_path} 里找不到可执行文件")
                picked = max(cands, key=lambda m: m.size)
            data = tf.extractfile(picked).read()

    in_pkg = f"bin/{pkg_name}{WIN_EXT if is_win else ''}"
    return data, in_pkg, work


def tar_zst_bytes(entries):
    """entries: [(归档内路径, 内容 bytes, 权限)] → tar.zst 字节流。"""
    tar_buf = io.BytesIO()
    with tarfile.open(fileobj=tar_buf, mode="w", format=tarfile.GNU_FORMAT) as tf:
        for arcname, data, mode in entries:
            ti = tarfile.TarInfo(arcname)
            ti.size = len(data)
            ti.mode = mode
            ti.mtime = 0
            ti.uid = ti.gid = 0
            ti.uname = ti.gname = ""
            tf.addfile(ti, io.BytesIO(data))
    cctx = zstandard.ZstdCompressor(level=19)
    return cctx.compress(tar_buf.getvalue())


def build_conda(pkg, version, build, subdir, binary, in_pkg, out_path, meta):
    platform, arch = SUBDIR_INFO[subdir]
    is_win = platform == "win"
    pkg_name = pkg["name"]
    # 时间戳固定 ⇒ 同样的输入产出同样的字节（可复现）
    # SOURCE_DATE_EPOCH 优先，其次清单里的 timestamp，最后用默认值
    epoch = os.environ.get("SOURCE_DATE_EPOCH")
    if epoch:
        timestamp = int(epoch) * 1000
    else:
        timestamp = int(meta.get("timestamp") or 1767225600000)

    bin_sha = hashlib.sha256(binary).hexdigest()
    bin_md5 = hashlib.md5(binary).hexdigest()

    index_json = {
        "name": pkg_name,
        "version": version,
        "build": build,
        "build_number": 0,
        "subdir": subdir,
        "platform": platform,
        "arch": arch,
        "depends": [],            # 零依赖：不碰用户的 conda-forge 依赖树
        "constrains": [],
        "license": pkg.get("license", "Unknown"),
        "license_family": pkg.get("license", "Unknown"),
        "timestamp": timestamp,
    }
    # paths.json 用 conda 现有的 map 形式（"paths" 数组 + "paths_version"）
    # —— rattler（pixi/mamba）只认这个；老的裸数组形式会被当成 map 读然后报类型错
    paths_json = {
        "paths": [
            {
                "_path": in_pkg,
                "path_type": "hardlink",
                "sha256": bin_sha,
                "size_in_bytes": len(binary),
            }
        ],
        "paths_version": 1,
    }
    about = {
        "home": pkg.get("homepage", ""),
        "license": pkg.get("license", "Unknown"),
        "summary": pkg.get("summary", ""),
        "dev_url": pkg.get("homepage", ""),
    }
    hash_input = {
        "url": meta.get("asset_url", ""),
        "sha256": meta.get("asset_sha256", ""),
    }
    files_txt = (in_pkg + "\n").encode()

    info_entries = [
        ("info/index.json", json.dumps(index_json, indent=2).encode(), 0o644),
        ("info/paths.json", json.dumps(paths_json, indent=2).encode(), 0o644),
        ("info/about.json", json.dumps(about, indent=2).encode(), 0o644),
        ("info/hash_input.json", json.dumps(hash_input, indent=2).encode(), 0o644),
        ("info/files", files_txt, 0o644),
    ]
    pkg_entries = [(in_pkg, binary, 0o755)]

    info_zst = tar_zst_bytes(info_entries)
    pkg_zst = tar_zst_bytes(pkg_entries)

    os.makedirs(os.path.dirname(out_path), exist_ok=True)
    stem = f"{pkg_name}-{version}-{build}"
    # zip 里的时间戳也固定 ⇒ 同样的输入产出同样的字节
    fixed_dt = (2026, 1, 1, 0, 0, 0)
    with zipfile.ZipFile(out_path, "w", zipfile.ZIP_STORED) as zf:
        for arcname, data in (
            ("metadata.json", json.dumps({"conda_pkg_format_version": 2}).encode()),
            (f"info-{stem}.tar.zst", info_zst),
            (f"pkg-{stem}.tar.zst", pkg_zst),
        ):
            zi = zipfile.ZipInfo(arcname, date_time=fixed_dt)
            zi.compress_type = zipfile.ZIP_STORED
            zi.external_attr = 0o644 << 16
            zf.writestr(zi, data)
    return out_path


def log(msg):
    print(msg, file=sys.stderr)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("manifest")
    ap.add_argument("--out-dir", default="channel")
    ap.add_argument("--base-url", default=None, help="资产只给 file 时的基础地址")
    ap.add_argument("--only", action="append", default=[], help="只做这些 subdir")
    ap.add_argument("--asset-dir", default=None, help="本地已有资产目录（免联网）")
    args = ap.parse_args()

    with open(args.manifest, encoding="utf-8") as f:
        pkg = yaml.safe_load(f) or {}

    name = pkg["name"]
    for rel in pkg["releases"]:
        version = str(rel["version"])
        build = str(rel.get("build", 0))
        # 同一 subdir 可能有多个变体（gnu / musl）⇒ 按优先级挑一个
        by_subdir = {}
        for tree, asset in rel.get("assets", {}).items():
            subdir = TREE_TO_SUBDIR.get(".".join(tree.split(".")[0:2]))
            if not subdir:
                sys.exit(f"未知 tree：{tree}")
            pri = VARIANT_PRIORITY.get(variant_of(tree), 0)
            cur = by_subdir.get(subdir)
            if cur is None or pri > cur[0]:
                by_subdir[subdir] = (pri, asset)
        for subdir, (_, asset) in by_subdir.items():
            if args.only and subdir not in args.only:
                continue
            archive = fetch_asset(asset, args.asset_dir, args.base_url)
            asset_url = asset.get("url") or (args.base_url.rstrip("/") + "/" + asset["file"])
            got = sha256_file(archive)
            if got != asset["sha256"]:
                sys.exit(f"sha256 不符：{archive}\n  期望 {asset['sha256']}\n  实际 {got}")
            binary, in_pkg, _ = extract_binary(archive, name, subdir == "win-64")
            out = os.path.join(args.out_dir, subdir, f"{name}-{version}-{build}.conda")
            build_conda(
                pkg, version, build, subdir, binary, in_pkg, out,
                {"asset_url": asset_url, "asset_sha256": asset["sha256"]},
            )
            log(f"built {out} ({os.path.getsize(out)} bytes)")


if __name__ == "__main__":
    main()
