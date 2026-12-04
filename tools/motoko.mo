# motoko —— Motoko LTS 系统入口（发行版本体，墨语言实现）
#
# 这是发行版本体从 bash 脚本迁到墨语言的第一块砖：
#   motoko info      系统身份（名称/版本/架构/存储/内存/已装包/init）
#   motoko version   单行版本
#   motoko service   init 拉起的服务：pid/gen/状态/命令/存活
#
# 数据来源只用两条路：/etc 下的纯文本 + 内核导出的 procfs/sysfs + 系统调用。
# 不 exec bash、不读 Ubuntu 的东西、不猜。
import "io.mo";
import "str.mo";
import "fs.mo";
import "dir.mo";
import "sh.mo";

var B: [8192] byte = 0;
var K: [512] byte = 0;
var U: [128] byte = 0;

# 在 "KEY=值" 形式的文本里取 KEY 的值到 K（去掉首尾引号与换行）。成功 1
fn conf_get(path: i64, k: i64) -> i64 {
    let n: i64 = read_file(path, &B, 8191);
    if n <= 0 { return 0; }
    let i: i64 = 0;
    while i < n {
        if i == 0 || load8(&B + i - 1) == 10 {
            let j: i64 = 0;
            while load8(k + j) != 0 {
                if load8(&B + i + j) != load8(k + j) { break; }
                j = j + 1;
            }
            if load8(k + j) == 0 && load8(&B + i + j) == 61 {
                let p: i64 = i + j + 1;
                if load8(&B + p) == 34 { p = p + 1; }
                let s: i64 = p;
                while load8(&B + p) != 10 && load8(&B + p) != 0 { p = p + 1; }
                let e: i64 = p;
                if e > s && load8(&B + e - 1) == 34 { e = e - 1; }
                memcpy(&K, &B + s, e - s);
                store8(&K + (e - s), 0);
                return 1;
            }
        }
        i = i + 1;
    }
    return 0;
}

fn kv(label: i64, v: i64) -> i64 {
    print("  ");
    print(label);
    print(" : ");
    print(v);
    print_nl();
    return 0;
}

# 按 key 读，读不到就给 fallback
fn kv_get(label: i64, path: i64, k: i64, fallback: i64) -> i64 {
    if conf_get(path, k) == 1 { kv(label, &K); } else { kv(label, fallback); }
    return 0;
}

fn count_lines(path: i64) -> i64 {
    let n: i64 = read_file(path, &B, 8191);
    if n <= 0 { return 0; }
    let c: i64 = 0;
    let i: i64 = 0;
    while i < n {
        if load8(&B + i) == 10 { c = c + 1; }
        i = i + 1;
    }
    if n > 0 && load8(&B + n - 1) != 10 { c = c + 1; }
    return c;
}

var F5: [5] i64 = 0;
var L5: [5] i64 = 0;

fn count_nl(buf: i64, n: i64) -> i64 {
    let c: i64 = 0;
    let i: i64 = 0;
    while i < n {
        if load8(buf + i) == 10 { c = c + 1; }
        i = i + 1;
    }
    if n > 0 && load8(buf + n - 1) != 10 { c = c + 1; }
    return c;
}

fn split_line(s: i64, e: i64) -> i64 {
    let seg: i64 = 0;
    let j: i64 = s;
    let k: i64 = 0;
    while k < 5 { F5[k] = s; L5[k] = 0; k = k + 1; }
    while j < e {
        if load8(&B + j) == 9 {
            seg = seg + 1;
            if seg < 5 { F5[seg] = j + 1; L5[seg] = 0; }
        } else {
            if seg < 5 { L5[seg] = L5[seg] + 1; }
        }
        j = j + 1;
    }
    return 0;
}

fn num_from(buf: i64, n: i64) -> i64 {
    let i: i64 = 0;
    let v: i64 = 0;
    let stop: i64 = 0;
    while i < n {
        if stop == 1 { } else {
            let c: i64 = load8(buf + i);
            if c >= 48 && c <= 57 { v = v * 10 + (c - 48); } else {
                if v > 0 { stop = 1; }
            }
        }
        i = i + 1;
    }
    return v;
}

fn init_pid() -> i64 {
    let n: i64 = read_file("/var/run/motoko/init.pid", &B, 8191);
    if n > 0 { return num_from(&B, n); }
    let m: i64 = read_file("/tmp/motoko/init.pid", &B, 8191);
    if m > 0 { return num_from(&B, m); }
    return 0 - 1;
}

fn state_path() -> i64 {
    let n: i64 = read_file("/var/run/motoko/sv.tsv", &B, 8191);
    if n > 0 { return "/var/run/motoko/sv.tsv"; }
    let m: i64 = read_file("/tmp/motoko-sv.tsv", &B, 8191);
    if m > 0 { return "/tmp/motoko-sv.tsv"; }
    return 0;
}

fn count_run(buf: i64, n: i64) -> i64 {
    let c: i64 = 0;
    let i: i64 = 0;
    while i + 4 < n {
        if load8(buf + i) == 9 && load8(buf + i + 1) == 114 && load8(buf + i + 2) == 117 && load8(buf + i + 3) == 110 && load8(buf + i + 4) == 9 { c = c + 1; }
        i = i + 1;
    }
    return c;
}

fn pseg(buf: i64, off: i64, len: i64) -> i64 {
    let z: i64 = 0;
    while z < len && z < 300 { store8(&K + z, load8(buf + off + z)); z = z + 1; }
    store8(&K + z, 0);
    print(&K);
    return 0;
}

fn is_alive(pid: i64) -> i64 {
    let pb: [96] byte = 0;
    store8(&pb + 0, 47);   store8(&pb + 1, 112);
    store8(&pb + 2, 114);  store8(&pb + 3, 111);
    store8(&pb + 4, 99);   store8(&pb + 5, 47);
    store8(&pb + 6, 0);
    strcat_i64(&pb, pid);
    return is_dir(&pb);
}

# 内存：/proc/meminfo 的 MemTotal / MemAvailable 换成 MB
fn meminfo_mb(k: i64) -> i64 {
    let n: i64 = read_file("/proc/meminfo", &B, 8191);
    if n <= 0 { return -1; }
    let i: i64 = 0;
    while i < n {
        if i == 0 || load8(&B + i - 1) == 10 {
            let j: i64 = 0;
            while load8(k + j) != 0 {
                if load8(&B + i + j) != load8(k + j) { break; }
                j = j + 1;
            }
            if load8(k + j) == 0 {
                let p: i64 = i + j;
                while load8(&B + p) == 32 { p = p + 1; }
                if load8(&B + p) == 58 {
                    p = p + 1;
                    while load8(&B + p) == 32 { p = p + 1; }
                    let v: i64 = 0;
                    while load8(&B + p) >= 48 && load8(&B + p) <= 57 {
                        v = v * 10 + (load8(&B + p) - 48);
                        p = p + 1;
                    }
                    return v / 1024;   # kB -> MB
                }
            }
        }
        while i < n {
            if load8(&B + i) == 10 { i = i + 1; break; }
            i = i + 1;
        }
    }
    return -1;
}

# 读一个文件的第一行到 dst（去换行）。成功 1
fn proc_line(path: i64, dst: i64, cap: i64) -> i64 {
    let n: i64 = read_file(path, &B, 8191);
    if n <= 0 { return 0; }
    let i: i64 = 0;
    while i < n && load8(&B + i) != 10 {
        store8(dst + i, load8(&B + i));
        i = i + 1;
    }
    store8(dst + i, 0);
    if i == 0 { return 0; }
    return 1;
}

# 架构：/proc/version 里找 aarch64 / x86_64 字样。成功 1，结果写 K
var V: [512] byte = 0;
fn proc_arch() -> i64 {
    let n: i64 = read_file("/proc/version", &V, 511);
    if n <= 0 { return 0; }
    store8(&V + n, 0);
    let i: i64 = 0;
    while i + 7 < n {
        if load8(&V + i) == 97 { # 'a' -> aarch64
            if memeq(&V + i, "aarch64", 7) == 1 { copy_k(&V + i, 7); return 1; }
        }
        if load8(&V + i) == 120 { # 'x' -> x86_64
            if memeq(&V + i, "x86_64", 6) == 1 { copy_k(&V + i, 6); return 1; }
        }
        if load8(&V + i) == 97 { # 'a' -> amd64 / arm64（proc/version 的真实写法）
            if memeq(&V + i, "amd64", 5) == 1 { copy_k(&V + i, 5); return 1; }
            if memeq(&V + i, "arm64", 5) == 1 { copy_k(&V + i, 5); return 1; }
        }
        i = i + 1;
    }
    return 0;
}

fn memeq(a: i64, b: i64, n: i64) -> i64 {
    let i: i64 = 0;
    while i < n {
        if load8(a + i) != load8(b + i) { return 0; }
        i = i + 1;
    }
    return 1;
}

fn copy_k(src: i64, n: i64) -> i64 {
    let i: i64 = 0;
    while i < n {
        store8(&K + i, load8(src + i));
        i = i + 1;
    }
    store8(&K + n, 0);
    return 0;
}

fn rd64le(p: i64, off: i64) -> i64 {
    let v: i64 = 0;
    let i: i64 = 7;
    while i >= 0 {
        v = v * 256 + load8(p + off + i);
        i = i - 1;
    }
    return v;
}

fn cmd_info() -> i64 {
    print("Motoko LTS");
    if conf_get("/etc/motoko/motoko.conf", "MOTOKO_VERSION") == 1 {
        print(" ");
        print(&K);
    }
    print_nl();
    kv_get("系统本体", "/etc/motoko/motoko.conf", "MOTOKO_BASE_NAME", "Motoko Bootstrap");
    if conf_get("/etc/motoko/motoko.conf", "MOTOKO_CODENAME") == 1 {
        print("  代号     : ");
        print(&K);
        print_nl();
    }
    kv_get("默认 shell", "/etc/os-release", "MOTOKO_SHELL", "msh");
    kv_get("包管理器", "/etc/os-release", "MOTOKO_PACKAGE_MANAGER", "motoko pkg");

    # 内核与架构都从 procfs 读：raw uname 的 syscall 号是 x86_64 硬编码，
    # 交叉到 aarch64 会静默失败（这就是为什么不能靠 uname_field）。
    if proc_line("/proc/sys/kernel/osrelease", &K, 256) == 1 { kv("内核", &K); }
    else { kv("内核", "(读不到 /proc/sys/kernel/osrelease)"); }
    let arch_code: i64 = proc_arch();
    if arch_code == 1 { kv("架构", &K); } else { kv("架构", "(未知)"); }

    let pk: i64 = count_lines("/usr/lib/motoko/packages.txt");
    print("  已装原生包 : ");
    print_i64(pk);
    print_nl();

    let ip: i64 = init_pid();
    if ip > 0 {
        print("  init     : 运行中 pid=");
        print_i64(ip);
        let sp: i64 = state_path();
        if sp != 0 {
            let sn: i64 = read_file(sp, &B, 8191);
            if sn > 0 {
                print("，服务 ");
                print_i64(count_run(&B, sn));
                print(" run / ");
                print_i64(count_nl(&B, sn));
                print(" 个");
            }
        }
        print_nl();
    } else {
        print("  init     : 未运行（motoko init start 启动）\n");
    }

    let mb: i64 = meminfo_mb("MemTotal");
    if mb >= 0 {
        print("  内存总量 : ");
        print_i64(mb);
        print(" MB，可用 ");
        print_i64(meminfo_mb("MemAvailable"));
        print(" MB\n");
    }

    let sb: [120] byte = 0;
    if syscall(137, "/", &sb, 0, 0, 0, 0) == 0 {
        let bs: i64 = rd64le(&sb, 8);
        let blocks: i64 = rd64le(&sb, 16);
        let bfree: i64 = rd64le(&sb, 24);
        print("  存储     : 已用 ");
        print_i64((blocks - bfree) * bs / 1048576);
        print(" MB / 共 ");
        print_i64(blocks * bs / 1048576);
        print(" MB\n");
    }
    return 0;
}

fn cmd_version() -> i64 {
    print("Motoko LTS ");
    if conf_get("/etc/motoko/motoko.conf", "MOTOKO_VERSION") == 1 { print(&K); }
    if proc_arch() == 1 { print(" ("); print(&K); print(")\n"); }
    # rootfs 实际打包版本由 build/pack-rootfs.sh 写进 /etc/motoko-version
    if doc_kv("/etc/motoko-version", "ROOTFS_VERSION", &DOCW) > 0 {
        print("rootfs 版本: "); print(&DOCW);
        if doc_kv("/etc/motoko-version", "BUILT_AT", &DOCW) > 0 { print("  构建: "); print(&DOCW); }
        print_nl();
    } else {
        print("rootfs 版本: 未标注（旧镜像或非打包运行）\n");
    }
    return 0;
}

fn cmd_service() -> i64 {
    # 顺序要紧：init_pid() 会读进 B，必须先取 pid，再读状态文件
    let ip: i64 = init_pid();
    let sp: i64 = state_path();
    if sp == 0 { print("没有状态文件：init 没跑过（用 motoko init start 启动）\n"); return 1; }
    let n: i64 = read_file(sp, &B, 8191);
    if n <= 0 { print("状态文件读不到\n"); return 1; }
    print("Motoko init");
    if ip > 0 { print("  pid="); print_i64(ip); } else { print("  （未运行；以下是最后一次落盘状态）"); }
    print_nl();
    print("  序号\tPID\tGEN\t状态\t命令\t存活\n");
    let i: i64 = 0;
    let ls: i64 = 0;
    while i <= n {
        if i == n || load8(&B + i) == 10 {
            if i > ls {
                split_line(ls, i);
                print("  ");
                pseg(&B, F5[0], L5[0]);
                print("\t");
                pseg(&B, F5[1], L5[1]);
                print("\t");
                pseg(&B, F5[2], L5[2]);
                print("\t");
                pseg(&B, F5[3], L5[3]);
                print("\t");
                pseg(&B, F5[4], L5[4]);
                print("\t");
                let pid: i64 = num_from(&B + F5[1], L5[1]);
                if is_alive(pid) == 1 { print("up"); } else { print("down"); }
                print_nl();
            }
            ls = i + 1;
        }
        i = i + 1;
    }
    return 0;
}


# ==========================================================================
#  init 控制面：由墨语言接管（此前是 bash 前端做的）
#  本段的每条命令都只用文件 + 系统调用，不 exec bash、不读外部工具输出。
# ==========================================================================
import "thread.mo";

var SB: [16384] byte = 0;      # 日志尾部
var NMB: [128] byte = 0;       # 名字/basename
var T1: [160] byte = 0;        # enable 三段
var T2: [160] byte = 0;
var T3: [160] byte = 0;
var AV: [4] i64 = 0;
var ENVP: [1] i64 = 0;

var STN: i64 = 0;
var S_IDX: [16] i64 = 0;
var S_PID: [16] i64 = 0;
var S_GEN: [16] i64 = 0;
var S_STO: [16] i64 = 0;
var S_STL: [16] i64 = 0;
var S_OFF: [16] i64 = 0;
var S_LEN: [16] i64 = 0;
var TG: [16] i64 = 0;          # restart 目标（行下标）
var TP: [16] i64 = 0;          # restart 目标的原 pid
var TN: i64 = 0;               # restart 目标数

fn kkill(pid: i64, sig: i64) -> i64 {
    return syscall(62, pid, sig, 0, 0, 0, 0);
}

# 只接受 always / onfail / never
fn pol_ok(s: i64) -> i64 {
    if strcmp(s, "always") == 0 { return 1; }
    if strcmp(s, "onfail") == 0 { return 1; }
    if strcmp(s, "never") == 0 { return 1; }
    return 0;
}

fn num_ok(s: i64) -> i64 {
    let n: i64 = strlen(s);
    if n == 0 { return 1; }
    let i: i64 = 0;
    while i < n {
        if is_digit(load8(s + i)) != 1 { return 0; }
        i = i + 1;
    }
    return 1;
}

# 读状态文件到 B 并解析成 S_* 表。0 成功
fn state_find() -> i64 {
    let sp: i64 = state_path();
    if sp == 0 { return 0 - 1; }
    let n: i64 = read_file(sp, &B, 8191);
    if n <= 0 { return 0 - 1; }
    let i: i64 = 0;
    let ls: i64 = 0;
    STN = 0;
    while i <= n {
        if i == n || load8(&B + i) == 10 {
            if i > ls {
                if STN < 16 {
                    split_line(ls, i);
                    S_IDX[STN] = num_from(&B + F5[0], L5[0]);
                    S_PID[STN] = num_from(&B + F5[1], L5[1]);
                    S_GEN[STN] = num_from(&B + F5[2], L5[2]);
                    S_STO[STN] = F5[3];
                    S_STL[STN] = L5[3];
                    S_OFF[STN] = F5[4];
                    S_LEN[STN] = L5[4];
                    STN = STN + 1;
                }
            }
            ls = i + 1;
        }
        i = i + 1;
    }
    return 0;
}

# key 命中第 i 行：序号（十进制字符串）或命令的程序 basename
fn match_key(key: i64, i: i64) -> i64 {
    let pb: [24] byte = 0;
    str_itoa_base(&pb, S_IDX[i], 10);
    if strcmp(key, &pb) == 0 { return 1; }
    let c: i64 = &B + S_OFF[i];
    let k: i64 = 0;
    let last: i64 = 0;
    while k < S_LEN[i] && load8(c + k) != 0 && load8(c + k) != 32 {
        if load8(c + k) == 47 { last = k + 1; }
        k = k + 1;
    }
    let z: i64 = 0;
    while last + z < k && z < 120 {
        store8(&NMB + z, load8(c + last + z));
        z = z + 1;
    }
    store8(&NMB + z, 0);
    if strcmp(key, &NMB) == 0 { return 1; }
    return 0;
}

fn cmd_init_status() -> i64 {
    let ip: i64 = init_pid();
    let alive: i64 = 0;
    if ip > 0 { if is_alive(ip) == 1 { alive = 1; } }
    if state_find() != 0 { print("没有状态文件：init 没跑过（motoko boot 或 motoko init start）\n"); return 1; }
    print("Motoko init");
    if alive == 1 { print("  pid="); print_i64(ip); print(" 运行中"); }
    else { print("  未运行（以下是最后一次落盘状态）"); }
    print_nl();
    print("  序号\tPID\tGEN\t状态\t命令\t存活\n");
    let i: i64 = 0;
    while i < STN {
        print("  "); print_i64(S_IDX[i]); print("\t");
        print_i64(S_PID[i]); print("\t");
        print_i64(S_GEN[i]); print("\t");
        pseg(&B, S_STO[i], S_STL[i]); print("\t");
        pseg(&B, S_OFF[i], S_LEN[i]); print("\t");
        if S_PID[i] > 0 { if is_alive(S_PID[i]) == 1 { print("up"); } else { print("down"); } }
        else { print("-"); }
        print_nl();
        i = i + 1;
    }
    return 0;
}

fn cmd_init_reload() -> i64 {
    let ip: i64 = init_pid();
    if ip <= 0 { print("init 未运行（找不到 init.pid）\n"); return 1; }
    if is_alive(ip) != 1 { print("init.pid 是残留（pid="); print_i64(ip); print(" 已不存在）\n"); return 1; }
    if kkill(ip, 1) != 0 { print("发送 SIGHUP 失败 pid="); print_i64(ip); print_nl(); return 1; }
    print("已向 init(pid "); print_i64(ip); print(") 发送 SIGHUP：增量重载（命令没变的不动）\n");
    return 0;
}

fn cmd_init_stop() -> i64 {
    let ip: i64 = init_pid();
    if ip <= 0 { print("init 未运行\n"); return 0; }
    if is_alive(ip) != 1 { print("init.pid 是残留（pid="); print_i64(ip); print(" 已不存在）\n"); return 0; }
    kkill(ip, 15);
    let w: i64 = 0;
    while w < 50 {
        if is_alive(ip) != 1 { print("init 已停止\n"); return 0; }
        usleep_safe(100000);
        w = w + 1;
    }
    print("init 未在 5 秒内退出 pid="); print_i64(ip); print_nl();
    return 1;
}

fn cmd_init_restart(ac: i64) -> i64 {
    if state_find() != 0 { print("没有状态文件（init 还没跑过）\n"); return 1; }
    TN = 0;
    if ac > 3 {
        let a: i64 = 3;
        while a < ac {
            let hit: i64 = 0 - 1;
            let i: i64 = 0;
            while i < STN {
                if match_key(argv(a), i) == 1 { hit = i; i = STN; } else { i = i + 1; }
            }
            if hit >= 0 {
                if S_PID[hit] > 0 {
                    if is_alive(S_PID[hit]) == 1 {
                        TG[TN] = hit; TP[TN] = S_PID[hit]; TN = TN + 1;
                    } else { print("服务 "); print(argv(a)); print(" 没在跑（pid 已不存在）\n"); }
                } else { print("服务 "); print(argv(a)); print(" 没在跑（pid=0）\n"); }
            } else { print("没有服务 "); print(argv(a)); print("（先 motoko init status 看序号/命令）\n"); }
            a = a + 1;
        }
    } else {
        let i: i64 = 0;
        while i < STN {
            if S_PID[i] > 0 {
                if is_alive(S_PID[i]) == 1 { TG[TN] = i; TP[TN] = S_PID[i]; TN = TN + 1; }
            }
            i = i + 1;
        }
    }
    if TN == 0 { print("没有正在运行的服务\n"); return 1; }
    let t: i64 = 0;
    while t < TN { kkill(TP[t], 15); t = t + 1; }
    print("已对 "); print_i64(TN); print(" 个服务发 SIGTERM（always/onfail 自动拉起，never 不会）\n");
    let w: i64 = 0;
    let done: i64 = 0;
    while w < 40 {
        if done == 1 { w = 40; } else {
            usleep_safe(100000);
            state_find();
            let ok2: i64 = 1;
            let t2: i64 = 0;
            while t2 < TN {
                let ix: i64 = TG[t2];
                if ix < STN { if S_PID[ix] == TP[t2] { ok2 = 0; } } else { ok2 = 0; }
                t2 = t2 + 1;
            }
            if ok2 == 1 { done = 1; }
            w = w + 1;
        }
    }
    let t3: i64 = 0;
    while t3 < TN {
        let ix3: i64 = TG[t3];
        if ix3 < STN {
            if S_PID[ix3] != TP[t3] {
                print("  ✔ 序号 "); print_i64(S_IDX[ix3]);
                print("  pid "); print_i64(TP[t3]); print(" → "); print_i64(S_PID[ix3]); print_nl();
            } else {
                print("  · 序号 "); print_i64(S_IDX[ix3]); print("  仍 pid="); print_i64(S_PID[ix3]);
                print("（never 策略不自动拉起；索引变化时 motoko init status 复核）\n");
            }
        } else { print("  · 目标已不在新表里（服务表被删改了）\n"); }
        t3 = t3 + 1;
    }
    return 0;
}

fn cmd_init_list() -> i64 {
    let d: i64 = "/etc/motoko/services.d";
    if is_dir(d) != 1 { print("没有启用的服务（"); print(d); print(" 不存在）\n"); return 0; }
    let fd: i64 = dir_open(d);
    if fd < 0 { print("打不开 "); print(d); print_nl(); return 1; }
    let c: i64 = 0;
    let ty: i64 = 0;
    while dir_next(&NMB, &ty) == 1 {
        if load8(&NMB) != 46 {
            if str_ends_with(&NMB, ".conf") == 1 {
                print("  "); print(&NMB); print_nl();
                c = c + 1;
            }
        }
    }
    dir_close();
    if c == 0 { print("  目录为空（"); print(d); print("）\n"); }
    else { print("  共 "); print_i64(c); print(" 个；改完 motoko init reload\n"); }
    return 0;
}

fn tail_into(path: i64, lines: i64) -> i64 {
    let fd: i64 = fopen(path, 0, 0);
    if fd < 0 { return 0 - 1; }
    let sz: i64 = fs_file_size(path);
    if sz > 8192 { syscall(8, fd, sz - 8192, 0, 0, 0, 0); }
    let n: i64 = fread(fd, &SB, 8191);
    fclose(fd);
    if n <= 0 { print("（空日志）\n"); return 0; }
    store8(&SB + n, 0);
    let nl: i64 = 0;
    let i: i64 = 0;
    while i < n { if load8(&SB + i) == 10 { nl = nl + 1; } i = i + 1; }
    let skip: i64 = nl - lines;
    if skip <= 0 { skip = 0; }
    let cnt: i64 = 0;
    let p: i64 = 0;
    let st: i64 = 0;
    while st == 0 {
        if p >= n { st = 1; } else {
            if cnt >= skip { st = 1; } else {
                if load8(&SB + p) == 10 { cnt = cnt + 1; }
                p = p + 1;
            }
        }
    }
    while p < n {
        let c2: i64 = load8(&SB + p);
        if c2 != 10 || p < n - 1 { }
        p = p + 1;
    }
    # 直接整段写出（含换行）
    let q: i64 = 0;
    let st2: i64 = 0;
    let sp2: i64 = 0;
    # 重新定位：第 skip 个换行之后
    q = 0; cnt = 0; st2 = 0;
    while st2 == 0 {
        if q >= n { st2 = 1; } else {
            if cnt >= skip { st2 = 1; } else {
                if load8(&SB + q) == 10 { cnt = cnt + 1; }
                q = q + 1;
            }
        }
    }
    sp2 = q;
    fwrite(1, &SB + sp2, n - sp2);
    return 0;
}

fn cmd_init_logs(key: i64, lines: i64) -> i64 {
    if state_find() != 0 { print("没有状态文件（init 还没跑过）\n"); return 1; }
    let hit: i64 = 0 - 1;
    let i: i64 = 0;
    while i < STN {
        if match_key(key, i) == 1 { hit = i; i = STN; } else { i = i + 1; }
    }
    if hit < 0 { print("没有服务 "); print(key); print_nl(); return 1; }
    let p1: [128] byte = 0;
    strcpy(&p1, "/var/log/motoko/sv");
    strcat_i64(&p1, S_IDX[hit]);
    strcat(&p1, ".log");
    if fs_file_exists(&p1) == 1 { return tail_into(&p1, lines); }
    let p2: [128] byte = 0;
    strcpy(&p2, "/tmp/motoko/sv");
    strcat_i64(&p2, S_IDX[hit]);
    strcat(&p2, ".log");
    if fs_file_exists(&p2) == 1 { return tail_into(&p2, lines); }
    print("没有日志：/var/log/motoko 与 /tmp/motoko 下都没有 sv");
    print_i64(S_IDX[hit]);
    print(".log\n");
    return 1;
}

fn cmd_boot() -> i64 {
    let ip: i64 = init_pid();
    if ip > 0 { if is_alive(ip) == 1 { print("init 已在运行 pid="); print_i64(ip); print_nl(); return 0; } }
    if fs_file_exists("/usr/lib/motoko/bin/moinit") != 1 { print("moinit 缺失：/usr/lib/motoko/bin/moinit\n"); return 1; }
    let svc: i64 = "/etc/motoko/services.conf";
    if fs_file_exists(svc) != 1 { print("[boot] 服务表不存在，init 将空闲待命\n"); }
    store64(&AV, "moinit");
    store64(&AV + 8, "--daemon");
    store64(&AV + 16, svc);
    store64(&AV + 24, 0);
    store64(&ENVP, 0);
    let pid: i64 = syscall(57, 0, 0, 0, 0, 0, 0);
    if pid == 0 {
        syscall(59, "/usr/lib/motoko/bin/moinit", &AV, &ENVP, 0, 0, 0);
        syscall(60, 127, 0, 0, 0, 0, 0);
    }
    let w: i64 = 0;
    while w < 40 {
        let p2: i64 = init_pid();
        if p2 > 0 { print("init 已启动 pid="); print_i64(p2); print("  服务表="); print(svc); print_nl(); return 0; }
        usleep_safe(100000);
        w = w + 1;
    }
    print("init 未能写出 init.pid（详见 /var/run/motoko/init.log 或 /tmp/motoko/init.log）\n");
    return 1;
}


# 写 /etc/motoko/services.d/<名>.conf。规格必须三段：程序 | 策略 | 延迟
fn trimbuf(b: i64) -> i64 {
    let n: i64 = strlen(b);
    let s: i64 = 0;
    let st: i64 = 0;
    while st == 0 {
        if s >= n { st = 1; } else {
            if is_space(load8(b + s)) == 1 { s = s + 1; } else { st = 1; }
        }
    }
    let e: i64 = n;
    let st2: i64 = 0;
    while st2 == 0 {
        if e <= s { st2 = 1; } else {
            if is_space(load8(b + e - 1)) == 1 { e = e - 1; } else { st2 = 1; }
        }
    }
    let i: i64 = 0;
    while s + i < e { store8(b + i, load8(b + s + i)); i = i + 1; }
    store8(b + i, 0);
    return b;
}

fn enable_core(name: i64, spec: i64, now: i64) -> i64 {
    # 注意：lib/str.mo 的 strchr 返回的是**偏移**，不是地址
    let p1: i64 = strchr(spec, 124);
    if p1 < 0 { print("规格必须是三段：程序 | 策略 | 延迟\n"); return 1; }
    let p2r: i64 = strchr(spec + p1 + 1, 124);
    if p2r < 0 { print("规格必须是三段：程序 | 策略 | 延迟\n"); return 1; }
    let p2: i64 = p1 + 1 + p2r;
    let n1: i64 = p1;
    if n1 >= 155 { print("第一段太长\n"); return 1; }
    let i: i64 = 0;
    while i < n1 { store8(&T1 + i, load8(spec + i)); i = i + 1; }
    store8(&T1 + n1, 0);
    let n2: i64 = p2 - (p1 + 1);
    if n2 >= 155 { print("第二段太长\n"); return 1; }
    i = 0;
    while i < n2 { store8(&T2 + i, load8(spec + p1 + 1 + i)); i = i + 1; }
    store8(&T2 + n2, 0);
    let e3: i64 = strlen(spec) - (p2 + 1);
    if e3 >= 155 { print("第三段太长\n"); return 1; }
    i = 0;
    while i <= e3 { store8(&T3 + i, load8(spec + p2 + 1 + i)); i = i + 1; }
    let q1: i64 = trimbuf(&T1);
    let q2: i64 = trimbuf(&T2);
    let q3: i64 = trimbuf(&T3);
    if load8(q1) == 0 { print("第一段（程序）不能为空\n"); return 1; }
    if pol_ok(q2) != 1 { print("第二段策略只能是 always / onfail / never（现在是「"); print(q2); print("」）\n"); return 1; }
    if num_ok(q3) != 1 { print("第三段延迟必须是非负整数毫秒（现在是「"); print(q3); print("」）\n"); return 1; }
    let dly: i64 = q3;
    if load8(dly) == 0 { strcpy(&T3, "0"); }
    let dp: [96] byte = 0;
    strcpy(&dp, "/etc/motoko/services.d");
    fs_mkdir_p(&dp);
    let fp: [160] byte = 0;
    strcpy(&fp, "/etc/motoko/services.d/");
    strcat(&fp, name);
    strcat(&fp, ".conf");
    let fd: i64 = fopen(&fp, 577, 420);
    if fd < 0 { print("写入失败："); print(&fp); print("（需要 root 且 /etc 可写）\n"); return 1; }
    fwrite(fd, q1, strlen(q1));
    fwrite(fd, " | ", 3);
    fwrite(fd, q2, strlen(q2));
    fwrite(fd, " | ", 3);
    if load8(dly) == 0 { fwrite(fd, "0", 1); } else { fwrite(fd, dly, strlen(dly)); }
    fwrite(fd, "\n", 1);
    fclose(fd);
    print("  规格："); print(q1); print(" | "); print(q2); print(" | ");
    if load8(dly) == 0 { print("0"); } else { print(dly); }
    print_nl();
    print("已启用 "); print(name); print("："); print(&fp); print_nl();
    if now == 1 {
        let ip: i64 = init_pid();
        if ip > 0 { if is_alive(ip) == 1 { kkill(ip, 1); print("  已通知 init(pid "); print_i64(ip); print(") 增量重载\n"); } else { print("  init 未运行；下次启动会自动包含该服务\n"); } }
        else { print("  init 未运行；下次启动会自动包含该服务\n"); }
    } else {
        print("  生效：motoko init reload（或加 --now 立即生效）\n");
    }
    return 0;
}

fn cmd_init_disable(name: i64, now: i64) -> i64 {
    let fp: [160] byte = 0;
    strcpy(&fp, "/etc/motoko/services.d/");
    strcat(&fp, name);
    strcat(&fp, ".conf");
    if fs_file_exists(&fp) != 1 { print("没有这个服务："); print(&fp); print_nl(); return 1; }
    fs_rm(&fp);
    if now == 1 {
        let ip: i64 = init_pid();
        if ip > 0 { if is_alive(ip) == 1 { kkill(ip, 1); print("已停用 "); print(name); print(" 并通知 init 增量重载（运行中的会被停掉）\n"); return 0; } }
    }
    print("已停用 "); print(name); print("（若在运行，motoko init reload 后消失）\n");
    return 0;
}

fn usage() -> i64 {
    print("用法：motoko <info|version|service|init|boot|doctor|linux|kernel|data|selinux>\n");
    print("  init status|reload|stop|restart [名|序号...]|list|enable <名> <规格>|disable <名>|logs <名|序号> [行]\n");
    return 0;
}


# ---------------------------------------------------------------- doctor
# 自检全部由墨语言完成：读文件、查 exec 位、试探可写。不 fork shell、不借 grep。
var DOCC: [1024] i64 = 0;
var DOCV: [1024] i64 = 0;
var DOCW: [1024] i64 = 0;
var DOCAV: [8] i64 = 0;
var DF: i64 = 0;        # doctor 未通过项计数（墨语言不支持函数内 var）

# 从 key=value 文本里取某个键的值，写进 ob（补 0），返回值长度；文件读不到返回 -1
fn doc_kv(path: i64, key: i64, ob: i64) -> i64 {
    let n: i64 = read_file(path, &DOCC, 1000);
    if n <= 0 { return 0 - 1; }
    let kl: i64 = strlen(key);
    let i: i64 = 0;
    while i < n {
        if i == 0 || load8(&DOCC + i - 1) == 10 {
            let j: i64 = 0;
            let m: i64 = 1;
            while j < kl {
                if load8(&DOCC + i + j) != load8(key + j) { m = 0; j = kl; } else { j = j + 1; }
            }
            if m == 1 {
                if load8(&DOCC + i + kl) == 61 {
                    let v0: i64 = i + kl + 1;
                    let vn: i64 = 0;
                    let st: i64 = 0;
                    while st == 0 {
                        if v0 + vn >= n { st = 1; } else {
                            if load8(&DOCC + v0 + vn) == 10 { st = 1; } else { vn = vn + 1; }
                        }
                    }
                    let q: i64 = 0;
                    while q < vn {
                        store8(ob + q, load8(&DOCC + v0 + q));
                        q = q + 1;
                    }
                    store8(ob + vn, 0);
                    return vn;
                }
            }
        }
        i = i + 1;
    }
    return 0;
}

fn file_has(path: i64, needle: i64) -> i64 {
    let n: i64 = read_file(path, &DOCC, 1000);
    if n <= 0 { return 0; }
    if strstr(&DOCC, needle) >= 0 { return 1; }
    return 0;
}

fn d_ok(lbl: i64) { print("  \x1b[32m✓\x1b[0m "); print(lbl); print("\n"); }
fn d_warn(lbl: i64) { print("  \x1b[33m!\x1b[0m "); print(lbl); print("\n"); }
fn d_bad(lbl: i64) { print("  \x1b[31m✗\x1b[0m "); print(lbl); print("\n"); }

fn cmd_doctor() -> i64 {
    DF = 0;
    print("\x1b[1mMotoko 自检\x1b[0m\n");

    let idl: i64 = doc_kv("/etc/os-release", "ID", &DOCV);
    if idl > 0 {
        if streq(&DOCV, "motoko") == 1 { d_ok("系统身份：ID=motoko"); }
        else { print("  \x1b[31m✗\x1b[0m 系统身份不是 motoko（ID="); print(&DOCV); print("）\n"); DF = DF + 1; }
    } else { d_bad("/etc/os-release 读不到 ID"); DF = DF + 1; }

    if sh_is_exec("/bin/msh") == 1 { d_ok("默认 shell msh 存在"); }
    else { d_bad("msh 缺失"); DF = DF + 1; }

    if sh_is_exec("/bin/bash") == 1 { d_ok("bash 兼容层存在"); }
    else { d_warn("bash 兼容层缺失"); }

    if sh_is_exec("/usr/bin/motoko") == 1 { d_ok("motoko 入口存在"); }
    else { d_bad("motoko 缺失"); DF = DF + 1; }

    let rn: i64 = doc_kv("/etc/motoko-version", "ROOTFS_VERSION", &DOCV);
    if rn > 0 {
        let bn: i64 = doc_kv("/etc/motoko-version", "BUILT_AT", &DOCW);
        print("  \x1b[32m✓\x1b[0m rootfs 版本："); print(&DOCV);
        print("（构建 ");
        if bn > 0 { print(&DOCW); } else { print("?"); }
        print("）\n");
    } else { d_warn("rootfs 未标注版本（/etc/motoko-version 缺失）"); }

    let ip: i64 = init_pid();
    if ip > 0 {
        if is_alive(ip) == 1 {
            print("  \x1b[32m✓\x1b[0m init 层运行中 pid="); print_i64(ip); print("\n");
        } else { d_warn("init.pid 是残留（进程已不在，motoko boot 可拉起）"); }
    } else { d_warn("init 层未运行（motoko boot 拉起）"); }

    if is_dir("/usr/lib/motoko/repo") == 1 { d_ok("原生包仓库存在"); }
    else { d_warn("原生包仓库为空"); }

    if sh_is_exec("/opt/compat/glibc/x86_64/ld-linux-x86-64.so.2") == 1 {
        d_ok("glibc 兼容运行库存在（x86_64）");
    } else {
        if sh_is_exec("/opt/compat/glibc/aarch64/ld-linux-aarch64.so.1") == 1 { d_ok("glibc 兼容运行库存在（aarch64）"); }
        else { d_warn("glibc 兼容运行库缺失"); }
    }

    if sh_is_exec("/usr/bin/mmk") == 1 {
        let hs: i64 = 0;
        if sh_is_exec("/opt/compat/mokernel/hello-static") == 1 { hs = 1; } else {
            if sh_is_exec("/opt/compat/mokernel/hello-static-pie") == 1 { hs = 2; }
        }
        if hs > 0 {
            store64(&DOCAV, "/usr/bin/mmk");
            if hs == 1 { store64(&DOCAV + 8, "/opt/compat/mokernel/hello-static"); }
            else { store64(&DOCAV + 8, "/opt/compat/mokernel/hello-static-pie"); }
            store64(&DOCAV + 16, 0);
            let w: i64 = sh_redirect_out(&DOCAV, "/dev/null", 0);
            let code: i64 = (w >> 8) & 255;
            if code == 0 { d_ok("MoKernel 用户态 ELF 执行器自检通过"); }
            else { d_warn("MoKernel 存在但自检未通过"); }
        } else { d_warn("MoKernel 存在但缺少 hello 自检样例"); }
    } else { d_warn("MoKernel 执行器未安装"); }

    if file_has("/etc/os-release", "ubuntu") == 1 { d_bad("系统身份仍含 ubuntu"); DF = DF + 1; }
    else {
        if file_has("/etc/os-release", "alpine") == 1 { d_bad("系统身份仍含 alpine"); DF = DF + 1; }
        else {
            if file_has("/etc/os-release", "debian") == 1 { d_bad("系统身份仍含 debian"); DF = DF + 1; }
            else { d_ok("系统身份不含 Ubuntu/Alpine/Debian"); }
        }
    }

    if is_dir("/sdcard") == 1 {
        let fd: i64 = fopen("/sdcard/.mo-doctor", 577, 420);
        if fd >= 0 {
            fclose(fd);
            fs_rm("/sdcard/.mo-doctor");
            d_ok("/sdcard 可写");
        } else { d_warn("/sdcard 只读"); }
    } else { d_warn("/sdcard 未挂载"); }

    if is_dir("/sys/kernel") == 1 { d_ok("Linux /sys 可读"); } else { d_warn("Linux /sys 不可读"); }

    if fs_file_exists("/dev/null") == 1 {
        let fd2: i64 = fopen("/dev/null", 1, 0);
        if fd2 >= 0 { fclose(fd2); d_ok("Linux /dev/null 可用"); } else { d_warn("Linux /dev/null 不可写"); }
    } else { d_warn("Linux /dev/null 不存在"); }

    print("\n");
    if DF == 0 { print("结论：Motoko 用户态健康。\n"); return 0; }
    print("结论："); print_i64(DF); print(" 项未通过。\n");
    return 1;
}


# ---------------------------------------------------------------- init deps
# 依赖表：读主表 + services.d，抽 basename 与 after=，给出依赖关系与拓扑启动顺序。
var DEPB: [4096] byte = 0;
var DTMP: [256] byte = 0;
var DTMP2: [160] byte = 0;
var DSD: [256] byte = 0;
var DSTY: [8] byte = 0;
var DFP: [512] byte = 0;
var DEPN: [640] byte = 0;      # 名字池
var DEPD: [1024] byte = 0;     # 依赖池
var DNO: [16] i64 = 0;
var DNL: [16] i64 = 0;
var DDO: [16] i64 = 0;
var DDL: [16] i64 = 0;
var DSRC: [16] i64 = 0;   # 0=主表 1=services.d（对齐 bash 的表序：主表在前）
var DNUM: i64 = 0;
var DPL: i64 = 0;
var DQL: i64 = 0;
var DONE: [16] i64 = 0;
var DRUN: i64 = 0;
var DPROG: i64 = 0;
var DSEEN: i64 = 0;

fn dep_add(nm: i64, ln: i64, dm: i64, dl: i64, src: i64) -> i64 {
    if ln <= 0 { return 0; }
    let k: i64 = 0;
    while k < DNUM {
        if DNL[k] == ln {
            let j: i64 = 0;
            let m: i64 = 1;
            while j < ln {
                if load8(nm + j) != load8(&DEPN + DNO[k] + j) { m = 0; j = ln; } else { j = j + 1; }
            }
            if m == 1 { return 0; }
        }
        k = k + 1;
    }
    if DNUM >= 16 { return 0; }
    DNO[DNUM] = DPL;
    DNL[DNUM] = ln;
    let i: i64 = 0;
    while i < ln {
        store8(&DEPN + DPL + i, load8(nm + i));
        i = i + 1;
    }
    store8(&DEPN + DPL + ln, 0);
    DPL = DPL + ln + 1;
    DDO[DNUM] = DQL;
    DDL[DNUM] = dl;
    DSRC[DNUM] = src;
    let q: i64 = 0;
    while q < dl {
        store8(&DEPD + DQL + q, load8(dm + q));
        q = q + 1;
    }
    store8(&DEPD + DQL + dl, 0);
    DQL = DQL + dl + 1;
    DNUM = DNUM + 1;
    return 0;
}

# 一行配置 → 一条服务记录
fn dep_line(p: i64, n: i64, src: i64) -> i64 {
    let i: i64 = 0;
    let sk: i64 = 0;
    while sk == 0 && i < n {
        if load8(p + i) == 32 { i = i + 1; } else {
            if load8(p + i) == 9 { i = i + 1; } else { sk = 1; }
        }
    }
    if i >= n { return 0; }
    if load8(p + i) == 35 { return 0; }
    let m: i64 = 0;
    while i < n {
        store8(&DTMP + m, load8(p + i));
        i = i + 1;
        m = m + 1;
        if m >= 250 { i = n; }
    }
    store8(&DTMP + m, 0);

    let pipe: i64 = strchr(&DTMP, 124);
    if pipe < 0 { pipe = m; }
    let e: i64 = 0;
    let st2: i64 = 0;
    while st2 == 0 && e < pipe {
        if load8(&DTMP + e) == 32 { st2 = 1; } else {
            if load8(&DTMP + e) == 9 { st2 = 1; } else { e = e + 1; }
        }
    }
    if e <= 0 { return 0; }
    let b: i64 = 0;
    let j: i64 = 0;
    while j < e {
        if load8(&DTMP + j) == 47 { b = j + 1; }
        j = j + 1;
    }
    let nl: i64 = e - b;
    let ao: i64 = strstr(&DTMP, "after=");
    let dl: i64 = 0;
    if ao >= 0 {
        let v0: i64 = ao + 6;
        let q: i64 = v0;
        let vn: i64 = 0;
        let end: i64 = 0;
        while end == 0 {
            if q >= m { end = 1; } else {
                if load8(&DTMP + q) == 124 { end = 1; } else {
                    if load8(&DTMP + q) != 32 && load8(&DTMP + q) != 9 {
                        store8(&DTMP2 + vn, load8(&DTMP + q));
                        vn = vn + 1;
                    }
                    q = q + 1;
                }
            }
        }
        store8(&DTMP2 + vn, 0);
        dl = vn;
    }
    dep_add(&DTMP + b, nl, &DTMP2, dl, src);
    return 0;
}

fn dep_file(path: i64, src: i64) -> i64 {
    let n: i64 = read_file(path, &DEPB, 4000);
    if n <= 0 { return 0; }
    let i: i64 = 0;
    let ls: i64 = 0;
    let end: i64 = 0;
    while end == 0 {
        if i >= n {
            if i > ls { dep_line(&DEPB + ls, i - ls, src); }
            end = 1;
        } else {
            if load8(&DEPB + i) == 10 {
                dep_line(&DEPB + ls, i - ls, src);
                ls = i + 1;
                i = i + 1;
            } else { i = i + 1; }
        }
    }
    return 0;
}

fn dep_done_seg(off: i64, ln: i64) -> i64 {
    let i: i64 = 0;
    while i < DNUM {
        if DONE[i] == 1 && DNL[i] == ln {
            let j: i64 = 0;
            let m: i64 = 1;
            while j < ln {
                if load8(&DEPD + off + j) != load8(&DEPN + DNO[i] + j) { m = 0; j = ln; } else { j = j + 1; }
            }
            if m == 1 { return 1; }
        }
        i = i + 1;
    }
    return 0;
}

fn dep_row(k: i64) -> i64 {
    let l: i64 = DNL[k];
    print(&DEPN + DNO[k]);
    let sp: i64 = 20 - l;
    if sp < 1 { sp = 1; }
    let s2: i64 = 0;
    while s2 < sp { print(" "); s2 = s2 + 1; }
    if DDL[k] == 0 { print("-\n"); } else { print(&DEPD + DDO[k]); print("\n"); }
    return 0;
}


var DSW: i64 = 0;

fn dep_cmp(a: i64, b: i64) -> i64 {
    if DSRC[a] < DSRC[b] { return 0 - 1; }
    if DSRC[a] > DSRC[b] { return 1; }
    let i: i64 = 0;
    let m: i64 = 0;
    let r: i64 = 0;
    while m == 0 && i < DNL[a] && i < DNL[b] {
        let x: i64 = load8(&DEPN + DNO[a] + i);
        let y: i64 = load8(&DEPN + DNO[b] + i);
        if x != y { if x < y { r = 0 - 1; } else { r = 1; } m = 1; } else { i = i + 1; }
    }
    if m == 0 {
        if DNL[a] < DNL[b] { r = 0 - 1; }
        if DNL[a] > DNL[b] { r = 1; }
    }
    return r;
}

fn dep_swap(i: i64, j: i64) -> i64 {
    DSW = DNO[i]; DNO[i] = DNO[j]; DNO[j] = DSW;
    DSW = DNL[i]; DNL[i] = DNL[j]; DNL[j] = DSW;
    DSW = DDO[i]; DDO[i] = DDO[j]; DDO[j] = DSW;
    DSW = DDL[i]; DDL[i] = DDL[j]; DDL[j] = DSW;
    DSW = DSRC[i]; DSRC[i] = DSRC[j]; DSRC[j] = DSW;
    return 0;
}

# 表按名字升序 —— 与 bash 版（services.d 走 glob 的字母序）对齐，输出可 diff
fn dep_sort() -> i64 {
    let i: i64 = 0;
    while i < DNUM {
        let j: i64 = i + 1;
        let mi: i64 = i;
        while j < DNUM {
            if dep_cmp(j, mi) < 0 { mi = j; }
            j = j + 1;
        }
        if mi != i { dep_swap(i, mi); }
        i = i + 1;
    }
    return 0;
}

fn cmd_init_deps() -> i64 {
    DNUM = 0; DPL = 0; DQL = 0;
    dep_file("/etc/motoko/services.conf", 0);
    let d: i64 = dir_open("/etc/motoko/services.d");
    if d >= 0 {
        let on: i64 = 0;
        while on == 0 {
            let r: i64 = dir_next(&DSD, &DSTY);
            if r <= 0 { on = 1; } else {
                if str_ends_with(&DSD, ".conf") == 1 {
                    strcpy(&DFP, "/etc/motoko/services.d/");
                    strcat(&DFP, &DSD);
                    dep_file(&DFP, 1);
                }
            }
        }
        dir_close();
    }
    if DNUM == 0 {
        print("没有服务（/etc/motoko/services.conf 与 /etc/motoko/services.d 都为空）\n");
        return 0;
    }
    dep_sort();
    print("服务                 依赖\n");
    let k: i64 = 0;
    while k < DNUM { dep_row(k); k = k + 1; }

    k = 0;
    while k < 16 { DONE[k] = 0; k = k + 1; }
    DRUN = 0; DPROG = 1; DSEEN = 0;
    print("启动顺序：");
    while DRUN < DNUM && DPROG == 1 {
        DPROG = 0;
        k = 0;
        while k < DNUM {
            if DONE[k] == 0 {
                let ok: i64 = 1;
                let dl: i64 = DDL[k];
                let q: i64 = 0;
                let ds: i64 = 0;
                let st: i64 = 0;
                while st == 0 {
                    if q >= dl {
                        if q > ds { if dep_done_seg(DDO[k] + ds, q - ds) == 0 { ok = 0; } }
                        st = 1;
                    } else {
                        if load8(&DEPD + DDO[k] + q) == 44 {
                            if q > ds { if dep_done_seg(DDO[k] + ds, q - ds) == 0 { ok = 0; } }
                            ds = q + 1;
                        }
                        q = q + 1;
                    }
                }
                if ok == 1 {
                    if DSEEN > 0 { print(" → "); }
                    print(&DEPN + DNO[k]);
                    DSEEN = DSEEN + 1;
                    DONE[k] = 1;
                    DRUN = DRUN + 1;
                    DPROG = 1;
                }
            }
            k = k + 1;
        }
    }
    print("\n");
    if DRUN < DNUM {
        print("不可达（依赖缺失或成环）：");
        k = 0;
        let f2: i64 = 0;
        while k < DNUM {
            if DONE[k] == 0 {
                if f2 > 0 { print(" "); }
                print(&DEPN + DNO[k]);
                f2 = f2 + 1;
            }
            k = k + 1;
        }
        print("\n");
    }
    return 0;
}


# ---------------------------------------------------------------- linux
# Linux 用户态虚拟环境的编排（原 bash 版靠 mkdir/test/grep，这里全是系统调用）
var LXF: i64 = 0;
var LXP: [512] byte = 0;

fn lx_probe(d: i64) -> i64 {
    if is_dir(d) == 0 { return 0; }
    strcpy(&LXP, d);
    strcat(&LXP, "/.mo-lx-probe");
    let fd: i64 = fopen(&LXP, 577, 420);
    if fd < 0 { return 0; }
    fclose(fd);
    fs_rm(&LXP);
    return 1;
}

fn lx_wr(path: i64, text: i64) -> i64 {
    if fs_file_exists(path) == 1 { return 0; }
    let fd: i64 = fopen(path, 577, 420);
    if fd < 0 { return 0 - 1; }
    fwrite(fd, text, strlen(text));
    fclose(fd);
    return 0;
}

fn lx_mkdirs() -> i64 {
    fs_mkdir_p("/etc"); fs_mkdir_p("/var"); fs_mkdir_p("/var/log"); fs_mkdir_p("/var/run");
    fs_mkdir_p("/run"); fs_mkdir_p("/home"); fs_mkdir_p("/srv"); fs_mkdir_p("/mnt");
    fs_mkdir_p("/media"); fs_mkdir_p("/opt"); fs_mkdir_p("/usr/local"); fs_mkdir_p("/tmp");
    fs_mkdir_p("/root"); fs_mkdir_p("/data"); fs_mkdir_p("/etc/motoko");
    return 0;
}

fn cmd_linux_status() -> i64 {
    print("\x1b[1mMotoko Linux 虚拟环境\x1b[0m\n");
    print("  身份   : 用户空间本身，不是 Android 虚拟环境\n");
    print("  rootfs : /（proot 路径/uid 映射，独立于 Android）\n");
    print("  内核   : ");
    if proc_line("/proc/sys/kernel/osrelease", &K, 250) == 1 { print(&K); } else { print("?"); }
    print("（共享 Android 内核；非虚拟机）\n");
    print("  /proc  : 已挂载（真实 Linux 内核视图）\n");
    print("  /sys   : 已挂载（真实 sysfs）\n");
    print("  /dev   : 已挂载（真实设备节点）\n");
    print("  /data  : ");
    if conf_get("/etc/motoko/linux.conf", "DATA") == 1 { print(&K); } else { print("/data"); }
    print("（Motoko 独立用户数据）\n");
    print("  shell  : ");
    if conf_get("/etc/motoko/linux.conf", "SHELL") == 1 { print(&K); }
    else {
        if conf_get("/etc/os-release", "MOTOKO_SHELL") == 1 { print(&K); } else { print("msh"); }
    }
    print("；包管理器：motoko pkg\n");
    print("  发行版 : ");
    if conf_get("/etc/os-release", "PRETTY_NAME") == 1 { print(&K); } else { print("?"); }
    print("\n  用途   : 运行 Linux 用户态程序；不运行 Android APK\n");
    return 0;
}

fn cmd_linux_doctor() -> i64 {
    LXF = 0;
    print("\x1b[1mLinux 虚拟环境自检\x1b[0m\n");
    if fs_file_exists("/proc/version") == 1 { d_ok("/proc 内核视图可读"); }
    else { d_bad("/proc 不可读"); LXF = LXF + 1; }
    if is_dir("/sys/kernel") == 1 { d_ok("/sys sysfs 可读"); }
    else { d_bad("/sys 不可读"); LXF = LXF + 1; }
    if fs_file_exists("/dev/null") == 1 { d_ok("/dev/null 是设备节点"); }
    else { d_bad("/dev/null 不是设备节点"); LXF = LXF + 1; }
    if lx_probe("/data") == 1 { d_ok("/data 可写（独立用户数据）"); }
    else { d_bad("/data 不可写"); LXF = LXF + 1; }
    if lx_probe("/root") == 1 { d_ok("/root 可写"); }
    else { d_bad("/root 不可写"); LXF = LXF + 1; }
    if lx_probe("/tmp") == 1 { d_ok("/tmp 可写"); }
    else { d_bad("/tmp 不可写"); LXF = LXF + 1; }
    if sh_is_exec("/bin/msh") == 1 { d_ok("msh 存在"); }
    else { d_bad("msh 缺失"); LXF = LXF + 1; }
    if sh_is_exec("/usr/bin/motoko") == 1 { d_ok("motoko 入口存在"); }
    else { d_bad("motoko 缺失"); LXF = LXF + 1; }
    if conf_get("/etc/os-release", "ID") == 1 {
        if streq(&K, "motoko") == 1 { d_ok("系统身份 ID=motoko"); }
        else { d_warn("系统身份不是 motoko"); }
    } else { d_warn("系统身份不是 motoko"); }
    print("\n");
    if LXF == 0 { print("结论：Linux 用户态虚拟环境完整；内核由 Android 共享。\n"); return 0; }
    print("结论："); print_i64(LXF); print(" 项未通过。\n");
    return 1;
}

fn cmd_linux_init() -> i64 {
    lx_mkdirs();
    lx_wr("/etc/motoko/linux.conf",
          "MOTOKO_LINUX=1\nROOTFS=/\nKERNEL=shared-android\nPROC=/proc\nSYS=/sys\nDEV=/dev\nDATA=/data\nSHELL=/bin/msh\nPACKAGE_MANAGER=motoko pkg\n");
    lx_wr("/etc/hostname", "motoko\n");
    lx_wr("/etc/hosts", "127.0.0.1 localhost motoko\n");
    d_ok("Linux 虚拟环境已初始化：/（rootfs、/proc、/sys、/dev、/data）");
    return 0;
}

fn cmd_linux_mounts() -> i64 {
    print("rootfs -> /（proot 独立 rootfs）\n");
    print("/proc  -> 共享 Android 内核\n");
    print("/sys   -> 共享 Android sysfs\n");
    print("/dev   -> 共享 Android 设备节点\n");
    print("/data  -> ");
    if conf_get("/etc/motoko/linux.conf", "DATA") == 1 { print(&K); } else { print("/data"); }
    print("（Motoko 独立数据）\n");
    print("/root  -> 独立 home\n");
    print("/tmp   -> 独立临时目录\n");
    return 0;
}

fn cmd_linux_kernel() -> i64 {
    # uname -a 的四个字段：node / release / version / machine。
    # version 字段自带 "#"，再加一个 " #" 就会出 "##rc6"（踩过）。
    print("uname: Linux ");
    if proc_line("/proc/sys/kernel/hostname", &K, 250) == 1 { print(&K); } else { print("?"); }
    print(" ");
    if proc_line("/proc/sys/kernel/osrelease", &K, 250) == 1 { print(&K); } else { print("?"); }
    print(" ");
    if proc_line("/proc/sys/kernel/version", &K, 250) == 1 { print(&K); } else { print("?"); }
    print(" ");
    let ac: i64 = proc_arch();
    if ac == 1 { print(&K); } else { print("?"); }
    print("\nproc : ");
    if proc_line("/proc/version", &K, 250) == 1 { print(&K); } else { print("?"); }
    print("\n");
    return 0;
}

fn cmd_linux_help() -> i64 {
    print("motoko linux — 用户空间本身作为完整的 Linux 虚拟环境\n");
    print("  motoko linux status   查看 rootfs / 内核 / /proc /sys /dev /data\n");
    print("  motoko linux doctor   自检 Linux 用户态完整性\n");
    print("  motoko linux init     初始化标准 Linux 目录和 /etc/motoko/linux.conf\n");
    print("  motoko linux mounts   查看环境挂载关系\n");
    print("  motoko linux kernel   查看内核版本与 /proc/version\n");
    print("说明：Linux 用户态虚拟环境（proot 独立 rootfs + 共享 Android 内核），\n");
    print("      不是 Android 虚拟环境，不是多空间，不是虚拟机。\n");
    return 0;
}

fn cmd_linux(argc: i64) -> i64 {
    if argc < 3 { return cmd_linux_status(); }
    if strcmp(argv(2), "status") == 0 || strcmp(argv(2), "info") == 0 { return cmd_linux_status(); }
    if strcmp(argv(2), "doctor") == 0 { return cmd_linux_doctor(); }
    if strcmp(argv(2), "init") == 0 { return cmd_linux_init(); }
    if strcmp(argv(2), "mounts") == 0 { return cmd_linux_mounts(); }
    if strcmp(argv(2), "kernel") == 0 { return cmd_linux_kernel(); }
    return cmd_linux_help();
}


# ---------------------------------------------------------------- kernel
var KAV: [32] i64 = 0;

fn k_exec(path: i64, argc: i64, first: i64) -> i64 {
    store64(&KAV, path);
    let i: i64 = first;
    let n: i64 = 1;
    while i < argc {
        store64(&KAV + n * 8, argv(i));
        n = n + 1;
        i = i + 1;
    }
    store64(&KAV + n * 8, 0);
    store64(&ENVP, 0);
    syscall(59, path, &KAV, &ENVP, 0, 0, 0);
    return 127;
}

fn k_exec1(path: i64, a1: i64) -> i64 {
    store64(&KAV, path);
    store64(&KAV + 8, a1);
    store64(&KAV + 16, 0);
    store64(&ENVP, 0);
    syscall(59, path, &KAV, &ENVP, 0, 0, 0);
    return 127;
}

fn kernel_status() -> i64 {
    print("\x1b[1mMoKernel\x1b[0m（用户态 ELF cell runner）\n");
    print("  执行器   : /usr/bin/mmk\n");
    if sh_is_exec("/usr/bin/mmk") == 1 { d_ok("执行器存在（不需要 root，不替换 Android 内核）"); }
    else { d_bad("执行器缺失：/usr/bin/mmk"); }
    print("  原理     : 解析 PT_LOAD → mmap 映像 → 应用 RELA/RELR 重定位 → 构造 argc/argv/envp/auxv 初始栈 → 直接 jmp 到 ELF entry\n");
    print("  支持     : 静态 ELF64（ET_EXEC / ET_DYN static-pie）；带 PT_INTERP 的动态 ELF 拒绝，转 motoko compat glibc run\n");
    print("  边界     : 不是 Linux 内核；不提供 syscall 虚拟化，syscall 仍由 Android 内核执行\n");
    return 0;
}

fn cmd_kernel(argc: i64) -> i64 {
    if argc < 3 { return kernel_status(); }
    if strcmp(argv(2), "status") == 0 { return kernel_status(); }
    if strcmp(argv(2), "run") == 0 {
        if argc < 4 { print("用法：motoko kernel run <静态ELF> [参数...]\n"); return 1; }
        if sh_is_exec("/usr/bin/mmk") != 1 { d_bad("执行器缺失：/usr/bin/mmk"); return 1; }
        return k_exec("/usr/bin/mmk", argc, 3);
    }
    if strcmp(argv(2), "test") == 0 {
        if sh_is_exec("/usr/bin/mmk") != 1 { d_bad("执行器缺失：/usr/bin/mmk"); return 1; }
        if sh_is_exec("/opt/compat/mokernel/hello-static") == 1 {
            print("MoKernel 自检：/opt/compat/mokernel/hello-static\n");
            return k_exec1("/usr/bin/mmk", "/opt/compat/mokernel/hello-static");
        }
        if sh_is_exec("/opt/compat/mokernel/hello-static-pie") == 1 {
            print("MoKernel 自检：/opt/compat/mokernel/hello-static-pie\n");
            return k_exec1("/usr/bin/mmk", "/opt/compat/mokernel/hello-static-pie");
        }
        d_bad("测试程序缺失");
        return 1;
    }
    print("用法：motoko kernel {status|run <ELF>|test}\n");
    return 1;
}

# ---------------------------------------------------------------- data
# /data：App 私有目录绑进 proot，du/df 都自己算（不调 du/df 二进制）
var DUD: [8192] byte = 0;
var DUDP: i64 = 0;
var DUDSN: [2048] byte = 0;
var DUDSNP: i64 = 0;
var DUDSO: [256] i64 = 0;
var DUDSK: i64 = 0;
var DUDN: [256] byte = 0;
var DUDV: [256] byte = 0;

fn du_path(rel: i64, nm: i64) -> i64 {
    let base: i64 = DUDP;
    let i: i64 = 0;
    while load8(rel + i) != 0 { store8(&DUD + base + i, load8(rel + i)); i = i + 1; }
    if i > 0 {
        store8(&DUD + base + i, 47);
        i = i + 1;
    }
    let j: i64 = 0;
    while load8(nm + j) != 0 {
        store8(&DUD + base + i + j, load8(nm + j));
        j = j + 1;
    }
    store8(&DUD + base + i + j, 0);
    DUDP = base + i + j + 1;
    return base;
}

fn du_walk(rel: i64, depth: i64) -> i64 {
    if depth > 10 { return 0; }
    let d: i64 = dir_open(rel);
    if d < 0 { return 0; }
    DUDSK = 0;
    let on: i64 = 0;
    while on == 0 {
        let r: i64 = dir_next(&DUDN, 0);
        if r <= 0 { on = 1; } else {
            if strcmp(&DUDN, ".") != 0 && strcmp(&DUDN, "..") != 0 {
                if DUDSK < 250 && DUDSNP + 300 < 2000 {
                    DUDSO[DUDSK] = DUDSNP;
                    let i: i64 = 0;
                    while load8(&DUDN + i) != 0 {
                        store8(&DUDSN + DUDSNP + i, load8(&DUDN + i));
                        i = i + 1;
                    }
                    store8(&DUDSN + DUDSNP + i, 0);
                    DUDSNP = DUDSNP + i + 1;
                    DUDSK = DUDSK + 1;
                }
            }
        }
    }
    dir_close();
    let cnt: i64 = DUDSK;
    let tot: i64 = 0;
    let k: i64 = 0;
    while k < cnt {
        if DUDP + 400 < 8000 {
            let off: i64 = du_path(rel, &DUDSN + DUDSO[k]);
            let p: i64 = &DUD + off;
            if is_dir(p) == 1 {
                tot = tot + du_walk(p, depth + 1);
            } else {
                let sz: i64 = fs_file_size(p);
                if sz > 0 { tot = tot + sz; }
            }
        }
        k = k + 1;
    }
    return tot;
}

fn du_size(root: i64) -> i64 {
    DUDP = 0;
    DUDSNP = 0;
    return du_walk(root, 0);
}

fn fmt_hb(v: i64) -> i64 {
    if v >= 1073741824 {
        print_i64(v / 1073741824); print("."); print_i64((v % 1073741824) * 10 / 1073741824); print("G");
    } else {
        if v >= 1048576 {
            print_i64(v / 1048576); print("."); print_i64((v % 1048576) * 10 / 1048576); print("M");
        } else {
            if v >= 1024 {
                print_i64(v / 1024); print("."); print_i64((v % 1024) * 10 / 1024); print("K");
            } else { print_i64(v); print("B"); }
        }
    }
    return 0;
}

fn data_root() -> i64 {
    if conf_get("/etc/motoko/linux.conf", "DATA") == 1 { return &K; }
    return "/data";
}

fn cmd_data_status() -> i64 {
    let r: i64 = data_root();
    print("\x1b[1mMotoko /data\x1b[0m（用户空间数据分区）\n");
    print("  根目录   : "); print(r); print("\n");
    print("  来源     : Android 应用私有目录，不是系统的 /data\n");
    print("  持久化   : 独立于 rootfs 升级；清除应用数据会删除\n");
    print("  绑定状态 : ");
    strcpy(&LXP, r); strcat(&LXP, "/.motoko-data");
    strcpy(&DUDV, r); strcat(&DUDV, "/motoko");
    if fs_file_exists(&LXP) == 1 && is_dir(&DUDV) == 1 { print("已挂载"); } else { print("未初始化/未绑定"); }
    print("\n  标记     : ");
    if fs_file_exists(&LXP) == 1 { print("已初始化"); } else { print("未初始化"); }
    print("\n  布局     : motoko app local/tmp media/0 system\n");
    print("  占用     : ");
    let sz: i64 = du_size(r);
    fmt_hb(sz);
    print("\n");
    let sb: [120] byte = 0;
    if syscall(137, r, &sb, 0, 0, 0, 0) == 0 {
        let bs: i64 = rd64le(&sb, 8);
        let blocks: i64 = rd64le(&sb, 16);
        let bfree: i64 = rd64le(&sb, 24);
        print("  文件系统 : 已用 ");
        fmt_hb((blocks - bfree) * bs);
        print(" / 共 ");
        fmt_hb(blocks * bs);
        if blocks > 0 {
            print("（");
            print_i64((blocks - bfree) * 100 / blocks);
            print("%）");
        }
        print("\n");
    } else { print("  文件系统 : （statfs 不可用）\n"); }
    return 0;
}

fn cmd_data_init() -> i64 {
    let r: i64 = data_root();
    fs_mkdir_p(r);
    strcpy(&LXP, r); strcat(&LXP, "/motoko"); fs_mkdir_p(&LXP);
    strcpy(&LXP, r); strcat(&LXP, "/motoko/cache"); fs_mkdir_p(&LXP);
    strcpy(&LXP, r); strcat(&LXP, "/motoko/config"); fs_mkdir_p(&LXP);
    strcpy(&LXP, r); strcat(&LXP, "/motoko/log"); fs_mkdir_p(&LXP);
    strcpy(&LXP, r); strcat(&LXP, "/motoko/run"); fs_mkdir_p(&LXP);
    strcpy(&LXP, r); strcat(&LXP, "/motoko/security"); fs_mkdir_p(&LXP);
    strcpy(&LXP, r); strcat(&LXP, "/app"); fs_mkdir_p(&LXP);
    strcpy(&LXP, r); strcat(&LXP, "/local"); fs_mkdir_p(&LXP);
    strcpy(&LXP, r); strcat(&LXP, "/local/tmp"); fs_mkdir_p(&LXP);
    strcpy(&LXP, r); strcat(&LXP, "/media"); fs_mkdir_p(&LXP);
    strcpy(&LXP, r); strcat(&LXP, "/media/0"); fs_mkdir_p(&LXP);
    strcpy(&LXP, r); strcat(&LXP, "/system"); fs_mkdir_p(&LXP);
    strcpy(&LXP, r); strcat(&LXP, "/motoko"); chmod(&LXP, 448);
    strcpy(&LXP, r); chmod(&LXP, 448);
    strcpy(&LXP, r); strcat(&LXP, "/.motoko-data");
    if fs_file_exists(&LXP) == 0 {
        let fd: i64 = fopen(&LXP, 577, 384);
        if fd >= 0 {
            fwrite(fd, "MOTOKO_DATA_VERSION=1\nROOT=/data\n", 34);
            fclose(fd);
        }
    }
    if is_dir(r) == 0 { d_bad("创建 /data 失败（没有写权限？）"); return 1; }
    d_ok("Motoko /data 已初始化");
    print("  ");
    print(r);
    print("\n");
    return 0;
}

fn cmd_data_help() -> i64 {
    print("motoko data — Motoko 用户空间 /data\n");
    print("  motoko data status           查看 /data 根、绑定、持久化、占用\n");
    print("  motoko data init             创建布局、权限和 /data 标记\n");
    print("  motoko data path [子路径]    输出路径\n");
    print("  motoko data layout           输出目录布局\n");
    print("  motoko data usage            按目录统计占用\n");
    print("说明：/data 是 Motoko 自己的数据分区，由 App 私有目录绑定到 proot 内的 /data；\n");
    print("      不是 Android 系统的 /data，也不读写 Android 系统 SELinux。\n");
    return 0;
}

fn cmd_data(argc: i64) -> i64 {
    if argc < 3 { return cmd_data_status(); }
    if strcmp(argv(2), "status") == 0 { return cmd_data_status(); }
    if strcmp(argv(2), "init") == 0 { return cmd_data_init(); }
    if strcmp(argv(2), "path") == 0 || strcmp(argv(2), "where") == 0 {
        let r: i64 = data_root();
        print(r);
        if argc > 3 {
            print("/");
            print(argv(3));
        }
        print("\n");
        return 0;
    }
    if strcmp(argv(2), "layout") == 0 {
        let r: i64 = data_root();
        print(r); print("/motoko\n");
        print(r); print("/app\n");
        print(r); print("/local/tmp\n");
        print(r); print("/media/0\n");
        print(r); print("/system\n");
        return 0;
    }
    if strcmp(argv(2), "usage") == 0 {
        let r: i64 = data_root();
        let sz: i64 = du_size(r);
        print(r);
        print("  ");
        fmt_hb(sz);
        print("\n");
        return 0;
    }
    return cmd_data_help();
}

import "vec.mo";
import "mem.mo";

# ================================================================
# SELinux 兼容层（MSP）—— 墨语言实现
#
# 边界（与 bash 版一致，不扩权）：
#   * 只做 Motoko 用户空间的策略 / 标签 / 审计，数据全在 /data/motoko/security
#   * 不读不写 Android 的 SELinux；镜像可写时才同步，失败即忽略
#   * 不接管内核 LSM
# 路径可用环境变量重定向（测试用），产品默认值写在 sl_env 的 default 里。

var SL_A: [2048] byte = 0;
var SL_B: [16384] byte = 0;
var SL_W: [16384] byte = 0;
var SL_C: [1024] byte = 0;
var SL_D: [1024] byte = 0;
var SL_E: [1024] byte = 0;
var SL_F: [1024] byte = 0;
var SL_G: [1024] byte = 0;
var SL_H: [1024] byte = 0;
var SL_ENVB: [8192] byte = 0;
var SL_TMP: [1024] byte = 0;
var SL_POOL: [8192] byte = 0;
var SL_CTX: [512] byte = 0;
var SL_TMP2: [1024] byte = 0;
var SL_LINE: [1024] byte = 0;
var SL_CT2: [1024] byte = 0;
var SL_N: i64 = 0;

fn sl_pj(dst: i64, a: i64, b: i64) -> i64 {
    let i: i64 = 0;
    while load8(a + i) != 0 { store8(dst + i, load8(a + i)); i = i + 1; }
    let j: i64 = 0;
    while load8(b + j) != 0 { store8(dst + i, load8(b + j)); i = i + 1; j = j + 1; }
    store8(dst + i, 0);
    return i;
}

fn sl_getenv(nm: i64) -> i64 {
    let fd: i64 = fopen("/proc/self/environ", 0, 0);
    if fd < 0 { return 0; }
    let n: i64 = 0;
    let r: i64 = 0;
    let tries: i64 = 0;
    while n < 8191 && tries < 32 {
        tries = tries + 1;
        r = syscall(0, fd, &SL_ENVB + n, 1024, 0, 0, 0);
        if r <= 0 { break; }
        n = n + r;
    }
    fclose(fd);
    store8(&SL_ENVB + n, 0);
    if n == 0 { return 0; }
    let nl: i64 = strlen(nm);
    let p: i64 = 0;
    while p < n {
        if p == 0 || load8(&SL_ENVB + p - 1) == 0 {
            let m: i64 = 1;
            let k: i64 = 0;
            while k < nl {
                if load8(&SL_ENVB + p + k) != load8(nm + k) { m = 0; }
                k = k + 1;
            }
            if m == 1 && load8(&SL_ENVB + p + nl) == 61 { return &SL_ENVB + p + nl + 1; }
        }
        p = p + 1;
    }
    return 0;
}

fn sl_env(dst: i64, nm: i64, dflt: i64) -> i64 {
    let e: i64 = sl_getenv(nm);
    if e != 0 { sl_pj(dst, e, ""); } else { sl_pj(dst, dflt, ""); }
    return dst;
}

fn sl_secroot(dst: i64) -> i64 { return sl_env(dst, "MOTOKO_SECURITY_ROOT", "/data/motoko/security"); }

fn sl_sec(dst: i64, rel: i64) -> i64 {
    sl_secroot(&SL_TMP);
    sl_pj(dst, &SL_TMP, rel);
    return dst;
}

fn sl_audit_path(dst: i64) -> i64 { return sl_sec(dst, "/audit.log"); }
fn sl_enforce_path(dst: i64) -> i64 { return sl_sec(dst, "/selinuxfs/enforce"); }
fn sl_modefile_path(dst: i64) -> i64 { return sl_sec(dst, "/mode"); }
fn sl_statusfile_path(dst: i64) -> i64 { return sl_sec(dst, "/selinuxfs/status"); }
fn sl_labels_path(dst: i64) -> i64 { return sl_sec(dst, "/labels.tsv"); }
fn sl_config_path(dst: i64) -> i64 { return sl_env(dst, "MOTOKO_SELINUX_CONFIG", "/etc/selinux/config"); }
fn sl_contexts_path(dst: i64) -> i64 { return sl_env(dst, "MOTOKO_SELINUX_CONTEXTS", "/etc/selinux/motoko/contexts/files/file_contexts"); }
fn sl_rules_path(dst: i64) -> i64 { return sl_env(dst, "MOTOKO_SELINUX_RULES", "/etc/selinux/motoko/policy/rules.tsv"); }
fn sl_selinuxfs_path(dst: i64) -> i64 { return sl_env(dst, "MOTOKO_SELINUXFS", "/sys/fs/selinux"); }

fn sl_touch(path: i64) -> i64 {
    let fd: i64 = fopen(path, 577, 420);
    if fd >= 0 { fclose(fd); }
    return 0;
}

fn sl_put(path: i64, s: i64) -> i64 {
    let fd: i64 = fopen(path, 577, 420);
    if fd < 0 { return 0 - 1; }
    fwrite(fd, s, strlen(s));
    fclose(fd);
    return 0;
}

fn sl_init() -> i64 {
    sl_secroot(&SL_TMP);
    fs_mkdir_p(&SL_TMP);
    sl_sec(&SL_C, "/selinuxfs");
    fs_mkdir_p(&SL_C);
    sl_labels_path(&SL_C);
    if fs_file_exists(&SL_C) != 1 { sl_touch(&SL_C); }
    sl_audit_path(&SL_C);
    if fs_file_exists(&SL_C) != 1 { sl_touch(&SL_C); }
    sl_enforce_path(&SL_C);
    if fs_file_exists(&SL_C) != 1 { sl_put(&SL_C, "0\n"); }
    sl_modefile_path(&SL_C);
    if fs_file_exists(&SL_C) != 1 { sl_put(&SL_C, "0\n"); }
    return 0;
}

fn sl_read_flag(path: i64) -> i64 {
    let n: i64 = read_file(path, &SL_B, 15);
    if n <= 0 { return 0 - 1; }
    if load8(&SL_B) == 49 { return 1; }
    return 0;
}

fn sl_is_enforcing() -> i64 {
    sl_enforce_path(&SL_C);
    let a: i64 = sl_read_flag(&SL_C);
    if a < 0 {
        sl_modefile_path(&SL_C);
        let b: i64 = sl_read_flag(&SL_C);
        if b < 0 { return 0; }
        return b;
    }
    return a;
}

fn sl_mode_name(dst: i64) -> i64 {
    if sl_is_enforcing() == 1 { sl_pj(dst, "Enforcing", ""); } else { sl_pj(dst, "Permissive", ""); }
    return dst;
}

# 配置项：SELINUX= / SELINUXTYPE=
fn sl_config_get(key: i64, dst: i64) -> i64 {
    sl_config_path(&SL_C);
    let n: i64 = read_file(&SL_C, &SL_B, 16383);
    if n <= 0 { return 0; }
    let kl: i64 = strlen(key);
    let i: i64 = 0;
    while i < n {
        if i == 0 || load8(&SL_B + i - 1) == 10 {
            let m: i64 = 1;
            let k: i64 = 0;
            while k < kl {
                if load8(&SL_B + i + k) != load8(key + k) { m = 0; }
                k = k + 1;
            }
            if m == 1 && load8(&SL_B + i + kl) == 61 {
                let p: i64 = i + kl + 1;
                let e: i64 = p;
                while e < n && load8(&SL_B + e) != 10 && load8(&SL_B + e) != 13 && load8(&SL_B + e) != 32 { e = e + 1; }
                let t: i64 = 0;
                let q: i64 = p;
                while q < e { store8(dst + t, load8(&SL_B + q)); q = q + 1; t = t + 1; }
                store8(dst + t, 0);
                return 1;
            }
        }
        i = i + 1;
    }
    return 0;
}

fn sl_enabled() -> i64 {
    if sl_config_get("SELINUX", &SL_D) == 0 { return 1; }
    if strcmp(&SL_D, "disabled") == 0 { return 0; }
    return 1;
}

# 0/1/Enforcing/Permissive —— 返回 -1 表示参数非法
fn sl_parse_mode(s: i64) -> i64 {
    if strcmp(s, "1") == 0 { return 1; }
    if strcmp(s, "0") == 0 { return 0; }
    if strcmp(s, "enforcing") == 0 { return 1; }
    if strcmp(s, "Enforcing") == 0 { return 1; }
    if strcmp(s, "ENFORCING") == 0 { return 1; }
    if strcmp(s, "permissive") == 0 { return 0; }
    if strcmp(s, "Permissive") == 0 { return 0; }
    if strcmp(s, "PERMISSIVE") == 0 { return 0; }
    return 0 - 1;
}

# 原地替换 /etc/selinux/config 的 SELINUX 行；缺行则追加
fn sl_config_set(kind: i64) -> i64 {
    sl_config_path(&SL_C);
    let n: i64 = read_file(&SL_C, &SL_B, 16383);
    if kind == 1 { sl_pj(&SL_E, "enforcing", ""); } else { sl_pj(&SL_E, "permissive", ""); }
    let o: i64 = 0;
    let done: i64 = 0;
    let i: i64 = 0;
    let ls: i64 = 0;
    let kk: i64 = 0;
    while i <= n {
        if i == n || load8(&SL_B + i) == 10 {
            let hit: i64 = 0;
            if i - ls >= 8 {
                let m: i64 = 1;
                kk = 0;
                while kk < 8 {
                    if load8(&SL_B + ls + kk) != load8("SELINUX=" + kk) { m = 0; }
                    kk = kk + 1;
                }
                if m == 1 { hit = 1; }
            }
            if hit == 1 {
                o = o + sl_pj(&SL_W + o, "SELINUX=", "");
                o = o + sl_pj(&SL_W + o, &SL_E, "");
                store8(&SL_W + o, 10);
                o = o + 1;
                done = 1;
            } else {
                kk = ls;
                while kk < i { store8(&SL_W + o, load8(&SL_B + kk)); o = o + 1; kk = kk + 1; }
                if i < n { store8(&SL_W + o, 10); o = o + 1; }
            }
            ls = i + 1;
        }
        i = i + 1;
    }
    if done == 0 {
        o = o + sl_pj(&SL_W + o, "SELINUX=", "");
        o = o + sl_pj(&SL_W + o, &SL_E, "");
        store8(&SL_W + o, 10);
        o = o + 1;
    }
    store8(&SL_W + o, 0);
    sl_put(&SL_C, &SL_W);
    return 0;
}

fn sl_set_mode(n: i64) -> i64 {
    sl_init();
    sl_enforce_path(&SL_C);
    if n == 1 { sl_put(&SL_C, "1\n"); } else { sl_put(&SL_C, "0\n"); }
    sl_modefile_path(&SL_C);
    if n == 1 { sl_put(&SL_C, "1\n"); } else { sl_put(&SL_C, "0\n"); }
    sl_statusfile_path(&SL_C);
    if n == 1 { sl_put(&SL_C, "enforcing\n"); } else { sl_put(&SL_C, "permissive\n"); }
    sl_selinuxfs_path(&SL_C);
    sl_pj(&SL_D, &SL_C, "/enforce");
    if fs_file_exists(&SL_D) == 1 {
        if n == 1 { sl_put(&SL_D, "1\n"); } else { sl_put(&SL_D, "0\n"); }
    }
    return 0;
}

fn sl_canon(path: i64, dst: i64) -> i64 {
    if load8(path) == 47 { sl_pj(dst, path, ""); return dst; }
    let cw: i64 = sh_getcwd();
    sl_pj(&SL_TMP, cw, "/");
    sl_pj(dst, &SL_TMP, path);
    return dst;
}

# 上下文文件的模式是 ^前缀(/.*)? 形式：按前缀匹配，不跑正则（无回溯，可解释）
fn sl_pat_match(pat: i64, path: i64) -> i64 {
    let p: i64 = pat;
    if load8(p) == 94 { p = p + 1; }
    let n: i64 = strlen(p);
    if n >= 3 {
        if load8(p + n - 3) == 47 && load8(p + n - 2) == 46 && load8(p + n - 1) == 42 {
            let k: i64 = 0;
            let ok: i64 = 1;
            while k < n - 3 {
                if load8(path + k) != load8(p + k) { ok = 0; }
                k = k + 1;
            }
            if ok == 1 { return 1; }
            return 0;
        }
    }
    let i: i64 = 0;
    while i < n {
        if load8(p + i) == 40 {
            if load8(p + i + 1) == 47 && load8(p + i + 2) == 46 && load8(p + i + 3) == 42 && load8(p + i + 4) == 41 && load8(p + i + 5) == 63 {
                let k2: i64 = 0;
                let ok2: i64 = 1;
                while k2 < i {
                    if load8(path + k2) != load8(p + k2) { ok2 = 0; }
                    k2 = k2 + 1;
                }
                if ok2 == 1 {
                    if load8(path + i) == 0 || load8(path + i) == 47 { return 1; }
                }
                return 0;
            }
        }
        i = i + 1;
    }
    if strcmp(p, path) == 0 { return 1; }
    return 0;
}

# 行首段（buf[s..tab)）是否等于 p
fn sl_line_first_eq(buf: i64, s: i64, e: i64, p: i64) -> i64 {
    let n: i64 = e - s;
    if strlen(p) != n { return 0; }
    let k: i64 = 0;
    while k < n {
        if load8(buf + s + k) != load8(p + k) { return 0; }
        k = k + 1;
    }
    return 1;
}

fn sl_ctx_default(path: i64, dst: i64) -> i64 {
    sl_contexts_path(&SL_C);
    let n: i64 = read_file(&SL_C, &SL_B, 16383);
    if n > 0 {
        let ls: i64 = 0;
        let i: i64 = 0;
        let tab: i64 = 0 - 1;
        let k: i64 = 0;
        while i <= n {
            if i == n || load8(&SL_B + i) == 10 {
                if i > ls && load8(&SL_B + ls) != 35 {
                    store8(&SL_B + i, 0);
                    tab = 0 - 1;
                    k = ls;
                    while k < i { if load8(&SL_B + k) == 9 { if tab == 0 - 1 { tab = k; } } k = k + 1; }
                    if tab != 0 - 1 {
                        if sl_pat_match(&SL_B + ls, path) == 1 {
                            let t2: i64 = 0;
                            let q: i64 = tab + 1;
                            while q < i { store8(dst + t2, load8(&SL_B + q)); q = q + 1; t2 = t2 + 1; }
                            store8(dst + t2, 0);
                            return dst;
                        }
                    }
                }
                ls = i + 1;
            }
            i = i + 1;
        }
    }
    sl_pj(dst, "u:object_r:motoko_file:s0", "");
    return dst;
}

fn sl_ctx_get(path: i64, dst: i64) -> i64 {
    sl_labels_path(&SL_C);
    let n: i64 = read_file(&SL_C, &SL_B, 16383);
    if n > 0 {
        let ls: i64 = 0;
        let i: i64 = 0;
        let tab: i64 = 0 - 1;
        let k: i64 = 0;
        while i <= n {
            if i == n || load8(&SL_B + i) == 10 {
                if i > ls {
                    store8(&SL_B + i, 0);
                    tab = 0 - 1;
                    k = ls;
                    while k < i { if load8(&SL_B + k) == 9 { if tab == 0 - 1 { tab = k; } } k = k + 1; }
                    if tab != 0 - 1 {
                        store8(&SL_B + tab, 0);
                        if sl_line_first_eq(&SL_B, ls, tab, path) == 1 {
                            let t2: i64 = 0;
                            let q: i64 = tab + 1;
                            while q < i { store8(dst + t2, load8(&SL_B + q)); q = q + 1; t2 = t2 + 1; }
                            store8(dst + t2, 0);
                            return dst;
                        }
                    }
                }
                ls = i + 1;
            }
            i = i + 1;
        }
    }
    return sl_ctx_default(path, dst);
}

# u:object_r:<type>:s<数字>[...]
fn sl_ctx_valid(ctx: i64) -> i64 {
    let s: i64 = "u:object_r:";
    let k: i64 = 0;
    while k < 11 {
        if load8(ctx + k) != load8(s + k) { return 0; }
        k = k + 1;
    }
    let p: i64 = 11;
    while load8(ctx + p) != 0 && load8(ctx + p) != 58 { p = p + 1; }
    if p == 11 { return 0; }
    if load8(ctx + p) != 58 { return 0; }
    if load8(ctx + p + 1) != 115 { return 0; }
    if load8(ctx + p + 2) < 48 { return 0; }
    if load8(ctx + p + 2) > 57 { return 0; }
    return 1;
}

# 写 labels.tsv：过滤旧路径后追加，tmp + rename
fn sl_ctx_set(path: i64, ctx: i64) -> i64 {
    if sl_ctx_valid(ctx) == 0 { return 0 - 1; }
    sl_pj(&SL_CTX, ctx, "");
    sl_init();
    sl_labels_path(&SL_C);
    sl_pj(&SL_TMP2, &SL_C, ".tmp");
    let n: i64 = read_file(&SL_C, &SL_B, 16383);
    let fd: i64 = fopen(&SL_TMP2, 577, 420);
    if fd < 0 { return 0 - 1; }
    let ls: i64 = 0;
    let i: i64 = 0;
    let tab: i64 = 0 - 1;
    let k: i64 = 0;
    let keep: i64 = 1;
    while i <= n {
        if i == n || load8(&SL_B + i) == 10 {
            if i > ls {
                tab = 0 - 1;
                k = ls;
                while k < i { if load8(&SL_B + k) == 9 { if tab == 0 - 1 { tab = k; } } k = k + 1; }
                keep = 1;
                if tab != 0 - 1 {
                    if sl_line_first_eq(&SL_B, ls, tab, path) == 1 { keep = 0; }
                }
                if keep == 1 {
                    let ln: i64 = i - ls;
                    let q: i64 = 0;
                    while q < ln { store8(&SL_LINE + q, load8(&SL_B + ls + q)); q = q + 1; }
                    store8(&SL_LINE + ln, 10);
                    store8(&SL_LINE + ln + 1, 0);
                    fwrite(fd, &SL_LINE, ln + 1);
                }
            }
            ls = i + 1;
        }
        i = i + 1;
    }
    # 新行：path TAB ctx LF，逐段写，不拼大缓冲
    fwrite(fd, path, strlen(path));
    store8(&SL_LINE, 9);
    store8(&SL_LINE + 1, 0);
    fwrite(fd, &SL_LINE, 1);
    fwrite(fd, &SL_CTX, strlen(&SL_CTX));
    store8(&SL_LINE, 10);
    store8(&SL_LINE + 1, 0);
    fwrite(fd, &SL_LINE, 1);
    fclose(fd);
    if rename(&SL_TMP2, &SL_C) != 0 { return 0 - 1; }
    return 0;
}

# 上下文里取类型：object_r: 之后到下一个 ':'
fn sl_type_of(ctx: i64, dst: i64) -> i64 {
    let n: i64 = strlen(ctx);
    let i: i64 = 0;
    let p: i64 = 0 - 1;
    while i + 9 < n + 1 {
        if load8(ctx + i) == 111 && load8(ctx + i + 1) == 98 && load8(ctx + i + 2) == 106 && load8(ctx + i + 3) == 101 && load8(ctx + i + 4) == 99 && load8(ctx + i + 5) == 116 && load8(ctx + i + 6) == 95 && load8(ctx + i + 7) == 114 && load8(ctx + i + 8) == 58 {
            p = i + 9;
        }
        i = i + 1;
    }
    if p < 0 { sl_pj(dst, "motoko_file", ""); return dst; }
    let t: i64 = 0;
    let q: i64 = p;
    while q < n && load8(ctx + q) != 58 { store8(dst + t, load8(ctx + q)); q = q + 1; t = t + 1; }
    if t == 0 { sl_pj(dst, "motoko_file", ""); } else { store8(dst + t, 0); }
    return dst;
}

# 类型是否在 file_contexts 里声明过（裸类型名必须过这一关，防止 label x zzz 假成功）
fn sl_type_known(t: i64) -> i64 {
    let rc: i64 = 0;
    sl_contexts_path(&SL_C);
    let n: i64 = read_file(&SL_C, &SL_B, 16383);
    if n <= 0 { return 0; }
    let tl: i64 = strlen(t);
    let i: i64 = 0;
    while i + 8 < n {
        if load8(&SL_B + i) == 111 && load8(&SL_B + i + 1) == 98 && load8(&SL_B + i + 2) == 106 && load8(&SL_B + i + 3) == 101 && load8(&SL_B + i + 4) == 99 && load8(&SL_B + i + 5) == 116 && load8(&SL_B + i + 6) == 95 && load8(&SL_B + i + 7) == 114 && load8(&SL_B + i + 8) == 58 {
            let p2: i64 = i + 9;
            let m: i64 = 1;
            let k: i64 = 0;
            while k < tl {
                if load8(&SL_B + p2 + k) != load8(t + k) { m = 0; k = tl; } else { k = k + 1; }
            }
            if m == 1 && load8(&SL_B + p2 + tl) == 58 { rc = 1; }
        }
        i = i + 1;
    }
    return rc;
}

# UTC 时间戳：YYYY-MM-DD HH:MM:SS
fn sl_ts(dst: i64) -> i64 {
    let t: i64 = syscall(201, 0, 0, 0, 0, 0, 0);
    if t < 0 { t = 0; }
    let days: i64 = t / 86400;
    let sod: i64 = t - days * 86400;
    let z: i64 = days + 719468;
    let era: i64 = z / 146097;
    let doe: i64 = z - era * 146097;
    let yoe: i64 = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    let y: i64 = yoe + era * 400;
    let doy: i64 = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp: i64 = (5 * doy + 2) / 153;
    let d: i64 = doy - (153 * mp + 2) / 5 + 1;
    let m: i64 = mp + 3;
    if mp >= 10 { m = mp - 9; }
    if m <= 2 { y = y + 1; }
    let h: i64 = sod / 3600;
    let mi: i64 = (sod - h * 3600) / 60;
    let se: i64 = sod - h * 3600 - mi * 60;
    let o: i64 = 0;
    o = o + sl_pj(dst + o, "", "");
    o = o + sl_num4(dst + o, y);
    store8(dst + o, 45); o = o + 1;
    o = o + sl_num2(dst + o, m);
    store8(dst + o, 45); o = o + 1;
    o = o + sl_num2(dst + o, d);
    store8(dst + o, 32); o = o + 1;
    o = o + sl_num2(dst + o, h);
    store8(dst + o, 58); o = o + 1;
    o = o + sl_num2(dst + o, mi);
    store8(dst + o, 58); o = o + 1;
    o = o + sl_num2(dst + o, se);
    store8(dst + o, 0);
    return dst;
}

fn sl_num2(dst: i64, v: i64) -> i64 {
    let a: i64 = v / 10;
    let b: i64 = v - a * 10;
    store8(dst, 48 + a);
    store8(dst + 1, 48 + b);
    store8(dst + 2, 0);
    return 2;
}

fn sl_num4(dst: i64, v: i64) -> i64 {
    let a: i64 = v / 1000;
    let b: i64 = (v - a * 1000) / 100;
    let c: i64 = (v - a * 1000 - b * 100) / 10;
    let d: i64 = v - a * 1000 - b * 100 - c * 10;
    store8(dst, 48 + a);
    store8(dst + 1, 48 + b);
    store8(dst + 2, 48 + c);
    store8(dst + 3, 48 + d);
    store8(dst + 4, 0);
    return 4;
}

# 审计行：时间 域名 路径 权限 结果
fn sl_log(domain: i64, path: i64, perm: i64, result: i64) -> i64 {
    sl_ts(&SL_E);
    sl_audit_path(&SL_C);
    let fd: i64 = fopen(&SL_C, 577, 420);
    if fd < 0 { return 0; }
    fwrite(fd, &SL_E, strlen(&SL_E));
    store8(&SL_D, 9); store8(&SL_D + 1, 0);
    fwrite(fd, &SL_D, 1);
    fwrite(fd, domain, strlen(domain));
    fwrite(fd, &SL_D, 1);
    fwrite(fd, path, strlen(path));
    fwrite(fd, &SL_D, 1);
    fwrite(fd, perm, strlen(perm));
    fwrite(fd, &SL_D, 1);
    fwrite(fd, result, strlen(result));
    store8(&SL_D, 10); store8(&SL_D + 1, 0);
    fwrite(fd, &SL_D, 1);
    fclose(fd);
    return 0;
}

# 域规范：xxx:r:domain:... 取 domain
fn sl_domain(domain: i64, dst: i64) -> i64 {
    let n: i64 = strlen(domain);
    let i: i64 = 0;
    let p: i64 = 0 - 1;
    while i + 3 < n {
        if load8(domain + i) == 58 && load8(domain + i + 1) == 114 && load8(domain + i + 2) == 58 {
            p = i + 3;
            i = n;
        }
        i = i + 1;
    }
    if p < 0 { sl_pj(dst, domain, ""); return dst; }
    let t: i64 = 0;
    let q: i64 = p;
    while q < n && load8(domain + q) != 58 { store8(dst + t, load8(domain + q)); q = q + 1; t = t + 1; }
    store8(dst + t, 0);
    return dst;
}

# perms 字段里是否含 perm（以逗号分隔）
fn sl_perm_has(perms: i64, s: i64, e: i64, perm: i64) -> i64 {
    if e - s == 1 && load8(perms + s) == 42 { return 1; }
    let pl: i64 = strlen(perm);
    let k: i64 = s;
    while k + pl <= e {
        let ok: i64 = 1;
        let j: i64 = 0;
        while j < pl {
            if load8(perms + k + j) != load8(perm + j) { ok = 0; }
            j = j + 1;
        }
        if ok == 1 {
            if k == s || load8(perms + k - 1) == 44 {
                if k + pl == e || load8(perms + k + pl) == 44 { return 1; }
            }
        }
        k = k + 1;
    }
    return 0;
}

# 策略检查：allow 返回 0，enforcing 下 deny 返回 1
fn sl_check(path: i64, perm: i64, domain0: i64) -> i64 {
    sl_canon(path, &SL_A);
    sl_ctx_get(&SL_A, &SL_D);
    sl_type_of(&SL_D, &SL_E);
    sl_domain(domain0, &SL_F);
    sl_rules_path(&SL_C);
    let n: i64 = read_file(&SL_C, &SL_B, 16383);
    let allow: i64 = 0;
    let ls: i64 = 0;
    let i: i64 = 0;
    let t1: i64 = 0 - 1;
    let t2: i64 = 0 - 1;
    let k: i64 = 0;
    while i <= n {
        if i == n || load8(&SL_B + i) == 10 {
            if i > ls && load8(&SL_B + ls) != 35 {
                store8(&SL_B + i, 0);
                t1 = 0 - 1;
                t2 = 0 - 1;
                k = ls;
                while k < i {
                    if load8(&SL_B + k) == 9 {
                        if t1 == 0 - 1 { t1 = k; } else if t2 == 0 - 1 { t2 = k; }
                    }
                    k = k + 1;
                }
                if t1 != 0 - 1 && t2 != 0 - 1 {
                    store8(&SL_B + t1, 0);
                    store8(&SL_B + t2, 0);
                    let dm: i64 = 0;
                    if sl_line_first_eq(&SL_B, ls, t1, &SL_F) == 1 { dm = 1; }
                    if t1 - ls == 1 && load8(&SL_B + ls) == 42 { dm = 1; }
                    let ty: i64 = 0;
                    if sl_line_first_eq(&SL_B, t1 + 1, t2, &SL_E) == 1 { ty = 1; }
                    if t2 - t1 - 1 == 1 && load8(&SL_B + t1 + 1) == 42 { ty = 1; }
                    if dm == 1 && ty == 1 {
                        if sl_perm_has(&SL_B, t2 + 1, i, perm) == 1 { allow = 1; }
                    }
                }
            }
            ls = i + 1;
        }
        i = i + 1;
    }
    if allow == 1 {
        sl_log(&SL_F, &SL_A, perm, "allow");
        return 0;
    }
    if sl_is_enforcing() == 1 {
        sl_log(&SL_F, &SL_A, perm, "denied");
        return 1;
    }
    sl_log(&SL_F, &SL_A, perm, "would_deny");
    return 0;
}

# ---------- 子命令 ----------

fn sl_cmd_status() -> i64 {
    print("\033[1m"); print("Motoko SELinux"); print("\033[0m");
    print("（用户空间兼容策略）"); print_nl();
    print("  启用     : "); if sl_enabled() == 1 { print("是"); } else { print("否"); } print_nl();
    sl_mode_name(&SL_D);
    print("  当前模式 : "); print(&SL_D); print_nl();
    if sl_config_get("SELINUX", &SL_D) == 1 { print("  配置模式 : "); print(&SL_D); print_nl(); }
    else { print("  配置模式 : permissive"); print_nl(); }
    if sl_config_get("SELINUXTYPE", &SL_D) == 1 { print("  策略名   : "); print(&SL_D); print_nl(); }
    else { print("  策略名   : motoko"); print_nl(); }
    print("  策略库   : /etc/selinux/motoko（contexts + rules）"); print_nl();
    sl_secroot(&SL_D);
    print("  运行状态 : "); print(&SL_D); print_nl();
    sl_labels_path(&SL_D);
    print("  标签库   : "); print(&SL_D); print_nl();
    sl_audit_path(&SL_D);
    print("  审计日志 : "); print(&SL_D); print_nl();
    print("  边界     : 兼容 SELinux 工具面/策略面，不接管 Android 内核 LSM"); print_nl();
    return 0;
}

fn sl_cmd_getenforce() -> i64 {
    if sl_enabled() == 0 { print("Disabled"); print_nl(); return 0; }
    sl_mode_name(&SL_D);
    print(&SL_D);
    print_nl();
    return 0;
}

fn sl_cmd_setenforce(arg: i64) -> i64 {
    let n: i64 = sl_parse_mode(arg);
    if n < 0 {
        eprint("setenforce: 只接受 0/1/Enforcing/Permissive"); eprint_nl();
        return 2;
    }
    sl_set_mode(n);
    sl_mode_name(&SL_D);
    print("\033[32m"); print("ok "); print("\033[0m");
    print("SELinux 当前模式："); print(&SL_D); print_nl();
    return 0;
}

fn sl_cmd_mode(arg: i64) -> i64 {
    let n: i64 = sl_parse_mode(arg);
    if n < 0 {
        eprint("用法：motoko selinux mode permissive|enforcing"); eprint_nl();
        return 2;
    }
    sl_config_set(n);
    sl_set_mode(n);
    sl_mode_name(&SL_D);
    print("\033[32m"); print("ok "); print("\033[0m");
    print("SELinux 配置模式："); print(&SL_D); print_nl();
    return 0;
}

fn sl_cmd_context(path: i64) -> i64 {
    sl_canon(path, &SL_A);
    sl_ctx_get(&SL_A, &SL_D);
    print(&SL_D);
    print_nl();
    return 0;
}

fn sl_cmd_label(path: i64, ctx: i64) -> i64 {
    sl_canon(path, &SL_A);
    if ctx == 0 {
        return sl_cmd_context(&SL_A);
    }
    # 允许裸类型名（chcon -t 风格）：无冒号就补成 u:object_r:<type>:s0
    let hasc: i64 = 0;
    let ci: i64 = 0;
    while load8(ctx + ci) != 0 {
        if load8(ctx + ci) == 58 { hasc = 1; }
        ci = ci + 1;
    }
    if hasc == 0 {
        if sl_type_known(ctx) == 0 {
            eprint("chcon: 未知类型："); eprint(ctx); eprint_nl();
            return 1;
        }
        sl_pj(&SL_CT2, "u:object_r:", ctx);
        strcat(&SL_CT2, ":s0");
        if sl_ctx_set(&SL_A, &SL_CT2) != 0 {
            eprint("chcon: 无效上下文："); eprint(ctx); eprint_nl();
            return 1;
        }
        print("\033[32m"); print("ok "); print("\033[0m");
        print("已标记 "); print(&SL_A); print(" -> "); print(&SL_CT2); print_nl();
        return 0;
    }
    sl_type_of(ctx, &SL_D);
    if sl_type_known(&SL_D) == 0 {
        eprint("chcon: 未知类型："); eprint(&SL_D); eprint_nl();
        return 1;
    }
    if sl_ctx_set(&SL_A, ctx) != 0 {
        eprint("chcon: 无效上下文："); eprint(ctx); eprint_nl();
        return 1;
    }
    print("\033[32m"); print("ok "); print("\033[0m");
    print("已标记 "); print(&SL_A); print(" -> "); print(ctx); print_nl();
    return 0;
}

var SL_RC: i64 = 0;

# 深度槽：每层一个独立 1024 缓冲，避免递归时自己覆盖自己的路径
fn sl_slot(depth: i64) -> i64 { return &SL_POOL + depth * 1024; }

fn sl_restore_walk(path: i64, depth: i64) -> i64 {
    sl_ctx_default(path, &SL_D);
    if sl_ctx_set(path, &SL_D) == 0 { SL_RC = SL_RC + 1; }
    if is_dir(path) == 1 && depth < 7 {
        let v: i64 = dir_list(path);
        if v >= 0 {
            let cnt: i64 = vec_len(v);
            let i: i64 = 0;
            while i < cnt {
                let d: i64 = sl_slot(depth + 1);
                let n: i64 = sl_pj(d, path, "/");
                sl_pj(d + n, vec_get(v, i), "");
                sl_restore_walk(d, depth + 1);
                i = i + 1;
            }
        }
    }
    return 0;
}

fn sl_cmd_restorecon(path: i64) -> i64 {
    SL_RC = 0;
    sl_canon(path, &SL_A);
    sl_restore_walk(&SL_A, 0);
    print("\033[32m"); print("ok "); print("\033[0m");
    print("已重建 "); print_i64(SL_RC); print(" 个标签"); print_nl();
    return 0;
}

fn sl_cmd_check(path: i64, perm: i64, domain: i64) -> i64 {
    let rc: i64 = sl_check(path, perm, domain);
    sl_canon(path, &SL_A);
    sl_ctx_get(&SL_A, &SL_D);
    sl_type_of(&SL_D, &SL_E);
    sl_domain(domain, &SL_F);
    sl_mode_name(&SL_G);
    if rc == 0 { print("allow  "); } else { print("deny   "); }
    print(&SL_F); print("  "); print(&SL_E); print("  "); print(perm);
    print("  "); print(&SL_A); print("  ("); print(&SL_G); print(")"); print_nl();
    return rc;
}

fn sl_cmd_policy() -> i64 {
    sl_rules_path(&SL_C);
    let n: i64 = read_file(&SL_C, &SL_B, 16383);
    if n <= 0 { print("（无策略）"); print_nl(); return 1; }
    print("# domain<TAB>type<TAB>perms"); print_nl();
    let fd: i64 = fopen(&SL_C, 0, 0);
    if fd < 0 { return 1; }
    let ls: i64 = 0;
    let i: i64 = 0;
    while i < n {
        if load8(&SL_B + i) == 10 {
            if i > ls {
                if load8(&SL_B + ls) != 35 {
                    store8(&SL_B + i, 0);
                    print(&SL_B + ls);
                    print_nl();
                }
            }
            ls = i + 1;
        }
        i = i + 1;
    }
    fclose(fd);
    return 0;
}

fn sl_cmd_audit(nl: i64) -> i64 {
    sl_audit_path(&SL_C);
    let n: i64 = read_file(&SL_C, &SL_B, 16383);
    if n <= 0 { return 0; }
    let want: i64 = nl;
    if want <= 0 { want = 20; }
    # 从尾部数第 want 个换行
    let cnt: i64 = 0;
    let i: i64 = n - 1;
    let start: i64 = 0;
    while i >= 0 {
        if load8(&SL_B + i) == 10 && i < n - 1 {
            cnt = cnt + 1;
            if cnt >= want { start = i + 1; i = 0 - 1; }
        }
        i = i - 1;
    }
    let fd: i64 = fopen(&SL_C, 0, 0);
    if fd < 0 { return 1; }
    let q: i64 = start;
    while q < n {
        if load8(&SL_B + q) == 10 {
            if q > start {
                store8(&SL_B + q, 0);
                print(&SL_B + start);
                print_nl();
            }
            start = q + 1;
        }
        q = q + 1;
    }
    fclose(fd);
    return 0;
}

fn sl_cmd_domains() -> i64 {
    sl_rules_path(&SL_C);
    let n: i64 = read_file(&SL_C, &SL_B, 16383);
    if n <= 0 { return 0; }
    let out: i64 = &SL_W;
    let o: i64 = 0;
    let ls: i64 = 0;
    let i: i64 = 0;
    let tab: i64 = 0 - 1;
    let k: i64 = 0;
    while i <= n {
        if i == n || load8(&SL_B + i) == 10 {
            if i > ls && load8(&SL_B + ls) != 35 {
                store8(&SL_B + i, 0);
                tab = 0 - 1;
                k = ls;
                while k < i { if load8(&SL_B + k) == 9 { if tab == 0 - 1 { tab = k; } } k = k + 1; }
                if tab != 0 - 1 {
                    store8(&SL_B + tab, 0);
                    let nl: i64 = tab - ls;
                    if nl > 0 && nl < 64 {
                        # 去重：扫已写出的行
                        let dup: i64 = 0;
                        let q: i64 = 0;
                        let ss: i64 = 0;
                        while q <= o {
                            if q == o || load8(out + q) == 10 {
                                if q - ss == nl { if sl_line_first_eq(out, ss, q, &SL_B + ls) == 1 { dup = 1; } }
                                ss = q + 1;
                            }
                            q = q + 1;
                        }
                        if dup == 0 {
                            let t2: i64 = 0;
                            let q2: i64 = ls;
                            while q2 < tab { store8(out + o, load8(&SL_B + q2)); o = o + 1; q2 = q2 + 1; t2 = t2 + 1; }
                            store8(out + o, 10);
                            o = o + 1;
                        }
                    }
                }
            }
            ls = i + 1;
        }
        i = i + 1;
    }
    store8(out + o, 0);
    let fd: i64 = 0;
    let ss: i64 = 0;
    let q: i64 = 0;
    let lines: i64 = 0;
    # 按行打印
    while q < o {
        if load8(out + q) == 10 { lines = lines + 1; }
        q = q + 1;
    }
    q = 0;
    ss = 0;
    while q <= o {
        if q == o || load8(out + q) == 10 {
            if q > ss {
                store8(out + q, 0);
                print(&SL_W + ss);
                print_nl();
            }
            ss = q + 1;
        }
        q = q + 1;
    }
    return 0;
}

# ---------- 标准命令名对应的子命令（chcon/restorecon/runcon/matchpathcon/sestatus）----------

var SL_REC: i64 = 0;
var SL_DRY: i64 = 0;
var SL_VERB: i64 = 0;
var SL_AV: [16] i64 = 0;

fn sl_cmd_selinuxenabled() -> i64 {
    if sl_enabled() == 1 { return 0; }
    return 1;
}

fn sl_cmd_sestatus() -> i64 {
    if sl_enabled() == 0 {
        print("SELinux status:                 disabled"); print_nl();
        return 0;
    }
    sl_mode_name(&SL_D);
    if sl_config_get("SELINUX", &SL_E) == 1 { sl_pj(&SL_G, &SL_E, ""); } else { sl_pj(&SL_G, "permissive", ""); }
    let confmode: i64 = 0;
    if strcmp(&SL_G, "enforcing") == 0 { confmode = 1; }
    if strcmp(&SL_G, "1") == 0 { confmode = 1; }
    if sl_config_get("SELINUXTYPE", &SL_E) == 1 { } else { sl_pj(&SL_E, "motoko", ""); }
    sl_selinuxfs_path(&SL_C);
    sl_pj(&SL_F, &SL_C, "/policyvers");
    let ver: i64 = read_file(&SL_F, &SL_B, 15);
    print("SELinux status:                 enabled"); print_nl();
    print("SELinuxfs mount:                "); print(&SL_C); print_nl();
    print("SELinux root directory:         /etc/selinux"); print_nl();
    print("Loaded policy name:             "); print(&SL_E); print_nl();
    print("Current mode:                   "); print(&SL_D); print_nl();
    print("Mode from config file:          ");
    if confmode == 1 { print("Enforcing"); } else { print("Permissive"); }
    print_nl();
    print("Policy MLS status:              enabled"); print_nl();
    print("Policy deny_unknown status:     denied"); print_nl();
    print("Max kernel policy version:      ");
    if ver > 0 { print(&SL_B); } else { print("33"); }
    print_nl();
    return 0;
}

fn sl_chcon_walk(path: i64, ctx: i64, depth: i64) -> i64 {
    let rc: i64 = 0;
    if sl_ctx_set(path, ctx) != 0 { rc = 1; }
    if SL_REC == 1 && is_dir(path) == 1 && depth < 7 {
        let v: i64 = dir_list(path);
        if v >= 0 {
            let cnt: i64 = vec_len(v);
            let i: i64 = 0;
            while i < cnt {
                let d: i64 = sl_slot(depth + 1);
                let n: i64 = sl_pj(d, path, "/");
                sl_pj(d + n, vec_get(v, i), "");
                if sl_chcon_walk(d, ctx, depth + 1) != 0 { rc = 1; }
                i = i + 1;
            }
        }
    }
    return rc;
}

# chcon 的参数面：-R / -t type / -u user / -r role / -l range / --reference path / --
fn sl_cmd_chcon(ac: i64) -> i64 {
    SL_REC = 0;
    let i: i64 = 3;
    let typ: i64 = 0;
    let ctx: i64 = 0;
    let ref: i64 = 0;
    let first: i64 = 0 - 1;
    let stopopt: i64 = 0;
    let consumed: i64 = 0;
    while i < ac {
        let a: i64 = argv(i);
        consumed = 0;
        if stopopt == 0 {
            if strcmp(a, "-R") == 0 { SL_REC = 1; consumed = 1; }
            if strcmp(a, "-t") == 0 { if i + 1 < ac { typ = argv(i + 1); } consumed = 2; }
            if strcmp(a, "-u") == 0 { consumed = 2; }
            if strcmp(a, "-r") == 0 { consumed = 2; }
            if strcmp(a, "-l") == 0 { consumed = 2; }
            if strcmp(a, "--reference") == 0 { if i + 1 < ac { ref = argv(i + 1); } consumed = 2; }
            if strcmp(a, "--") == 0 { stopopt = 1; consumed = 1; }
            if consumed == 0 && load8(a) == 45 { consumed = 1; }
        }
        if consumed == 0 && first == 0 - 1 { first = i; }
        if consumed == 0 { i = i + 1; } else { i = i + consumed; }
    }
    if typ != 0 {
        if sl_type_known(typ) == 0 {
            eprint("chcon: 未知类型："); eprint(typ); eprint_nl();
            return 1;
        }
        sl_pj(&SL_CTX, "u:object_r:", typ);
        strcat(&SL_CTX, ":s0");
        ctx = &SL_CTX;
    } else {
        if ref != 0 {
            sl_canon(ref, &SL_A);
            sl_ctx_get(&SL_A, &SL_D);
            sl_pj(&SL_CTX, &SL_D, "");
            ctx = &SL_CTX;
        } else {
            if first != 0 - 1 && first < ac { ctx = argv(first); first = first + 1; }
        }
    }
    if ctx == 0 {
        eprint("usage: chcon [-R] [-t type] CONTEXT FILE..."); eprint_nl();
        return 2;
    }
    if first == 0 - 1 || first >= ac {
        eprint("chcon: missing file"); eprint_nl();
        return 2;
    }
    let rc: i64 = 0;
    let k: i64 = first;
    while k < ac {
        sl_canon(argv(k), &SL_A);
        if sl_chcon_walk(&SL_A, ctx, 0) != 0 { rc = 1; }
        k = k + 1;
    }
    return rc;
}

# restorecon 的 -R/-r/-v/-n/-F 面；给路径就递归，不给默认 /data
fn sl_cmd_restorecon2(ac: i64) -> i64 {
    SL_REC = 0;
    SL_DRY = 0;
    SL_VERB = 0;
    let i: i64 = 3;
    let first: i64 = 0 - 1;
    let stopopt: i64 = 0;
    let consumed: i64 = 0;
    while i < ac {
        let a: i64 = argv(i);
        consumed = 0;
        if stopopt == 0 {
            if strcmp(a, "-R") == 0 { SL_REC = 1; consumed = 1; }
            if strcmp(a, "-r") == 0 { SL_REC = 1; consumed = 1; }
            if strcmp(a, "-v") == 0 { SL_VERB = 1; consumed = 1; }
            if strcmp(a, "-n") == 0 { SL_DRY = 1; consumed = 1; }
            if strcmp(a, "-F") == 0 { consumed = 1; }
            if strcmp(a, "--") == 0 { stopopt = 1; consumed = 1; }
            if consumed == 0 && load8(a) == 45 { consumed = 1; }
        }
        if consumed == 0 && first == 0 - 1 { first = i; }
        if consumed == 0 { i = i + 1; } else { i = i + consumed; }
    }
    if first == 0 - 1 {
        sl_pj(&SL_A, "/data", "");
    } else {
        sl_canon(argv(first), &SL_A);
            # 给了路径就按路径来；-R 只影响目录是否下钻
    }
    SL_RC = 0;
    sl_restore_walk2(&SL_A, 0);
    if SL_VERB == 0 {
        print("\033[32m"); print("ok "); print("\033[0m");
        print("已重建 "); print_i64(SL_RC); print(" 个标签"); print_nl();
    }
    return 0;
}

fn sl_restore_walk2(path: i64, depth: i64) -> i64 {
    sl_ctx_default(path, &SL_D);
    if SL_VERB == 1 {
        print("Relabeled "); print(path); print(" -> "); print(&SL_D); print_nl();
    }
    if SL_DRY == 0 {
        if sl_ctx_set(path, &SL_D) == 0 { SL_RC = SL_RC + 1; }
    } else {
        SL_RC = SL_RC + 1;
    }
    if SL_REC == 1 && is_dir(path) == 1 && depth < 7 {
        let v: i64 = dir_list(path);
        if v >= 0 {
            let cnt: i64 = vec_len(v);
            let i: i64 = 0;
            while i < cnt {
                let d: i64 = sl_slot(depth + 1);
                let n: i64 = sl_pj(d, path, "/");
                sl_pj(d + n, vec_get(v, i), "");
                sl_restore_walk2(d, depth + 1);
                i = i + 1;
            }
        }
    }
    return 0;
}

fn sl_cmd_matchpathcon(ac: i64) -> i64 {
    let i: i64 = 3;
    if i < ac {
        if strcmp(argv(i), "-V") == 0 { i = i + 1; }
    }
    if i >= ac {
        eprint("usage: matchpathcon path..."); eprint_nl();
        return 2;
    }
    let rc: i64 = 0;
    while i < ac {
        sl_canon(argv(i), &SL_A);
        sl_ctx_get(&SL_A, &SL_D);
        print(&SL_D); print("\t"); print(&SL_A);
        if fs_file_exists(&SL_A) != 1 { print(" (not found)"); rc = 1; }
        print_nl();
        i = i + 1;
    }
    return rc;
}

# runcon <context> <command...>：设 MOTOKO_DOMAIN/MOTOKO_CONTEXT 后 exec
fn sl_cmd_runcon(ac: i64) -> i64 {
    if ac < 5 {
        eprint("usage: runcon CONTEXT COMMAND [ARG...]"); eprint_nl();
        return 2;
    }
    let ctx: i64 = argv(3);
    let i: i64 = 4;
    if i < ac {
        if strcmp(argv(i), "--") == 0 { i = i + 1; }
    }
    if i >= ac { eprint("runcon: missing command"); eprint_nl(); return 2; }
    sl_domain(ctx, &SL_G);
    sl_pj(&SL_LINE, "MOTOKO_DOMAIN=", &SL_G);
    sh_setenv(&SL_LINE);
    sl_pj(&SL_LINE, "MOTOKO_CONTEXT=", ctx);
    sh_setenv(&SL_LINE);
    SL_AV[0] = argv(i);
    let n: i64 = 1;
    i = i + 1;
    while i < ac && n < 15 {
        SL_AV[n] = argv(i);
        n = n + 1;
        i = i + 1;
    }
    SL_AV[n] = 0;
    sh_execve(SL_AV[0], &SL_AV, sh_envp());
    return 127;
}

fn cmd_selinux(ac: i64) -> i64 {
    sl_init();
    if ac < 3 { return sl_cmd_status(); }
    let sub: i64 = argv(2);
    if strcmp(sub, "status") == 0 { return sl_cmd_status(); }
    if strcmp(sub, "getenforce") == 0 { return sl_cmd_getenforce(); }
    if strcmp(sub, "setenforce") == 0 {
        if ac < 4 { eprint("用法：motoko selinux setenforce 0|1|Enforcing|Permissive"); eprint_nl(); return 2; }
        return sl_cmd_setenforce(argv(3));
    }
    if strcmp(sub, "mode") == 0 {
        if ac < 4 { eprint("用法：motoko selinux mode permissive|enforcing"); eprint_nl(); return 2; }
        return sl_cmd_mode(argv(3));
    }
    if strcmp(sub, "context") == 0 {
        if ac < 4 { return sl_cmd_context("/"); }
        return sl_cmd_context(argv(3));
    }
    if strcmp(sub, "label") == 0 {
        if ac < 4 { eprint("用法：motoko selinux label <路径> [上下文]"); eprint_nl(); return 2; }
        if ac >= 5 { return sl_cmd_label(argv(3), argv(4)); }
        return sl_cmd_label(argv(3), 0);
    }
    if strcmp(sub, "restorecon") == 0 || strcmp(sub, "relabel") == 0 { return sl_cmd_restorecon2(ac); }
    if strcmp(sub, "check") == 0 {
        if ac < 5 { eprint("用法：motoko selinux check <路径> <read|write|exec> [域]"); eprint_nl(); return 2; }
        if ac >= 6 { return sl_cmd_check(argv(3), argv(4), argv(5)); }
        return sl_cmd_check(argv(3), argv(4), "motoko");
    }
    if strcmp(sub, "policy") == 0 { return sl_cmd_policy(); }
    if strcmp(sub, "audit") == 0 {
        if ac >= 4 { return sl_cmd_audit(atoi(argv(3))); }
        return sl_cmd_audit(20);
    }
    if strcmp(sub, "domains") == 0 { return sl_cmd_domains(); }
    if strcmp(sub, "sestatus") == 0 { return sl_cmd_sestatus(); }
    if strcmp(sub, "selinuxenabled") == 0 { return sl_cmd_selinuxenabled(); }
    if strcmp(sub, "chcon") == 0 { return sl_cmd_chcon(ac); }
    if strcmp(sub, "matchpathcon") == 0 { return sl_cmd_matchpathcon(ac); }
    if strcmp(sub, "runcon") == 0 { return sl_cmd_runcon(ac); }
    return sl_cmd_help();
}

fn sl_cmd_help() -> i64 {
    print("motoko selinux — Motoko 用户空间 SELinux 兼容层"); print_nl();
    print("  status                    查看模式、策略、标签库、审计"); print_nl();
    print("  getenforce                输出 Enforcing / Permissive"); print_nl();
    print("  setenforce 0|1            切换当前模式"); print_nl();
    print("  mode permissive|enforcing 写入 /etc/selinux/config 并切换"); print_nl();
    print("  context <路径>            查看路径上下文"); print_nl();
    print("  label <路径> [上下文]     设置/查询虚拟文件标签"); print_nl();
    print("  restorecon [路径]         按 file_contexts 重建标签"); print_nl();
    print("  check <路径> <权限> [域]  策略检查（read/write/exec）"); print_nl();
    print("  policy                    列出 allow 规则"); print_nl();
    print("  audit [N]                 最近 N 条审计"); print_nl();
    print("说明：标签保存在 /data/motoko/security/labels.tsv；不写 Android 系统的 SELinux，"); print_nl();
    print("      也不接管 Android 内核 LSM。"); print_nl();
    return 0;
}


# ---------------------------------------------------------------- 整机入口
# /usr/bin/motoko 现在是这份二进制的本体：分派、转发、帮助、shell 启动
# 全部由墨语言完成。旧 bash 入口归档在 docs/legacy/motoko.bash，不再进系统主路径。

var ENVBUF: [16384] byte = 0;
var ENVSLOT: [8192] byte = 0;
var ENVARR: [400] i64 = 0;
var ENVN: i64 = 0;
var ENVSL: i64 = 0;
var ENVOK: i64 = 0;

fn env_add(k: i64, v: i64) -> i64 {
    if v == 0 { return 0; }
    let o: i64 = ENVSL * 400;
    let n: i64 = sl_pj(&ENVSLOT + o, k, v);
    store8(&ENVSLOT + o + n, 0);
    store64(&ENVARR + ENVN * 8, &ENVSLOT + o);
    ENVN = ENVN + 1;
    ENVSL = ENVSL + 1;
    return 0;
}

# 子进程继承环境。/proc/self/environ 是 "K=V\0…\0" 整块，可以直接当 envp 用；
# proot / 容器里读不到时退回 getenv 拼一份能用的最小环境（不能让孩子裸奔）。
fn env_scan(n: i64, i0: i64) -> i64 {
    let eq: i64 = 0;
    let i: i64 = i0;
    if n > 0 {
        while i < n { if load8(&ENVBUF + i) == 61 { eq = 1; } i = i + 1; }
    }
    return eq;
}

fn env_inherit() -> i64 {
    if ENVOK == 1 { return &ENVARR; }
    let n: i64 = read_file("/proc/self/environ", &ENVBUF, 16000);
    let i: i64 = 0;
    let eq: i64 = env_scan(n, 0);
    if eq == 0 { n = read_file("/proc/1/environ", &ENVBUF, 16000); eq = env_scan(n, 0); }
    if eq == 1 {
        store8(&ENVBUF + n, 0);
        let st: i64 = 0;
        i = 0;
        while i <= n && ENVN < 380 {
            if st == 0 { store64(&ENVARR + ENVN * 8, &ENVBUF + i); ENVN = ENVN + 1; st = 1; }
            if load8(&ENVBUF + i) == 0 { st = 0; }
            i = i + 1;
        }
    } else {
        # 两个 /proc/*/environ 都读不到（容器 / 受限 proot）：给一份能干活的最小环境。
        # 不假装这是完整继承——转发目标只依赖 PATH/HOME/TERM/TMPDIR 这几项。
        env_add("PATH=", "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin");
        env_add("HOME=", "/root");
        env_add("TERM=", "xterm-256color");
        env_add("LANG=", "C.UTF-8");
        env_add("LC_ALL=", "C.UTF-8");
        env_add("TMPDIR=", "/tmp");
        env_add("TZ=", "Asia/Shanghai");
    }
    store64(&ENVARR + ENVN * 8, 0);
    ENVOK = 1;
    return &ENVARR;
}

# 转发：argv[from..ac) 作为参数传给 path（argv[0] 用 path 本身）
fn exec_from(path: i64, ac: i64, from: i64) -> i64 {
    let e: i64 = env_inherit();
    store64(&KAV, path);
    let i: i64 = 0;
    while from + i < ac && i < 30 {
        store64(&KAV + (i + 1) * 8, argv(from + i));
        i = i + 1;
    }
    store64(&KAV + (i + 1) * 8, 0);
    syscall(59, path, &KAV, e, 0, 0, 0);
    eprint("exec 失败（二进制缺失或不可执行）："); eprint(path); eprint_nl();
    return 127;
}

fn exec_simple(path: i64) -> i64 {
    let e: i64 = env_inherit();
    store64(&KAV, path);
    store64(&KAV + 8, 0);
    syscall(59, path, &KAV, e, 0, 0, 0);
    eprint("exec 失败（二进制缺失或不可执行）："); eprint(path); eprint_nl();
    return 127;
}

fn endswith(s: i64, suf: i64) -> i64 {
    let n: i64 = strlen(s);
    let m: i64 = strlen(suf);
    if m == 0 { return 0; }
    if m > n { return 0; }
    let i: i64 = 0;
    while i < m {
        if load8(s + n - m + i) != load8(suf + i) { return 0; }
        i = i + 1;
    }
    return 1;
}

var HPB: [1024] byte = 0;
var HPC: [16384] byte = 0;

fn help_topic(t: i64) -> i64 {
    if strcmp(t, "linux") == 0 { return cmd_linux_help(); }
    sl_pj(&HPB, "/usr/share/motoko/help/", t);
    strcat(&HPB, ".txt");
    let n: i64 = read_file(&HPB, &HPC, 16000);
    if n > 0 { print(&HPC); return 0; }
    eprint("未知帮助主题："); eprint(t); eprint_nl();
    eprint("可选：all pkg compat kernel data selinux shell doctor init linux\n");
    return 1;
}

fn cmd_help(ac: i64) -> i64 {
    if ac < 3 { return help_topic("all"); }
    if strcmp(argv(2), "full") == 0 { return help_topic("all"); }
    if strcmp(argv(2), "-a") == 0 { return help_topic("all"); }
    return help_topic(argv(2));
}

fn rd_link(p: i64, dst: i64) -> i64 {
    let r: i64 = syscall(89, p, dst, 500, 0, 0, 0);
    if r > 0 { store8(dst + r, 0); return r; }
    return 0 - 1;
}

fn cmd_shell(ac: i64) -> i64 {
    if ac >= 3 {
        if strcmp(argv(2), "bash") == 0 {
            let e: i64 = env_inherit();
            store64(&KAV, "-bash");
            store64(&KAV + 8, "-l");
            store64(&KAV + 16, 0);
            syscall(59, "/bin/bash", &KAV, e, 0, 0, 0);
            eprint("exec 失败：/bin/bash（兼容 shell 未安装）\n");
            return 127;
        }
    }
    print("\x1b[1mMotoko Shell\x1b[0m\n");
    print("  默认 shell : msh（Motoko Shell，/usr/bin/msh）\n");
    print("  /bin/sh    : ");
    if rd_link("/bin/sh", &HPB) > 0 { print(&HPB); } else { print("（缺链接）"); }
    print_nl();
    print("  /bin/bash  : ");
    if fs_file_exists("/bin/bash") == 1 { print("兼容层（不是系统本体）"); } else { print("未安装"); }
    print_nl();
    print("  bash 模式  : motoko shell bash\n");
    print("  说明       : msh 是系统本体；bash 只作为兼容 shell\n");
    return 0;
}

fn init_run_do(svc: i64) -> i64 {
    if fs_file_exists("/usr/lib/motoko/bin/moinit") != 1 {
        eprint("moinit 缺失：/usr/lib/motoko/bin/moinit\n"); return 1;
    }
    if fs_file_exists(svc) != 1 { print("[init] 服务表不存在，将空闲待命："); print(svc); print_nl(); }
    print("\x1b[1mMotoko init\x1b[0m（前台）  服务表: "); print(svc); print_nl();
    let e: i64 = env_inherit();
    store64(&KAV, "moinit");
    store64(&KAV + 8, svc);
    store64(&KAV + 16, 0);
    syscall(59, "/usr/lib/motoko/bin/moinit", &KAV, e, 0, 0, 0);
    eprint("exec 失败：/usr/lib/motoko/bin/moinit\n");
    return 127;
}

fn cmd_init_run(ac: i64) -> i64 {
    if ac >= 4 { return init_run_do(argv(3)); }
    return init_run_do("/etc/motoko/services.conf");
}

fn init_start_do(svc: i64) -> i64 {
    let ip: i64 = init_pid();
    if ip > 0 {
        if is_alive(ip) == 1 { print("init 已在运行 pid="); print_i64(ip); print_nl(); return 0; }
    }
    if fs_file_exists("/usr/lib/motoko/bin/moinit") != 1 {
        eprint("moinit 缺失：/usr/lib/motoko/bin/moinit\n"); return 1;
    }
    if fs_file_exists(svc) != 1 { print("[init] 服务表不存在，将空闲待命："); print(svc); print_nl(); }
    let e: i64 = env_inherit();
    store64(&KAV, "moinit");
    store64(&KAV + 8, "--daemon");
    store64(&KAV + 16, svc);
    store64(&KAV + 24, 0);
    let pid: i64 = syscall(57, 0, 0, 0, 0, 0, 0);
    if pid == 0 {
        syscall(59, "/usr/lib/motoko/bin/moinit", &KAV, e, 0, 0, 0);
        syscall(60, 127, 0, 0, 0, 0, 0);
    }
    let w: i64 = 0;
    while w < 40 {
        let p2: i64 = init_pid();
        if p2 > 0 {
            print("init 已启动 pid="); print_i64(p2); print("  服务表="); print(svc); print_nl();
            print("  status / reload / stop 分别查看、热重载、优雅停止\n");
            return 0;
        }
        usleep_safe(100000);
        w = w + 1;
    }
    eprint("init 未能写出 init.pid（详见 /var/run/motoko/init.log 或 /tmp/motoko/init.log）\n");
    return 1;
}

fn cmd_init_start(ac: i64) -> i64 {
    if ac >= 4 { return init_start_do(argv(3)); }
    return init_start_do("/etc/motoko/services.conf");
}

# deb/apk 走兼容层，其余走原生包管理器
fn cmd_pkg(ac: i64) -> i64 {
    if ac >= 3 {
        if strcmp(argv(2), "deb") == 0 { return exec_from("/usr/lib/motoko/bin/motoko-compat", ac, 2); }
        if strcmp(argv(2), "apk") == 0 { return exec_from("/usr/lib/motoko/bin/motoko-compat", ac, 2); }
        if strcmp(argv(2), "install") == 0 && ac >= 4 {
            if endswith(argv(3), ".deb") == 1 {
                store64(&KAV, "/usr/lib/motoko/bin/motoko-compat");
                store64(&KAV + 8, "deb");
                store64(&KAV + 16, "install");
                store64(&KAV + 24, argv(3));
                store64(&KAV + 32, 0);
                let e1: i64 = env_inherit();
                syscall(59, "/usr/lib/motoko/bin/motoko-compat", &KAV, e1, 0, 0, 0);
                eprint("exec 失败：motoko-compat\n");
                return 127;
            }
            if endswith(argv(3), ".apk") == 1 {
                store64(&KAV, "/usr/lib/motoko/bin/motoko-compat");
                store64(&KAV + 8, "apk");
                store64(&KAV + 16, "install");
                store64(&KAV + 24, argv(3));
                store64(&KAV + 32, 0);
                let e2: i64 = env_inherit();
                syscall(59, "/usr/lib/motoko/bin/motoko-compat", &KAV, e2, 0, 0, 0);
                eprint("exec 失败：motoko-compat\n");
                return 127;
            }
        }
    }
    return exec_from("/usr/lib/motoko/bin/motoko-pkg", ac, 2);
}

# motoko build <目录> → motoko-pkg build <目录>（build 是 pkg 的子命令）
fn cmd_build(ac: i64) -> i64 {
    let e: i64 = env_inherit();
    store64(&KAV, "/usr/lib/motoko/bin/motoko-pkg");
    store64(&KAV + 8, "build");
    let i: i64 = 0;
    while 2 + i < ac && i < 28 {
        store64(&KAV + (i + 2) * 8, argv(2 + i));
        i = i + 1;
    }
    store64(&KAV + (i + 2) * 8, 0);
    syscall(59, "/usr/lib/motoko/bin/motoko-pkg", &KAV, e, 0, 0, 0);
    eprint("exec 失败：motoko-pkg\n");
    return 127;
}

fn cmd_run(ac: i64) -> i64 {
    if ac < 3 { print("用法：motoko run <静态ELF> [参数...]\n"); return 1; }
    if sh_is_exec("/usr/bin/mmk") != 1 { d_bad("执行器缺失：/usr/bin/mmk"); return 1; }
    return k_exec("/usr/bin/mmk", ac, 2);
}

# ---------------------------------------------------------------- applet
# 26 个 shim 原来是 bash 脚本（case/for/$(...)/${1:-} 全靠 bash 解释）。
# 现在全部是指向本二进制的符号链接，按 argv[0] 的 basename 分派 —— busybox 的形态。
# 发行版的命令面因此不再有 bash 中间层：逻辑、转发、错误输出都是墨语言。

var APNM: [128] byte = 0;
var APR: [16] i64 = 0;
var APB1: [1024] byte = 0;
var APB2: [1024] byte = 0;
var APB3: [1024] byte = 0;
var APCTX: [512] byte = 0;
var APV: [8] i64 = 0;
var APZ: i64 = 0;
var APA: i64 = 0;
var APD: i64 = 0;
var APL: i64 = 0;
var APSC: i64 = 0;
var APOUT: [65536] byte = 0;   # sh_capture() 的输出缓冲（SH_OUT 默认是 0，不接上会写空指针）

fn ap_base(p: i64, dst: i64) -> i64 {
    let n: i64 = strlen(p);
    let i: i64 = 0;
    let s: i64 = 0;
    while i < n {
        if load8(p + i) == 47 { s = i + 1; }
        i = i + 1;
    }
    let j: i64 = 0;
    while load8(p + s + j) != 0 {
        store8(dst + j, load8(p + s + j));
        j = j + 1;
    }
    store8(dst + j, 0);
    return j;
}

fn ap_is(nm: i64) -> i64 {
    if strcmp(nm, "ls") == 0 { return 1; }
    if strcmp(nm, "id") == 0 { return 1; }
    if strcmp(nm, "uptime") == 0 { return 1; }
    if strcmp(nm, "locale") == 0 { return 1; }
    if strcmp(nm, "rish") == 0 { return 1; }
    if strcmp(nm, "systemctl") == 0 { return 1; }
    if strcmp(nm, "apt") == 0 { return 1; }
    if strcmp(nm, "apt-get") == 0 { return 1; }
    if strcmp(nm, "dpkg") == 0 { return 1; }
    if strcmp(nm, "dpkg-query") == 0 { return 1; }
    if strcmp(nm, "apk") == 0 { return 1; }
    if strcmp(nm, "tmux") == 0 { return 1; }
    if strcmp(nm, "mouser") == 0 { return 1; }
    if strcmp(nm, "mux") == 0 { return 1; }
    if strcmp(nm, "msh-mo") == 0 { return 1; }
    if strcmp(nm, "sysinfo") == 0 { return 1; }
    if strcmp(nm, "chcon") == 0 { return 1; }
    if strcmp(nm, "restorecon") == 0 { return 1; }
    if strcmp(nm, "matchpathcon") == 0 { return 1; }
    if strcmp(nm, "runcon") == 0 { return 1; }
    if strcmp(nm, "getenforce") == 0 { return 1; }
    if strcmp(nm, "setenforce") == 0 { return 1; }
    if strcmp(nm, "sestatus") == 0 { return 1; }
    if strcmp(nm, "selinuxenabled") == 0 { return 1; }
    return 0;
}

# 转发：argv[0]=path，a1/a2 是前置参数（0 表示没有），argv[from..ac) 追加。
fn ap_exec(path: i64, a1: i64, a2: i64, ac: i64, from: i64) -> i64 {
    store64(&APR, path);
    let k: i64 = 1;
    if a1 != 0 { store64(&APR + 8, a1); k = 2; }
    if a2 != 0 { store64(&APR + 16, a2); k = 3; }
    let i: i64 = 0;
    while from + i < ac && k + i < 13 {
        store64(&APR + (k + i) * 8, argv(from + i));
        i = i + 1;
    }
    store64(&APR + (k + i) * 8, 0);
    let e: i64 = env_inherit();
    syscall(59, path, &APR, e, 0, 0, 0);
    eprint("exec 失败（缺失或不可执行）：");
    eprint(path);
    eprint_nl();
    return 127;
}

# 同一路径 exec 自己，用来把 applet 名翻译成标准子命令（chcon → selinux chcon）
fn ap_self(a1: i64, a2: i64, ac: i64) -> i64 {
    let p: i64 = argv(0);
    return ap_exec(p, a1, a2, ac, 1);
}

# fork 版本（需要循环跑多个目标、收集退出码时用）
fn ap_run(path: i64, a1: i64, a2: i64, ac: i64, from: i64) -> i64 {
    let pid: i64 = sh_fork();
    if pid == 0 { sh_exit(ap_exec(path, a1, a2, ac, from)); }
    return sh_wait(pid);
}

fn ap_run4(path: i64, a1: i64, a2: i64, a3: i64) -> i64 {
    let pid: i64 = sh_fork();
    if pid == 0 {
        store64(&APV, path);
        store64(&APV + 8, a1);
        store64(&APV + 16, a2);
        store64(&APV + 24, a3);
        store64(&APV + 32, 0);
        let e: i64 = env_inherit();
        syscall(59, path, &APV, e, 0, 0, 0);
        sh_exit(127);
    }
    return sh_wait(pid);
}

fn ap_env(nm: i64, dst: i64, dflt: i64) -> i64 {
    let kl: i64 = strlen(nm);
    let i: i64 = 0;
    while load64(&ENVARR + i * 8) != 0 {
        let s: i64 = load64(&ENVARR + i * 8);
        let k: i64 = 0;
        let m: i64 = 1;
        while k < kl {
            if load8(s + k) != load8(nm + k) { m = 0; k = kl; }
            else { k = k + 1; }
        }
        if m == 1 && load8(s + kl) == 61 {
            let j: i64 = 0;
            while load8(s + kl + 1 + j) != 0 {
                store8(dst + j, load8(s + kl + 1 + j));
                j = j + 1;
            }
            store8(dst + j, 0);
            return j;
        }
        i = i + 1;
    }
    if dflt != 0 {
        let d: i64 = strlen(dflt);
        memcpy(dst, dflt, d + 1);
        return d;
    }
    store8(dst, 0);
    return 0;
}

# 对齐打印：上下文占 32 列，再一个空格（对齐 `ls -Z` / `printf '%-32s %s'` 口径）
fn ap_emit(ctx: i64, text: i64) -> i64 {
    print(ctx);
    let i: i64 = strlen(ctx);
    while i < 32 { print(" "); i = i + 1; }
    print(" ");
    print(text);
    print_nl();
    return 0;
}

fn ap_ctx(p: i64, dst: i64) -> i64 {
    if APSC == 0 { sl_init(); APSC = 1; }
    sl_canon(p, &SL_A);
    sl_ctx_get(&SL_A, dst);
    return 0;
}

# 把一段多行文本按行加前缀（ls -l 的输出）
fn ap_lines(buf: i64, ctx: i64) -> i64 {
    let i: i64 = 0;
    let st: i64 = 0;
    while 1 {
        let c: i64 = load8(buf + i);
        if c == 10 || c == 0 {
            store8(buf + i, 0);
            if i > st { ap_emit(ctx, buf + st); }
            if c == 0 { return 0; }
            st = i + 1;
        }
        i = i + 1;
    }
}

fn ap_ls_one(p: i64) -> i64 {
    if is_dir(p) == 1 && APD == 0 {
        if APL == 1 {
            store64(&APV, "/bin/ls");
            let k: i64 = 1;
            if APA == 1 {
                store64(&APV + 8, "-la");
            } else {
                store64(&APV + 8, "-l");
            }
            store64(&APV + 16, p);
            store64(&APV + 24, 0);
            sh_capture(&APV);
            ap_ctx(p, &APCTX);
            ap_lines(SH_OUT, &APCTX);
        } else {
            if APSC == 0 { sl_init(); APSC = 1; }
            let v: i64 = dir_list(p);
            if v < 0 { return 0; }
            let n: i64 = vec_len(v);
            let j: i64 = 0;
            while j < n {
                let nm: i64 = vec_get(v, j);
                if APA == 1 || load8(nm) != 46 {
                    let o: i64 = sl_pj(&APB2, p, "/");
                    sl_pj(&APB2 + o, nm, "");
                    ap_ctx(&APB2, &APCTX);
                    ap_emit(&APCTX, nm);
                }
                j = j + 1;
            }
        }
    } else {
        ap_ctx(p, &APCTX);
        ap_emit(&APCTX, p);
    }
    return 0;
}

fn ap_ls(ac: i64) -> i64 {
    APZ = 0;
    APA = 0;
    APD = 0;
    APL = 0;
    let i: i64 = 1;
    while i < ac {
        let a: i64 = argv(i);
        if strcmp(a, "--context") == 0 { APZ = 1; }
        else if load8(a) == 45 && load8(a + 1) != 45 {
            let k: i64 = 1;
            while load8(a + k) != 0 {
                let c: i64 = load8(a + k);
                if c == 90 { APZ = 1; }
                if c == 97 { APA = 1; }
                if c == 100 { APD = 1; }
                if c == 108 { APL = 1; }
                k = k + 1;
            }
        }
        i = i + 1;
    }
    if APZ == 0 { return ap_exec("/bin/ls", 0, 0, ac, 1); }
    let np: i64 = 0;
    i = 1;
    while i < ac {
        if load8(argv(i)) != 45 { np = np + 1; }
        i = i + 1;
    }
    if np == 0 { ap_ls_one("."); return 0; }
    i = 1;
    while i < ac {
        if load8(argv(i)) != 45 { ap_ls_one(argv(i)); }
        i = i + 1;
    }
    return 0;
}

fn ap_id(ac: i64) -> i64 {
    let z: i64 = 0;
    let i: i64 = 1;
    while i < ac {
        let a: i64 = argv(i);
        if strcmp(a, "-Z") == 0 { z = 1; }
        if strcmp(a, "--context") == 0 { z = 1; }
        i = i + 1;
    }
    if z == 0 { return ap_exec("/usr/bin/id", 0, 0, ac, 1); }
    ap_env("MOTOKO_DOMAIN", &APB1, "motoko");
    print("u:r:");
    print(&APB1);
    print(":s0");
    print_nl();
    return 0;
}

fn ap_p2(v: i64) -> i64 {
    if v < 10 { print("0"); }
    print_i64(v);
    return 0;
}

fn ap_uptime(ac: i64) -> i64 {
    if sh_is_exec("/usr/bin/uptime") == 1 {
        store64(&APV, "/usr/bin/uptime");
        let k: i64 = 1;
        let i: i64 = 1;
        while i < ac && k < 6 {
            store64(&APV + k * 8, argv(i));
            k = k + 1;
            i = i + 1;
        }
        store64(&APV + k * 8, 0);
        let rc: i64 = sh_capture(&APV);
        if rc >= 0 && strlen(SH_OUT) > 0 {
            if strstr(SH_OUT, "Cannot get") < 0 && strstr(SH_OUT, "Permission denied") < 0 {
                print(SH_OUT);
                return 0;
            }
        }
    }
    let n: i64 = read_file("/proc/uptime", &APB1, 512);
    if n <= 0 {
        eprint("uptime: cannot read /proc/uptime");
        eprint_nl();
        return 1;
    }
    let v: i64 = 0;
    let i: i64 = 0;
    let dg: i64 = 1;
    while i < n {
        let c: i64 = load8(&APB1 + i);
        if c < 48 || c > 57 { dg = 0; }
        if dg == 1 { v = v * 10 + (c - 48); }
        i = i + 1;
    }
    let d: i64 = v / 86400;
    let h: i64 = (v - d * 86400) / 3600;
    let m: i64 = (v - d * 86400 - h * 3600) / 60;
    # 本地时间：syscall(201) 给 UTC 秒；TZ 是 PRC / Asia/Shanghai 时按 +8 显示
    let t: i64 = syscall(201, 0, 0, 0, 0, 0, 0);
    let off: i64 = 28800;
    ap_env("TZ", &APB3, "PRC");
    if strstr(&APB3, "Shanghai") < 0 && strcmp(&APB3, "PRC") != 0 && strcmp(&APB3, "Asia/Chongqing") != 0 {
        off = 0;
    }
    let loc: i64 = t + off;
    let sod: i64 = loc - (loc / 86400) * 86400;
    print(" ");
    ap_p2(sod / 3600);
    print(":");
    ap_p2((sod - (sod / 3600) * 3600) / 60);
    print(":");
    ap_p2(sod - (sod / 60) * 60);
    print(" up ");
    if d > 0 {
        print_i64(d);
        if d == 1 { print(" day, "); } else { print(" days, "); }
    }
    print_i64(h);
    print(":");
    ap_p2(m);
    print_nl();
    return 0;
}

fn ap_lckey(nm: i64) -> i64 {
    ap_env(nm, &APB1, 0);
    if strlen(&APB1) == 0 {
        ap_env("LC_ALL", &APB2, 0);
        if strlen(&APB2) == 0 { ap_env("LANG", &APB2, "C.UTF-8"); }
        memcpy(&APB1, &APB2, strlen(&APB2) + 1);
    }
    print(nm);
    print("=\"");
    print(&APB1);
    print("\"");
    print_nl();
    return 0;
}

fn ap_locale(ac: i64) -> i64 {
    if strcmp(argv(0), "/usr/bin/locale") != 0 && sh_is_exec("/usr/bin/locale") == 1 {
        return ap_exec("/usr/bin/locale", 0, 0, ac, 1);
    }
    if ac < 2 {
        ap_env("LANG", &APB1, "C.UTF-8");
        print("LANG=");
        print(&APB1);
        print_nl();
        ap_lckey("LC_CTYPE");
        ap_lckey("LC_NUMERIC");
        ap_lckey("LC_TIME");
        ap_lckey("LC_COLLATE");
        ap_lckey("LC_MONETARY");
        ap_lckey("LC_MESSAGES");
        ap_lckey("LC_PAPER");
        ap_lckey("LC_NAME");
        ap_lckey("LC_ADDRESS");
        ap_lckey("LC_TELEPHONE");
        ap_lckey("LC_MEASUREMENT");
        ap_lckey("LC_IDENTIFICATION");
        ap_env("LC_ALL", &APB2, "");
        print("LC_ALL=");
        print(&APB2);
        print_nl();
        return 0;
    }
    if strcmp(argv(1), "-a") == 0 || strcmp(argv(1), "--all-locales") == 0 {
        print("C\nC.utf8\nPOSIX\n");
        return 0;
    }
    if strcmp(argv(1), "-m") == 0 || strcmp(argv(1), "--charmaps") == 0 {
        print("UTF-8\n");
        return 0;
    }
    eprint("locale: unsupported option '");
    eprint(argv(1));
    eprint("' in Motoko's fallback helper");
    eprint_nl();
    return 1;
}

fn ap_rish(ac: i64) -> i64 {
    ap_env("RISH_DEX", &APB1, "/opt/motoko/rish/rish_shizuku.dex");
    if is_file(&APB1) != 1 {
        eprint("rish: missing ");
        eprint(&APB1);
        eprint_nl();
        return 127;
    }
    # Android 14+ 拒绝可写 dex；app uid 自己去掉写位
    chmod(&APB1, 256);
    sl_pj(&APB2, "-Djava.class.path=", &APB1);
    store64(&APV, "/system/bin/app_process");
    store64(&APV + 8, &APB2);
    store64(&APV + 16, "/system/bin");
    store64(&APV + 24, "--nice-name=rish");
    store64(&APV + 32, "rikka.shizuku.shell.ShizukuShellLoader");
    let k: i64 = 5;
    let i: i64 = 1;
    while i < ac && k < 7 {
        store64(&APV + k * 8, argv(i));
        k = k + 1;
        i = i + 1;
    }
    store64(&APV + k * 8, 0);
    let e: i64 = env_inherit();
    syscall(59, "/system/bin/app_process", &APV, e, 0, 0, 0);
    eprint("rish: cannot exec /system/bin/app_process");
    eprint_nl();
    return 127;
}

fn ap_systemctl() -> i64 {
    eprint("systemctl: Motoko has no systemd (proot user-space); use 'motoko doctor' for service/health checks");
    eprint_nl();
    return 1;
}

fn ap_apt_bad() -> i64 {
    eprint("apt 是 Ubuntu/Debian 兼容命令，不是 Motoko 的系统包管理器。");
    eprint_nl();
    eprint("请用：motoko pkg install <包>；安装 deb：motoko compat deb install <file.deb>");
    eprint_nl();
    return 2;
}

fn ap_apt(ac: i64) -> i64 {
    if ac < 2 { return ap_apt_bad(); }
    let s: i64 = argv(1);
    if strcmp(s, "install") == 0 {
        let found: i64 = 0;
        let i: i64 = 2;
        while i < ac {
            let f: i64 = argv(i);
            if str_ends_with(f, ".deb") == 1 {
                found = 1;
                let rc: i64 = ap_run4("/usr/lib/motoko/bin/motoko-compat", "deb", "install", f);
                if rc != 0 { return rc; }
            }
            i = i + 1;
        }
        if found == 1 { return 0; }
        eprint("apt 不联网安装；请下载 .deb 后执行 apt install <file.deb>。");
        eprint_nl();
        eprint("Motoko 原生包请用：motoko pkg install <包>。");
        eprint_nl();
        return 2;
    }
    if strcmp(s, "list") == 0 { return ap_exec("/usr/lib/motoko/bin/motoko-compat", "deb", "list", ac, ac); }
    if strcmp(s, "show") == 0 || strcmp(s, "info") == 0 {
        let i2: i64 = 2;
        while i2 < ac {
            let rc2: i64 = ap_run4("/usr/lib/motoko/bin/motoko-compat", "deb", "info", argv(i2));
            if rc2 != 0 { return rc2; }
            i2 = i2 + 1;
        }
        return 0;
    }
    if strcmp(s, "remove") == 0 || strcmp(s, "purge") == 0 || strcmp(s, "autoremove") == 0 {
        let i3: i64 = 2;
        while i3 < ac {
            let rc3: i64 = ap_run4("/usr/lib/motoko/bin/motoko-compat", "deb", "remove", argv(i3));
            if rc3 != 0 { return rc3; }
            i3 = i3 + 1;
        }
        return 0;
    }
    if strcmp(s, "update") == 0 { return ap_exec("/usr/bin/motoko", "pkg", "update", ac, ac); }
    if strcmp(s, "search") == 0 { return ap_exec("/usr/bin/motoko", "pkg", "search", ac, 2); }
    return ap_apt_bad();
}

fn ap_dpkg_via(ac: i64, sub: i64) -> i64 {
    let i: i64 = 2;
    while i < ac {
        let rc: i64 = ap_run4("/usr/lib/motoko/bin/motoko-compat", "deb", sub, argv(i));
        if rc != 0 { return rc; }
        i = i + 1;
    }
    return 0;
}

fn ap_dpkg(nm: i64, ac: i64) -> i64 {
    if ac < 2 {
        eprint(nm);
        eprint(" 是 Debian 兼容命令；系统包管理器是 motoko pkg。");
        eprint_nl();
        eprint("用法：dpkg -i <file.deb> | -l | -s <包> | -r <包> | -L <包>");
        eprint_nl();
        return 2;
    }
    let s: i64 = argv(1);
    if strcmp(s, "-i") == 0 || strcmp(s, "--install") == 0 {
        return ap_dpkg_via(ac, "install");
    }
    if strcmp(s, "-l") == 0 || strcmp(s, "--list") == 0 {
        return ap_exec("/usr/lib/motoko/bin/motoko-compat", "deb", "list", ac, ac);
    }
    if strcmp(s, "-s") == 0 || strcmp(s, "--status") == 0 || strcmp(s, "-L") == 0 || strcmp(s, "--listfiles") == 0 {
        return ap_dpkg_via(ac, "info");
    }
    if strcmp(s, "-r") == 0 || strcmp(s, "--remove") == 0 || strcmp(s, "-P") == 0 || strcmp(s, "--purge") == 0 {
        return ap_dpkg_via(ac, "remove");
    }
    eprint(nm);
    eprint(" 是 Debian 兼容命令；系统包管理器是 motoko pkg。");
    eprint_nl();
    return 2;
}

var APT_ABI: [64] byte = 0;
var APT_TR: [64] byte = 0;
var APT_GL: [256] byte = 0;
var APT_DB: [256] byte = 0;
var APT_BIN: [512] byte = 0;
var APT_LIB: [1024] byte = 0;

fn ap_tmux_c(ac: i64, from: i64) -> i64 {
    uname_machine(&APB3);
    let isa: i64 = 0;
    let loader: i64 = 0;
    if strcmp(&APB3, "aarch64") == 0 || strcmp(&APB3, "arm64") == 0 {
        sl_pj(&APT_ABI, "arm64", "");
        sl_pj(&APT_TR, "aarch64-linux-gnu", "");
        sl_pj(&APT_GL, "/opt/compat/glibc/aarch64/usr/lib/aarch64-linux-gnu", "");
        sl_pj(&APT_DB, "/opt/compat/deb/root/usr/lib/aarch64-linux-gnu", "");
        loader = "/opt/compat/glibc/aarch64/usr/lib/aarch64-linux-gnu/ld-linux-aarch64.so.1";
        isa = 1;
    }
    if isa == 0 && (strcmp(&APB3, "x86_64") == 0 || strcmp(&APB3, "amd64") == 0) {
        sl_pj(&APT_ABI, "x86_64", "");
        sl_pj(&APT_TR, "x86_64-linux-gnu", "");
        sl_pj(&APT_GL, "/opt/compat/glibc/x86_64/usr/lib/x86_64-linux-gnu", "");
        sl_pj(&APT_DB, "/opt/compat/deb/root/usr/lib/x86_64-linux-gnu", "");
        loader = "/opt/compat/glibc/x86_64/usr/lib/x86_64-linux-gnu/ld-linux-x86-64.so.2";
        isa = 1;
    }
    if isa == 0 {
        eprint("tmux: unsupported machine ");
        eprint(&APB3);
        eprint_nl();
        return 1;
    }
    let o: i64 = sl_pj(&APT_BIN, "/opt/motoko/tmux/", &APT_ABI);
    sl_pj(&APT_BIN + o, "/usr/bin/tmux", "");
    if is_file(&APT_BIN) == 1 {
        let o2: i64 = sl_pj(&APT_LIB, "/opt/motoko/tmux/", &APT_ABI);
        sl_pj(&APT_LIB + o2, "/usr/lib/", &APT_TR);
        let o3: i64 = strlen(&APT_LIB);
        store8(&APT_LIB + o3, 58);
        let o4: i64 = sl_pj(&APT_LIB + o3 + 1, &APT_DB, "");
        let o5: i64 = o3 + 1 + o4;
        store8(&APT_LIB + o5, 58);
        sl_pj(&APT_LIB + o5 + 1, &APT_GL, "");
    } else {
        if sh_is_exec("/opt/compat/deb/root/usr/bin/tmux") == 1 {
            sl_pj(&APT_BIN, "/opt/compat/deb/root/usr/bin/tmux", "");
            let o6: i64 = sl_pj(&APT_LIB, &APT_DB, "");
            store8(&APT_LIB + o6, 58);
            sl_pj(&APT_LIB + o6 + 1, &APT_GL, "");
        } else {
            eprint("tmux: bundle missing and no compat package installed.");
            eprint_nl();
            eprint("      reinstall the APK or run: motoko compat deb install <tmux.deb>");
            eprint_nl();
            return 127;
        }
    }
    if is_file(loader) != 1 {
        eprint("tmux: compat glibc loader missing: ");
        eprint(loader);
        eprint_nl();
        return 1;
    }
    env_inherit();
    env_add("LD_LIBRARY_PATH=", &APT_LIB);
    return ap_exec(loader, &APT_BIN, 0, ac, from);
}

fn ap_tmux(ac: i64) -> i64 {
    ap_env("MOTOKO_TMUX_C", &APB1, "0");
    if strcmp(&APB1, "1") != 0 {
        if ac >= 2 {
            if strcmp(argv(1), "--c") == 0 || strcmp(argv(1), "--classic") == 0 {
                return ap_tmux_c(ac, 2);
            }
        }
        if sh_is_exec("/usr/lib/motoko/bin/mux") == 1 {
            return ap_exec("/usr/lib/motoko/bin/mux", 0, 0, ac, 1);
        }
    }
    return ap_tmux_c(ac, 1);
}

fn ap_dispatch(nm: i64, ac: i64) -> i64 {
    if SH_OUT == 0 { SH_OUT = &APOUT; }
    if strcmp(nm, "ls") == 0 { return ap_ls(ac); }
    if strcmp(nm, "id") == 0 { return ap_id(ac); }
    if strcmp(nm, "uptime") == 0 { return ap_uptime(ac); }
    if strcmp(nm, "locale") == 0 { return ap_locale(ac); }
    if strcmp(nm, "rish") == 0 { return ap_rish(ac); }
    if strcmp(nm, "systemctl") == 0 { return ap_systemctl(); }
    if strcmp(nm, "apt") == 0 || strcmp(nm, "apt-get") == 0 { return ap_apt(ac); }
    if strcmp(nm, "dpkg") == 0 || strcmp(nm, "dpkg-query") == 0 { return ap_dpkg(nm, ac); }
    if strcmp(nm, "apk") == 0 { return ap_exec("/usr/lib/motoko/bin/motoko-compat", "apk", 0, ac, 1); }
    if strcmp(nm, "tmux") == 0 { return ap_tmux(ac); }
    if strcmp(nm, "mouser") == 0 { return ap_exec("/usr/lib/motoko/bin/mouser", 0, 0, ac, 1); }
    if strcmp(nm, "mux") == 0 { return ap_exec("/usr/lib/motoko/bin/mux", 0, 0, ac, 1); }
    if strcmp(nm, "msh-mo") == 0 { return ap_exec("/usr/bin/msh", 0, 0, ac, 1); }
    if strcmp(nm, "sysinfo") == 0 { return cmd_info(); }
    if strcmp(nm, "chcon") == 0 { return ap_self("selinux", "chcon", ac); }
    if strcmp(nm, "restorecon") == 0 { return ap_self("selinux", "restorecon", ac); }
    if strcmp(nm, "matchpathcon") == 0 { return ap_self("selinux", "matchpathcon", ac); }
    if strcmp(nm, "runcon") == 0 { return ap_self("selinux", "runcon", ac); }
    if strcmp(nm, "getenforce") == 0 { return ap_self("selinux", "getenforce", ac); }
    if strcmp(nm, "setenforce") == 0 { return ap_self("selinux", "setenforce", ac); }
    if strcmp(nm, "sestatus") == 0 { return ap_self("selinux", "sestatus", ac); }
    if strcmp(nm, "selinuxenabled") == 0 { return ap_self("selinux", "selinuxenabled", ac); }
    return 127;
}

fn main() -> i64 {
    if heap_ready() == 0 { heap_init(); }
    # busybox 式分派：命令名是符号链接，按 argv[0] 决定行为
    ap_base(argv(0), &APNM);
    if ap_is(&APNM) == 1 { return ap_dispatch(&APNM, argc()); }
    if argc() < 2 { return cmd_help(1); }
    if strcmp(argv(1), "info") == 0 { return cmd_info(); }
    if strcmp(argv(1), "version") == 0 { return cmd_version(); }
    if strcmp(argv(1), "service") == 0 || strcmp(argv(1), "svc") == 0 { return cmd_service(); }
    if strcmp(argv(1), "boot") == 0 { return cmd_boot(); }
    if strcmp(argv(1), "doctor") == 0 { return cmd_doctor(); }
    if strcmp(argv(1), "linux") == 0 { return cmd_linux(argc()); }
    if strcmp(argv(1), "kernel") == 0 { return cmd_kernel(argc()); }
    if strcmp(argv(1), "data") == 0 { return cmd_data(argc()); }
    if strcmp(argv(1), "selinux") == 0 { return cmd_selinux(argc()); }
    if strcmp(argv(1), "help") == 0 { return cmd_help(argc()); }
    if strcmp(argv(1), "--help") == 0 { return cmd_help(argc()); }
    if strcmp(argv(1), "-h") == 0 { return cmd_help(argc()); }
    if strcmp(argv(1), "commands") == 0 { return help_topic("all"); }
    if strcmp(argv(1), "shell") == 0 { return cmd_shell(argc()); }
    if strcmp(argv(1), "pkg") == 0 { return cmd_pkg(argc()); }
    if strcmp(argv(1), "build") == 0 { return cmd_build(argc()); }
    if strcmp(argv(1), "compat") == 0 { return exec_from("/usr/lib/motoko/bin/motoko-compat", argc(), 2); }
    if strcmp(argv(1), "mo2x") == 0 { return exec_from("/usr/lib/motoko/bin/mo2x", argc(), 2); }
    if strcmp(argv(1), "mux") == 0 { return exec_from("/usr/lib/motoko/bin/mux", argc(), 2); }
    if strcmp(argv(1), "run") == 0 { return cmd_run(argc()); }
    if strcmp(argv(1), "init") == 0 {
        if argc() < 3 { return cmd_init_status(); }
        if strcmp(argv(2), "status") == 0 { return cmd_init_status(); }
        if strcmp(argv(2), "reload") == 0 { return cmd_init_reload(); }
        if strcmp(argv(2), "stop") == 0 { return cmd_init_stop(); }
        if strcmp(argv(2), "restart") == 0 { return cmd_init_restart(argc()); }
        if strcmp(argv(2), "list") == 0 { return cmd_init_list(); }
        if strcmp(argv(2), "enable") == 0 {
            if argc() < 5 { print("用法：motoko init enable <名> \"命令 | 策略 | 延迟\" [--now]\n"); return 1; }
            let nw: i64 = 0;
            if argc() > 5 { if strcmp(argv(5), "--now") == 0 { nw = 1; } }
            return enable_core(argv(3), argv(4), nw);
        }
        if strcmp(argv(2), "disable") == 0 {
            if argc() < 4 { print("用法：motoko init disable <名> [--now]\n"); return 1; }
            let nw2: i64 = 0;
            if argc() > 4 { if strcmp(argv(4), "--now") == 0 { nw2 = 1; } }
            return cmd_init_disable(argv(3), nw2);
        }
        if strcmp(argv(2), "run") == 0 { return cmd_init_run(argc()); }
        if strcmp(argv(2), "start") == 0 { return cmd_init_start(argc()); }
        if strcmp(argv(2), "deps") == 0 { return cmd_init_deps(); }
        if strcmp(argv(2), "logs") == 0 {
            if argc() < 4 { print("用法：motoko init logs <名|序号> [行数]\n"); return 1; }
            let ln: i64 = 20;
            if argc() > 4 { ln = atoi(argv(4)); if ln <= 0 { ln = 20; } }
            return cmd_init_logs(argv(3), ln);
        }
        return usage();
    }
    return usage();
}
