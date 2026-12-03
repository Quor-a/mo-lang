#!/bin/bash
# synemit —— 核对 mo2x **C 后端**的系统调用映射表（emit 的 case 列表）
#
#   bash tools/synemit.sh
#
# 为什么单独一份检查：mo2x 有两张表 ——
#   ① 原生/解释路径的 mo_sys_arch（if n == X { return Y; }）
#   ② C 后端 emit 的 switch（line("case X: return syscall(Y,...)")）
# 两张表**曾经不同步**：rmdir(84) 只在①里有，②里根本没有 case 84，
# 于是 arm64 上 syscall(84) 落到 default 透传 —— aarch64 的 84 是 mkdir，
# "删空目录"被静默发成"建目录"（EEXIST → -1 → 看起来像"删不动"）。
#
# 判据：emit 的每个 x86 号，其目标号必须等于 asm-generic 头文件里
#       该调用（或其 *at/变体）的号；x86 号本身必须在 unistd_64.h 里有定义。
# 头文件缺失 → 明确失败退出，不静默跳过。

set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
MO2X=$ROOT/tools/mo2x.mo
[ -f "$MO2X" ] || { echo "FAIL 找不到 $MO2X"; exit 1; }

python3 - "$MO2X" <<'PY'
import re, sys
def parse(path):
    base={}
    for line in open(path, errors='ignore'):
        m=re.match(r'#define\s+__NR(?:3264)?_(\w+)\s+(\d+)\b', line.strip())
        if m: base[m.group(1)]=int(m.group(2))
        m2=re.match(r'#define\s+__NR_(\w+)\s+__NR(?:3264)?_(\w+)\b', line.strip())
        if m2 and not isinstance(base.get(m2.group(1)), int): base[m2.group(1)]=('ALIAS', m2.group(2))
    for _ in range(8):
        for k,v in list(base.items()):
            if isinstance(v,tuple):
                t=base.get(v[1])
                if isinstance(t,int): base[k]=t
    return {k:v for k,v in base.items() if isinstance(v,int)}
X86='/usr/include/x86_64-linux-gnu/asm/unistd_64.h'
AG='/usr/include/asm-generic/unistd.h'
for p in (X86, AG):
    if not __import__('os').path.exists(p):
        print(f"FAIL 找不到 {p} —— 无法核对（不静默跳过）"); sys.exit(1)
x86=parse(X86); ag=parse(AG); rev={v:k for k,v in x86.items()}
variant={'open':'openat','stat':'newfstatat','lstat':'newfstatat','pipe':'pipe2','fork':'clone',
 'mkdir':'mkdirat','rmdir':'unlinkat','unlink':'unlinkat','access':'faccessat','rename':'renameat',
 'readlink':'readlinkat','chmod':'fchmodat','epoll_wait':'epoll_pwait','dup2':'dup3'}
s=open(sys.argv[1],encoding='utf-8').read()
rows=[(int(m.group(1)),int(m.group(2))) for m in re.finditer(r'line\("  case (\d+):\s*return syscall\((\d+)', s)]
dups={}
for n,_ in rows: dups[n]=dups.get(n,0)+1
bad=0
for n,c in dups.items():
    if c>1: print(f"FAIL case {n} 出现 {c} 次（重复 case 会让 C 编译失败）"); bad+=1
for n,tgt in rows:
    nm=rev.get(n)
    if nm is None: print(f"FAIL case {n} 在 unistd_64.h 里没有对应调用名"); bad+=1; continue
    key=variant.get(nm,nm); exp=ag.get(key)
    if exp is None: print(f"WARN case {n} ({nm}) → {tgt}：asm-generic 无 {key}，需人工确认"); continue
    if exp!=tgt: print(f"FAIL case {n} ({nm}) → 用 {tgt}，头文件是 {exp}"); bad+=1
print(f"emit 条目 {len(rows)}，问题 {bad}")
sys.exit(1 if bad else 0)
PY
