#!/bin/bash
# distros.sh —— 墨语言全平台二进制 / SDK / 发行版包构建
#
#   bash tools/distros.sh [版本号]
#
# 产物（dist/ 下）：
#   bin/moc-x86_64            原生自举编译器（glibc 动态?静态 ELF，本机）
#   bin/moc-x86_64-musl       musl 静态（Alpine 直接跑）
#   bin/moc-aarch64           ARM64 静态（树莓派 / 安卓 Termux / ARM 设备）
#   bin/mo2x-x86_64           交叉编译器主体
#   bin/mo2x-aarch64
#   sdk/                      SDK：工具链 + 全部标准库 + 示例 + 安装脚本
#   deb/                      .deb（amd64 + arm64）
#   alpine/                   musl 静态 tarball（apk 需签名，附说明）
#   windows/                  PE32+ (mingw)
#   wasm/                     WASI 模块 (clang-18 + wasi-libc)
set -e
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
VER=${1:-$(cat VERSION 2>/dev/null || echo dev)}
DIST=$ROOT/dist
rm -rf $DIST
mkdir -p $DIST/bin $DIST/sdk $DIST/deb $DIST/alpine $DIST/windows $DIST/wasm
TMP=/tmp/modist; rm -rf $TMP; mkdir -p $TMP/lib
cp lib/*.mo $TMP/lib/
echo "== [1] 原生 moc（自举产物，已在 bin/） =="
cp bin/moc $DIST/bin/moc-x86_64
cp bin/mo2x $DIST/bin/mo2x-x86_64 2>/dev/null || true

echo "== [2] mo2x 生成 C（cfs / cfs-aarch64） =="
( cd $TMP && cp $ROOT/src/compiler.mo test.mo && $ROOT/bin/mo2x test.mo cfs > moc_cfs.c )
( cd $TMP && cp $ROOT/src/compiler.mo test.mo && $ROOT/bin/mo2x test.mo cfs-aarch64 > moc_a64.c )
( cd $TMP && cp $ROOT/tools/mo2x.mo test.mo && $ROOT/bin/mo2x test.mo cfs > mo2x_cfs.c )
( cd $TMP && cp $ROOT/tools/mo2x.mo test.mo && $ROOT/bin/mo2x test.mo cfs-aarch64 > mo2x_a64.c )
wc -c $TMP/*.c

echo "== [3] 编译 musl 静态（x86_64，Alpine 可跑） =="
musl-gcc -static -nostdlib -fno-builtin -O2 -fno-lto -fcf-protection=none -fno-strict-aliasing -Wno-int-conversion \
  -o $DIST/bin/moc-x86_64-musl $TMP/moc_cfs.c 2>&1 | grep -E 'error' | head -5 || true
musl-gcc -static -nostdlib -fno-builtin -O2 -fno-lto -fcf-protection=none -fno-strict-aliasing -Wno-int-conversion \
  -o $DIST/bin/mo2x-x86_64-musl $TMP/mo2x_cfs.c 2>&1 | grep -E 'error' | head -5 || true

echo "== [4] 编译 ARM64 静态（Android / ARM 设备可跑） =="
aarch64-linux-gnu-gcc -static -nostdlib -fno-builtin -O2 -fno-lto -fcf-protection=none -fno-strict-aliasing -Wno-int-conversion \
  -o $DIST/bin/moc-aarch64 $TMP/moc_a64.c 2>&1 | grep -E 'error' | head -5 || true
aarch64-linux-gnu-gcc -static -nostdlib -fno-builtin -O2 -fno-lto -fcf-protection=none -fno-strict-aliasing -Wno-int-conversion \
  -o $DIST/bin/mo2x-aarch64 $TMP/mo2x_a64.c 2>&1 | grep -E 'error' | head -5 || true

echo "== [5] Windows PE32+（mingw） =="
cat > $TMP/winhello.mo <<'EOF'
import "io.mo";
fn main() -> i64 {
    print("Hello from Mo on Windows!\n");
    return 0;
}
EOF
( cd $TMP && cp $ROOT/lib/io.mo $ROOT/lib/str.mo $ROOT/lib/err.mo . && cp winhello.mo test.mo && $ROOT/bin/mo2x test.mo c > winhello.c )
x86_64-w64-mingw32-gcc -static -fno-builtin -O2 -fno-lto -Wno-int-conversion \
  -o $DIST/windows/hello-x86_64.exe $TMP/winhello.c 2>&1 | grep -E 'error' | head -5 || true

echo "== [6] WASM (WASI, clang-18；node 实跑验证) =="
( cd $TMP && cp $ROOT/examples/wasmdemo.mo test.mo 2>/dev/null || echo 'fn main() -> i64 { return 0; }' > test.mo
  $ROOT/bin/mo2x test.mo c > wasi_app.c
  sed -i 's|#include <sys/syscall.h>||' wasi_app.c
  sed -i 's|return syscall(n,a,b,c,d,e,f);|return -1; /* WASI 没有 syscall */|' wasi_app.c )
# wasi-libc 无 setjmp（wasm 无 __builtin_longjmp）：stub 语义降级，panic 直接退出
mkdir -p $TMP/wasistub
cat > $TMP/wasistub/setjmp.h <<'WSTUB'
typedef long long jmp_buf[8];
static long long __wasm_sj_dummy;
int setjmp(jmp_buf e){ (void)e; return 0; }
void longjmp(jmp_buf e, int v){ (void)e; (void)v; fprintf(stderr, "panic: recovery unavailable on wasm\n"); exit(1); }
WSTUB
clang-18 --target=wasm32-wasi -O2 -fno-builtin -Wno-int-conversion -Wno-implicit-function-declaration \
  -nostdinc -isystem /usr/include/wasm32-wasi -isystem /usr/lib/llvm-18/lib/clang/18/include \
  -I$TMP/wasistub -L/usr/lib/wasm32-wasi -Wl,--export-all \
  -o $DIST/wasm/app.wasm $TMP/wasi_app.c 2>&1 | grep -E 'error' | head -5 || true
# 实跑验证（node WASI）
cat > $TMP/wasirun.mjs <<'JSRUN'
import { readFileSync } from 'node:fs';
import { WASI } from 'node:wasi';
const wasi = new WASI({ version: 'preview1', args: ['app'], env: {}, preopens: {} });
const mod = await WebAssembly.compile(readFileSync(process.argv[2]));
const inst = await WebAssembly.instantiate(mod, wasi.getImportObject());
try { wasi.start(inst); process.exit(0); }
catch (e) { if (e && typeof e.code === 'number') { process.exit(e.code); } throw e; }
JSRUN
echo "--- wasm 实跑输出 ---"
node $TMP/wasirun.mjs $DIST/wasm/app.wasm 2>/dev/null || echo "  ! wasm 运行失败"

echo "== [7] SDK =="
mkdir -p $DIST/sdk/bin $DIST/sdk/lib $DIST/sdk/examples $DIST/sdk/docs
cp $DIST/bin/moc-x86_64-musl $DIST/sdk/bin/moc
cp $DIST/bin/mo2x-x86_64-musl $DIST/sdk/bin/mo2x
cp lib/*.mo $DIST/sdk/lib/
cp examples/*.mo $DIST/sdk/examples/ 2>/dev/null || true
cp docs/lang-features-2026.md $DIST/sdk/docs/ 2>/dev/null || true
cp README.md LICENSE VERSION $DIST/sdk/
cat > $DIST/sdk/install.sh <<'INST'
#!/bin/bash
# 墨语言 SDK 安装：/usr/local/bin + /usr/local/lib/mo
set -e
cd "$(dirname "$0")"
mkdir -p /usr/local/bin /usr/local/lib/mo
cp bin/moc bin/mo2x /usr/local/bin/
cp lib/*.mo /usr/local/lib/mo/
echo "墨语言 SDK 安装完成。测试: printf 'import \"io.mo\";\nfn main() -> i64 { print(\"ok\\\\n\"); return 0; }\n' > /tmp/t.mo && moc /tmp/t.mo /tmp/t && /tmp/t"
INST
chmod +x $DIST/sdk/install.sh
( cd $DIST && tar czf molang-sdk-$VER-x86_64.tar.gz sdk )

echo "== [8] .deb（amd64 原生 + arm64 交叉） =="
D=$DIST/deb/pkg-amd64; mkdir -p $D/usr/bin $D/usr/lib/mo $D/DEBIAN
cp bin/moc bin/mo2x $D/usr/bin/
cp lib/*.mo $D/usr/lib/mo/
cat > $D/DEBIAN/control <<CTRL
Package: molang
Version: $VER
Section: devel
Priority: optional
Architecture: amd64
Maintainer: mo <mo@localhost>
Description: Mo language toolchain (moc + mo2x + stdlib)
 Self-hosting compiler for the Mo (墨语言) programming language.
CTRL
dpkg-deb --build $D $DIST/deb/molang_${VER}_amd64.deb >/dev/null
D=$DIST/deb/pkg-arm64; mkdir -p $D/usr/bin $D/usr/lib/mo $D/DEBIAN
cp $DIST/bin/moc-aarch64 $D/usr/bin/moc
cp $DIST/bin/mo2x-aarch64 $D/usr/bin/mo2x
cp lib/*.mo $D/usr/lib/mo/
sed 's/Architecture: amd64/Architecture: arm64/' $DIST/deb/pkg-amd64/DEBIAN/control > $D/DEBIAN/control
dpkg-deb --build $D $DIST/deb/molang_${VER}_arm64.deb >/dev/null

echo "== [9] Alpine（musl 静态 tarball） =="
A=$DIST/alpine/molang-$VER-x86_64-musl; mkdir -p $A/bin $A/lib
cp $DIST/bin/moc-x86_64-musl $A/bin/moc
cp $DIST/bin/mo2x-x86_64-musl $A/bin/mo2x
cp lib/*.mo $A/lib/
( cd $DIST/alpine && tar czf molang-$VER-x86_64-musl.tar.gz molang-$VER-x86_64-musl )

echo "== [10] 产物校验 =="
ls -la $DIST/bin $DIST/windows $DIST/wasm $DIST/deb $DIST/alpine
file $DIST/bin/* $DIST/windows/*.exe $DIST/wasm/*.wasm 2>/dev/null || true
echo "DIST_DONE $DIST"
