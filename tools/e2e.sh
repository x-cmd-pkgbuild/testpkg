#!/bin/sh
# 端到端：**装上、真跑起来、断言输出**。
#
# 「下载成功」「装上了」都不算过 —— 每个生态都要在干净容器里
# 装出这个包、跑一次命令、把输出逐字对上。
#
# 走的是**生产那套工具**：索引与签名用各生态仓里的 tools/（clone 下来用），
# 不用另写一套 —— 另写一套就等于测了个不存在的东西。
#
# 密钥是**一次性的测试钥匙**：容器里现生成，容器一扔就没了。
# 生产私钥只在 CI 里，本机不落盘（见各生态的 sign workflow）。
#
# 用法：
#   cli/tools/e2e.sh [deb|rpm|apk|pacman|conda|all]
set -eu

HERE="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$HERE/.." && pwd)"
ART="$ROOT/out"
WHICH="${1:-all}"

PKG="xcmd-test"
VERSION="$(python3 - "$ROOT/manifest.yml" <<'PYEOF'
import sys, yaml
print(yaml.safe_load(open(sys.argv[1]))["releases"][0]["version"])
PYEOF
)"

[ -d "$ART" ] || { echo "先造产物：$HERE/build-all.sh" >&2; exit 1; }

# ---- deb ----
run_deb() {
    docker run --rm --platform linux/amd64 \
        -v "$ART:/artifacts:ro" debian:12 bash -e -c '
        set -e
        # 断言：输出必须逐字对上
        expect() {
            got="$1"; want="$2"
            if [ "$got" != "$want" ]; then
                echo "FAIL: 期望 [$want] 实际 [$got]" >&2
                exit 1
            fi
            echo "  ok: $got"
        }
        export DEBIAN_FRONTEND=noninteractive
        apt-get update -qq
        apt-get install -y -qq apt-utils gnupg curl ca-certificates git python3 >/dev/null

        # 生产那套索引与签名工具
        git clone -q --depth=1 https://github.com/x-cmd/deb /srv/deb
        cd /srv/deb
        mkdir -p pool/main/x/xcmd-test
        cp /artifacts/xcmd-test_0.1.0_amd64.deb pool/main/x/xcmd-test/
        cp /artifacts/xcmd-test_0.1.0_arm64.deb pool/main/x/xcmd-test/
        ./tools/make-index.sh pool/main/x

        # 一次性测试钥匙
        export GNUPGHOME=/tmp/gpg
        mkdir -p "$GNUPGHOME"; chmod 700 "$GNUPGHOME"
        gpg --batch --yes --passphrase "" --quick-generate-key \
            "xcmd-test <test@x-cmd.com>" rsa2048 sign never >/dev/null 2>&1
        FPR=$(gpg --batch --list-secret-keys --with-colons | awk -F: "/^fpr:/ {print \$10; exit}")
        gpg --batch --armor --export "$FPR" > /tmp/pub.asc
        export X_CMD_SIGN_KEY="$(gpg --batch --armor --export-secret-keys "$FPR")"
        ./tools/sign.sh clear  dists/stable/InRelease dists/stable/Release
        ./tools/sign.sh detach dists/stable/Release.gpg dists/stable/Release

        (cd /srv/deb && python3 -m http.server 8000 >/tmp/http.log 2>&1 &)
        sleep 2

        # 客户端：验签的源（signed-by，不许 trusted=yes）
        install -d -m 0755 /etc/apt/keyrings
        cp /tmp/pub.asc /etc/apt/keyrings/xcmd-test.asc
        echo "deb [signed-by=/etc/apt/keyrings/xcmd-test.asc] http://127.0.0.1:8000 stable main" \
            > /etc/apt/sources.list.d/xcmd.list
        apt-get update -qq
        apt-get install -y -qq xcmd-test
        expect "$(xcmd-test --version)" "xcmd-test 0.1.0" version
        expect "$(xcmd-test)" "hello from xcmd-test" hello
        expect "$(xcmd-test --lang)" "简体中文 → 繁體中文" lang
    '
}

# ---- rpm ----
run_rpm() {
    docker run --rm --platform linux/amd64 \
        -v "$ART:/artifacts:ro" quay.io/fedora/fedora:41 bash -e -c '
        set -e
        # 断言：输出必须逐字对上
        expect() {
            got="$1"; want="$2"
            if [ "$got" != "$want" ]; then
                echo "FAIL: 期望 [$want] 实际 [$got]" >&2
                exit 1
            fi
            echo "  ok: $got"
        }
        dnf install -y -q createrepo_c gnupg2 rpm-sign curl ca-certificates git python3 >/dev/null

        # 一次性测试钥匙（容器里现生成，容器一扔就没了）
        export GNUPGHOME=/tmp/gpg
        mkdir -p "$GNUPGHOME"; chmod 700 "$GNUPGHOME"
        gpg --batch --yes --passphrase "" --quick-generate-key \
            "xcmd-test <test@x-cmd.com>" rsa2048 sign never >/dev/null 2>&1
        FPR=$(gpg --batch --list-secret-keys --with-colons | awk -F: "/^fpr:/ {print \$10; exit}")
        gpg --batch --armor --export "$FPR" > /tmp/pub.asc

        git clone -q --depth=1 https://github.com/x-cmd/rpm /srv/rpm
        cd /srv/rpm
        mkdir -p Packages
        cp /artifacts/xcmd-test-0.1.0-1.x86_64.rpm Packages/
        cp /artifacts/xcmd-test-0.1.0-1.aarch64.rpm Packages/
        # 包本身也要签 —— dnf 的 gpgcheck=1 验的是**包**的签名，
        # 只签 repomd 的话，dnf 会拒装（"The package is not signed"）。
        rpm --define "_signature gpg" --define "_gpg_name xcmd-test" \
            --define "__gpg /usr/bin/gpg" --define "_gpg_path /tmp/gpg" \
            --addsign Packages/*.rpm
        ./tools/make-index.sh .

        export X_CMD_SIGN_KEY="$(gpg --batch --armor --export-secret-keys "$FPR")"
        ./tools/sign.sh detach repodata/repomd.xml.asc repodata/repomd.xml

        (cd /srv/rpm && python3 -m http.server 8000 >/tmp/http.log 2>&1 &)
        sleep 2

        # 客户端：repo_gpgcheck=1（验 repomd 签名）
        cat > /etc/yum.repos.d/xcmd-test.repo <<REPO
[xcmd-test]
name=xcmd-test
baseurl=http://127.0.0.1:8000/
enabled=1
gpgcheck=1
repo_gpgcheck=1
gpgkey=file:///tmp/pub.asc
REPO
        dnf install -y -q xcmd-test
        expect "$(xcmd-test --version)" "xcmd-test 0.1.0" version
        expect "$(xcmd-test)" "hello from xcmd-test" hello
        expect "$(xcmd-test --lang)" "简体中文 → 繁體中文" lang
    '
}

# ---- apk ----
run_apk() {
    docker run --rm --platform linux/amd64 \
        -v "$ART:/artifacts:ro" public.ecr.aws/docker/library/alpine:latest sh -e -c '
        set -e
        # 断言：输出必须逐字对上
        expect() {
            got="$1"; want="$2"
            if [ "$got" != "$want" ]; then
                echo "FAIL: 期望 [$want] 实际 [$got]" >&2
                exit 1
            fi
            echo "  ok: $got"
        }
        apk add --no-cache curl ca-certificates git bash openssl python3 >/dev/null

        git clone -q --depth=1 https://github.com/x-cmd/apk /srv/apk
        cd /srv/apk
        mkdir -p x86_64 aarch64
        # 索引里的 URL 是 <arch>/<name>-<version>.apk ⇒ 服务端的路径要对上
        cp /artifacts/xcmd-test-0.1.0-r0-x86_64.apk  x86_64/xcmd-test-0.1.0-r0.apk
        cp /artifacts/xcmd-test-0.1.0-r0-aarch64.apk aarch64/xcmd-test-0.1.0-r0.apk

        # 一次性测试钥匙（RSA PEM）⇒ 索引签名 + 公钥进 keyring
        openssl genrsa -out /tmp/key.rsa 2048 2>/dev/null
        openssl rsa -in /tmp/key.rsa -pubout -out /etc/apk/keys/xcmd-test.rsa.pub 2>/dev/null
        for arch in x86_64 aarch64; do
            apk mkndx --allow-untrusted \
                --pkgname-spec "http://127.0.0.1:8000/$arch/\${name}-\${version}.apk" \
                -o /srv/apk/$arch/APKINDEX.tar.gz $arch/*.apk
            apk adbsign --allow-untrusted --sign-key /tmp/key.rsa /srv/apk/$arch/APKINDEX.tar.gz
        done

        (cd /srv/apk && python3 -m http.server 8000 >/tmp/http.log 2>&1 &)
        sleep 2

        # 客户端：索引已签名 ⇒ 不加 --allow-untrusted
        echo "http://127.0.0.1:8000/" > /etc/apk/repositories
        apk update
        apk add xcmd-test
        expect "$(xcmd-test --version)" "xcmd-test 0.1.0" version
        expect "$(xcmd-test)" "hello from xcmd-test" hello
        expect "$(xcmd-test --lang)" "简体中文 → 繁體中文" lang
    '
}

# ---- pacman ----
run_pacman() {
    # pacman 的下载沙箱（seccomp）在容器默认 profile 下起不来 ⇒ 放开
    docker run --rm --platform linux/amd64 --security-opt seccomp=unconfined \
        -v "$ART:/artifacts:ro" quay.io/archlinux/archlinux:latest bash -e -c '
        set -e
        # 断言：输出必须逐字对上
        expect() {
            got="$1"; want="$2"
            if [ "$got" != "$want" ]; then
                echo "FAIL: 期望 [$want] 实际 [$got]" >&2
                exit 1
            fi
            echo "  ok: $got"
        }
        # 容器里 pacman 的 seccomp 下载沙箱起不来（EINVAL）⇒ 关掉它，
        # 还得有 alpm 用户（默认的 DownloadUser）
        useradd -r alpm 2>/dev/null || true
        printf "\nDisableSandboxSyscalls\n" >> /etc/pacman.conf
        pacman -Sy --noconfirm --needed --disable-download-timeout curl git gnupg python3 >/dev/null

        git clone -q --depth=1 https://github.com/x-cmd/pacman /srv/pacman
        cd /srv/pacman
        cp /artifacts/xcmd-test-0.1.0-1-x86_64.pkg.tar.zst .
        # db 的文件名跟着 pacman.conf 里的 repo 名走：[xcmd-test] ⇒ xcmd-test.db
        rm -f xcmd-test.db xcmd-test.db.tar.gz xcmd-test.files xcmd-test.files.tar.gz
        repo-add xcmd-test.db.tar.gz *.pkg.tar.zst >/dev/null
        # repo-add 留下的 xcmd-test.db 是符号链接 ⇒ 客户端要的是真文件
        rm -f xcmd-test.db
        cp xcmd-test.db.tar.gz xcmd-test.db

        export GNUPGHOME=/tmp/gpg
        mkdir -p "$GNUPGHOME"; chmod 700 "$GNUPGHOME"
        gpg --batch --yes --passphrase "" --quick-generate-key \
            "xcmd-test <test@x-cmd.com>" rsa2048 sign never >/dev/null 2>&1
        FPR=$(gpg --batch --list-secret-keys --with-colons | awk -F: "/^fpr:/ {print \$10; exit}")
        gpg --batch --armor --export "$FPR" > /tmp/pub.asc
        gpg --batch --yes -u "$FPR" --armor --detach-sign -o xcmd-test.db.sig xcmd-test.db

        (cd /srv/pacman && python3 -m http.server 8000 >/tmp/http.log 2>&1 &)
        sleep 2

        # 客户端：SigLevel Required（db 没签名就不许装）
        useradd -r alpm 2>/dev/null || true
        pacman-key --init
        pacman-key --populate archlinux
        pacman-key --add /tmp/pub.asc
        pacman-key --lsign-key "$FPR"
        # 包本身也要签 —— SigLevel=Required 会去取 <包名>.sig
        # （pacman-key 没有 --sign，用 gpg 直接出分离签名）
        gpg --batch --yes -u "$FPR" --detach-sign \
            -o xcmd-test-0.1.0-1-x86_64.pkg.tar.zst.sig xcmd-test-0.1.0-1-x86_64.pkg.tar.zst
        cat > /etc/pacman.conf <<CONF
[options]
Architecture = x86_64
SigLevel = Required DatabaseRequired
LocalFileSigLevel = Never
# 容器里 pacman 的 seccomp 沙箱起不来（EINVAL）⇒ 关掉它
DisableSandboxSyscalls
[xcmd-test]
Server = http://127.0.0.1:8000/
CONF
        pacman -Sy --noconfirm --config /etc/pacman.conf
        pacman -S --noconfirm --config /etc/pacman.conf xcmd-test
        expect "$(xcmd-test --version)" "xcmd-test 0.1.0" version
        expect "$(xcmd-test)" "hello from xcmd-test" hello
        expect "$(xcmd-test --lang)" "简体中文 → 繁體中文" lang
    '
}

# ---- conda ----
run_conda() {
    docker run --rm --platform linux/amd64 \
        -v "$ART:/artifacts:ro" debian:12 bash -e -c '
        set -e
        # 断言：输出必须逐字对上
        expect() {
            got="$1"; want="$2"
            if [ "$got" != "$want" ]; then
                echo "FAIL: 期望 [$want] 实际 [$got]" >&2
                exit 1
            fi
            echo "  ok: $got"
        }
        export DEBIAN_FRONTEND=noninteractive
        apt-get update -qq -o Acquire::Retries=5
        apt-get install -y -qq -o Acquire::Retries=5 curl ca-certificates git python3 python3-pip >/dev/null
        pip3 install -q --break-system-packages zstandard >/dev/null 2>&1

        # 客户端：pixi（conda / mamba / micromamba 与它同一套频道协议）
        cd /tmp
        curl -fsSL -o pixi.tar.gz \
            https://github.com/prefix-dev/pixi/releases/latest/download/pixi-x86_64-unknown-linux-musl.tar.gz
        tar xzf pixi.tar.gz
        install -m 0755 pixi /usr/local/bin/pixi

        # 生产那套频道索引工具
        # 这个仓的默认分支是 gh-pages（站点）⇒ 要显式取 main（工具在那边）
        git clone -q --depth=1 -b main https://github.com/x-cmd/conda-pkg /srv/conda-pkg
        mkdir -p /srv/conda/linux-64 /srv/conda/noarch
        cp /artifacts/linux-64-xcmd-test-0.1.0-0.conda \
           /srv/conda/linux-64/xcmd-test-0.1.0-0.conda
        python3 /srv/conda-pkg/tools/gen_repodata.py --channel /srv/conda

        (cd /srv/conda && python3 -m http.server 8000 >/tmp/http.log 2>&1 &)
        sleep 2

        # 客户端：频道地址就是 http://127.0.0.1:8000/
        pixi global install -c http://127.0.0.1:8000 xcmd-test
        export PATH="$HOME/.pixi/bin:$PATH"
        expect "$(xcmd-test --version)" "xcmd-test 0.1.0" version
        expect "$(xcmd-test)" "hello from xcmd-test" hello
        expect "$(xcmd-test --lang)" "简体中文 → 繁體中文" lang
    '
}

case "$WHICH" in
    deb)    run_deb ;;
    rpm)    run_rpm ;;
    apk)    run_apk ;;
    pacman) run_pacman ;;
    conda)  run_conda ;;
    all)
        for e in deb rpm apk pacman conda; do
            echo "== $e"
            "run_$e"
        done
        ;;
    *) echo "用法：e2e.sh [deb|rpm|apk|pacman|conda|all]" >&2; exit 2 ;;
esac

echo
echo "全部通过：装上了、跑起来了、输出对。"
