# ==========================================================================
#  moc-lite.mo —— 墨语言子集 → ARM64 原生编译器（自包含、无 import）
#
#  用法: moc tools/moclite.mo /tmp/moclite && /tmp/moclite in.mo out.elf
#  产物: 静态 ARM64 ELF（无 libc，自带 _start，qemu-aarch64 / 安卓直接跑）
#
#  子集语法（v0.2）：
#    fn f(a: i64) -> i64 { ... }      全部 i64（类型标注解析后忽略）
#    var x: i64 = 常量 ;              仅顶层全局（数字/字符串字面量）
#    let x: i64 = expr ;              函数内局部（上限 30 个）
#    x = expr ;  if (e) {} else {}  while (e) {}  return e ;
#    运算：+ - * / % == != < <= > >= 一元负号 括号 字符串字面量(\n \\ \")
#    内建：syscall(n,a,b,c,d,e,f)  load8(p) store8(p,v) load64(p) store64(p,v)
#
#  ARM64 寄存器约定（编译器私有，不遵循 SysV）：
#    x9=累加器  x10/x11=临时  x12=地址暂存  x29=fp
#    push/pop 走 sp（16 字节槽）；参数由调用方压栈，被调方 fp 正偏移读取；
#    返回值 x9。全部编码经 aarch64 binutils objdump 实证（2026-11-29）。
# ==========================================================================

var CODE:  [1048576] byte = 0;
var DATA:  [8388608]  byte = 0;
var SRC:   [1048576] byte = 0;
var TOK:   [65536]   i64 = 0;    # 1=id 2=num 3=str 4=punct 0=EOF
var TV:    [65536]   i64 = 0;
var NAMES: [32768]   byte = 0;
var NLEN:  i64 = 0;
var NT:    i64 = 0;
var TP:    i64 = 0;
var CLEN:  i64 = 0;
var DLEN:  i64 = 16;   # 数据段头 16 字节：argc/argv

var GN:  [1024] i64 = 0;   # 名偏移
var GA:  [1024] i64 = 0;   # fn:代码偏移 gvar:数据偏移 lvar:fp 偏移
var GT:  [1024] i64 = 0;   # 1=fn 2=gvar 3=lvar
var NSY: i64 = 0;
var FN_NARG: [1024] i64 = 0;
var ES:    [1024] i64 = 0;   # 每符号数组元素大小（1=byte 8=i64）
var ESZ:    i64 = 8;        # skip_type 当前元素大小
var NARGC: i64 = 0;       # 当前函数参数数（emit epilogue 用不到，留作断言）

var FXPC: [4096] i64 = 0;
var FXLB: [4096] i64 = 0;
var FXK:  [4096] i64 = 0;   # 1=b 2=b.cond 3=bl 4=cbz
var NFX:  i64 = 0;
var LBPC: [1024] i64 = 0;   # -1=未放置
var NLB:  i64 = 0;
var LVAR_N: i64 = 0;
var FRAME: i64 = 256;
var TYSZ: i64 = 8;
var ABASE: i64 = 1048576;   # 数组全局区基址（数据段内偏移，BSS）
var ALEN: i64 = 0;          # 数组区已用字节数

# ---------------- 架构探测（宿主 x86_64 / 目标 ARM64 的 syscall 号不同） ----------------
var ISARM: i64 = 0;
fn detect_arch() -> i64 {
    # arm64 getpid=172；x86_64 172 不是 getpid（返回负/0）
    let pid: i64 = syscall(172, 0, 0, 0, 0, 0, 0);
    if pid > 0 { ISARM = 1; }
    return 0;
}
fn s_open(path: i64) -> i64 {
    if ISARM == 1 { return syscall(56, 0 - 100, path, 0, 0, 0, 0); }
    return syscall(2, path, 0, 0, 0, 0, 0);
}
fn s_create(path: i64) -> i64 {
    # O_WRONLY|O_CREAT|O_TRUNC = 1|64|512 = 577；mode 0700=448
    if ISARM == 1 { return syscall(56, 0 - 100, path, 577, 448, 0, 0); }
    return syscall(257, 0 - 100, path, 577, 448, 0, 0);
}
fn s_read(fd: i64, buf: i64, n: i64) -> i64 {
    if ISARM == 1 { return syscall(63, fd, buf, n, 0, 0, 0); }
    return syscall(0, fd, buf, n, 0, 0, 0);
}
fn s_write(fd: i64, buf: i64, n: i64) -> i64 {
    if ISARM == 1 { return syscall(64, fd, buf, n, 0, 0, 0); }
    return syscall(1, fd, buf, n, 0, 0, 0);
}
fn s_close(fd: i64) -> i64 {
    if ISARM == 1 { return syscall(57, fd, 0, 0, 0, 0, 0); }
    return syscall(3, fd, 0, 0, 0, 0, 0);
}

# ---------------- 错误 ----------------
var ERRMSG: [128] byte = 0;
var DT: [32] byte = 48;
var TPDBG: [24] byte = 32;
fn fail(m: i64) -> i64 {
    let j: i64 = 0;
    # TP/kind/val 十进制写进 TPDBG（简易 itoa）
    let q: i64 = TP;
    let qi: i64 = 0;
    while qi < 20 {
        store8(&TPDBG + 19 - qi, 48 + q - (q / 10) * 10);
        q = q / 10;
        if q == 0 { break; }
        qi = qi + 1;
    }
    store8(&TPDBG + 20, 32);
    q = tk();
    qi = 0;
    while qi < 2 {
        store8(&TPDBG + 21 + qi, 48 + q - (q / 10) * 10);
        q = q / 10;
        if q == 0 { break; }
        qi = qi + 1;
    }
    store8(&TPDBG + 23, 10);
    while load8(m + j) != 0 { store8(&ERRMSG + j, load8(m + j)); j = j + 1; }
    store8(&ERRMSG + j, 0);
    # 调试：附上 token 下标与当前 token kind/val
    syscall(1, 2, &ERRMSG, j, 0, 0, 0);
    syscall(1, 2, &TPDBG, 24, 0, 0, 0);
    # 上下文：TP-4..TP+4 每个 token 一行 "idx kind val"
    let di: i64 = TP - 14;
    while di < TP + 4 {
        if di >= 0 {
            if di < NT {
                itoa6(&DT, di); store8(&DT + 6, 32);
                itoa6(&DT + 7, TOK[di]); store8(&DT + 13, 32);
                itoa6(&DT + 14, TV[di]); store8(&DT + 20, 32);
                let ln: i64 = 21;
                if TOK[di] == 1 {
                    while load8(&NAMES + TV[di] + ln - 21) != 0 {
                        store8(&DT + ln, load8(&NAMES + TV[di] + ln - 21));
                        ln = ln + 1;
                    }
                }
                store8(&DT + ln, 10);
                syscall(1, 2, &DT, ln + 1, 0, 0, 0);
            }
        }
        di = di + 1;
    }
    syscall(60, 1, 0, 0, 0, 0, 0);
    syscall(93, 1, 0, 0, 0, 0, 0);
    return 0;
}

# ---------------- 机器码发射 ----------------
fn e32(w: i64) -> i64 {
    store8(&CODE + CLEN, w & 255);
    store8(&CODE + CLEN + 1, (w >> 8) & 255);
    store8(&CODE + CLEN + 2, (w >> 16) & 255);
    store8(&CODE + CLEN + 3, (w >> 24) & 255);
    CLEN = CLEN + 4;
    return 0;
}
fn g_li(rd: i64, v: i64) -> i64 {
    let hw: i64 = 0;
    let part: i64 = 0;
    let movz: i64 = 0xd2800000;
    let movk: i64 = 0xf2800000;
    while hw < 4 {
        part = (v >> (hw * 16)) & 65535;
        if hw == 0 {
            e32(movz | (part << 5) | rd);
        } else {
            e32(movk | (hw << 21) | (part << 5) | rd);
        }
        hw = hw + 1;
    }
    return 0;
}
fn g_add(rrd: i64, rn: i64, rm: i64) -> i64 { e32(0x8b000000 | (rm << 16) | (rn << 5) | rrd); return 0; }
fn g_sub(rrd: i64, rn: i64, rm: i64) -> i64 { e32(0xcb000000 | (rm << 16) | (rn << 5) | rrd); return 0; }
fn g_mul(rrd: i64, rn: i64, rm: i64) -> i64 { e32(0x9b000000 | (rm << 16) | (31 << 10) | (rn << 5) | rrd); return 0; }
fn g_lslv(rrd: i64, rn: i64, rm: i64) -> i64 { e32(0x9ac00000 | (rm << 16) | (8 << 10) | (rn << 5) | rrd); return 0; }
fn g_lsrv(rrd: i64, rn: i64, rm: i64) -> i64 { e32(0x9ac00000 | (rm << 16) | (10 << 10) | (rn << 5) | rrd); return 0; }
fn g_msub(rrd: i64, rn: i64, rm: i64, ra: i64) -> i64 { e32(0x9b008000 | (rm << 16) | (ra << 10) | (rn << 5) | rrd); return 0; }
fn g_sdiv(rrd: i64, rn: i64, rm: i64) -> i64 { e32(0x9ac00c00 | (rm << 16) | (rn << 5) | rrd); return 0; }
fn g_mneg(rrd: i64, rn: i64, rm: i64) -> i64 { e32(0x9b008000 | (rm << 16) | (31 << 10) | (rn << 5) | rrd); return 0; }
fn g_cmp_rr(rn: i64, rm: i64) -> i64 { e32(0xeb000000 | (rm << 16) | (rn << 5) | 31); return 0; }
fn g_cset(rd: i64, cc: i64) -> i64 {
    let inv: i64 = cc + 1;
    if (cc & 1) == 1 { inv = cc - 1; }
    e32(0x9a9f0000 | (inv << 12) | 0x7e0 | rd);
    return 0;
}
fn g_push(r: i64) -> i64 { e32(0xf8000c00 | 0x1f0000 | (31 << 5) | r); return 0; }
fn g_pop(r: i64) -> i64 { e32(0xf8410400 | (31 << 5) | r); return 0; } # ldr xR,[sp],#16（binutils 实证 0xf84107ea）
fn g_stur(rd: i64, rn: i64, off: i64) -> i64 { e32(0xf8000000 | ((off & 511) << 12) | (rn << 5) | rd); return 0; }
fn g_ldur(rd: i64, rn: i64, off: i64) -> i64 { e32(0xf8400000 | ((off & 511) << 12) | (rn << 5) | rd); return 0; }
fn g_ldr_fp(rd: i64, off: i64) -> i64 { e32(0xf9400000 | ((off >> 3) << 10) | (29 << 5) | rd); return 0; }
fn g_mov_rr(rd: i64, rm: i64) -> i64 { e32(0xaa0003e0 | (rm << 16) | rd); return 0; }
fn g_ret() -> i64 { e32(0xd65f03c0); return 0; }
fn g_svc() -> i64 { e32(0xd4000001); return 0; }
fn g_ldrb(rd: i64, rn: i64) -> i64 { e32(0x39400000 | (rn << 5) | rd); return 0; }
fn g_strb(rd: i64, rn: i64) -> i64 { e32(0x39000000 | (rn << 5) | rd); return 0; }
fn g_ldr_at(rd: i64, rn: i64) -> i64 { e32(0xf9400000 | (rn << 5) | rd); return 0; }
fn g_str_at(rd: i64, rn: i64) -> i64 { e32(0xf8000000 | (rn << 5) | rd); return 0; }
fn g_mov_fp_sp() -> i64 { e32(0x910003fd); return 0; }
fn g_stp_frame() -> i64 { e32(0xa9bf7bfd); return 0; }
fn g_ldp_ret() -> i64 { e32(0xa8c17bfd); return 0; }
fn g_add_sp_imm(v: i64) -> i64 { e32(0x91000000 | (v << 10) | (31 << 5) | 31); return 0; }
fn g_sub_sp_imm(v: i64) -> i64 { e32(0xd1000000 | (v << 10) | (31 << 5) | 31); return 0; }
fn g_or(rrd: i64, rn: i64, rm: i64) -> i64 { e32(0xaa000000 | (rm << 16) | (rn << 5) | rrd); return 0; }
fn g_and(rrd: i64, rn: i64, rm: i64) -> i64 { e32(0x8a000000 | (rm << 16) | (rn << 5) | rrd); return 0; }
fn g_gaddr(rd: i64, off: i64) -> i64 { g_li(rd, 268435456 + off); return 0; }

# ---------------- 标签与修复 ----------------
fn new_label() -> i64 {
    LBPC[NLB] = 0 - 1;
    NLB = NLB + 1;
    return NLB - 1;
}
fn add_fix(l: i64, kind: i64) -> i64 {
    FXPC[NFX] = CLEN - 4;
    FXLB[NFX] = l;
    FXK[NFX] = kind;
    NFX = NFX + 1;
    return 0;
}
fn place_label(l: i64) -> i64 {
    if LBPC[l] != 0 - 1 { fail("label placed twice"); return 0; }
    LBPC[l] = CLEN;
    return 0;
}
fn load32(p: i64) -> i64 {
    return load8(p) | (load8(p + 1) << 8) | (load8(p + 2) << 16) | (load8(p + 3) << 24);
}
fn store32(p: i64, w: i64) -> i64 {
    store8(p, w & 255); store8(p + 1, (w >> 8) & 255);
    store8(p + 2, (w >> 16) & 255); store8(p + 3, (w >> 24) & 255);
    return 0;
}
fn resolve_fixups() -> i64 {
    let i: i64 = 0;
    let w: i64 = 0;
    let tgt: i64 = 0;
    let pc: i64 = 0;
    let d: i64 = 0;
    while i < NFX {
        pc = FXPC[i];
        if FXLB[i] >= 2000000 {
            # 前向/陈旧 &global：resolve 时重写全部 4 条 li 指令（movz+3×movk），rd 取自原指令
            w = load32(&CODE + pc);
            d = 268435456 + GA[FXLB[i] - 2000000];
            tgt = w & 31;
            store32(&CODE + pc,      0xd2800000 | ((d & 65535) << 5) | tgt);
            store32(&CODE + pc + 4,  0xf2a00000 | (((d >> 16) & 65535) << 5) | tgt);
            store32(&CODE + pc + 8,  0xf2c00000 | (((d >> 32) & 65535) << 5) | tgt);
            store32(&CODE + pc + 12, 0xf2e00000 | (((d >> 48) & 65535) << 5) | tgt);
            i = i + 1;
        } else {
        if FXLB[i] >= 1000000 {
            # 函数调用修复：FXLB = 1000000 + 符号下标，目标 = GA[code offset]
            w = load32(&CODE + pc);
            d = (GA[FXLB[i] - 1000000] - pc) / 4;
            store32(&CODE + pc, w | (d & 0x3ffffff));
            i = i + 1;
        } else {
            tgt = LBPC[FXLB[i]];
            if tgt < 0 { fail("unresolved label"); return 0; }
            w = load32(&CODE + pc);
            d = (tgt - pc) / 4;
            if FXK[i] == 1 { w = w | (d & 0x3ffffff); }
            if FXK[i] == 2 { w = w | ((d & 0x7ffff) << 5); }
            if FXK[i] == 3 { w = w | (d & 0x3ffffff); }
            if FXK[i] == 4 { w = w | ((d & 0x7ffff) << 5); }
            store32(&CODE + pc, w);
            i = i + 1;
        }
        }
        i = i + 0;
    }
    return 0;
}

# ---------------- 词法 ----------------
var KW0: i64 = 0;
var KW1: i64 = 0;
var KW2: i64 = 0;
var KW3: i64 = 0;
var KW4: i64 = 0;
var KW5: i64 = 0;
var KW6: i64 = 0;
var KW7: i64 = 0;
var BRKLB: [16] i64 = 0;
var BRK_N: i64 = 0;
fn kw_init() -> i64 {
    KW0 = intern("fn"); KW1 = intern("var"); KW2 = intern("let");
    KW3 = intern("if"); KW4 = intern("else"); KW5 = intern("while"); KW6 = intern("return");
    KW7 = intern("break");
    return 0;
}
fn is_kw(k: i64) -> i64 {
    let n: i64 = KW0;
    if k == 1 { n = KW1; }
    if k == 2 { n = KW2; }
    if k == 3 { n = KW3; }
    if k == 4 { n = KW4; }
    if k == 5 { n = KW5; }
    if k == 6 { n = KW6; }
    if k == 7 { n = KW7; }
    if tk() == 1 {
        if tv() == n { return 1; }
    }
    return 0;
}

fn eq_at(base: i64, off: i64, p: i64) -> i64 {
    let j: i64 = 0;
    while load8(p + j) != 0 {
        if load8(base + off + j) != load8(p + j) { return 0; }
        j = j + 1;
    }
    if load8(base + off + j) != 0 { return 0; }
    return 1;
}
fn intern(p: i64) -> i64 {
    let i: i64 = 0;
    while i < NLEN {
        if eq_at(&NAMES, i, p) == 1 { return i; }
        while load8(&NAMES + i) != 0 { i = i + 1; }
        i = i + 1;
    }
    let j: i64 = 0;
    while load8(p + j) != 0 { store8(&NAMES + NLEN + j, load8(p + j)); j = j + 1; }
    store8(&NAMES + NLEN + j, 0);
    i = NLEN;
    NLEN = NLEN + j + 1;
    return i;
}

fn is_digit(c: i64) -> i64 { if c >= 48 { if c <= 57 { return 1; } } return 0; }
fn is_alpha(c: i64) -> i64 {
    if c >= 97 { if c <= 122 { return 1; } }
    if c >= 65 { if c <= 90 { return 1; } }
    if c >= 48 { if c <= 57 { return 1; } }
    if c == 95 { return 1; }
    return 0;
}

fn lex() -> i64 {
    let p: i64 = 0;
    NT = 0;
    while load8(&SRC + p) != 0 {
        let c: i64 = load8(&SRC + p);
        if c == 32 { p = p + 1; }
        else {
            if c == 9 { p = p + 1; }
            else {
                if c == 10 { p = p + 1; }
                else {
                    if c == 13 { p = p + 1; }
                    else {
                        if c == 35 {   # '#' 注释
                            while load8(&SRC + p) != 0 {
                                
                                if load8(&SRC + p) == 10 { p = p + 1; break; }
                                p = p + 1;
                            }
                        }
                        else {
                            if is_digit(c) == 1 {
                                let v: i64 = 0;
                                if c == 48 {
                                    if load8(&SRC + p + 1) == 120 {
                                        p = p + 2;
                                        while 1 {
                                            let hc: i64 = load8(&SRC + p);
                                            let hd: i64 = 0 - 1;
                                            if hc >= 48 { if hc <= 57 { hd = hc - 48; } }
                                            if hc >= 97 { if hc <= 102 { hd = hc - 87; } }
                                            if hd < 0 { break; }
                                            v = v * 16 + hd;
                                            p = p + 1;
                                        }
                                        TOK[NT] = 2; TV[NT] = v; NT = NT + 1;
                                        # 十六进制走完，跳过十进制循环
                                        v = 0 - 2;
                                    }
                                }
                                if v != 0 - 2 {
                                    while is_digit(load8(&SRC + p)) == 1 {
                                        v = v * 10 + load8(&SRC + p) - 48;
                                        p = p + 1;
                                    }
                                    TOK[NT] = 2; TV[NT] = v; NT = NT + 1;
                                }
                            }
                            else {
                                if is_alpha(c) == 1 {
                                    let buf: i64 = &NAMES + 32000;
                                    let n: i64 = 0;
                                    while is_alpha(load8(&SRC + p)) == 1 {
                                        store8(buf + n, load8(&SRC + p));
                                        n = n + 1;
                                        p = p + 1;
                                    }
                                    store8(buf + n, 0);
                                    TOK[NT] = 1; TV[NT] = intern(buf); NT = NT + 1;
                                }
                                else {
                                    if c == 34 {
                                        p = p + 1;
                                        while (DLEN & 7) != 0 { store8(&DATA + DLEN, 0); DLEN = DLEN + 1; }
                                        TOK[NT] = 3; TV[NT] = 268435456 + DLEN; NT = NT + 1;
                                        while load8(&SRC + p) != 34 {
                                            if load8(&SRC + p) == 0 { fail("unterminated string"); return 0; }
                                            if load8(&SRC + p) == 92 {
                                                p = p + 1;
                                                let e: i64 = load8(&SRC + p);
                                                if e == 110 { store8(&DATA + DLEN, 10); }
                                                else {
                                                    if e == 92 { store8(&DATA + DLEN, 92); }
                                                    else {
                                                        if e == 34 { store8(&DATA + DLEN, 34); }
                                                        else { store8(&DATA + DLEN, e); }
                                                    }
                                                }
                                                p = p + 1;
                                            } else {
                                                store8(&DATA + DLEN, load8(&SRC + p));
                                                p = p + 1;
                                            }
                                            DLEN = DLEN + 1;
                                        }
                                        store8(&DATA + DLEN, 0); DLEN = DLEN + 1;
                                        while (DLEN & 7) != 0 { store8(&DATA + DLEN, 0); DLEN = DLEN + 1; }
                                        p = p + 1;
                                    }
                                    else {
                                        let c2: i64 = (c << 8) | load8(&SRC + p + 1);
                                        if c2 == 8509 {         # '!=' (33<<8|61)
                                            TOK[NT] = 4; TV[NT] = c2; NT = NT + 1; p = p + 2;
                                        } else {
                                            if c2 == 15934 {    # '>>' (62<<8|62)
                                                TOK[NT] = 4; TV[NT] = c2; NT = NT + 1; p = p + 2;
                                            } else {
                                                if c2 == 15420 {    # '<<' (60<<8|60)
                                                    TOK[NT] = 4; TV[NT] = c2; NT = NT + 1; p = p + 2;
                                                } else {
                                            if c2 == 15421 {    # '<=' (60<<8|61)
                                                TOK[NT] = 4; TV[NT] = c2; NT = NT + 1; p = p + 2;
                                            } else {
                                                if c2 == 15933 {  # '>=' 0x3e3d
                                                    TOK[NT] = 4; TV[NT] = c2; NT = NT + 1; p = p + 2;
                                                } else {
                                                    if c2 == 15677 {  # '==' 0x3d3d
                                                        TOK[NT] = 4; TV[NT] = c2; NT = NT + 1; p = p + 2;
                                                    } else {
                                                        TOK[NT] = 4; TV[NT] = c; NT = NT + 1; p = p + 1;
                                                    }
                                                }
                                            }
                                        }
                                        }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    TOK[NT] = 0; TV[NT] = 0; NT = NT + 1;
    return 0;
}
fn skip_line(p0: i64) -> i64 {
    let p: i64 = p0;
    while load8(&SRC + p) != 0 {
        if load8(&SRC + p) == 10 { return p + 1; }
        p = p + 1;
    }
    return p;
}

# ---------------- 解析辅助 ----------------
fn tk() -> i64 { return TOK[TP]; }
fn tv() -> i64 { return TV[TP]; }
fn eat_p(ch: i64) -> i64 {
    if tk() != 4 { fail("expected punct"); return 0; }
    if tv() != ch { fail("wrong punct"); return 0; }
    TP = TP + 1;
    return 0;
}
fn peek_p(off: i64) -> i64 {
    if TOK[TP + off] == 4 { return TV[TP + off]; }
    return 0;
}
fn skip_type() -> i64 {
    ESZ = 8;
    TYSZ = 8;
    if tk() == 4 {
        if tv() == 58 {   # ':'
            TP = TP + 1;
            if tk() == 1 { TP = TP + 1; }
            if tk() == 4 {
                if tv() == 91 {   # '[' 数组类型：记录元素数与元素类型
                    TP = TP + 1;
                    TYSZ = 0;
                    ESZ = 8;
                    if tk() == 2 { TYSZ = tv(); TP = TP + 1; }
                    if tk() == 4 {
                        if tv() == 93 { TP = TP + 1; }
                    }
                    if tk() == 1 {
                        if tv() == intern("i64") { TYSZ = TYSZ * 8; } else { ESZ = 1; }
                        TP = TP + 1;
                    }
                }
            }
        }
    }
    return 0;
}
fn sym_find(n: i64) -> i64 {
    let i: i64 = NSY - 1;
    while i >= 0 {
        if GN[i] == n { return i; }
        i = i - 1;
    }
    return 0 - 1;
}

# ---------------- 表达式 ----------------
fn expr_logic() -> i64 {
    expr_cmp();
    let lop: i64 = peek_p(0);
    while 1 {
        if lop == 124 {
            TP = TP + 1;
            if peek_p(0) == 124 { TP = TP + 1; }
            g_push(9);
            expr_cmp();
            g_pop(10);
            g_or(9, 10, 9);
            lop = peek_p(0);
        } else {
            if lop == 38 {
                TP = TP + 1;
                if peek_p(0) == 38 { TP = TP + 1; }
                g_push(9);
                expr_cmp();
                g_pop(10);
                g_and(9, 10, 9);
                lop = peek_p(0);
            } else {
                return 0;
            }
        }
    }
    return 0;
}
fn expr() -> i64 { return expr_logic(); }

fn expr_cmp() -> i64 {
    expr_add();
    let op: i64 = peek_p(0);
    if op == 60     { g_push(9); TP = TP + 1; expr_add(); g_pop(10); g_cmp_rr(10, 9); g_cset(9, 11); return 0; }  # '<' = LT
    if op == 15421 { g_push(9); TP = TP + 1; expr_add(); g_pop(10); g_cmp_rr(10, 9); g_cset(9, 13); return 0; }  # '<=' = LE (60<<8|61)
    if op == 15677 { g_push(9); TP = TP + 1; expr_add(); g_pop(10); g_cmp_rr(10, 9); g_cset(9, 0);  return 0; }  # '==' = EQ
    if op == 15933 { g_push(9); TP = TP + 1; expr_add(); g_pop(10); g_cmp_rr(10, 9); g_cset(9, 10); return 0; }  # '>=' = GE
    if op == 62     { g_push(9); TP = TP + 1; expr_add(); g_pop(10); g_cmp_rr(10, 9); g_cset(9, 12); return 0; }  # '>' = GT
    if op == 8509   { g_push(9); TP = TP + 1; expr_add(); g_pop(10); g_cmp_rr(10, 9); g_cset(9, 1);  return 0; }  # '!=' = NE (33<<8|61)
    return 0;
}
fn expr_add() -> i64 {
    expr_mul();
    let op: i64 = peek_p(0);
    while 1 {
        if op == 43 {
            TP = TP + 1;
            g_push(9);
            expr_mul();
            g_pop(10);
            g_add(9, 10, 9);
            op = peek_p(0);
        } else {
            if op == 45 {
                TP = TP + 1;
                g_push(9);
                expr_mul();
                g_pop(10);
                g_sub(9, 10, 9);
                op = peek_p(0);
            } else {
                if op == 124 {
                    if peek_p(1) == 124 { return 0; }   # '||' 留给 expr_logic
                    TP = TP + 1;
                    g_push(9);
                    expr_mul();
                    g_pop(10);
                    g_or(9, 10, 9);
                    op = peek_p(0);
                } else {
                    if op == 38 {
                        TP = TP + 1;
                        g_push(9);
                        expr_mul();
                        g_pop(10);
                        g_and(9, 10, 9);
                        op = peek_p(0);
                    } else {
                        return 0;
                    }
                }
            }
        }
    }
    return 0;
}
fn expr_mul() -> i64 {
    expr_unary();
    let op: i64 = peek_p(0);
    while 1 {
        if op == 42 {
            TP = TP + 1;
            g_push(9);
            expr_unary();
            g_pop(10);
            g_mul(9, 10, 9);
            op = peek_p(0);
        } else {
            if op == 47 {
                TP = TP + 1;
                g_push(9);
                expr_unary();
                g_pop(10);
                g_sdiv(9, 10, 9);
                op = peek_p(0);
            } else {
                if op == 37 {
                    TP = TP + 1;
                    g_push(9);
                    expr_unary();
                    g_pop(10);
                    g_mov_rr(11, 9);
                    g_sdiv(9, 10, 9);
                    g_msub(9, 9, 11, 10);
                    op = peek_p(0);
                } else {
                    if op == 15934 {   # >>
                        TP = TP + 1;
                        g_push(9);
                        expr_unary();
                        g_pop(10);
                        g_mov_rr(11, 9);
                        g_lsrv(9, 10, 11);
                        op = peek_p(0);
                    } else {
                        if op == 15420 {   # <<
                            TP = TP + 1;
                            g_push(9);
                            expr_unary();
                            g_pop(10);
                            g_mov_rr(11, 9);
                            g_lslv(9, 10, 11);
                            op = peek_p(0);
                        } else {
                            return 0;
                        }
                    }
                }
            }
        }
    }
    return 0;
}
fn expr_unary() -> i64 {
    if tk() == 4 {
        if tv() == 45 {
            TP = TP + 1;
            g_li(11, 0);
            expr_unary();
            g_sub(9, 11, 9);
            return 0;
        }
    }
    return expr_atom();
}
fn emit_call(s: i64) -> i64 {
    TP = TP + 1;
    eat_p(40);
    let narg: i64 = 0;
    if tk() == 4 {
        if tv() == 41 {
            TP = TP + 1;
            e32(0x94000000);
            add_fix(s + 1000000, 3);
            return 0;
        }
    }
    while 1 {
        expr();
        g_push(9);
        narg = narg + 1;
        if tk() == 4 {
            if tv() == 44 { TP = TP + 1; }
            else { break; }
        } else {
            break;
        }
    }
    eat_p(41);
    e32(0x94000000);
    add_fix(s + 1000000, 3);
    if narg > 0 { g_add_sp_imm(16 * narg); }
    return 0;
}
fn emit_syscall() -> i64 {
    eat_p(40);
    if tk() != 2 { fail("syscall: literal nr required"); return 0; }
    let n: i64 = tv();
    TP = TP + 1;
    if tk() == 4 {
        if tv() == 44 { TP = TP + 1; }
    }
    let k: i64 = 0;
    while 1 {
        expr();
        g_push(9);
        k = k + 1;
        if tk() == 4 {
            if tv() == 44 { TP = TP + 1; }
            else { break; }
        } else {
            break;
        }
    }
    eat_p(41);
    if k > 6 { fail("syscall: too many args"); return 0; }
    if n == 2 {
        # x86 open(path,flags,mode) → openat(AT_FDCWD, ...)
        if k > 6 { fail("open: 1-6 args"); return 0; }
        if k < 1 { fail("open: 1-6 args"); return 0; }
        let dd: i64 = k - 3;
        while dd > 0 { g_pop(6); dd = dd - 1; }
        if k == 1 { g_pop(1); g_li(2, 0); g_li(3, 0); }
        if k == 2 { g_pop(2); g_pop(1); g_li(3, 0); }
        if k >= 3 { g_pop(3); g_pop(2); g_pop(1); }
        g_li(0, 0 - 100);
        g_li(8, 56);
        g_svc();
        g_mov_rr(9, 0);
        return 0;
    }
    # x86_64 号 → ARM64 号翻译
    let na: i64 = n;
    if n == 0 { na = 63; }      # read
    if n == 1 { na = 64; }      # write
    if n == 3 { na = 57; }      # close
    if n == 12 { na = 33; }     # brk
    if n == 257 { na = 56; }    # openat
    if n == 60 { na = 93; }     # exit
    if n == 89 { na = 78; }     # readlink
    if n == 158 { na = 168; }   # arch_prctl → 无对应，落 168(getppid? no) 占位
    if n == 231 { na = 93; }    # exit_group
    # 依压栈逆序弹入 x5..x0
    let r: i64 = k - 1;
    while r >= 0 {
        g_pop(r);
        r = r - 1;
    }
    g_li(8, na);
    g_svc();
    g_mov_rr(9, 0);
    return 0;
}

fn expr_atom() -> i64 {
    if tk() == 4 {
        if tv() == 38 {   # '&' 取址
            TP = TP + 1;
            let an: i64 = tv();
            TP = TP + 1;
            let as: i64 = sym_find(an);
            if as < 0 {
                as = NSY;                    # 前向引用占位（var 稍后定义）
                GN[as] = an; GT[as] = 5; GA[as] = 0;
                NSY = NSY + 1;
            }
            if GT[as] == 3 {
                g_mov_rr(9, 29);
                g_li(11, GA[as]);
                g_sub(9, 9, 11);
            } else {
                if GT[as] != 2 {
                    if GT[as] != 5 {
                        fail("addr: not addressable");
                        return 0;
                    }
                }
                g_li(9, 268435456 + GA[as]);
                add_fix(2000000 + as, 5);
                FXPC[NFX - 1] = CLEN - 16;   # 指向 li 的 movz（首条）
            }
            return 0;
        }
    }
    if tk() == 2 { g_li(9, tv()); TP = TP + 1; return 0; }
    if tk() == 3 { g_li(9, tv()); TP = TP + 1; return 0; }
    if tk() == 4 {
        if tv() == 40 {
            TP = TP + 1;
            expr();
            eat_p(41);
            return 0;
        }
    }
    if tk() == 1 {
        let n: i64 = tv();
        if n == intern("syscall") { TP = TP + 1; return emit_syscall(); }
        if n == intern("argc") {
            TP = TP + 1; eat_p(40); eat_p(41);
            g_gaddr(12, 0);
            g_ldr_at(9, 12);
            return 0;
        }
        if n == intern("argv") {
            TP = TP + 1; eat_p(40); expr(); eat_p(41);
            g_li(11, 8);
            g_mul(9, 9, 11);            # x9 = i*8
            g_gaddr(12, 8);
            g_ldr_at(10, 12);           # x10 = argv 基址
            e32(0xf8606800 | (9 << 16) | (10 << 5) | 9);   # ldr x9,[x10,x9]（寄存器偏移，binutils 实证 0xf8696949）
            return 0;
        }
        if n == intern("addr") {   # addr(全局名) → 绝对地址
            TP = TP + 1;
            eat_p(40);
            let gn: i64 = tv();
            TP = TP + 1;
            eat_p(41);
            let gs: i64 = sym_find(gn);
            if gs < 0 { fail("addr: unknown"); return 0; }
            g_gaddr(9, GA[gs]);
            return 0;
        }
        if n == intern("load8") {
            TP = TP + 1; eat_p(40); expr(); eat_p(41);
            g_ldrb(9, 9);
            return 0;
        }
        if n == intern("load64") {
            TP = TP + 1; eat_p(40); expr(); eat_p(41);
            g_ldr_at(9, 9);
            return 0;
        }
        if n == intern("store8") {
            TP = TP + 1; eat_p(40); expr(); g_push(9); eat_p(44); expr();
            g_pop(10);
            g_strb(9, 10);
            eat_p(41);
            g_li(9, 0);
            return 0;
        }
        if n == intern("store64") {
            TP = TP + 1; eat_p(40); expr(); g_push(9); eat_p(44); expr();
            g_pop(10);
            g_str_at(9, 10);
            eat_p(41);
            g_li(9, 0);
            return 0;
        }
        let s: i64 = sym_find(n);
        if s < 0 { fail("unknown name"); return 0; }
        if GT[s] == 1 { return emit_call(s); }
        if GT[s] == 2 { g_gaddr(10, GA[s]); }
        else {
            if GT[s] == 3 {
                g_mov_rr(10, 29);
                g_li(11, GA[s]);
                g_sub(10, 10, 11);
            } else {
                fail("bad expression");
                return 0;
            }
        }
        if peek_p(1) == 91 {   # A[i] 读取
            TP = TP + 2;
            g_push(10);
            expr();                # 下标 → x9
            g_li(11, ES[s]);
            g_mul(9, 9, 11);
            g_pop(10);
            g_add(9, 10, 9);
            g_ldr_at(9, 9);
            eat_p(93);
            return 0;
        }
        TP = TP + 1;
        g_ldr_at(9, 10);
        return 0;
    }
    fail("bad expression");
    return 0;
}

# ---------------- 语句 ----------------
fn declare_local(n: i64) -> i64 {
    if LVAR_N >= 30 { fail("too many locals"); return 0; }
    # 数组局部按总尺寸占槽（保持 8 字节对齐），标量占 8 字节
    if TYSZ > 8 { LVAR_N = LVAR_N + (TYSZ + 7) / 8; } else { LVAR_N = LVAR_N + 1; }
    let off: i64 = 8 * LVAR_N;
    let ls: i64 = NSY;
    GN[ls] = n; GA[ls] = off; GT[ls] = 3;
    ES[ls] = ESZ;
    NSY = NSY + 1;
    return ls;
}
fn cmp_tail() -> i64 {
    let cop: i64 = peek_p(0);
    if cop == 60 { TP = TP + 1; g_push(9); expr(); g_pop(10); g_cmp_rr(10, 9); g_cset(9, 11); return 0; }
    if cop == 15421 { TP = TP + 1; g_push(9); expr(); g_pop(10); g_cmp_rr(10, 9); g_cset(9, 13); return 0; }
    if cop == 15677 { TP = TP + 1; g_push(9); expr(); g_pop(10); g_cmp_rr(10, 9); g_cset(9, 0); return 0; }
    if cop == 15933 { TP = TP + 1; g_push(9); expr(); g_pop(10); g_cmp_rr(10, 9); g_cset(9, 10); return 0; }
    if cop == 62 { TP = TP + 1; g_push(9); expr(); g_pop(10); g_cmp_rr(10, 9); g_cset(9, 12); return 0; }
    if cop == 8509 { TP = TP + 1; g_push(9); expr(); g_pop(10); g_cmp_rr(10, 9); g_cset(9, 1); return 0; }
    return 0;
}
fn stmt() -> i64 {
    if is_kw(3) {   # if（括号可选）
        TP = TP + 1;
        if tk() == 4 {
            if tv() == 40 {
                TP = TP + 1;
                expr();
                eat_p(41);
            } else {
                expr();
            }
        } else {
            expr();
        }
        cmp_tail();
        e32(0xb4000000 | 9);        # cbz x9 → else/end
        let lelse: i64 = new_label();
        add_fix(lelse, 4);
        block();
        if is_kw(4) {               # else
            TP = TP + 1;
            let lend: i64 = new_label();
            e32(0x14000000);        # b end
            add_fix(lend, 1);
            place_label(lelse);
            block();
            place_label(lend);
        } else {
            place_label(lelse);
        }
        return 0;
    }
    if is_kw(5) {   # while
        TP = TP + 1;
        let ltop: i64 = new_label();
        place_label(ltop);
        BRKLB[BRK_N] = 0 - 1;
        BRK_N = BRK_N + 1;
        if tk() == 4 {
            if tv() == 40 {
                TP = TP + 1;
                expr();
                eat_p(41);
            } else {
                expr();
            }
        } else {
            expr();
        }
        cmp_tail();
        e32(0xb4000000 | 9);        # cbz x9 → end
        let lend: i64 = new_label();
        add_fix(lend, 4);
        BRKLB[BRK_N - 1] = lend;
        block();
        e32(0x14000000);            # b top
        add_fix(ltop, 1);
        BRK_N = BRK_N - 1;
        place_label(lend);
        return 0;
    }
    if is_kw(7) {   # break
        TP = TP + 1;
        e32(0x14000000);
        add_fix(BRKLB[BRK_N - 1], 1);
        eat_p(59);
        return 0;
    }
    if is_kw(6) {   # return
        TP = TP + 1;
        if tk() == 4 {
            if tv() != 59 { expr(); }
            else { g_li(9, 0); }
        } else {
            expr();
        }
        # epilogue: add sp,#FRAME ; ldp x29,x30,[sp],16 ; ret
        g_add_sp_imm(FRAME);
        g_ldp_ret();
        g_ret();
        eat_p(59);
        return 0;
    }
    if is_kw(2) {   # let
        TP = TP + 1;
        let n: i64 = tv();
        TP = TP + 1;
        skip_type();
        eat_p(61);
        expr();
        let s: i64 = declare_local(n);   # 一律新建：no-pop 下复用会撞到其他函数的同名符号
        g_stur(9, 29, 0 - GA[s]);
        eat_p(59);
        return 0;
    }
    if tk() == 1 {
        let n: i64 = tv();
        let s: i64 = sym_find(n);
        if peek_p(1) == 40 {   # 调用语句
            if n == intern("syscall") || n == intern("store8") || n == intern("store64") || n == intern("load8") || n == intern("load64") {
                expr_atom();
                eat_p(59);
                return 0;
            }
            if s < 0 { fail("unknown function"); return 0; }
            emit_call(s);
            g_li(9, 0);
            eat_p(59);
            return 0;
        }
        if peek_p(1) == 91 {   # 数组元素赋值 A[i] = v
            TP = TP + 2;           # 名字 + '['
            expr();                # 下标 → x9
            if s < 0 { fail("unknown name"); return 0; }
            g_li(11, ES[s]);
            g_mul(9, 9, 11);       # 下标*元素大小
            if GT[s] == 2 {
                g_gaddr(10, GA[s]);
            } else {
                if GT[s] == 3 {
                    g_mov_rr(10, 29);
                    g_li(11, GA[s]);
                    g_sub(10, 10, 11);
                } else {
                    fail("cannot assign fn");
                    return 0;
                }
            }
            g_add(9, 10, 9);       # x9 = 基址 + 下标*8
            g_push(9);
            eat_p(93);
            eat_p(61);
            expr();                # RHS → x9
            g_pop(10);
            g_str_at(9, 10);
            eat_p(59);
            return 0;
        }
        if peek_p(1) == 61 {   # 赋值（'=' 不是 '=='）
            TP = TP + 1;
            eat_p(61);
            expr();
            if s < 0 { fail("unknown name"); return 0; }
            if GT[s] == 2 {
                g_gaddr(12, GA[s]);
                g_str_at(9, 12);
            } else {
                if GT[s] == 3 {
                    g_stur(9, 29, 0 - GA[s]);
                } else {
                    fail("cannot assign fn");
                    return 0;
                }
            }
            eat_p(59);
            return 0;
        }
    }
    fail("bad statement");
    return 0;
}
fn block() -> i64 {
    eat_p(123);
    while tk() != 0 {
        if tk() == 4 {
            if tv() == 125 { break; }
        }
        stmt();
    }
    eat_p(125);
    return 0;
}

# ---------------- 顶层 ----------------
fn parse_fn_rest(s: i64) -> i64 {
    eat_p(40);
    let pn: [8] i64 = 0;
    let pn_n: i64 = 0;
    while 1 {
        if tk() != 1 { break; }
        pn[pn_n] = tv();
        pn_n = pn_n + 1;
        TP = TP + 1;
        skip_type();
        if tk() == 4 {
            if tv() == 44 {
                TP = TP + 1;
            } else {
                break;
            }
        } else {
            break;
        }
    }
    eat_p(41);
    if tk() == 4 {
        if tv() == 45 {   # '-'（'->' 被词法拆为 '-' '>'）
            TP = TP + 1;
            if tk() == 4 {
                if tv() == 62 { TP = TP + 1; }
            }
            if tk() == 1 { TP = TP + 1; }
        }
    }
    FN_NARG[s] = pn_n;
    NARGC = pn_n;
    g_stp_frame();
    g_mov_fp_sp();
    g_sub_sp_imm(FRAME);
    # 参数 i 槽地址 = fp + 24 + 16*i（caller 压栈 + retaddr + saved fp/lr）
    let i: i64 = 0;
    while i < pn_n {
        let ls: i64 = NSY;
        GN[ls] = pn[i];
        GA[ls] = 0 - (16 + 16 * (pn_n - 1 - i));  # 存负值：读取端 0-GA → fp+16+16*(N-1-i)
        GT[ls] = 3;
        NSY = NSY + 1;
        i = i + 1;
    }
    LVAR_N = 0;
    block();
    # 默认结尾（若函数末尾已有 return，多出的 epilogue 不可达但无害）
    g_add_sp_imm(FRAME);
    g_ldp_ret();
    g_ret();
    # 不回退 NSY：& 前向占位符与符号必须保持可见，避免索引复用污染 GA
    LVAR_N = 0;
    return 0;
}
fn parse_program() -> i64 {
    while tk() != 0 {
        let matched: i64 = 0;
        if is_kw(1) {   # var 全局
            TP = TP + 1;
            let n: i64 = tv();
            TP = TP + 1;
            skip_type();
            eat_p(61);
            let s: i64 = sym_find(n);
            if s < 0 {
                s = NSY;
                NSY = NSY + 1;
            } else {
                if GT[s] != 5 { fail("name clash"); return 0; }
            }
            GN[s] = n; GT[s] = 2;
            ES[s] = ESZ;
            if TYSZ > 8 {
                GA[s] = ABASE + ALEN;      # 数组 → BSS 高区（memsz 覆盖，文件零页）
                ALEN = ALEN + TYSZ;
                if tk() == 2 { TP = TP + 1; }   # 跳过 "= 0" 初始化
                else { if tk() == 3 { TP = TP + 1; } }
            } else {
                while (DLEN & 7) != 0 { store8(&DATA + DLEN, 0); DLEN = DLEN + 1; }
                GA[s] = DLEN;
                    if tk() == 2 {
                    store64(&DATA + DLEN, tv());
                    TP = TP + 1;
                } else {
                    if tk() == 3 {
                        store64(&DATA + DLEN, tv());
                        TP = TP + 1;
                    } else {
                        store64(&DATA + DLEN, 0);
                    }
                }
                DLEN = DLEN + TYSZ;
            }
            eat_p(59);
            matched = 1;
        }
        if is_kw(0) {   # fn
            TP = TP + 1;
            let n: i64 = tv();
            TP = TP + 1;
            let s: i64 = sym_find(n);
            if s < 0 {
                s = NSY;
                GN[s] = n; GT[s] = 1;
                NSY = NSY + 1;
            } else {
                if GT[s] != 1 { fail("name clash"); return 0; }
            }
            GA[s] = CLEN;
            parse_fn_rest(s);
            matched = 1;
        }
        if matched == 0 {
            fail("top level: expected fn/var");
            return 0;
        }
    }
    return 0;
}

# ---------------- 入口垫片与 ELF ----------------
var INPATH: i64 = 0;
var OUTPATH: i64 = 0;
var ELF: [8388608] byte = 0;

fn emit_bl_to(s: i64) -> i64 {
    e32(0x94000000);
    add_fix(s + 1000000, 3);
    return 0;
}
fn build_and_write() -> i64 {
    let e: i64 = &ELF;
    let i: i64 = 0;
    while i < 176 { store8(e + i, 0); i = i + 1; }
    store8(e, 127); store8(e + 1, 69); store8(e + 2, 76); store8(e + 3, 70);
    store8(e + 4, 2); store8(e + 5, 1); store8(e + 6, 1);
    store8(e + 16, 2);
    store8(e + 18, 183); store8(e + 19, 0);   # e_machine = 0xb7 AArch64
    store8(e + 20, 1);
    store64(e + 24, 4194304 + 176);           # entry = 0x400000 + 代码文件偏移
    store64(e + 32, 64);                      # phoff
    store8(e + 52, 64); store8(e + 54, 56); store8(e + 56, 2);
    let sz: i64 = (176 + CLEN + 4095) & (0 - 4096);
    let p1: i64 = e + 64;
    store8(p1, 1); store8(p1 + 4, 5);
    store64(p1 + 16, 4194304); store64(p1 + 24, 4194304);
    store64(p1 + 32, sz); store64(p1 + 40, sz);
    store64(p1 + 48, 4096);
    let p2: i64 = e + 120;
    store8(p2, 1); store8(p2 + 4, 6);
    store64(p2 + 8, sz);
    store64(p2 + 16, 268435456); store64(p2 + 24, 268435456);
    store64(p2 + 32, DLEN); store64(p2 + 40, ABASE + ALEN);   # filesz=标量/字符串区, memsz=含数组 BSS
    store64(p2 + 48, 4096);
    i = 0;
    while i < CLEN { store8(e + 176 + i, load8(&CODE + i)); i = i + 1; }
    i = 0;
    while i < DLEN { store8(e + sz + i, load8(&DATA + i)); i = i + 1; }
    let total: i64 = sz + DLEN;
    let fd: i64 = s_create(OUTPATH);
    s_write(fd, e, total);
    s_close(fd);
    return 0;
}
fn read_source() -> i64 {
    let fd: i64 = s_open(INPATH);
    if fd < 0 { fail("cannot open input"); return 0; }
    let n: i64 = s_read(fd, &SRC, 1048575);
    s_close(fd);
    if n < 1 { fail("empty input"); return 0; }
    store8(&SRC + n, 0);
    return 0;
}
fn itoa6(dst: i64, v0: i64) -> i64 {
    let v: i64 = v0;
    let k: i64 = 5;
    while k >= 0 {
        store8(dst + k, 48 + v - (v / 10) * 10);
        v = v / 10;
        k = k - 1;
    }
    return 0;
}
fn dump_tokens() -> i64 {
    let di2: i64 = 0;
    while di2 < NT {
        itoa6(&DT, di2);
        store8(&DT + 6, 32);
        itoa6(&DT + 7, TOK[di2]);
        store8(&DT + 13, 32);
        itoa6(&DT + 14, TV[di2]);
        store8(&DT + 20, 10);
        syscall(1, 2, &DT, 21, 0, 0, 0);
        di2 = di2 + 1;
    }
    return 0;
}
fn emit_start() -> i64 {
    # main 符号可能尚未解析（emit_start 先于 parse_program）——占位创建
    let sm: i64 = sym_find(intern("main"));
    if sm < 0 {
        sm = NSY;
        GN[sm] = intern("main"); GT[sm] = 1; GA[sm] = 0;
        NSY = NSY + 1;
    }
    # argc → DATA[0]，argv 基址 → DATA[8]（输出 ELF 数据段基址 0x10000000，无需 fixup）
    e32(0xf94003e9);            # ldr x9,[sp]        argc
    g_gaddr(12, 0);
    g_str_at(9, 12);
    e32(0x910003e9);            # mov x9, sp
    e32(0x91002129);            # add x9, x9, #8     argv 数组基址 = sp+8（[sp+8] 是 argv[0] 的值）
    g_gaddr(12, 8);
    g_str_at(9, 12);
    g_li(9, 0);
    emit_bl_to(sm);
    g_mov_rr(0, 9);
    g_li(8, 93);                # exit（ARM64）
    g_svc();
    g_li(0, 1);
    g_li(8, 60);                # 兜底 exit(1)（x86 宿主自举时）
    g_svc();
    return 0;
}
fn prepass_fns() -> i64 {
    let i: i64 = 0;
    while i < NT {
        if TOK[i] == 1 {
            if TV[i] == KW0 {
                if TOK[i + 1] == 1 {
                    let n: i64 = TV[i + 1];
                    if sym_find(n) < 0 {
                        GN[NSY] = n; GT[NSY] = 1; GA[NSY] = 0;
                        NSY = NSY + 1;
                    }
                }
            }
        }
        i = i + 1;
    }
    return 0;
}
fn main() -> i64 {
    detect_arch();
    kw_init();
    INPATH = argv(1);
    OUTPATH = argv(2);
    read_source();
    lex();
    prepass_fns();
    emit_start();
    parse_program();
    resolve_fixups();
    build_and_write();
    return 0;
}
