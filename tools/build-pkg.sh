#!/bin/sh
# 打一个 .pkg.tar.zst（pacman 包）并加入仓库 db。
#
# 用法（在 arch 容器里跑，容器架构要跟目标架构一致）：
#   build-pkg.sh <包名> <版本> <架构> <上游二进制 URL> <sha256> <输出目录> <db 名>
#
#   包名      zhhz
#   版本      0.8.4          （pacman 的 pkgver 不带 -r0）
#   架构      x86_64 | aarch64
#   上游      release 里的产物 URL（tarball / zip / 裸二进制都行）
#   sha256    上游产物的校验和
#   输出目录  dist/
#   db 名     x-cmd.db        （db 文件名前缀）
#
# 产物名：<包名>-<版本>-<pkgrel>-<架构>.pkg.tar.zst
#
# 注意：pacman 的 db 里 %FILENAME% 是**相对路径** —— 客户端按
# "Server URL + %FILENAME%" 取包。所以包必须出现在 Server 指向的
# 目录里；本站由 worker 把 release 资产映射到那个路径。
set -e

name="$1"; version="$2"; arch="$3"; url="$4"; sha="$5"; out="$6"; db="$7"; rel="${8:-1}"

for v in "$name" "$version" "$arch" "$url" "$sha" "$out" "$db"; do
  [ -n "$v" ] || { echo "用法：build-pkg.sh <包名> <版本> <架构> <URL> <sha256> <输出目录> <db 名> [pkgrel]" >&2; exit 1; }
done

# pkgrel：同一包名+版本的**不同架构**必须用不同 rel ——
# 否则 repo-add 认为它们是同一个包，后一个把前一个覆盖掉（db 里就只剩一个架构）

# 输出目录转绝对路径 —— 脚本内部会 cd，相对路径会失效
case "$out" in
  /*) ;;
  *) out="$PWD/$out" ;;
esac

# repo-add 只读 .PKGINFO 里的 arch，不挑宿主架构 ⇒ 允许交叉打包。
# 但默认仍然拦一下（打错架构的包很难查）；ALLOW_CROSS=1 时放行。
host_arch=$(uname -m)
if [ "${ALLOW_CROSS:-0}" != "1" ]; then
  case "$arch" in
    x86_64) [ "$host_arch" = "x86_64" ] || { echo "架构不匹配：宿主 $host_arch，要打 $arch（交叉打包请设 ALLOW_CROSS=1）" >&2; exit 1; } ;;
    aarch64) [ "$host_arch" = "aarch64" ] || { echo "架构不匹配：宿主 $host_arch，要打 $arch（交叉打包请设 ALLOW_CROSS=1）" >&2; exit 1; } ;;
  esac
fi

# 工作目录（bind mount 上 chown 不了时改用容器内目录）
WORK="${WORK:-/work}"
rm -rf "$WORK"
mkdir -p "$WORK/pkg/usr/bin" "$out"

# 取上游产物里的二进制 —— 三种归档布局都认（bin/<名> / <目录>/<名> / <名>）
bash /tools/fetch_binary.sh "$url" "$sha" "$name" "$WORK/bin"
cp "$WORK/bin" "$WORK/pkg/usr/bin/$name"

# .PKGINFO —— pacman 的包元信息
cat > "$WORK/pkg/.PKGINFO" <<INFO
pkgname = $name
pkgbase = $name
pkgver = $version-$rel
pkgdesc = $name
url = https://github.com/x-cmd
builddate = 0
packager = x-cmd
size = $(wc -c < "$WORK/bin")
arch = $arch
license = Apache-2.0
INFO

# 打成 .pkg.tar.zst
cd "$WORK/pkg"
bsdtar --zstd -cf "$out/${name}-${version}-${rel}-${arch}.pkg.tar.zst" .PKGINFO usr

# db 名：pacman 认的是 <名字>.db（repo-add 只接受 .db / .files 后缀）
case "$db" in
  *.db|*.files) ;;
  *) db="$db.db" ;;
esac

# 加入 db（repo-add 会算 %CSIZE/%ISIZE 与文件清单）
cd "$out"
repo-add "$db".tar.gz *.pkg.tar.zst || {
  echo "repo-add 失败" >&2
  exit 1
}

ls -la "$out"
