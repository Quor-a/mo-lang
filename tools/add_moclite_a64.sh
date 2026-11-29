#!/bin/bash
# add_moclite_a64.sh —— 把真 ARM 原生 moclite（Mo 子集→原生 AArch64 ELF 编译器）
#   加入 dist/bin 与安卓发行版，并 qemu 实测验证。
#   前提：/tmp/moclite2.elf（ARM 级三级自举 b1 产物，与宿主构建逐字节一致）。
set -e
ROOT=$(cd "$(dirname "$0")/.." && pwd)
DIST=$ROOT/dist
VER=$(cat $ROOT/VERSION 2>/dev/null || echo dev)
SRC=${1:-/tmp/moclite2.elf}

test -f "$SRC" || { echo "缺少 $SRC（先跑自举链）"; exit 1; }
readelf -h "$SRC" | grep -q AArch64 || { echo "非 AArch64 ELF"; exit 1; }

echo "== [1] 安装 dist/bin/moclite-aarch64 =="
cp "$SRC" $DIST/bin/moclite-aarch64
chmod +x $DIST/bin/moclite-aarch64
ls -la $DIST/bin/

echo "== [2] qemu 实测：moclite-aarch64 编译子集程序并运行 =="
CAT=$TMP_CAT; rm -f /tmp/mo_hello.mo /tmp/mo_hello.elf
printf 'fn main() -> i64 {\n    syscall(1, 1, "hello from moclite ARM native\\n", 28, 0, 0, 0);\n    return 7;\n}\n' > /tmp/mo_hello.mo
qemu-aarch64-static $DIST/bin/moclite-aarch64 /tmp/mo_hello.mo /tmp/mo_hello.elf
set +e; qemu-aarch64-static /tmp/mo_hello.elf; RC=$?; set -e
echo; echo "rc=$RC (期望 7)"; [ "$RC" = 7 ]
readelf -h /tmp/mo_hello.elf | grep -E 'Class|Machine'

echo "== [3] 回归套件（moclite-aarch64 全部重编重跑） =="
set +e
PASS=0; FAIL=0
check() { # name expect_rc extra_arg
  local t=$1 er=$2 arg=$3
  rm -f /tmp/ml_$t.elf
  qemu-aarch64-static $DIST/bin/moclite-aarch64 /tmp/$t.mo /tmp/ml_$t.elf >/dev/null 2>&1 || { echo "$t COMPILE_FAIL"; FAIL=$((FAIL+1)); return; }
  timeout 5 qemu-aarch64-static /tmp/ml_$t.elf $arg >/dev/null 2>&1
  local rc=$?
  if [ "$rc" = "$er" ]; then PASS=$((PASS+1)); else echo "$t=$rc 期望 $er"; FAIL=$((FAIL+1)); fi
}
check t0 3; check t1 7; check tarr 9; check tor5 7; check tslot 13; check tq 42
check tv16 16; check tcom4 5; check tmod 6; check tsh2 5
timeout 5 qemu-aarch64-static /tmp/ml_targv.elf abc >/dev/null 2>&1 || true
rm -f /tmp/ml_targv.elf; qemu-aarch64-static $DIST/bin/moclite-aarch64 /tmp/targv.mo /tmp/ml_targv.elf >/dev/null 2>&1
timeout 5 qemu-aarch64-static /tmp/ml_targv.elf abc >/dev/null 2>&1; [ $? = 3 ] && PASS=$((PASS+1)) || { echo targv FAIL; FAIL=$((FAIL+1)); }
rm -f /tmp/ml_tcom.elf; qemu-aarch64-static $DIST/bin/moclite-aarch64 /tmp/tcom.mo /tmp/ml_tcom.elf >/dev/null 2>&1
timeout 5 qemu-aarch64-static /tmp/ml_tcom.elf /tmp/cmt.txt >/dev/null 2>&1; [ $? = 12 ] && PASS=$((PASS+1)) || { echo tcom FAIL; FAIL=$((FAIL+1)); }
echo "回归：PASS=$PASS FAIL=$FAIL"
[ $FAIL = 0 ]

echo "== [4] 更新安卓发行版 tar.gz =="
AD=$DIST/android
NEW=$AD/molang-android-$VER-arm64.tar.gz
work=/tmp/moand_a64; rm -rf $work; mkdir -p $work/pkg/bin
cp $DIST/bin/moclite-aarch64 $work/pkg/bin/
cp $AD/install-termux.sh $work/pkg/ 2>/dev/null || true
cp $AD/README.md $work/pkg/ 2>/dev/null || true
( cd $work/pkg && tar czf $NEW bin install-termux.sh README.md 2>/dev/null || tar czf $NEW bin )
ls -la $NEW
echo "== 完成：真 ARM 原生 moclite 已入发行版 =="
