# mosh.mo —— 用墨语言写的 shell
#
#   ./bin/moc examples/mosh.mo /tmp/mosh.elf && /tmp/mosh.elf
#
# 支持：外部命令、管道 a|b、重定向 > >>、内建 cd/pwd/echo/help/exit/env/which、
#       test/[、printf、$? 上一条退出码、引号与转义、* 与 ? 通配符，
#       以及 if/then/elif/else/fi、while/until/do/done、for/in/do/done。
# 支持：case/esac。不支持：函数定义、$( )、$(( ))、{ } 块、子 shell。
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
# 函数表：名字指针指向源缓冲（段文本稳定）
var FNN: i64 = 0;
var FNP: [64] i64 = 0;
var FNL: [64] i64 = 0;
var FNS: [64] i64 = 0;
var FNE: [64] i64 = 0;
var ARGC: i64 = 0;
var ARGV: [16] i64 = 0;
# 位置参数的稳定副本：ARGV 原来直接存 TOKS 指针，而 TOKS 指向每次 run_simple
# 都会重写的 XB 展开缓冲 —— 函数体里下一条命令一跑，"$@" 就指到上一条命令的
# 展开结果上（实测报 `command not found: Mr-enter n=1`）。按调用深度分槽拷文本。
var AVS: [18432] byte = 0;
var RETFLAG: i64 = 0;
var RETV: i64 = 0;
var FCD: i64 = 0;
var FSV: [80] i64 = 0;
var FB: [512] byte = 0;
# 函数调用时外层正在执行的那一行就躺在 WB 里，函数体又会复用 WB —
# 不备份的话外层 `f; g` 的第二段指针就会指到函数体残留文本
var WSV: [16384] byte = 0;
var GSP: [128] i64 = 0;
var GSK: [128] i64 = 0;
var GSN: [8] i64 = 0;
# 命令替换 $( ) 的缓冲
var CSB: [8192] byte = 0;
var CSC: [4096] byte = 0;
var RDB: [4096] byte = 0;
# ${var...} 参数展开缓冲
var PAB: [1024] byte = 0;
var PBV: [1024] byte = 0;
var PBT: [1024] byte = 0;
var PBS: [1024] byte = 0;
var PBQ: [1024] byte = 0;
# trap：EXIT 陷阱命令（信号陷阱只记录不安装 handler）
var TRAPEX: [1024] byte = 0;
var TRAPHAS: i64 = 0;
# break/continue 计数器：每穿过一层循环减一
var BRKL: i64 = 0;
var CNTL: i64 = 0;
var OUT: [262144] byte = 0;

# 打印上一条命令的退出码
fn show_status() -> i64 {
    print("exit=");
    print_i64(LAST);
    print_nl();
    return 0;
}

# 内建命令：返回 1 表示已处理，0 表示交给外部程序
var PLB: [1024] byte = 0;
var PDB: [1536] byte = 0;

# 内建名（`command -v` 用）
fn is_builtin_nm(nm: i64) -> i64 {
    let names: [24] i64 = 0;
    let lst: [1024] byte = 0;
    let k: i64 = 0;
    while k < 24 {
        store64(&names + k * 8, 0 - 1);
        k = k + 1;
    }
    # 直接逐个比较，避免数组初始化的复杂度
    if streq(nm, "echo") == 1 { return 1; }
    if streq(nm, "printf") == 1 { return 1; }
    if streq(nm, "test") == 1 { return 1; }
    if streq(nm, "[") == 1 { return 1; }
    if streq(nm, "export") == 1 { return 1; }
    if streq(nm, "set") == 1 { return 1; }
    if streq(nm, "unset") == 1 { return 1; }
    if streq(nm, "shift") == 1 { return 1; }
    if streq(nm, "trap") == 1 { return 1; }
    if streq(nm, "exit") == 1 { return 1; }
    if streq(nm, "cd") == 1 { return 1; }
    if streq(nm, "pwd") == 1 { return 1; }
    if streq(nm, "read") == 1 { return 1; }
    if streq(nm, "alias") == 1 { return 1; }
    if streq(nm, "command") == 1 { return 1; }
    if streq(nm, "true") == 1 { return 1; }
    if streq(nm, "false") == 1 { return 1; }
    if streq(nm, "local") == 1 { return 1; }
    return 0;
}

# PATH 查找：命中可执行返回 1 并写 dst
fn path_lookup(nm: i64, dst: i64) -> i64 {
    let n: i64 = strlen(nm);
    if n == 0 { return 0; }
    let slash: i64 = 0;
    let q: i64 = 0;
    while q < n {
        if load8(nm + q) == 47 { slash = 1; }
        q = q + 1;
    }
    if slash == 1 {
        let fd0: i64 = syscall(2, nm, 0, 0, 0, 0, 0);
        if fd0 >= 0 {
            syscall(3, fd0, 0, 0, 0, 0, 0);
            strcpy(dst, nm);
            return 1;
        }
        return 0;
    }
    let got: i64 = 0;
    let ei: i64 = 0;
    while SH_ENV[ei] != 0 && got == 0 {
        let ep: i64 = SH_ENV[ei];
        if load8(ep) == 80 && load8(ep + 1) == 65 && load8(ep + 2) == 84 && load8(ep + 3) == 72 && load8(ep + 4) == 61 {
            strcpy(&PLB, ep + 5);
            got = 1;
        }
        ei = ei + 1;
    }
    if got == 0 {
        strcpy(&PLB, "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin");
    }
    let i: i64 = 0;
    let hit: i64 = 0;
    while hit == 0 {
        let seg: i64 = 0;
        while load8(&PLB + i) != 0 && load8(&PLB + i) != 58 && seg < 1400 {
            store8(&PDB + seg, load8(&PLB + i));
            seg = seg + 1;
            i = i + 1;
        }
        if seg > 0 {
            store8(&PDB + seg, 47);
            seg = seg + 1;
            let k: i64 = 0;
            while load8(nm + k) != 0 && seg < 1500 {
                store8(&PDB + seg, load8(nm + k));
                seg = seg + 1;
                k = k + 1;
            }
            store8(&PDB + seg, 0);
            let fd: i64 = syscall(2, &PDB, 0, 0, 0, 0, 0);
            if fd >= 0 {
                syscall(3, fd, 0, 0, 0, 0, 0);
                strcpy(dst, &PDB);
                hit = 1;
            }
        }
        if hit == 0 {
            if load8(&PLB + i) == 0 { return 0; }
            i = i + 1;
        }
    }
    return 1;
}

fn builtin(n: i64) -> i64 {
    let a0: i64 = TOKS[0];
    if streq(a0, "command") == 1 {
        if n > 1 {
            if streq(TOKS[1], "-v") == 1 || streq(TOKS[1], "-V") == 1 {
                if n > 2 {
                    let cnm: i64 = TOKS[2];
                    if is_builtin_nm(cnm) == 1 { print(cnm); print_nl(); LAST = 0; return 1; }
                    if path_lookup(cnm, &PDB) == 1 { print(&PDB); print_nl(); LAST = 0; return 1; }
                    LAST = 1;
                    return 1;
                }
                LAST = 0;
                return 1;
            }
            # command NAME ...：跳过函数查找，直接当外部命令/内建执行
            let kc: i64 = 0;
            while kc + 1 < n {
                store64(&TOKS + kc * 8, load64(&TOKS + (kc + 1) * 8));
                kc = kc + 1;
            }
            store64(&TOKS + (n - 1) * 8, 0);
            n = n - 1;
            if n > 0 {
                if is_builtin_nm(TOKS[0]) == 1 {
                    if builtin(n) == 1 { return 1; }
                }
                LAST = sh_run(&TOKS);
                if LAST == 127 { print("msh: command not found\n"); }
                return 1;
            }
        }
        LAST = 0;
        return 1;
    }
    if streq(a0, "trap") == 1 {
        if n < 2 {
            if TRAPHAS == 1 { print(&TRAPEX); print_nl(); }
            LAST = 0;
            return 1;
        }
        let act: i64 = TOKS[1];
        if streq(act, "-p") == 1 {
            if TRAPHAS == 1 { print("trap -- '"); print(&TRAPEX); print("' EXIT"); print_nl(); }
            LAST = 0;
            return 1;
        }
        let sig: i64 = TOKS[n - 1];
        if streq(sig, "EXIT") == 1 || streq(sig, "0") == 1 {
            if streq(act, "-") == 1 { TRAPHAS = 0; }
            else { strcpy(&TRAPEX, act); TRAPHAS = 1; }
        }
        LAST = 0;
        return 1;
    }
    if streq(a0, "exit") == 1 {
        # 退出前先跑 EXIT 陷阱
        if TRAPHAS == 1 {
            TRAPHAS = 0;
            let tr: i64 = &TRAPEX;
            run_script(tr);
        }
        if n > 1 { sh_exit(atoi(TOKS[1])); }
        sh_exit(LAST);
        return 1;
    }
    if streq(a0, "export") == 1 {
        if n > 1 {
            if streq(TOKS[1], "-p") == 1 { dump_env(); LAST = 0; return 1; }
            let i2: i64 = 1;
            while i2 < n { sh_setenv(TOKS[i2]); i2 = i2 + 1; }
        }
        LAST = 0;
        return 1;
    }
    if streq(a0, "declare") == 1 {
        if n > 1 {
            if streq(TOKS[1], "-f") == 1 { LAST = 0; return 1; }
            if streq(TOKS[1], "-x") == 1 && n > 2 { sh_setenv(TOKS[2]); LAST = 0; return 1; }
        }
        LAST = 0;
        return 1;
    }
    if streq(a0, "true") == 1 { LAST = 0; return 1; }
    if streq(a0, "false") == 1 { LAST = 1; return 1; }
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
        let cw: i64 = sh_getcwd();
        if cw != 0 {
            str_cat2(&PB, "PWD=", cw);
            sh_setenv(&PB);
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
    if streq(a0, "test") == 1 { LAST = sh_test(1, n); return 1; }
    if streq(a0, "[") == 1 {
        let e: i64 = n;
        if n > 1 && streq(TOKS[n - 1], "]") == 1 { e = n - 1; }
        if e == n { print("[: missing ]\n"); LAST = 2; return 1; }
        LAST = sh_test(1, e);
        return 1;
    }
    if streq(a0, "printf") == 1 { LAST = sh_printf(1, n); return 1; }
    return 0;
}

# 按 * / ? 展开**最后一个**参数（够演示 glob 的实际用法）
var GB: [64] i64 = 0;     # 展开后的参数指针
var GMISS: i64 = 0;

# 展开一个带 * / ? 的模式，结果追加到 GB[cnt...]；返回新的计数
fn glob_one(pat: i64, cnt0: i64) -> i64 {
    let has: i64 = 0;
    let i: i64 = 0;
    while load8(pat + i) != 0 {
        if load8(pat + i) == 42 { has = 1; }
        if load8(pat + i) == 63 { has = 1; }
        i = i + 1;
    }
    if has == 0 { return cnt0; }
    let sl: i64 = 0 - 1;
    let i2: i64 = 0;
    while load8(pat + i2) != 0 {
        if load8(pat + i2) == 47 { sl = i2; }
        i2 = i2 + 1;
    }
    let dp: [512] byte = 0;
    let pre: [512] byte = 0;
    let haspre: i64 = 0;
    let pn: i64 = pat;
    if sl >= 0 {
        memcpy(&dp, pat, sl);
        store8(&dp + sl, 0);
        if sl == 0 {
            store8(&dp, 46);
            store8(&dp + 1, 0);
        } else {
            memcpy(&pre, pat, sl + 1);
            store8(&pre + sl + 1, 0);
            haspre = 1;
        }
        pn = pat + sl + 1;
    } else {
        store8(&dp, 46);
        store8(&dp + 1, 0);
    }
    if dir_open(&dp) < 0 { return cnt0; }
    let nm: [256] byte = 0;
    let hit: [512] byte = 0;
    let cnt: i64 = cnt0;
    while dir_next(&nm, 0) == 1 {
        if fnmatch(pn, &nm) == 1 {
            if haspre == 1 {
                let pl: i64 = strlen(&pre);
                memcpy(&hit, &pre, pl);
                let nl: i64 = strlen(&nm);
                memcpy(&hit + pl, &nm, nl);
                store8(&hit + pl + nl, 0);
            } else {
                memcpy(&hit, &nm, strlen(&nm) + 1);
            }
            if cnt < 63 {
                store64(&GB + cnt * 8, str_dup(&hit));
                cnt = cnt + 1;
            }
        }
    }
    dir_close();
    return cnt;
}

# 把 GB[from..to) 按字节序排 —— bash 的 glob 是排序过的，
# 不排序的话 readdir 的顺序会让同一脚本在 msh 下输出不同结果。
fn gb_sort(from: i64, to: i64) -> i64 {
    let i: i64 = from;
    while i < to {
        let j: i64 = from;
        while j + 1 < to {
            let a: i64 = GB[j];
            let b: i64 = GB[j + 1];
            let k: i64 = 0;
            let sw: i64 = 0;
            let stop: i64 = 0;
            while stop == 0 {
                let ca: i64 = load8(a + k);
                let cb: i64 = load8(b + k);
                if ca == 0 && cb == 0 { stop = 1; }
                else if ca == 0 { sw = 1; stop = 1; }
                else if cb == 0 { stop = 1; }
                else if ca > cb { sw = 1; stop = 1; }
                else if ca < cb { stop = 1; }
                k = k + 1;
            }
            if sw == 1 {
                store64(&GB + j * 8, b);
                store64(&GB + j * 8 + 8, a);
            }
            j = j + 1;
        }
        i = i + 1;
    }
    return 0;
}

fn try_glob(n: i64) -> i64 {
    let i: i64 = 0;
    let c: i64 = 0;
    while i < n {
        let pat: i64 = TOKS[i];
        let c2: i64 = glob_one(pat, c);
        if c2 == c {
            # 没匹配到：按 POSIX 默认原样保留（bash 的默认行为）
            if c < 63 {
                store64(&GB + c * 8, pat);
                c = c + 1;
            }
        } else {
            gb_sort(c, c2);
            c = c2;
        }
        i = i + 1;
    }
    i = 0;
    while i < c {
        store64(&TOKS + i * 8, load64(&GB + i * 8));
        i = i + 1;
    }
    return c;
}


# isatty：ioctl(TCGETS) 成功即终端
fn sh_isatty(fd: i64) -> i64 {
    let t: [64] byte = 0;
    let r: i64 = syscall(16, fd, 21505, &t, 0, 0, 0, 0);
    if r == 0 { return 1; }
    return 0;
}

# 执行一行（管道 / 重定向 / 内建 / 外部命令）。返回退出码。
# ---------------------------------------------------------------- 列表语法
# 支持 `;`（顺序）、`&&`（前一条成功才继续）、`||`（前一条失败才继续）。
# 扫描要跳过引号内与反斜杠转义的字符，否则 echo "a;b" 会被切开。
var SEGP: [16] i64 = 0;
var SEGK: [16] i64 = 0;
var SEGN: i64 = 0;
var SEGAN: i64 = 0;
var AV8: [8] i64 = 0;

fn sh_segments(line: i64) -> i64 {
    SEGN = 0;
    store64(&SEGP, line);
    store64(&SEGK, 0);
    SEGN = 1;
    let i: i64 = 0;
    let sq: i64 = 0;
    let dq: i64 = 0;
    let bs: i64 = 0;
    let pd: i64 = 0;
    while load8(line + i) != 0 {
        let c: i64 = load8(line + i);
        if bs == 1 { bs = 0; }
        else if c == 92 { bs = 1; }
        else if c == 39 {
            if dq == 0 { if sq == 1 { sq = 0; } else { sq = 1; } }
        }
        else if c == 34 {
            if sq == 0 { if dq == 1 { dq = 0; } else { dq = 1; } }
        }
        else if sq == 0 && dq == 0 {
            # `$( ... )` 内部是独立小脚本，里面的 ; && || 不能在本层切开
            if c == 36 && load8(line + i + 1) == 40 { pd = pd + 1; }
            else if c == 41 && pd > 0 { pd = pd - 1; }
            else if pd > 0 { }
            else if c == 59 {
                store8(line + i, 0);
                if SEGN < 15 {
                    store64(&SEGP + SEGN * 8, line + i + 1);
                    store64(&SEGK + SEGN * 8, 1);
                    SEGN = SEGN + 1;
                }
            }
            else if c == 38 && load8(line + i + 1) == 38 {
                store8(line + i, 0);
                if SEGN < 15 {
                    store64(&SEGP + SEGN * 8, line + i + 2);
                    store64(&SEGK + SEGN * 8, 2);
                    SEGN = SEGN + 1;
                }
                i = i + 1;
            }
            else if c == 124 && load8(line + i + 1) == 124 {
                store8(line + i, 0);
                if SEGN < 15 {
                    store64(&SEGP + SEGN * 8, line + i + 2);
                    store64(&SEGK + SEGN * 8, 3);
                    SEGN = SEGN + 1;
                }
                i = i + 1;
            }
        }
        i = i + 1;
    }
    return SEGN;
}

fn run_line(line: i64) -> i64 {
    let ns: i64 = sh_segments(line);
    let k: i64 = 0;
    while k < ns {
        SEGAN = 0;
        if SEGK[k] == 2 { if LAST != 0 { SEGAN = 1; } }
        if SEGK[k] == 3 { if LAST == 0 { SEGAN = 1; } }
        if SEGAN == 0 {
            let t: i64 = trim(SEGP[k]);
            if load8(t) != 0 { run_simple(t); }
        }
        k = k + 1;
    }
    return LAST;
}

# ---------------------------------------------------------------- 首启
fn exists_f(p: i64) -> i64 {
    let fd: i64 = syscall(2, p, 0, 0, 0, 0);
    if fd < 0 { return 0; }
    syscall(3, fd, 0, 0, 0, 0, 0);
    return 1;
}

fn touch_f(p: i64) -> i64 {
    let fd: i64 = syscall(2, p, 577, 420, 0, 0);
    if fd >= 0 { syscall(3, fd, 0, 0, 0, 0, 0); }
    return 0;
}

# 跑一条 motoko 子命令（fork 出去，不替换 shell 自己）
fn run_motoko(a1: i64, a2: i64) -> i64 {
    let pid: i64 = sh_fork();
    if pid == 0 {
        store64(&AV8, "/usr/bin/motoko");
        store64(&AV8 + 8, a1);
        store64(&AV8 + 16, a2);
        store64(&AV8 + 24, 0);
        sh_execve("/usr/bin/motoko", &AV8, sh_envp());
        sh_exit(127);
    }
    if pid > 0 { sh_wait(pid); }
    return 0;
}

var TZR: [128] byte = 0;
var TZB: [160] byte = 0;

fn str_cat2(dst: i64, a: i64, b: i64) -> i64 {
    let i: i64 = 0;
    while load8(a + i) != 0 { store8(dst + i, load8(a + i)); i = i + 1; }
    let j: i64 = 0;
    while load8(b + j) != 0 { store8(dst + i + j, load8(b + j)); j = j + 1; }
    store8(dst + i + j, 0);
    return i + j;
}

fn read_first_line(path: i64, dst: i64, cap: i64) -> i64 {
    let fd: i64 = syscall(2, path, 0, 0, 0, 0);
    if fd < 0 { return 0 - 1; }
    let n: i64 = syscall(0, fd, dst, cap - 1, 0, 0, 0);
    syscall(3, fd, 0, 0, 0, 0, 0);
    if n <= 0 { store8(dst, 0); return 0 - 1; }
    let i: i64 = 0;
    let hit: i64 = 0 - 1;
    while i < n {
        if load8(dst + i) == 10 { if hit < 0 { hit = i; } }
        i = i + 1;
    }
    if hit >= 0 { store8(dst + hit, 0); } else { store8(dst + n, 0); }
    return 1;
}

# 时区值不信任空值、绝对路径与目录穿越
fn tz_ok(v: i64) -> i64 {
    if load8(v) == 0 { return 0; }
    if load8(v) == 47 { return 0; }
    let i: i64 = 0;
    while load8(v + i) != 0 {
        if load8(v + i) == 46 && load8(v + i + 1) == 46 { return 0; }
        i = i + 1;
    }
    return 1;
}

# 登录环境：等价于 /etc/profile.d 的三件事，但由墨语言自己做，不跑脚本
fn login_env() -> i64 {
    sh_setenv("MOTOKO_SHELL=1");
    sh_setenv("LANG=C.UTF-8");
    sh_setenv("LC_ALL=C.UTF-8");
    if read_first_line("/etc/timezone", &TZR, 120) > 0 {
        if tz_ok(&TZR) == 1 {
            str_cat2(&TZB, "TZ=", &TZR);
            sh_setenv(&TZB);
        }
    }
    return 0;
}

fn run_motoko1(a1: i64) -> i64 {
    let pid: i64 = sh_fork();
    if pid == 0 {
        store64(&AV8, "/usr/bin/motoko");
        store64(&AV8 + 8, a1);
        store64(&AV8 + 16, 0);
        sh_execve("/usr/bin/motoko", &AV8, sh_envp());
        sh_exit(127);
    }
    if pid > 0 { sh_wait(pid); }
    return 0;
}

fn login_init() -> i64 {
    login_env();
    if exists_f("/data") == 0 { run_motoko1("boot"); return 0; }
    if exists_f("/data/motoko/security/.initialized") == 0 {
        run_motoko("data", "init");
        touch_f("/data/motoko/security/.initialized");
    }
    if exists_f("/etc/motoko/linux.conf") == 0 {
        run_motoko("linux", "init");
    }
    run_motoko1("boot");
    return 0;
}

fn exec_bash(ac: i64) -> i64 {
    let n: i64 = ac - 2;
    if n <= 0 {
        store64(&AV8, "-bash");
        store64(&AV8 + 8, "-l");
        store64(&AV8 + 16, 0);
    } else {
        store64(&AV8, "-bash");
        let i: i64 = 0;
        while i < n && i < 6 {
            store64(&AV8 + (i + 1) * 8, argv(2 + i));
            i = i + 1;
        }
        store64(&AV8 + (i + 1) * 8, 0);
    }
    syscall(59, "/bin/bash", &AV8, sh_envp(), 0, 0, 0);
    print("msh: /bin/bash 不可用\n");
    return 127;
}

# ---------------------------------------------------------------- 变量展开
# $? 与 $VAR。msh 自己维护环境表（SH_ENV），不依赖 libc 的 environ。
var XB: [16384] byte = 0;
var NB: [128] byte = 0;
var AB: [512] byte = 0;
var PB: [512] byte = 0;
var DB: [1024] byte = 0;
var XS: i64 = 0;

fn put_i64(dst: i64, v: i64) -> i64 {
    if v == 0 { store8(dst, 48); store8(dst + 1, 0); return 1; }
    let o: i64 = 0;
    let x: i64 = v;
    # 负数要带减号：$(( -5 + 2 )) 这类算术结果经常是负的
    if x < 0 { store8(dst, 45); o = 1; x = 0 - x; }
    let k: i64 = 0;
    while x > 0 {
        store8(&XB + 8000 + k, 48 + (x - (x / 10) * 10));
        x = x / 10;
        k = k + 1;
    }
    let i: i64 = 0;
    while i < k {
        store8(dst + o + i, load8(&XB + 8000 + (k - 1 - i)));
        i = i + 1;
    }
    store8(dst + o + k, 0);
    return o + k;
}

fn env_get(name: i64, dst: i64) -> i64 {
    let i: i64 = 0;
    while SH_ENV[i] != 0 {
        let e: i64 = SH_ENV[i];
        let k: i64 = 0;
        let m: i64 = 1;
        while load8(name + k) != 0 && m == 1 {
            if load8(e + k) != load8(name + k) { m = 0; }
            k = k + 1;
        }
        if m == 1 && load8(e + k) == 61 {
            let j: i64 = 0;
            while load8(e + k + 1 + j) != 0 {
                store8(dst + j, load8(e + k + 1 + j));
                j = j + 1;
            }
            store8(dst + j, 0);
            return j;
        }
        i = i + 1;
    }
    store8(dst, 0);
    return 0 - 1;
}

# 把 $VAR / $? 展开进 dst（可处理值中间出现的变量），返回写入长度
# 从 `(` 之后开始找配对的 `)`
fn find_paren(src: i64, start: i64) -> i64 {
    let d: i64 = 1;
    let i: i64 = start;
    let sq: i64 = 0;
    let dq: i64 = 0;
    while load8(src + i) != 0 {
        let c: i64 = load8(src + i);
        if c == 39 { if dq == 0 { sq = 1 - sq; } }
        else if c == 34 { if sq == 0 { dq = 1 - dq; } }
        else if sq == 0 && dq == 0 {
            if c == 40 { d = d + 1; }
            if c == 41 {
                d = d - 1;
                if d == 0 { return i; }
            }
        }
        i = i + 1;
    }
    return 0 - 1;
}

# ---------------------------------------------------------------- 算术 $(( ))
var AEX: i64 = 0;
var APOS: i64 = 0;

fn ar_skip() -> i64 {
    while load8(AEX + APOS) == 32 { APOS = APOS + 1; }
    return 0;
}

fn ar_name_ch(c: i64) -> i64 {
    if c == 95 { return 1; }
    if c >= 48 && c <= 57 { return 1; }
    if c >= 65 && c <= 90 { return 1; }
    if c >= 97 && c <= 122 { return 1; }
    return 0;
}

fn ar_or() -> i64 {
    let v: i64 = ar_and();
    let go: i64 = 1;
    while go == 1 {
        ar_skip();
        if load8(AEX + APOS) == 124 && load8(AEX + APOS + 1) == 124 {
            APOS = APOS + 2;
            let r: i64 = ar_and();
            if v != 0 { v = 1; } else if r != 0 { v = 1; } else { v = 0; }
        } else { go = 0; }
    }
    return v;
}

fn ar_and() -> i64 {
    let v: i64 = ar_cmp();
    let go: i64 = 1;
    while go == 1 {
        ar_skip();
        if load8(AEX + APOS) == 38 && load8(AEX + APOS + 1) == 38 {
            APOS = APOS + 2;
            let r: i64 = ar_cmp();
            if v != 0 && r != 0 { v = 1; } else { v = 0; }
        } else { go = 0; }
    }
    return v;
}

fn ar_cmp() -> i64 {
    let v: i64 = ar_add();
    let go: i64 = 1;
    while go == 1 {
        ar_skip();
        let c: i64 = load8(AEX + APOS);
        let c2: i64 = load8(AEX + APOS + 1);
        if c == 60 && c2 == 61 { APOS = APOS + 2; let r: i64 = ar_add(); if v <= r { v = 1; } else { v = 0; } }
        else if c == 62 && c2 == 61 { APOS = APOS + 2; let r: i64 = ar_add(); if v >= r { v = 1; } else { v = 0; } }
        else if c == 61 && c2 == 61 { APOS = APOS + 2; let r: i64 = ar_add(); if v == r { v = 1; } else { v = 0; } }
        else if c == 33 && c2 == 61 { APOS = APOS + 2; let r: i64 = ar_add(); if v != r { v = 1; } else { v = 0; } }
        else if c == 60 { APOS = APOS + 1; let r: i64 = ar_add(); if v < r { v = 1; } else { v = 0; } }
        else if c == 62 { APOS = APOS + 1; let r: i64 = ar_add(); if v > r { v = 1; } else { v = 0; } }
        else { go = 0; }
    }
    return v;
}

fn ar_add() -> i64 {
    let v: i64 = ar_mul();
    let go: i64 = 1;
    while go == 1 {
        ar_skip();
        let c: i64 = load8(AEX + APOS);
        if c == 43 { APOS = APOS + 1; v = v + ar_mul(); }
        else if c == 45 { APOS = APOS + 1; v = v - ar_mul(); }
        else { go = 0; }
    }
    return v;
}

fn ar_mul() -> i64 {
    let v: i64 = ar_prim();
    let go: i64 = 1;
    while go == 1 {
        ar_skip();
        let c: i64 = load8(AEX + APOS);
        if c == 42 { APOS = APOS + 1; v = v * ar_prim(); }
        else if c == 47 {
            APOS = APOS + 1;
            let r: i64 = ar_prim();
            if r != 0 { v = v / r; } else { v = 0; }
        }
        else if c == 37 {
            APOS = APOS + 1;
            let r: i64 = ar_prim();
            if r != 0 { v = v - (v / r) * r; } else { v = 0; }
        }
        else { go = 0; }
    }
    return v;
}

fn ar_prim() -> i64 {
    ar_skip();
    let c: i64 = load8(AEX + APOS);
    if c == 40 {
        APOS = APOS + 1;
        let v: i64 = ar_or();
        ar_skip();
        if load8(AEX + APOS) == 41 { APOS = APOS + 1; }
        return v;
    }
    if c == 45 {
        APOS = APOS + 1;
        return 0 - ar_prim();
    }
    if c == 33 {
        APOS = APOS + 1;
        if ar_prim() == 0 { return 1; }
        return 0;
    }
    if c >= 48 && c <= 57 {
        let v: i64 = 0;
        while load8(AEX + APOS) >= 48 && load8(AEX + APOS) <= 57 {
            v = v * 10 + load8(AEX + APOS) - 48;
            APOS = APOS + 1;
        }
        return v;
    }
    if c == 36 { APOS = APOS + 1; }
    let st: i64 = APOS;
    if ar_name_ch(load8(AEX + APOS)) == 0 { return 0; }
    while ar_name_ch(load8(AEX + APOS)) == 1 { APOS = APOS + 1; }
    let l: i64 = APOS - st;
    memcpy(&NB, AEX + st, l);
    store8(&NB + l, 0);
    let r: i64 = env_get(&NB, &NBF);
    if r <= 0 { return 0; }
    return atoi(&NBF);
}

fn arith_eval(expr: i64) -> i64 {
    AEX = expr;
    APOS = 0;
    return ar_or();
}

# 在子进程里跑一段脚本，把它的 stdout 收回来（bash 的 $( ) 语义：去掉尾部换行）
fn cmd_capture(cmd: i64, dst: i64) -> i64 {
    let fds: [2] i64 = 0;
    if sh_pipe(&fds) < 0 { store8(dst, 0); return 0; }
    let pid: i64 = sh_fork();
    if pid == 0 {
        sh_close(fds[0]);
        sh_dup2(fds[1], 1);
        sh_close(fds[1]);
        # $( ) 是子 shell：EXIT 陷阱不继承，否则捕获结果里会混进 trap 的输出
        TRAPHAS = 0;
        run_script(cmd);
        if SH_OUTN > 0 { syscall(1, 1, SH_OUT, SH_OUTN, 0, 0, 0); }
        sh_exit(0);
    }
    sh_close(fds[1]);
    let n: i64 = 0;
    while 1 {
        let r: i64 = syscall(0, fds[0], &RDB, 4096, 0, 0, 0);
        if r <= 0 { break; }
        if n + r < 8000 {
            memcpy(&CSB + n, &RDB, r);
            n = n + r;
        }
    }
    sh_close(fds[0]);
    sh_wait(pid);
    while n > 0 && load8(&CSB + n - 1) == 10 { n = n - 1; }
    memcpy(dst, &CSB, n);
    store8(dst + n, 0);
    return n;
}

# 找 `${ ... }` 的配对 `}`（内部还能嵌套 ${}）
fn find_brace(src: i64, start: i64) -> i64 {
    let d: i64 = 1;
    let i: i64 = start;
    while load8(src + i) != 0 {
        let c: i64 = load8(src + i);
        if c == 36 && load8(src + i + 1) == 123 {
            d = d + 1;
            i = i + 1;
        }
        else if c == 125 {
            d = d - 1;
            if d == 0 { return i; }
        }
        i = i + 1;
    }
    return 0 - 1;
}

fn pe_name(ins: i64, from: i64) -> i64 {
    let i: i64 = from;
    while ar_name_ch(load8(ins + i)) == 1 { i = i + 1; }
    return i;
}

# 返回要删掉的前缀字节数：最短匹配取第一个命中的长度，最长匹配取最后一个
fn rm_prefix_len(val: i64, pat: i64, longest: i64) -> i64 {
    let n: i64 = strlen(val);
    let best: i64 = 0 - 1;
    let k: i64 = 0;
    let go: i64 = 1;
    while k <= n && go == 1 {
        let q: i64 = 0;
        while q < k { store8(&PBQ + q, load8(val + q)); q = q + 1; }
        store8(&PBQ + k, 0);
        if fnmatch(pat, &PBQ) == 1 {
            best = k;
            if longest == 0 { go = 0; }
        }
        k = k + 1;
    }
    if best < 0 { return 0; }
    return best;
}

fn rm_suffix_len(val: i64, pat: i64, longest: i64) -> i64 {
    let n: i64 = strlen(val);
    let best: i64 = 0 - 1;
    let k: i64 = 0;
    let go: i64 = 1;
    while k <= n && go == 1 {
        let q: i64 = 0;
        while q < k { store8(&PBQ + q, load8(val + n - k + q)); q = q + 1; }
        store8(&PBQ + k, 0);
        if fnmatch(pat, &PBQ) == 1 {
            best = k;
            if longest == 0 { go = 0; }
        }
        k = k + 1;
    }
    if best < 0 { return 0; }
    return best;
}

fn param_expand(ins: i64, dst: i64) -> i64 {
    let l: i64 = strlen(ins);
    if l == 0 { store8(dst, 0); return 0; }
    # ${#name} 取长度
    if load8(ins) == 35 && l > 1 {
        if ar_name_ch(load8(ins + 1)) == 1 {
            let ne: i64 = pe_name(ins, 1);
            let nl: i64 = ne - 1;
            memcpy(&NB, ins + 1, nl);
            store8(&NB + nl, 0);
            let r: i64 = env_get(&NB, &PBV);
            if r < 0 { r = 0; }
            return put_i64(dst, r);
        }
    }
    let ne2: i64 = pe_name(ins, 0);
    let nl2: i64 = ne2;
    memcpy(&NB, ins, nl2);
    store8(&NB + nl2, 0);
    let r2: i64 = env_get(&NB, &PBV);
    # env_get 未命中返回 -1，必须夹成 0 —— 否则 memcpy(dst, ..., -1) 会把整片缓冲覆写
    if r2 < 0 { r2 = 0; }
    if ne2 >= l {
        memcpy(dst, &PBV, r2);
        store8(dst + r2, 0);
        return r2;
    }
    let i2: i64 = ne2;
    let colon: i64 = 0;
    if load8(ins + i2) == 58 { colon = 1; i2 = i2 + 1; }
    if i2 >= l {
        memcpy(dst, &PBV, r2);
        store8(dst + r2, 0);
        return r2;
    }
    # ${var:off} / ${var:off:len} 子串（冒号后是数字或负号）
    if colon == 1 {
        let c3: i64 = load8(ins + i2);
        let c4: i64 = load8(ins + i2 + 1);
        # 负偏移只认 `-` 后紧跟数字，否则会把 `${a:-def}` 的 `:-` 当成 ${a:-1} 的子串
        if (c3 >= 48 && c3 <= 57) || (c3 == 45 && c4 >= 48 && c4 <= 57) {
            let off: i64 = 0;
            let neg: i64 = 0;
            if c3 == 45 { neg = 1; i2 = i2 + 1; }
            while i2 < l && load8(ins + i2) >= 48 && load8(ins + i2) <= 57 {
                off = off * 10 + load8(ins + i2) - 48;
                i2 = i2 + 1;
            }
            if neg == 1 { off = 0 - off; }
            let lnl: i64 = 0 - 1;
            if i2 < l && load8(ins + i2) == 58 {
                i2 = i2 + 1;
                lnl = 0;
                while i2 < l && load8(ins + i2) >= 48 && load8(ins + i2) <= 57 {
                    lnl = lnl * 10 + load8(ins + i2) - 48;
                    i2 = i2 + 1;
                }
            }
            let st: i64 = off;
            if off < 0 {
                st = r2 + off;
                if st < 0 { st = 0; }
            }
            if st > r2 { st = r2; }
            let cnt: i64 = r2 - st;
            if lnl >= 0 && lnl < cnt { cnt = lnl; }
            memcpy(dst, &PBV + st, cnt);
            store8(dst + cnt, 0);
            return cnt;
        }
    }
    let op: i64 = load8(ins + i2);
    let olen: i64 = 1;
    if (op == 35 || op == 37) && load8(ins + i2 + 1) == op { olen = 2; }
    let arg: i64 = i2 + olen;
    # 默认/替代值：先拷出来再展开（里面可再含 $）
    let q: i64 = 0;
    while arg + q < l {
        store8(&PBT + q, load8(ins + arg + q));
        q = q + 1;
    }
    store8(&PBT + q, 0);
    expand_into(&PBT, &PBS);
    let empty: i64 = 0;
    if r2 == 0 { empty = 1; }
    if colon == 1 { if r2 == 0 { empty = 1; } } else { if r2 == 0 { empty = 1; } }
    if op == 45 {
        # ${var-x} / ${var:-x}
        if empty == 1 {
            let rl: i64 = strlen(&PBS);
            memcpy(dst, &PBS, rl);
            store8(dst + rl, 0);
            return rl;
        }
        memcpy(dst, &PBV, r2);
        store8(dst + r2, 0);
        return r2;
    }
    if op == 61 {
        # ${var:=x}：空/未设就赋值
        if empty == 1 {
            let kk: i64 = 0;
            while kk < nl2 { store8(&PBQ + kk, load8(ins + kk)); kk = kk + 1; }
            store8(&PBQ + kk, 61);
            kk = kk + 1;
            let sl: i64 = strlen(&PBS);
            let ss: i64 = 0;
            while ss < sl { store8(&PBQ + kk, load8(&PBS + ss)); kk = kk + 1; ss = ss + 1; }
            store8(&PBQ + kk, 0);
            sh_setenv(&PBQ);
            memcpy(dst, &PBS, sl);
            store8(dst + sl, 0);
            return sl;
        }
        memcpy(dst, &PBV, r2);
        store8(dst + r2, 0);
        return r2;
    }
    if op == 43 {
        # ${var:+x}：非空才用 x
        if empty == 0 {
            let rl2: i64 = strlen(&PBS);
            memcpy(dst, &PBS, rl2);
            store8(dst + rl2, 0);
            return rl2;
        }
        store8(dst, 0);
        return 0;
    }
    if op == 63 {
        if empty == 1 {
            print("msh: ");
            print(&NB);
            print(": ");
            print(&PBS);
            print("
");
            store8(dst, 0);
            LAST = 1;
            return 0;
        }
        memcpy(dst, &PBV, r2);
        store8(dst + r2, 0);
        return r2;
    }
    if op == 35 {
        # ${var#pat} / ${var##pat}
        let cut: i64 = rm_prefix_len(&PBV, &PBT, olen - 1);
        let rl3: i64 = r2 - cut;
        if rl3 < 0 { rl3 = 0; }
        memcpy(dst, &PBV + cut, rl3);
        store8(dst + rl3, 0);
        return rl3;
    }
    if op == 37 {
        # ${var%pat} / ${var%%pat}
        let cut2: i64 = rm_suffix_len(&PBV, &PBT, olen - 1);
        let rl4: i64 = r2 - cut2;
        if rl4 < 0 { rl4 = 0; }
        memcpy(dst, &PBV, rl4);
        store8(dst + rl4, 0);
        return rl4;
    }
    memcpy(dst, &PBV, r2);
    store8(dst + r2, 0);
    return r2;
}

fn put_args(dst: i64) -> i64 {
    let o: i64 = 0;
    let k: i64 = 0;
    while k < ARGC {
        if k > 0 { store8(dst + o, 32); o = o + 1; }
        let a: i64 = load64(&ARGV + k * 8);
        if a != 0 {
            let q: i64 = 0;
            while load8(a + q) != 0 { store8(dst + o, load8(a + q)); o = o + 1; q = q + 1; }
        }
        k = k + 1;
    }
    return o;
}

fn expand_into(src: i64, dst: i64) -> i64 {
    let n: i64 = strlen(src);
    let i: i64 = 0;
    let o: i64 = 0;
    while i < n {
        let c: i64 = load8(src + i);
        if c == 31 {
            store8(dst + o, 36);
            o = o + 1;
            i = i + 1;
        } else if c == 36 {
            if load8(src + i + 1) == 63 {
                o = o + put_i64(dst + o, LAST);
                i = i + 2;
            } else if load8(src + i + 1) == 35 {
                o = o + put_i64(dst + o, ARGC);
                i = i + 2;
            } else if load8(src + i + 1) == 123 {
                let close: i64 = find_brace(src, i + 2);
                if close < 0 {
                    store8(dst + o, load8(src + i));
                    o = o + 1;
                    i = i + 1;
                } else {
                    let nl: i64 = close - (i + 2);
                    if nl > 1000 { nl = 1000; }
                    memcpy(&PAB, src + i + 2, nl);
                    store8(&PAB + nl, 0);
                    o = o + param_expand(&PAB, dst + o);
                    i = close + 1;
                }
            } else if load8(src + i + 1) == 40 {
                if load8(src + i + 2) == 40 {
                    # $(( ... )) 算术：内层从 i+3 开始，先找 expr 自己的 `)`，再吃掉外层的
                    let aopen: i64 = i + 3;
                    let aclose: i64 = find_paren(src, aopen);
                    if aclose < 0 {
                        store8(dst + o, load8(src + i));
                        o = o + 1;
                        i = i + 1;
                    } else {
                        let an: i64 = aclose - aopen;
                        if an > 4000 { an = 4000; }
                        memcpy(&CSC, src + aopen, an);
                        store8(&CSC + an, 0);
                        o = o + put_i64(dst + o, arith_eval(&CSC));
                        i = aclose + 2;
                    }
                } else {
                let open: i64 = i + 2;
                let close: i64 = find_paren(src, open);
                if close < 0 {
                    store8(dst + o, load8(src + i));
                    o = o + 1;
                    i = i + 1;
                } else {
                    let cn: i64 = close - open;
                    if cn > 4000 { cn = 4000; }
                    memcpy(&CSC, src + open, cn);
                    store8(&CSC + cn, 0);
                    o = o + cmd_capture(&CSC, dst + o);
                    i = close + 1;
                }
                }
            } else if load8(src + i + 1) == 64 {
                o = o + put_args(dst + o);
                i = i + 2;
            } else if load8(src + i + 1) == 42 {
                o = o + put_args(dst + o);
                i = i + 2;
            } else {
                let k: i64 = i + 1;
                let go: i64 = 1;
                while k < n && go == 1 {
                    let cc: i64 = load8(src + k);
                    if cc == 95 { k = k + 1; }
                    else if cc >= 48 && cc <= 57 { k = k + 1; }
                    else if cc >= 65 && cc <= 90 { k = k + 1; }
                    else if cc >= 97 && cc <= 122 { k = k + 1; }
                    else { go = 0; }
                }
                let q: i64 = 0;
                while i + 1 + q < k { store8(&NB + q, load8(src + i + 1 + q)); q = q + 1; }
                store8(&NB + q, 0);
                let r: i64 = env_get(&NB, dst + o);
                if r > 0 { o = o + r; }
                i = k;
            }
        } else {
            store8(dst + o, c);
            o = o + 1;
            i = i + 1;
        }
    }
    store8(dst + o, 0);
    return o;
}

fn sh_expand(n: i64) -> i64 {
    XS = 0;
    let i: i64 = 0;
    while i < n {
        let t: i64 = TOKS[i];
        let has: i64 = 0;
        let k: i64 = 0;
        while load8(t + k) != 0 {
            if load8(t + k) == 36 { has = 1; }
            if load8(t + k) == 31 { has = 1; }
            k = k + 1;
        }
        if has == 1 {
            let d: i64 = &XB + XS;
            expand_into(t, d);
            store64(&TOKS + i * 8, d);
            XS = XS + 256;
        }
        i = i + 1;
    }
    return n;
}

# 单引号里的 * / ? 在执行前才还原字面值（0x1E / 0x1D 占位）——
# 提前还原的话 try_glob 会把它们当通配符展开（bash 里 echo '*' 是字面量）
var UB: [16384] byte = 0;
var UO: i64 = 0;

fn unq(t: i64) -> i64 {
    let i: i64 = 0;
    let has: i64 = 0;
    while load8(t + i) != 0 {
        let c: i64 = load8(t + i);
        if c == 29 || c == 30 { has = 1; }
        i = i + 1;
    }
    if has == 0 { return t; }
    if UO > 16000 { UO = 0; }
    let d: i64 = &UB + UO;
    let o: i64 = 0;
    i = 0;
    while load8(t + i) != 0 {
        let c2: i64 = load8(t + i);
        if c2 == 30 { store8(d + o, 42); }
        else if c2 == 29 { store8(d + o, 63); }
        else { store8(d + o, c2); }
        o = o + 1;
        i = i + 1;
    }
    store8(d + o, 0);
    UO = UO + o + 1;
    return d;
}

fn dump_env() -> i64 {
    let i: i64 = 0;
    while i < SH_NENV {
        let e: i64 = SH_ENV[i];
        if e != 0 {
            let k: i64 = 0;
            while load8(e + k) != 0 && load8(e + k) != 61 { k = k + 1; }
            let o: i64 = 0;
            let q: i64 = 0;
            while q < 11 { store8(&DB + o, load8("declare -x " + q)); o = o + 1; q = q + 1; }
            q = 0;
            while q < k { store8(&DB + o, load8(e + q)); o = o + 1; q = q + 1; }
            store8(&DB + o, 61); o = o + 1;
            store8(&DB + o, 34); o = o + 1;
            q = 0;
            while load8(e + k + 1 + q) != 0 { store8(&DB + o, load8(e + k + 1 + q)); o = o + 1; q = q + 1; }
            store8(&DB + o, 34); o = o + 1;
            store8(&DB + o, 10); o = o + 1;
            store8(&DB + o, 0);
            print(&DB);
        }
        i = i + 1;
    }
    return 0;
}

# NAME=VALUE?（不含路径、空格）——用于赋值语句识别
fn is_assign(t: i64) -> i64 {
    let i: i64 = 0;
    while load8(t + i) != 0 {
        let c: i64 = load8(t + i);
        if c == 61 { if i > 0 { return 1; } return 0; }
        if c == 47 { return 0; }
        if c == 46 { return 0; }
        if c == 32 { return 0; }
        if c == 45 { return 0; }
        i = i + 1;
    }
    return 0;
}

fn run_simple(line: i64) -> i64 {
    sh_set_args(ARGC, &ARGV);
    let n: i64 = sh_expand(sh_split(line, &TOKS));
    if n == 0 { return 0; }

    let p: i64 = 0 - 1;
    let i: i64 = 0;
    while i < n {
        if streq(TOKS[i], "|") == 1 { p = i; }
        i = i + 1;
    }
    if p > 0 {
        # 管道左段的 `<`（`cat < f | head`）：左段不走 run_simple，以前会把 `<`
        # 直接当参数交给 cat。这里先 dup2 到 fd0，再删掉这两个 token。
        let rl: i64 = 0 - 1;
        let ql: i64 = 0;
        while ql < p {
            if streq(TOKS[ql], "<") == 1 { rl = ql; }
            ql = ql + 1;
        }
        let savl: i64 = 0 - 1;
        let fdl: i64 = 0 - 1;
        if rl >= 0 && rl + 1 < p {
            let pl: i64 = TOKS[rl + 1];
            fdl = syscall(2, pl, 0, 0, 0, 0);
            if fdl < 0 {
                print("msh: cannot open ");
                print(pl);
                print_nl();
                LAST = 1;
                return 1;
            }
            savl = syscall(32, 0, 0, 0, 0, 0);
            if savl >= 0 { sh_dup2(fdl, 0); }
            let kl: i64 = rl;
            while kl + 2 < n {
                store64(&TOKS + kl * 8, load64(&TOKS + (kl + 2) * 8));
                kl = kl + 1;
            }
            store64(&TOKS + (n - 2) * 8, 0);
            n = n - 2;
            p = p - 2;
        }
        # 管道左段的 `N>&M`（`cmd 2>&1 | cat`）：fd 复制，只删一个 token
        let rd2: i64 = 0 - 1;
        let rds2: i64 = 1;
        let qd: i64 = 0;
        while qd < p {
            let td: i64 = TOKS[qd];
            let ld: i64 = strlen(td);
            if ld == 4 && load8(td) >= 48 && load8(td) <= 50 && load8(td + 1) == 62 && load8(td + 2) == 38 && load8(td + 3) >= 48 && load8(td + 3) <= 50 {
                rd2 = qd;
                rds2 = load8(td) - 48;
                let dd: i64 = 0;
                let safed: i64 = 0;
                dd = syscall(32, rds2, 0, 0, 0, 0, 0);
                if dd >= 0 { sh_dup2(load8(td + 3) - 48, rds2); safed = dd; }
                if safed >= 0 {
                    let kd: i64 = rd2;
                    while kd + 1 < n {
                        store64(&TOKS + kd * 8, load64(&TOKS + (kd + 1) * 8));
                        kd = kd + 1;
                    }
                    store64(&TOKS + (n - 1) * 8, 0);
                    n = n - 1;
                    p = p - 1;
                    syscall(3, safed, 0, 0, 0, 0, 0);
                }
                rd2 = 0 - 1;
            }
            qd = qd + 1;
        }
        # 管道左段的 `N>file`（真机 `ls /nonexist 2>/dev/null | wc -l` 会把 `2>`
        # 当文件名传下去）。左段不走 run_simple，所以在这里先 dup2 到 fd2，
        # 再把这俩 token 从左段删掉 —— `|` 与右段随整体左移 2 格。
        let rq: i64 = 0 - 1;
        let rqa: i64 = 0;
        let rqf: i64 = 2;
        let qi: i64 = 0;
        while qi < p {
            let tq: i64 = TOKS[qi];
            let tlq: i64 = strlen(tq);
            if tlq == 2 && load8(tq) >= 48 && load8(tq) <= 50 && load8(tq + 1) == 62 {
                rq = qi;
                rqf = load8(tq) - 48;
                rqa = 0;
            }
            if tlq == 3 && load8(tq) >= 48 && load8(tq) <= 50 && load8(tq + 1) == 62 && load8(tq + 2) == 62 {
                rq = qi;
                rqf = load8(tq) - 48;
                rqa = 1;
            }
            qi = qi + 1;
        }
        let savq: i64 = 0 - 1;
        let fdq: i64 = 0 - 1;
        if rq >= 0 && rq + 1 < p {
            let pq: i64 = TOKS[rq + 1];
            let flq: i64 = 577;
            if rqa == 1 { flq = 1089; }
            fdq = syscall(2, pq, flq, 420, 0, 0);
            if fdq < 0 {
                print("msh: cannot open ");
                print(pq);
                print_nl();
                LAST = 1;
                return 1;
            }
            savq = syscall(32, rqf, 0, 0, 0, 0, 0);
            sh_dup2(fdq, rqf);
            let kq: i64 = rq;
            while kq + 2 < n {
                store64(&TOKS + kq * 8, load64(&TOKS + (kq + 2) * 8));
                kq = kq + 1;
            }
            store64(&TOKS + (n - 2) * 8, 0);
            n = n - 2;
            p = p - 2;
        }
        store64(&TOKS + p * 8, 0);
        let b: i64 = &TOKS;
        let a2: i64 = &TOKS + (p + 1) * 8;
        LAST = sh_pipe_exec(b, a2);
        if savq >= 0 {
            sh_dup2(savq, rqf);
            syscall(3, savq, 0, 0, 0, 0, 0);
        }
        if fdq >= 0 { syscall(3, fdq, 0, 0, 0, 0, 0); }
        print(SH_OUT);
        return LAST;
    }

    # `<` / `0<`：输入重定向。没有它 `more </dev/null` 拿不到 EOF，
    # stdin 还挂在终端上，more 会进分页交互——真机上就是"卡住"
    let rin: i64 = 0 - 1;
    i = 0;
    while i < n {
        if streq(TOKS[i], "<") == 1 { rin = i; }
        if streq(TOKS[i], "0<") == 1 { rin = i; }
        i = i + 1;
    }
    if rin >= 0 && rin + 1 < n {
        let ipath: i64 = TOKS[rin + 1];
        store64(&TOKS + rin * 8, 0);
        let k7: i64 = rin;
        while k7 + 2 < n {
            store64(&TOKS + k7 * 8, load64(&TOKS + (k7 + 2) * 8));
            k7 = k7 + 1;
        }
        store64(&TOKS + (n - 2) * 8, 0);
        n = n - 2;
        let ifd: i64 = syscall(2, ipath, 0, 0, 0, 0, 0);
        if ifd < 0 {
            print("msh: cannot open ");
            print(ipath);
            print_nl();
            LAST = 1;
            return 1;
        }
        let savin: i64 = syscall(32, 0, 0, 0, 0, 0, 0);
        if savin >= 0 { sh_dup2(ifd, 0); }
        let rcin: i64 = 0;
        if n > 0 {
            if is_assign(TOKS[0]) == 1 {
                expand_into(TOKS[0], &AB);
                sh_setenv(&AB);
                rcin = 0;
            } else {
                let fki: i64 = sm_find_func(TOKS[0]);
                if fki >= 0 { rcin = sm_call(fki, n); }
                else {
                    n = try_glob(n);
                    UO = 0;
                    let ui: i64 = 0;
                    while ui < n {
                        store64(&TOKS + ui * 8, unq(TOKS[ui]));
                        ui = ui + 1;
                    }
                    if builtin(n) == 1 { rcin = LAST; }
                    else {
                        rcin = sh_run(&TOKS);
                        if rcin == 127 { print("msh: command not found\n"); }
                        else { if rcin == 126 { print("msh: cannot exec\n"); } }
                    }
                }
            }
        }
        if savin >= 0 {
            sh_dup2(savin, 0);
            syscall(3, savin, 0, 0, 0, 0, 0);
        }
        syscall(3, ifd, 0, 0, 0, 0, 0);
        LAST = rcin;
        return rcin;
    }
    # `1>&2` / `>&2` / `2>&1`：fd 复制式重定向（dup2 后执行，再恢复）
    let rd: i64 = 0 - 1;
    let rsrc: i64 = 1;
    i = 0;
    while i < n {
        if streq(TOKS[i], "1>&2") == 1 { rd = i; rsrc = 1; }
        if streq(TOKS[i], ">&2") == 1 { rd = i; rsrc = 1; }
        if streq(TOKS[i], "2>&1") == 1 { rd = i; rsrc = 2; }
        i = i + 1;
    }
    if rd >= 0 {
        let dstf: i64 = 2;
        if rsrc == 2 { dstf = 1; }
        let savefd: i64 = syscall(32, rsrc, 0, 0, 0, 0, 0);
        sh_dup2(dstf, rsrc);
        let k5: i64 = rd;
        while k5 + 1 < n {
            store64(&TOKS + k5 * 8, load64(&TOKS + (k5 + 1) * 8));
            k5 = k5 + 1;
        }
        store64(&TOKS + (n - 1) * 8, 0);
        n = n - 1;
        let rc5: i64 = 0;
        if n > 0 {
            if is_assign(TOKS[0]) == 1 {
                expand_into(TOKS[0], &AB);
                sh_setenv(&AB);
                rc5 = 0;
            } else {
                let fk5: i64 = sm_find_func(TOKS[0]);
                if fk5 >= 0 { rc5 = sm_call(fk5, n); }
                else {
                    n = try_glob(n);
                    UO = 0;
                    let u5: i64 = 0;
                    while u5 < n {
                        store64(&TOKS + u5 * 8, unq(TOKS[u5]));
                        u5 = u5 + 1;
                    }
                    if builtin(n) == 1 { rc5 = LAST; }
                    else {
                        rc5 = sh_run(&TOKS);
                        if rc5 == 127 { print("msh: command not found\n"); }
                        else { if rc5 == 126 { print("msh: cannot exec\n"); } }
                    }
                }
            }
        }
        if savefd >= 0 {
            sh_dup2(savefd, rsrc);
            syscall(3, savefd, 0, 0, 0, 0, 0);
        }
        LAST = rc5;
        return rc5;
    }
    # `2>file` / `2>>file`：fd 前缀式输出重定向。真机上 `ls /nonexist 2>/dev/null`
    # 报 cannot access '2>'，就是因为这条以前只认裸 `>`。
    let rf2: i64 = 0 - 1;
    let rapp2: i64 = 0;
    let rfd2: i64 = 2;
    i = 0;
    while i < n {
        let tt2: i64 = TOKS[i];
        let tl2: i64 = strlen(tt2);
        if tl2 == 2 && load8(tt2) >= 48 && load8(tt2) <= 50 && load8(tt2 + 1) == 62 {
            rf2 = i;
            rfd2 = load8(tt2) - 48;
            rapp2 = 0;
        }
        if tl2 == 3 && load8(tt2) >= 48 && load8(tt2) <= 50 && load8(tt2 + 1) == 62 && load8(tt2 + 2) == 62 {
            rf2 = i;
            rfd2 = load8(tt2) - 48;
            rapp2 = 1;
        }
        i = i + 1;
    }
    if rf2 >= 0 && rf2 + 1 < n {
        let pth2: i64 = TOKS[rf2 + 1];
        let fl2: i64 = 577;
        if rapp2 == 1 { fl2 = 1089; }
        let fdo2: i64 = syscall(2, pth2, fl2, 420, 0, 0);
        if fdo2 < 0 {
            print("msh: cannot open ");
            print(pth2);
            print_nl();
            LAST = 1;
            return 1;
        }
        let savo2: i64 = syscall(32, rfd2, 0, 0, 0, 0, 0);
        sh_dup2(fdo2, rfd2);
        let k9: i64 = rf2;
        while k9 + 2 < n {
            store64(&TOKS + k9 * 8, load64(&TOKS + (k9 + 2) * 8));
            k9 = k9 + 1;
        }
        store64(&TOKS + (n - 2) * 8, 0);
        n = n - 2;
        let rc9: i64 = 0;
        if n > 0 {
            let fk9: i64 = sm_find_func(TOKS[0]);
            if fk9 >= 0 { rc9 = sm_call(fk9, n); }
            else if builtin(n) == 1 { rc9 = LAST; }
            else {
                rc9 = sh_run(&TOKS);
                if rc9 == 127 { print("msh: command not found\n"); }
            }
        }
        if savo2 >= 0 {
            sh_dup2(savo2, rfd2);
            syscall(3, savo2, 0, 0, 0, 0, 0);
        }
        syscall(3, fdo2, 0, 0, 0, 0, 0);
        LAST = rc9;
        return rc9;
    }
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
        # 函数在重定向下要留在本进程里跑：sh_redirect_out 是 fork+exec，认不出函数
        let fkr: i64 = sm_find_func(TOKS[0]);
        if fkr >= 0 {
            let k6: i64 = red;
            while k6 + 2 < n {
                store64(&TOKS + k6 * 8, load64(&TOKS + (k6 + 2) * 8));
                k6 = k6 + 1;
            }
            store64(&TOKS + (n - 2) * 8, 0);
            n = n - 2;
            let flags6: i64 = 577;
            if app == 1 { flags6 = 1089; }
            let fd6: i64 = syscall(2, path, flags6, 420, 0, 0);
            let sav6: i64 = syscall(32, 1, 0, 0, 0, 0, 0);
            if fd6 >= 0 { sh_dup2(fd6, 1); }
            let rc6: i64 = sm_call(fkr, n);
            if sav6 >= 0 { sh_dup2(sav6, 1); syscall(3, sav6, 0, 0, 0, 0, 0); }
            if fd6 >= 0 { syscall(3, fd6, 0, 0, 0, 0, 0); }
            LAST = rc6;
            return rc6;
        }
        LAST = sh_redirect_out(&TOKS, path, app);
        return LAST;
    }

    if is_assign(TOKS[0]) == 1 {
        expand_into(TOKS[0], &AB);
        sh_setenv(&AB);
        LAST = 0;
        return 0;
    }

    let fk: i64 = sm_find_func(TOKS[0]);
    if fk >= 0 { return sm_call(fk, n); }

    # 通配要在 builtin 之前展开：bash 里 `echo *.txt` 也会展开，参数由 shell 负责，
    # 而 echo 是内建 —— 放后面等于内建永远看不到展开结果（真机口径）。
    n = try_glob(n);
    UO = 0;
    let u: i64 = 0;
    while u < n {
        store64(&TOKS + u * 8, unq(TOKS[u]));
        u = u + 1;
    }
    if builtin(n) == 1 { return LAST; }

    LAST = sh_run(&TOKS);
    if LAST == 127 { print("msh: command not found\n"); }
    else { if LAST == 126 { print("msh: cannot exec\n"); } }
    return LAST;
}

# ---------------------------------------------------------------- test / printf
var NBF: [2048] byte = 0;

fn t_isdir(p: i64) -> i64 {
    if dir_open(p) < 0 { return 0; }
    dir_close();
    return 1;
}

fn t_access(p: i64, mode: i64) -> i64 {
    if syscall(21, p, mode, 0, 0, 0, 0) == 0 { return 0; }
    return 1;
}

# test 原子：1 参数（非空）、2 参数（! / 一元）、3 参数（二元）
fn sh_test(b: i64, e: i64) -> i64 {
    if e - b <= 0 { return 1; }
    # -o 最松，先切
    let o: i64 = b + 1;
    while o < e - 1 {
        if streq(TOKS[o], "-o") == 1 {
            if sh_test(b, o) == 0 { return 0; }
            return sh_test(o + 1, e);
        }
        o = o + 1;
    }
    # -a 次之（只在中间位置才当逻辑与，避免和 `test -a file` 混淆）
    if e - b >= 4 {
        let a: i64 = b + 1;
        while a < e - 1 {
            if streq(TOKS[a], "-a") == 1 {
                if sh_test(b, a) != 0 && sh_test(a + 1, e) != 0 { return 0; }
                return 1;
            }
            a = a + 1;
        }
    }
    if e - b == 1 { if strlen(TOKS[b]) > 0 { return 0; } return 1; }
    if e - b == 2 {
        if streq(TOKS[b], "!") == 1 { if sh_test(b + 1, e) != 0 { return 0; } return 1; }
        let a1: i64 = TOKS[b];
        let x1: i64 = TOKS[b + 1];
        if streq(a1, "-z") == 1 { if strlen(x1) == 0 { return 0; } return 1; }
        if streq(a1, "-n") == 1 { if strlen(x1) > 0 { return 0; } return 1; }
        if streq(a1, "-e") == 1 || streq(a1, "-a") == 1 { if exists(x1) == 1 { return 0; } return 1; }
        if streq(a1, "-f") == 1 { if is_file(x1) == 1 { return 0; } return 1; }
        if streq(a1, "-d") == 1 { if is_dir(x1) == 1 { return 0; } return 1; }
        if streq(a1, "-s") == 1 { if stat_size(x1) > 0 { return 0; } return 1; }
        if streq(a1, "-r") == 1 { return t_access(x1, 4); }
        if streq(a1, "-w") == 1 { return t_access(x1, 2); }
        if streq(a1, "-x") == 1 { return t_access(x1, 1); }
        return 1;
    }
    if e - b == 3 {
        if streq(TOKS[b], "!") == 1 { if sh_test(b + 1, e) != 0 { return 0; } return 1; }
        let l: i64 = TOKS[b];
        let op: i64 = TOKS[b + 1];
        let r: i64 = TOKS[b + 2];
        if streq(op, "=") == 1 || streq(op, "==") == 1 { if streq(l, r) == 1 { return 0; } return 1; }
        if streq(op, "!=") == 1 { if streq(l, r) == 1 { return 1; } return 0; }
        let nl: i64 = atoi(l);
        let nr: i64 = atoi(r);
        if streq(op, "-eq") == 1 { if nl == nr { return 0; } return 1; }
        if streq(op, "-ne") == 1 { if nl != nr { return 0; } return 1; }
        if streq(op, "-lt") == 1 { if nl < nr { return 0; } return 1; }
        if streq(op, "-le") == 1 { if nl <= nr { return 0; } return 1; }
        if streq(op, "-gt") == 1 { if nl > nr { return 0; } return 1; }
        if streq(op, "-ge") == 1 { if nl >= nr { return 0; } return 1; }
        return 1;
    }
    return 1;
}

# 十六进制（printf %x 需要，str.mo 只有十进制）
fn put_hex(dst: i64, v: i64) -> i64 {
    if v == 0 { store8(dst, 48); store8(dst + 1, 0); return 1; }
    let tmp: [16] byte = 0;
    let n: i64 = 0;
    let x: i64 = v;
    while x > 0 {
        let d: i64 = x - (x / 16) * 16;
        let c: i64 = 48;
        if d >= 10 { c = 87; }
        store8(&tmp + n, c + d);
        n = n + 1;
        x = x / 16;
    }
    let i: i64 = 0;
    while i < n { store8(dst + i, load8(&tmp + (n - 1 - i))); i = i + 1; }
    store8(dst + n, 0);
    return n;
}

fn sh_printf(b: i64, e: i64) -> i64 {
    if b >= e { return 0; }
    let fmt: i64 = TOKS[b];
    let ai: i64 = b + 1;
    let o: i64 = 0;
    let i: i64 = 0;
    while load8(fmt + i) != 0 {
        let c: i64 = load8(fmt + i);
        if c == 92 {
            i = i + 1;
            let c2: i64 = load8(fmt + i);
            if c2 == 110 { store8(&NBF + o, 10); o = o + 1; }
            else if c2 == 116 { store8(&NBF + o, 9); o = o + 1; }
            else if c2 == 114 { store8(&NBF + o, 13); o = o + 1; }
            else if c2 == 92 { store8(&NBF + o, 92); o = o + 1; }
            else if c2 == 48 { store8(&NBF + o, 0); o = o + 1; }
            else { store8(&NBF + o, 92); o = o + 1; store8(&NBF + o, c2); o = o + 1; }
            i = i + 1;
        } else if c == 37 {
            i = i + 1;
            let sc: i64 = load8(fmt + i);
            if sc == 37 { store8(&NBF + o, 37); o = o + 1; }
            else if sc == 115 {
                if ai < e {
                    let sl: i64 = strlen(TOKS[ai]);
                    if sl > 0 { strcpy(&NBF + o, TOKS[ai]); }
                    o = o + sl;
                    ai = ai + 1;
                }
            }
            else if sc == 100 || sc == 105 {
                if ai < e { o = o + put_i64(&NBF + o, atoi(TOKS[ai])); ai = ai + 1; }
            }
            else if sc == 120 || sc == 88 {
                if ai < e { o = o + put_hex(&NBF + o, atoi(TOKS[ai])); ai = ai + 1; }
            }
            else if sc == 99 {
                if ai < e { store8(&NBF + o, load8(TOKS[ai])); o = o + 1; ai = ai + 1; }
            }
            else if sc == 98 {
                if ai < e {
                    let sl2: i64 = strlen(TOKS[ai]);
                    if sl2 > 0 { strcpy(&NBF + o, TOKS[ai]); }
                    o = o + sl2;
                    ai = ai + 1;
                }
            }
            else { store8(&NBF + o, 37); o = o + 1; store8(&NBF + o, sc); o = o + 1; }
            i = i + 1;
        } else {
            store8(&NBF + o, c); o = o + 1; i = i + 1;
        }
        if o > 1900 { store8(&NBF + o, 0); print(&NBF); o = 0; }
    }
    store8(&NBF + o, 0);
    print(&NBF);
    return 0;
}

# ---------------------------------------------------------------- 复合语句
# 整份脚本先按行切好（保留原始文本），执行时每行再拷一份到 WB 再切词，
# 这样循环体可以反复执行 —— run_simple 里的 sh_split 是就地写 0 的。
var SMB: i64 = 0;
var SMLN: [1024] i64 = 0;
var SMLL: [1024] i64 = 0;
var SMN: i64 = 0;
var SMNX: i64 = 0;
var WB: [2048] byte = 0;
var CND: [2048] byte = 0;
# for 的每一层都要有自己的「变量名 / 列表文本 / 词数组」——
# 都用全局单份的话，内层 for 会覆盖外层，`for a in x y; do for b in 1 2` 外层永远是第一轮的值。
var PAT: [512] byte = 0;
var CB: [1024] byte = 0;
var CB2: [1024] byte = 0;
var FVT: [4096] byte = 0;
var FWT: [128] i64 = 0;
var FVNT: [512] byte = 0;
var FVD: i64 = 0;

fn sm_first(p: i64, l: i64, kw: i64) -> i64 {
    let k: i64 = 0;
    while load8(kw + k) != 0 { k = k + 1; }
    if l < k { return 0; }
    let j: i64 = 0;
    while j < k {
        if load8(p + j) != load8(kw + j) { return 0; }
        j = j + 1;
    }
    if l == k { return 1; }
    let c: i64 = load8(p + k);
    if c == 32 || c == 9 || c == 59 { return 1; }
    return 0;
}

fn sm_after(p: i64, l: i64, kw: i64) -> i64 {
    let k: i64 = 0;
    while load8(kw + k) != 0 { k = k + 1; }
    let j: i64 = k;
    while j < l && (load8(p + j) == 32 || load8(p + j) == 9) { j = j + 1; }
    return j;
}

fn sm_word_at(p: i64, l: i64, w: i64, from: i64) -> i64 {
    let wl: i64 = 0;
    while load8(w + wl) != 0 { wl = wl + 1; }
    let i: i64 = from;
    while i + wl <= l {
        let ok: i64 = 1;
        let j: i64 = 0;
        while j < wl {
            if load8(p + i + j) != load8(w + j) { ok = 0; j = wl; } else { j = j + 1; }
        }
        if ok == 1 {
            if i == 0 || load8(p + i - 1) == 32 || load8(p + i - 1) == 9 || load8(p + i - 1) == 59 {
                if i + wl == l { return i; }
                let c: i64 = load8(p + i + wl);
                if c == 32 || c == 9 || c == 59 { return i; }
            }
        }
        i = i + 1;
    }
    return 0 - 1;
}

fn sm_copy(dst: i64, p: i64, from: i64, to: i64) -> i64 {
    let a: i64 = from;
    let b: i64 = to;
    while a < b && (load8(p + a) == 32 || load8(p + a) == 9 || load8(p + a) == 59) { a = a + 1; }
    while b > a && (load8(p + b - 1) == 32 || load8(p + b - 1) == 9 || load8(p + b - 1) == 59) { b = b - 1; }
    let l: i64 = b - a;
    if l < 0 { l = 0; }
    memcpy(dst, p + a, l);
    store8(dst + l, 0);
    return l;
}

fn sm_strip_hash(p: i64, l: i64) -> i64 {
    let i: i64 = 0;
    let sq: i64 = 0;
    let dq: i64 = 0;
    while i < l {
        let c: i64 = load8(p + i);
        if c == 39 { if dq == 0 { sq = 1 - sq; } }
        else if c == 34 { if sq == 0 { dq = 1 - dq; } }
        else if c == 35 && sq == 0 && dq == 0 {
            if i == 0 || load8(p + i - 1) == 32 || load8(p + i - 1) == 9 || load8(p + i - 1) == 59 {
                store8(p + i, 0);
                return i;
            }
        }
        i = i + 1;
    }
    return l;
}

# 记一段（start 已指到源文本里，长度已 trim）
fn sm_emit(p: i64, a: i64, b: i64) -> i64 {
    let s2: i64 = a;
    let e2: i64 = b;
    # 首部也只去空白：`;;` 整段会被 trim 吃成空段，case 就找不到分支边界了
    while s2 < e2 && (load8(p + s2) == 32 || load8(p + s2) == 9) { s2 = s2 + 1; }
    # 只去尾部空白，不去分号 —— `;;` 是 case 的分支结束符，被 trim 掉就认不出来了
    while e2 > s2 && (load8(p + e2 - 1) == 32 || load8(p + e2 - 1) == 9) { e2 = e2 - 1; }
    if e2 > s2 && SMN < 1024 {
        store64(&SMLN + SMN * 8, p + s2);
        store64(&SMLL + SMN * 8, e2 - s2);
        SMN = SMN + 1;
    }
    return 0;
}

# 位置 j 是否落在块关键字上，返回关键字长度（否则 0）
# 位置 j 上是某个词 w 吗（词边界为空格 / 制表符 / 分号 / 行尾）
fn sm_at(p: i64, b: i64, j: i64, w: i64) -> i64 {
    let l: i64 = strlen(w);
    if j + l > b { return 0; }
    let ok: i64 = 1;
    let k: i64 = 0;
    while k < l {
        if load8(p + j + k) != load8(w + k) { ok = 0; k = l; } else { k = k + 1; }
    }
    if ok == 0 { return 0; }
    if j + l == b { return 1; }
    let c: i64 = load8(p + j + l);
    if c == 32 || c == 9 || c == 59 { return 1; }
    return 0;
}

fn sm_kwlen(p: i64, b: i64, j: i64) -> i64 {
    if sm_at(p, b, j, "then") == 1 { return 4; }
    if sm_at(p, b, j, "do") == 1 { return 2; }
    if sm_at(p, b, j, "else") == 1 { return 4; }
    if sm_at(p, b, j, "elif") == 1 { return 4; }
    if sm_at(p, b, j, "fi") == 1 { return 2; }
    if sm_at(p, b, j, "done") == 1 { return 4; }
    if sm_at(p, b, j, "esac") == 1 { return 4; }
    # `}` 收尾：单行函数 `f() { echo x; }` 要靠它把体和花括号分开
    if sm_at(p, b, j, "}") == 1 { return 1; }
    return 0;
}

fn sm_findsemi(p: i64, from: i64, b: i64) -> i64 {
    let i: i64 = from;
    let sq: i64 = 0;
    let dq: i64 = 0;
    while i < b {
        let c: i64 = load8(p + i);
        if c == 39 { if dq == 0 { sq = 1 - sq; } }
        else if c == 34 { if sq == 0 { dq = 1 - dq; } }
        else if c == 59 && sq == 0 && dq == 0 { return i; }
        i = i + 1;
    }
    return b;
}

# 一行内部再切：`if x; then y; fi` 这种单行写法拆成 4 段，
# 让按行解析的块逻辑也能吃单行复合语句（脚本里非常常见）。
fn sm_lsplit(p: i64, a: i64, b: i64) -> i64 {
    # 返回本次追加出来的第一段下标，调用方可据此执行 [n0, SMN)
    let n0: i64 = SMN;
    let seg: i64 = a;
    let i: i64 = a;
    let sq: i64 = 0;
    let dq: i64 = 0;
    let pd: i64 = 0;
    while i < b {
        let c: i64 = load8(p + i);
        if c == 39 { if dq == 0 { sq = 1 - sq; } }
        else if c == 34 { if sq == 0 { dq = 1 - dq; } }
        else if sq == 0 && dq == 0 {
            if c == 40 { pd = pd + 1; }
            else if c == 41 { if pd > 0 { pd = pd - 1; } }
            else if c == 59 && pd == 0 {
                # `;;` `;&` `;;&` 不是命令分隔符；括号内（$( ) / $(( )) / 子 shell）的 ; 也不拆
                let pv: i64 = 0;
                let nv: i64 = 0;
                if i > a { pv = load8(p + i - 1); }
                if i + 1 < b { nv = load8(p + i + 1); }
                if pv != 59 && pv != 38 && nv != 59 && nv != 38 {
                    let j: i64 = i + 1;
                    while j < b && (load8(p + j) == 32 || load8(p + j) == 9) { j = j + 1; }
                    let kl: i64 = sm_kwlen(p, b, j);
                    if kl > 0 {
                        sm_emit(p, seg, i);
                        let after: i64 = 0;
                        if sm_at(p, b, j, "then") == 1 { after = 1; }
                        if sm_at(p, b, j, "do") == 1 { after = 1; }
                        if sm_at(p, b, j, "else") == 1 { after = 1; }
                        if after == 1 {
                            # 关键字单独成段，其后内容继续按 ; 切
                            sm_emit(p, j, j + kl);
                            seg = j + kl;
                            i = j + kl - 1;
                        } else {
                            seg = j;
                        }
                    } else {
                        sm_emit(p, seg, i);
                        seg = j;
                    }
                }
            }
        }
        i = i + 1;
    }
    sm_emit(p, seg, b);
    return n0;
}

fn sm_split(src: i64, n: i64) -> i64 {
    SMN = 0;
    let i: i64 = 0;
    let st: i64 = 0;
    while 1 {
        let c: i64 = 0;
        if i < n { c = load8(src + i); }
        # 行尾是 `|` `||` `&&`（或单个 `&`）时是续行：不切段，把换行当空格吞掉
        if c == 10 && i < n {
            let qq: i64 = i - 1;
            while qq >= st && (load8(src + qq) == 32 || load8(src + qq) == 9 || load8(src + qq) == 13) { qq = qq - 1; }
            if qq >= st {
                let ec: i64 = load8(src + qq);
                if ec == 124 || ec == 38 {
                    # 续行后面是 `{` 块时不能并进来：块要作为独立段交给 sm_block
                    let nx: i64 = i + 1;
                    while nx < n && (load8(src + nx) == 32 || load8(src + nx) == 9) { nx = nx + 1; }
                    if nx < n && load8(src + nx) != 123 {
                        store8(src + i, 32);
                        i = i + 1;
                        continue;
                    }
                }
            }
        }
        if i >= n || c == 10 {
            let a: i64 = st;
            let b: i64 = i;
            while a < b && (load8(src + a) == 32 || load8(src + a) == 9) { a = a + 1; }
            while b > a && (load8(src + b - 1) == 32 || load8(src + b - 1) == 9 || load8(src + b - 1) == 13) { b = b - 1; }
            if b > a {
                let l2: i64 = sm_strip_hash(src + a, b - a);
                if l2 > 0 {
                    # `f() { echo x; }` 单行函数：解析期把头段和体拆开，保持段顺序
                    let hb: i64 = sm_func_head(src + a, 0, l2);
                    if hb >= 0 && hb + 1 < l2 {
                        sm_emit(src, a, a + hb + 1);
                        sm_lsplit(src, a + hb + 1, a + l2);
                    }
                    else if load8(src + a) == 40 {
                        # 单行子 shell `( cmd )`：剥出首尾括号，中间照常切段
                        let r: i64 = b - a - 1;
                        while r > 0 && (load8(src + a + r) == 32 || load8(src + a + r) == 9) { r = r - 1; }
                        if r > 0 && load8(src + a + r) == 41 {
                            sm_emit(src, a, a + 1);
                            sm_lsplit(src, a + 1, a + r);
                            sm_emit(src, a + r, a + r + 1);
                        } else {
                            sm_lsplit(src, a, a + l2);
                        }
                    }
                    else if load8(src + a) == 123 {
                        # 单行块 `{ cmd; }`
                        let r: i64 = b - a - 1;
                        while r > 0 && (load8(src + a + r) == 32 || load8(src + a + r) == 9) { r = r - 1; }
                        if r > 0 && load8(src + a + r) == 125 {
                            sm_emit(src, a, a + 1);
                            sm_lsplit(src, a + 1, a + r);
                            sm_emit(src, a + r, a + r + 1);
                        } else {
                            sm_emit(src, a, a + 1);
                            if a + 1 < b { sm_lsplit(src, a + 1, b); }
                        }
                    }
                    else if sm_first(src + a, l2, "case") == 1 {
                        let ino: i64 = sm_word_at(src + a, l2, "in", 0);
                        if ino >= 0 && ino + 2 < l2 {
                            sm_emit(src, a, a + ino + 2);
                            sm_lsplit(src, a + ino + 2, a + l2);
                        } else {
                            sm_lsplit(src, a, a + l2);
                        }
                    } else {
                        sm_lsplit(src, a, a + l2);
                    }
                }
            }
            if i >= n { return SMN; }
            st = i + 1;
        }
        i = i + 1;
    }
    return SMN;
}

fn sm_open(i: i64) -> i64 {
    let p: i64 = SMLN[i];
    let l: i64 = SMLL[i];
    if sm_first(p, l, "if") == 1 { return 1; }
    if sm_first(p, l, "while") == 1 { return 1; }
    if sm_first(p, l, "until") == 1 { return 1; }
    if sm_first(p, l, "for") == 1 { return 1; }
    if sm_first(p, l, "case") == 1 { return 1; }
    return 0;
}

fn sm_close(i: i64) -> i64 {
    let p: i64 = SMLN[i];
    let l: i64 = SMLL[i];
    if sm_first(p, l, "fi") == 1 { return 1; }
    if sm_first(p, l, "done") == 1 { return 1; }
    if sm_first(p, l, "esac") == 1 { return 1; }
    return 0;
}

# 从块首找到配对的 fi / done / esac
fn sm_match_end(i: i64) -> i64 {
    let d: i64 = 0;
    let j: i64 = i;
    while j < SMN {
        if sm_open(j) == 1 { d = d + 1; }
        if sm_close(j) == 1 { d = d - 1; }
        if d <= 0 { return j; }
        j = j + 1;
    }
    return SMN - 1;
}

# if/elif 之后同层级的 elif / else 行
fn sm_next_branch(cur: i64, end: i64) -> i64 {
    let d: i64 = 0;
    let j: i64 = cur + 1;
    while j < end {
        if sm_open(j) == 1 { d = d + 1; }
        else if sm_close(j) == 1 { d = d - 1; }
        else if d == 0 {
            let p: i64 = SMLN[j];
            let l: i64 = SMLL[j];
            if sm_first(p, l, "elif") == 1 { return j; }
            if sm_first(p, l, "else") == 1 { return j; }
        }
        j = j + 1;
    }
    return end;
}

fn name_char(c: i64) -> i64 {
    if c == 95 { return 1; }
    if c >= 48 && c <= 57 { return 1; }
    if c >= 65 && c <= 90 { return 1; }
    if c >= 97 && c <= 122 { return 1; }
    return 0;
}

# 段首是否为 `name() {`，是则返回 `{` 的位置
fn sm_func_head(p: i64, a: i64, b: i64) -> i64 {
    let i: i64 = a;
    if i >= b { return 0 - 1; }
    if name_char(load8(p + i)) == 0 { return 0 - 1; }
    while i < b && name_char(load8(p + i)) == 1 { i = i + 1; }
    while i < b && (load8(p + i) == 32 || load8(p + i) == 9) { i = i + 1; }
    if i >= b { return 0 - 1; }
    if load8(p + i) != 40 { return 0 - 1; }
    i = i + 1;
    while i < b && (load8(p + i) == 32 || load8(p + i) == 9) { i = i + 1; }
    if i >= b { return 0 - 1; }
    if load8(p + i) != 41 { return 0 - 1; }
    i = i + 1;
    while i < b && (load8(p + i) == 32 || load8(p + i) == 9) { i = i + 1; }
    if i >= b { return 0 - 2; }   # 函数头单独一行，`{` 在下一段
    if load8(p + i) != 123 { return 0 - 1; }
    return i;
}

fn sm_prefix_eq(t: i64, q: i64, l: i64) -> i64 {
    let i: i64 = 0;
    while i < l {
        if load8(t + i) != load8(q + i) { return 0; }
        i = i + 1;
    }
    if load8(t + l) != 0 { return 0; }
    return 1;
}

fn sm_find_func(t: i64) -> i64 {
    let k: i64 = 0;
    while k < FNN {
        if sm_prefix_eq(t, load64(&FNP + k * 8), load64(&FNL + k * 8)) == 1 { return k; }
        k = k + 1;
    }
    return 0 - 1;
}

fn sm_find_name(p: i64, l: i64) -> i64 {
    # p 是 `f() {` 段首，不是 0 结尾的名字，只能比前 l 个字节
    let k: i64 = 0;
    while k < FNN {
        if load64(&FNL + k * 8) == l {
            let q: i64 = load64(&FNP + k * 8);
            let i: i64 = 0;
            let eq: i64 = 1;
            while i < l {
                if load8(p + i) != load8(q + i) { eq = 0; i = l; }
                else { i = i + 1; }
            }
            if eq == 1 { return k; }
        }
        k = k + 1;
    }
    return 0 - 1;
}

# 把 ARGV 写进环境变量 "1".."9"（expand_into 的 $1..$9 走 env_get）
fn sm_args_export() -> i64 {
    let q: i64 = 0;
    while q < 9 {
        let b: i64 = &FB;
        store8(b, 48 + q + 1);
        store8(b + 1, 61);
        let nb2: i64 = 2;
        let a: i64 = load64(&ARGV + q * 8);
        if a != 0 {
            let t: i64 = 0;
            while load8(a + t) != 0 { store8(b + nb2, load8(a + t)); nb2 = nb2 + 1; t = t + 1; }
        }
        store8(b + nb2, 0);
        sh_setenv(b);
        q = q + 1;
    }
    return 0;
}

fn sm_call(fk: i64, n: i64) -> i64 {
    let dep: i64 = FCD;
    if dep >= 8 {
        print("msh: 函数嵌套超过 8 层
");
        LAST = 1;
        return 1;
    }
    # 备份外层行缓冲与分段表
    memcpy(&WSV + dep * 2048, &WB, 2048);
    let gq: i64 = 0;
    while gq < 16 {
        store64(&GSP + (dep * 16 + gq) * 8, load64(&SEGP + gq * 8));
        store64(&GSK + (dep * 16 + gq) * 8, load64(&SEGK + gq * 8));
        gq = gq + 1;
    }
    store64(&GSN + dep * 8, SEGAN);
    let base: i64 = dep * 10;
    store64(&FSV + base * 8, ARGC);
    let s: i64 = 1;
    while s <= 9 { store64(&FSV + (base + s) * 8, load64(&ARGV + (s - 1) * 8)); s = s + 1; }
    ARGC = n - 1;
    if ARGC > 9 { ARGC = 9; }
    let k: i64 = 0;
    while k < 9 {
        if k + 1 < n {
            let asrc: i64 = load64(&TOKS + (k + 1) * 8);
            let aslot: i64 = &AVS + (dep * 9 + k) * 256;
            let aq: i64 = 0;
            while load8(asrc + aq) != 0 && aq < 250 {
                store8(aslot + aq, load8(asrc + aq));
                aq = aq + 1;
            }
            store8(aslot + aq, 0);
            store64(&ARGV + k * 8, aslot);
        } else { store64(&ARGV + k * 8, 0); }
        k = k + 1;
    }
    sm_args_export();
    FCD = dep + 1;
    RETFLAG = 0;
    RETV = 0;
    sm_exec(load64(&FNS + fk * 8), load64(&FNE + fk * 8));
    FCD = dep;
    ARGC = load64(&FSV + base * 8);
    let s2: i64 = 1;
    while s2 <= 9 { store64(&ARGV + (s2 - 1) * 8, load64(&FSV + (base + s2) * 8)); s2 = s2 + 1; }
    sm_args_export();
    memcpy(&WB, &WSV + dep * 2048, 2048);
    let gq2: i64 = 0;
    while gq2 < 16 {
        store64(&SEGP + gq2 * 8, load64(&GSP + (dep * 16 + gq2) * 8));
        store64(&SEGK + gq2 * 8, load64(&GSK + (dep * 16 + gq2) * 8));
        gq2 = gq2 + 1;
    }
    SEGAN = load64(&GSN + dep * 8);
    if RETFLAG == 1 { LAST = RETV; RETFLAG = 0; }
    return LAST;
}

# 识别并登记函数定义；命中就把 SMNX 指到 `}` 之后
fn sm_func_def(i: i64) -> i64 {
    let p: i64 = SMLN[i];
    let l: i64 = SMLL[i];
    let hb: i64 = sm_func_head(p, 0, l);
    if hb == 0 - 1 { return 0; }
    if hb == 0 - 2 {
        # name() 单独一行 + 下一行 `{`（POSIX 允许），函数体从下一段开始
        if i + 1 >= SMN { return 0; }
        let np: i64 = load64(&SMLN + (i + 1) * 8);
        let nl: i64 = load64(&SMLL + (i + 1) * 8);
        let k2: i64 = 0;
        while k2 < nl && (load8(np + k2) == 32 || load8(np + k2) == 9) { k2 = k2 + 1; }
        if k2 >= nl { return 0; }
        if load8(np + k2) != 123 { return 0; }
        if k2 + 1 < nl { sm_lsplit(np, k2 + 1, nl); }
        hb = 0 - 3;
    }
    if hb >= 0 && hb + 1 < l { sm_lsplit(p, hb + 1, l); }
    let ni: i64 = 0;
    while ni < l && name_char(load8(p + ni)) == 1 { ni = ni + 1; }
    # hb=-3 表示 `{` 单独占一段（函数头另起一行），扫描要跳过这个 `{`
    let sj: i64 = i + 1;
    if hb == 0 - 3 { sj = i + 2; }
    let j: i64 = sj;
    let e: i64 = 0 - 1;
    # 函数体里可能还有 `{ ... }` 块，它的 `}` 不是函数结束，要按深度配对
    let bd: i64 = 0;
    while j < SMN && e < 0 {
        # 直接看段首字节：sm_first 的词边界规则对 `}` 这种单符号段不可靠
        let cj: i64 = load8(SMLN[j]);
        if cj == 123 { bd = bd + 1; }
        else if cj == 125 {
            if bd > 0 { bd = bd - 1; }
            else { e = j; }
        }
        if e < 0 { j = j + 1; }
    }
    if e < 0 { return 0; }
    let fk: i64 = sm_find_name(p, ni);
    if fk < 0 {
        if FNN >= 64 { return 0; }
        fk = FNN;
        FNN = FNN + 1;
    }
    store64(&FNP + fk * 8, p);
    store64(&FNL + fk * 8, ni);
    store64(&FNS + fk * 8, i + 1);
    store64(&FNE + fk * 8, e);
    SMNX = e + 1;
    return 1;
}

# `{ ... }` 命令组：段首 `{` 到配对的 `}`
fn sm_block_end(i: i64) -> i64 {
    let d: i64 = 0;
    let j: i64 = i;
    while j < SMN {
        let p: i64 = SMLN[j];
        let l: i64 = SMLL[j];
        if sm_first(p, l, "{") == 1 { d = d + 1; }
        else if sm_first(p, l, "}") == 1 {
            d = d - 1;
            if d <= 0 { return j; }
        }
        j = j + 1;
    }
    return SMN - 1;
}

# `( ... )` 子 shell：段首 `(` 到配对的 `)`
fn sm_paren_end(i: i64) -> i64 {
    let d: i64 = 0;
    let j: i64 = i;
    while j < SMN {
        let p: i64 = SMLN[j];
        let l: i64 = SMLL[j];
        if sm_first(p, l, "(") == 1 { d = d + 1; }
        else if sm_first(p, l, ")") == 1 {
            d = d - 1;
            if d <= 0 { return j; }
        }
        j = j + 1;
    }
    return SMN - 1;
}

# 块在当前 shell 里执行（变量能回流，和 bash 的 { } 一致）
fn sm_block(i: i64, upto: i64) -> i64 {
    let end: i64 = sm_block_end(i);
    sm_exec(i + 1, end);
    SMNX = end;
    return LAST;
}

# 子 shell：fork 出去，父进程拿退出码，变量不回流
fn sm_shell(i: i64, upto: i64) -> i64 {
    let end: i64 = sm_paren_end(i);
    if SH_OUTN > 0 { syscall(1, 1, SH_OUT, SH_OUTN, 0, 0, 0); SH_OUTN = 0; }
    let pid: i64 = sh_fork();
    if pid == 0 {
        sm_exec(i + 1, end);
        if SH_OUTN > 0 { syscall(1, 1, SH_OUT, SH_OUTN, 0, 0, 0); }
        sh_exit(LAST);
    }
    if pid > 0 { LAST = sh_wait(pid); }
    SMNX = end;
    return LAST;
}

# 重定向操作符前后补空格：`</dev/null` / `2>/tmp/x` 这种紧贴写法要先拆开，
# 否则分词器会把整个 `</dev/null` 当一个参数（真机上 `more </dev/null` 就是这样卡住的）
fn red_space(src: i64, dst: i64, l: i64) -> i64 {
    let q: i64 = 0;
    let w: i64 = 0;
    let sq: i64 = 0;
    let dq: i64 = 0;
    while q < l {
        let c: i64 = load8(src + q);
        if c == 39 && dq == 0 {
            sq = 1 - sq;
            store8(dst + w, c);
            w = w + 1;
            q = q + 1;
        } else if c == 34 && sq == 0 {
            dq = 1 - dq;
            store8(dst + w, c);
            w = w + 1;
            q = q + 1;
        } else if (c == 60 || c == 62) && sq == 0 && dq == 0 {
            let ins: i64 = 1;
            if w > 0 {
                let pv: i64 = load8(dst + w - 1);
                if pv == 32 || pv == 40 { ins = 0; }
                # `2>` / `1>&2` 里的数字是 fd 前缀，不能和操作符拆开
                if (pv == 48 || pv == 49 || pv == 50) && (w == 1 || load8(dst + w - 2) == 32) { ins = 0; }
            }
            if ins == 1 {
                store8(dst + w, 32);
                w = w + 1;
            }
            store8(dst + w, c);
            w = w + 1;
            if c == 62 && load8(src + q + 1) == 62 {
                store8(dst + w, 62);
                w = w + 1;
                q = q + 1;
            }
            if c == 62 && load8(src + q + 1) == 38 {
                store8(dst + w, 38);
                w = w + 1;
                q = q + 1;
                while load8(src + q + 1) >= 48 && load8(src + q + 1) <= 57 {
                    store8(dst + w, load8(src + q + 1));
                    w = w + 1;
                    q = q + 1;
                }
            } else {
                if load8(src + q + 1) != 32 && load8(src + q + 1) != 0 {
                    store8(dst + w, 32);
                    w = w + 1;
                }
            }
            q = q + 1;
        } else {
            store8(dst + w, c);
            w = w + 1;
            q = q + 1;
        }
    }
    store8(dst + w, 0);
    return w;
}

fn sm_run_line(i: i64) -> i64 {
    let p: i64 = SMLN[i];
    let l: i64 = SMLL[i];
    red_space(p, &WB, l);
    return run_line(&WB);
}

fn sm_run_text(p: i64) -> i64 {
    strcpy(&CND, p);
    return run_line(&CND);
}

fn sm_if(i: i64, upto: i64) -> i64 {
    let end: i64 = sm_match_end(i);
    let cur: i64 = i;
    let done: i64 = 0;
    while done == 0 {
        let p: i64 = SMLN[cur];
        let l: i64 = SMLL[cur];
        let is_elif: i64 = 0;
        let kw: i64 = "if";
        if sm_first(p, l, "elif") == 1 { kw = "elif"; is_elif = 1; }
        let of: i64 = sm_after(p, l, kw);
        let tof: i64 = sm_word_at(p, l, "then", of);
        let ce: i64 = l;
        if tof >= 0 { ce = tof; }
        sm_copy(&CND, p, of, ce);
        sm_run_text(&CND);
        let nb: i64 = sm_next_branch(cur, end);
        if LAST == 0 {
            sm_exec(cur + 1, nb);
            done = 1;
        } else {
            if nb < end && sm_first(SMLN[nb], SMLL[nb], "elif") == 1 {
                cur = nb;
            }
            else if nb < end && sm_first(SMLN[nb], SMLL[nb], "else") == 1 {
                sm_exec(nb + 1, end);
                done = 1;
            }
            else { done = 1; }
        }
    }
    SMNX = end;
    return LAST;
}

fn sm_while(i: i64, upto: i64, neg: i64) -> i64 {
    let end: i64 = sm_match_end(i);
    let p: i64 = SMLN[i];
    let l: i64 = SMLL[i];
    let kw: i64 = "while";
    if neg == 1 { kw = "until"; }
    let of: i64 = sm_after(p, l, kw);
    let dof: i64 = sm_word_at(p, l, "do", of);
    let ce: i64 = l;
    if dof >= 0 { ce = dof; }
    let run: i64 = 1;
    let cnt: i64 = 0;
    while run == 1 {
        # 条件必须每轮重拷：循环体里的 if/case 都会把 CND 当条件缓冲用，
        # 只拷一次的话第二轮拿到的就是上一次 if 的条件
        sm_copy(&CND, p, of, ce);
        sm_run_text(&CND);
        let ok: i64 = 0;
        if LAST == 0 { ok = 1; }
        if neg == 1 { ok = 1 - ok; }
        if ok == 0 { run = 0; }
        if run == 1 {
            sm_exec(i + 1, end);
            if BRKL > 0 { BRKL = BRKL - 1; run = 0; }
            if CNTL > 0 { CNTL = CNTL - 1; }
            cnt = cnt + 1;
            if cnt > 20000 {
                print("msh: 循环次数过多，已中断\n");
                run = 0;
            }
        }
    }
    SMNX = end;
    return LAST;
}

# case 的模式：a|b|*.txt 里任意一段命中即可（bash 也是按顺序第一个命中为准）
fn sm_pat_match(pat: i64, val: i64) -> i64 {
    let st: i64 = 0;
    let i: i64 = 0;
    let hit: i64 = 0;
    let l: i64 = strlen(pat);
    while i <= l {
        if i == l || load8(pat + i) == 124 {
            let j: i64 = 0;
            while j < i - st {
                store8(&CB2 + j, load8(pat + st + j));
                j = j + 1;
            }
            store8(&CB2 + j, 0);
            if strlen(&CB2) > 0 {
                # 只有命中才跳出；`a|b` 是或者关系，第一段不中要继续看第二段
                if fnmatch(&CB2, val) == 1 { hit = 1; i = l + 1; }
            }
            st = i + 1;
        }
        i = i + 1;
    }
    return hit;
}

fn sm_case(i: i64, upto: i64) -> i64 {
    let p: i64 = SMLN[i];
    let l: i64 = SMLL[i];
    let of: i64 = sm_after(p, l, "case");
    let ino: i64 = sm_word_at(p, l, "in", of);
    # 单行 case（`case 9 in 9) echo X ;; esac`）先把它展开成段，再找 esac
    if ino >= 0 && ino + 2 < l {
        sm_lsplit(p, ino + 2, l);
    }
    let end: i64 = sm_match_end(i);
    let ce: i64 = l;
    if ino >= 0 { ce = ino; }
    sm_copy(&CND, p, of, ce);
    expand_into(&CND, &CB);
    # `case "$x" in` 的引号要去掉，不然带引号的值永远匹配不上模式
    let cl: i64 = strlen(&CB);
    if cl >= 2 {
        if load8(&CB) == 34 && load8(&CB + cl - 1) == 34 {
            let qi: i64 = 0;
            while qi < cl - 2 { store8(&CB + qi, load8(&CB + qi + 1)); qi = qi + 1; }
            store8(&CB + qi, 0);
            cl = qi;
        }
    }
    # 单引号同理（检查两个字符，写成两层 if）
    if cl >= 2 {
        if load8(&CB) == 39 && load8(&CB + cl - 1) == 39 {
            let qi2: i64 = 0;
            while qi2 < cl - 2 { store8(&CB + qi2, load8(&CB + qi2 + 1)); qi2 = qi2 + 1; }
            store8(&CB + qi2, 0);
        }
    }
    let j: i64 = i + 1;
    let done: i64 = 0;
    while j < end && done == 0 {
        let q: i64 = SMLN[j];
        let ql: i64 = SMLL[j];
        let rp: i64 = 0 - 1;
        let k2: i64 = 0;
        let sqq: i64 = 0;
        let dqq: i64 = 0;
        while k2 < ql {
            let c2: i64 = load8(q + k2);
            if c2 == 39 { if dqq == 0 { sqq = 1 - sqq; } }
            else if c2 == 34 { if sqq == 0 { dqq = 1 - dqq; } }
            else if c2 == 41 && sqq == 0 && dqq == 0 { rp = k2; k2 = ql; }
            else { k2 = k2 + 1; }
        }
        if rp >= 0 {
            sm_copy(&PAT, q, 0, rp);
            let e0: i64 = j + 1;
            let own: i64 = 0;
            let d4: i64 = rp;
            while d4 + 1 < ql {
                if load8(q + d4) == 59 && load8(q + d4 + 1) == 59 { own = 1; d4 = ql; }
                else { d4 = d4 + 1; }
            }
            if own == 0 {
                let stop: i64 = 0;
                while e0 < end && stop == 0 {
                    if sm_at(SMLN[e0], SMLL[e0], 0, ";;") == 1 { stop = 1; }
                    else { e0 = e0 + 1; }
                }
            }
            if sm_pat_match(&PAT, &CB) == 1 {
                # 同行体也要走段表：`)` 之后可能还挂着嵌套 case/if/for，
                # 直接当一段文本跑会把 `1) case ... esac` 的首词当命令
                let n0: i64 = sm_lsplit(q, rp + 1, ql);
                if SMN > n0 { sm_exec(n0, SMN); }
                # 跨行体：`x)` 与 `;;` 之间还有若干段
                if own == 0 { sm_exec(j + 1, e0); }
                done = 1;
            } else {
                # own=1 时 e0 已指向下一分支首行；跨行体时 e0 停在 `;;` 段，要再跳一行
                if own == 1 { j = e0; } else { j = e0 + 1; }
            }
        } else {
            j = j + 1;
        }
    }
    SMNX = end;
    return LAST;
}

fn sm_for(i: i64, upto: i64) -> i64 {
    let end: i64 = sm_match_end(i);
    let p: i64 = SMLN[i];
    let l: i64 = SMLL[i];
    let dep: i64 = FVD;
    if dep >= 8 {
        print("msh: for 嵌套超过 8 层
");
        SMNX = end;
        return 1;
    }
    FVD = dep + 1;
    let lo: i64 = &FVT + dep * 512;
    let no: i64 = &FWT + dep * 128;
    let vb: i64 = &FVNT + dep * 64;
    let of: i64 = sm_after(p, l, "for");
    let ve: i64 = of;
    while ve < l && load8(p + ve) != 32 && load8(p + ve) != 9 && load8(p + ve) != 59 { ve = ve + 1; }
    memcpy(vb, p + of, ve - of);
    store8(vb + (ve - of), 0);
    let ino: i64 = sm_word_at(p, l, "in", ve);
    let dof: i64 = sm_word_at(p, l, "do", ve);
    let e2: i64 = l;
    if dof >= 0 { e2 = dof; }
    let ls: i64 = ve;
    if ino >= 0 { ls = ino + 2; }
    sm_copy(lo, p, ls, e2);
    # 列表要先展开再切词：`for v in $@` 不展开的话会把 "$@" 当成一个词
    let hs: i64 = 0;
    let hq: i64 = 0;
    while load8(lo + hq) != 0 {
        if load8(lo + hq) == 36 || load8(lo + hq) == 31 { hs = 1; }
        hq = hq + 1;
    }
    if hs == 1 {
        expand_into(lo, &NBF);
        strcpy(lo, &NBF);
    }
    let nv: i64 = 0;
    if strlen(lo) > 0 { nv = sh_split(lo, no); }
    if nv > 16 { nv = 16; }
    let k: i64 = 0;
    while k < nv {
        strcpy(&PB, vb);
        strcat(&PB, "=");
        strcat(&PB, load64(no + k * 8));
        sh_setenv(&PB);
        sm_exec(i + 1, end);
        # 本层只消耗一次 break/continue，剩下的层数留给外层循环
        if BRKL > 0 { BRKL = BRKL - 1; k = nv; }
        if CNTL > 0 { CNTL = CNTL - 1; }
        k = k + 1;
    }
    FVD = dep;
    SMNX = end;
    return LAST;
}

fn sm_exec(i0: i64, upto: i64) -> i64 {
    let i: i64 = i0;
    let run: i64 = 1;
    while i < upto && run == 1 {
        if RETFLAG == 1 { run = 0; }
        # break/continue 要冒泡出当前块：内层 sm_exec（if 体）停了还不够，
        # 外层这一层也得停，否则 if 后面的语句会照旧执行
        if BRKL > 0 { run = 0; }
        if CNTL > 0 { run = 0; }
        if run == 1 && sm_close(i) == 1 {
            SMNX = i;
            run = 0;
        }
        if run == 1 {
            let p: i64 = SMLN[i];
            let l: i64 = SMLL[i];
            if sm_func_def(i) == 1 { i = SMNX; }
            else if sm_first(p, l, "{") == 1 {
                # `A ||` / `A &&` 独占一行时，紧随的 `{ ... }` 是它的右操作数，按上一条状态决定跑不跑
                let runb: i64 = 1;
                if i > i0 {
                    let pi: i64 = i - 1;
                    let pp: i64 = load64(&SMLN + pi * 8);
                    let qb: i64 = load64(&SMLL + pi * 8) - 1;
                    while qb >= 0 && (load8(pp + qb) == 32 || load8(pp + qb) == 9) { qb = qb - 1; }
                    if qb >= 0 {
                        let ce: i64 = load8(pp + qb);
                        # `||` 的右操作数只在左边失败时执行；`&&` 只在左边成功时执行
                        if ce == 124 { if LAST == 0 { runb = 0; } }
                        else if ce == 38 { if LAST != 0 { runb = 0; } }
                    }
                }
                if runb == 1 { sm_block(i, upto); }
                i = SMNX + 1;
            }
            else if sm_first(p, l, "(") == 1 { sm_shell(i, upto); i = SMNX + 1; }
            else if sm_first(p, l, "break") == 1 {
                let of2: i64 = sm_after(p, l, "break");
                let bn: i64 = 1;
                if of2 < l { bn = atoi(p + of2); if bn < 1 { bn = 1; } }
                BRKL = bn;
                SMNX = i;
                run = 0;
            }
            else if sm_first(p, l, "continue") == 1 {
                let of3: i64 = sm_after(p, l, "continue");
                let cn2: i64 = 1;
                if of3 < l { cn2 = atoi(p + of3); if cn2 < 1 { cn2 = 1; } }
                CNTL = cn2;
                SMNX = i;
                run = 0;
            }
            else if sm_first(p, l, "return") == 1 {
                let of: i64 = sm_after(p, l, "return");
                let v: i64 = 0;
                let dig: i64 = 0;
                let q: i64 = of;
                while q < l && load8(p + q) >= 48 && load8(p + q) <= 57 { v = v * 10 + load8(p + q) - 48; dig = 1; q = q + 1; }
                if dig == 1 && q == l {
                    RETV = v;
                } else {
                    if of < l { sm_copy(&CND, p, of, l); sm_run_text(&CND); RETV = LAST; }
                    else { RETV = LAST; }
                }
                RETFLAG = 1;
                SMNX = i;
                run = 0;
            }
            else if sm_first(p, l, "if") == 1 { sm_if(i, upto); i = SMNX + 1; }
            else if sm_first(p, l, "while") == 1 { sm_while(i, upto, 0); i = SMNX + 1; }
            else if sm_first(p, l, "until") == 1 { sm_while(i, upto, 1); i = SMNX + 1; }
            else if sm_first(p, l, "for") == 1 { sm_for(i, upto); i = SMNX + 1; }
            else if sm_first(p, l, "case") == 1 { sm_case(i, upto); i = SMNX + 1; }
            else if sm_first(p, l, "then") == 1 { i = i + 1; }
            else if sm_first(p, l, "do") == 1 { i = i + 1; }
            else if sm_first(p, l, "else") == 1 { i = i + 1; }
            else if sm_first(p, l, "elif") == 1 { i = i + 1; }
            else { sm_run_line(i); i = i + 1; }
        }
    }
    return LAST;
}

fn read_line(dst: i64, cap: i64) -> i64 {
    let i: i64 = 0;
    while 1 {
        let one: [1] byte = 0;
        let r: i64 = syscall(0, 0, &one, 1, 0, 0, 0);
        if r <= 0 { return 0 - 1; }
        let c: i64 = load8(&one);
        if c == 10 { break; }
        if i < cap - 1 { store8(dst + i, c); i = i + 1; }
    }
    store8(dst + i, 0);
    return i;
}

var SR: [16384] byte = 0;
var EB: [16384] byte = 0;

# 从 /proc/self/environ 继承父进程环境（proot 注入的 HOME/PATH/TERM/TMPDIR/
# MOTOKO_* 都在里面）。msh 不链接 libc，拿不到 environ，只能自己读这块。
fn env_bootstrap() -> i64 {
    let fd: i64 = syscall(2, "/proc/self/environ", 0, 0, 0, 0);
    if fd < 0 { return 0 - 1; }
    let r: i64 = syscall(0, fd, &EB, 16000, 0, 0, 0);
    syscall(3, fd, 0, 0, 0, 0, 0);
    if r <= 0 { return 0 - 1; }
    store8(&EB + r, 0);
    let i: i64 = 0;
    let st: i64 = 0;
    while i <= r {
        if load8(&EB + i) == 0 {
            let hs: i64 = 0;
            let q: i64 = st;
            while q < i {
                if load8(&EB + q) == 61 { hs = 1; }
                q = q + 1;
            }
            if hs == 1 { sh_setenv(&EB + st); }
            st = i + 1;
        }
        i = i + 1;
    }
    return 0;
}

# 多行命令串：终端信封会把多行一次性交给 -lc
fn run_script(s: i64) -> i64 {
    SMB = s;
    let n: i64 = strlen(s);
    sm_split(s, n);
    SMNX = 0;
    sm_exec(0, SMN);
    if TRAPHAS == 1 {
        TRAPHAS = 0;
        let tr: i64 = &TRAPEX;
        run_script(tr);
    }
    return LAST;
}

fn run_file(p: i64) -> i64 {
    let fd: i64 = syscall(2, p, 0, 0, 0, 0);
    if fd < 0 { print("msh: cannot open "); print(p); print_nl(); return 1; }
    let n: i64 = syscall(0, fd, &SR, 16000, 0, 0, 0);
    syscall(3, fd, 0, 0, 0, 0, 0);
    if n <= 0 { return 1; }
    store8(&SR + n, 0);
    return run_script(&SR);
}

fn main() -> i64 {
    heap_init();
    SH_OUT = &OUT;
    env_bootstrap();
    sh_setenv("PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin");
    sh_setenv("HOME=/root");
    sh_setenv("SHELL=msh");
    sh_setenv("0=msh");
    let cw0: i64 = sh_getcwd();
    if cw0 != 0 {
        str_cat2(&PB, "PWD=", cw0);
        sh_setenv(&PB);
    }

    # msh --bash [args]：显式进 bash 兼容模式（不是系统本体）
    if argc() > 1 {
        if streq(argv(1), "--bash") == 1 { return exec_bash(argc()); }
    }

    # msh -c "cmd"：脚本模式，直接把一整行交给同一套解析
    if argc() == 2 {
        if load8(argv(1)) != 45 {
            str_cat2(&PB, "0=", argv(1));
            sh_setenv(&PB);
            return run_file(argv(1));
        }
    }

    if argc() > 2 {
        if streq(argv(1), "-c") == 1 { return run_script(argv(2)); }
        if streq(argv(1), "-lc") == 1 { login_env(); return run_script(argv(2)); }
        if streq(argv(1), "-l") == 1 {
            login_env();
            if argc() > 3 {
                if streq(argv(2), "-c") == 1 { return run_script(argv(3)); }
            }
        }
    }

    # 非交互：从 stdin 逐行执行（.sh 脚本走这条）
    if argc() == 1 && sh_isatty(0) == 0 {
        while read_line(&LINE, 1024) >= 0 {
            let t: i64 = trim(&LINE);
            if load8(t) == 0 { continue; }
            if load8(t) == 35 { continue; }
            run_line(t);
        }
        return LAST;
    }

    login_init();
    print("msh -- Motoko Shell（墨语言实现，不是 POSIX sh；POSIX 脚本请用 /bin/sh）\n");
    while 1 {
        print("\x1b[38;5;110m"); print("mo"); print("\x1b[0m$ ");
        if read_line(&LINE, 1024) < 0 {
            print("\n");
            sh_exit(0);
        }
        let t: i64 = trim(&LINE);
        if load8(t) == 0 { continue; }
        run_line(t);
    }
    return 0;
}
