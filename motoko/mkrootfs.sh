#!/bin/bash
# motoko LTS rootfs 组装脚本（真实现：产物可直接 chroot 使用）
#   用法: bash motoko/mkrootfs.sh [目标目录]
# 组成:
#   /usr/bin/*.elf   —— 29 个 Mo 原生 coreutils + mpkg（墨语言写，moc 编译，无 libc）
#   /bin/bash,/bin/sh —— 借 Ubuntu 的 bash + 链接的动态库（用户明确允许 shell/bash 用 Ubuntu 的）
#   /lib             —— bash 所需动态库
#   /etc,/tmp,/var,/proc,/sys,/dev 标准目录骨架
set -euo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"   # mo-lang 根
TARGET="${1:-$HERE/motoko/rootfs}"
CC="$HERE/bin/moc"

rm -rf "$TARGET"
mkdir -p "$TARGET"/{usr/bin,bin,lib,etc,tmp,var/lib/mpkg,proc,sys,dev,root,home}

# 1) Mo 原生 coreutils —— 逐个编译，失败即中止（不造假实现）
echo "== 编译 Mo coreutils =="
ok=0
for f in "$HERE"/motoko/src/cmds/*.mo; do
  n="$(basename "$f" .mo)"
  "$CC" "$f" "$TARGET/usr/bin/$n" > /dev/null
  ok=$((ok+1))
done
echo "coreutils: $ok 个编译完成"

# 2) mpkg 包管理器 + mosh（Mo 原生 shell，root 默认 shell）
echo "== 编译 mpkg / mosh =="
B="$HERE/motoko/build"
"$CC" "$B/mpkg.mo" "$TARGET/usr/bin/mpkg" > /dev/null
"$CC" "$HERE/examples/mosh.mo" "$TARGET/usr/bin/mosh" > /dev/null
echo "mpkg/mosh: 编译完成"

# 3) 借 Ubuntu 的 bash（需保证 /bin/bash 存在）
echo "== 借用 Ubuntu bash =="
cp /bin/bash "$TARGET/bin/bash"
ln -sf bash "$TARGET/bin/sh"
mkdir -p "$TARGET/lib/x86_64-linux-gnu"
for lib in $(ldd /bin/bash | awk '{print $3}' | grep -E '^/'); do
  cp "$lib" "$TARGET$lib"
done
if [ -e /lib64/ld-linux-x86-64.so.2 ]; then
  mkdir -p "$TARGET/lib64"
  cp /lib64/ld-linux-x86-64.so.2 "$TARGET/lib64/"
fi

# 4) /etc 骨架
echo "motoko LTS (dev snapshot)" > "$TARGET/etc/hostname"
cat > "$TARGET/etc/passwd" <<'EOF'
root:x:0:0:root:/root:/usr/bin/mosh
EOF
cat > "$TARGET/etc/group" <<'EOF'
root:x:0:
EOF
printf 'nameserver 8.8.8.8\n' > "$TARGET/etc/resolv.conf"

echo "== rootfs 完成: $TARGET =="
