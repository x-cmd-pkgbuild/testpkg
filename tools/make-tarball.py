#!/usr/bin/env python3
"""把 src/ 打成**确定性**的 tar.gz —— 同样的输入产出同样的字节。

为什么必须确定性：清单里记着资产的 sha256。产物只要有一处不确定
（时间戳、属主、条目顺序、gzip 头），sha256 就对不上 —— 清单成了摆设，
「校验和」也就成了摆设。

确定性从四处钉死：
  条目顺序   排序后写入
  时间戳     固定 0
  属主/属组   uid=gid=0，名字留空
  gzip 头    mtime=0，不写文件名

用法：
    python3 tools/make-tarball.py --src src --out out/assets/x.tar.gz
"""

import argparse
import gzip
import hashlib
import io
import os
import sys
import tarfile

FIXED_MTIME = 0


def build(src, prefix):
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w", format=tarfile.GNU_FORMAT) as tf:
        for name in sorted(os.listdir(src)):
            path = os.path.join(src, name)
            if not os.path.isfile(path):
                continue
            with open(path, "rb") as f:
                data = f.read()
            ti = tarfile.TarInfo(prefix + name)
            ti.size = len(data)
            ti.mode = 0o755 if os.access(path, os.X_OK) else 0o644
            ti.mtime = FIXED_MTIME
            ti.uid = ti.gid = 0
            ti.uname = ti.gname = ""
            tf.addfile(ti, io.BytesIO(data))
    return buf.getvalue()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--src", required=True, help="源目录")
    ap.add_argument("--out", required=True, help="输出 .tar.gz")
    ap.add_argument("--prefix", default="", help="归档内的顶层目录名（默认文件在根）")
    args = ap.parse_args()

    raw = build(args.src, args.prefix)
    out = io.BytesIO()
    with gzip.GzipFile(fileobj=out, mode="wb", compresslevel=9, mtime=FIXED_MTIME) as gz:
        gz.write(raw)
    data = out.getvalue()

    os.makedirs(os.path.dirname(os.path.abspath(args.out)), exist_ok=True)
    with open(args.out, "wb") as f:
        f.write(data)
    print("%s  %s" % (hashlib.sha256(data).hexdigest(), args.out))
    return 0


if __name__ == "__main__":
    sys.exit(main())
