# mux.mo —— 墨语言终端复用器（motoko-mux v2）
#
#   mux new <名>      起会话（后台常驻，pty 里跑 shell）
#   mux attach <名>   接入；Ctrl-b d 分离
#   mux ls            列会话
#   mux kill <名>     结束会话
#   mux run           前台单 pane（调试）
#
# v2：多窗口（每窗口一个 pane）、底部状态栏、切换时重放最近输出。
# 全墨语言 + raw syscall，pty 自己开（/dev/ptmx + TIOCSPTLCK/TIOCGPTN）。

import "io.mo";
import "fs.mo";
import "str.mo";
import "dir.mo";

let SN_READ: i64 = 0;
let SN_WRITE: i64 = 1;
let SN_OPEN: i64 = 2;
let SN_CLOSE: i64 = 3;
let SN_IOCTL: i64 = 16;
let SN_NANOSLEEP: i64 = 35;
let SN_GETPID: i64 = 39;
let SN_SOCKET: i64 = 41;
let SN_CONNECT: i64 = 42;
let SN_ACCEPT: i64 = 43;
let SN_BIND: i64 = 49;
let SN_LISTEN: i64 = 50;
let SN_FORK: i64 = 57;
let SN_EXECVE: i64 = 59;
let SN_KILL: i64 = 62;
let SN_FCNTL: i64 = 72;
let SN_UNLINK: i64 = 87;
let SN_SETSID: i64 = 112;
let SN_DUP2: i64 = 33;
let SN_EXIT: i64 = 60;
let SN_MKDIR: i64 = 83;
let SN_WAIT4: i64 = 61;

let O_RDWR: i64 = 2;
let O_NONBLOCK: i64 = 2048;
let F_SETFL: i64 = 4;

let TCGETS: i64 = 21505;
let TCSETS: i64 = 21506;
let TIOCSPTLCK: i64 = 1074025521;
let TIOCGPTN: i64 = 2147767344;
let TIOCSCTTY: i64 = 21518;
let TIOCGWINSZ: i64 = 21523;
let TIOCSWINSZ: i64 = 21524;

let AF_UNIX: i64 = 1;
let SOCK_STREAM: i64 = 1;
let RS: i64 = 30;

let GB: [8192] byte = 0;
let GB2: [512] byte = 0;

let PM: [16] i64 = 0;
let PP: [16] i64 = 0;
let PL: [16] i64 = 0;
let PBS: [131072] byte = 0;
let PCN: [8] i64 = 0;
let PAC: [8] i64 = 0;
let SESSNAME: [64] byte = 0;

let MASTER: [8] i64 = 0;
let PANEPID: [8] i64 = 0;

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
    return syscall(SN_FCNTL, fd, F_SETFL, O_NONBLOCK, 0, 0, 0);
}

fn cat_num(dst: i64, n: i64) -> i64 {
    let t: [16] byte = 0;
    utoa(n, &t, 10);
    strcat(dst, &t);
    return 0;
}

fn s_starts(s: i64, pre: i64) -> i64 {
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

# 取第 idx 个空白分隔字段
fn tok(s: i64, idx: i64, out: i64) -> i64 {
    let p: i64 = 0;
    let t: i64 = 0;
    let i: i64 = 0;
    while 1 {
        let ch: i64 = load8(s + p);
        if ch == 0 { store8(out + i, 0); return 0; }
        if ch == 32 {
            if t == idx { store8(out + i, 0); return 0; }
            t = t + 1;
            i = 0;
            p = p + 1;
        } else {
            if t == idx { store8(out + i, ch); i = i + 1; }
            p = p + 1;
        }
    }
    return 0;
}

fn mux_path(name: i64, dst: i64) -> i64 {
    strcpy(dst, "/tmp/mux-");
    strcat(dst, name);
    strcat(dst, ".sock");
    return 0;
}

fn pid_path(name: i64, dst: i64) -> i64 {
    strcpy(dst, "/tmp/mux-");
    strcat(dst, name);
    strcat(dst, ".pid");
    return 0;
}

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

let cmd_keep: i64 = 0;
let EPB: [72] byte = 0;
let EPN: [8] i64 = 0;
let FB: [4200] byte = 0;
let GRID: [1048576] byte = 0;  # 8 屏（4 pane × 主/备）× 40 行 × 100 列 × 5 字节
let ALT: [16] i64 = 0;         # 每 pane 当前屏：0 主 / 1 备用
let HIST: [2097152] byte = 0;  # 4 pane × 200 行 × 100 列 × 5 字节 滚动历史
let HW: [16] i64 = 0;          # 历史写指针
let HC: [16] i64 = 0;          # 历史行数
let VIEW: [16] i64 = 0;        # 回看偏移（0=实时）

fn spawn_pane(slot: i64, keep: i64) -> i64 {
    let sp: [128] byte = 0;
    let mp: [8] i64 = 0;
    if pty_open(&mp, &sp) < 0 { print("打开 pty 失败\n"); return -1; }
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
        let e0: [32] byte = 0;
        strcpy(&e0, "TERM=xterm-256color");
        let e1: [80] byte = 0;
        strcpy(&e1, "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin");
        let e2: [32] byte = 0;
        strcpy(&e2, "HOME=/root");
        let ea: [4] i64 = 0;
        store64(&ea, &e0);
        store64(&ea + 8, &e1);
        store64(&ea + 16, &e2);
        store64(&ea + 24, 0);
        syscall(SN_EXECVE, "/bin/sh", &av, &ea, 0, 0, 0);
        syscall(SN_EXIT, 1, 0, 0, 0, 0, 0);
    }
    store64(&PM + slot * 8, load64(&mp));
    store64(&PP + slot * 8, pid);
    store64(&PL + slot * 8, 0);
    if keep == 0 {
        let gi: i64 = 0;
        while gi < 65536 { store8(&GRID + slot * 65536 + gi, 0); gi = gi + 1; }
        gi = 0;
        while gi < 131072 { store8(&HIST + slot * 131072 + gi, 0); gi = gi + 1; }
        store64(&ALT + slot * 8, 0);
        store64(&HW + slot * 8, 0);
        store64(&HC + slot * 8, 0);
        store64(&VIEW + slot * 8, 0);
    }
    set_nonblock(load64(&PM + slot * 8));
    return 0;
}

# ================= 屏幕模型 v4：行渲染 + 同屏分屏 =================
# 每个 pane 一条 128 行的行缓冲（每行 512 字节定长）
let ST: [16] i64 = 0;          # 滚动区上边界（0-based）
let SB: [16] i64 = 0;          # 滚动区下边界
let ZOOM: [8] i64 = 0;        # 焦点 pane 临时全屏
let WTITLE: [128] byte = 0;
let W: [8] i64 = 0;
let WN: [8] i64 = 0;
let LOADED: [8] i64 = 0;
let QUIET: [8] i64 = 0;
let QUITF: [8] i64 = 0;
let FG: [8] i64 = 0;
let BBUF: [2048] byte = 0;
let CPYB: [8192] byte = 0;
let RBUF: [1024] byte = 0;
let SAVEC: [8] i64 = 0;
let PN: [8] i64 = 0;          # pane 数量 1..4
let FMT: [8] i64 = 0;         # 分屏方向 1 竖 / 2 横
let RC: [16] i64 = 0;          # 每 pane 起始列
let RR: [16] i64 = 0;          # 每 pane 起始行
let RW: [16] i64 = 0;          # 每 pane 宽
let RH: [16] i64 = 0;          # 每 pane 高
let GR: [16] i64 = 0;         # 按 slot = pane*2 + 屏（16 slot）
let GC: [16] i64 = 0;
let GATTR: [16] i64 = 0;
let GCOLS: [16] i64 = 0;
let GROWS: [16] i64 = 0;
let SPLIT: [8] i64 = 0;
let FOC: [8] i64 = 0;
let WNM: [96] byte = 0;        # 每窗口 24 字节名字（4 窗口）
let ROWS: [8] i64 = 0;
let COLS: [8] i64 = 0;
let DIRTY: [8] i64 = 0;
let FR: [32768] byte = 0;
let FRL: [8] i64 = 0;
let IB: [512] byte = 0;
let IBN: [8] i64 = 0;

fn gslot(p: i64) -> i64 { return p * 2 + load64(&ALT + p * 8); }

fn gcell(p: i64, r: i64, c: i64) -> i64 { return gslot(p) * 32768 + (r * 100 + c) * 5; }

fn gput_cell(p: i64, r: i64, c: i64, w: i64, b0: i64, b1: i64, b2: i64, at: i64) -> i64 {
    let o: i64 = gcell(p, r, c);
    store8(&GRID + o, w);
    store8(&GRID + o + 1, b0);
    store8(&GRID + o + 2, b1);
    store8(&GRID + o + 3, b2);
    store8(&GRID + o + 4, at);
    return 0;
}

fn gput_raw(p: i64, r: i64, c: i64, ch: i64) -> i64 {
    let sl: i64 = gslot(p);
    return gput_cell(p, r, c, 1, ch, 0, 0, load64(&GATTR + sl * 8));
}

fn gclear_line(p: i64, r: i64) -> i64 {
    let cols: i64 = load64(&GCOLS + p * 8);
    let c: i64 = 0;
    while c < cols {
        gput_cell(p, r, c, 1, 32, 0, 0, 0);
        c = c + 1;
    }
    return 0;
}

fn gclear_all() -> i64 {
    let p0: i64 = load64(&W) * 4;
    let p: i64 = 0;
    while p < 4 {
        let r: i64 = 0;
        while r < 40 {
            gclear_line(p0 + p, r);
            r = r + 1;
        }
        store64(&GR + gslot(p0 + p) * 8, 0);
        store64(&GC + gslot(p0 + p) * 8, 0);
        p = p + 1;
    }
    return 0;
}

fn hcell(p: i64, slot: i64, c: i64) -> i64 { return p * 131072 + slot * 500 + c * 5; }

fn hist_push(p: i64, r: i64) -> i64 {
    let hw: i64 = load64(&HW + p * 8);
    let cols: i64 = load64(&GCOLS + p * 8);
    let c: i64 = 0;
    while c < 100 {
        let o1: i64 = gcell(p, r, c);
        let o2: i64 = hcell(p, hw, c);
        if c < cols {
            store8(&HIST + o2, load8(&GRID + o1));
            store8(&HIST + o2 + 1, load8(&GRID + o1 + 1));
            store8(&HIST + o2 + 2, load8(&GRID + o1 + 2));
            store8(&HIST + o2 + 3, load8(&GRID + o1 + 3));
            store8(&HIST + o2 + 4, load8(&GRID + o1 + 4));
        } else {
            store8(&HIST + o2, 1);
            store8(&HIST + o2 + 1, 32);
            store8(&HIST + o2 + 2, 0);
            store8(&HIST + o2 + 3, 0);
            store8(&HIST + o2 + 4, 0);
        }
        c = c + 1;
    }
    store64(&HW + p * 8, (hw + 1) % 200);
    let hc: i64 = load64(&HC + p * 8);
    if hc < 200 { store64(&HC + p * 8, hc + 1); }
    return 0;
}

fn gscroll_region(p: i64, st: i64, sb: i64) -> i64 {
    let cols: i64 = load64(&GCOLS + p * 8);
    if st < 0 { st = 0; }
    if st == 0 && load64(&ALT + p * 8) == 0 { hist_push(p, 0); }
    let r: i64 = st;
    while r < sb {
        let c: i64 = 0;
        while c < cols {
            let o1: i64 = gcell(p, r, c);
            let o2: i64 = gcell(p, r + 1, c);
            store8(&GRID + o1, load8(&GRID + o2));
            store8(&GRID + o1 + 1, load8(&GRID + o2 + 1));
            store8(&GRID + o1 + 2, load8(&GRID + o2 + 2));
            store8(&GRID + o1 + 3, load8(&GRID + o2 + 3));
            store8(&GRID + o1 + 4, load8(&GRID + o2 + 4));
            c = c + 1;
        }
        r = r + 1;
    }
    gclear_line(p, sb);
    return 0;
}

fn gscroll(p: i64) -> i64 {
    return gscroll_region(p, load64(&ST + p * 8), load64(&SB + p * 8));
}

fn gnewline(p: i64) -> i64 {
    let sb: i64 = load64(&SB + p * 8);
    let r: i64 = load64(&GR + gslot(p) * 8) + 1;
    if r > sb {
        gscroll(p);
        r = sb;
    }
    if r < 0 { r = 0; }
    store64(&GR + gslot(p) * 8, r);
    return 0;
}

fn gwrite_w(p: i64, b0: i64, b1: i64, b2: i64, w: i64) -> i64 {
    let cols: i64 = load64(&GCOLS + p * 8);
    let r: i64 = load64(&GR + gslot(p) * 8);
    let c: i64 = load64(&GC + gslot(p) * 8);
    if c + w > cols {
        store64(&GC + gslot(p) * 8, 0);
        gnewline(p);
        c = 0;
    }
    if r >= 0 && r < 40 {
        let at: i64 = load64(&GATTR + gslot(p) * 8);
        gput_cell(p, r, c, w, b0, b1, b2, at);
        if w == 2 { gput_cell(p, r, c + 1, 0, 0, 0, 0, at); }
    }
    store64(&GC + gslot(p) * 8, c + w);
    return 0;
}

fn gwrite(p: i64, ch: i64) -> i64 {
    return gwrite_w(p, ch, 0, 0, 1);
}

fn gclear_pane(p: i64) -> i64 {
    let r: i64 = 0;
    while r < 40 { gclear_line(p, r); r = r + 1; }
    return 0;
}

fn alt_switch(p: i64, on: i64) -> i64 {
    let cur: i64 = load64(&ALT + p * 8);
    if cur == on { return 0; }
    store64(&ALT + p * 8, on);
    let sl: i64 = p * 2 + on;
    store64(&GR + sl * 8, 0);
    store64(&GC + sl * 8, 0);
    store64(&GATTR + sl * 8, 0);
    if on == 1 { gclear_pane(p); }
    return 0;
}

fn csi_apply(p: i64, final: i64, ps: i64, pn: i64, priv: i64) -> i64 {
    let a: i64 = 1;
    let b: i64 = 1;
    if pn > 0 { a = load64(ps); }
    if pn > 1 { b = load64(ps + 8); }
    if a == 0 { a = 1; }
    if b == 0 { b = 1; }
    let rows: i64 = load64(&GROWS + p * 8);
    let cols: i64 = load64(&GCOLS + p * 8);
    if final == 72 || final == 102 {
        store64(&GR + gslot(p) * 8, a - 1);
        store64(&GC + gslot(p) * 8, b - 1);
        if load64(&GR + gslot(p) * 8) < 0 { store64(&GR + gslot(p) * 8, 0); }
        if load64(&GR + gslot(p) * 8) >= rows { store64(&GR + gslot(p) * 8, rows - 1); }
        if load64(&GC + gslot(p) * 8) < 0 { store64(&GC + gslot(p) * 8, 0); }
        if load64(&GC + gslot(p) * 8) >= cols { store64(&GC + gslot(p) * 8, cols - 1); }
    } else if final == 65 {
        let r: i64 = load64(&GR + gslot(p) * 8) - a;
        if r < 0 { r = 0; }
        store64(&GR + gslot(p) * 8, r);
    } else if final == 66 {
        let r2: i64 = load64(&GR + gslot(p) * 8) + a;
        if r2 >= rows { r2 = rows - 1; }
        store64(&GR + gslot(p) * 8, r2);
    } else if final == 67 {
        let c2: i64 = load64(&GC + gslot(p) * 8) + a;
        if c2 >= cols { c2 = cols - 1; }
        store64(&GC + gslot(p) * 8, c2);
    } else if final == 68 {
        let c3: i64 = load64(&GC + gslot(p) * 8) - a;
        if c3 < 0 { c3 = 0; }
        store64(&GC + gslot(p) * 8, c3);
    } else if final == 71 {
        let c4: i64 = a - 1;
        if c4 >= cols { c4 = cols - 1; }
        store64(&GC + gslot(p) * 8, c4);
    } else if final == 100 {
        let r3: i64 = a - 1;
        if r3 >= rows { r3 = rows - 1; }
        store64(&GR + gslot(p) * 8, r3);
    } else if final == 74 {
        let mode: i64 = 0;
        if pn > 0 { mode = load64(ps); }
        if mode == 2 || mode == 3 {
            let r4: i64 = 0;
            while r4 < 40 { gclear_line(p, r4); r4 = r4 + 1; }
            store64(&GR + gslot(p) * 8, 0);
            store64(&GC + gslot(p) * 8, 0);
        } else if mode == 0 {
            let r5: i64 = load64(&GR + gslot(p) * 8);
            let c5: i64 = load64(&GC + gslot(p) * 8);
            let cc: i64 = c5;
            while cc < cols {
                store8(&GRID + gcell(p, r5, cc), 32);
                store8(&GRID + gcell(p, r5, cc) + 1, 0);
                cc = cc + 1;
            }
            let rr: i64 = r5 + 1;
            while rr < 40 { gclear_line(p, rr); rr = rr + 1; }
        }
    } else if final == 75 {
        let mode2: i64 = 0;
        if pn > 0 { mode2 = load64(ps); }
        let r6: i64 = load64(&GR + gslot(p) * 8);
        if mode2 == 2 {
            gclear_line(p, r6);
        } else if mode2 == 0 {
            let c6: i64 = load64(&GC + gslot(p) * 8);
            let cc2: i64 = c6;
            while cc2 < cols {
                store8(&GRID + gcell(p, r6, cc2), 32);
                store8(&GRID + gcell(p, r6, cc2) + 1, 0);
                cc2 = cc2 + 1;
            }
        } else if mode2 == 1 {
            let c7: i64 = 0;
            let lim: i64 = load64(&GC + gslot(p) * 8);
            while c7 <= lim {
                if c7 < cols {
                    store8(&GRID + gcell(p, r6, c7), 32);
                    store8(&GRID + gcell(p, r6, c7) + 1, 0);
                }
                c7 = c7 + 1;
            }
        }
    } else if final == 109 {
        let k: i64 = 0;
        while k < pn {
            let v: i64 = load64(ps + k * 8);
            if v == 0 { store64(&GATTR + gslot(p) * 8, 0); }
            else if v == 1 { store64(&GATTR + gslot(p) * 8, load64(&GATTR + gslot(p) * 8) | 1); }
            else if v == 7 { store64(&GATTR + gslot(p) * 8, load64(&GATTR + gslot(p) * 8) | 2); }
            else if v == 22 { store64(&GATTR + gslot(p) * 8, load64(&GATTR + gslot(p) * 8) & 14); }
            else if v == 27 { store64(&GATTR + gslot(p) * 8, load64(&GATTR + gslot(p) * 8) & 13); }
            else if v >= 30 && v <= 37 {
                store64(&GATTR + gslot(p) * 8, (load64(&GATTR + gslot(p) * 8) & 3) | ((v - 30) << 2));
            }
            else if v >= 40 && v <= 47 {
                store64(&GATTR + gslot(p) * 8, (load64(&GATTR + gslot(p) * 8) & 3) | ((v - 40) << 5));
            }
            else if v == 39 { store64(&GATTR + gslot(p) * 8, load64(&GATTR + gslot(p) * 8) & 31); }
            else if v == 49 { store64(&GATTR + gslot(p) * 8, load64(&GATTR + gslot(p) * 8) & 31); }
            k = k + 1;
        }
    } else if final == 114 && priv == 0 {
        let top: i64 = 1;
        let bot: i64 = rows;
        if pn > 0 { top = load64(ps); }
        if pn > 1 { bot = load64(ps + 8); }
        if top < 1 { top = 1; }
        if bot > rows { bot = rows; }
        if top < bot {
            store64(&ST + p * 8, top - 1);
            store64(&SB + p * 8, bot - 1);
            store64(&GR + gslot(p) * 8, 0);
            store64(&GC + gslot(p) * 8, 0);
        }
    } else if final == 104 && priv == 1 {
        let k2: i64 = 0;
        while k2 < pn {
            let v1: i64 = load64(ps + k2 * 8);
            if v1 == 1049 || v1 == 47 || v1 == 1047 { alt_switch(p, 1); }
            k2 = k2 + 1;
        }
    } else if final == 108 && priv == 1 {
        let k3: i64 = 0;
        while k3 < pn {
            let v2: i64 = load64(ps + k3 * 8);
            if v2 == 1049 || v2 == 47 || v2 == 1047 { alt_switch(p, 0); }
            k3 = k3 + 1;
        }
    }
    return 0;
}

fn csi(p: i64, src: i64, j: i64, n: i64) -> i64 {
    let ps: [8] i64 = 0;
    let pn: i64 = 0;
    let cur: i64 = 0;
    let k: i64 = j;
    let pos: i64 = j;
    let final: i64 = 0;
    let priv: i64 = 0;
    while k < n {
        if final == 0 {
            let e: i64 = load8(src + k);
            k = k + 1;
            pos = k;
            if e >= 48 && e <= 57 {
                cur = cur * 10 + (e - 48);
            } else if e == 59 {
                if pn < 8 { store64(&ps + pn * 8, cur); pn = pn + 1; }
                cur = 0;
            } else if e == 63 {
                priv = 1;
                cur = 0;
            } else if e >= 64 {
                if pn < 8 { store64(&ps + pn * 8, cur); pn = pn + 1; }
                final = e;
            }
        } else {
            k = n;
        }
    }
    if final == 0 { return 0 - 1; }
    csi_apply(p, final, &ps, pn, priv);
    return pos;
}

fn esc_stash(src: i64, i0: i64, n: i64) -> i64 {
    let q: i64 = 0;
    let k: i64 = i0;
    while k < n && q < 64 {
        store8(&EPB + q, load8(src + k));
        q = q + 1;
        k = k + 1;
    }
    store64(&EPN, q);
    return n;
}

fn handle_esc(p: i64, src: i64, i: i64, n: i64) -> i64 {
    let j: i64 = i + 1;
    if j >= n { return esc_stash(src, i, n); }
    let d: i64 = load8(src + j);
    if d == 91 {
        let r: i64 = csi(p, src, j + 1, n);
        if r < 0 { return esc_stash(src, i, n); }
        return r;
    }
    if d == 55 {
        store64(&GC + gslot(p) * 8, 0);
        store64(&GR + gslot(p) * 8, 0);
        return j + 1;
    }
    if d == 56 { return j + 1; }
    if d == 40 || d == 41 || d == 35 {
        if j + 1 >= n { return esc_stash(src, i, n); }
        return j + 2;
    }
    return j + 1;
}

fn feed(p: i64, src: i64, n: i64) -> i64 {
    let k9: i64 = 0;
    let q9: i64 = load64(&EPN);
    while k9 < q9 && k9 < 64 {
        store8(&FB + k9, load8(&EPB + k9));
        k9 = k9 + 1;
    }
    let m9: i64 = 0;
    while m9 < n && k9 < 4100 {
        store8(&FB + k9, load8(src + m9));
        k9 = k9 + 1;
        m9 = m9 + 1;
    }
    store64(&EPN, 0);
    let nn: i64 = k9;
    let i: i64 = 0;
    while i < nn {
        let c: i64 = load8(&FB + i);
        if c == 27 {
            i = handle_esc(p, &FB, i, nn);
        } else if c == 10 {
            gnewline(p);
            i = i + 1;
        } else if c == 13 {
            store64(&GC + gslot(p) * 8, 0);
            i = i + 1;
        } else if c == 8 {
            let cu: i64 = load64(&GC + gslot(p) * 8);
            if cu > 0 { store64(&GC + gslot(p) * 8, cu - 1); }
            i = i + 1;
        } else if c == 9 {
            let cu2: i64 = load64(&GC + gslot(p) * 8);
            let sp: i64 = 8 - (cu2 % 8);
            let t: i64 = 0;
            while t < sp { gwrite(p, 32); t = t + 1; }
            i = i + 1;
        } else if c >= 32 && c < 128 {
            gwrite(p, c);
            i = i + 1;
        } else if c >= 192 && c < 224 {
            if i + 1 < nn {
                let u1: i64 = load8(&FB + i + 1);
                gwrite_w(p, c, u1, 0, 1);
                i = i + 2;
            } else {
                i = esc_stash(&FB, i, nn);
            }
        } else if c >= 224 && c < 240 {
            if i + 2 < nn {
                let u2: i64 = load8(&FB + i + 1);
                let u3: i64 = load8(&FB + i + 2);
                let uw: i64 = 1;
                if c >= 227 { uw = 2; }
                gwrite_w(p, c, u2, u3, uw);
                i = i + 3;
            } else {
                i = esc_stash(&FB, i, nn);
            }
        } else if c >= 240 {
            if i + 3 < nn {
                gwrite_w(p, c, load8(&FB + i + 1), load8(&FB + i + 2), 2);
                i = i + 4;
            } else {
                i = esc_stash(&FB, i, nn);
            }
        } else {
            i = i + 1;
        }
    }
    return 0;
}

fn fw(src: i64, n: i64) -> i64 {
    let l: i64 = load64(&FRL);
    if l + n < 32600 {
        let i: i64 = 0;
        while i < n {
            store8(&FR + l + i, load8(src + i));
            i = i + 1;
        }
        store64(&FRL, l + n);
    }
    return 0;
}

fn fws(s: i64) -> i64 { return fw(s, slen(s)); }

fn fwn(n: i64) -> i64 {
    let t: [24] byte = 0;
    utoa(n, &t, 10);
    return fws(&t);
}

fn ghist_line(p: i64, abs: i64, w: i64, attr: i64) -> i64 {
    let hw: i64 = load64(&HW + p * 8);
    let hc: i64 = load64(&HC + p * 8);
    let idx: i64 = (hw - hc + abs + 400) % 200;
    let c: i64 = 0;
    let cur: i64 = attr;
    while c < w {
        let at: i64 = load8(&HIST + hcell(p, idx, c) + 4);
        if at != cur {
            fws("\x1b[0");
            if (at & 1) == 1 { fws(";1"); }
            if (at & 2) == 2 { fws(";7"); }
            let fg: i64 = (at >> 2) & 7;
            if fg > 0 { fws(";3"); fwn(fg); }
            let bg: i64 = (at >> 5) & 7;
            if bg > 0 { fws(";4"); fwn(bg); }
            fws("m");
            cur = at;
        }
        let cw: i64 = load8(&HIST + hcell(p, idx, c));
        let b0: i64 = load8(&HIST + hcell(p, idx, c) + 1);
        let b1: i64 = load8(&HIST + hcell(p, idx, c) + 2);
        let b2: i64 = load8(&HIST + hcell(p, idx, c) + 3);
        if cw == 0 {
            if b0 == 0 { fws(" "); }
            c = c + 1;
        } else {
            let bb0: i64 = b0;
            if bb0 < 32 { bb0 = 32; }
            let ob: [4] byte = 0;
            store8(&ob, bb0);
            let on: i64 = 1;
            if b1 > 0 { store8(&ob + 1, b1); on = 2; }
            if b2 > 0 { store8(&ob + 2, b2); on = 3; }
            fw(&ob, on);
            c = c + cw;
        }
    }
    return 0;
}

fn gvline(p: i64, fr: i64, w: i64, attr: i64) -> i64 {
    let hh: i64 = load64(&HC + p * 8);
    let gh: i64 = load64(&GROWS + p * 8);
    let o: i64 = load64(&VIEW + p * 8);
    let abs: i64 = hh - o + fr;
    if abs >= 0 && abs < hh { return ghist_line(p, abs, w, attr); }
    let r: i64 = abs - hh;
    if r < 0 { r = 0; }
    if r >= gh { return 0; }
    return gline(p, r, w, attr);
}

fn gline(p: i64, r: i64, w: i64, attr: i64) -> i64 {
    let cols: i64 = load64(&GCOLS + p * 8);
    let c: i64 = 0;
    let cur: i64 = attr;
    while c < w {
        let at: i64 = 0;
        if c < cols { at = load8(&GRID + gcell(p, r, c) + 4); }
        if at != cur {
            fws("\x1b[0");
            if (at & 1) == 1 { fws(";1"); }
            if (at & 2) == 2 { fws(";7"); }
            let fg: i64 = (at >> 2) & 7;
            if fg > 0 { fws(";3"); fwn(fg); }
            let bg: i64 = (at >> 5) & 7;
            if bg > 0 { fws(";4"); fwn(bg); }
            fws("m");
            cur = at;
        }
        let cw: i64 = 1;
        let b0: i64 = 32;
        let b1: i64 = 0;
        let b2: i64 = 0;
        if c < cols {
            cw = load8(&GRID + gcell(p, r, c));
            b0 = load8(&GRID + gcell(p, r, c) + 1);
            b1 = load8(&GRID + gcell(p, r, c) + 2);
            b2 = load8(&GRID + gcell(p, r, c) + 3);
        }
        if cw == 0 {
            if b0 == 0 { fws(" "); }
            c = c + 1;
        } else {
            if b0 < 32 { b0 = 32; b1 = 0; b2 = 0; cw = 1; }
            let ob: [4] byte = 0;
            store8(&ob, b0);
            let on: i64 = 1;
            if b1 > 0 { store8(&ob + 1, b1); on = 2; }
            if b2 > 0 { store8(&ob + 2, b2); on = 3; }
            fw(&ob, on);
            c = c + cw;
        }
    }
    return 0;
}

fn pane_row(p: i64, fr: i64, w: i64) -> i64 {
    let rr: i64 = load64(&RR + p * 8);
    let rh: i64 = load64(&RH + p * 8);
    let r: i64 = fr - rr;
    if r < 0 { return 0; }
    if r >= rh { return 0; }
    return gvline(p, r, w, 0);
}

fn render(c: i64) -> i64 {
    store64(&FRL, 0);
    let rows: i64 = load64(&ROWS);
    let cols: i64 = load64(&COLS);
    let ww: i64 = load64(&W);
    let p0: i64 = ww * 4;
    let pn: i64 = load64(&PN + ww * 8);
    let zo: i64 = load64(&ZOOM + ww * 8);
    let fr: i64 = 0;
    while fr < rows - 1 {
        fws("\x1b["); fwn(fr + 1); fws(";1H\x1b[0m");
        if zo == 1 {
            let z: i64 = p0 + load64(&FOC + ww * 8);
            let rhz: i64 = load64(&RH + z * 8);
            let rrz: i64 = load64(&RR + z * 8);
            if fr - rrz >= 0 && fr - rrz < rhz { gvline(z, fr - rrz, cols, 0); }
        } else if pn <= 1 {
            pane_row(p0 + 0, fr, cols);
        } else if pn == 2 {
            if load64(&FMT + ww * 8) == 1 {
                pane_row(p0 + 0, fr, load64(&RW + p0 * 8));
                fws("|");
                pane_row(p0 + 1, fr, cols - load64(&RW + p0 * 8) - 1);
            } else {
                let rr1: i64 = load64(&RR + (p0 + 1) * 8);
                if fr == rr1 - 1 {
                    fws("--------");
                } else {
                    pane_row(p0 + 0, fr, cols);
                    pane_row(p0 + 1, fr, cols);
                }
            }
        } else if pn == 3 {
            if load64(&FMT + ww * 8) == 1 {
                let w0b: i64 = load64(&RW + p0 * 8);
                let rr2b: i64 = load64(&RR + (p0 + 2) * 8);
                pane_row(p0 + 0, fr, w0b);
                fws("|");
                if fr == rr2b - 1 {
                    fws("--------------------------");
                } else if fr < rr2b - 1 {
                    pane_row(p0 + 1, fr, cols - w0b - 1);
                } else {
                    pane_row(p0 + 2, fr, cols - w0b - 1);
                }
            } else {
                let rr1c: i64 = load64(&RR + (p0 + 1) * 8);
                let w0c: i64 = load64(&RW + (p0 + 1) * 8);
                if fr < rr1c {
                    pane_row(p0 + 0, fr, cols);
                } else if fr == rr1c - 1 {
                    fws("--------");
                } else {
                    pane_row(p0 + 1, fr, w0c);
                    fws("|");
                    pane_row(p0 + 2, fr, cols - w0c - 1);
                }
            }
        } else {
            let rr2d: i64 = load64(&RR + (p0 + 2) * 8);
            let w0: i64 = load64(&RW + p0 * 8);
            if fr == rr2d - 1 {
                let q1: i64 = 0;
                while q1 < cols { fws("-"); q1 = q1 + 1; }
            } else if fr < rr2d {
                pane_row(p0 + 0, fr, w0);
                fws("|");
                pane_row(p0 + 1, fr, cols - w0 - 1);
            } else {
                pane_row(p0 + 2, fr, w0);
                fws("|");
                pane_row(p0 + 3, fr, cols - w0 - 1);
            }
        }
        fws("\x1b[K");
        fr = fr + 1;
    }
    fws("\x1b["); fwn(rows); fws(";1H\x1b[7m mux "); fws(&SESSNAME);
    if load8(&WTITLE + ww * 32) != 0 { fws(":"); fws(&WTITLE + ww * 32); }
    fws(" | win "); fwn(ww + 1); fws("/"); fwn(load64(&WN));
    fws(" | panes "); fwn(pn);
    if load64(&FMT + ww * 8) == 1 { fws(" v"); } else { fws(" h"); }
    fws(" | focus "); fwn(load64(&FOC + ww * 8) + 1);
    if zo == 1 { fws(" | zoom"); }
    let zf: i64 = p0 + load64(&FOC + ww * 8);
    let vq: i64 = 0;
    let vn: i64 = 0;
    while vq < pn {
        let pz: i64 = p0 + vq;
        if load64(&VIEW + pz * 8) > 0 {
            if vn == 0 { fws(" | view "); } else { fws(" "); }
            fwn(vq + 1); fws(":"); fwn(load64(&VIEW + pz * 8));
            vn = vn + 1;
        }
        vq = vq + 1;
    }
    fws(" | ^b % \" o z y [ ] q d c n p W ,\x1b[0m\x1b[K");
    let gr: i64 = load64(&GR + gslot(zf) * 8);
    let gc: i64 = load64(&GC + gslot(zf) * 8);
    let cy: i64 = load64(&RR + zf * 8) + gr + 1;
    let cx: i64 = load64(&RC + zf * 8) + gc + 1;
    fws("\x1b["); fwn(cy); fws(";"); fwn(cx); fws("H");
    let b: [40] byte = 0;
    store8(&b, RS);
    strcpy(&b + 1, "FRAME ");
    cat_num(&b, load64(&FRL));
    strcat(&b, "\n");
    cwrite(c, &b, slen(&b));
    if load64(&FRL) > 0 { cwrite(c, &FR, load64(&FRL)); }
    return 0;
}

fn reg_path(dst: i64) -> i64 {
    strcpy(dst, "/tmp/mux.sessions");
    return 0;
}

fn reg_add(name: i64) -> i64 {
    let rp: [64] byte = 0;
    reg_path(&rp);
    let old: [4096] byte = 0;
    let of: i64 = syscall(SN_OPEN, &rp, 0, 0, 0, 0, 0);
    let olen: i64 = 0;
    if of >= 0 { olen = rd_full(of, &old, 4000); cclose(of); }
    if olen < 0 { olen = 0; }
    let nw: [4352] byte = 0;
    let q: i64 = 0;
    let s0: i64 = 0;
    let i0: i64 = 0;
    let nl: i64 = slen(name);
    while i0 < olen {
        if load8(&old + i0) == 10 {
            let same: i64 = 1;
            let k: i64 = 0;
            while k < nl { if load8(&old + s0 + k) != load8(name + k) { same = 0; } k = k + 1; }
            if load8(&old + s0 + nl) != 9 { same = 0; }
            if same == 0 {
                # 只保留真会话行（name<TAB>...）。异常终止的会话会在文件里留一条
                # 裸名行，这些行原来被原样拷回，于是 kill-session 删不掉、list 一直显示幽灵
                let ht: i64 = 0;
                let jt: i64 = s0;
                while jt < i0 {
                    if load8(&old + jt) == 9 { ht = 1; }
                    jt = jt + 1;
                }
                if ht == 1 {
                    let j: i64 = s0;
                    while j <= i0 { store8(&nw + q, load8(&old + j)); q = q + 1; j = j + 1; }
                }
            }
            s0 = i0 + 1;
        }
        i0 = i0 + 1;
    }
    strcpy(&nw + q, name);
    q = q + nl;
    store8(&nw + q, 9);
    let lb: [48] byte = 0;
    cat_num(&lb, load64(&W) + 1);
    strcat(&lb, "/");
    cat_num(&lb, load64(&WN));
    strcat(&lb, "\t");
    cat_num(&lb, load64(&PN + load64(&W) * 8));
    strcat(&lb, "\n");
    strcat(&nw + q, &lb);
    let wf: i64 = syscall(SN_OPEN, &rp, 577, 420, 0, 0, 0);
    if wf < 0 { return -1; }
    wr_full(wf, &nw, slen(&nw));
    cclose(wf);
    return 0;
}

fn reg_del(name: i64) -> i64 {
    let rp: [64] byte = 0;
    reg_path(&rp);
    let old: [4096] byte = 0;
    let of: i64 = syscall(SN_OPEN, &rp, 0, 0, 0, 0, 0);
    let olen: i64 = 0;
    if of >= 0 { olen = rd_full(of, &old, 4000); cclose(of); }
    if olen < 0 { olen = 0; }
    let nw: [4096] byte = 0;
    let q: i64 = 0;
    let s0: i64 = 0;
    let i0: i64 = 0;
    let nl: i64 = slen(name);
    while i0 < olen {
        if load8(&old + i0) == 10 {
            let same: i64 = 1;
            let k: i64 = 0;
            while k < nl { if load8(&old + s0 + k) != load8(name + k) { same = 0; } k = k + 1; }
            if load8(&old + s0 + nl) != 9 { same = 0; }
            if same == 0 {
                # 只保留真会话行（name<TAB>...）。异常终止的会话会在文件里留一条
                # 裸名行，这些行原来被原样拷回，于是 kill-session 删不掉、list 一直显示幽灵
                let ht: i64 = 0;
                let jt: i64 = s0;
                while jt < i0 {
                    if load8(&old + jt) == 9 { ht = 1; }
                    jt = jt + 1;
                }
                if ht == 1 {
                    let j: i64 = s0;
                    while j <= i0 { store8(&nw + q, load8(&old + j)); q = q + 1; j = j + 1; }
                }
            }
            s0 = i0 + 1;
        }
        i0 = i0 + 1;
    }
    let wf: i64 = syscall(SN_OPEN, &rp, 577, 420, 0, 0, 0);
    if wf < 0 { return -1; }
    wr_full(wf, &nw, q);
    cclose(wf);
    return 0;
}

fn wcopy(fw: i64, tw: i64) -> i64 {
    let k: i64 = 0;
    while k < 4 {
        mp_copy(fw * 4 + k, tw * 4 + k);
        k = k + 1;
    }
    store64(&PN + tw * 8, load64(&PN + fw * 8));
    store64(&FMT + tw * 8, load64(&FMT + fw * 8));
    store64(&FOC + tw * 8, load64(&FOC + fw * 8));
    store64(&ZOOM + tw * 8, load64(&ZOOM + fw * 8));
    return 0;
}

fn state_path(name: i64, dst: i64) -> i64 {
    strcpy(dst, "/tmp/mux-");
    strcat(dst, name);
    strcat(dst, ".state");
    return 0;
}

fn rd_full(fd: i64, buf: i64, len: i64) -> i64 {
    let got: i64 = 0;
    while got < len {
        let r: i64 = syscall(SN_READ, fd, buf + got, len - got, 0, 0, 0);
        if r <= 0 { return got; }
        got = got + r;
    }
    return got;
}

fn wr_full(fd: i64, buf: i64, len: i64) -> i64 {
    let put: i64 = 0;
    while put < len {
        let r: i64 = syscall(SN_WRITE, fd, buf + put, len - put, 0, 0, 0);
        if r <= 0 { return put; }
        put = put + r;
    }
    return put;
}

fn wname_set(w: i64, src: i64) -> i64 {
    let dst: i64 = &WNM + w * 24;
    let i: i64 = 0;
    while i < 23 {
        let c: i64 = load8(src + i);
        store8(dst + i, c);
        if c == 0 { i = 23; } else { i = i + 1; }
    }
    store8(dst + 23, 0);
    return 0;
}

fn meta_build(m: i64) -> i64 {
    store64(m, 1296397140);
    store64(m + 8, load64(&WN));
    store64(m + 16, load64(&W));
    let k: i64 = 0;
    while k < 4 {
        store64(m + 24 + k * 8, load64(&PN + k * 8));
        store64(m + 56 + k * 8, load64(&FMT + k * 8));
        store64(m + 88 + k * 8, load64(&FOC + k * 8));
        store64(m + 120 + k * 8, load64(&ZOOM + k * 8));
        k = k + 1;
    }
    k = 0;
    while k < 16 {
        store64(m + 152 + k * 8, load64(&HW + k * 8));
        store64(m + 280 + k * 8, load64(&HC + k * 8));
        store64(m + 408 + k * 8, load64(&VIEW + k * 8));
        store64(m + 536 + k * 8, load64(&ALT + k * 8));
        store64(m + 664 + k * 8, load64(&GR + k * 8));
        store64(m + 792 + k * 8, load64(&GC + k * 8));
        store64(m + 920 + k * 8, load64(&GATTR + k * 8));
        k = k + 1;
    }
    k = 0;
    while k < 128 {
        store8(m + 1048 + k, load8(&WTITLE + k));
        k = k + 1;
    }
    k = 0;
    while k < 96 {
        store8(m + 1264 + k, load8(&WNM + k));
        k = k + 1;
    }
    return 1360;
}

fn state_save() -> i64 {
    let sp: [128] byte = 0;
    state_path(&SESSNAME, &sp);
    let fd: i64 = syscall(SN_OPEN, &sp, 577, 420, 0, 0, 0);
    if fd < 0 { return -1; }
    let m: [1400] byte = 0;
    meta_build(&m);
    let wx0: i64 = load64(&W);
    let gq: i64 = 0;
    while gq < 4 {
        store64(&m + 1200 + gq * 8, load64(&GCOLS + (wx0 * 4 + gq) * 8));
        store64(&m + 1232 + gq * 8, load64(&GROWS + (wx0 * 4 + gq) * 8));
        gq = gq + 1;
    }
    wr_full(fd, &m, 1360);
    wr_full(fd, &GRID, 1048576);
    wr_full(fd, &HIST, 2097152);
    cclose(fd);
    return 0;
}

fn state_load() -> i64 {
    let sp: [128] byte = 0;
    state_path(&SESSNAME, &sp);
    let fd: i64 = syscall(SN_OPEN, &sp, 0, 0, 0, 0, 0);
    if fd < 0 { return 0; }
    let m: [1400] byte = 0;
    if rd_full(fd, &m, 1200) < 1200 { cclose(fd); return 0; }
    let more: i64 = rd_full(fd, &m + 1200, 64);
    let more2: i64 = rd_full(fd, &m + 1264, 96);
    if load64(&m) != 1296397140 { cclose(fd); return 0; }
    let wn: i64 = load64(&m + 8);
    if wn < 1 { wn = 1; }
    if wn > 4 { wn = 4; }
    store64(&WN, wn);
    let w0: i64 = load64(&m + 16);
    if w0 < 0 { w0 = 0; }
    if w0 >= wn { w0 = wn - 1; }
    store64(&W, w0);
    let k: i64 = 0;
    while k < 4 {
        store64(&PN + k * 8, load64(&m + 24 + k * 8));
        store64(&FMT + k * 8, load64(&m + 56 + k * 8));
        store64(&FOC + k * 8, load64(&m + 88 + k * 8));
        store64(&ZOOM + k * 8, load64(&m + 120 + k * 8));
        k = k + 1;
    }
    k = 0;
    while k < 4 {
        if load64(&PN + k * 8) < 1 { store64(&PN + k * 8, 1); }
        if load64(&PN + k * 8) > 4 { store64(&PN + k * 8, 4); }
        if load64(&FOC + k * 8) >= load64(&PN + k * 8) { store64(&FOC + k * 8, load64(&PN + k * 8) - 1); }
        if load64(&FMT + k * 8) < 0 { store64(&FMT + k * 8, 0); }
        if load64(&FMT + k * 8) > 3 { store64(&FMT + k * 8, 0); }
        k = k + 1;
    }
    k = 0;
    while k < 16 {
        store64(&HW + k * 8, load64(&m + 152 + k * 8));
        store64(&HC + k * 8, load64(&m + 280 + k * 8));
        store64(&VIEW + k * 8, load64(&m + 408 + k * 8));
        store64(&ALT + k * 8, load64(&m + 536 + k * 8));
        store64(&GR + k * 8, load64(&m + 664 + k * 8));
        store64(&GC + k * 8, load64(&m + 792 + k * 8));
        store64(&GATTR + k * 8, load64(&m + 920 + k * 8));
        k = k + 1;
    }
    k = 0;
    while k < 128 {
        store8(&WTITLE + k, load8(&m + 1048 + k));
        k = k + 1;
    }
    if more2 == 96 {
        k = 0;
        while k < 96 {
            store8(&WNM + k, load8(&m + 1264 + k));
            k = k + 1;
        }
    }
    if more == 64 {
        let wx1: i64 = load64(&W);
        k = 0;
        while k < 4 {
            store64(&GCOLS + (wx1 * 4 + k) * 8, load64(&m + 1200 + k * 8));
            store64(&GROWS + (wx1 * 4 + k) * 8, load64(&m + 1232 + k * 8));
            k = k + 1;
        }
    }
    rd_full(fd, &GRID, 1048576);
    rd_full(fd, &HIST, 2097152);
    cclose(fd);
    store64(&LOADED, 1);
    return 1;
}

fn mp_copy(from: i64, to: i64) -> i64 {
    let i: i64 = 0;
    let fb: i64 = from * 65536;
    let tb: i64 = to * 65536;
    while i < 65536 { store8(&GRID + tb + i, load8(&GRID + fb + i)); i = i + 1; }
    i = 0;
    let fh: i64 = from * 131072;
    let th: i64 = to * 131072;
    while i < 131072 { store8(&HIST + th + i, load8(&HIST + fh + i)); i = i + 1; }
    store64(&ALT + to * 8, load64(&ALT + from * 8));
    store64(&HW + to * 8, load64(&HW + from * 8));
    store64(&HC + to * 8, load64(&HC + from * 8));
    store64(&VIEW + to * 8, load64(&VIEW + from * 8));
    store64(&PM + to * 8, load64(&PM + from * 8));
    store64(&PP + to * 8, load64(&PP + from * 8));
    store64(&PL + to * 8, load64(&PL + from * 8));
    store64(&ST + to * 8, load64(&ST + from * 8));
    store64(&SB + to * 8, load64(&SB + from * 8));
    return 0;
}

fn set_split_size() -> i64 {
    let rows: i64 = load64(&ROWS);
    let cols: i64 = load64(&COLS);
    let ww: i64 = load64(&W);
    let p0: i64 = ww * 4;
    let pn: i64 = load64(&PN + ww * 8);
    let fmt: i64 = load64(&FMT + ww * 8);
    let h: i64 = rows - 1;
    let z: i64 = p0 + load64(&FOC + ww * 8);
    if load64(&ZOOM + ww * 8) == 1 {
        store64(&GCOLS + z * 8, cols);
        store64(&GROWS + z * 8, h);
        store64(&ST + z * 8, 0);
        store64(&SB + z * 8, rows - 2);
        let wsz: [4] i64 = 0;
        store8(&wsz, rows - 1); store8(&wsz + 2, cols);
        syscall(SN_IOCTL, load64(&PM + z * 8), TIOCSWINSZ, &wsz, 0, 0, 0);
        return 0;
    }
    if pn <= 1 {
        store64(&RR + p0 * 8, 0); store64(&RC + p0 * 8, 0); store64(&RW + p0 * 8, cols); store64(&RH + p0 * 8, h);
    } else if pn == 2 {
        if fmt == 1 {
            let w0: i64 = cols / 2 - 1;
            let w1: i64 = cols - 1 - w0;
            store64(&RR + p0 * 8, 0); store64(&RC + p0 * 8, 0); store64(&RW + p0 * 8, w0); store64(&RH + p0 * 8, h);
            store64(&RR + (p0 + 1) * 8, 0); store64(&RC + (p0 + 1) * 8, w0 + 1); store64(&RW + (p0 + 1) * 8, w1); store64(&RH + (p0 + 1) * 8, h);
        } else if fmt == 2 {
            let w0mv: i64 = cols * 3 / 5;
            let w1mv: i64 = cols - 1 - w0mv;
            store64(&RR + p0 * 8, 0); store64(&RC + p0 * 8, 0); store64(&RW + p0 * 8, w0mv); store64(&RH + p0 * 8, h);
            store64(&RR + (p0 + 1) * 8, 0); store64(&RC + (p0 + 1) * 8, w0mv + 1); store64(&RW + (p0 + 1) * 8, w1mv); store64(&RH + (p0 + 1) * 8, h);
        } else if fmt == 3 {
            let h0mh: i64 = h * 3 / 5;
            let h1mh: i64 = h - 1 - h0mh;
            store64(&RR + p0 * 8, 0); store64(&RC + p0 * 8, 0); store64(&RW + p0 * 8, cols); store64(&RH + p0 * 8, h0mh);
            store64(&RR + (p0 + 1) * 8, h0mh + 1); store64(&RC + (p0 + 1) * 8, 0); store64(&RW + (p0 + 1) * 8, cols); store64(&RH + (p0 + 1) * 8, h1mh);
        } else {
            let h0: i64 = (h - 1) / 2;
            let h1: i64 = h - 1 - h0;
            store64(&RR + p0 * 8, 0); store64(&RC + p0 * 8, 0); store64(&RW + p0 * 8, cols); store64(&RH + p0 * 8, h0);
            store64(&RR + (p0 + 1) * 8, h0 + 1); store64(&RC + (p0 + 1) * 8, 0); store64(&RW + (p0 + 1) * 8, cols); store64(&RH + (p0 + 1) * 8, h1);
        }
    } else if pn == 3 {
        if fmt == 1 {
            let w0b: i64 = cols / 2 - 1;
            let w1b: i64 = cols - 1 - w0b;
            let h0b: i64 = (h - 1) / 2;
            let h1b: i64 = h - 1 - h0b;
            store64(&RR + p0 * 8, 0); store64(&RC + p0 * 8, 0); store64(&RW + p0 * 8, w0b); store64(&RH + p0 * 8, h);
            store64(&RR + (p0 + 1) * 8, 0); store64(&RC + (p0 + 1) * 8, w0b + 1); store64(&RW + (p0 + 1) * 8, w1b); store64(&RH + (p0 + 1) * 8, h0b);
            store64(&RR + (p0 + 2) * 8, h0b + 1); store64(&RC + (p0 + 2) * 8, w0b + 1); store64(&RW + (p0 + 2) * 8, w1b); store64(&RH + (p0 + 2) * 8, h1b);
        } else if fmt == 2 {
            let w0m3: i64 = cols * 3 / 5;
            let w1m3: i64 = cols - 1 - w0m3;
            let h0m3: i64 = (h - 1) / 2;
            let h1m3: i64 = h - 1 - h0m3;
            store64(&RR + p0 * 8, 0); store64(&RC + p0 * 8, 0); store64(&RW + p0 * 8, w0m3); store64(&RH + p0 * 8, h);
            store64(&RR + (p0 + 1) * 8, 0); store64(&RC + (p0 + 1) * 8, w0m3 + 1); store64(&RW + (p0 + 1) * 8, w1m3); store64(&RH + (p0 + 1) * 8, h0m3);
            store64(&RR + (p0 + 2) * 8, h0m3 + 1); store64(&RC + (p0 + 2) * 8, w0m3 + 1); store64(&RW + (p0 + 2) * 8, w1m3); store64(&RH + (p0 + 2) * 8, h1m3);
        } else if fmt == 3 {
            let h0n3: i64 = h * 3 / 5;
            let h1n3: i64 = h - 1 - h0n3;
            let w0n3: i64 = cols / 2 - 1;
            let w1n3: i64 = cols - 1 - w0n3;
            store64(&RR + p0 * 8, 0); store64(&RC + p0 * 8, 0); store64(&RW + p0 * 8, cols); store64(&RH + p0 * 8, h0n3);
            store64(&RR + (p0 + 1) * 8, h0n3 + 1); store64(&RC + (p0 + 1) * 8, 0); store64(&RW + (p0 + 1) * 8, w0n3); store64(&RH + (p0 + 1) * 8, h1n3);
            store64(&RR + (p0 + 2) * 8, h0n3 + 1); store64(&RC + (p0 + 2) * 8, w0n3 + 1); store64(&RW + (p0 + 2) * 8, w1n3); store64(&RH + (p0 + 2) * 8, h1n3);
        } else {
            let h0c: i64 = h / 2 - 1;
            let h1c: i64 = h - 1 - h0c;
            let w0c: i64 = cols / 2 - 1;
            let w1c: i64 = cols - 1 - w0c;
            store64(&RR + p0 * 8, 0); store64(&RC + p0 * 8, 0); store64(&RW + p0 * 8, cols); store64(&RH + p0 * 8, h0c);
            store64(&RR + (p0 + 1) * 8, h0c + 1); store64(&RC + (p0 + 1) * 8, 0); store64(&RW + (p0 + 1) * 8, w0c); store64(&RH + (p0 + 1) * 8, h1c);
            store64(&RR + (p0 + 2) * 8, h0c + 1); store64(&RC + (p0 + 2) * 8, w0c + 1); store64(&RW + (p0 + 2) * 8, w1c); store64(&RH + (p0 + 2) * 8, h1c);
        }
    } else {
        let h0d: i64 = (h - 1) / 2;
        let h1d: i64 = h - 1 - h0d;
        let w0d: i64 = cols / 2 - 1;
        let w1d: i64 = cols - 1 - w0d;
        store64(&RR + p0 * 8, 0); store64(&RC + p0 * 8, 0); store64(&RW + p0 * 8, w0d); store64(&RH + p0 * 8, h0d);
        store64(&RR + (p0 + 1) * 8, 0); store64(&RC + (p0 + 1) * 8, w0d + 1); store64(&RW + (p0 + 1) * 8, w1d); store64(&RH + (p0 + 1) * 8, h0d);
        store64(&RR + (p0 + 2) * 8, h0d + 1); store64(&RC + (p0 + 2) * 8, 0); store64(&RW + (p0 + 2) * 8, w0d); store64(&RH + (p0 + 2) * 8, h1d);
        store64(&RR + (p0 + 3) * 8, h0d + 1); store64(&RC + (p0 + 3) * 8, w0d + 1); store64(&RW + (p0 + 3) * 8, w1d); store64(&RH + (p0 + 3) * 8, h1d);
    }
    let p: i64 = 0;
    while p < 4 {
        store64(&GCOLS + (p0 + p) * 8, load64(&RW + (p0 + p) * 8));
        store64(&GROWS + (p0 + p) * 8, load64(&RH + (p0 + p) * 8));
        store64(&ST + (p0 + p) * 8, 0);
        store64(&SB + (p0 + p) * 8, load64(&RH + (p0 + p) * 8) - 1);
        if load64(&PM + (p0 + p) * 8) > 0 {
            let ws: [4] i64 = 0;
            store8(&ws, load64(&RH + (p0 + p) * 8)); store8(&ws + 2, load64(&RW + (p0 + p) * 8));
            syscall(SN_IOCTL, load64(&PM + (p0 + p) * 8), TIOCSWINSZ, &ws, 0, 0, 0);
        }
        p = p + 1;
    }
    return 0;
}

fn process_cmd(c: i64, s: i64, e: i64) -> i64 {
    let cmd: [128] byte = 0;
    let q: i64 = 0;
    let i: i64 = s;
    while i < e {
        let ch: i64 = load8(&IB + i);
        if ch != RS {
            store8(&cmd + q, ch);
            q = q + 1;
        }
        i = i + 1;
    }
    store8(&cmd + q, 0);
    let ww: i64 = load64(&W);
    let p0: i64 = ww * 4;
    if s_starts(&cmd, "K ") == 1 {
        let v: i64 = atoi(&cmd + 2);
        let t: [1] byte = 0;
        store8(&t, v);
        cwrite(load64(&PM + (p0 + load64(&FOC + ww * 8)) * 8), &t, 1);
    } else if s_starts(&cmd, "PCLOSE") == 1 {
        let pn2: i64 = load64(&PN + ww * 8);
        if pn2 > 1 {
            let f2: i64 = p0 + load64(&FOC + ww * 8);
            let lst: i64 = p0 + pn2 - 1;
            let fi2: i64 = load64(&FOC + ww * 8);
            cclose(load64(&PM + f2 * 8));
            store64(&PM + f2 * 8, 0);
            let sh2: i64 = fi2;
            while sh2 < pn2 - 1 {
                mp_copy(p0 + sh2 + 1, p0 + sh2);
                sh2 = sh2 + 1;
            }
            store64(&PM + lst * 8, 0);
            store64(&PN + ww * 8, pn2 - 1);
            if fi2 > pn2 - 2 { store64(&FOC + ww * 8, pn2 - 2); }
            set_split_size();
            store64(&DIRTY, 1);
        }
    } else if s_starts(&cmd, "SPLIT ") == 1 {
        let v: i64 = atoi(&cmd + 6);
        let pn: i64 = load64(&PN + ww * 8);
        if pn < 4 {
            spawn_pane(p0 + pn, 0);
            store64(&PN + ww * 8, pn + 1);
            store64(&FOC + ww * 8, pn);
        }
        store64(&FMT + ww * 8, v);
        set_split_size();
        store64(&DIRTY, 1);
    } else if streq(&cmd, "WNEW") == 1 {
        let wn: i64 = load64(&WN);
        if wn < 4 {
            store64(&PN + wn * 8, 1);
            store64(&FMT + wn * 8, 1);
            store64(&FOC + wn * 8, 0);
            let cz2: i64 = 0;
            while cz2 < 24 { store8(&WNM + wn * 24 + cz2, 0); cz2 = cz2 + 1; }
            store64(&ZOOM + wn * 8, 0);
            store64(&W, wn);
            spawn_pane(wn * 4, 0);
            store64(&WN, wn + 1);
            set_split_size();
            store64(&DIRTY, 1);
        }
    } else if streq(&cmd, "WCLOSE") == 1 {
        let wn5: i64 = load64(&WN);
        if wn5 > 1 {
            let wc5: i64 = load64(&W);
            let np5: i64 = load64(&PN + wc5 * 8);
            let pp5: i64 = 0;
            while pp5 < np5 {
                let mm5: i64 = load64(&PM + (wc5 * 4 + pp5) * 8);
                if mm5 > 0 { cclose(mm5); }
                store64(&PM + (wc5 * 4 + pp5) * 8, 0);
                pp5 = pp5 + 1;
            }
            let lw5: i64 = wn5 - 1;
            let iw5: i64 = wc5;
            while iw5 < lw5 { wcopy(iw5 + 1, iw5); iw5 = iw5 + 1; }
            store64(&PN + lw5 * 8, 0);
            store64(&WN, wn5 - 1);
            let nw5: i64 = load64(&W);
            if nw5 >= wn5 - 1 { store64(&W, wn5 - 2); }
            set_split_size();
            store64(&DIRTY, 1);
        }
    } else if streq(&cmd, "WNEXT") == 1 {
        let wn2: i64 = load64(&WN);
        if wn2 > 1 {
            store64(&W, (ww + 1) % wn2);
            set_split_size();
            store64(&DIRTY, 1);
        }
    } else if streq(&cmd, "WPREV") == 1 {
        let wn3: i64 = load64(&WN);
        if wn3 > 1 {
            let nw: i64 = ww - 1;
            if nw < 0 { nw = wn3 - 1; }
            store64(&W, nw);
            set_split_size();
            store64(&DIRTY, 1);
        }
    } else if streq(&cmd, "FOC") == 1 {
        if load64(&PN + ww * 8) > 1 {
            store64(&FOC + ww * 8, (load64(&FOC + ww * 8) + 1) % load64(&PN + ww * 8));
        }
        store64(&DIRTY, 1);
    } else if streq(&cmd, "ZOOM") == 1 {
        if load64(&PN + ww * 8) > 1 {
            if load64(&ZOOM + ww * 8) == 1 { store64(&ZOOM + ww * 8, 0); } else { store64(&ZOOM + ww * 8, 1); }
            set_split_size();
            store64(&DIRTY, 1);
        }
    } else if s_starts(&cmd, "SWAPP ") == 1 {
        let a9: i64 = atoi(&cmd + 6);
        let j9: i64 = 6;
        while load8(&cmd + j9) != 0 && load8(&cmd + j9) != 32 { j9 = j9 + 1; }
        let b9: i64 = atoi(&cmd + j9 + 1);
        let np9: i64 = load64(&PN + ww * 8);
        if a9 >= 0 && b9 >= 0 && a9 < np9 && b9 < np9 && a9 != b9 {
            if load64(&PM + 15 * 8) == 0 {
                mp_copy(a9, 15);
                mp_copy(b9, a9);
                mp_copy(15, b9);
                store64(&PM + 15 * 8, 0);
                set_split_size();
                store64(&DIRTY, 1);
            }
        }
    } else if s_starts(&cmd, "WNM ") == 1 {
        let wvz: i64 = atoi(&cmd + 4);
        if wvz >= 0 && wvz < 4 {
            let qvz: i64 = 0;
            let spvz: i64 = 0 - 1;
            let stvz: i64 = 0;
            while stvz == 0 {
                let cvz: i64 = load8(&cmd + 4 + qvz);
                if cvz == 0 { stvz = 1; } else {
                    if cvz == 32 { spvz = qvz; stvz = 1; } else { qvz = qvz + 1; }
                }
            }
            if spvz >= 0 { wname_set(wvz, &cmd + 4 + spvz + 1); store64(&DIRTY, 1); }
        }
    } else if s_starts(&cmd, "SETSZ ") == 1 {
        let pz: i64 = &cmd + 6;
        let rz: i64 = atoi(pz);
        let kz: i64 = 0;
        let spz: i64 = 0 - 1;
        let stz: i64 = 0;
        while stz == 0 {
            let cz: i64 = load8(pz + kz);
            if cz == 0 { stz = 1; } else {
                if cz == 32 { spz = kz; stz = 1; } else { kz = kz + 1; }
            }
        }
        let ccz: i64 = 0;
        if spz >= 0 { ccz = atoi(pz + spz + 1); }
        if rz >= 2 && ccz >= 2 && rz <= 300 && ccz <= 500 {
            store64(&ROWS, rz);
            store64(&COLS, ccz);
            set_split_size();
            store64(&DIRTY, 1);
        }
    } else if s_starts(&cmd, "SETFMT ") == 1 {
        let v9: i64 = atoi(&cmd + 7);
        if v9 >= 0 && v9 <= 3 {
            store64(&FMT + ww * 8, v9);
            set_split_size();
            store64(&DIRTY, 1);
        }
    } else if s_starts(&cmd, "SELW ") == 1 {
        let v: i64 = atoi(&cmd + 5);
        let wn9: i64 = load64(&WN);
        if v >= 0 {
            if v < wn9 {
                store64(&W, v);
                set_split_size();
                store64(&DIRTY, 1);
            }
        }
    } else if s_starts(&cmd, "SELP ") == 1 {
        let v: i64 = atoi(&cmd + 5);
        if v >= 0 {
            if v < load64(&PN + ww * 8) {
                store64(&FOC + ww * 8, v);
                store64(&DIRTY, 1);
            }
        }
    } else if s_starts(&cmd, "KILLW ") == 1 {
        let v: i64 = atoi(&cmd + 6);
        let wn6: i64 = load64(&WN);
        if wn6 > 1 {
            if v >= 0 {
                if v < wn6 {
                    let np6: i64 = load64(&PN + v * 8);
                    let pp6: i64 = 0;
                    while pp6 < np6 {
                        let mm6: i64 = load64(&PM + (v * 4 + pp6) * 8);
                        if mm6 > 0 { cclose(mm6); }
                        store64(&PM + (v * 4 + pp6) * 8, 0);
                        pp6 = pp6 + 1;
                    }
                    let iw6: i64 = v;
                    while iw6 < wn6 - 1 {
                        wcopy(iw6 + 1, iw6);
                        iw6 = iw6 + 1;
                    }
                    store64(&PN + (wn6 - 1) * 8, 0);
                    store64(&WN, wn6 - 1);
                    let cw6: i64 = load64(&W);
                    if cw6 > v { store64(&W, cw6 - 1); }
                    if load64(&W) > wn6 - 2 { store64(&W, wn6 - 2); }
                    set_split_size();
                    store64(&DIRTY, 1);
                }
            }
        }
    } else if s_starts(&cmd, "SCROLL ") == 1 {
        let v: i64 = atoi(&cmd + 7);
        let p: i64 = p0 + load64(&FOC + ww * 8);
        if v == 0 {
            store64(&VIEW + p * 8, 0);
        } else {
            let hc: i64 = load64(&HC + p * 8);
            let nv: i64 = load64(&VIEW + p * 8) - v;
            if nv < 0 { nv = 0; }
            if nv > hc { nv = hc; }
            store64(&VIEW + p * 8, nv);
        }
        store64(&DIRTY, 1);
    } else if s_starts(&cmd, "WTITLE ") == 1 {
        let tq: i64 = 0;
        while tq < 31 && load8(&cmd + 7 + tq) != 0 {
            store8(&WTITLE + ww * 32 + tq, load8(&cmd + 7 + tq));
            tq = tq + 1;
        }
        store8(&WTITLE + ww * 32 + tq, 0);
        store64(&DIRTY, 1);
    } else if streq(&cmd, "COPYF") == 1 {
        let fp7: i64 = p0 + load64(&FOC + ww * 8);
        let gr7: i64 = load64(&GROWS + fp7 * 8);
        let q7: i64 = 0;
        let r7: i64 = 0;
        while r7 < gr7 && q7 < 7600 {
            q7 = copy_row(fp7, r7, &CPYB, q7);
            r7 = r7 + 1;
        }
        while q7 > 0 && load8(&CPYB + q7 - 1) == 10 { q7 = q7 - 1; }
        store8(&CPYB + q7, 10);
        q7 = q7 + 1;
        let cp: [96] byte = 0;
        strcpy(&cp, "/tmp/mux-");
        strcat(&cp, &SESSNAME);
        strcat(&cp, ".copy.txt");
        let cf: i64 = syscall(SN_OPEN, &cp, 577, 420, 0, 0, 0);
        if cf >= 0 {
            wr_full(cf, &CPYB, q7);
            cclose(cf);
            let oc: [160] byte = 0;
            store8(&oc, RS);
            strcpy(&oc + 1, "OSCF ");
            strcat(&oc, &cp);
            strcat(&oc, "\n");
            cwrite(c, &oc, slen(&oc));
        }
        store64(&DIRTY, 1);
    } else if s_starts(&cmd, "RUN ") == 1 {
        let fp9: i64 = p0 + load64(&FOC + ww * 8);
        let pm9: i64 = load64(&PM + fp9 * 8);
        let t9: [1024] byte = 0;
        strcpy(&t9, &cmd + 4);
        let ln9: i64 = slen(&t9);
        if pm9 > 0 && ln9 > 0 {
            cwrite(pm9, &t9, ln9);
            let cr9: [2] byte = 0;
            store8(&cr9, 13);
            cwrite(pm9, &cr9, 1);
        }
    } else if s_starts(&cmd, "MOUSE ") == 1 {
        let a1: [16] byte = 0;
        let a2: [16] byte = 0;
        let a3: [16] byte = 0;
        tok(&cmd + 6, 0, &a1);
        tok(&cmd + 6, 1, &a2);
        tok(&cmd + 6, 2, &a3);
        let mb2: i64 = atoi(&a1);
        let mx2: i64 = atoi(&a2);
        let my2: i64 = atoi(&a3);
        let hit: i64 = 0 - 1;
        let q9: i64 = 0;
        while q9 < load64(&PN + ww * 8) {
            let pi9: i64 = p0 + q9;
            let r09: i64 = load64(&RR + pi9 * 8);
            let c09: i64 = load64(&RC + pi9 * 8);
            let rw9: i64 = load64(&RW + pi9 * 8);
            let rh9: i64 = load64(&RH + pi9 * 8);
            if my2 - 1 >= r09 && my2 - 1 < r09 + rh9 && mx2 - 1 >= c09 && mx2 - 1 < c09 + rw9 { hit = q9; }
            q9 = q9 + 1;
        }
        if hit >= 0 { store64(&FOC + ww * 8, hit); }
        let fp9: i64 = p0 + load64(&FOC + ww * 8);
        if mb2 == 64 {
            let nv9: i64 = load64(&VIEW + fp9 * 8) + 3;
            if nv9 > load64(&HC + fp9 * 8) { nv9 = load64(&HC + fp9 * 8); }
            store64(&VIEW + fp9 * 8, nv9);
        } else if mb2 == 65 {
            let nv8: i64 = load64(&VIEW + fp9 * 8) - 3;
            if nv8 < 0 { nv8 = 0; }
            store64(&VIEW + fp9 * 8, nv8);
        }
        store64(&DIRTY, 1);
    } else if streq(&cmd, "QUIT") == 1 {
        store64(&QUITF, 1);
        cwrite(c, "Q\n", 2);
    } else if streq(&cmd, "SAVE") == 1 {
        state_save();
        cwrite(c, "S\n", 2);
    } else if streq(&cmd, "INFO") == 1 {
        let ib: [128] byte = 0;
        strcpy(&ib, "I ");
        strcat(&ib, &SESSNAME);
        strcat(&ib, " win=");
        cat_num(&ib, load64(&W) + 1);
        strcat(&ib, "/");
        cat_num(&ib, load64(&WN));
        strcat(&ib, " panes=");
        cat_num(&ib, load64(&PN + ww * 8));
        strcat(&ib, "\n");
        cwrite(c, &ib, slen(&ib));
    } else if s_starts(&cmd, "RES ") == 1 {
        let fr: [16] byte = 0;
        let fc: [16] byte = 0;
        tok(&cmd + 4, 0, &fr);
        tok(&cmd + 4, 1, &fc);
        store64(&ROWS, atoi(&fr));
        store64(&COLS, atoi(&fc));
        set_split_size();
        store64(&DIRTY, 1);
    }
    return 0;
}

fn handle_input(c: i64) -> i64 {
    let p: i64 = 0;
    let start: i64 = 0;
    let total: i64 = load64(&IBN);
    while p < total {
        if load8(&IB + p) == 10 {
            process_cmd(c, start, p);
            start = p + 1;
        }
        p = p + 1;
    }
    let left: i64 = total - start;
    let j: i64 = 0;
    while j < left {
        store8(&IB + j, load8(&IB + start + j));
        j = j + 1;
    }
    store64(&IBN, left);
    return 0;
}

fn dbg_num(n: i64) -> i64 {
    let t: [24] byte = 0;
    utoa(n, &t, 10);
    return dbg(&t);
}

fn dbg(s: i64) -> i64 {
    let fd: i64 = syscall(SN_OPEN, "/tmp/mux.log", 1089, 420, 0, 0, 0);
    if fd < 0 { return 0; }
    cwrite(fd, s, slen(s));
    cclose(fd);
    return 0;
}

fn pump_panes() -> i64 {
    let ww: i64 = load64(&W);
    let p0: i64 = ww * 4;
    let np: i64 = load64(&PN + ww * 8);
    let i: i64 = p0;
    while i < p0 + np {
        if load64(&PM + i * 8) > 0 {
            let n: i64 = cread(load64(&PM + i * 8), &GB, 4096);
            if n > 0 {
                feed(i, &GB, n);
                store64(&DIRTY, 1);
            }
        }
        i = i + 1;
    }
    return 0;
}

fn serve(c: i64) -> i64 {
    set_nonblock(c);
    store64(&ROWS, 24);
    store64(&COLS, 80);
    if load64(&LOADED) == 0 {
        store64(&W, 0);
        store64(&WN, 1);
        store64(&PN, 1);
        store64(&FMT, 1);
        store64(&FOC, 0);
    }
    store64(&IBN, 0);
    set_split_size();
    render(c);
    while 1 {
        let ww: i64 = load64(&W);
        let p0: i64 = ww * 4;
        let np: i64 = load64(&PN + ww * 8);
        pump_panes();
        let k: i64 = cread(c, &GB2, 256);
        if k == 0 { return 0; }
        if k > 0 {
            let q2: i64 = 0;
            while q2 < k {
                store8(&IB + load64(&IBN), load8(&GB2 + q2));
                store64(&IBN, load64(&IBN) + 1);
                q2 = q2 + 1;
            }
            handle_input(c);
        }
        if load64(&QUITF) == 1 { return 2; }
        if load64(&DIRTY) == 1 {
            render(c);
            store64(&DIRTY, 0);
        }
        store64(&SAVEC, load64(&SAVEC) + 1);
        if load64(&SAVEC) > 200 {
            store64(&SAVEC, 0);
            state_save();
            reg_add(&SESSNAME);
        }
        sleep_ms(8);
    }
    return 0;
}

fn session_loop(lfd: i64) -> i64 {
    set_nonblock(lfd);
    while 1 {
        let c: i64 = syscall(SN_ACCEPT, lfd, 0, 0, 0, 0, 0);
        if c < 0 {
            store64(&SAVEC, load64(&SAVEC) + 1);
            if load64(&SAVEC) > 400 {
                store64(&SAVEC, 0);
                state_save();
                reg_add(&SESSNAME);
            }
            sleep_ms(8);
            continue;
        }
        store64(&SAVEC, 0);
        let r1: i64 = serve(c);
        state_save();
        cclose(c);
        if r1 == 2 {
            # QUIT：退出前把自家 sock/pid 清掉（否则 rename/重开时留垃圾，旧名还能被误判）
            let spq: [128] byte = 0;
            mux_path(&SESSNAME, &spq);
            syscall(SN_UNLINK, &spq, 0, 0, 0, 0, 0);
            let ppq: [128] byte = 0;
            pid_path(&SESSNAME, &ppq);
            syscall(SN_UNLINK, &ppq, 0, 0, 0, 0, 0);
            syscall(SN_EXIT, 0, 0, 0, 0, 0, 0);
        }
    }
    return 0;
}

# ---------- 客户端 ----------
fn term_raw(fd: i64, save: i64) -> i64 {
    let t: [64] byte = 0;
    let r: i64 = syscall(SN_IOCTL, fd, TCGETS, &t, 0, 0, 0);
    if r < 0 { return -1; }
    let i: i64 = 0;
    while i < 64 { store8(save + i, load8(&t + i)); i = i + 1; }
    store8(&t + 12, load8(&t + 12) & 240);
    store8(&t + 1, load8(&t + 1) & 251);
    store8(&t + 4, load8(&t + 4) & 254);
    syscall(SN_IOCTL, fd, TCSETS, &t, 0, 0, 0);
    return 0;
}

fn term_restore(fd: i64, save: i64) -> i64 {
    return syscall(SN_IOCTL, fd, TCSETS, save, 0, 0, 0);
}

let PEND: [8] i64 = 0;

fn find_nl(buf: i64, from: i64, n: i64) -> i64 {
    let j: i64 = from;
    while j < n && load8(buf + j) != 10 { j = j + 1; }
    return j;
}
let WIN_NAME: [64] byte = 0;

fn isplit(fd: i64, v: i64) -> i64 {
    let b: [32] byte = 0;
    store8(&b, RS);
    strcpy(&b + 1, "SPLIT ");
    cat_num(&b, v);
    strcat(&b, "\n");
    cwrite(fd, &b, slen(&b));
    return 0;
}

fn key_send(fd: i64, ch: i64) -> i64 {
    let b: [32] byte = 0;
    store8(&b, RS);
    strcpy(&b + 1, "K ");
    cat_num(&b, ch);
    strcat(&b, "\n");
    cwrite(fd, &b, slen(&b));
    return 0;
}

fn die_line(fd: i64, prompt: i64) -> i64 {
    let ws2: [8] i64 = 0;
    syscall(SN_IOCTL, 1, TIOCGWINSZ, &ws2, 0, 0, 0);
    let rr2: i64 = load8(&ws2) + (load8(&ws2 + 1) << 8);
    if rr2 == 0 { rr2 = 24; }
    let seq: [32] byte = 0;
    strcpy(&seq, "\x1b[");
    cat_num(&seq, rr2);
    strcat(&seq, ";1H\x1b[0m");
    cwrite(1, &seq, slen(&seq));
    cwrite(1, prompt, slen(prompt));
    let out: [64] byte = 0;
    let ol: i64 = 0;
    while 1 {
        let c1: [1] byte = 0;
        let r1: i64 = cread(0, &c1, 1);
        if r1 <= 0 { sleep_ms(8); }
        else {
            let ch1: i64 = load8(&c1);
            if ch1 == 10 || ch1 == 13 { return 0; }
            if ch1 == 27 { return 0; }
            if ch1 == 127 || ch1 == 8 {
                if ol > 0 {
                    ol = ol - 1;
                    store8(&out + ol, 0);
                    cwrite(1, "\x08 \x08", 4);
                }
            } else if ch1 >= 32 && ol < 60 {
                store8(&out + ol, ch1);
                ol = ol + 1;
                store8(&out + ol, 0);
                cwrite(1, &c1, 1);
            }
        }
    }
    if ol > 0 {
        let bcmd: [96] byte = 0;
        store8(&bcmd, RS);
        strcpy(&bcmd + 1, "WTITLE ");
        strcat(&bcmd, &out);
        strcat(&bcmd, "\n");
        cwrite(fd, &bcmd, slen(&bcmd));
    }
    return 0;
}

fn binds_path(name: i64, dst: i64) -> i64 {
    strcpy(dst, "/tmp/.mux-");
    strcat(dst, name);
    strcat(dst, ".binds");
    return 0;
}

fn plug_out_path(name: i64, dst: i64) -> i64 {
    strcpy(dst, "/tmp/.mux/plugins/");
    strcat(dst, name);
    return 0;
}

fn bind_lookup(name: i64, code: i64, dst: i64) -> i64 {
    let bp: [128] byte = 0;
    binds_path(name, &bp);
    let f: i64 = syscall(SN_OPEN, &bp, 0, 0, 0, 0, 0);
    if f < 0 { return 0; }
    let n: i64 = rd_full(f, &BBUF, 2000);
    cclose(f);
    if n <= 0 { return 0; }
    store8(&BBUF + n, 0);
    let s0: i64 = 0;
    let i0: i64 = 0;
    let hit: i64 = 0;
    while i0 <= n {
        if i0 == n || load8(&BBUF + i0) == 10 {
            let tb: i64 = 0 - 1;
            let j: i64 = s0;
            while j < i0 {
                if load8(&BBUF + j) == 9 { tb = j; j = i0; } else { j = j + 1; }
            }
            if tb > s0 {
                let kn: [24] byte = 0;
                let kq: i64 = 0;
                let k2: i64 = s0;
                while k2 < tb && kq < 22 {
                    store8(&kn + kq, load8(&BBUF + k2));
                    kq = kq + 1;
                    k2 = k2 + 1;
                }
                store8(&kn + kq, 0);
                if atoi(&kn) == code {
                    store8(dst, 0);
                    let cq: i64 = 0;
                    let c2: i64 = tb + 1;
                    while c2 < i0 && cq < 1000 {
                        store8(dst + cq, load8(&BBUF + c2));
                        cq = cq + 1;
                        c2 = c2 + 1;
                    }
                    store8(dst + cq, 0);
                    hit = 1;
                }
            }
            s0 = i0 + 1;
        }
        i0 = i0 + 1;
    }
    return hit;
}

fn cmd_bind(name: i64, key: i64, cmd: i64) -> i64 {
    let bp: [128] byte = 0;
    binds_path(name, &bp);
    let f: i64 = syscall(SN_OPEN, &bp, 1601, 420, 0, 0, 0);
    if f < 0 { print("无法写 "); print(&bp); print("\n"); return 1; }
    let ln: [256] byte = 0;
    cat_num(&ln, key);
    strcat(&ln, "\t");
    strcat(&ln, cmd);
    strcat(&ln, "\n");
    wr_full(f, &ln, slen(&ln));
    cclose(f);
    let kb: [2] byte = 0;
    store8(&kb, key);
    store8(&kb + 1, 0);
    print("已绑定 Ctrl-b ");
    print(&kb);
    print(" → ");
    print(cmd);
    print("\n");
    return 0;
}

fn cmd_plug(name: i64, src: i64) -> i64 {
    let d1: [64] byte = 0;
    strcpy(&d1, "/tmp/.mux");
    let d2: [64] byte = 0;
    strcpy(&d2, "/tmp/.mux/plugins");
    syscall(SN_MKDIR, &d1, 493, 0, 0, 0, 0);
    syscall(SN_MKDIR, &d2, 493, 0, 0, 0, 0);
    let out: [128] byte = 0;
    plug_out_path(name, &out);
    let moc: [128] byte = 0;
    strcpy(&moc, "/usr/lib/motoko/bin/motoko-mo");
    let f: i64 = syscall(SN_OPEN, &moc, 0, 0, 0, 0, 0);
    if f >= 0 { cclose(f); }
    if f < 0 {
        strcpy(&moc, "/usr/local/bin/moc");
        f = syscall(SN_OPEN, &moc, 0, 0, 0, 0, 0);
        if f >= 0 { cclose(f); }
    }
    if f < 0 {
        strcpy(&moc, "/home/user/Doubao/chats/38457318216236034/mo-lang/bin/moc");
        f = syscall(SN_OPEN, &moc, 0, 0, 0, 0, 0);
        if f >= 0 { cclose(f); }
    }
    if f < 0 { print("未找到 moc（可放 /usr/lib/motoko/bin/motoko-mo）\n"); return 1; }
    let pid: i64 = syscall(SN_FORK, 0, 0, 0, 0, 0, 0);
    if pid == 0 {
        let av: [4] i64 = 0;
        store64(&av, &moc);
        store64(&av + 8, src);
        store64(&av + 16, &out);
        let e0: [32] byte = 0;
        strcpy(&e0, "PATH=/usr/local/bin:/usr/bin:/bin");
        let ea: [2] i64 = 0;
        store64(&ea, &e0);
        syscall(SN_EXECVE, &moc, &av, &ea, 0, 0, 0);
        syscall(SN_EXIT, 127, 0, 0, 0, 0, 0);
    }
    let st: [8] i64 = 0;
    syscall(SN_WAIT4, pid, &st, 0, 0, 0, 0);
    let code: i64 = load64(&st) % 256;
    if code != 0 {
        let cb: [16] byte = 0;
        cat_num(&cb, code);
        print("插件编译失败（status ");
        print(&cb);
        print("）\n");
        return 1;
    }
    print("插件已生成：");
    print(&out);
    print("\n用法：mux bind ");
    print(name);
    print(" 80 '");
    print(&out);
    print("'\n");
    return 0;
}

fn handle_ctrl(fd: i64, ch: i64) -> i64 {
    if ch == 100 { return 1; }
    if ch == 37 { isplit(fd, 1); }
    if ch == 34 { isplit(fd, 2); }
    if ch == 91 {
        let b4: [32] byte = 0;
        store8(&b4, RS); strcpy(&b4 + 1, "SCROLL -8\n");
        cwrite(fd, &b4, slen(&b4));
    }
    if ch == 93 {
        let b5: [32] byte = 0;
        store8(&b5, RS); strcpy(&b5 + 1, "SCROLL 8\n");
        cwrite(fd, &b5, slen(&b5));
    }
    if ch == 113 {
        let b6: [32] byte = 0;
        store8(&b6, RS); strcpy(&b6 + 1, "SCROLL 0\n");
        cwrite(fd, &b6, slen(&b6));
    }
    if ch == 110 {
        let bn: [32] byte = 0;
        store8(&bn, RS); strcpy(&bn + 1, "WNEXT\n");
        cwrite(fd, &bn, slen(&bn));
    }
    if ch == 112 {
        let bp: [32] byte = 0;
        store8(&bp, RS); strcpy(&bp + 1, "WPREV\n");
        cwrite(fd, &bp, slen(&bp));
    }
    if ch == 99 {
        let bc: [32] byte = 0;
        store8(&bc, RS); strcpy(&bc + 1, "WNEW\n");
        cwrite(fd, &bc, slen(&bc));
    }
    if ch == 44 {
        die_line(fd, "重命名窗口: ");
    }
    if ch == 87 {
        let bw: [32] byte = 0;
        store8(&bw, RS); strcpy(&bw + 1, "WCLOSE\n");
        cwrite(fd, &bw, slen(&bw));
    }
    if ch == 38 {
        let b8: [32] byte = 0;
        store8(&b8, RS); strcpy(&b8 + 1, "PCLOSE\n");
        cwrite(fd, &b8, slen(&b8));
    }
    if ch == 122 {
        let b7: [32] byte = 0;
        store8(&b7, RS); strcpy(&b7 + 1, "ZOOM\n");
        cwrite(fd, &b7, slen(&b7));
    }
    if ch == 111 {
        let b: [32] byte = 0;
        store8(&b, RS);
        strcpy(&b + 1, "FOC\n");
        cwrite(fd, &b, slen(&b));
    }
    if ch == 121 || ch == 89 {
        let cy: [32] byte = 0;
        store8(&cy, RS);
        strcpy(&cy + 1, "COPYF\n");
        cwrite(fd, &cy, slen(&cy));
    }
    let bt: [1024] byte = 0;
    if bind_lookup(&SESSNAME, ch, &bt) == 1 {
        let rq: [1056] byte = 0;
        store8(&rq, RS);
        strcpy(&rq + 1, "RUN ");
        strcat(&rq, &bt);
        strcat(&rq, "\n");
        cwrite(fd, &rq, slen(&rq));
    }
    return 0;
}

fn split_semi(src: i64, oa: i64, ob: i64, oc: i64) -> i64 {
    let i: i64 = 0;
    let part: i64 = 0;
    let q: i64 = 0;
    store8(oa, 0); store8(ob, 0); store8(oc, 0);
    while load8(src + i) != 0 {
        let ch: i64 = load8(src + i);
        if ch == 59 {
            part = part + 1;
            q = 0;
        } else {
            if part == 0 { store8(oa + q, ch); store8(oa + q + 1, 0); }
            else if part == 1 { store8(ob + q, ch); store8(ob + q + 1, 0); }
            else { store8(oc + q, ch); store8(oc + q + 1, 0); }
            q = q + 1;
        }
        i = i + 1;
    }
    return 0;
}

fn ignore_hup() -> i64 {
    let act: [32] byte = 0;
    store64(&act, 1);
    store64(&act + 8, 0);
    store64(&act + 16, 0);
    store64(&act + 24, 0);
    return syscall(13, 1, &act, 0, 8, 0, 0);
}

fn cmd_attach(name: i64, ro: i64) -> i64 {
    let sp: [128] byte = 0;
    mux_path(name, &sp);
    let fd: i64 = unix_socket();
    if fd < 0 { return 1; }
    if un_connect(fd, &sp) < 0 {
        print("mux: 会话 ");
        print(name);
        print(" 的 server 未运行（proot 每条 exec 会收走进程）。\n");
        print("mux: 无头操作：mux capture-pane -p -t ");
        print(name);
        print("  /  mux send-keys -t ");
        print(name);
        print(" 'cmd' Enter\n");
        print("mux: 常驻：在持久终端里跑 mux serve ");
        print(name);
        print(" 或 mux new-session -d -s ");
        print(name);
        print("\n");
        cclose(fd);
        return 1;
    }
    strcpy(&SESSNAME, name);
    let sv: [64] byte = 0;
    let trm: i64 = term_raw(0, &sv);
    if trm < 0 {
        print("mux: attach 需要真实 TTY（当前 fd0 不是终端，terminal_exec 就属于这种）。\n");
        print("mux: 已保持连接但不进入交互；建议改用：mux capture-pane -p -t ");
        print(name);
        print("  /  mux send-keys -t ");
        print(name);
        print(" 'cmd' Enter\n");
        cclose(fd);
        return 2;
    }
    cwrite(1, "\x1b[2J\x1b[H\x1b[?1000h\x1b[?1006h", 23);
    set_nonblock(0);
    set_nonblock(fd);
    let prefix: i64 = 0;
    let lastsz: i64 = 0;
    let rnm: i64 = 0;
    let rbuf: [64] byte = 0;
    let rl: i64 = 0;
    while 1 {
        let ws: [8] i64 = 0;
        syscall(SN_IOCTL, 1, TIOCGWINSZ, &ws, 0, 0, 0);
        let rr: i64 = load8(&ws) + (load8(&ws + 1) << 8);
        let cc: i64 = load8(&ws + 2) + (load8(&ws + 3) << 8);
        if rr == 0 { rr = 24; }
        if cc == 0 { cc = 80; }
        let sig: i64 = rr * 1000 + cc;
        if sig != lastsz {
            lastsz = sig;
            let b: [32] byte = 0;
            store8(&b, RS);
            strcpy(&b + 1, "RES ");
            cat_num(&b, rr);
            strcat(&b, " ");
            cat_num(&b, cc);
            strcat(&b, "\n");
            cwrite(fd, &b, slen(&b));
        }
        let n: i64 = cread(fd, &GB, 4096);
        if n == 0 { break; }
        if n > 0 {
            let i: i64 = 0;
            while i < n {
                if load64(&PEND) > 0 {
                    let one: [1] byte = 0;
                    store8(&one, load8(&GB + i));
                    cwrite(1, &one, 1);
                    store64(&PEND, load64(&PEND) - 1);
                    i = i + 1;
                } else if load8(&GB + i) == RS {
                    let j: i64 = find_nl(&GB, i + 1, n);
                    let cmd: [64] byte = 0;
                    let q: i64 = 0;
                    while i + 1 + q < j {
                        store8(&cmd + q, load8(&GB + i + 1 + q));
                        q = q + 1;
                    }
                    store8(&cmd + q, 0);
                    if s_starts(&cmd, "FRAME ") == 1 {
                        store64(&PEND, atoi(&cmd + 6));
                    } else if streq(&cmd, "CLR") == 1 {
                        cwrite(1, "\x1b[2J\x1b[H", 7);
                    } else if s_starts(&cmd, "OSCF ") == 1 {
                        print("[已复制] ");
                        print(&cmd + 5);
                        print("\n");
                    }
                    i = j + 1;
                } else {
                    let one2: [1] byte = 0;
                    store8(&one2, load8(&GB + i));
                    cwrite(1, &one2, 1);
                    i = i + 1;
                }
            }
        }
        let k: i64 = 0;
        if ro == 0 { k = cread(0, &GB2, 256); }
        if k > 0 {
            let i2: i64 = 0;
            while i2 < k {
                let ch: i64 = load8(&GB2 + i2);
                let msk: i64 = 0;
                if ch == 27 && i2 + 4 < k && load8(&GB2 + i2 + 1) == 91 && load8(&GB2 + i2 + 2) == 60 {
                    let mj: i64 = i2 + 3;
                    while mj < k && load8(&GB2 + mj) != 77 && load8(&GB2 + mj) != 109 { mj = mj + 1; }
                    if mj < k {
                        let mb: [48] byte = 0;
                        let mq: i64 = 0;
                        let mk: i64 = i2 + 3;
                        while mk < mj && mq < 47 {
                            store8(&mb + mq, load8(&GB2 + mk));
                            mq = mq + 1;
                            mk = mk + 1;
                        }
                        store8(&mb + mq, 0);
                        let ma: [16] byte = 0;
                        let mcx: [16] byte = 0;
                        let mcy: [16] byte = 0;
                        split_semi(&mb, &ma, &mcx, &mcy);
                        let mc2: [48] byte = 0;
                        store8(&mc2, RS);
                        strcpy(&mc2 + 1, "MOUSE ");
                        cat_num(&mc2, atoi(&ma));
                        strcat(&mc2, " ");
                        cat_num(&mc2, atoi(&mcx));
                        strcat(&mc2, " ");
                        cat_num(&mc2, atoi(&mcy));
                        strcat(&mc2, "\n");
                        cwrite(fd, &mc2, slen(&mc2));
                        i2 = mj + 1;
                        msk = 1;
                    }
                }
                if msk == 1 {
                } else if prefix == 1 {
                    prefix = 0;
                    if ch == 44 {
                        rnm = 1;
                        rl = 0;
                        store8(&rbuf, 0);
                        let sq: [40] byte = 0;
                        strcpy(&sq, "\x1b[");
                        cat_num(&sq, rr);
                        strcat(&sq, ";1H\x1b[0m\x1b[7m 重命名窗口: \x1b[0m");
                        cwrite(1, &sq, slen(&sq));
                    } else {
                        let rc: i64 = handle_ctrl(fd, ch);
                        if rc == 1 {
                            cwrite(1, "\x1b[?1000l\x1b[?1006l\x1b[2J\x1b[H", 23);
                            term_restore(0, &sv);
                            print("[已分离]\n");
                            return 0;
                        }
                    }
                } else if rnm == 1 {
                    if ch == 10 || ch == 13 {
                        rnm = 0;
                        if rl > 0 {
                            let rb: [96] byte = 0;
                            store8(&rb, RS);
                            strcpy(&rb + 1, "WTITLE ");
                            strcat(&rb, &rbuf);
                            strcat(&rb, "\n");
                            cwrite(fd, &rb, slen(&rb));
                        }
                        let rs2: [40] byte = 0;
                        store8(&rs2, RS);
                        strcpy(&rs2 + 1, "RES ");
                        cat_num(&rs2, rr);
                        strcat(&rs2, " ");
                        cat_num(&rs2, cc);
                        strcat(&rs2, "\n");
                        cwrite(fd, &rs2, slen(&rs2));
                    } else if ch == 127 || ch == 8 {
                        if rl > 0 { rl = rl - 1; store8(&rbuf + rl, 0); cwrite(1, "\x08 \x08", 4); }
                    } else if ch >= 32 && rl < 60 {
                        store8(&rbuf + rl, ch);
                        rl = rl + 1;
                        store8(&rbuf + rl, 0);
                        let one3: [1] byte = 0;
                        store8(&one3, ch);
                        cwrite(1, &one3, 1);
                    }
                } else if ch == 2 {
                    prefix = 1;
                } else {
                    key_send(fd, ch);
                }
                i2 = i2 + 1;
            }
        }
        sleep_ms(3);
    }
    term_restore(0, &sv);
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
    strcpy(&SESSNAME, name);
    let has: i64 = state_load();
    if has == 0 {
        store64(&W, 0);
        store64(&WN, 1);
        store64(&PN, 1);
        store64(&PN + 8, 1);
        store64(&PN + 16, 1);
        store64(&PN + 24, 1);
        store64(&FMT, 1);
        store64(&FMT + 8, 1);
        store64(&FMT + 16, 1);
        store64(&FMT + 24, 1);
        store64(&FOC, 0);
        store64(&FOC + 8, 0);
        store64(&FOC + 16, 0);
        store64(&FOC + 24, 0);
        store64(&ZOOM, 0);
        store64(&ZOOM + 8, 0);
        store64(&ZOOM + 16, 0);
        store64(&ZOOM + 24, 0);
    }
    # 内存已就绪（无论 state 存在与否），打上 LOADED 标记：
    # 否则 serve() 每接一个新连接都会执行 "LOADED==0 → 重置 WN/PN/FOC"，
    # 表现就是 new-window/split 之后再跑一条命令，窗口/分屏全被打回 1。
    store64(&LOADED, 1);
    let wk: i64 = 0;
    while wk < load64(&WN) {
        let pk: i64 = 0;
        while pk < load64(&PN + wk * 8) {
            spawn_pane(wk * 4 + pk, has);
            pk = pk + 1;
        }
        wk = wk + 1;
    }
    if load64(&ROWS) < 2 { store64(&ROWS, 24); }
    if load64(&COLS) < 2 { store64(&COLS, 80); }
    set_split_size();
    reg_add(name);
    state_save();
    let pid: i64 = 0;
    if load64(&FG) == 0 { pid = syscall(SN_FORK, 0, 0, 0, 0, 0, 0); }
    if pid > 0 {
        if load64(&QUIET) == 0 {
            print("会话 ");
            print(name);
            print(" 已启动\n");
        }
        return 0;
    }
    if load64(&FG) == 0 {
        syscall(SN_SETSID, 0, 0, 0, 0, 0, 0);
        cclose(1);
        cclose(2);
    }
    write_pid_file(name, syscall(SN_GETPID, 0, 0, 0, 0, 0, 0));
    state_save();
    if load64(&FG) == 1 {
        print("mux: server 前台运行（Ctrl-c 结束）：");
        print(name);
        print("\n");
    }
    session_loop(fd);
    return 0;
}

fn cmd_serve(name: i64) -> i64 {
    store64(&FG, 1);
    ignore_hup();
    return cmd_new(name);
}

fn lstrace(m: i64) -> i64 {
    let c: [4] byte = 0;
    store8(&c, m);
    store8(&c + 1, 10);
    print(&c);
    return 0;
}

fn probe_session(name: i64) -> i64 {
    let sp: [128] byte = 0;
    mux_path(name, &sp);
    let fd: i64 = unix_socket();
    if fd < 0 { return 0; }
    let r: i64 = un_connect(fd, &sp);
    cclose(fd);
    if r == 0 { return 2; }
    let st: [128] byte = 0;
    state_path(name, &st);
    let f2: i64 = syscall(SN_OPEN, &st, 0, 0, 0, 0, 0);
    if f2 >= 0 { cclose(f2); return 1; }
    return 0;
}

# 会话列表的权威来源改成 pid 文件，而不是 /tmp/mux.sessions 这份缓存。
# 真机现象是两种极端：要么残留幽灵行，要么超时杀进程后整张表批量消失 ——
# 因为它是"整份重写"，写坏一次就丢一片。现在每次 list 都扫 /tmp/mux-*.pid，
# 逐个校验 /proc/<pid> 是否还在，缓存文件只作为补充。
var SCN: [4096] byte = 0;
var SCC: i64 = 0;

fn pid_alive(pid: i64) -> i64 {
    if pid <= 0 { return 0; }
    let p: [64] byte = 0;
    strcpy(&p, "/proc/");
    cat_num(&p, pid);
    let fd: i64 = syscall(SN_OPEN, &p, 0, 0, 0, 0, 0);
    if fd >= 0 {
        cclose(fd);
        return 1;
    }
    return 0;
}

fn scan_pids() -> i64 {
    SCC = 0;
    if dir_open("/tmp") < 0 { return 0; }
    let nn: [128] byte = 0;
    while dir_next(&nn, 0) == 1 {
        let ok: i64 = 1;
        let l: i64 = strlen(&nn);
        if l < 9 { ok = 0; }
        if ok == 1 {
            if load8(&nn) != 109 || load8(&nn + 1) != 117 || load8(&nn + 2) != 120 || load8(&nn + 3) != 45 { ok = 0; }
        }
        if ok == 1 {
            if load8(&nn + l - 4) != 46 || load8(&nn + l - 3) != 112 || load8(&nn + l - 2) != 105 || load8(&nn + l - 1) != 100 { ok = 0; }
        }
        if ok == 1 {
            let nm: [64] byte = 0;
            let k: i64 = 4;
            let q: i64 = 0;
            while k < l - 4 && q < 63 {
                store8(&nm + q, load8(&nn + k));
                q = q + 1;
                k = k + 1;
            }
            store8(&nm + q, 0);
            if q > 0 && SCC < 64 {
                memcpy(&SCN + SCC * 64, &nm, q + 1);
                SCC = SCC + 1;
            }
        }
    }
    dir_close();
    return SCC;
}

fn cmd_ls() -> i64 {
    let cnt: i64 = scan_pids();
    print("会话：\n");
    if cnt <= 0 { print("  (无)\n"); return 0; }
    let k2: i64 = 0;
    while k2 < cnt {
        let nm5: i64 = &SCN + k2 * 64;
        let pid: i64 = read_pid_file(nm5);
        print("  ");
        print(nm5);
        if pid_alive(pid) == 1 {
            let st5: i64 = probe_session(nm5);
            if st5 == 2 { print("  (running)"); } else { print("  (detached)"); }
        } else {
            print("  (stale)");
            let sp5: [128] byte = 0;
            mux_path(nm5, &sp5);
            let pp5: [128] byte = 0;
            pid_path(nm5, &pp5);
            syscall(SN_UNLINK, &sp5, 0, 0, 0, 0, 0);
            syscall(SN_UNLINK, &pp5, 0, 0, 0, 0, 0);
        }
        print_nl();
        k2 = k2 + 1;
    }
    return 0;
}

fn cmd_kill(name: i64) -> i64 {
    let sp: [128] byte = 0;
    mux_path(name, &sp);
    let pp: [128] byte = 0;
    pid_path(name, &pp);
    reg_del(name);
    let pid: i64 = read_pid_file(name);
    if pid > 0 { syscall(SN_KILL, pid, 15, 0, 0, 0, 0); }
    syscall(SN_UNLINK, &sp, 0, 0, 0, 0, 0);
    syscall(SN_UNLINK, &pp, 0, 0, 0, 0, 0);
    if cmd_keep == 0 {
        let st: [128] byte = 0;
        state_path(name, &st);
        syscall(SN_UNLINK, &st, 0, 0, 0, 0, 0);
    }
    print("已结束会话 ");
    print(name);
    print("\n");
    return 0;
}

fn cmd_run(cmd: i64) -> i64 {
    spawn_pane(0, 0);
    sleep_ms(250);
    set_nonblock(0);
    let pfd: i64 = load64(&PM);
    let ppid: i64 = load64(&PP);
    if cmd != 0 {
        cwrite(pfd, cmd, slen(cmd));
        let nl0: [1] byte = 0;
        store8(&nl0, 10);
        cwrite(pfd, &nl0, 1);
        let ex: [8] byte = 0;
        strcpy(&ex, "exit\n");
        cwrite(pfd, &ex, 5);
    }
    let alive: i64 = 1;
    while alive == 1 {
        let n: i64 = cread(pfd, &GB, 4096);
        if n > 0 { cwrite(1, &GB, n); }
        let k: i64 = cread(0, &GB2, 256);
        if k > 0 { cwrite(pfd, &GB2, k); }
        if cmd == 0 && k == 0 { alive = 0; }
        if cmd != 0 && ppid > 0 {
            let st: [8] i64 = 0;
            let r: i64 = syscall(SN_WAIT4, ppid, &st, 1, 0, 0, 0);
            if r > 0 {
                sleep_ms(60);
                let n2: i64 = cread(pfd, &GB, 4096);
                if n2 > 0 { cwrite(1, &GB, n2); }
                alive = 0;
            }
        }
        sleep_ms(2);
    }
    return 0;
}

# ---------- 无头 capture / send（跨进程可用）----------
let CAPB: [2048] byte = 0;

fn htxt(p: i64, abs: i64, w: i64) -> i64 {
    let slot: i64 = abs % 200;
    let cols: i64 = load64(&GCOLS + p * 8);
    let c: i64 = 0;
    let q: i64 = 0;
    while c < w && q < 2000 {
        let cw: i64 = 1;
        let b0: i64 = 32;
        let b1: i64 = 0;
        let b2: i64 = 0;
        if c < cols {
            let off: i64 = p * 131072 + slot * 500 + c * 5;
            cw = load8(&HIST + off);
            b0 = load8(&HIST + off + 1);
            b1 = load8(&HIST + off + 2);
            b2 = load8(&HIST + off + 3);
        }
        if cw == 0 {
            if b0 == 0 && q < 2000 { store8(&CAPB + q, 32); q = q + 1; }
            c = c + 1;
        } else {
            if b0 < 32 { b0 = 32; b1 = 0; b2 = 0; }
            store8(&CAPB + q, b0); q = q + 1;
            if b1 > 0 && q < 2000 { store8(&CAPB + q, b1); q = q + 1; }
            if b2 > 0 && q < 2000 { store8(&CAPB + q, b2); q = q + 1; }
            c = c + cw;
        }
    }
    while q > 0 && load8(&CAPB + q - 1) == 32 { q = q - 1; }
    store8(&CAPB + q, 10);
    store8(&CAPB + q + 1, 0);
    print(&CAPB);
    return 0;
}

fn gtxt(p: i64, r: i64, w: i64) -> i64 {
    let cols: i64 = load64(&GCOLS + p * 8);
    let c: i64 = 0;
    let q: i64 = 0;
    while c < w {
        let cw: i64 = 1;
        let b0: i64 = 32;
        let b1: i64 = 0;
        let b2: i64 = 0;
        if c < cols {
            cw = load8(&GRID + gcell(p, r, c));
            b0 = load8(&GRID + gcell(p, r, c) + 1);
            b1 = load8(&GRID + gcell(p, r, c) + 2);
            b2 = load8(&GRID + gcell(p, r, c) + 3);
        }
        if cw == 0 {
            if b0 == 0 && q < 2000 { store8(&CAPB + q, 32); q = q + 1; }
            c = c + 1;
        } else {
            if b0 < 32 { b0 = 32; b1 = 0; b2 = 0; cw = 1; }
            if q < 2000 { store8(&CAPB + q, b0); q = q + 1; }
            if b1 > 0 && q < 2000 { store8(&CAPB + q, b1); q = q + 1; }
            if b2 > 0 && q < 2000 { store8(&CAPB + q, b2); q = q + 1; }
            c = c + cw;
        }
    }
    let tr: i64 = 1;
    while tr == 1 && q > 0 {
        if load8(&CAPB + q - 1) == 32 { q = q - 1; } else { tr = 0; }
    }
    store8(&CAPB + q, 0);
    if q > 0 { print(&CAPB); }
    print("\n");
    return 0;
}

fn sayn(n: i64) -> i64 {
    let b: [32] byte = 0;
    cat_num(&b, n);
    print(&b);
    return 0;
}

fn copy_row(p: i64, r: i64, dst: i64, q0: i64) -> i64 {
    let cols: i64 = load64(&GCOLS + p * 8);
    let c: i64 = 0;
    let q: i64 = q0;
    while c < cols && q < 8000 {
        let cw: i64 = load8(&GRID + gcell(p, r, c));
        if cw == 0 {
            store8(dst + q, 32);
            q = q + 1;
            c = c + 1;
        } else {
            let b0: i64 = load8(&GRID + gcell(p, r, c) + 1);
            let b1: i64 = load8(&GRID + gcell(p, r, c) + 2);
            let b2: i64 = load8(&GRID + gcell(p, r, c) + 3);
            if b0 < 32 { b0 = 32; b1 = 0; b2 = 0; }
            store8(dst + q, b0);
            q = q + 1;
            if b1 > 0 { store8(dst + q, b1); q = q + 1; }
            if b2 > 0 { store8(dst + q, b2); q = q + 1; }
            c = c + cw;
        }
    }
    while q > q0 && load8(dst + q - 1) == 32 { q = q - 1; }
    store8(dst + q, 10);
    q = q + 1;
    return q;
}

fn cmd_capture(name: i64, only: i64, back: i64, wsel: i64) -> i64 {
    strcpy(&SESSNAME, name);
    let csp: [128] byte = 0;
    mux_path(name, &csp);
    let cfd: i64 = unix_socket();
    if cfd >= 0 {
        if un_connect(cfd, &csp) == 0 {
            let cb: [32] byte = 0;
            store8(&cb, RS);
            strcpy(&cb + 1, "SAVE\n");
            cwrite(cfd, &cb, slen(&cb));
            sleep_ms(350);
        }
        cclose(cfd);
    }
    if state_load() == 0 {
        print("mux: 没有会话 "); print(name); print("\n");
        return 1;
    }
    if wsel >= 0 && wsel < load64(&WN) { store64(&W, wsel); }
    let ww: i64 = load64(&W);
    let p0: i64 = ww * 4;
    let pn: i64 = load64(&PN + ww * 8);
    let p: i64 = 0;
    while p < pn {
        if only < 0 || only == p {
            if pn > 1 { print("--- pane "); sayn(p + 1); print(" ---\n"); }
            let cols0: i64 = load64(&GCOLS + (p0 + p) * 8);
            let hh: i64 = load64(&HC + (p0 + p) * 8);
            let nb: i64 = back;
            if nb > hh { nb = hh; }
            let ab: i64 = hh - nb;
            while ab < hh {
                htxt(p0 + p, ab, cols0);
                ab = ab + 1;
            }
            let r: i64 = 0;
            let gr: i64 = load64(&GROWS + (p0 + p) * 8);
            while r < gr {
                gtxt(p0 + p, r, cols0);
                r = r + 1;
            }
        }
        p = p + 1;
    }
    return 0;
}

var CTL_TMP: i64 = 0;
var TGT: [64] byte = 0;
var TW: i64 = -1;
var TP: i64 = -1;

# "-t sess:W" / "-t sess:W.P" / "-t sess" → TGT 会话名、TW 窗口、TP pane
fn parse_target(t: i64) -> i64 {
    let i: i64 = 0;
    let q: i64 = 0;
    TW = 0 - 1;
    TP = 0 - 1;
    while load8(t + i) != 0 {
        let c: i64 = load8(t + i);
        if c == 58 {
            let v: i64 = 0;
            i = i + 1;
            while load8(t + i) >= 48 && load8(t + i) <= 57 {
                v = v * 10 + load8(t + i) - 48;
                i = i + 1;
            }
            TW = v;
            if load8(t + i) == 46 {
                let p: i64 = 0;
                i = i + 1;
                while load8(t + i) >= 48 && load8(t + i) <= 57 {
                    p = p * 10 + load8(t + i) - 48;
                    i = i + 1;
                }
                TP = p;
            }
        } else {
            if q < 60 { store8(&TGT + q, c); q = q + 1; }
            i = i + 1;
        }
    }
    store8(&TGT + q, 0);
    return 0;
}

fn ctl_open(name: i64) -> i64 {
    # 只连常驻 server，绝不另起临时 server：
    # 两个 server 各持一份内存 → 周期 SAVE 互相覆盖（就是"split 后 panes 又变回 1"的原因）。
    CTL_TMP = 0;
    let sp: [128] byte = 0;
    mux_path(name, &sp);
    let fd: i64 = unix_socket();
    if fd < 0 { return 0 - 1; }
    if un_connect(fd, &sp) < 0 {
        print("mux: 会话 ");
        print(name);
        print(" 的 server 不在（先 mux new-session -d -s ");
        print(name);
        print(" 或 mux serve ");
        print(name);
        print("）\n");
        cclose(fd);
        return 0 - 1;
    }
    return fd;
}

fn ctl_close(fd: i64) -> i64 {
    # 命令已进 server 内存；催一次落盘（state 3MB，给足时间），不 QUIT（server 是常驻的）
    send_cmd(fd, "SAVE\n");
    sleep_ms(900);
    cclose(fd);
    return 0;
}

fn ctl_line(fd: i64, req: i64, arg: i64) -> i64 {
    let b: [64] byte = 0;
    store8(&b, RS);
    strcpy(&b + 1, req);
    if arg >= 0 { strcat(&b, " "); cat_num(&b, arg); }
    strcat(&b, "\n");
    cwrite(fd, &b, slen(&b));
    return 0;
}

fn ctl(name: i64, req: i64, arg: i64) -> i64 {
    let fd: i64 = ctl_open(name);
    if fd < 0 { return 1; }
    ctl_line(fd, req, arg);
    sleep_ms(400);
    send_cmd(fd, "SAVE\n");
    sleep_ms(250);
    return ctl_close(fd);
}

fn ctl_swap(name: i64, w: i64, a: i64, b: i64) -> i64 {
    let fd: i64 = ctl_open(name);
    if fd < 0 { return 1; }
    ctl_line(fd, "SELW", w);
    sleep_ms(250);
    let bs: [64] byte = 0;
    store8(&bs, RS);
    strcpy(&bs + 1, "SWAPP ");
    cat_num(&bs, a);
    strcat(&bs, " ");
    cat_num(&bs, b);
    strcat(&bs, "\n");
    cwrite(fd, &bs, slen(&bs));
    sleep_ms(400);
    send_cmd(fd, "SAVE\n");
    sleep_ms(250);
    return ctl_close(fd);
}

fn ctl2(name: i64, r1: i64, a1: i64, r2: i64, a2: i64) -> i64 {
    let fd: i64 = ctl_open(name);
    if fd < 0 { return 1; }
    ctl_line(fd, r1, a1);
    sleep_ms(250);
    ctl_line(fd, r2, a2);
    sleep_ms(400);
    send_cmd(fd, "SAVE\n");
    sleep_ms(250);
    return ctl_close(fd);
}

fn headless_start(name: i64) -> i64 {
    let sp: [128] byte = 0;
    mux_path(name, &sp);
    let fd: i64 = unix_socket();
    if fd >= 0 {
        let r: i64 = un_connect(fd, &sp);
        cclose(fd);
        if r == 0 { return 0; }
    }
    let st: [128] byte = 0;
    state_path(name, &st);
    let sf: i64 = syscall(SN_OPEN, &st, 0, 0, 0, 0, 0);
    if sf < 0 { return 0 - 1; }
    cclose(sf);
    store64(&QUIET, 1);
    cmd_new(name);
    sleep_ms(400);
    return 1;
}

fn send_cmd(c: i64, t: i64) -> i64 {
    let b: [64] byte = 0;
    store8(&b, RS);
    strcpy(&b + 1, t);
    cwrite(c, &b, slen(&b));
    return 0;
}

fn flush_state(name: i64) -> i64 {
    let sp: [128] byte = 0;
    mux_path(name, &sp);
    let fd: i64 = unix_socket();
    if fd < 0 { return 1; }
    if un_connect(fd, &sp) < 0 { return 1; }
    send_cmd(fd, "SAVE\n");
    sleep_ms(450);
    cclose(fd);
    return 0;
}

fn send_keys(name: i64, text: i64, wsel: i64, psel: i64) -> i64 {
    let st0: i64 = headless_start(name);
    if st0 < 0 {
        print("mux: 没有会话 ");
        print(name);
        print("（先 mux new-session -d -s ");
        print(name);
        print(" 或 mux run）\n");
        return 1;
    }
    let sp: [128] byte = 0;
    mux_path(name, &sp);
    let fd: i64 = unix_socket();
    if fd < 0 { return 1; }
    if un_connect(fd, &sp) < 0 { print("mux: 连接失败\n"); return 1; }
    if st0 == 1 { sleep_ms(900); }
    if wsel >= 0 { ctl_line(fd, "SELW", wsel); sleep_ms(200); }
    if psel >= 0 { ctl_line(fd, "SELP", psel); sleep_ms(200); }
    let i: i64 = 0;
    while load8(text + i) != 0 {
        let b: [64] byte = 0;
        store8(&b, RS);
        strcpy(&b + 1, "K ");
        cat_num(&b, load8(text + i));
        strcat(&b, "\n");
        cwrite(fd, &b, slen(&b));
        i = i + 1;
        sleep_ms(3);
    }
    sleep_ms(900);
    send_cmd(fd, "SAVE\n");
    sleep_ms(400);
    if st0 == 1 {
        send_cmd(fd, "QUIT\n");
        sleep_ms(400);
    }
    cclose(fd);
    return 0;
}

fn pid_alive2(pid: i64) -> i64 {
    let pb2: [32] byte = 0;
    strcpy(&pb2, "/proc/");
    cat_num(&pb2, pid);
    let fd2: i64 = syscall(SN_OPEN, &pb2, 0, 0, 0, 0, 0);
    if fd2 >= 0 { cclose(fd2); return 1; }
    return 0;
}

fn file_exists(p: i64) -> i64 {
    let fd: i64 = syscall(SN_OPEN, p, 0, 0, 0, 0, 0);
    if fd >= 0 { cclose(fd); return 1; }
    return 0;
}

fn cmd_rename(oldn: i64, newn: i64) -> i64 {
    let np: [128] byte = 0;
    state_path(newn, &np);
    if file_exists(&np) == 1 {
        print("mux: 目标会话已存在 "); print(newn); print("\n"); return 1;
    }
    let op: [128] byte = 0;
    state_path(oldn, &op);
    if file_exists(&op) == 0 {
        print("mux: 没有会话 "); print(oldn); print("\n"); return 1;
    }
    # 有 server 在跑就先让它落盘并退出，避免它继续写旧名字的 state
    let sp2: [128] byte = 0;
    mux_path(oldn, &sp2);
    let sf: i64 = unix_socket();
    if sf >= 0 {
        if un_connect(sf, &sp2) == 0 {
            send_cmd(sf, "SAVE\n"); sleep_ms(500);
            send_cmd(sf, "QUIT\n"); sleep_ms(1000);
        }
        cclose(sf);
    }
    # server 还没退（还占着 sock/pid）就别改名，避免两套文件互相踩
    let pp2: [128] byte = 0;
    pid_path(oldn, &pp2);
    let pv: i64 = 0 - 1;
    let pf: i64 = syscall(SN_OPEN, &pp2, 0, 0, 0, 0, 0);
    if pf >= 0 {
        let pbuf: [32] byte = 0;
        let pn2: i64 = rd_full(pf, &pbuf, 24);
        cclose(pf);
        if pn2 > 0 { pv = atoi(&pbuf); }
    }
    if pv > 0 {
        if pid_alive2(pv) == 1 {
            print("mux: 会话 "); print(oldn); print(" 的 server 还活着（pid=");
            print_i64(pv); print("），先 mux kill-session -t "); print(oldn); print(" 再改名\n");
            return 1;
        }
    }
    # 三个文件逐个改（不存在的跳过）
    let a1: [128] byte = 0; state_path(oldn, &a1);
    let b1: [128] byte = 0; state_path(newn, &b1);
    if file_exists(&a1) == 1 { syscall(82, &a1, &b1, 0, 0, 0, 0); }
    let a2: [128] byte = 0; pid_path(oldn, &a2);
    let b2: [128] byte = 0; pid_path(newn, &b2);
    if file_exists(&a2) == 1 { syscall(82, &a2, &b2, 0, 0, 0, 0); }
    let a3: [128] byte = 0; mux_path(oldn, &a3);
    let b3: [128] byte = 0; mux_path(newn, &b3);
    if file_exists(&a3) == 1 { syscall(82, &a3, &b3, 0, 0, 0, 0); }
    # 清掉旧名字残留的 sock（server 异常退出/改名竞态时可能留下；不影响新名）
    let olds: [128] byte = 0;
    mux_path(oldn, &olds);
    if file_exists(&olds) == 1 { syscall(SN_UNLINK, &olds, 0, 0, 0, 0, 0); }
    # 注册表：先删旧名，再按新 state 重新登记
    reg_del(oldn);
    strcpy(&SESSNAME, newn);
    if state_load() == 1 { reg_add(newn); }
    print("mux: 会话 "); print(oldn); print(" → "); print(newn); print("\n");
    return 0;
}

fn cmd_sh(name: i64, text: i64) -> i64 {
    let nb: [512] byte = 0;
    let i: i64 = 0;
    while load8(text + i) != 0 && i < 400 {
        store8(&nb + i, load8(text + i));
        i = i + 1;
    }
    store8(&nb + i, 13);
    store8(&nb + i + 1, 0);
    send_keys(name, &nb, 0 - 1, 0 - 1);
    sleep_ms(600);
    return cmd_capture(name, -1, 0, 0 - 1);
}

fn key_code(s: i64) -> i64 {
    if streq(s, "Enter") == 1 { return 13; }
    if streq(s, "C-m") == 1 { return 13; }
    if streq(s, "Return") == 1 { return 13; }
    if streq(s, "C-c") == 1 { return 3; }
    if streq(s, "C-d") == 1 { return 4; }
    if streq(s, "Escape") == 1 { return 27; }
    if streq(s, "Esc") == 1 { return 27; }
    if streq(s, "Space") == 1 { return 32; }
    if streq(s, "Tab") == 1 { return 9; }
    if streq(s, "BSpace") == 1 { return 127; }
    return 0;
}

fn cmd_sendkeys(name: i64, keys: i64, lit: i64) -> i64 {
    let nb: [512] byte = 0;
    let q: i64 = 0;
    let i: i64 = 0;
    while load8(keys + i) != 0 && q < 400 {
        let ch: i64 = load8(keys + i);
        if ch == 0 { i = i + 1; } else {
            store8(&nb + q, ch);
            q = q + 1;
            i = i + 1;
        }
    }
    return send_keys(name, &nb, 0 - 1, 0 - 1);
}

fn cmd_exists(name: i64) -> i64 {
    let sp: [128] byte = 0;
    mux_path(name, &sp);
    let fd: i64 = unix_socket();
    if fd >= 0 {
        let r: i64 = un_connect(fd, &sp);
        cclose(fd);
        if r == 0 { return 0; }
    }
    let st: [128] byte = 0;
    state_path(name, &st);
    let f: i64 = syscall(SN_OPEN, &st, 0, 0, 0, 0, 0);
    if f >= 0 { cclose(f); return 0; }
    return 1;
}

fn usage() -> i64 {
    print("用法：mux new <名> | attach <名> | ls | kill <名> | run | capture <名> [-p N] | send <名> <字串> | sh <名> <命令>\n");
    print("窗口/面板：new-window -t s: | select-window -t s:N | kill-window -t s:N | select-pane -t s:N.P\n");
    print("tmux 兼容：new-session -d -s <名> | send-keys -t <名> <key..> | capture-pane -p -t <名> | list-sessions | has-session -t <名> | kill-session -t <名>\n");
    return 1;
}

fn ignore_sigpipe() -> i64 {
    let act: [32] byte = 0;
    store64(&act, 1);
    store64(&act + 8, 0);
    store64(&act + 16, 0);
    store64(&act + 24, 0);
    return syscall(13, 13, &act, 0, 8, 0, 0);
}

fn main() -> i64 {
    ignore_sigpipe();
    if argc() < 2 { return usage(); }
    if streq(argv(1), "new") == 1 {
        # `new -d -s t1` 以前直接把 argv(2) 当会话名 —— 于是 -d/-s 本身被建成会话，
        # ls 里出现名为 "-s"/"-d" 的幽灵，真机会话名反而没建出来
        let nm3: [64] byte = 0;
        store8(&nm3, 0);
        let det3: i64 = 0;
        let i3: i64 = 2;
        while i3 < argc() {
            let a3: i64 = argv(i3);
            if (streq(a3, "-s") == 1 || streq(a3, "-n") == 1 || streq(a3, "--name") == 1) && i3 + 1 < argc() {
                i3 = i3 + 1;
                strcpy(&nm3, argv(i3));
            } else if streq(a3, "-d") == 1 {
                det3 = 1;
            } else if load8(&nm3) == 0 && load8(a3) != 45 {
                strcpy(&nm3, a3);
            }
            i3 = i3 + 1;
        }
        if load8(&nm3) == 0 { strcpy(&nm3, "0"); }
        return cmd_new(&nm3);
    }
    if streq(argv(1), "attach") == 1 {
        let ifs: i64 = 0;
        let nmx: [64] byte = 0;
        store8(&nmx, 0);
        let i9: i64 = 2;
        while i9 < argc() {
            if streq(argv(i9), "-r") == 1 { ifs = 1; }
            else if load8(&nmx) == 0 { strcpy(&nmx, argv(i9)); }
            i9 = i9 + 1;
        }
        if load8(&nmx) == 0 { return usage(); }
        return cmd_attach(&nmx, ifs);
    }
    if streq(argv(1), "ls") == 1 { return cmd_ls(); }
    if streq(argv(1), "kill") == 1 {
        let nm4: [64] byte = 0;
        store8(&nm4, 0);
        let i4: i64 = 2;
        while i4 < argc() {
            let a4: i64 = argv(i4);
            if (streq(a4, "-t") == 1 || streq(a4, "-s") == 1) && i4 + 1 < argc() {
                i4 = i4 + 1;
                strcpy(&nm4, argv(i4));
            } else if load8(&nm4) == 0 && load8(a4) != 45 {
                strcpy(&nm4, a4);
            }
            i4 = i4 + 1;
        }
        if load8(&nm4) == 0 { return usage(); }
        return cmd_kill(&nm4);
    }
    if streq(argv(1), "run") == 1 {
        let cm: i64 = 0;
        let i7: i64 = 2;
        while i7 < argc() {
            if streq(argv(i7), "-c") == 1 && i7 + 1 < argc() { i7 = i7 + 1; cm = argv(i7); }
            else if cm == 0 { cm = argv(i7); }
            i7 = i7 + 1;
        }
        return cmd_run(cm);
    }
    if streq(argv(1), "bind") == 1 {
        if argc() < 5 { return usage(); }
        return cmd_bind(argv(2), atoi(argv(3)), argv(4));
    }
    if streq(argv(1), "plug") == 1 {
        if argc() < 4 { return usage(); }
        return cmd_plug(argv(2), argv(3));
    }
    if streq(argv(1), "serve") == 1 {
        # serve 是真前台 server（会一直占住终端）。以前 `mux serve -s` 会把 "-s"
        # 当会话名直接起前台 server，terminal_exec 就卡到超时
        if argc() < 3 { return usage(); }
        if load8(argv(2)) == 45 {
            print("serve 不接受以 - 开头的参数：它启动的是前台常驻 server，不带选项。\n");
            print("后台服务请用：mux new -d -s <名>\n");
            return 1;
        }
        return cmd_serve(argv(2));
    }
    if streq(argv(1), "start-server") == 1 {
        let nms: [64] byte = 0;
        strcpy(&nms, "0");
        let i8: i64 = 2;
        while i8 < argc() {
            if streq(argv(i8), "-s") == 1 { i8 = i8 + 1; strcpy(&nms, argv(i8)); }
            i8 = i8 + 1;
        }
        return cmd_serve(&nms);
    }
    if streq(argv(1), "capture") == 1 {
        if argc() < 3 { return usage(); }
        let cback: i64 = 0;
        let cpan: i64 = 0 - 1;
        let ci: i64 = 3;
        while ci < argc() {
            if streq(argv(ci), "-p") == 1 && ci + 1 < argc() { cback = atoi(argv(ci + 1)); ci = ci + 2; }
            else if streq(argv(ci), "-P") == 1 && ci + 1 < argc() { cpan = atoi(argv(ci + 1)) - 1; ci = ci + 2; }
            else { ci = ci + 1; }
        }
        return cmd_capture(argv(2), cpan, cback, 0 - 1);
    }
    if streq(argv(1), "send") == 1 {
        if argc() < 4 { return usage(); }
        return send_keys(argv(2), argv(3), 0 - 1, 0 - 1);
    }
    if streq(argv(1), "sh") == 1 {
        if argc() < 4 { return usage(); }
        return cmd_sh(argv(2), argv(3));
    }
    if streq(argv(1), "new-session") == 1 {
        let nm: [64] byte = 0;
        strcpy(&nm, "0");
        let det: i64 = 0;
        let i2: i64 = 2;
        while i2 < argc() {
            if streq(argv(i2), "-s") == 1 { i2 = i2 + 1; strcpy(&nm, argv(i2)); }
            else if streq(argv(i2), "-d") == 1 { det = 1; }
            i2 = i2 + 1;
        }
        if det == 1 { return cmd_new(&nm); }
        return cmd_attach(&nm, 0);
    }
    if streq(argv(1), "send-keys") == 1 {
        let nm2: [64] byte = 0;
        strcpy(&nm2, "0");
        let kb: [512] byte = 0;
        let kq: i64 = 0;
        let lit2: i64 = 0;
        let j2: i64 = 2;
        while j2 < argc() {
            let a: i64 = argv(j2);
            if streq(a, "-t") == 1 && j2 + 1 < argc() {
                j2 = j2 + 1;
                parse_target(argv(j2));
                if load8(&TGT) != 0 { strcpy(&nm2, &TGT); }
            }
            else if streq(a, "-l") == 1 { lit2 = 1; }
            else {
                let kc: i64 = key_code(a);
                if lit2 == 1 || kc == 0 {
                    let t2: i64 = 0;
                    while load8(a + t2) != 0 && kq < 400 {
                        store8(&kb + kq, load8(a + t2)); kq = kq + 1; t2 = t2 + 1;
                    }
                } else if kq < 400 {
                    store8(&kb + kq, kc); kq = kq + 1;
                }
            }
            j2 = j2 + 1;
        }
        store8(&kb + kq, 0);
        return send_keys(&nm2, &kb, TW, TP);
    }
    if streq(argv(1), "capture-pane") == 1 {
        let nm3: [64] byte = 0;
        strcpy(&nm3, "0");
        let j3: i64 = 2;
        while j3 < argc() {
            if streq(argv(j3), "-t") == 1 && j3 + 1 < argc() {
                j3 = j3 + 1;
                parse_target(argv(j3));
                if load8(&TGT) != 0 { strcpy(&nm3, &TGT); }
            }
            j3 = j3 + 1;
        }
        return cmd_capture(&nm3, TP, 0, TW);
    }
    if streq(argv(1), "list-sessions") == 1 { return cmd_ls(); }
    if streq(argv(1), "has-session") == 1 {
        let nm4: [64] byte = 0;
        strcpy(&nm4, "0");
        let j4: i64 = 2;
        while j4 < argc() {
            if streq(argv(j4), "-t") == 1 { j4 = j4 + 1; strcpy(&nm4, argv(j4)); }
            j4 = j4 + 1;
        }
        return cmd_exists(&nm4);
    }
    if streq(argv(1), "rename-session") == 1 || streq(argv(1), "rename") == 1 {
        let nmr: [64] byte = 0;
        strcpy(&nmr, "0");
        let newr: [64] byte = 0;
        let jr: i64 = 2;
        while jr < argc() {
            if streq(argv(jr), "-t") == 1 && jr + 1 < argc() {
                jr = jr + 1;
                parse_target(argv(jr));
                if load8(&TGT) != 0 { strcpy(&nmr, &TGT); } else { strcpy(&nmr, argv(jr)); }
            } else {
                strcpy(&newr, argv(jr));
            }
            jr = jr + 1;
        }
        if load8(&newr) == 0 { return usage(); }
        return cmd_rename(&nmr, &newr);
    }
    if streq(argv(1), "kill-session") == 1 {
        let nm5: [64] byte = 0;
        strcpy(&nm5, "0");
        let j5: i64 = 2;
        while j5 < argc() {
            if streq(argv(j5), "-t") == 1 { j5 = j5 + 1; strcpy(&nm5, argv(j5)); }
            else if streq(argv(j5), "--keep") == 1 { cmd_keep = 1; }
            j5 = j5 + 1;
        }
        return cmd_kill(&nm5);
    }
    if streq(argv(1), "split-window") == 1 {
        let nmsp: [64] byte = 0;
        strcpy(&nmsp, "0");
        let hv: i64 = 0;
        let jsp: i64 = 2;
        while jsp < argc() {
            if streq(argv(jsp), "-t") == 1 && jsp + 1 < argc() {
                jsp = jsp + 1;
                parse_target(argv(jsp));
                if load8(&TGT) != 0 { strcpy(&nmsp, &TGT); }
            } else if streq(argv(jsp), "-h") == 1 { hv = 1; }
            else if streq(argv(jsp), "-v") == 1 { hv = 0; }
            jsp = jsp + 1;
        }
        if TW >= 0 { return ctl2(&nmsp, "SELW", TW, "SPLIT", hv); }
        return ctl(&nmsp, "SPLIT", hv);
    }
    if streq(argv(1), "new-window") == 1 {
        let nmw: [64] byte = 0;
        strcpy(&nmw, "0");
        let jw: i64 = 2;
        while jw < argc() {
            if streq(argv(jw), "-t") == 1 && jw + 1 < argc() {
                jw = jw + 1;
                parse_target(argv(jw));
                if load8(&TGT) != 0 { strcpy(&nmw, &TGT); }
            }
            jw = jw + 1;
        }
        return ctl(&nmw, "WNEW", -1);
    }
    if streq(argv(1), "select-window") == 1 {
        let nms: [64] byte = 0;
        strcpy(&nms, "0");
        let js: i64 = 2;
        while js < argc() {
            if streq(argv(js), "-t") == 1 && js + 1 < argc() {
                js = js + 1;
                parse_target(argv(js));
                if load8(&TGT) != 0 { strcpy(&nms, &TGT); }
                if TW < 0 { TW = 0; }
            }
            js = js + 1;
        }
        if TW < 0 { return usage(); }
        return ctl(&nms, "SELW", TW);
    }
    if streq(argv(1), "kill-window") == 1 {
        let nmk: [64] byte = 0;
        strcpy(&nmk, "0");
        let jk: i64 = 2;
        while jk < argc() {
            if streq(argv(jk), "-t") == 1 && jk + 1 < argc() {
                jk = jk + 1;
                parse_target(argv(jk));
                if load8(&TGT) != 0 { strcpy(&nmk, &TGT); }
                if TW < 0 { TW = 0; }
            }
            jk = jk + 1;
        }
        if TW < 0 { return usage(); }
        return ctl(&nmk, "KILLW", TW);
    }
    if streq(argv(1), "select-pane") == 1 {
        let nmp: [64] byte = 0;
        strcpy(&nmp, "0");
        let jp: i64 = 2;
        while jp < argc() {
            if streq(argv(jp), "-t") == 1 && jp + 1 < argc() {
                jp = jp + 1;
                parse_target(argv(jp));
                if load8(&TGT) != 0 { strcpy(&nmp, &TGT); }
            }
            jp = jp + 1;
        }
        if TP < 0 { TP = 0; }
        if TW >= 0 { return ctl2(&nmp, "SELW", TW, "SELP", TP); }
        return ctl(&nmp, "SELP", TP);
    }
    if streq(argv(1), "swap-pane") == 1 {
        let nmsw: [64] byte = 0;
        strcpy(&nmsw, "0");
        let pas: i64 = 0 - 1;
        let pbs: i64 = 0 - 1;
        let jsw: i64 = 2;
        while jsw < argc() {
            if streq(argv(jsw), "-t") == 1 && jsw + 1 < argc() {
                jsw = jsw + 1;
                parse_target(argv(jsw));
                if load8(&TGT) != 0 { strcpy(&nmsw, &TGT); }
                if TW >= 0 { TW = TW; }
                pas = TP;
            } else if streq(argv(jsw), "-s") == 1 && jsw + 1 < argc() {
                jsw = jsw + 1;
                parse_target(argv(jsw));
                if load8(&TGT) != 0 { strcpy(&nmsw, &TGT); }
                pas = TP;
            } else if streq(argv(jsw), "-d") == 1 && jsw + 1 < argc() {
                jsw = jsw + 1;
                parse_target(argv(jsw));
                if load8(&TGT) != 0 { strcpy(&nmsw, &TGT); }
                pbs = TP;
            }
            jsw = jsw + 1;
        }
        if pas < 0 || pbs < 0 || pas == pbs { return usage(); }
        let wsw: i64 = 0;
        if TW >= 0 { wsw = TW; }
        return ctl_swap(&nmsw, wsw, pas, pbs);
    }
    if streq(argv(1), "rename-window") == 1 || streq(argv(1), "renamew") == 1 {
        let nmr2: [64] byte = 0;
        strcpy(&nmr2, "0");
        let nnr: [64] byte = 0;
        let jrw: i64 = 2;
        let winr: i64 = 0 - 1;
        while jrw < argc() {
            if streq(argv(jrw), "-t") == 1 && jrw + 1 < argc() {
                jrw = jrw + 1;
                parse_target(argv(jrw));
                if load8(&TGT) != 0 { strcpy(&nmr2, &TGT); }
                if TW >= 0 { winr = TW; }
            } else {
                if load8(&nnr) == 0 { strcpy(&nnr, argv(jrw)); }
            }
            jrw = jrw + 1;
        }
        if load8(&nnr) == 0 { print("mux: rename-window 需要新名字（rename-window -t tXX:W 新名）\n"); return 1; }
        let fdr: i64 = ctl_open(&nmr2);
        if fdr < 0 { return 1; }
        if winr >= 0 { ctl_line(fdr, "SELW", winr); sleep_ms(200); }
        let brw: [96] byte = 0;
        store8(&brw, RS);
        strcpy(&brw + 1, "WNM ");
        cat_num(&brw, winr);
        strcat(&brw, " ");
        strcat(&brw, &nnr);
        strcat(&brw, "\n");
        cwrite(fdr, &brw, slen(&brw));
        sleep_ms(300);
        send_cmd(fdr, "SAVE\n");
        sleep_ms(250);
        return ctl_close(fdr);
    }
    if streq(argv(1), "resize-window") == 1 || streq(argv(1), "resizew") == 1 {
        let nmw: [64] byte = 0;
        strcpy(&nmw, "0");
        let rzw: i64 = -1;
        let cxw: i64 = -1;
        let jw2: i64 = 2;
        while jw2 < argc() {
            if streq(argv(jw2), "-t") == 1 && jw2 + 1 < argc() {
                jw2 = jw2 + 1;
                parse_target(argv(jw2));
                if load8(&TGT) != 0 { strcpy(&nmw, &TGT); }
                if TW < 0 { TW = 0; }
            } else {
                if streq(argv(jw2), "-x") == 1 && jw2 + 1 < argc() {
                    jw2 = jw2 + 1;
                    cxw = atoi(argv(jw2));
                } else {
                    if streq(argv(jw2), "-y") == 1 && jw2 + 1 < argc() {
                        jw2 = jw2 + 1;
                        rzw = atoi(argv(jw2));
                    }
                }
            }
            jw2 = jw2 + 1;
        }
        if rzw < 2 || cxw < 2 { print("mux: resize-window 需要 -x 列 -y 行（最小值 2）\n"); return 1; }
        let fdw: i64 = ctl_open(&nmw);
        if fdw < 0 { return 1; }
        if TW >= 0 { ctl_line(fdw, "SELW", TW); sleep_ms(200); }
        let bw2: [64] byte = 0;
        store8(&bw2, RS);
        strcpy(&bw2 + 1, "SETSZ ");
        cat_num(&bw2, rzw);
        strcat(&bw2, " ");
        cat_num(&bw2, cxw);
        strcat(&bw2, "\n");
        cwrite(fdw, &bw2, slen(&bw2));
        sleep_ms(400);
        send_cmd(fdw, "SAVE\n");
        sleep_ms(250);
        return ctl_close(fdw);
    }
    if streq(argv(1), "select-layout") == 1 {
        let nml: [64] byte = 0;
        strcpy(&nml, "0");
        let fmtl: i64 = 0;
        let jl: i64 = 2;
        while jl < argc() {
            if streq(argv(jl), "-t") == 1 && jl + 1 < argc() {
                jl = jl + 1;
                parse_target(argv(jl));
                if load8(&TGT) != 0 { strcpy(&nml, &TGT); }
                if TW < 0 { TW = 0; }
            } else if streq(argv(jl), "even-horizontal") == 1 || streq(argv(jl), "evenh") == 1 {
                fmtl = 1;
            } else if streq(argv(jl), "even-vertical") == 1 || streq(argv(jl), "evenv") == 1 {
                fmtl = 0;
            } else if streq(argv(jl), "tiled") == 1 {
                fmtl = 0;
            } else if streq(argv(jl), "main-vertical") == 1 || streq(argv(jl), "mainv") == 1 {
                fmtl = 2;
            } else if streq(argv(jl), "main-horizontal") == 1 || streq(argv(jl), "mainh") == 1 {
                fmtl = 3;
            }
            jl = jl + 1;
        }
        if TW >= 0 { return ctl2(&nml, "SELW", TW, "SETFMT", fmtl); }
        return ctl(&nml, "SETFMT", fmtl);
    }
    if streq(argv(1), "list-windows") == 1 {
        let nm6: [64] byte = 0;
        strcpy(&nm6, "0");
        let j6: i64 = 2;
        while j6 < argc() {
            if streq(argv(j6), "-t") == 1 && j6 + 1 < argc() {
                j6 = j6 + 1;
                parse_target(argv(j6));
                if load8(&TGT) != 0 { strcpy(&nm6, &TGT); }
            }
            j6 = j6 + 1;
        }
        strcpy(&SESSNAME, &nm6);
        if state_load() == 0 { print("mux: 没有会话 ");
            print(&nm6); print("\n"); return 1; }
        let wx: i64 = 0;
        while wx < load64(&WN) {
            sayn(wx); print(": ");
            let nmx: i64 = &WNM + wx * 24;
            if load8(nmx) != 0 { print(nmx); print(" "); }
            sayn(load64(&PN + wx * 8)); print(" panes ");
            let fwx: i64 = wx * 4 + load64(&FOC + wx * 8);
            let gcw: i64 = load64(&GCOLS + fwx * 8);
            let grw: i64 = load64(&GROWS + fwx * 8);
            if gcw > 0 { sayn(gcw); print("x"); sayn(grw); } else { print("--"); }
            let fmw: i64 = load64(&FMT + wx * 8);
            if fmw == 1 { print(" 左右"); } else {
                if fmw == 2 { print(" 主竖"); } else {
                    if fmw == 3 { print(" 主横"); } else { print(" 上下"); }
                }
            }
            if wx == load64(&W) { print(" (active)"); }
            print("\n");
            wx = wx + 1;
        }
        return 0;
    }
    if streq(argv(1), "list-panes") == 1 {
        let nm7: [64] byte = 0;
        strcpy(&nm7, "0");
        let j7: i64 = 2;
        while j7 < argc() {
            if streq(argv(j7), "-t") == 1 && j7 + 1 < argc() {
                j7 = j7 + 1;
                parse_target(argv(j7));
                if load8(&TGT) != 0 { strcpy(&nm7, &TGT); }
            }
            j7 = j7 + 1;
        }
        strcpy(&SESSNAME, &nm7);
        if state_load() == 0 { print("mux: 没有会话 ");
            print(&nm7); print("\n"); return 1; }
        let ww7: i64 = load64(&W);
        if TW >= 0 { ww7 = TW; }
        if ww7 >= load64(&WN) { ww7 = load64(&W); }
        let pp7: i64 = 0;
        while pp7 < load64(&PN + ww7 * 8) {
            sayn(pp7); print(": ");
            sayn(load64(&GCOLS + (ww7 * 4 + pp7) * 8)); print("x");
            sayn(load64(&GROWS + (ww7 * 4 + pp7) * 8));
            if pp7 == load64(&FOC + ww7 * 8) { print(" (active)"); }
            print("\n");
            pp7 = pp7 + 1;
        }
        return 0;
    }
    return usage();
}
