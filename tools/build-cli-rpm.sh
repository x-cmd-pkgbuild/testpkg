#!/bin/sh
# 打一个通用 CLI 的 rpm。
#
#   build-cli-rpm.sh <包名> <版本> <架构> <上游 URL> <sha256> <输出目录> [描述]
#
#   包名      spinip
#   版本      0.3.0
#   架构      x86_64 | aarch64 | noarch
#   上游      release 里的产物 URL（tarball / zip / 裸二进制都行）
#   sha256    上游产物的校验和
#   输出目录  dist/
#
# 产物名：<包名>-<版本>-1.<架构>.rpm
#
# 注意：这里**不签名**（签名要生态的私钥，CI 里才有）。
set -e

name="$1"; version="$2"; arch="$3"; url="$4"; sha="$5"; out="$6"; desc="${7:-$name}"

for v in "$name" "$version" "$arch" "$url" "$sha" "$out"; do
  [ -n "$v" ] || { echo "用法：build-cli-rpm.sh <包名> <版本> <架构> <URL> <sha256> <输出目录> [描述]" >&2; exit 1; }
done

case "$out" in
  /*) ;;
  *) out="$PWD/$out" ;;
esac
mkdir -p "$out"

TOP=/tmp/cli-rpm
rm -rf "$TOP"
mkdir -p "$TOP/BUILD" "$TOP/RPMS" "$TOP/SOURCES" "$TOP/SPECS" "$TOP/SRPMS" "$TOP/BUILDROOT"

# 取上游产物里的二进制 —— 三种归档布局都认（bin/<名> / <目录>/<名> / <名>）
bash /tools/fetch_binary.sh "$url" "$sha" "$name" "$TOP/SOURCES/$name"

cat > "$TOP/SPECS/$name.spec" <<EOF
Name:           $name
Version:        $version
Release:        1
Summary:        $desc
License:        MIT
URL:            https://www.x-cmd.com
BuildArch:      $arch
BuildRoot:      $TOP/BUILDROOT

%description
$desc

%prep

%build

%install
mkdir -p %{buildroot}%{_bindir}
install -m 755 $TOP/SOURCES/$name %{buildroot}%{_bindir}/$name

%files
%{_bindir}/$name

%changelog
* Thu Jan 01 2026 x-cmd <bot@x-cmd.com> - $version-1
- Repacked by x-cmd
EOF

rpmbuild --define "_topdir $TOP" \
         --define "_builddir $TOP/BUILD" \
         --define "_rpmdir $TOP/RPMS" \
         --define "_srcrpmdir $TOP/SRPMS" \
         --define "_specdir $TOP/SPECS" \
         --define "_sourcedir $TOP/SOURCES" \
         -bb "$TOP/SPECS/$name.spec" >/tmp/cli-rpm.log 2>&1 || {
  echo "rpmbuild 失败，日志在 /tmp/cli-rpm.log" >&2
  tail -20 /tmp/cli-rpm.log >&2
  exit 1
}

built=$(find "$TOP/RPMS" -name '*.rpm' | head -1)
[ -n "$built" ] || { echo "没产出 rpm" >&2; exit 1; }
cp "$built" "$out/"
echo "产出 $out/$(basename "$built") ($(wc -c < "$built") 字节)"
