#!/bin/bash
# motoko LTS 交叉版用户空间 rootfs（全静态、无 libc、无外部依赖）
#   用法: bash motoko/mkrootfs-aarch64.sh [目标目录]
# 组成:
#   /usr/bin/*  —— mo2x cfs-aarch64 交叉编译的 29 个 Mo coreutils + mpkg + mosh
#                  （freestanding 静态 ELF，不依赖 bionic/glibc）
#   /bin -> usr/bin, /etc 骨架
#   root 默认 shell = /usr/bin/mosh（墨语言原生 shell）
# 实测: chroot + qemu-user binfmt 下跑 mosh 交互 / coreutils / mpkg 装包
# 依赖: bin/mo2x、aarch64-linux-gnu-gcc、qemu-aarch64-static（binfmt 已注册）
set -euo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"   # mo-lang 根
TARGET="${1:-$HERE/motoko/rootfs-aarch64}"
MO2X="$HERE/bin/mo2x"
CC=aarch64-linux-gnu-gcc

rm -rf "$TARGET"
mkdir -p "$TARGET"/{usr/bin,etc,tmp,var/lib/mpkg,proc,sys,dev,root,home}
ln -sf usr/bin "$TARGET/bin"
ln -sf mosh "$TARGET/usr/bin/sh"    # POSIX 惯例入口：/bin/sh -> mosh
ln -sf ../usr/bin "$TARGET/usr/bin" 2>/dev/null || true

echo "== 交叉编译 coreutils → $TARGET/usr/bin =="
ok=0
for f in "$HERE"/motoko/src/cmds/*.mo; do
  n="$(basename "$f" .mo)"
  "$MO2X" "$f" cfs-aarch64 > "$TARGET/usr/bin/$n.c"
  "$CC" -static -nostdlib -fno-builtin -O2 -o "$TARGET/usr/bin/$n" "$TARGET/usr/bin/$n.c" 2>/dev/null
  ok=$((ok+1))
done
echo "coreutils: $ok"

echo "== mpkg + mosh =="
"$MO2X" "$HERE/motoko/build/mpkg.mo" cfs-aarch64 > "$TARGET/usr/bin/mpkg.c"
"$CC" -static -nostdlib -fno-builtin -O2 -o "$TARGET/usr/bin/mpkg" "$TARGET/usr/bin/mpkg.c" 2>/dev/null
"$MO2X" "$HERE/examples/mosh.mo" cfs-aarch64 > "$TARGET/usr/bin/mosh.c"
"$CC" -static -nostdlib -fno-builtin -O2 -o "$TARGET/usr/bin/mosh" "$TARGET/usr/bin/mosh.c" 2>/dev/null
# 清掉 .c 中间文件
find "$TARGET/usr/bin" -name '*.c' -delete

echo "motoko-aarch64 (dev snapshot)" > "$TARGET/etc/hostname"
cat > "$TARGET/etc/passwd" <<'EOF'
root:x:0:0:root:/root:/usr/bin/mosh
EOF
cat > "$TARGET/etc/group" <<'EOF'
root:x:0:
EOF
printf 'nameserver 8.8.8.8\n' > "$TARGET/etc/resolv.conf"

echo "== chroot 实测（qemu binfmt 透明）=="
echo 'echo mosh_chroot_ok; uname; seq 1 3; pwd' | chroot "$TARGET" /usr/bin/mosh || {
  echo "chroot 失败（binfmt 未注册？）" >&2
  exit 1
}
echo "== 交叉 rootfs 完成: $TARGET =="
