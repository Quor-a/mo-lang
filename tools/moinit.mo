# moinit —— Motoko LTS init 层 v4：服务表 + services.d 目录 + fork/exec + 重启策略 + 控制面
#
# v0（tools/moinit-actor.mo）是 actor 监督树：同一进程内协程级服务。
# v1 换成真正的进程模型：每行 conf 拉起一个**子进程**，退出后按策略重启。
#
# conf 格式（| 分三段，段内空格分隔参数）：
#   /bin/sleep 30 | always | 500
#   /usr/bin/mux serve | onfail | 1000
#   /bin/echo hello | never  | 0
#
# policy: always / onfail / never；delay 单位毫秒（v1 只解析不睡眠，
# 重启上限 3 次兜底，防重启风暴）。
#
# 判据（真实跑过）：conf 驱动、子进程 PID 可查、崩溃后按 policy 重启且
# gen 递增、exec 失败不静默（子进程打日志后 127 退出）、重启超限放弃。
import "io.mo";
import "mem.mo";
import "fs.mo";
import "thread.mo";
import "sh.mo";
import "cstd.mo";

var CFB: [2048] byte = 0;     # conf 正文
var LNB: [256] byte = 0;      # 当前行
var LL: i64 = 0;
var CL: i64 = 0;
var CI: i64 = 0;
var SEGOFF: [4] i64 = 0;
var SEGLEN: [4] i64 = 0;
var ARGB: [4096] byte = 0;    # argv 字符串池
var ALEN: i64 = 0;
var APB: [128] i64 = 0;       # 每服务 8 个 argv 指针（0 结尾）

var SN: i64 = 0;
var SOFF: [16] i64 = 0;       # 程序路径在 ARGB 的偏移
var SPID: [16] i64 = 0;
var SPOL: [16] i64 = 0;       # 1=always 2=onfail 0=never
var SDLY: [16] i64 = 0;
var SGEN: [16] i64 = 0;
var SRC: [16] i64 = 0;        # 重启次数（上限 3）
var WST: i64 = 0;
var SACT: [16] i64 = 0;      # 1=应保持运行
var SAFT: [16] i64 = 0;      # after= 依赖串在 ARGB 的偏移（逗号分隔）
var SAFTL: [16] i64 = 0;     # 依赖串长度（0=无依赖）
var SBN: [16] i64 = 0;       # 程序 basename 在 ARGB 的偏移
var SBNL: [16] i64 = 0;      # basename 长度
var SGO: [16] i64 = 0;       # 本轮是否已启动（依赖排序用）
var OLDARG: [4096] byte = 0;  # reload 快照：旧 argv0 串
var OLDOFF: [16] i64 = 0;     # 旧 argv 在 OLDARG 的偏移
var OLDLEN: [16] i64 = 0;     # 旧 argv 总长度（含结束 0）
var OSPID: [16] i64 = 0;      # 旧 pid
var OSGEN: [16] i64 = 0;      # 旧 gen
var OSRC: [16] i64 = 0;       # 旧重启计数
var OUSED: [16] i64 = 0;      # 旧服务已被新表认领
var RELOAD: i64 = 0;         # SIGHUP 置位
var STOP: i64 = 0;           # SIGTERM/SIGINT 置位
var CFP: i64 = 0;            # 当前服务表路径
var SBUF: [1024] byte = 0;   # 状态文件内容（/var/run/motoko/sv.tsv）
var SL: i64 = 0;
var LP: [160] byte = 0;
var LOGD: i64 = 0;          # 日志根（/var/log/motoko 或回退 /tmp/motoko）
var STATP: i64 = 0;         # 状态文件路径（/var/run/motoko/sv.tsv 或回退 /tmp）
var SDIR: i64 = 0;          # 运行目录（init.pid / init.log 落这里）
var PB: [160] byte = 0;     # 路径拼接缓冲
var PIB: [24] byte = 0;     # pid 十进制串
var NBD: [24] byte = 0;     # 数字反转暂存
var NB: [24] byte = 0;             # wait4 status（必须全局：局部会被优化掉）

fn is_sp(c: i64) -> i64 {
    if c == 32 { return 1; }
    if c == 9 { return 1; }
    if c == 10 { return 1; }
    if c == 13 { return 1; }
    return 0;
}

fn skip_ws() -> i64 {
    while CI < CL {
        let c: i64 = load8(&CFB + CI);
        if c == 35 {
            while CI < CL {
                let d: i64 = load8(&CFB + CI);
                CI = CI + 1;
                if d == 10 { return 0; }
            }
            return 0;
        }
        if is_sp(c) == 0 { return 0; }
        CI = CI + 1;
    }
    return 0;
}

fn read_line() -> i64 {
    LL = 0;
    while CI < CL {
        let c: i64 = load8(&CFB + CI);
        CI = CI + 1;
        if c == 10 {
            store8(&LNB + LL, 0);
            return LL;
        }
        if LL < 250 {
            store8(&LNB + LL, c);
            LL = LL + 1;
        }
    }
    store8(&LNB + LL, 0);
    return LL;
}

fn tok_eq(off: i64, len: i64, cand: i64) -> i64 {
    let i: i64 = 0;
    while i < len {
        if load8(&ARGB + off + i) != load8(cand + i) { return 0; }
        i = i + 1;
    }
    if load8(cand + len) != 0 { return 0; }
    return 1;
}

fn deps_ok(i: i64) -> i64 {
    let l: i64 = SAFTL[i];
    if l <= 0 { return 1; }
    let o: i64 = SAFT[i];
    let st: i64 = 0;
    while st < l {
        let e: i64 = st;
        let stop: i64 = 0;
        while stop == 0 {
            if e >= l { stop = 1; } else {
                if load8(&ARGB + o + e) == 44 { stop = 1; } else { e = e + 1; }
            }
        }
        let fl: i64 = e - st;
        if fl > 0 {
            let j: i64 = 0;
            let found: i64 = 0 - 1;
            while j < SN {
                if fl == SBNL[j] {
                    if tok_eq(o + st, fl, SBN[j]) == 1 { found = j; }
                }
                j = j + 1;
            }
            if found >= 0 {
                if SGO[found] == 0 { return 0; }
            }
        }
        st = e + 1;
    }
    return 1;
}

fn split_segs() -> i64 {
    let i: i64 = 0;
    let k: i64 = 0;
    let st: i64 = 0;
    SEGOFF[0] = 0; SEGLEN[0] = 0;
    SEGOFF[1] = 0; SEGLEN[1] = 0;
    SEGOFF[2] = 0; SEGLEN[2] = 0;
    SEGOFF[3] = 0; SEGLEN[3] = 0;
    while i <= LL {
        let c: i64 = 124;      # 结尾当 '|'
        if i < LL { c = load8(&LNB + i); }
        if c == 124 {
            if k < 4 {
                SEGOFF[k] = st;
                SEGLEN[k] = i - st;
                st = i + 1;
                k = k + 1;
            }
        }
        i = i + 1;
    }
    return k;
}

# 把 seg0（cmdline）拆成 argv，写进 ARGB，指针写进 APB[slot*8..]
fn build_argv(slot: i64) -> i64 {
    let o: i64 = SEGOFF[0];
    let l: i64 = SEGLEN[0];

    let i: i64 = 0;
    let np: i64 = 0;
    while i < l {
        let c: i64 = load8(&LNB + o + i);
        if np >= 8 {
            i = l;
        } else {
            if is_sp(c) == 1 { i = i + 1; } else {
                store64(&APB + slot * 64 + np * 8, &ARGB + ALEN);
                np = np + 1;
                let stop: i64 = 0;
                let j: i64 = i;
                while stop == 0 {
                    if j < l {
                        let d: i64 = load8(&LNB + o + j);
                        if is_sp(d) == 1 { stop = 1; j = j + 1; } else {
                            store8(&ARGB + ALEN, d);
                            ALEN = ALEN + 1;
                            j = j + 1;
                        }
                    } else {
                        stop = 1;
                    }
                }
                i = j;
                store8(&ARGB + ALEN, 0);
                ALEN = ALEN + 1;
            }
        }
    }
    if np < 8 { store64(&APB + slot * 64 + np * 8, 0); }
    if np > 0 { SOFF[slot] = load64(&APB + slot * 64); }
    return np;
}

fn seg_int(k: i64) -> i64 {
    let o: i64 = SEGOFF[k];
    let l: i64 = SEGLEN[k];
    let i: i64 = 0;
    let v: i64 = 0;
    while i < l {
        let c: i64 = load8(&LNB + o + i);
        if c >= 48 { if c <= 57 { v = v * 10 + (c - 48); } }
        i = i + 1;
    }
    return v;
}

fn seg_policy(k: i64) -> i64 {
    let o: i64 = SEGOFF[k];
    let l: i64 = SEGLEN[k];
    let i: i64 = 0;
    let r: i64 = 2;            # 默认 onfail
    while i < l {
        let c: i64 = load8(&LNB + o + i);
        if c == 97 { r = 1; }      # always
        if c == 110 { r = 0; }     # never
        i = i + 1;
    }
    return r;
}

fn load_conf_at(path: i64, base: i64) -> i64 {
    let n: i64 = read_file(path, &CFB, 2000);
    if n <= 0 { return 0; }
    CL = n;
    CI = 0;
    # base==0 才是第一次加载：argv 池从头写；后续文件追加，不能清池
    if base == 0 { ALEN = 0; }
    SN = base;
    while 1 {
        skip_ws();
        if CI >= CL { return SN; }
        if SN >= 16 { return SN; }
        let n2: i64 = read_line();
        if n2 > 0 {
            let k: i64 = split_segs();
            if k > 0 {
                let na: i64 = build_argv(SN);
                if na > 0 {
                    SPOL[SN] = 2;
                    if k > 1 { SPOL[SN] = seg_policy(1); }
                    SDLY[SN] = 500;
                    if k > 2 {
                        let dl: i64 = seg_int(2);
                        if dl > 0 { SDLY[SN] = dl; }
                    }
                    SAFTL[SN] = 0;
                    if k > 3 {
                        let o3: i64 = SEGOFF[3];
                        let l3: i64 = SEGLEN[3];
                        # 段可能带前导空格，先跳过
                        let so3: i64 = o3;
                        let sl3: i64 = l3;
                        while sl3 > 0 {
                            if is_sp(load8(&LNB + so3)) == 1 { so3 = so3 + 1; sl3 = sl3 - 1; } else { sl3 = 0 - 1; }
                        }
                        if sl3 == 0 - 1 {
                            sl3 = l3 - (so3 - o3);
                            # 前缀 after=（6 字节：a f t e r =）
                            if sl3 > 6 {
                                if load8(&LNB + so3) == 97 && load8(&LNB + so3 + 1) == 102 &&
                                   load8(&LNB + so3 + 2) == 116 && load8(&LNB + so3 + 3) == 101 &&
                                   load8(&LNB + so3 + 4) == 114 && load8(&LNB + so3 + 5) == 61 {
                                    let rm: i64 = sl3 - 6;
                                    SAFT[SN] = ALEN;
                                    SAFTL[SN] = rm;
                                    let q: i64 = 0;
                                    while q < rm {
                                        store8(&ARGB + ALEN, load8(&LNB + so3 + 6 + q));
                                        ALEN = ALEN + 1;
                                        q = q + 1;
                                    }
                                }
                            }
                        }
                    }
                    # basename：argv0 最后一个 '/' 之后
                    let ao: i64 = SOFF[SN];      # 注意：SOFF 存的是绝对地址
                    let ap: i64 = 0;
                    let lb: i64 = ao;
                    while load8(ao + ap) != 0 {
                        if load8(ao + ap) == 47 { lb = ao + ap + 1; }
                        ap = ap + 1;
                    }
                    SBN[SN] = lb;
                    SBNL[SN] = ao + ap - lb;
                    SN = SN + 1;
                }
            }
        }
    }
    return SN;
}

var XDBUF: [2048] byte = 0;
var XDFD: i64 = 0;
var XDPOS: i64 = 0;
var XDLEN: i64 = 0;

fn nm_end(nm: i64) -> i64 {
    let i: i64 = 0;
    while load8(&XDBUF + nm + i) != 0 && i < 120 { i = i + 1; }
    return i;
}

fn is_conf(nm: i64, nl: i64) -> i64 {
    if nl > 5 {
        if load8(&XDBUF + nm + nl - 5) == 46 {
            if load8(&XDBUF + nm + nl - 4) == 99 {
                if load8(&XDBUF + nm + nl - 3) == 111 {
                    if load8(&XDBUF + nm + nl - 2) == 110 {
                        if load8(&XDBUF + nm + nl - 1) == 102 { return 1; }
                    }
                }
            }
        }
    }
    return 0;
}

fn join2(d: i64, nm: i64, nl: i64) -> i64 {
    let i: i64 = 0;
    let stop: i64 = 0;
    while stop == 0 {
        if i < 100 {
            let c: i64 = load8(d + i);
            if c == 0 { stop = 1; } else { store8(&PB + i, c); i = i + 1; }
        } else { stop = 1; }
    }
    store8(&PB + i, 47);
    i = i + 1;
    let j: i64 = 0;
    while j < nl && j < 100 { store8(&PB + i + j, load8(&XDBUF + nm + j)); j = j + 1; }
    store8(&PB + i + j, 0);
    return &PB;
}

fn load_dir_at(d: i64, base: i64) -> i64 {
    let f: i64 = syscall(2, d, 0, 0, 0, 0, 0);
    if f < 0 { return 0; }
    XDFD = f;
    XDPOS = 0;
    XDLEN = 0;
    SN = base;
    let stop: i64 = 0;
    while stop == 0 {
        if XDPOS >= XDLEN {
            XDLEN = syscall(217, XDFD, &XDBUF, 2048, 0, 0, 0);
            XDPOS = 0;
            if XDLEN <= 0 { stop = 1; }
        }
        if stop == 0 {
            let rec: i64 = load8(&XDBUF + XDPOS + 16) + load8(&XDBUF + XDPOS + 17) * 256;
            let nm: i64 = XDPOS + 19;
            let nl: i64 = nm_end(nm);
            XDPOS = XDPOS + rec;
            if nl > 0 {
                # 跳过 . / .. 与隐藏文件
                if load8(&XDBUF + nm) != 46 {
                    if is_conf(nm, nl) == 1 {
                        if SN < 16 { load_conf_at(join2(d, nm, nl), SN); }
                    }
                }
            }
        }
    }
    syscall(3, XDFD, 0, 0, 0, 0, 0);
    return SN - base;
}

fn load_all() -> i64 {
    let n: i64 = load_conf_at(CFP, 0);
    let m: i64 = load_dir_at("/etc/motoko/services.d", n);
    SN = n + m;
    return SN;
}

fn svc_start(i: i64) -> i64 {
    let r: i64 = sh_fork();
    if r == 0 {
        let lg: i64 = open_log(i);
        if lg >= 0 {
            syscall(33, lg, 1, 0, 0, 0, 0);
            syscall(33, lg, 2, 0, 0, 0, 0);
            syscall(3, lg, 0, 0, 0, 0, 0);
        }
        let ap: i64 = &APB + i * 64;
        sh_setenv("PATH=/usr/local/bin:/usr/bin:/bin");
        sh_setenv("HOME=/root");
        sh_setenv("MOTOKO=1");
        let ev: i64 = sh_envp();
        sh_execve(SOFF[i], ap, ev);
        print("[init] exec 失败: ");
        print(SOFF[i]);
        print_nl();
        sh_exit(127);
    }
    SPID[i] = r;
    SGEN[i] = SGEN[i] + 1;
    return r;
}

fn svc_start_keep(i: i64) -> i64 {
    SRC[i] = SRC[i] + 1;
    if SRC[i] > 3 {
        print("[init] 重启超限，放弃 ");
        print(SOFF[i]);
        print_nl();
        SACT[i] = 0;
        return 0 - 1;
    }
    if SDLY[i] > 0 { usleep(SDLY[i] * 1000); }   # 重启延迟真正生效（防风暴）
    svc_start(i);
    write_state();                            # 重启后立刻落盘，否则 status/restart 看到的还是旧 pid
    print("[init] 重启 pid=");
    print_i64(SPID[i]);
    print(" gen=");
    print_i64(SGEN[i]);
    print_nl();
    return 0;
}

fn on_hup() -> i64 { RELOAD = 1; return 0; }

fn on_term() -> i64 { STOP = 1; return 0; }

fn pid_itoa(addr: i64, v: i64) -> i64 {
    let n: i64 = 0;
    let x: i64 = v;
    if x == 0 { store8(addr, 48); return 1; }
    while x > 0 {
        store8(&NBD + n, 48 + (x % 10));
        x = x / 10;
        n = n + 1;
    }
    let i: i64 = 0;
    while i < n {
        store8(addr + i, load8(&NBD + (n - 1 - i)));
        i = i + 1;
    }
    return n;
}

fn cmp_str(a: i64, b: i64) -> i64 {
    let i: i64 = 0;
    let r: i64 = 1;
    let stop: i64 = 0;
    while stop == 0 {
        let x: i64 = load8(a + i);
        let y: i64 = load8(b + i);
        if x != y { r = 0; stop = 1; } else {
            if x == 0 { stop = 1; } else { i = i + 1; }
        }
    }
    return r;
}

fn pid_path() -> i64 {
    let i: i64 = 0;
    let stop: i64 = 0;
    while stop == 0 {
        if i < 120 {
            let c: i64 = load8(SDIR + i);
            if c == 0 { stop = 1; } else { store8(&PB + i, c); i = i + 1; }
        } else { stop = 1; }
    }
    store8(&PB + i + 0, 47);   store8(&PB + i + 1, 105);
    store8(&PB + i + 2, 110);  store8(&PB + i + 3, 105);
    store8(&PB + i + 4, 116);  store8(&PB + i + 5, 46);
    store8(&PB + i + 6, 112);  store8(&PB + i + 7, 105);
    store8(&PB + i + 8, 100);  store8(&PB + i + 9, 0);
    return &PB;
}

fn init_log_path() -> i64 {
    let i: i64 = 0;
    let stop: i64 = 0;
    while stop == 0 {
        if i < 120 {
            let c: i64 = load8(SDIR + i);
            if c == 0 { stop = 1; } else { store8(&PB + i, c); i = i + 1; }
        } else { stop = 1; }
    }
    store8(&PB + i + 0, 47);   store8(&PB + i + 1, 105);
    store8(&PB + i + 2, 110);  store8(&PB + i + 3, 105);
    store8(&PB + i + 4, 116);  store8(&PB + i + 5, 46);
    store8(&PB + i + 6, 108);  store8(&PB + i + 7, 111);
    store8(&PB + i + 8, 103);  store8(&PB + i + 9, 0);
    return &PB;
}

fn write_pid() -> i64 {
    let fd: i64 = fopen(pid_path(), 577, 420);
    if fd >= 0 {
        let n: i64 = pid_itoa(&PIB, syscall(39, 0, 0, 0, 0, 0, 0));
        store8(&PIB + n, 10);
        fwrite(fd, &PIB, n + 1);
        fclose(fd);
    }
    return 0;
}

fn unlink_pid() -> i64 {
    fs_rm(pid_path());
    return 0;
}

fn proc_alive(pid: i64) -> i64 {
    let t: [40] byte = 0;
    strcpy(&t, "/proc/");
    pid_itoa(&t + 6, pid);
    let fd: i64 = syscall(2, &t, 0, 0, 0, 0, 0);
    if fd >= 0 {
        syscall(3, fd, 0, 0, 0, 0, 0);
        return 1;
    }
    return 0;
}

fn init_existing() -> i64 {
    let n: i64 = read_file(pid_path(), &CFB, 2000);
    if n <= 0 { return 0; }
    let v: i64 = 0;
    let i: i64 = 0;
    while i < n {
        let c: i64 = load8(&CFB + i);
        if c >= 48 && c <= 57 { v = v * 10 + (c - 48); } else { if v > 0 { i = n; } }
        i = i + 1;
    }
    return v;
}

fn pid1_prep() -> i64 {
    # PID1 语义：umask 收紧 + 收养孤儿（非 PID1 场景靠 PR_SET_CHILD_SUBREAPER）
    syscall(95, 22, 0, 0, 0, 0, 0);
    syscall(157, 36, 1, 0, 0, 0, 0);
    let fd: i64 = syscall(2, "/proc/self/stat", 0, 0, 0, 0, 0);
    if fd >= 0 {
        syscall(3, fd, 0, 0, 0, 0, 0);
        print("[init] pid1: /proc 已就绪，subreaper=1\n");
        return 0;
    }
    # /proc 不可用（proot / 无 CAP_SYS_ADMIN）：尽力挂上，失败不影响宿主 init 职责
    syscall(83, "/proc", 493, 0, 0, 0, 0);
    if syscall(165, "proc", "/proc", "proc", 0, 0, 0) == 0 {
        print("[init] pid1: 挂载 /proc\n");
    } else {
        print("[init] pid1: /proc 不可挂载（proot/无权限），跳过\n");
    }
    syscall(83, "/dev/pts", 493, 0, 0, 0, 0);
    if syscall(165, "devpts", "/dev/pts", "devpts", 0, 0, 0) == 0 {
        print("[init] pid1: 挂载 /dev/pts\n");
    }
    return 0;
}

fn daemonize() -> i64 {
    let pid: i64 = sh_fork();
    if pid < 0 { return 0 - 1; }
    if pid > 0 { return 1; }                 # 父：交给调用方直接退出
    syscall(112, 0, 0, 0, 0, 0, 0);           # setsid
    let fd: i64 = fopen(init_log_path(), 1089, 420);
    if fd >= 0 {
        syscall(33, fd, 1, 0, 0, 0, 0);       # stdout → init.log
        syscall(33, fd, 2, 0, 0, 0, 0);       # stderr → init.log
    }
    return 0;
}

fn mkdirs() -> i64 {
    syscall(83, "/var/log", 493, 0, 0, 0, 0);
    syscall(83, "/var/log/motoko", 493, 0, 0, 0, 0);
    syscall(83, "/var/run", 493, 0, 0, 0, 0);
    syscall(83, "/var/run/motoko", 493, 0, 0, 0, 0);
    return 0;
}

fn sadd(s: i64) -> i64 {
    let i: i64 = 0;
    while 1 {
        let c: i64 = load8(s + i);
        if c == 0 { return 0; }
        if SL < 1000 {
            store8(&SBUF + SL, c);
            SL = SL + 1;
        }
        i = i + 1;
    }
    return 0;
}

fn napp(v: i64) -> i64 {
    let n: i64 = 0;
    let x: i64 = v;
    if x < 0 {
        if SL < 1000 { store8(&SBUF + SL, 45); SL = SL + 1; }
        x = 0 - x;
    }
    if x == 0 {
        if SL < 1000 { store8(&SBUF + SL, 48); SL = SL + 1; }
        return 0;
    }
    while x > 0 {
        store8(&NB + n, 48 + (x % 10));
        n = n + 1;
        x = x / 10;
    }
    while n > 0 {
        n = n - 1;
        if SL < 1000 { store8(&SBUF + SL, load8(&NB + n)); SL = SL + 1; }
    }
    return 0;
}

fn log_path(i: i64) -> i64 {
    let j: i64 = 0;
    while load8(LOGD + j) != 0 {
        store8(&LP + j, load8(LOGD + j));
        j = j + 1;
    }
    store8(&LP + j, 47);
    store8(&LP + j + 1, 115);
    store8(&LP + j + 2, 118);
    j = j + 3;
    let n: i64 = 0;
    let x: i64 = i;
    if x == 0 {
        store8(&LP + j, 48);
        j = j + 1;
    } else {
        while x > 0 {
            store8(&NB + n, 48 + (x % 10));
            n = n + 1;
            x = x / 10;
        }
        while n > 0 {
            n = n - 1;
            store8(&LP + j, load8(&NB + n));
            j = j + 1;
        }
    }
    store8(&LP + j, 46);
    store8(&LP + j + 1, 108);
    store8(&LP + j + 2, 111);
    store8(&LP + j + 3, 103);
    store8(&LP + j + 4, 0);
    return &LP;
}

fn open_log(i: i64) -> i64 {
    let lp: i64 = log_path(i);
    return fopen(lp, 1089, 420);      # O_WRONLY|O_CREAT|O_APPEND, 0644
}

fn write_state() -> i64 {
    SL = 0;
    let i: i64 = 0;
    while i < SN {
        napp(i);
        sadd("\t");
        napp(SPID[i]);
        sadd("\t");
        napp(SGEN[i]);
        sadd("\t");
        if SACT[i] == 1 { sadd("run"); } else { sadd("off"); }
        sadd("\t");
        sadd(SOFF[i]);
        sadd("\n");
        i = i + 1;
    }
    let fd: i64 = fopen(STATP, 577, 420);   # O_WRONLY|O_CREAT|O_TRUNC
    if fd >= 0 {
        fwrite(fd, &SBUF, SL);
        fclose(fd);
    }
    return 0;
}

fn stop_all() -> i64 {
    let i: i64 = 0;
    while i < SN {
        if SACT[i] == 1 { syscall(62, SPID[i], 15, 0, 0, 0, 0); }
        i = i + 1;
    }
    let t: i64 = 0;
    while t < 20 {
        let pid: i64 = syscall(61, 0 - 1, &WST, 1, 0, 0, 0);
        if pid > 0 { t = t + 1; } else {
            # 0 = 还有存货但没退出：睡 100ms 再等（最多 2 秒），<0 = ECHILD 直接收尾
            if pid == 0 { usleep(100000); t = t + 1; } else { t = 20; }
        }
    }
    i = 0;
    while i < SN {
        if SACT[i] == 1 { syscall(62, SPID[i], 9, 0, 0, 0, 0); SACT[i] = 0; }
        i = i + 1;
    }
    return 0;
}

fn argv_bytes(slot: i64) -> i64 {
    # 该服务 argv 在 ARGB 里是连续的 [argv0 .. 最后一个参数串]，返回总字节数（含末尾 0）
    let p: i64 = SOFF[slot];
    let np: i64 = 0;
    let st: i64 = 0;
    while st == 0 {
        if np >= 8 { st = 1; } else {
            if load64(&APB + slot * 64 + np * 8) == 0 { st = 1; } else { np = np + 1; }
        }
    }
    if np == 0 { return 0; }
    let lastp: i64 = load64(&APB + slot * 64 + (np - 1) * 8);
    let lastl: i64 = 0;
    while load8(lastp + lastl) != 0 { lastl = lastl + 1; }
    return lastp + lastl + 1 - p;
}

fn mem_eq(a: i64, b: i64, len: i64) -> i64 {
    let i: i64 = 0;
    while i < len {
        if load8(a + i) != load8(b + i) { return 0; }
        i = i + 1;
    }
    return 1;
}

fn cstr_eq(a: i64, b: i64) -> i64 {
    let i: i64 = 0;
    while 1 {
        let c: i64 = load8(a + i);
        let d: i64 = load8(b + i);
        if c != d { return 0; }
        if c == 0 { return 1; }
        i = i + 1;
    }
    return 0;
}

fn reload_all() -> i64 {
    print("[init] SIGHUP：增量重载（命令没变的服务继续跑，不打断）\n");
    # 1) 快照旧表（argv0 + pid/gen/重启计数）
    let osz: i64 = 0;
    let i: i64 = 0;
    while i < SN {
        OSPID[i] = SPID[i];
        OSGEN[i] = SGEN[i];
        OSRC[i] = SRC[i];
        OUSED[i] = 0;
        OLDOFF[i] = osz;
        let p: i64 = SOFF[i];
        let al: i64 = argv_bytes(i);
        OLDLEN[i] = al;
        let q: i64 = 0;
        while q < al {
            store8(&OLDARG + osz, load8(p + q));
            osz = osz + 1;
            q = q + 1;
        }
        i = i + 1;
    }
    let oldN: i64 = SN;
    # 2) 读新表
    let n: i64 = load_all();
    i = 0;
    while i < 16 {
        SPID[i] = 0; SGEN[i] = 0; SRC[i] = 0; SACT[i] = 0; SGO[i] = 0;
        i = i + 1;
    }
    # 3) 新服务挨个认领同命令的旧服务（保留进程与 gen，不重启）
    let i2: i64 = 0;
    while i2 < n {
        let j2: i64 = 0;
        let hit: i64 = 0 - 1;
        let stop2: i64 = 0;
        while stop2 == 0 {
            if j2 >= oldN { stop2 = 1; } else {
                if OUSED[j2] == 0 {
                    if OLDLEN[j2] == argv_bytes(i2) {
                        if mem_eq(&OLDARG + OLDOFF[j2], SOFF[i2], OLDLEN[j2]) == 1 { hit = j2; stop2 = 1; } else { j2 = j2 + 1; }
                    } else { j2 = j2 + 1; }
                }
                else { j2 = j2 + 1; }
            }
        }
        if hit >= 0 {
            OUSED[hit] = 1;
            SPID[i2] = OSPID[hit];
            SGEN[i2] = OSGEN[hit];
            SRC[i2] = OSRC[hit];
            SACT[i2] = 1;
            SGO[i2] = 1;
            print("[init] 保留 ");
            print(SOFF[i2]);
            print(" pid=");
            print_i64(SPID[i2]);
            print_nl();
        }
        i2 = i2 + 1;
    }
    # 4) 新表里没有的旧服务：停
    let j3: i64 = 0;
    while j3 < oldN {
        if OUSED[j3] == 0 {
            if OSPID[j3] > 0 {
                print("[init] 停止 ");
                print(" pid=");
                print_i64(OSPID[j3]);
                print_nl();
                syscall(62, OSPID[j3], 15, 0, 0, 0, 0);
            }
        }
        j3 = j3 + 1;
    }
    # 5) 新增/变化的按依赖多轮启动
    let dn: i64 = 0;
    let c0: i64 = 0;
    while c0 < n {
        if SGO[c0] == 1 { dn = dn + 1; SACT[c0] = 1; }
        c0 = c0 + 1;
    }
    while dn < n {
        let prog: i64 = 0;
        let ix: i64 = 0;
        while ix < n {
            if SGO[ix] == 0 {
                if deps_ok(ix) == 1 {
                    SACT[ix] = 1;
                    let pk: i64 = svc_start(ix);
                    print("[init] 启动 ");
                    print(SOFF[ix]);
                    print(" pid=");
                    print_i64(pk);
                    print_nl();
                    SGO[ix] = 1;
                    dn = dn + 1;
                    prog = 1;
                }
            }
            ix = ix + 1;
        }
        if prog == 0 { dn = n; }
    }
    write_state();
    return 0;
}

fn nactive() -> i64 {
    let i: i64 = 0;
    let n: i64 = 0;
    while i < SN {
        if SACT[i] == 1 { n = n + 1; }
        i = i + 1;
    }
    return n;
}

fn find_pid(pid: i64) -> i64 {
    let i: i64 = 0;
    while i < SN {
        if SPID[i] == pid { return i; }
        i = i + 1;
    }
    return 0 - 1;
}

fn main() -> i64 {
    heap_init();
    mkdirs();
    LOGD = "/var/log/motoko";
    STATP = "/var/run/motoko/sv.tsv";
    SDIR = "/var/run/motoko";
    let probe: i64 = fopen("/var/log/motoko/.probe", 577, 420);
    if probe < 0 {
        # 非 root 或只读 /var：回退到 /tmp，但仍按同一套格式写，便于真机对比
        syscall(83, "/tmp/motoko", 493, 0, 0, 0, 0);
        LOGD = "/tmp/motoko";
        STATP = "/tmp/motoko-sv.tsv";
        SDIR = "/tmp/motoko";
    } else {
        fclose(probe);
        fs_rm("/var/log/motoko/.probe");
    }
    pid1_prep();
    signal(1, &on_hup);
    signal(15, &on_term);
    signal(2, &on_term);
    let cp: i64 = "/etc/motoko/services.conf";
    let ai: i64 = 1;
    let dm: i64 = 0;
    if argc() > 1 {
        if cmp_str(argv(1), "--daemon") == 1 { dm = 1; ai = 2; }
    }
    if argc() > ai { cp = argv(ai); }
    CFP = cp;
    # 单实例：同一运行目录只允许一个 init（两个实例会互相覆盖 state/pid/服务进程）
    let ex: i64 = init_existing();
    if ex > 0 {
        if ex != syscall(39, 0, 0, 0, 0, 0, 0) {
            if proc_alive(ex) == 1 {
                print("[init] 已有实例 pid=");
                print_i64(ex);
                print(" 在跑，拒绝重复启动（先 motoko init stop）\n");
                return 1;
            }
        }
    }
    if dm == 1 {
        let r: i64 = daemonize();
        if r == 1 { return 0; }
        if r < 0 { print("[init] daemon fork 失败\n"); return 1; }
    }
    write_pid();
    let n: i64 = load_all();
    print("[init] conf=");
    print(cp);
    print(" + services.d 服务=");
    print_i64(n);
    print_nl();
    if n == 0 {
        # init 是常驻角色：无服务表也要活着（否则调用方会当成"init 退出了"）。
        print("[init] 无服务表，空闲待命（继续回收孤儿）\n");
        while STOP == 0 {
            syscall(61, 0 - 1, &WST, 1, 0, 0, 0);   # wait4 WNOHANG：收孤儿，防僵尸
            usleep(500000);
        }
        print("[init] 收到停止信号，退出\n");
        unlink_pid();
        return 0;
    }
    SACT[0] = 1; SACT[1] = 1; SACT[2] = 1; SACT[3] = 1;
    SACT[4] = 1; SACT[5] = 1; SACT[6] = 1; SACT[7] = 1;
    SACT[8] = 1; SACT[9] = 1; SACT[10] = 1; SACT[11] = 1;
    SACT[12] = 1; SACT[13] = 1; SACT[14] = 1; SACT[15] = 1;
    # 依赖排序启动：每轮只起依赖已就绪的服务，无进展则放弃（防环）
    let q0: i64 = 0;
    while q0 < 16 { SGO[q0] = 0; q0 = q0 + 1; }
    let done0: i64 = 0;
    let rd: i64 = 0;
    while done0 < n {
        let prog: i64 = 0;
        let ix: i64 = 0;
        while ix < n {
            if SGO[ix] == 0 {
                if deps_ok(ix) == 1 {
                    let p: i64 = svc_start(ix);
                    print("[init] 启动 ");
                    print(SOFF[ix]);
                    print(" pid=");
                    print_i64(p);
                    print_nl();
                    SGO[ix] = 1;
                    done0 = done0 + 1;
                    prog = 1;
                }
            }
            ix = ix + 1;
        }
        rd = rd + 1;
        if prog == 0 { done0 = n; }     # 依赖成环或缺失：剩下的不阻塞启动流程
    }
    write_state();
    # init 常驻：服务全部退出也要待命（否则 PID1 一退，整个系统就停），只在 STOP 后收尾
    while STOP == 0 {
        # 阻塞 wait4(-1)：init 的常态是"睡在 wait 上，子进程退出即醒"。
        let pid: i64 = syscall(61, 0 - 1, &WST, 0, 0, 0, 0);
        if pid == 0 - 4 {
            # 信号打断 wait：先看停，再看重载，都不是就重试
            if STOP == 1 { let q: i64 = 0; while q < 16 { SACT[q] = 0; q = q + 1; } }
            if RELOAD == 1 { RELOAD = 0; reload_all(); }
        } else {
        if pid > 0 {
            let k: i64 = find_pid(pid);
            if k >= 0 {
                let code: i64 = (WST >> 8) & 255;
                let sig: i64 = WST & 127;
                print("[init] 退出 ");
                print(SOFF[k]);
                print(" pid=");
                print_i64(pid);
                print(" code=");
                print_i64(code);
                print(" sig=");
                print_i64(sig);
                print(" gen=");
                print_i64(SGEN[k]);
                print_nl();
                write_state();
                if SPOL[k] == 1 {
                    svc_start_keep(k);
                } else {
                    if SPOL[k] == 2 {
                        if code != 0 { svc_start_keep(k); } else { SACT[k] = 0; }
                    } else {
                        SACT[k] = 0;
                    }
                }
            }
        } else {
            if pid == 0 - 10 { usleep(500000); }   # ECHILD：没有子进程了，待命
            else { if pid < 0 { return 0 - 1; } }
        }
        }
    }
    # 收尾：把还活着的子进程杀掉（v1 不区分信号策略）
    let j: i64 = 0;
    while j < SN {
        if SPID[j] > 0 { syscall(62, SPID[j], 15, 0, 0, 0, 0); }
        j = j + 1;
    }
    let z: i64 = 0;
    while z < 16 { SACT[z] = 0; z = z + 1; }
    write_state();                        # 收尾落盘：status 能看到 off
    print("[init] 监督结束\n");
    unlink_pid();
    return 0;
}
