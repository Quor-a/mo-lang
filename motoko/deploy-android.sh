#!/bin/bash
# motoko LTS 安卓部署（aarch64 用户空间）
#   用法:
#     bash motoko/deploy-android.sh tar     # 生成 Termux 传输包（无 adb 时的路径）
#     bash motoko/deploy-android.sh adb     # 有 adb（USB 调试）时直接推装
# 产物特性: 全静态 freestanding ELF，不依赖 bionic/glibc —— 无需 root，
#   放 /data/local/tmp（adb）或 ~/motoko（Termux）即可运行。
set -euo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
DIST="$HERE/motoko/dist-aarch64"
MODE="${1:-tar}"

if [ ! -x "$DIST/mosh" ]; then
  echo "== 先构建 aarch64 产物 =="
  bash "$HERE/motoko/xbuild-aarch64.sh" > /dev/null
fi

case "$MODE" in
tar)
  OUT="$HERE/motoko/motoko-android.tar.gz"
  # 打包：bin/ + install.sh（Termux 内解开即用）
  STAGE="$(mktemp -d)"
  mkdir -p "$STAGE/motoko/bin"
  for f in "$DIST"/basename "$DIST"/cat "$DIST"/chmod "$DIST"/cp "$DIST"/date \
           "$DIST"/dirname "$DIST"/false "$DIST"/free "$DIST"/grep "$DIST"/head \
           "$DIST"/hostname "$DIST"/id "$DIST"/kill "$DIST"/ln "$DIST"/ls \
           "$DIST"/mkdir "$DIST"/mv "$DIST"/ps "$DIST"/pwd "$DIST"/rm \
           "$DIST"/rmdir "$DIST"/seq "$DIST"/sleep "$DIST"/tail "$DIST"/touch \
           "$DIST"/true "$DIST"/uname "$DIST"/uniq "$DIST"/which \
           "$DIST"/mpkg "$DIST"/mosh; do
    cp "$f" "$STAGE/motoko/bin/"
  done
  cat > "$STAGE/motoko/install.sh" <<'EOF'
#!/data/data/com.termux/files/usr/bin/bash
# Termux 内安装：把 motoko/bin 放进 PATH 并注册 mosh
set -e
cd "$(dirname "$0")"
chmod +x bin/*
mkdir -p "$HOME/motoko"
cp bin/* "$HOME/motoko/"
ln -sf "$HOME/motoko/mosh" "$PREFIX/bin/mosh"
for t in uname seq cat grep head ls mkdir ps; do
  ln -sf "$HOME/motoko/$t" "$PREFIX/bin/motoko-$t"
done
echo "== motoko LTS 已装入 Termux =="
echo "   mosh            # 墨语言 shell"
echo "   motoko-uname    # Mo 原生 coreutils（motoko-* 前缀）"
echo "试用: motoko-uname && mosh"
EOF
  chmod +x "$STAGE/motoko/install.sh"
  tar -C "$STAGE" -czf "$OUT" motoko
  rm -rf "$STAGE"
  echo "== 传输包完成: $OUT ($(stat -c%s "$OUT")B) =="
  echo "   Termux 安装: 传到手机后  tar xzf motoko-android.tar.gz && bash motoko/install.sh"
  ;;
adb)
  if ! command -v adb > /dev/null; then
    echo "adb 不存在。无 adb 用: bash motoko/deploy-android.sh tar" >&2
    exit 1
  fi
  # /data/local/tmp 是 shell 用户可写且 PATH 常含的目录（无需 root）
  adb shell mkdir -p /data/local/tmp/motoko
  ok=0; fail=0
  for f in "$DIST"/*; do
    case "$f" in
      *.c) continue ;;
    esac
    if adb push "$f" /data/local/tmp/motoko/ > /dev/null 2>&1; then
      adb shell chmod +x "/data/local/tmp/motoko/$(basename "$f")" > /dev/null
      ok=$((ok+1))
    else
      echo "PUSH_FAIL $(basename "$f")"
      fail=$((fail+1))
    fi
  done
  echo "== adb 推送: $ok 成功 / $fail 失败 =="
  echo "== 设备上冒烟（qemu 不需要——真机就是 aarch64）=="
  adb shell /data/local/tmp/motoko/uname
  echo 'echo android_mosh_ok' | adb shell /data/local/tmp/motoko/mosh | tail -2
  ;;
*)
  echo "用法: bash motoko/deploy-android.sh tar|adb" >&2
  exit 1
  ;;
esac
