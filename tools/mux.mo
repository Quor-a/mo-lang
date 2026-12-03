# mux.mo —— 墨语言终端复用器（motoko-tmux）
#
#   mux new <名>      起一个会话（后台守护，pty 里跑 shell）
#   mux attach <名>   接入会话；Ctrl-b d 分离
#   mux ls            列会话
#   mux kill <名>     结束会话
#   mux run           前台跑一个 pane（调试用）
#
# 设计：每个会话是一个常驻进程，持有 pane 的 pty master 和一个 unix socket。
# 客户端连上后，stdin 转发给 pane，pane 输出写回客户端；分离后会话继续活着。
# 全部用墨语言 + raw syscall 实现，不依赖 libc 的 forkpty/termios。

import "io.mo";
import "fs.mo";
import "str.mo";
import "dir.mo";

# ---------------- 系统调用号（x86_64；mo2x 的 mo_sys_arch 会按架构改写）
var SN_READ: i64 = 0;
var SN_WRITE: i64 = 1;
var SN_OPEN: i64 = 2;
var SN_CLOSE: i64 = 3;
var SN_IOCTL: i64 = 16;
var SN_STAT: i64 = 4;
var SN_NANOSLEEP: i64 = 35;
var SN_SOCKET: i64 = 41;
var SN_CONNECT: i64 = 42;
var SN_ACCEPT: i64 = 43;
var SN_BIND: i64 = 49;
var SN_LISTEN: i64 = 50;
var SN_FORK: i64 = 57;
var SN_EXECVE: i64 = 59;
var SN_KILL: i64 = 62;
var SN_FCNTL: i64 = 72;
var SN_UNLINK: i64 = 87;
var SN_SETSID: i64 = 112;
var SN_DUP2: i64 = 33;
var SN_EXIT: i64 = 60;

var O_RDWR: i64 = 2;
var O_NOCTTY: i64 = 256;
var O_NONBLOCK: i64 = 2048;
var F_SETFL: i64 = 4;

var TCGETS: i64 = 21505;
var TCSETS: i64 = 21506;
var TIOCSPTLCK: i64 = 1074025521;
var TIOCGPTN: i64 = 2147767344;
var TIOCSCTTY: i64 = 21518;
var TIOCSWINSZ: i64 = 1074291031;

var AF_UNIX: i64 = 1;
var SOCK_STREAM: i64 = 1;

# ---------------- 全局缓冲（避免局部大数组：moc 原生后端会段错误）
var GB: [8192] byte = 0;      # 通用读缓冲
var GB2: [512] byte = 0;      # 路径/临时
var MASTER: [8] i64 = 0;      # pane master fd
var PANEPID: [8] i64 = 0;     # pane 子进程 pid
var SESSFD: [8] i64 = 0;      # 会话监听 socket
var CLIENT: [8] i64 = 0;      # 当前客户端 fd

# ---------------- 基础工具
fn slen(s: i64) -> i64 {
    let i: i64 = 0;
    while load8(s + i) != 0 { i = i + 1; }
    return i;
}

fn sleep_ms(ms: i64) -> i64 {
    let ts: [2] i64 = 0;
    store64(&ts, ms / 1000);
    store64(&ts + 8, (ms % 1000) * 1000000);
    return syscall(SN_NANOSLEEP, &ts, 0, 0, 0, 0, 0);
}

fn cwrite(fd: i64, buf: i64, n: i64) -> i64 {
    return syscall(SN_WRITE, fd, buf, n, 0, 0, 0);
}

fn cread(fd: i64, buf: i64, n: i64) -> i64 {
    return syscall(SN_READ, fd, buf, n, 0, 0, 0);
}

fn cclose(fd: i64) -> i64 { return syscall(SN_CLOSE, fd, 0, 0, 0, 0, 0); }

fn set_nonblock(fd: i64) -> i64 {
    let fl: i64 = syscall(SN_FCNTL, fd, F_SETFL, O_NONBLOCK, 0, 0, 0);
    return fl;
}

# ---------------- 路径
fn mux_path(name: i64, dst: i64) -> i64 {
    strcpy(dst, "/tmp/mux-");
    strcat(dst, name);
    strcat(dst, ".sock");
    return 0;
}

# ---------------- unix socket
fn unix_socket() -> i64 {
    return syscall(SN_SOCKET, AF_UNIX, SOCK_STREAM, 0, 0, 0, 0);
}

fn un_addr(dst: i64, path: i64) -> i64 {
    store8(dst, AF_UNIX);
    store8(dst + 1, 0);
    let i: i64 = 0;
    while load8(path + i) != 0 {
        store8(dst + 2 + i, load8(path + i));
        i = i + 1;
    }
    store8(dst + 2 + i, 0);
    return 3 + i;
}

fn un_bind(fd: i64, path: i64) -> i64 {
    let a: [128] byte = 0;
    let n: i64 = un_addr(&a, path);
    return syscall(SN_BIND, fd, &a, n, 0, 0, 0);
}

fn un_connect(fd: i64, path: i64) -> i64 {
    let a: [128] byte = 0;
    let n: i64 = un_addr(&a, path);
    return syscall(SN_CONNECT, fd, &a, n, 0, 0, 0);
}

# ---------------- pty
fn pty_open(mfd: i64, spath: i64) -> i64 {
    let fd: i64 = syscall(SN_OPEN, "/dev/ptmx", O_RDWR, 0, 0, 0, 0);
    if fd < 0 { return -1; }
    let u: [1] i64 = 0;
    syscall(SN_IOCTL, fd, TIOCSPTLCK, &u, 0, 0, 0);
    let pn: [1] i64 = 0;
    let r: i64 = syscall(SN_IOCTL, fd, TIOCGPTN, &pn, 0, 0, 0);
    if r < 0 { return -2; }
    strcpy(spath, "/dev/pts/");
    let t: [16] byte = 0;
    utoa(load64(&pn), &t, 10);
    strcat(spath, &t);
    store64(mfd, fd);
    return 0;
}

fn spawn_pane(mfd: i64, pidp: i64) -> i64 {
    let sp: [128] byte = 0;
    if pty_open(mfd, &sp) < 0 { print("打开 pty 失败\n"); return -1; }
    let pid: i64 = syscall(SN_FORK, 0, 0, 0, 0, 0, 0);
    if pid == 0 {
        syscall(SN_SETSID, 0, 0, 0, 0, 0, 0);
        let sfd: i64 = syscall(SN_OPEN, &sp, O_RDWR, 0, 0, 0, 0);
        if sfd < 0 { syscall(SN_EXIT, 1, 0, 0, 0, 0, 0); }
        syscall(SN_IOCTL, sfd, TIOCSCTTY, 0, 0, 0, 0, 0);
        syscall(SN_DUP2, sfd, 0, 0, 0, 0, 0);
        syscall(SN_DUP2, sfd, 1, 0, 0, 0, 0);
        syscall(SN_DUP2, sfd, 2, 0, 0, 0, 0);
        if sfd > 2 { cclose(sfd); }
        let a0: [16] byte = 0;
        strcpy(&a0, "sh");
        let a1: [16] byte = 0;
        strcpy(&a1, "-i");
        let av: [3] i64 = 0;
        store64(&av, &a0);
        store64(&av + 8, &a1);
        store64(&av + 16, 0);
        syscall(SN_EXECVE, "/bin/sh", &av, 0, 0, 0, 0);
        syscall(SN_EXIT, 1, 0, 0, 0, 0, 0);
    }
    store64(pidp, pid);
    # 主端设为非阻塞，转发时不卡死
    set_nonblock(load64(mfd));
    return 0;
}

# ---------------- 原始终端（客户端用）
fn term_raw(fd: i64, save: i64) -> i64 {
    let t: [64] byte = 0;
    let r: i64 = syscall(SN_IOCTL, fd, TCGETS, &t, 0, 0, 0);
    if r < 0 { return -1; }
    let i: i64 = 0;
    while i < 64 { store8(save + i, load8(&t + i)); i = i + 1; }
    # lflag: 清 ICANON(0x2) | ECHO(0x8) | ISIG(0x1) | ECHOE 等低字节
    store8(&t + 12, load8(&t + 12) & 240);
    # iflag: 清 IXON(0x400) —— 第 2 字节 bit2
    store8(&t + 1, load8(&t + 1) & 251);
    # oflag: 清 OPOST(0x1)
    store8(&t + 4, load8(&t + 4) & 254);
    syscall(SN_IOCTL, fd, TCSETS, &t, 0, 0, 0);
    return 0;
}

fn term_restore(fd: i64, save: i64) -> i64 {
    return syscall(SN_IOCTL, fd, TCSETS, save, 0, 0, 0);
}

# ---------------- 转发：客户端 <-> pane
fn serve(client_fd: i64) -> i64 {
    let m: i64 = load64(&MASTER);
    if m <= 0 { return -1; }
    let prefix: i64 = 0;
    while 1 {
        # pane 输出 → 客户端
        let n: i64 = cread(m, &GB, 4096);
        if n > 0 {
            cwrite(client_fd, &GB, n);
        }
        # 客户端输入 → pane
        let k: i64 = cread(client_fd, &GB, 2048);
        if k == 0 { return 0; }     # 客户端断开
        if k > 0 {
            let i: i64 = 0;
            while i < k {
                let c: i64 = load8(&GB + i);
                if prefix == 1 {
                    prefix = 0;
                    if c == 100 { return 0; }   # Ctrl-b d：分离
                    if c == 99 {                  # Ctrl-b c：清屏
                        cwrite(client_fd, "\x1b[2J\x1b[H", 7);
                    }
                } else if c == 2 {
                    prefix = 1;
                } else {
                    let one: [1] byte = 0;
                    store8(&one, c);
                    cwrite(m, &one, 1);
                }
                i = i + 1;
            }
        }
        sleep_ms(2);
    }
    return 0;
}

# ---------------- 会话主循环
fn session_loop(lfd: i64) -> i64 {
    while 1 {
        let c: i64 = syscall(SN_ACCEPT, lfd, 0, 0, 0, 0, 0);
        if c < 0 { sleep_ms(20); continue; }
        if load64(&PANEPID) == 0 { spawn_pane(&MASTER, &PANEPID); }
        serve(c);
        cclose(c);
    }
    return 0;
}

fn pid_path(name: i64, dst: i64) -> i64 {
    strcpy(dst, "/tmp/mux-");
    strcat(dst, name);
    strcat(dst, ".pid");
    return 0;
}

fn write_pid_file(name: i64, pid: i64) -> i64 {
    let p: [128] byte = 0;
    pid_path(name, &p);
    let fd: i64 = syscall(SN_OPEN, &p, 577, 420, 0, 0, 0);
    if fd < 0 { return -1; }
    let t: [16] byte = 0;
    utoa(pid, &t, 10);
    cwrite(fd, &t, slen(&t));
    cclose(fd);
    return 0;
}

fn read_pid_file(name: i64) -> i64 {
    let p: [128] byte = 0;
    pid_path(name, &p);
    let fd: i64 = syscall(SN_OPEN, &p, 0, 0, 0, 0, 0);
    if fd < 0 { return 0; }
    let t: [16] byte = 0;
    let n: i64 = cread(fd, &t, 15);
    cclose(fd);
    if n <= 0 { return 0; }
    store8(&t + n, 0);
    return atoi(&t);
}

fn cmd_new(name: i64) -> i64 {
    let sp: [128] byte = 0;
    mux_path(name, &sp);
    syscall(SN_UNLINK, &sp, 0, 0, 0, 0, 0);
    let fd: i64 = unix_socket();
    if fd < 0 { print("socket 失败\n"); return 1; }
    if un_bind(fd, &sp) < 0 { print("bind 失败\n"); return 1; }
    syscall(SN_LISTEN, fd, 4, 0, 0, 0, 0);
    store64(&SESSFD, fd);
    # 会话先起一个 pane，保证 attach 时已有 shell
    spawn_pane(&MASTER, &PANEPID);
    let pid: i64 = syscall(SN_FORK, 0, 0, 0, 0, 0, 0);
    if pid > 0 {
        print("会话 ");
        print(name);
        print(" 已启动\n");
        return 0;
    }
    # session 子进程切断继承的 stdio，否则调用方（脚本/管道）会等不到 EOF
    syscall(SN_SETSID, 0, 0, 0, 0, 0, 0);
    cclose(1);
    cclose(2);
    write_pid_file(name, syscall(39, 0, 0, 0, 0, 0, 0));
    session_loop(fd);
    return 0;
}

fn cmd_attach(name: i64) -> i64 {
    let sp: [128] byte = 0;
    mux_path(name, &sp);
    let fd: i64 = unix_socket();
    if fd < 0 { return 1; }
    if un_connect(fd, &sp) < 0 { print("没有这个会话："); print(name); print("\n"); return 1; }
    let sv: [64] byte = 0;
    term_raw(0, &sv);
    set_nonblock(0);
    set_nonblock(fd);
    while 1 {
        let n: i64 = cread(fd, &GB, 4096);
        if n > 0 { cwrite(1, &GB, n); }
        if n == 0 { break; }
        let k: i64 = cread(0, &GB2, 512);
        if k > 0 {
            let i: i64 = 0;
            while i < k {
                let c: i64 = load8(&GB2 + i);
                let one: [1] byte = 0;
                store8(&one, c);
                cwrite(fd, &one, 1);
                i = i + 1;
            }
        }
        sleep_ms(2);
    }
    term_restore(0, &sv);
    print("\n[已分离]\n");
    return 0;
}

fn s_prefix(s: i64, pre: i64) -> i64 {
    let i: i64 = 0;
    while load8(pre + i) != 0 {
        if load8(s + i) != load8(pre + i) { return 0; }
        i = i + 1;
    }
    return 1;
}

fn s_suffix(s: i64, suf: i64) -> i64 {
    let sl: i64 = 0;
    while load8(s + sl) != 0 { sl = sl + 1; }
    let fl: i64 = 0;
    while load8(suf + fl) != 0 { fl = fl + 1; }
    if fl > sl { return 0; }
    let i: i64 = 0;
    while i < fl {
        if load8(s + sl - fl + i) != load8(suf + i) { return 0; }
        i = i + 1;
    }
    return 1;
}

fn cmd_ls() -> i64 {
    let rd: [64] byte = 0;
    strcpy(&rd, "/tmp");
    if dir_open(&rd) < 0 { return 1; }
    let nn: [128] byte = 0;
    print("会话：\n");
    while dir_next(&nn, 0) == 1 {
        if s_prefix(&nn, "mux-") == 1 && s_suffix(&nn, ".sock") == 1 {
            print("  "); print(&nn); print("\n");
        }
    }
    dir_close();
    return 0;
}

fn cmd_kill(name: i64) -> i64 {
    let sp: [128] byte = 0;
    mux_path(name, &sp);
    let pp: [128] byte = 0;
    pid_path(name, &pp);
    let pid: i64 = read_pid_file(name);
    if pid > 0 { syscall(SN_KILL, pid, 15, 0, 0, 0, 0); }
    syscall(SN_UNLINK, &sp, 0, 0, 0, 0, 0);
    syscall(SN_UNLINK, &pp, 0, 0, 0, 0, 0);
    print("已结束会话 ");
    print(name);
    print("\n");
    return 0;
}

fn cmd_run() -> i64 {
    spawn_pane(&MASTER, &PANEPID);
    set_nonblock(0);
    while 1 {
        let n: i64 = cread(load64(&MASTER), &GB, 4096);
        if n > 0 { cwrite(1, &GB, n); }
        let k: i64 = cread(0, &GB2, 512);
        if k > 0 { cwrite(load64(&MASTER), &GB2, k); }
        sleep_ms(2);
    }
    return 0;
}

fn usage() -> i64 {
    print("用法：mux new <名> | attach <名> | ls | kill <名> | run\n");
    return 1;
}

fn main() -> i64 {
    if argc() < 2 { return usage(); }
    if streq(argv(1), "new") == 1 {
        if argc() < 3 { return usage(); }
        return cmd_new(argv(2));
    }
    if streq(argv(1), "attach") == 1 {
        if argc() < 3 { return usage(); }
        return cmd_attach(argv(2));
    }
    if streq(argv(1), "ls") == 1 { return cmd_ls(); }
    if streq(argv(1), "kill") == 1 {
        if argc() < 3 { return usage(); }
        return cmd_kill(argv(2));
    }
    if streq(argv(1), "run") == 1 { return cmd_run(); }
    return usage();
}
