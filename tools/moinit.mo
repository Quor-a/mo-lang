# moinit —— Motoko LTS init 层 v1：服务表 + fork/exec + 重启策略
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

var CFB: [2048] byte = 0;     # conf 正文
var LNB: [256] byte = 0;      # 当前行
var LL: i64 = 0;
var CL: i64 = 0;
var CI: i64 = 0;
var SEGOFF: [3] i64 = 0;
var SEGLEN: [3] i64 = 0;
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
var SACT: [16] i64 = 0;      # 1=应保持运行             # wait4 status（必须全局：局部会被优化掉）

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

fn split_segs() -> i64 {
    let i: i64 = 0;
    let k: i64 = 0;
    let st: i64 = 0;
    SEGOFF[0] = 0; SEGLEN[0] = 0;
    SEGOFF[1] = 0; SEGLEN[1] = 0;
    SEGOFF[2] = 0; SEGLEN[2] = 0;
    while i <= LL {
        let c: i64 = 124;      # 结尾当 '|'
        if i < LL { c = load8(&LNB + i); }
        if c == 124 {
            if k < 3 {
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

fn load_conf(path: i64) -> i64 {
    let n: i64 = read_file(path, &CFB, 2000);
    if n <= 0 { return 0; }
    CL = n;
    CI = 0;
    SN = 0;
    ALEN = 0;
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
                    SN = SN + 1;
                }
            }
        }
    }
    return SN;
}

fn svc_start(i: i64) -> i64 {
    let r: i64 = sh_fork();
    if r == 0 {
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
    svc_start(i);
    print("[init] 重启 pid=");
    print_i64(SPID[i]);
    print(" gen=");
    print_i64(SGEN[i]);
    print_nl();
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
    let cp: i64 = "/etc/motoko/services.conf";
    if argc() > 1 { cp = argv(1); }
    let n: i64 = load_conf(cp);
    print("[init] conf=");
    print(cp);
    print(" 服务=");
    print_i64(n);
    print_nl();
    if n == 0 {
        # init 是常驻角色：无服务表也要活着（否则调用方会当成"init 退出了"）。
        print("[init] 无服务表，空闲待命\n");
        while 1 { usleep(1000000); }
    }
    SACT[0] = 1; SACT[1] = 1; SACT[2] = 1; SACT[3] = 1;
    SACT[4] = 1; SACT[5] = 1; SACT[6] = 1; SACT[7] = 1;
    SACT[8] = 1; SACT[9] = 1; SACT[10] = 1; SACT[11] = 1;
    SACT[12] = 1; SACT[13] = 1; SACT[14] = 1; SACT[15] = 1;
    let i: i64 = 0;
    while i < n {
        let p: i64 = svc_start(i);
        print("[init] 启动 ");
        print(SOFF[i]);
        print(" pid=");
        print_i64(p);
        print_nl();
        i = i + 1;
    }
    while nactive() > 0 {
        # 阻塞 wait4(-1)：init 的常态是"睡在 wait 上，子进程退出即醒"。
        let pid: i64 = syscall(61, 0 - 1, &WST, 0, 0, 0, 0);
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
            if pid < 0 { return 0 - 1; }
        }
    }
    # 收尾：把还活着的子进程杀掉（v1 不区分信号策略）
    let j: i64 = 0;
    while j < SN {
        if SPID[j] > 0 { syscall(62, SPID[j], 15, 0, 0, 0, 0); }
        j = j + 1;
    }
    print("[init] 监督结束\n");
    return 0;
}
