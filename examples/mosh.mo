# mosh.mo —— 用墨语言写的 shell
#
#   ./bin/moc examples/mosh.mo /tmp/mosh.elf && /tmp/mosh.elf
#
# 支持：外部命令、管道 a|b、重定向 > >>、内建 cd/pwd/echo/help/exit/env/which、
#       $? 上一条退出码、引号与转义、* 与 ? 通配符。
#
# 它证明墨语言能写"系统软件"而不只是"应用程序"：
# 全部能力来自 fork/execve/wait/pipe/dup2 五个系统调用，没有 libc。
import "sh.mo";
import "io.mo";
import "str.mo";
import "dir.mo";

var LAST: i64 = 0;
var LINE: [1024] byte = 0;
var TOKS: [64] i64 = 0;
var OUT: [262144] byte = 0;

# 打印上一条命令的退出码
fn show_status() -> i64 {
    print("exit=");
    print_i64(LAST);
    print_nl();
    return 0;
}

# 内建命令：返回 1 表示已处理，0 表示交给外部程序
fn builtin(n: i64) -> i64 {
    let a0: i64 = TOKS[0];
    if streq(a0, "exit") == 1 {
        if n > 1 { print("bye\n"); }
        sh_exit(0);
        return 1;
    }
    if streq(a0, "help") == 1 {
        print("mosh -- a shell written in the Mo language\n");
        print("  builtins: help exit cd pwd echo env which status\n");
        print("  syntax  : cmd args | cmd > file >> file\n");
        print("  glob    : * and ? are expanded\n");
        return 1;
    }
    if streq(a0, "cd") == 1 {
        if n > 1 {
            if sh_chdir(TOKS[1]) < 0 { print("cd: failed\n"); LAST = 1; return 1; }
        } else {
            sh_chdir("/");
        }
        LAST = 0;
        return 1;
    }
    if streq(a0, "pwd") == 1 {
        let c: i64 = sh_getcwd();
        print(c);
        print_nl();
        LAST = 0;
        return 1;
    }
    if streq(a0, "echo") == 1 {
        let i: i64 = 1;
        while i < n {
            print(TOKS[i]);
            if i + 1 < n { print(" "); }
            i = i + 1;
        }
        print_nl();
        LAST = 0;
        return 1;
    }
    if streq(a0, "env") == 1 {
        let i: i64 = 0;
        while i < SH_NENV {
            print(SH_ENV[i]);
            print_nl();
            i = i + 1;
        }
        LAST = 0;
        return 1;
    }
    if streq(a0, "which") == 1 {
        if n > 1 {
            let w: i64 = sh_which(TOKS[1]);
            if w == 0 { print("not found: "); print(TOKS[1]); print_nl(); LAST = 1; }
            else { print(w); print_nl(); LAST = 0; }
        }
        return 1;
    }
    if streq(a0, "status") == 1 { show_status(); return 1; }
    return 0;
}

# 按 * / ? 展开**最后一个**参数（够演示 glob 的实际用法）
fn try_glob(n: i64) -> i64 {
    let pat: i64 = TOKS[n - 1];
    if n < 1 { return n; }
    let has: i64 = 0;
    let i: i64 = 0;
    while load8(pat + i) != 0 {
        if load8(pat + i) == 42 { has = 1; }
        if load8(pat + i) == 63 { has = 1; }
        i = i + 1;
    }
    if has == 0 { return n; }
    # dir.mo 是迭代式 API：dir_open → dir_next(name, ty) → dir_close，
    # 状态在库内部，没有句柄概念。
    let r0: i64 = dir_open(".");
    if r0 < 0 { return n; }
    let nm: [256] byte = 0;
    let tyv: [1] i64 = 0;
    let cnt: i64 = 0;
    while dir_next(&nm, &tyv) == 1 {
        if fnmatch(pat, &nm) == 1 {
            if cnt == 0 { store64(&TOKS + (n - 1) * 8, str_dup(&nm)); }
            else {
                if n < 63 {
                    store64(&TOKS + n * 8, str_dup(&nm));
                    n = n + 1;
                }
            }
            cnt = cnt + 1;
        }
    }
    dir_close();
    if cnt == 0 { print("no match: "); print(pat); print_nl(); }
    return n;
}

# 执行一段命令（分号切分后的一段）：原主循环处理体


# ===== shell 语言核心：变量 / 参数展开 / if for while 复合语句 =====
var VN: [2048] byte = 0;    # 32 槽 x 64B 变量名
var VV: [8192] byte = 0;    # 32 槽 x 256B 变量值
var SEG: [128] i64 = 0;
var FW: [32] i64 = 0;
var GI1: i64 = 0;
var GI2: i64 = 0;
var GI3: i64 = 0;     # 复合语句切段
var CMDBUF: [16384] byte = 0;
var CBUF: [4096] byte = 0;
var CTMP: [4096] byte = 0;

fn isname(c: i64) -> i64 {
    if (c >= 65) && (c <= 90) { return 1; }
    if (c >= 97) && (c <= 122) { return 1; }
    if (c >= 48) && (c <= 57) { return 1; }
    if c == 95 { return 1; }
    return 0;
}

fn vset(name: i64, val: i64) -> i64 {
    let k: i64 = 0;
    while k < 32 {
        let nm: i64 = &VN + k * 64;
        if streq(nm, name) == 1 {
            let v2: i64 = &VV + k * 256;
            let j2: i64 = 0;
            while load8(val + j2) != 0 { store8(v2 + j2, load8(val + j2)); j2 = j2 + 1; }
            store8(v2 + j2, 0);
            return 0;
        }
        if load8(nm) == 0 {
            let i2: i64 = 0;
            while load8(name + i2) != 0 { store8(nm + i2, load8(name + i2)); i2 = i2 + 1; }
            store8(nm + i2, 0);
            let v2: i64 = &VV + k * 256;
            let j2: i64 = 0;
            while load8(val + j2) != 0 { store8(v2 + j2, load8(val + j2)); j2 = j2 + 1; }
            store8(v2 + j2, 0);
            return 0;
        }
        k = k + 1;
    }
    return 0 - 1;
}

fn vget(name: i64) -> i64 {
    let k: i64 = 0;
    while k < 32 {
        if streq(&VN + k * 64, name) == 1 { return &VV + k * 256; }
        k = k + 1;
    }
    return 0;
}

fn num2s(v: i64, dst: i64) -> i64 {
    if v == 0 { store8(dst, 48); store8(dst + 1, 0); return 1; }
    let neg: i64 = 0;
    if v < 0 { neg = 1; v = 0 - v; }
    let d: [24] byte = 0;
    let n: i64 = 0;
    while v > 0 {
        store8(&d + n, 48 + (v % 10));
        n = n + 1;
        v = v / 10;
    }
    let j: i64 = 0;
    if neg == 1 { store8(dst, 45); j = 1; }
    let q: i64 = 0;
    while q < n { store8(dst + j + q, load8(&d + (n - 1 - q))); q = q + 1; }
    store8(dst + j + n, 0);
    return j + n;
}

fn expand_tok(t: i64) -> i64 {
    let o: i64 = &CTMP;
    let i: i64 = 0;
    let j: i64 = 0;
    while load8(t + i) != 0 {
        let c: i64 = load8(t + i);
        if c == 36 {
            i = i + 1;
            let c2: i64 = load8(t + i);
            if c2 == 63 {
                j = j + num2s(LAST, o + j);
                i = i + 1;
            } else {
                if c2 == 123 { i = i + 1; }   # ${VAR}
                let ni: i64 = 0;
                while isname(load8(t + i)) == 1 {
                    store8(&CBUF + ni, load8(t + i));
                    ni = ni + 1;
                    i = i + 1;
                }
                store8(&CBUF + ni, 0);
                if load8(t + i) == 125 { i = i + 1; }   # }
                let vp: i64 = vget(&CBUF);
                if vp != 0 {
                    let q: i64 = 0;
                    while load8(vp + q) != 0 { store8(o + j, load8(vp + q)); j = j + 1; q = q + 1; }
                }
            }
        } else {
            store8(o + j, c);
            j = j + 1;
            i = i + 1;
        }
    }
    store8(o + j, 0);
    return str_dup(o);
}

fn first_is(buf: i64, w: i64) -> i64 {
    let i: i64 = 0;
    while load8(buf + i) == 32 { i = i + 1; }
    let j: i64 = 0;
    while 1 == 1 {
        let wc: i64 = load8(w + j);
        if wc == 0 {
            let nc: i64 = load8(buf + i + j);
            if (nc == 0) || (nc == 32) || (nc == 10) { return 1; }
            return 0;
        }
        if load8(buf + i + j) != wc { return 0; }
        j = j + 1;
    }
    return 0;
}

fn word_at(buf: i64, i: i64, w: i64) -> i64 {
    let j: i64 = 0;
    while 1 == 1 {
        let wc: i64 = load8(w + j);
        if wc == 0 {
            let nc: i64 = load8(buf + i + j);
            if (nc == 0) || (nc == 32) || (nc == 59) || (nc == 10) { return 1; }
            return 0;
        }
        if load8(buf + i + j) != wc { return 0; }
        j = j + 1;
    }
    return 0;
}

fn find_seg(a: i64, b: i64, w: i64) -> i64 {
    let k: i64 = a;
    while k < b {
        if streq(SEG[k], w) == 1 { return k; }
        k = k + 1;
    }
    return 0 - 1;
}
fn has_word(buf: i64, w: i64) -> i64 {
    let inq: i64 = 0;
    let i: i64 = 0;
    let prev: i64 = 32;
    while 1 == 1 {
        let ch: i64 = load8(buf + i);
        if ch == 34 { if inq == 0 { inq = 1; } else { inq = 0; } }
        if ch == 39 { if inq == 0 { inq = 2; } else { inq = 0; } }
        if inq == 0 {
            if (prev == 32) || (prev == 59) || (prev == 10) || (prev == 0) {
                if word_at(buf, i, w) == 1 { return 1; }
            }
        }
        if ch == 0 { break; }
        prev = ch;
        i = i + 1;
    }
    return 0;
}

fn skipsp(p: i64) -> i64 {
    while load8(p) == 32 { p = p + 1; }
    return p;
}

# 把 buf 按 ; 换行切段（引号感知），段首关键词 then/else/fi/do/done 独立成段
fn seg_split(buf: i64) -> i64 {
    let n: i64 = 0;
    let inq: i64 = 0;
    let seg: i64 = skipsp(buf);
    SEG[0] = seg;
    let i: i64 = 0;
    while 1 == 1 {
        let ch: i64 = load8(buf + i);
        if ch == 34 { if inq == 0 { inq = 1; } else { inq = 0; } }
        if ch == 39 { if inq == 0 { inq = 2; } else { inq = 0; } }
        if inq == 0 {
            # 关键词独立成段（仅段首）
            if (buf + i) == seg {
                let kl: i64 = 0 - 1;
                if word_at(buf, i, "then") == 1 { kl = 4; }
                if word_at(buf, i, "else") == 1 { kl = 4; }
                if word_at(buf, i, "done") == 1 { kl = 4; }
                if word_at(buf, i, "do") == 1 { kl = 2; }
                if word_at(buf, i, "fi") == 1 { kl = 2; }
                if kl > 0 {
                    store8(buf + i + kl, 0);
                    n = n + 1;
                    if n < 128 { SEG[n] = skipsp(buf + i + kl + 1); }
                    seg = skipsp(buf + i + kl + 1);
                    i = i + kl;
                }
            }
        }
        if (inq == 0) && ((ch == 59) || (ch == 10)) {
            store8(buf + i, 0);
            n = n + 1;
            if n < 128 { SEG[n] = skipsp(buf + i + 1); }
            seg = SEG[n];
        }
        if ch == 0 { break; }
        i = i + 1;
    }
    return n;
}

fn run_segs(a: i64, b: i64) -> i64 {
    let k: i64 = a;
    while k < b {
        if load8(SEG[k]) != 0 { run_andor(SEG[k]); }
        k = k + 1;
    }
    return LAST;
}

fn read_line(dst: i64) -> i64 {
    let i: i64 = 0;
    while 1 == 1 {
        let one: [1] byte = 0;
        let r: i64 = syscall(0, 0, &one, 1, 0, 0, 0);
        if r <= 0 { return 0 - 1; }
        let c: i64 = load8(&one);
        if c == 10 { break; }
        if i < 16000 { store8(dst + i, c); i = i + 1; }
    }
    store8(dst + i, 0);
    return i;
}

fn exec_compound(buf: i64) -> i64 {
    let w0: i64 = &CBUF + 3000;
    let i: i64 = 0;
    while load8(buf + i) == 32 { i = i + 1; }
    let j: i64 = 0;
    while (load8(buf + i) != 0) && (load8(buf + i) != 32) {
        store8(w0 + j, load8(buf + i));
        j = j + 1;
        i = i + 1;
    }
    store8(w0 + j, 0);
    # 多行：if -> fi / for while -> done
    if (streq(w0, "fi") == 1) || (streq(w0, "done") == 1) { return 0; }   # 已是完整块
    # 终止行：if -> "fi"；for/while -> "done"
    if streq(w0, "if") == 1 {
        store8(w0 + 0, 102);
        store8(w0 + 1, 105);
        store8(w0 + 2, 0);
    } else {
        store8(w0 + 0, 100);
        store8(w0 + 1, 111);
        store8(w0 + 2, 110);
        store8(w0 + 3, 101);
        store8(w0 + 4, 0);
    }
    # 累积到终止行；若首行已内联闭合则不读
    let pos: i64 = 0;
    while load8(buf + pos) != 0 { store8(&CMDBUF + pos, load8(buf + pos)); pos = pos + 1; }
    store8(&CMDBUF + pos, 10);
    pos = pos + 1;
    GI3 = 0;
    if has_word(&CMDBUF, w0) == 1 { GI3 = 1; }
    while GI3 == 0 {
        let ln: i64 = &CTMP + 2048;
        let r: i64 = read_line(ln);
        if r < 0 { break; }
        let k: i64 = 0;
        while load8(ln + k) == 32 { k = k + 1; }
        let fin: i64 = streq(ln + k, w0);
        # 追加
        let q: i64 = 0;
        while load8(ln + q) != 0 { store8(&CMDBUF + pos, load8(ln + q)); pos = pos + 1; q = q + 1; }
        store8(&CMDBUF + pos, 10);
        pos = pos + 1;
        store8(&CMDBUF + pos, 0);
        if fin == 1 { break; }
    }
    store8(&CMDBUF + pos, 0);
    # 切段 + 分发
    let ns: i64 = seg_split(&CMDBUF);
    # 剥掉首段行首关键词（if/for/while），条件段从 SEG[0] 开始
    let p0: i64 = SEG[0];
    let sw: i64 = 0;
    if first_is(p0, "if") == 1 { sw = 2; }
    if first_is(p0, "for") == 1 { sw = 3; }
    if first_is(p0, "while") == 1 { sw = 5; }
    if sw > 0 { SEG[0] = skipsp(p0 + sw); }
    if first_is(&CMDBUF, "if") == 1 {
        GI1 = find_seg(0, ns, "then");
        GI2 = find_seg(0, ns, "else");
        GI3 = find_seg(0, ns, "fi");
        if (GI1 > 0) && (GI3 > GI1) {
            run_segs(0, GI1);
            if LAST == 0 {
                GI3 = GI3;
                if GI2 > GI1 { GI3 = GI2; }
                run_segs(GI1 + 1, GI3);
            } else {
                if GI2 > GI1 { run_segs(GI2 + 1, GI3); }
            }
        }
        return LAST;
    }
    if first_is(&CMDBUF, "for") == 1 {
        GI1 = find_seg(0, ns, "do");
        GI2 = find_seg(0, ns, "done");
        if (GI1 > 0) && (GI2 > GI1) {
            let nw: i64 = sh_split(SEG[0], &TOKS);
            # 快照：body 执行会复用 TOKS
            let fwi: i64 = 0;
            while fwi < nw { store64(&FW + fwi * 8, load64(&TOKS + fwi * 8)); fwi = fwi + 1; }
            let w: i64 = 2;
            while w < nw {
                vset(FW[0], FW[w]);
                run_segs(GI1 + 1, GI2);
                w = w + 1;
            }
        }
        return LAST;
    }
    if first_is(&CMDBUF, "while") == 1 {
        GI1 = find_seg(0, ns, "do");
        GI2 = find_seg(0, ns, "done");
        if (GI1 > 0) && (GI2 > GI1) {
            let guard: i64 = 0;
            while guard < 100000 {
                run_segs(0, GI1);
                if LAST != 0 { break; }
                run_segs(GI1 + 1, GI2);
                guard = guard + 1;
            }
        }
        return LAST;
    }
    return 0;
}

# && / || 连接（引号感知，短路语义）：在 ; 切段后、run_line 前做操作符级切分
var AO_P: [64] i64 = 0;
var AO_O: [64] i64 = 0;   # 0=&& 1=||
fn run_andor(seg: i64) -> i64 {
    let np: i64 = 0;
    let op: i64 = 0;
    let inq: i64 = 0;
    let p: i64 = seg;
    let i: i64 = 0;
    AO_P[0] = seg;
    while 1 == 1 {
        let c: i64 = load8(p + i);
        if c == 34 { if inq == 0 { inq = 1; } else { inq = 0; } }
        if c == 39 { if inq == 0 { inq = 2; } else { inq = 0; } }
        if (inq == 0) && (c == 38) && (load8(p + i + 1) == 38) {
            store8(p + i, 0);
            store8(p + i + 1, 0);
            np = np + 1;
            if np < 64 { AO_P[np] = p + i + 2; AO_O[np] = 0; }
            i = i + 1;
        } else {
            if (inq == 0) && (c == 124) && (load8(p + i + 1) == 124) {
                store8(p + i, 0);
                store8(p + i + 1, 0);
                np = np + 1;
                if np < 64 { AO_P[np] = p + i + 2; AO_O[np] = 1; }
                i = i + 1;
            }
        }
        if c == 0 { break; }
        i = i + 1;
    }
    # 执行：&& 需上一步成功；|| 需上一步失败；否则短路
    let k: i64 = 0;
    while k <= np {
        if k > 0 {
            if AO_O[k] == 0 {
                if LAST != 0 { k = k + 1; while k <= np { if AO_O[k] == 1 { break; } k = k + 1; } continue; }
            } else {
                if LAST == 0 { k = k + 1; while k <= np { if AO_O[k] == 1 { break; } k = k + 1; } continue; }
            }
        }
        if load8(AO_P[k]) != 0 { run_line(AO_P[k]); }
        k = k + 1;
    }
    return LAST;
}

fn run_line(seg: i64) -> i64 {
    let n: i64 = sh_split(seg, &TOKS);
    if n == 0 { return 0; }
    let i: i64 = 0;
    # 赋值：NAME=value（无外部命令时）
    let t0: i64 = TOKS[0];
    if t0 != 0 {
        let ei: i64 = 0;
        let has_eq: i64 = 0;
        while load8(t0 + ei) != 0 {
            if load8(t0 + ei) == 61 { has_eq = 1; break; }
            if isname(load8(t0 + ei)) == 0 { break; }
            ei = ei + 1;
        }
        if (has_eq == 1) && (ei > 0) {
            store8(&CBUF + 2048 + ei, 0);
            let q: i64 = 0;
            while q < ei { store8(&CBUF + 2048 + q, load8(t0 + q)); q = q + 1; }
            vset(&CBUF + 2048, expand_tok(t0 + ei + 1));
            if n == 1 { LAST = 0; return 0; }
            let m: i64 = 0;
            while m < n - 1 { store64(&TOKS + m * 8, load64(&TOKS + (m + 1) * 8)); m = m + 1; }
            n = n - 1;
        }
    }
    # 参数展开：$VAR ${VAR} $?
    i = 0;
    while i < n {
        let tp: i64 = TOKS[i];
        if tp != 0 {
            let q: i64 = 0;
            let dollar: i64 = 0;
            while load8(tp + q) != 0 {
                if load8(tp + q) == 36 { dollar = 1; break; }
                q = q + 1;
            }
            if dollar == 1 { store64(&TOKS + i * 8, expand_tok(tp)); }
        }
        i = i + 1;
    }

        # 管道：只看一层 a | b
        let p: i64 = 0 - 1;
        i = 0;
        while i < n {
            if streq(TOKS[i], "|") == 1 { p = i; }
            i = i + 1;
        }
        if p > 0 {
            store64(&TOKS + p * 8, 0);
            let b: i64 = &TOKS;
            let a2: i64 = &TOKS + (p + 1) * 8;
            LAST = sh_pipe_exec(b, a2);
            print(SH_OUT);
            return 0;
        }

        # 重定向：> 与 >>
        let red: i64 = 0 - 1;
        let app: i64 = 0;
        i = 0;
        while i < n {
            if streq(TOKS[i], ">") == 1 { red = i; app = 0; }
            if streq(TOKS[i], ">>") == 1 { red = i; app = 1; }
            i = i + 1;
        }
        if red >= 0 {
            let path: i64 = TOKS[red + 1];
            store64(&TOKS + red * 8, 0);
            LAST = sh_redirect_out(&TOKS, path, app);
            return 0;
        }

        if builtin(n) == 1 { return 0; }

        n = try_glob(n);
        LAST = sh_run(&TOKS);
        if LAST == 127 { print("mosh: command not found\n"); }
        else { if LAST == 126 { print("mosh: cannot exec\n"); } }
    return 0;
}

fn main() -> i64 {
    # 必须先 heap_init()：str_dup / dir_list 走的都是 mem.mo 的 bump 分配器，
    # 而 hp 初值是 0 —— 不初始化就 alloc 会返回地址 0，一写就段错误。
    # 这类"忘了初始化"的错误在墨语言里没有运行时提示，只能靠记住。
    heap_init();
    SH_OUT = &OUT;
    sh_setenv("PATH=/usr/local/bin:/usr/bin:/bin");
    sh_setenv("HOME=/root");
    sh_setenv("SHELL=mosh");

    print("mosh -- Mo shell. 'help' for commands, 'exit' to quit.\n");

    while 1 {
        print("mo$ ");
        # 读一行
        let i: i64 = 0;
        while 1 {
            let one: [1] byte = 0;
            let r: i64 = syscall(0, 0, &one, 1, 0, 0, 0);
            if r <= 0 {
                print("\n");
                sh_exit(0);
            }
            let c: i64 = load8(&one);
            if c == 10 { break; }
            if i < 1020 {
                store8(&LINE + i, c);
                i = i + 1;
            }
        }
        store8(&LINE + i, 0);

        # 复合语句（if/for/while）优先；否则 ; 切段逐段执行
        if (first_is(&LINE, "if") == 1) || (first_is(&LINE, "for") == 1) || (first_is(&LINE, "while") == 1) {
            exec_compound(&LINE);
        } else {
            let seg: i64 = &LINE;
            let si: i64 = 0;
            let inq: i64 = 0;
            while 1 == 1 {
                let ch: i64 = load8(&LINE + si);
                if ch == 34 { if inq == 0 { inq = 1; } else { inq = 0; } }
                if ch == 39 { if inq == 0 { inq = 2; } else { inq = 0; } }
                if (ch == 59) && (inq == 0) {
                    store8(&LINE + si, 0);
                    if load8(seg) != 0 { run_andor(seg); }
                    seg = &LINE + si + 1;
                }
                if ch == 0 {
                    if load8(seg) != 0 { run_andor(seg); }
                    break;
                }
                si = si + 1;
            }
        }
    }
    return 0;
}
