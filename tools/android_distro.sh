#!/bin/bash
# android_distro —— 墨语言安卓最小发行版（纯墨语言用户态，无需 NDK/JNI）
#
#   bash tools/android_distro.sh [版本号]
#
# 产物 dist/android/：
#   rootfs/                    最小根文件系统布局（bin + lib/mo + etc）
#   molang-android-<ver>-arm64.tar.gz   rootfs 打包（Termux/proot 解包即用）
#   install-termux.sh          Termux 一键安装脚本
#   README.md                  部署说明（adb / Termux / proot 三条路径）
#
# 定位：对标 "Ubuntu Android 最小版"（ubuntu-base-arm64 仅 rootfs + coreutils），
# 本发行版把用户态基础层换成**纯墨语言**实现（shell / wc / sort / 包管理器），
# 编译器 moc / mo2x 一并内置（静态、零依赖）。
set -e
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
VER=${1:-$(cat VERSION 2>/dev/null || echo dev)}
D=dist/android
rm -rf "$D"; mkdir -p "$D/rootfs/bin" "$D/rootfs/lib/mo" "$D/rootfs/etc" "$D/rootfs/tmp"

echo "== [1] 交叉编译墨语言用户态（ARM64 静态 freestanding） =="
APPS="mosh wc sort pkgv3 andromo"
mkdir -p /tmp/moapps
for app in $APPS; do
  bash tools/android_native.sh "examples/$app.mo" "/tmp/moapps/$app" >/dev/null 2>&1
  [ -x "/tmp/moapps/$app" ] || { echo "  ! $app 构建失败"; exit 1; }
  cp "/tmp/moapps/$app" "$D/rootfs/bin/"
done

echo "== [2] 内置编译器与转译器（静态） =="
[ -f dist/bin/moc-aarch64 ]   || bash tools/distros.sh "$VER" >/dev/null 2>&1
cp dist/bin/moc-aarch64   "$D/rootfs/bin/moc"
cp dist/bin/mo2x-aarch64  "$D/rootfs/bin/mo2x"
cp lib/*.mo "$D/rootfs/lib/mo/"

echo "== [3] 验证（qemu-user 实跑） =="
for app in $APPS; do
  rc=0   # 无参数调用允许 usage 退出码（如 sort）
  qemu-aarch64-static "$D/rootfs/bin/$app" </dev/null >/dev/null 2>&1 || rc=$?
  [ $rc -le 2 ] || { echo "  ! $app qemu 实跑失败 rc=$rc"; exit 1; }
  echo "  ✓ $app"
done
qemu-aarch64-static "$D/rootfs/bin/moc" /tmp/hello.mo /tmp/hello_and 2>/dev/null && \
  readelf -h /tmp/hello_and 2>/dev/null | grep -q "Advanced Micro Devices X86-64" && \
  qemu-x86_64-static /tmp/hello_and | grep -q "Hello, Mo!" && \
  echo "  ✓ moc（ARM 上运行；codegen 为 x86-64，产物经 qemu-x86_64 验证）"

echo "== [4] 打包 rootfs + Termux 安装脚本 =="
cat > "$D/install-termux.sh" <<'INST'
#!/data/data/com.termux/files/usr/bin/bash
# 墨语言安卓发行版 · Termux 安装（在 Termux 中: bash install-termux.sh）
set -e
PREFIX=/data/data/com.termux/files/usr
mkdir -p "$PREFIX/bin" "$PREFIX/lib/mo" "$PREFIX/opt/molang"
cp bin/* "$PREFIX/bin/"
cp lib/mo/*.mo "$PREFIX/lib/mo/"
for f in "$PREFIX/bin"/*; do chmod +x "$f"; done
echo "安装完成。测试: mosh"
INST
chmod +x "$D/install-termux.sh"

cat > "$D/README.md" <<RDEOF
# 墨语言安卓发行版 $VER (ARM64)

纯墨语言用户态的最小 Linux 发行版，跑在 Android（Linux 内核，ARM64 系统调用同源）。

## 内容
- bin/mosh    墨语言 shell（fork/execve/wait/pipe/dup2，无 libc）
- bin/wc sort 包管理器 pkgv3、演示 andromo
- bin/moc bin/mo2x  编译器 + C 转译器（静态 ARM64）
- lib/mo/     全部标准库源码
- 已知限制（如实标注）：moc 的 codegen 表为 x86-64，ARM 上编译产物仍是 x86-64 ELF
  （可经 qemu/box64 运行）；ARM 原生 codegen 为进行中项目。

## 部署路径 A：adb（免 root，/data/local/tmp 可执行）
    adb push rootfs /data/local/tmp/molang
    adb shell
    cd /data/local/tmp/molang && chmod +x bin/* && ./bin/mosh

## 部署路径 B：Termux
    # 把 molang-android-$VER-arm64.tar.gz 传到手机，Termux 里：
    tar xzf molang-android-$VER-arm64.tar.gz && cd rootfs
    bash ../install-termux.sh && mosh

## 部署路径 C：proot 当最小发行版用
    proot -0 -w /data/local/tmp/molang /data/local/tmp/molang/bin/mosh
RDEOF

( cd "$D" && tar czf "molang-android-$VER-arm64.tar.gz" rootfs install-termux.sh README.md )
echo "== [5] 产物 =="
ls -la "$D" "$D/rootfs/bin"
echo "ANDROID_DIST_DONE $D"
