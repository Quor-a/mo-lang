#!/bin/bash
# motoko LTS aarch64/安卓交叉构建（真实现：qemu-user-static 实测运行）
#   用法: bash motoko/xbuild-aarch64.sh [输出目录]
# 依赖: bin/mo2x（Mo→C freestanding 后端）+ aarch64-linux-gnu-gcc（交叉 gcc）
#       + qemu-aarch64-static（可选，实测运行用）
# 目标三态:
#   cfs-aarch64 —— freestanding 无 libc 静态 ELF（-nostdlib），安卓/Linux 通用
#   安卓侧同一产物可直接放进 /data/local/tmp 用 mksh 调起（无 bionic 依赖）
set -euo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"   # mo-lang 根
TARGET="${1:-$HERE/motoko/dist-aarch64}"
MO2X="$HERE/bin/mo2x"
CC=aarch64-linux-gnu-gcc
QEMU=qemu-aarch64-static

mkdir -p "$TARGET"
echo "== 交叉编译 Mo coreutils → aarch64 =="
ok=0; run=0
for f in "$HERE"/motoko/src/cmds/*.mo; do
  n="$(basename "$f" .mo)"
  "$MO2X" "$f" cfs-aarch64 > "$TARGET/$n.c"
  "$CC" -static -nostdlib -fno-builtin -O2 -o "$TARGET/$n" "$TARGET/$n.c" 2>/dev/null
  ok=$((ok+1))
  # 冒烟：不带参数允许任意退出码（usage 退出 rc=1 是正常行为），
  # 只把「qemu 报段错误/无法执行」(rc>=126 或 139) 算失败
  if command -v "$QEMU" > /dev/null; then
    set +e
    "$QEMU" "$TARGET/$n" > /dev/null 2>&1
    rc=$?
    set -e
    if [ "$rc" -lt 126 ]; then run=$((run+1)); else echo "SMOKE_FAIL $n rc=$rc"; fi
  fi
done
echo "aarch64 coreutils: $ok 编译 / $run qemu 冒烟通过"

echo "== mpkg + mosh =="
"$MO2X" "$HERE/motoko/build/mpkg.mo" cfs-aarch64 > "$TARGET/mpkg.c"
"$CC" -static -nostdlib -fno-builtin -O2 -o "$TARGET/mpkg" "$TARGET/mpkg.c" 2>/dev/null
"$MO2X" "$HERE/examples/mosh.mo" cfs-aarch64 > "$TARGET/mosh.c"
"$CC" -static -nostdlib -fno-builtin -O2 -o "$TARGET/mosh" "$TARGET/mosh.c" 2>/dev/null
echo "mpkg $(stat -c%s "$TARGET/mpkg")B, mosh $(stat -c%s "$TARGET/mosh")B"

if command -v "$QEMU" > /dev/null; then
  echo "== qemu 冒烟 =="
  echo "echo mosh_a64_smoke" | "$QEMU" "$TARGET/mosh" | tail -2
fi
echo "== aarch64 产物完成: $TARGET =="
