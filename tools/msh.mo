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
    return 0;
}

# 按 * / ? 展开**最后一个**参数（够演示 glob 的实际用法）
fn try_glob(n: i64) -> i64 {
    if n < 1 { return n; }
    let pat: i64 = TOKS[n - 1];
    let has: i64 = 0;
    let i: i64 = 0;
    while load8(pat + i) != 0 {
        if load8(pat + i) == 42 { has = 1; }
        if load8(pat + i) == 63 { has = 1; }
        i = i + 1;
    }
    if has == 0 { return n; }
    # 拆目录：/tmp/mr.* → dir="/tmp" pat="mr.*"；mr.* → dir="."。
    # 旧实现只 dir_open(".")，所以带斜杠的通配一律 no match。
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
    let r0: i64 = dir_open(&dp);
    if r0 < 0 { return n; }
    let nm: [256] byte = 0;
    let tyv: [1] i64 = 0;
    let cnt: i64 = 0;
    let hit: [512] byte = 0;
    while dir_next(&nm, &tyv) == 1 {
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
            if cnt == 0 { store64(&TOKS + (n - 1) * 8, str_dup(&hit)); }
            else { if n < 63 { store64(&TOKS + n * 8, str_dup(&hit)); n = n + 1; } }
            cnt = cnt + 1;
        }
    }
    dir_close();
    if cnt == 0 { print("no match: "); print(pat); print_nl(); }
    return n;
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
            if c == 59 {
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
    let k: i64 = 0;
    let x: i64 = v;
    while x > 0 {
        store8(&XB + 8000 + k, 48 + (x % 10));
        x = x / 10;
        k = k + 1;
    }
    let i: i64 = 0;
    while i < k {
        store8(dst + i, load8(&XB + 8000 + (k - 1 - i)));
        i = i + 1;
    }
    store8(dst + k, 0);
    return k;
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
    let n: i64 = sh_expand(sh_split(line, &TOKS));
    if n == 0 { return 0; }

    let p: i64 = 0 - 1;
    let i: i64 = 0;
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
        return LAST;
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
        LAST = sh_redirect_out(&TOKS, path, app);
        return LAST;
    }

    if is_assign(TOKS[0]) == 1 {
        expand_into(TOKS[0], &AB);
        sh_setenv(&AB);
        LAST = 0;
        return 0;
    }

    # 通配要在 builtin 之前展开：bash 里 `echo *.txt` 也会展开，参数由 shell 负责，
    # 而 echo 是内建 —— 放后面等于内建永远看不到展开结果（真机口径）。
    n = try_glob(n);
    if builtin(n) == 1 { return LAST; }

    LAST = sh_run(&TOKS);
    if LAST == 127 { print("msh: command not found\n"); }
    else { if LAST == 126 { print("msh: cannot exec\n"); } }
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
    let i: i64 = 0;
    let ls: i64 = s;
    while 1 {
        let c: i64 = load8(s + i);
        if c == 10 || c == 0 {
            store8(s + i, 0);
            let t: i64 = trim(ls);
            if load8(t) != 0 { run_line(t); }
            if c == 0 { return LAST; }
            ls = s + i + 1;
        }
        i = i + 1;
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
        if load8(argv(1)) != 45 { return run_file(argv(1)); }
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
