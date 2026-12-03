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

fn spawn_pane(slot: i64) -> i64 {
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
        syscall(SN_EXECVE, "/bin/sh", &av, 0, 0, 0, 0);
        syscall(SN_EXIT, 1, 0, 0, 0, 0, 0);
    }
    store64(&PM + slot * 8, load64(&mp));
    store64(&PP + slot * 8, pid);
    store64(&PL + slot * 8, 0);
    set_nonblock(load64(&PM + slot * 8));
    return 0;
}

# ================= 屏幕模型 v4：行渲染 + 同屏分屏 =================
# 每个 pane 一条 128 行的行缓冲（每行 512 字节定长）
let LBUF: [1048576] byte = 0;
let NL: [8] i64 = 0;      # 已提交行数
let CUR: [8] i64 = 0;     # 当前行写入长度
let SPLIT: [8] i64 = 0;   # 0 单 pane / 1 竖分 / 2 横分
let FOC: [8] i64 = 0;
let ROWS: [8] i64 = 0;
let COLS: [8] i64 = 0;
let DIRTY: [8] i64 = 0;
let FR: [16384] byte = 0;
let FRL: [8] i64 = 0;
let IB: [512] byte = 0;
let IBN: [8] i64 = 0;

fn lbase(p: i64) -> i64 { return p * 65536; }
fn lrow(p: i64, r: i64) -> i64 { return lbase(p) + r * 512; }

fn row_clear(p: i64, r: i64) -> i64 {
    let b: i64 = lrow(p, r);
    let j: i64 = 0;
    while j < 512 {
        store8(&LBUF + b + j, 0);
        j = j + 1;
    }
    return 0;
}

fn scroll(p: i64) -> i64 {
    let r: i64 = 0;
    while r < 99 {
        let a: i64 = lrow(p, r);
        let b: i64 = lrow(p, r + 1);
        let j: i64 = 0;
        while j < 512 {
            store8(&LBUF + a + j, load8(&LBUF + b + j));
            j = j + 1;
        }
        r = r + 1;
    }
    row_clear(p, 99);
    return 0;
}

fn mo_putc(p: i64, ch: i64) -> i64 {
    let ln: i64 = load64(&NL + p * 8);
    if ln > 99 {
        scroll(p);
        ln = 99;
        store64(&NL + p * 8, ln);
    }
    let cu: i64 = load64(&CUR + p * 8);
    if cu < 508 {
        store8(&LBUF + lrow(p, ln) + cu, ch);
        store64(&CUR + p * 8, cu + 1);
    }
    return 0;
}

fn push_line(p: i64) -> i64 {
    let ln: i64 = load64(&NL + p * 8);
    let nn: i64 = ln + 1;
    if nn > 99 {
        scroll(p);
        nn = 99;
    }
    store64(&NL + p * 8, nn);
    row_clear(p, nn);
    store64(&CUR + p * 8, 0);
    return 0;
}

fn skip_esc(src: i64, i: i64, n: i64) -> i64 {
    let j: i64 = i + 1;
    if j >= n { return j; }
    let d: i64 = load8(src + j);
    if d != 91 { return j + 1; }
    j = j + 1;
    let done: i64 = 0;
    while j < n {
        if done == 0 {
            let e: i64 = load8(src + j);
            j = j + 1;
            if e >= 64 {
                if e <= 126 { done = 1; }
            }
        } else {
            j = n;
        }
    }
    return j;
}

fn feed(p: i64, src: i64, n: i64) -> i64 {
    let i: i64 = 0;
    while i < n {
        let c: i64 = load8(src + i);
        if c == 27 {
            i = skip_esc(src, i, n);
        } else if c == 10 {
            push_line(p);
            i = i + 1;
        } else if c == 13 {
            store64(&CUR + p * 8, 0);
            i = i + 1;
        } else if c == 8 {
            let cu: i64 = load64(&CUR + p * 8);
            if cu > 0 { store64(&CUR + p * 8, cu - 1); }
            i = i + 1;
        } else if c == 9 {
            let cu2: i64 = load64(&CUR + p * 8);
            let sp: i64 = 8 - (cu2 % 8);
            let t: i64 = 0;
            while t < sp { mo_putc(p, 32); t = t + 1; }
            i = i + 1;
        } else {
            mo_putc(p, c);
            i = i + 1;
        }
    }
    return 0;
}

# ---------- 帧组装 ----------
fn fw(src: i64, n: i64) -> i64 {
    let l: i64 = load64(&FRL);
    if l + n < 16300 {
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

fn rowlen(p: i64, r: i64) -> i64 {
    let b: i64 = lrow(p, r);
    let res: i64 = 512;
    let j: i64 = 0;
    while j < 512 {
        if load8(&LBUF + b + j) == 0 {
            if res == 512 { res = j; }
        }
        j = j + 1;
    }
    return res;
}

fn fwrow(p: i64, r: i64, w: i64) -> i64 {
    let l: i64 = rowlen(p, r);
    let n: i64 = l;
    if n > w { n = w; }
    if n > 0 { fw(&LBUF + lrow(p, r), n); }
    return 0;
}

fn render(c: i64) -> i64 {
    store64(&FRL, 0);
    let rows: i64 = load64(&ROWS);
    let cols: i64 = load64(&COLS);
    if rows < 6 { rows = 24; }
    if cols < 20 { cols = 80; }
    let sp: i64 = load64(&SPLIT);
    let fr: i64 = 0;
    while fr < rows - 1 {
        fws("\x1b["); fwn(fr + 1); fws(";1H\x1b[0m");
        if sp == 0 {
            let n0: i64 = load64(&NL) + 1;
            let st: i64 = n0 - (rows - 1) + fr;
            if st >= 0 { fwrow(0, st, cols); }
        } else if sp == 1 {
            let w1: i64 = cols / 2 - 1;
            let w2: i64 = cols - 1 - w1;
            let n0: i64 = load64(&NL) + 1;
            let st: i64 = n0 - (rows - 1) + fr;
            if st >= 0 { fwrow(0, st, w1); }
            fws("|");
            let n1: i64 = load64(&NL + 8) + 1;
            if st >= 0 { fwrow(1, st, w2); }
        } else {
            let l1: i64 = (rows - 1) / 2;
            let l2: i64 = rows - 1 - l1;
            if fr < l1 {
                let n0: i64 = load64(&NL) + 1;
                let st: i64 = n0 - l1 + fr;
                if st >= 0 { fwrow(0, st, cols); }
            } else if fr == l1 {
                fws("--------");
            } else {
                let n1: i64 = load64(&NL + 8) + 1;
                let st: i64 = n1 - l2 + (fr - l1 - 1);
                if st >= 0 { fwrow(1, st, cols); }
            }
        }
        fws("\x1b[K");
        fr = fr + 1;
    }
    fws("\x1b["); fwn(rows); fws(";1H\x1b[7m mux "); fws(&SESSNAME);
    if sp == 0 {
        fws(" | split off");
    } else if sp == 1 {
        fws(" | split v");
    } else {
        fws(" | split h");
    }
    fws(" | focus "); fwn(load64(&FOC) + 1);
    fws(" | ^b % \" o d \x1b[0m\x1b[K");
    let b: [40] byte = 0;
    store8(&b, RS);
    strcpy(&b + 1, "FRAME ");
    cat_num(&b, load64(&FRL));
    strcat(&b, "\n");
    cwrite(c, &b, slen(&b));
    if load64(&FRL) > 0 { cwrite(c, &FR, load64(&FRL)); }
    return 0;
}

fn set_split_size() -> i64 {
    let rows: i64 = load64(&ROWS);
    let cols: i64 = load64(&COLS);
    let sp: i64 = load64(&SPLIT);
    if sp == 0 {
        let ws0: [4] i64 = 0;
        store8(&ws0, rows); store8(&ws0 + 2, cols);
        syscall(SN_IOCTL, load64(&PM), TIOCSWINSZ, &ws0, 0, 0, 0);
    } else if sp == 1 {
        let w1: i64 = cols / 2 - 1;
        let w2: i64 = cols - 1 - w1;
        let ws1: [4] i64 = 0;
        store8(&ws1, rows - 1); store8(&ws1 + 2, w1);
        syscall(SN_IOCTL, load64(&PM), TIOCSWINSZ, &ws1, 0, 0, 0);
        if load64(&PM + 8) > 0 {
            let wsb: [4] i64 = 0;
            store8(&wsb, rows - 1); store8(&wsb + 2, w2);
            syscall(SN_IOCTL, load64(&PM + 8), TIOCSWINSZ, &wsb, 0, 0, 0);
        }
    } else {
        let l1: i64 = (rows - 1) / 2;
        let l2: i64 = rows - 1 - l1;
        let ws2: [4] i64 = 0;
        store8(&ws2, l1); store8(&ws2 + 2, cols);
        syscall(SN_IOCTL, load64(&PM), TIOCSWINSZ, &ws2, 0, 0, 0);
        if load64(&PM + 8) > 0 {
            let wsc: [4] i64 = 0;
            store8(&wsc, l2); store8(&wsc + 2, cols);
            syscall(SN_IOCTL, load64(&PM + 8), TIOCSWINSZ, &wsc, 0, 0, 0);
        }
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
    if s_starts(&cmd, "K ") == 1 {
        let v: i64 = atoi(&cmd + 2);
        let t: [1] byte = 0;
        store8(&t, v);
        cwrite(load64(&PM + load64(&FOC) * 8), &t, 1);
    } else if s_starts(&cmd, "SPLIT ") == 1 {
        let v: i64 = atoi(&cmd + 6);
        if load64(&PM + 8) <= 0 { spawn_pane(1); }
        store64(&SPLIT, v);
        store64(&FOC, 1);
        set_split_size();
        store64(&DIRTY, 1);
    } else if streq(&cmd, "FOC") == 1 {
        if load64(&SPLIT) > 0 {
            if load64(&FOC) == 0 { store64(&FOC, 1); } else { store64(&FOC, 0); }
        }
        store64(&DIRTY, 1);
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

fn serve(c: i64) -> i64 {
    set_nonblock(c);
    store64(&ROWS, 24);
    store64(&COLS, 80);
    store64(&SPLIT, 0);
    store64(&FOC, 0);
    store64(&IBN, 0);
    set_split_size();
    render(c);
    while 1 {
        let i: i64 = 0;
        while i < 2 {
            if load64(&PM + i * 8) > 0 {
                let n: i64 = cread(load64(&PM + i * 8), &GB, 4096);
                if n > 0 {
                    feed(i, &GB, n);
                    store64(&DIRTY, 1);
                }
            }
            i = i + 1;
        }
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
        if load64(&DIRTY) == 1 {
            render(c);
            store64(&DIRTY, 0);
        }
        sleep_ms(8);
    }
    return 0;
}

fn session_loop(lfd: i64) -> i64 {
    while 1 {
        let c: i64 = syscall(SN_ACCEPT, lfd, 0, 0, 0, 0, 0);
        if c < 0 { sleep_ms(20); continue; }
        serve(c);
        cclose(c);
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

fn handle_ctrl(fd: i64, ch: i64) -> i64 {
    if ch == 100 { return 1; }
    if ch == 37 { isplit(fd, 1); }
    if ch == 34 { isplit(fd, 2); }
    if ch == 111 {
        let b: [32] byte = 0;
        store8(&b, RS);
        strcpy(&b + 1, "FOC\n");
        cwrite(fd, &b, slen(&b));
    }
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
    cwrite(1, "\x1b[2J\x1b[H", 7);
    set_nonblock(0);
    set_nonblock(fd);
    let prefix: i64 = 0;
    let lastsz: i64 = 0;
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
        let k: i64 = cread(0, &GB2, 256);
        if k > 0 {
            let i2: i64 = 0;
            while i2 < k {
                let ch: i64 = load8(&GB2 + i2);
                if prefix == 1 {
                    prefix = 0;
                    let rc: i64 = handle_ctrl(fd, ch);
                    if rc == 1 {
                        cwrite(1, "\x1b[2J\x1b[H", 7);
                        term_restore(0, &sv);
                        print("[已分离]\n");
                        return 0;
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
    spawn_pane(0);
    let pid: i64 = syscall(SN_FORK, 0, 0, 0, 0, 0, 0);
    if pid > 0 {
        print("会话 ");
        print(name);
        print(" 已启动\n");
        return 0;
    }
    syscall(SN_SETSID, 0, 0, 0, 0, 0, 0);
    cclose(1);
    cclose(2);
    write_pid_file(name, syscall(SN_GETPID, 0, 0, 0, 0, 0, 0));
    session_loop(fd);
    return 0;
}

fn cmd_ls() -> i64 {
    let rd: [64] byte = 0;
    strcpy(&rd, "/tmp");
    if dir_open(&rd) < 0 { return 1; }
    let nn: [128] byte = 0;
    print("会话：\n");
    while dir_next(&nn, 0) == 1 {
        if s_starts(&nn, "mux-") == 1 && s_suffix(&nn, ".sock") == 1 { print("  "); print(&nn); print("\n"); }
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
    spawn_pane(0);
    set_nonblock(0);
    while 1 {
        let n: i64 = cread(load64(&PM), &GB, 4096);
        if n > 0 { cwrite(1, &GB, n); }
        let k: i64 = cread(0, &GB2, 256);
        if k > 0 { cwrite(load64(&PM), &GB2, k); }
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
