# lib/lzma.mo —— XZ / LZMA2 解压（纯算术，不调外部 xz）
#
# 为什么需要它：deb 的 data.tar.xz 是 dpkg 默认格式，compat 域要装 deb 就得自己会解。
# 范围：单个 LZMA2 filter、无 BCJ 预过滤、lc=3/lp=0/pb=2（xz 默认参数）。
# 不满足这三条时明确返回错误，不去猜 —— 解出来的字节错了比解不出来危险得多。
# CRC32 暂不校验（xz 的 check 字段跳过）；长度以 LZMA2 自身 end marker 为准。
#
# 【当前状态：未采用，技术债】
#   xz block header 布局与 LZMA2 chunk props 已核对正确，但 range decoder 从第 4 个 bit
#   起偏离（首个 literal 解出 0x70 而非 0x61），用标准算法模拟复现同样偏差，根因未定位。
#   生产路径改为调用 third_party/xz-embedded 的 C 版 xzdec（见 motoko-lts/third_party）。
#   留此文件作记录：数据层允许 C 后端，但纯 mo 解码器仍是目标。
import "io.mo";
import "str.mo";
import "fs.mo";

let LZ_MATCH: i64 = 0;        # 12*16
let LZ_REP: i64 = 192;        # 12
let LZ_G0: i64 = 204;
let LZ_G1: i64 = 216;
let LZ_G2: i64 = 228;
let LZ_RL0: i64 = 240;        # 12*16
let LZ_SLOT: i64 = 432;       # 4*64
let LZ_SPEC: i64 = 688;       # 115
let LZ_ALIGN: i64 = 803;      # 16
let LZ_LEN: i64 = 819;        # 2 + 128 + 128 + 256
let LZ_RLEN: i64 = 1333;
let LZ_LIT: i64 = 1848;       # 768*8

var LZP: [8000] i64 = 0;
var LZXZ: [16777216] byte = 0;
var LZOUT: [33554432] byte = 0;
var LZIN: i64 = 0;
var LZIP: i64 = 0;
var LZVP: i64 = 0;
var LZRANGE: i64 = 0;
var LZCODE: i64 = 0;
var LZOP: i64 = 0;
var LZSTATE: i64 = 0;
var LZR0: i64 = 0;
var LZR1: i64 = 0;
var LZR2: i64 = 0;
var LZR3: i64 = 0;

fn lz_init_probs() -> i64 {
    let i: i64 = 0;
    while i < 8000 {
        LZP[i] = 1024;
        i = i + 1;
    }
    return 0;
}

fn lz_norm() -> i64 {
    if LZRANGE < 16777216 {
        LZRANGE = LZRANGE << 8;
        LZCODE = ((LZCODE << 8) | load8(LZIN + LZIP)) & 4294967295;
        LZIP = LZIP + 1;
    }
    return 0;
}

fn lz_bit(at: i64) -> i64 {
    lz_norm();
    LZRANGE = LZRANGE >> 11;
    let p: i64 = LZP[at];
    let bound: i64 = LZRANGE * p;
    if LZCODE < bound {
        LZRANGE = bound;
        LZP[at] = p + ((2048 - p) >> 5);
        return 0;
    }
    LZCODE = LZCODE - bound;
    LZRANGE = LZRANGE - bound;
    LZP[at] = p - (p >> 5);
    return 1;
}

fn lz_direct(n: i64) -> i64 {
    let v: i64 = 0;
    let i: i64 = 0;
    while i < n {
        lz_norm();
        LZRANGE = LZRANGE >> 1;
        v = v << 1;
        if LZCODE >= LZRANGE {
            LZCODE = LZCODE - LZRANGE;
            v = v + 1;
        }
        i = i + 1;
    }
    return v;
}

fn lz_tree(base: i64, nbits: i64) -> i64 {
    let m: i64 = 1;
    let i: i64 = 0;
    while i < nbits {
        let b: i64 = lz_bit(base + m);
        m = (m << 1) | b;
        i = i + 1;
    }
    return m - (1 << nbits);
}

fn lz_rtree(base: i64, nbits: i64) -> i64 {
    let m: i64 = 1;
    let r: i64 = 0;
    let i: i64 = 0;
    while i < nbits {
        let b: i64 = lz_bit(base + m);
        m = (m << 1) | b;
        r = r | (b << i);
        i = i + 1;
    }
    return r;
}

fn lz_lit(state: i64) -> i64 {
    let prev: i64 = 0;
    if LZOP > 0 { prev = load8(&LZOUT + LZOP - 1); }
    let base: i64 = LZ_LIT + 768 * (prev >> 5);
    let sym: i64 = 1;
    let i: i64 = 0;
    let done: i64 = 0;
    if state >= 7 && LZR0 + 1 <= LZOP {
        let mb: i64 = load8(&LZOUT + LZOP - LZR0 - 1);
        while i < 8 && done == 0 {
            let mbit: i64 = (mb >> 7) & 1;
            mb = (mb << 1) & 255;
            let b: i64 = lz_bit(base + ((1 + mbit) << 8) + sym);
            sym = (sym << 1) | b;
            if mbit != b { done = 1; }
            i = i + 1;
        }
    }
    while i < 8 {
        let b2: i64 = lz_bit(base + sym);
        sym = (sym << 1) | b2;
        i = i + 1;
    }
    return sym & 255;
}

fn lz_len(base: i64, posState: i64) -> i64 {
    if lz_bit(base) == 0 { return lz_tree(base + 2 + posState * 8, 3); }
    if lz_bit(base + 1) == 0 { return 8 + lz_tree(base + 130 + posState * 8, 3); }
    return 16 + lz_tree(base + 258, 8);
}

fn lz_dist(len: i64) -> i64 {
    let ls: i64 = len - 2;
    if ls > 3 { ls = 3; }
    let slot: i64 = lz_tree(LZ_SLOT + ls * 64, 6);
    if slot < 4 { return slot; }
    let nd: i64 = (slot >> 1) - 1;
    let d: i64 = (2 | (slot & 1)) << nd;
    if slot < 14 {
        return d + lz_rtree(LZ_SPEC + d - slot - 1, nd);
    }
    let dd: i64 = lz_direct(nd - 4) << 4;
    return d + dd + lz_rtree(LZ_ALIGN, 4);
}

fn lz_block(usize: i64) -> i64 {
    let target: i64 = LZOP + usize;
    let bad: i64 = 0;
    while LZOP < target && bad == 0 {
        let ps: i64 = LZOP & 3;
        if lz_bit(LZ_MATCH + LZSTATE * 16 + ps) == 0 {
            store8(&LZOUT + LZOP, lz_lit(LZSTATE));
            LZOP = LZOP + 1;
            if LZSTATE < 4 { LZSTATE = 0; }
            else { if LZSTATE < 10 { LZSTATE = LZSTATE - 3; } else { LZSTATE = LZSTATE - 6; } }
        } else {
            let len: i64 = 0;
            if lz_bit(LZ_REP + LZSTATE) == 1 {
                if lz_bit(LZ_G0 + LZSTATE) == 0 {
                    if lz_bit(LZ_RL0 + LZSTATE * 16 + ps) == 0 {
                        len = 1;
                        if LZSTATE < 7 { LZSTATE = 9; } else { LZSTATE = 11; }
                    } else {
                        len = lz_len(LZ_RLEN, ps) + 2;
                        if LZSTATE < 7 { LZSTATE = 8; } else { LZSTATE = 11; }
                    }
                } else {
                    let d: i64 = 0;
                    if lz_bit(LZ_G1 + LZSTATE) == 0 { d = LZR1; }
                    else {
                        if lz_bit(LZ_G2 + LZSTATE) == 0 { d = LZR2; }
                        else { d = LZR3; LZR3 = LZR2; }
                        LZR2 = LZR1;
                    }
                    LZR1 = LZR0;
                    LZR0 = d;
                    len = lz_len(LZ_RLEN, ps) + 2;
                    if LZSTATE < 7 { LZSTATE = 8; } else { LZSTATE = 11; }
                }
            } else {
                LZR3 = LZR2; LZR2 = LZR1; LZR1 = LZR0;
                len = lz_len(LZ_LEN, ps) + 2;
                if LZSTATE < 7 { LZSTATE = 7; } else { LZSTATE = 10; }
                LZR0 = lz_dist(len);
            }
            let i: i64 = 0;
            let ok: i64 = 1;
            if LZR0 + 1 > LZOP { ok = 0; }
            while ok == 1 && i < len {
                if LZOP >= 33554432 { return 0 - 5; }
                store8(&LZOUT + LZOP, load8(&LZOUT + LZOP - LZR0 - 1));
                LZOP = LZOP + 1;
                i = i + 1;
            }
            if ok == 0 { bad = 1; }
        }
    }
    if bad == 1 { return 0 - 6; }
    return usize;
}

fn lz_varint() -> i64 {
    let v: i64 = 0;
    let sh: i64 = 0;
    let done: i64 = 0;
    while done == 0 {
        let c: i64 = load8(LZIN + LZVP);
        LZVP = LZVP + 1;
        v = v | ((c & 127) << sh);
        sh = sh + 7;
        if (c & 128) == 0 { done = 1; }
    }
    return v;
}

fn xz_unpack(src: i64, dst: i64) -> i64 {
    let fd: i64 = fopen(src, 0, 0);
    if fd < 0 { return 0 - 1; }
    let n: i64 = fread(fd, &LZXZ, 16777215);
    fclose(fd);
    if n < 24 { return 0 - 2; }
    if load8(&LZXZ) != 253 { return 0 - 3; }
    if load8(&LZXZ + 1) != 55 { return 0 - 3; }
    if load8(&LZXZ + 2) != 122 { return 0 - 3; }
    if load8(&LZXZ + 3) != 88 { return 0 - 3; }
    if load8(&LZXZ + 4) != 90 { return 0 - 3; }
    LZIN = &LZXZ;
    let bp: i64 = 12;
    let hsz: i64 = (load8(LZIN + bp) + 1) * 4;
    let fl: i64 = load8(LZIN + bp + 1);
    if (fl & 3) != 0 { return 0 - 4; }          # 只支持单 filter
    LZVP = bp + 2;
    if (fl & 64) != 0 { lz_varint(); }
    if (fl & 128) != 0 { lz_varint(); }
    let fid: i64 = lz_varint();
    if fid != 33 { return 0 - 4; }               # 0x21 = LZMA2
    let psz: i64 = lz_varint();
    # 开头这一个是 filter 的"字典大小编码"，不是 lc/lp/pb，跳过即可。
    # 真正的 lc/lp/pb 在 LZMA2 chunk 里（reset 时那个 props 字节）。
    lz_init_probs();
    LZOP = 0;
    LZSTATE = 0; LZR0 = 0; LZR1 = 0; LZR2 = 0; LZR3 = 0;
    # 实测（xz -lvv 对账）：data 紧跟在 Block Header 之后，header 自身已含 CRC32，
    # 即起点 = 12 + (size_byte+1)*4。原来多加 4 会让 range coder 从错位字节起跳。
    LZIP = bp + hsz;
    let done: i64 = 0;
    let rc: i64 = 0;
    while done == 0 && rc == 0 {
        if LZIP >= n { done = 1; } else {
            let c: i64 = load8(LZIN + LZIP);
            LZIP = LZIP + 1;
            if c == 0 { done = 1; }
            else {
                if c == 1 || c == 2 {
                    let us: i64 = (((load8(LZIN + LZIP) << 8) | load8(LZIN + LZIP + 1)) + 1);
                    LZIP = LZIP + 2;
                    let i: i64 = 0;
                    let stop: i64 = 0;
                    while i < us && stop == 0 {
                        if LZOP >= 33554432 { stop = 1; rc = 0 - 5; }
                        else {
                            store8(&LZOUT + LZOP, load8(LZIN + LZIP));
                            LZOP = LZOP + 1;
                            LZIP = LZIP + 1;
                            i = i + 1;
                        }
                    }
                } else {
                    let reset: i64 = (c >> 5) & 3;
                    let us: i64 = ((c & 31) << 16) + ((load8(LZIN + LZIP) << 8) | load8(LZIN + LZIP + 1)) + 1;
                    LZIP = LZIP + 2;
                    let cs: i64 = ((load8(LZIN + LZIP) << 8) | load8(LZIN + LZIP + 1)) + 1;
                    LZIP = LZIP + 2;
                    if reset >= 2 {
                        let props: i64 = load8(LZIN + LZIP);
                        LZIP = LZIP + 1;
                        if props != 93 { rc = 0 - 7; }
                    }
                    if reset >= 1 && rc == 0 {
                        LZSTATE = 0; LZR0 = 0; LZR1 = 0; LZR2 = 0; LZR3 = 0;
                        LZRANGE = 4294967295;
                        LZCODE = 0;
                        let k: i64 = 0;
                        while k < 5 { LZCODE = ((LZCODE << 8) | load8(LZIN + LZIP)) & 4294967295; LZIP = LZIP + 1; k = k + 1; }
                        let before: i64 = LZIP;
                        let r: i64 = lz_block(us);
                        if r < 0 { rc = r; }
                        LZIP = before + cs;
                    }
                }
            }
        }
    }
    if rc < 0 { return rc; }
    let out: i64 = fopen(dst, 577, 420);
    if out < 0 { return 0 - 8; }
    if LZOP > 0 { fwrite(out, &LZOUT, LZOP); }
    fclose(out);
    return LZOP;
}
