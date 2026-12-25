#!/bin/sh
# 造产物：deb / rpm / apk / pacman / conda 五种格式一次出。
#
# 与真包的区别：**没有上游**。资产由本仓自己造（src/ → 确定性 tar.gz），
# 造完按 manifest.yml 核对 sha256 —— 对不上就停。
# 这一步是清单的护栏：产物只要不是确定性的，清单里的校验和就是摆设。
#
# 产物落在 out/ ；CI 把它们传到 release（tag xcmd-test-<版本>）。
#
# 用法：
#   cli/tools/build-all.sh [版本]
# 环境变量：
#   OUT_DIR    默认 out
set -eu

HERE="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$HERE/.." && pwd)"

if [ $# -ge 1 ]; then
    VERSION="$1"
else
    VERSION="$(python3 - "$ROOT/manifest.yml" <<'PYEOF'
import sys, yaml
m = yaml.safe_load(open(sys.argv[1]))
print(m["releases"][0]["version"])
PYEOF
)"
fi
OUT_DIR="${OUT_DIR:-$ROOT/out}"
ASSETS="$OUT_DIR/assets"

mkdir -p "$ASSETS" "$OUT_DIR"
echo "== xcmd-test $VERSION"

# ---- 1. 造资产 + 核对 sha256 ----
python3 - "$ROOT/manifest.yml" "$ROOT" "$ASSETS" "$VERSION" <<'PYEOF'
import hashlib, os, subprocess, sys
manifest, root, assets, version = sys.argv[1:5]
import yaml
m = yaml.safe_load(open(manifest))
rel = next((r for r in m["releases"] if str(r["version"]) == version), None)
if rel is None:
    sys.exit("清单里没有这个版本：" + version)
bad = 0
for tree, a in rel["assets"].items():
    out = os.path.join(assets, a["file"])
    subprocess.run(["python3", os.path.join(root, "tools", "make-tarball.py"),
                    "--src", os.path.join(root, "src"), "--out", out], check=True)
    got = hashlib.sha256(open(out, "rb").read()).hexdigest()
    if got != a["sha256"]:
        print("sha256 对不上：%s\n  清单 %s\n  实际 %s" % (a["file"], a["sha256"], got))
        bad += 1
if bad:
    sys.exit("产物不是确定性的 ⇒ 清单里的校验和失效，先修确定性")
print("资产核对通过：%d 个" % len(rel["assets"]))
PYEOF

# 资产名与 sha256（按 tree 取）
eval "$(python3 - "$ROOT/manifest.yml" "$VERSION" <<'PYEOF'
import sys, yaml
m = yaml.safe_load(open(sys.argv[1]))
rel = next(r for r in m["releases"] if str(r["version"]) == sys.argv[2])
for tree, a in rel["assets"].items():
    key = tree.replace(".", "_").upper()
    print("FILE_%s='%s'" % (key, a["file"]))
    print("SHA_%s='%s'" % (key, a["sha256"]))
PYEOF
)"

DESC="x-cmd pipeline self-test package"
PKG="xcmd-test"

# 资产在容器里是 /assets/<file>（file:// 协议）
url_of() { echo "file:///assets/$1"; }

# ---- 2. deb（需要 ar ⇒ debian 容器）----
docker run --rm --platform linux/amd64 \
    -v "$ASSETS:/assets:ro" -v "$OUT_DIR:/out" -v "$HERE:/tools:ro" \
    public.ecr.aws/docker/library/debian:12 sh -c '
        apt-get update -qq >/dev/null 2>&1
        apt-get install -y -qq binutils xz-utils curl >/dev/null 2>&1
        sh /tools/build-cli-deb.sh '"$PKG"' '"$VERSION"' amd64 "'"$(url_of "$FILE_LINUX_X64_ANY")"'" "'"$SHA_LINUX_X64_ANY"'" /out "'"$DESC"'"
        sh /tools/build-cli-deb.sh '"$PKG"' '"$VERSION"' arm64 "'"$(url_of "$FILE_LINUX_ARM64_ANY")"'" "'"$SHA_LINUX_ARM64_ANY"'" /out "'"$DESC"'"
    '

# ---- 3. rpm（需要 rpmbuild ⇒ fedora 容器）----
docker run --rm --platform linux/amd64 \
    -v "$ASSETS:/assets:ro" -v "$OUT_DIR:/out" -v "$HERE:/tools:ro" \
    quay.io/fedora/fedora:41 sh -c '
        dnf install -y -q rpm-build curl >/dev/null 2>&1
        sh /tools/build-cli-rpm.sh '"$PKG"' '"$VERSION"' x86_64 "'"$(url_of "$FILE_LINUX_X64_ANY")"'" "'"$SHA_LINUX_X64_ANY"'" /out "'"$DESC"'"
    '

# rpm aarch64：rpmbuild 不接受交叉编译 ⇒ 换 arm64 容器
docker run --rm --platform linux/arm64 \
    -v "$ASSETS:/assets:ro" -v "$OUT_DIR:/out" -v "$HERE:/tools:ro" \
    quay.io/fedora/fedora:41 sh -c '
        dnf install -y -q rpm-build curl >/dev/null 2>&1
        sh /tools/build-cli-rpm.sh '"$PKG"' '"$VERSION"' aarch64 "'"$(url_of "$FILE_LINUX_ARM64_ANY")"'" "'"$SHA_LINUX_ARM64_ANY"'" /out "'"$DESC"'"
    '

# ---- 4. apk（需要 abuild ⇒ alpine 容器）----
docker run --rm --platform linux/amd64 \
    -v "$ASSETS:/assets:ro" -v "$OUT_DIR:/out" -v "$HERE:/tools:ro" \
    public.ecr.aws/docker/library/alpine:latest sh -c '
        apk add --no-cache abuild bash curl xz openssl build-base >/dev/null 2>&1
        export WORK=/tmp/abuild
        mkdir -p "$WORK"
        sh /tools/build-apk.sh '"$PKG"' '"$VERSION"' x86_64 "'"$(url_of "$FILE_LINUX_X64_ANY")"'" "'"$SHA_LINUX_X64_ANY"'" /out
    '

# apk aarch64：abuild 只构宿主架构 ⇒ 换 arm64 容器
docker run --rm --platform linux/arm64 \
    -v "$ASSETS:/assets:ro" -v "$OUT_DIR:/out" -v "$HERE:/tools:ro" \
    public.ecr.aws/docker/library/alpine:latest sh -c '
        apk add --no-cache abuild bash curl xz openssl build-base >/dev/null 2>&1
        export WORK=/tmp/abuild
        mkdir -p "$WORK"
        sh /tools/build-apk.sh '"$PKG"' '"$VERSION"' aarch64 "'"$(url_of "$FILE_LINUX_ARM64_ANY")"'" "'"$SHA_LINUX_ARM64_ANY"'" /out
    '

# ---- 5. pacman（需要 repo-add ⇒ arch 容器）----
docker run --rm --platform linux/amd64 \
    -v "$ASSETS:/assets:ro" -v "$OUT_DIR:/out" -v "$HERE:/tools:ro" \
    quay.io/archlinux/archlinux:latest sh -c '
        export WORK=/tmp/pacwork
        mkdir -p "$WORK"
        sh /tools/build-pkg.sh '"$PKG"' '"$VERSION"' x86_64 "'"$(url_of "$FILE_LINUX_X64_ANY")"'" "'"$SHA_LINUX_X64_ANY"'" /out xcmd-test
    '

# ---- 6. conda（纯 python：封装上游二进制）----
python3 "$HERE/build_conda.py" "$ROOT/manifest.yml" --out-dir "$OUT_DIR/channel" \
    --base-url "https://example.invalid/xcmd-test/$VERSION" --asset-dir "$ASSETS"

# conda 的包名要带 subdir 前缀（同名资产会互相覆盖）
for f in "$OUT_DIR"/channel/*/*.conda; do
    [ -e "$f" ] || continue
    sub="$(basename "$(dirname "$f")")"
    mv "$f" "$OUT_DIR/$sub-$(basename "$f")"
    rmdir "$OUT_DIR/channel/$sub" 2>/dev/null || true
done

echo
echo "产物："
ls -l "$OUT_DIR" | grep -v '^total'
