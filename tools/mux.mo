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

var SN_READ: i64 = 0;
var SN_WRITE: i64 = 1;
var SN_OPEN: i64 = 2;
var SN_CLOSE: i64 = 3;
var SN_IOCTL: i64 = 16;
var SN_NANOSLEEP: i64 = 35;
var SN_GETPID: i64 = 39;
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
var O_NONBLOCK: i64 = 2048;
var F_SETFL: i64 = 4;

var TCGETS: i64 = 21505;
var TCSETS: i64 = 21506;
var TIOCSPTLCK: i64 = 1074025521;
var TIOCGPTN: i64 = 2147767344;
var TIOCSCTTY: i64 = 21518;
var TIOCGWINSZ: i64 = 21523;
var TIOCSWINSZ: i64 = 21524;

var AF_UNIX: i64 = 1;
var SOCK_STREAM: i64 = 1;
var RS: i64 = 30;

var GB: [8192] byte = 0;
var GB2: [512] byte = 0;

var PM: [16] i64 = 0;
var PP: [16] i64 = 0;
var PL: [16] i64 = 0;
var PBS: [131072] byte = 0;
var PCN: [8] i64 = 0;
var PAC: [8] i64 = 0;
var SESSNAME: [64] byte = 0;

var MASTER: [8] i64 = 0;
var PANEPID: [8] i64 = 0;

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

fn buf_append(slot: i64, src: i64, n: i64) -> i64 {
    let l: i64 = load64(&PL + slot * 8);
    if l + n > 8192 {
        l = 4096;
        let i: i64 = 0;
        while i < l { store8(&PBS + slot * 8192 + i, load8(&PBS + slot * 8192 + 4096 + i)); i = i + 1; }
    }
    let i: i64 = 0;
    while i < n { store8(&PBS + slot * 8192 + l + i, load8(src + i)); i = i + 1; }
    store64(&PL + slot * 8, l + n);
    return 0;
}

fn emit_status(fd: i64) -> i64 {
    let b: [160] byte = 0;
    store8(&b, RS);
    strcpy(&b + 1, "WIN ");
    cat_num(&b, load64(&PAC));
    strcat(&b, " ");
    cat_num(&b, load64(&PCN));
    strcat(&b, " ");
    strcat(&b, &SESSNAME);
    strcat(&b, "\n");
    cwrite(fd, &b, slen(&b));
    return 0;
}

fn emit_clr(fd: i64) -> i64 {
    let b: [32] byte = 0;
    store8(&b, RS);
    strcpy(&b + 1, "CLR\n");
    cwrite(fd, &b, slen(&b));
    return 0;
}

fn replay_pane(fd: i64, slot: i64) -> i64 {
    let l: i64 = load64(&PL + slot * 8);
    if l > 0 { cwrite(fd, &PBS + slot * 8192, l); }
    return 0;
}

# 把窗口尺寸同步给所有 pane（vim/top 依赖它）
fn set_all_size(rows: i64, cols: i64) -> i64 {
    let ws: [4] i64 = 0;
    store8(&ws, rows); store8(&ws + 1, 0);
    store8(&ws + 2, cols); store8(&ws + 3, 0);
    let i: i64 = 0;
    while i < load64(&PCN) {
        syscall(SN_IOCTL, load64(&PM + i * 8), TIOCSWINSZ, &ws, 0, 0, 0);
        i = i + 1;
    }
    return 0;
}

# 回看：把缓冲按 2KB 切片发出去
fn send_chunk(fd: i64, slot: i64, k: i64) -> i64 {
    let l: i64 = load64(&PL + slot * 8);
    let start: i64 = l - (k + 1) * 2048;
    if start < 0 { start = 0; }
    let n: i64 = l - start;
    if n > 2048 { n = 2048; }
    let b: [48] byte = 0;
    store8(&b, RS);
    strcpy(&b + 1, "CHUNK ");
    cat_num(&b, start);
    strcat(&b, " ");
    cat_num(&b, n);
    strcat(&b, "\n");
    cwrite(fd, &b, slen(&b));
    if n > 0 { cwrite(fd, &PBS + slot * 8192 + start, n); }
    return 0;
}

fn serve(c: i64) -> i64 {
    emit_clr(c);
    replay_pane(c, load64(&PAC));
    emit_status(c);
    while 1 {
        let i: i64 = 0;
        while i < load64(&PCN) {
            let m: i64 = load64(&PM + i * 8);
            let n: i64 = cread(m, &GB, 4096);
            if n > 0 {
                buf_append(i, &GB, n);
                if i == load64(&PAC) { cwrite(c, &GB, n); }
            }
            i = i + 1;
        }
        let k: i64 = cread(c, &GB2, 512);
        if k == 0 { return 0; }
        if k > 0 {
            if load8(&GB2) == RS {
                let cmd: [64] byte = 0;
                let j: i64 = 1;
                let q: i64 = 0;
                while j < k && load8(&GB2 + j) != 10 { store8(&cmd + q, load8(&GB2 + j)); j = j + 1; q = q + 1; }
                store8(&cmd + q, 0);
                if s_starts(&cmd, "SW ") == 1 {
                    let v: i64 = atoi(&cmd + 3);
                    if v >= 0 && v < load64(&PCN) {
                        store64(&PAC, v);
                        emit_clr(c);
                        replay_pane(c, v);
                    }
                } else if streq(&cmd, "NEW") == 1 {
                    if load64(&PCN) < 16 {
                        spawn_pane(load64(&PCN));
                        store64(&PAC, load64(&PCN));
                        store64(&PCN, load64(&PCN) + 1);
                        emit_clr(c);
                    }
                } else if s_starts(&cmd, "RES ") == 1 {
                    let fr: [16] byte = 0;
                    let fc: [16] byte = 0;
                    tok(&cmd + 4, 0, &fr);
                    tok(&cmd + 4, 1, &fc);
                    set_all_size(atoi(&fr), atoi(&fc));
                } else if s_starts(&cmd, "PAGE ") == 1 {
                    send_chunk(c, load64(&PAC), atoi(&cmd + 5));
                } else if streq(&cmd, "CLOSE") == 1 {
                    let a: i64 = load64(&PAC);
                    if load64(&PCN) > 1 {
                        syscall(SN_KILL, load64(&PP + a * 8), 15, 0, 0, 0, 0);
                        store64(&PCN, load64(&PCN) - 1);
                        store64(&PAC, 0);
                        emit_clr(c);
                    }
                }
                emit_status(c);
            } else {
                cwrite(load64(&PM + load64(&PAC) * 8), &GB2, k);
            }
        }
        sleep_ms(2);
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

var WIN_ACT: [8] i64 = 0;
var WIN_CNT: [8] i64 = 0;
var WIN_NAME: [64] byte = 0;
var PEND: [8] i64 = 0;      # 紧跟在 CHUNK 控制行后的二进制字节数
var PGNO: [8] i64 = 0;      # 回看页号

fn draw_status() -> i64 {
    let ws: [8] i64 = 0;
    syscall(SN_IOCTL, 1, TIOCGWINSZ, &ws, 0, 0, 0);
    let rows: i64 = load8(&ws) + (load8(&ws + 1) << 8);
    if rows == 0 { rows = 24; }
    let b: [256] byte = 0;
    strcpy(&b, "\x1b7\x1b[");
    cat_num(&b, rows);
    strcat(&b, ";1H\x1b[0m\x1b[7m");
    strcat(&b, " mux ");
    strcat(&b, &WIN_NAME);
    strcat(&b, " | win ");
    cat_num(&b, load64(&WIN_ACT) + 1);
    strcat(&b, "/");
    cat_num(&b, load64(&WIN_CNT));
    strcat(&b, " | ^b c n p & d ");
    strcat(&b, "\x1b[0m\x1b8");
    cwrite(1, &b, slen(&b));
    return 0;
}

fn handle_ctrl(fd: i64, ch: i64) -> i64 {
    if ch == 100 { return 1; }
    let b: [32] byte = 0;
    if ch == 99 { store8(&b, RS); strcpy(&b + 1, "NEW\n"); cwrite(fd, &b, slen(&b)); }
    if ch == 38 { store8(&b, RS); strcpy(&b + 1, "CLOSE\n"); cwrite(fd, &b, slen(&b)); }
    if ch == 110 {
        let nx: i64 = (load64(&WIN_ACT) + 1) % load64(&WIN_CNT);
        store8(&b, RS); strcpy(&b + 1, "SW "); cat_num(&b, nx); strcat(&b, "\n");
        cwrite(fd, &b, slen(&b));
    }
    if ch == 112 {
        let pv: i64 = (load64(&WIN_ACT) + load64(&WIN_CNT) - 1) % load64(&WIN_CNT);
        store8(&b, RS); strcpy(&b + 1, "SW "); cat_num(&b, pv); strcat(&b, "\n");
        cwrite(fd, &b, slen(&b));
    }
    if ch == 91 {
        store64(&PGNO, load64(&PGNO) + 1);
        store8(&b, RS); strcpy(&b + 1, "PAGE "); cat_num(&b, load64(&PGNO)); strcat(&b, "\n");
        cwrite(fd, &b, slen(&b));
    }
    if ch == 93 {
        if load64(&PGNO) > 0 { store64(&PGNO, load64(&PGNO) - 1); }
        store8(&b, RS); strcpy(&b + 1, "PAGE "); cat_num(&b, load64(&PGNO)); strcat(&b, "\n");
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
    set_nonblock(0);
    set_nonblock(fd);
    let prefix: i64 = 0;
    let lastsz: i64 = 0;
    while 1 {
        # 尺寸变化就同步给 pane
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
                    let j: i64 = i + 1;
                    while j < n && load8(&GB + j) != 10 { j = j + 1; }
                    let cmd: [64] byte = 0;
                    let q: i64 = 0;
                    while i + 1 + q < j { store8(&cmd + q, load8(&GB + i + 1 + q)); q = q + 1; }
                    store8(&cmd + q, 0);
                    if s_starts(&cmd, "WIN ") == 1 {
                        let f: [16] byte = 0;
                        let f2: [16] byte = 0;
                        let f3: [64] byte = 0;
                        tok(&cmd + 4, 0, &f);
                        tok(&cmd + 4, 1, &f2);
                        tok(&cmd + 4, 2, &f3);
                        store64(&WIN_ACT, atoi(&f));
                        store64(&WIN_CNT, atoi(&f2));
                        strcpy(&WIN_NAME, &f3);
                        draw_status();
                    } else if s_starts(&cmd, "CHUNK ") == 1 {
                        let f: [16] byte = 0;
                        let f2: [16] byte = 0;
                        tok(&cmd + 6, 0, &f);
                        tok(&cmd + 6, 1, &f2);
                        store64(&PEND, atoi(&f2));
                    } else if streq(&cmd, "CLR") == 1 {
                        cwrite(1, "\x1b[2J\x1b[H", 7);
                    }
                    i = j + 1;
                } else {
                    let one: [1] byte = 0;
                    store8(&one, load8(&GB + i));
                    cwrite(1, &one, 1);
                    i = i + 1;
                }
            }
        }
        if n == 0 { break; }
        let k: i64 = cread(0, &GB2, 256);
        if k > 0 {
            let i: i64 = 0;
            while i < k {
                let ch: i64 = load8(&GB2 + i);
                if prefix == 1 {
                    prefix = 0;
                    let rc: i64 = handle_ctrl(fd, ch);
                    if rc == 1 { cwrite(1, "\x1b[2J\x1b[H", 7); term_restore(0, &sv); print("[已分离]\n"); return 0; }
                } else if ch == 2 {
                    prefix = 1;
                } else {
                    let one: [1] byte = 0;
                    store8(&one, ch);
                    cwrite(fd, &one, 1);
                }
                i = i + 1;
            }
        }
        sleep_ms(2);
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
    store64(&PCN, 1);
    store64(&PAC, 0);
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
    store64(&PCN, 1);
    store64(&PAC, 0);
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
