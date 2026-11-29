# xz / LZMA2 解码器（纯 Mo，无外部依赖）
# 用途：mpkg 解 .deb 的 data.tar.xz（Ubuntu/Debian 生态标准压缩）
# 用法：xz_file(in_path, out_path) -> i64   0=成功，非0=失败
# 支持：单流 xz（多流拼接不支持，如实标注）、LZMA2 全部块类型（含未压缩块、
#   任意 reset 组合）、check 字段按长度跳过（块 check 校验未压缩数据，
#   流式写出无法回读全文，不验——如实标注）
# 限制：dict 按堆分配（上限 512MB）；流式输入输出不经大缓冲
import "fs.mo";
import "mem.mo";

# ---------- 错误消息 ----------
fn scpy2(d: i64, s: i64) -> i64 {
    let i: i64 = 0;
    while load8(s + i) != 0 { store8(d + i, load8(s + i)); i = i + 1; }
    store8(d + i, 0);
    return 0;
}
var M_OPEN: [32] byte = 0;
var M_HDR: [32] byte = 0;
var M_MAGIC: [32] byte = 0;
var M_HCRC: [32] byte = 0;
var M_BHDR: [32] byte = 0;
var M_FILT: [32] byte = 0;
var M_OUT: [32] byte = 0;
var M_RC: [32] byte = 0;
var M_HEAP: [32] byte = 0;
var M_CTRL: [32] byte = 0;
var M_UNC: [32] byte = 0;
var M_DIST: [32] byte = 0;
var M_LCPP: [32] byte = 0;
var M_TRUN: [32] byte = 0;
var NL_B: [2] byte = 0;
var XZ_MSGS_DONE: i64 = 0;
fn xz_msgs() -> i64 {
    scpy2(&M_OPEN, "xz: cannot open input");
    scpy2(&M_HDR, "xz: short header");
    scpy2(&M_MAGIC, "xz: bad magic");
    scpy2(&M_HCRC, "xz: crc32 mismatch");
    scpy2(&M_BHDR, "xz: block header error");
    scpy2(&M_FILT, "xz: unsupported filter");
    scpy2(&M_OUT, "xz: cannot open output");
    scpy2(&M_RC, "rc: init error");
    scpy2(&M_HEAP, "xz: heap alloc failed");
    scpy2(&M_CTRL, "lzma2: eof in control");
    scpy2(&M_UNC, "lzma2: eof in chunk");
    scpy2(&M_DIST, "lzma2: distance beyond window");
    scpy2(&M_LCPP, "lzma2: lc+lp > 4");
    scpy2(&M_TRUN, "xz: truncated");
    store8(&NL_B, 10);
    store8(&NL_B + 1, 0);
    return 0;
}
fn ezs(s: i64) -> i64 { let n: i64 = 0; while load8(s + n) != 0 { n = n + 1; } syscall(1, 1, s, n); return 0; }
fn xz_err(m: i64) -> i64 {
    ezs(m);
    ezs(&NL_B);
    return 6;
}

# ---------- CRC32 ----------
var CRC32T: [256] i64;
var CRC32_INIT: i64 = 0;
fn crc32_mktab() -> i64 {
    let i: i64 = 0;
    while i < 256 {
        let c: i64 = i;
        let k: i64 = 0;
        while k < 8 {
            if (c & 1) == 1 { c = 3988292384 ^ (c >> 1); } else { c = c >> 1; }
            k = k + 1;
        }
        CRC32T[i] = c;
        i = i + 1;
    }
    CRC32_INIT = 1;
    return 0;
}
fn crc32_buf(p: i64, n: i64) -> i64 {
    if CRC32_INIT == 0 { crc32_mktab(); }
    let c: i64 = 4294967295;
    let i: i64 = 0;
    while i < n {
        c = CRC32T[(c ^ load8(p + i)) & 255] ^ (c >> 8);
        i = i + 1;
    }
    return (4294967295 ^ c) & 4294967295;
}

# ---------- 小工具 ----------
fn rd16z(p: i64) -> i64 { return load8(p) | (load8(p + 1) << 8); }
fn rd32z(p: i64) -> i64 { return load8(p) | (load8(p + 1) << 8) | (load8(p + 2) << 16) | (load8(p + 3) << 24); }
fn wr16z(p: i64, v: i64) -> i64 { store8(p, v & 255); store8(p + 1, (v >> 8) & 255); return 0; }

# ---------- 输入流（前向只读） ----------
var IN_FD: i64 = 0;
var IN_BUF: [65536] byte;
var IN_LEN: i64 = 0;
var IN_POS: i64 = 0;
var IN_TOTAL: i64 = 0;
fn in_open(path: i64) -> i64 {
    IN_FD = fopen(path, 0, 0);
    if IN_FD < 0 { return -1; }
    IN_LEN = 0;
    IN_POS = 0;
    return 0;
}
fn in_close() -> i64 { fclose(IN_FD); return 0; }
fn in_byte() -> i64 {
    if IN_POS >= IN_LEN {
        IN_LEN = fread(IN_FD, IN_BUF, 65536);
        IN_POS = 0;
        if IN_LEN <= 0 { return -1; }
    }
    let v: i64 = load8(&IN_BUF + IN_POS);
    IN_POS = IN_POS + 1;
    IN_TOTAL = IN_TOTAL + 1;
    return v;
}
fn in_byte_n(b: i64, cnt: i64) -> i64 {
    let i: i64 = 0;
    while i < cnt {
        let v: i64 = in_byte();
        if v < 0 { return -1; }
        store8(b + i, v);
        i = i + 1;
    }
    return 0;
}

# ---------- Range Coder + 概率区 ----------
var RC_CODE: i64 = 0;
var RC_RANGE: i64 = 0;
var PROBS: i64 = 0;
var PROB_N: i64 = 16384;
var O_MATCH: i64 = 0;
var O_REP: i64 = 0;
var O_REPG0: i64 = 0;
var O_REPG1: i64 = 0;
var O_REPG2: i64 = 0;
var O_R0LONG: i64 = 0;
var O_LIT: i64 = 0;
var O_LENC: i64 = 0;
var O_MLEN: i64 = 0;
var O_PSLOT: i64 = 0;
var O_SPSPEC: i64 = 0;
var O_ALIGNP: i64 = 0;
var LC_N: i64 = 0;
var LP_N: i64 = 0;
var PB_N: i64 = 0;
var LM_ST: i64 = 0;
var LM_R0: i64 = 0;
var LM_R1: i64 = 0;
var LM_R2: i64 = 0;
var LM_R3: i64 = 0;
fn rc_reset() -> i64 {
    let b0: i64 = in_byte();
    if b0 != 0 { return xz_err(&M_RC); }
    RC_CODE = 0;
    let i: i64 = 0;
    while i < 4 {
        let v: i64 = in_byte();
        if v < 0 { return xz_err(&M_RC); }
        RC_CODE = (RC_CODE << 8) | v;
        i = i + 1;
    }
    RC_RANGE = 4294967295;
    return 0;
}
fn probs_init(lc: i64, lp: i64, pb: i64) -> i64 {
    O_LIT = 0;                   # literal 0x300<<(lc+lp)  (xz 真实布局: literal 最前)
    O_MATCH = O_LIT + (768 << (lc + lp));   # is_match 192
    O_REP = O_MATCH + 192;       # is_rep 12
    O_REPG0 = O_REP + 12;        # is_rep0 12
    O_REPG1 = O_REPG0 + 12;      # is_rep1 12
    O_REPG2 = O_REPG1 + 12;      # is_rep2 12
    O_R0LONG = O_REPG2 + 12;     # is_rep0_long 192
    O_LENC = O_R0LONG + 192;     # match_len_decoder
    O_MLEN = O_LENC + 514;
    O_PSLOT = O_MLEN + 514;      # dist_slot 4 len-states x 64 = 256
    O_SPSPEC = O_PSLOT + 256;    # PosDecoders = 115
    O_ALIGNP = O_SPSPEC + 115;
    let need: i64 = O_ALIGNP + 16;
    if need > PROB_N { return xz_err(&M_HEAP); }
    if PROBS == 0 {
        PROBS = alloc(PROB_N * 2);
        if PROBS == 0 { return xz_err(&M_HEAP); }
    }
    let i: i64 = 0;
    while i < PROB_N { wr16z(PROBS + i * 2, 1024); i = i + 1; }
    LC_N = lc;
    LP_N = lp;
    PB_N = pb;
    LM_ST = 0;
    LM_R0 = 0; LM_R1 = 0; LM_R2 = 0; LM_R3 = 0;
    return 0;
}
fn rc_bit(pi: i64) -> i64 {
    let pr: i64 = PROBS + pi * 2;
    let bound: i64 = (RC_RANGE >> 11) * rd16z(pr);
    let r: i64 = 0;
    if RC_CODE < bound {
        RC_RANGE = bound;
        wr16z(pr, rd16z(pr) + ((2048 - rd16z(pr)) >> 5));
    } else {
        RC_RANGE = RC_RANGE - bound;
        RC_CODE = RC_CODE - bound;
        wr16z(pr, rd16z(pr) - (rd16z(pr) >> 5));
        r = 1;
    }
    if RC_RANGE < 16777216 {
        RC_RANGE = RC_RANGE << 8;
        let v: i64 = in_byte();
        if v < 0 { return 0 - 2; }
        RC_CODE = (RC_CODE << 8) | v;
    }
    return r;
}
fn tree_fixed(base: i64, bits: i64) -> i64 {
    let m: i64 = 1;
    let i: i64 = 0;
    while i < bits {
        let b: i64 = rc_bit(base + m);
        if b == 0 - 2 { return 0 - 2; }
        m = (m << 1) | b;
        i = i + 1;
    }
    return m - (1 << bits);
}
fn tree_rev_fixed(base: i64, bits: i64) -> i64 {
    let m: i64 = 1;
    let r: i64 = 0;
    let i: i64 = 0;
    while i < bits {
        let b: i64 = rc_bit(base + m);
        if b == 0 - 2 { return 0 - 2; }
        m = (m << 1) | b;
        r = r | (b << i);
        i = i + 1;
    }
    return r;
}
fn rc_direct(n: i64) -> i64 {
    let r: i64 = 0;
    while n > 0 {
        RC_RANGE = RC_RANGE >> 1;
        RC_CODE = RC_CODE - RC_RANGE;
        let t: i64 = 0;
        if RC_CODE < 0 {
            RC_CODE = RC_CODE + RC_RANGE;
        } else {
            t = 1;
        }
        r = (r << 1) | t;
        if RC_RANGE < 16777216 {
            RC_RANGE = RC_RANGE << 8;
            let v: i64 = in_byte();
            if v < 0 { return 0 - 2; }
            RC_CODE = (RC_CODE << 8) | v;
        }
        n = n - 1;
    }
    return r;
}

# ---------- 输出 ----------
var DICT: i64 = 0;
var DICT_SZ: i64 = 0;
var DICT_POS: i64 = 0;
var OUT_FD: i64 = 0;
var OB: [65536] byte;
var OB_N: i64 = 0;
fn out_flush() -> i64 {
    if OB_N > 0 { fwrite(OUT_FD, OB, OB_N); OB_N = 0; }
    return 0;
}
fn put_byte(v: i64) -> i64 {
    store8(&OB + OB_N, v & 255);
    OB_N = OB_N + 1;
    if OB_N == 65536 { out_flush(); }
    store8(DICT + (DICT_POS % DICT_SZ), v & 255);
    DICT_POS = DICT_POS + 1;
    return 0;
}
fn copy_from(dist1: i64, n: i64) -> i64 {
    let k: i64 = 0;
    while k < n {
        if dist1 > DICT_POS { return xz_err(&M_DIST); }
        let b: i64 = load8(DICT + ((DICT_POS - dist1) % DICT_SZ));
        put_byte(b);
        k = k + 1;
    }
    return 0;
}

# ---------- len / dist 解码 ----------
# len coder：choice@0 choice2@1 low[2+ps*8] mid[130+ps*8] high[258]
fn len_decode(base: i64, posst: i64) -> i64 {
    let c: i64 = rc_bit(base);
    if c == 0 - 2 { return 0 - 2; }
    if c == 0 { return tree_fixed(base + 2 + (posst << 3), 3) + 2; }
    let c2: i64 = rc_bit(base + 1);
    if c2 == 0 - 2 { return 0 - 2; }
    if c2 == 0 { return tree_fixed(base + 130 + (posst << 3), 3) + 10; }
    let h: i64 = tree_fixed(base + 258, 8);
    if h == 0 - 2 { return 0 - 2; }
    return h + 18;
}
# dist：slot 树按 len state（ln<6 ? ln-2 : 3）分 4 组
fn dist_decode(ln: i64) -> i64 {   # 返回 dist-1
    let dst: i64 = 3;
    if ln < 6 { dst = ln - 2; }
    let pslot: i64 = tree_fixed(O_PSLOT + (dst << 6), 6);
    if pslot == 0 - 2 { return 0 - 2; }
    if pslot < 4 { return pslot; }
    let nd: i64 = (pslot >> 1) - 1;
    if pslot < 14 {
        let pos: i64 = (2 | (pslot & 1)) << nd;
        let tail: i64 = tree_rev_fixed(O_SPSPEC + (pos - pslot - 1), nd);
        if tail == 0 - 2 { return 0 - 2; }
        return pos + tail;
    }
    # >=14：xz rc_direct 约定（累进含 +1 位），然后 4 位 align
    let val: i64 = 2 + (pslot & 1);
    let n: i64 = nd - 4;
    while n > 0 {
        val = (val << 1) + 1;
        RC_RANGE = RC_RANGE >> 1;
        RC_CODE = RC_CODE - RC_RANGE;
        if RC_CODE < 0 {
            RC_CODE = RC_CODE + RC_RANGE;
            val = val - 1;
        }
        if RC_RANGE < 16777216 {
            RC_RANGE = RC_RANGE << 8;
            let v: i64 = in_byte();
            if v < 0 { return 0 - 2; }
            RC_CODE = (RC_CODE << 8) | v;
        }
        n = n - 1;
    }
    val = val << 4;
    let lo: i64 = tree_rev_fixed(O_ALIGNP, 4);
    if lo == 0 - 2 { return 0 - 2; }
    return val + lo;
}

# ---------- 字面量解码 ----------
# matchb: -1=普通字面量（prev 字节高位引导）；>=0=匹配字面量（rep0 字节引导）
fn decode_lit(lbase: i64, matchb: i64) -> i64 {
    let sym: i64 = 1;
    if matchb < 0 {
        while sym < 256 {
            let b: i64 = rc_bit(lbase + sym);
            if b == 0 - 2 { return 0 - 2; }
            sym = (sym << 1) | b;
        }
        return sym & 255;
    }
    while sym < 256 {
        let mb: i64 = (matchb >> 7) & 1;
        matchb = (matchb << 1) & 255;
        let b2: i64 = rc_bit(lbase + ((1 + mb) << 8) + sym);
        if b2 == 0 - 2 { return 0 - 2; }
        sym = (sym << 1) | b2;
        if b2 != mb {
            while sym < 256 {
                let b3: i64 = rc_bit(lbase + sym);
                if b3 == 0 - 2 { return 0 - 2; }
                sym = (sym << 1) | b3;
            }
            break;
        }
    }
    return sym & 255;
}

# ---------- LZMA 块解码 ----------
fn lzma_chunk(sz: i64) -> i64 {
    let n: i64 = 0;
    let prev: i64 = 0;
    while n < sz {
        let posst: i64 = n & ((1 << PB_N) - 1);
        let im: i64 = rc_bit(O_MATCH + (LM_ST << 4) + posst);
        if im == 0 - 2 { return 0 - 2; }
        if im == 0 {
            let lmask: i64 = (256 << LP_N) - (256 >> LC_N);
            let litst: i64 = (((DICT_POS << 8) + prev) & lmask) << LC_N;
            let lbase: i64 = O_LIT + (litst * 3);
            let mb: i64 = 0 - 1;
            if LM_ST >= 7 {
                if LM_R0 + 1 <= DICT_POS {
                    mb = load8(DICT + ((DICT_POS - (LM_R0 + 1)) % DICT_SZ));
                }
            }
            let sym: i64 = decode_lit(lbase, mb);
            if sym == 0 - 2 { return 0 - 2; }
            put_byte(sym);
            n = n + 1;
            prev = sym;
            if LM_ST < 4 { LM_ST = 0; } else { if LM_ST < 10 { LM_ST = LM_ST - 3; } else { LM_ST = LM_ST - 6; } }
        } else {
            let ir: i64 = rc_bit(O_REP + LM_ST);
            if ir == 0 - 2 { return 0 - 2; }
            if ir == 0 {
                # 新距离（xz: rc_if_0(is_rep) -> bit 0 = simple match）
                let ln: i64 = len_decode(O_LENC, posst);
                if ln == 0 - 2 { return 0 - 2; }
                let d: i64 = dist_decode(ln);
                if d == 0 - 2 { return 0 - 2; }
                LM_R3 = LM_R2;
                LM_R2 = LM_R1;
                LM_R1 = LM_R0;
                LM_R0 = d;
                if LM_ST < 7 { LM_ST = 7; } else { LM_ST = 10; }
                if copy_from(LM_R0 + 1, ln) != 0 { return 6; }
                n = n + ln;
                prev = load8(DICT + ((DICT_POS - 1) % DICT_SZ));
            } else {
                let g0: i64 = rc_bit(O_REPG0 + LM_ST);
                if g0 == 0 - 2 { return 0 - 2; }
                if g0 == 0 {
                    let z: i64 = rc_bit(O_R0LONG + (LM_ST << 4) + posst);
                    if z == 0 - 2 { return 0 - 2; }
                    if z == 0 {
                        if LM_ST < 7 { LM_ST = 9; } else { LM_ST = 11; }
                        if copy_from(LM_R0 + 1, 1) != 0 { return 6; }
                        n = n + 1;
                        prev = load8(DICT + ((DICT_POS - 1) % DICT_SZ));
                        continue;
                    }
                    let ln2: i64 = len_decode(O_MLEN, posst);
                    if ln2 == 0 - 2 { return 0 - 2; }
                    if LM_ST < 7 { LM_ST = 8; } else { LM_ST = 11; }
                    if copy_from(LM_R0 + 1, ln2) != 0 { return 6; }
                    n = n + ln2;
                    prev = load8(DICT + ((DICT_POS - 1) % DICT_SZ));
                } else {
                    let g1: i64 = rc_bit(O_REPG1 + LM_ST);
                    if g1 == 0 - 2 { return 0 - 2; }
                    if g1 == 0 {
                        let t: i64 = LM_R1;
                        LM_R1 = LM_R0;
                        LM_R0 = t;
                    } else {
                        let g2: i64 = rc_bit(O_REPG2 + LM_ST);
                        if g2 == 0 - 2 { return 0 - 2; }
                        if g2 == 0 {
                            let t2: i64 = LM_R2;
                            LM_R2 = LM_R1;
                            LM_R1 = LM_R0;
                            LM_R0 = t2;
                        } else {
                            let t3: i64 = LM_R3;
                            LM_R3 = LM_R2;
                            LM_R2 = LM_R1;
                            LM_R1 = LM_R0;
                            LM_R0 = t3;
                        }
                    }
                    let ln3: i64 = len_decode(O_MLEN, posst);
                    if ln3 == 0 - 2 { return 0 - 2; }
                    if LM_ST < 7 { LM_ST = 8; } else { LM_ST = 11; }
                    if copy_from(LM_R0 + 1, ln3) != 0 { return 6; }
                    n = n + ln3;
                    prev = load8(DICT + ((DICT_POS - 1) % DICT_SZ));
                }
            }
        }
    }
    return 0;
}

# ---------- LZMA2 流 ----------
fn lzma2_stream(outfd: i64, dictsz: i64) -> i64 {
    OUT_FD = outfd;
    OB_N = 0;
    if DICT_SZ != dictsz {
        DICT = alloc(dictsz);
        if DICT == 0 { return xz_err(&M_HEAP); }
        DICT_SZ = dictsz;
    }
    DICT_POS = 0;
    let rc_pending: i64 = 1;
    while 1 == 1 {
        let c: i64 = in_byte();
        if c < 0 { return xz_err(&M_CTRL); }
        if c == 0 { break; }
        if (c & 128) != 0 {
            let u2a: i64 = in_byte();
            let u2b: i64 = in_byte();
            let u2: i64 = ((c & 31) << 16) + (u2a << 8) + u2b + 1;
            let p2a: i64 = in_byte();
            let p2b: i64 = in_byte();   # packed size（按 control 0 结束，不校验）
            let rst: i64 = (c >> 5) & 3;
            if rst >= 2 {
                let props: i64 = in_byte();
                let lc: i64 = props % 9;
                let rest: i64 = props / 9;
                let lp: i64 = rest % 5;
                let pb: i64 = rest / 5;
                if lc + lp > 4 { return xz_err(&M_LCPP); }
                if probs_init(lc, lp, pb) != 0 { return 6; }
            }
            if rst == 3 { DICT_POS = 0; }
            if rst >= 1 {
                LM_ST = 0;
                LM_R0 = 0; LM_R1 = 0; LM_R2 = 0; LM_R3 = 0;
            }
            if (rc_pending == 1) && (rst == 0) {
                LM_ST = 0;
                LM_R0 = 0; LM_R1 = 0; LM_R2 = 0; LM_R3 = 0;
            }
            if rc_pending == 1 {
                if rc_reset() != 0 { return 6; }
                rc_pending = 0;
            }
            if lzma_chunk(u2) != 0 { return 6; }
        } else {
            # 未压缩块：size = (b1<<8)+b2+1；control 0x01 额外重置字典
            if c == 1 { DICT_POS = 0; }
            let u3a: i64 = in_byte();
            let u3b: i64 = in_byte();
            let u3: i64 = (u3a << 8) + u3b + 1;
            let k: i64 = 0;
            while k < u3 {
                let v: i64 = in_byte();
                if v < 0 { return xz_err(&M_UNC); }
                put_byte(v);
                k = k + 1;
            }
            rc_pending = 1;
            LM_ST = 0;
            LM_R0 = 0; LM_R1 = 0; LM_R2 = 0; LM_R3 = 0;
        }
    }
    out_flush();
    return 0;
}

# ---------- xz 容器 ----------
fn xz_varint(b: i64, o: i64) -> i64 {
    let v: i64 = 0;
    let sh: i64 = 0;
    let p: i64 = o;
    while 1 == 1 {
        let c: i64 = load8(b + p);
        p = p + 1;
        v = v | ((c & 127) << sh);
        if (c & 128) == 0 { break; }
        sh = sh + 7;
        if sh > 56 { return 0 - 1; }
    }
    return (v << 32) | p;
}

fn xz_file(inpath: i64, outpath: i64) -> i64 {
    xz_msgs();
    if in_open(inpath) != 0 { return xz_err(&M_OPEN); }
    if heap_ready() == 0 { heap_init(); }
    let hdr: [16] byte;
    if in_byte_n(&hdr, 12) != 0 { return xz_err(&M_HDR); }
    if (load8(&hdr) != 253) || (load8(&hdr + 1) != 55) || (load8(&hdr + 2) != 122) || (load8(&hdr + 3) != 88) || (load8(&hdr + 4) != 90) || (load8(&hdr + 5) != 0) {
        return xz_err(&M_MAGIC);
    }
    let check_t: i64 = load8(&hdr + 7);
    if crc32_buf(&hdr + 6, 2) != rd32z(&hdr + 8) { return xz_err(&M_HCRC); }
    let blk: [512] byte;
    while 1 == 1 {
        let hs: i64 = in_byte();
        if hs < 0 { return xz_err(&M_TRUN); }
        if hs == 0 { break; }
        let hsz: i64 = (hs + 1) * 4;
        IN_TOTAL = 0;
        store8(&blk, hs);
        if in_byte_n(&blk + 1, hsz - 1) != 0 { return xz_err(&M_BHDR); }
        if crc32_buf(&blk, hsz - 4) != rd32z(&blk + hsz - 4) { return xz_err(&M_HCRC); }
        let flags: i64 = load8(&blk + 1);
        let nfil: i64 = (flags & 3) + 1;
        let p: i64 = 2;
        if (flags & 64) != 0 {
            let r: i64 = xz_varint(&blk, p);
            if r < 0 { return xz_err(&M_BHDR); }
            p = r & 4294967295;
        }
        if (flags & 128) != 0 {
            let r2: i64 = xz_varint(&blk, p);
            if r2 < 0 { return xz_err(&M_BHDR); }
            p = r2 & 4294967295;
        }
        let dictsz: i64 = 0;
        let fi: i64 = 0;
        while fi < nfil {
            let r3: i64 = xz_varint(&blk, p);
            if r3 < 0 { return xz_err(&M_BHDR); }
            let fid: i64 = r3 >> 32;
            p = r3 & 4294967295;
            let r4: i64 = xz_varint(&blk, p);
            if r4 < 0 { return xz_err(&M_BHDR); }
            let psz: i64 = r4 >> 32;
            p = p + psz;
            if fid != 33 { return xz_err(&M_FILT); }
            let pb2: i64 = load8(&blk + p);
            let dv: i64 = pb2 & 63;
            if dv >= 40 { dictsz = 536870912; } else {
                dictsz = (2 | (dv & 1)) << (dv / 2 + 11);
            }
            fi = fi + 1;
        }
        let outfd: i64 = fopen(outpath, 577, 420);
        if outfd < 0 { return xz_err(&M_OUT); }
        if lzma2_stream(outfd, dictsz) != 0 { fclose(outfd); return 6; }
        fclose(outfd);
        let consumed: i64 = IN_TOTAL + 1;
        let pad: i64 = (4 - (consumed & 3)) & 3;
        while pad > 0 {
            if in_byte() != 0 { return xz_err(&M_BHDR); }
            pad = pad - 1;
        }
        let n2: i64 = 0;
        if check_t == 1 { n2 = 4; } else {
            if check_t == 4 { n2 = 8; } else {
                if check_t == 10 { n2 = 32; }
            }
        }
        while n2 > 0 {
            if in_byte() < 0 { return xz_err(&M_TRUN); }
            n2 = n2 - 1;
        }
    }
    in_close();
    return 0;
}
