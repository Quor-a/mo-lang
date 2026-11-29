# motoko LTS coreutil (Mo 语言原生实现)
fn strlen(p: i64) -> i64 {
    let n: i64 = 0;
    while load8(p + n) != 0 { n = n + 1; }
    return n;
}
fn emit(s: i64) -> i64 { syscall(1, 1, s, strlen(s)); return 0; }
fn streq(a: i64, b: i64) -> i64 {
    let i: i64 = 0;
    while i < 100000 {
        let ca: i64 = load8(a + i);
        let cb: i64 = load8(b + i);
        if ca != cb { return 0; }
        if ca == 0 { return 1; }
        i = i + 1;
    }
    return 0;
}
fn stoi(s: i64) -> i64 {
    let n: i64 = 0;
    let i: i64 = 0;
    let neg: i64 = 0;
    if load8(s) == 45 { neg = 1; i = 1; }
    while i < 64 {
        let c: i64 = load8(s + i);
        if c < 48 { if c != 0 { return neg * (0 - n); } return neg * (0 - n); }
        if c > 57 { return neg * (0 - n); }
        n = n * 10 + (c - 48);
        i = i + 1;
    }
    return neg * (0 - n);
}
# ps：枚举 /proc/[pid]/comm（getdents64 + openat）
fn main() -> i64 {
    emit("  PID COMM\n");
    let fd: i64 = syscall(2, "/proc", 0, 0);
    if fd < 0 { emit("ps: no procfs\n"); return 1; }
    let buf: [32768] byte;
    let num: [32] byte;
    while 1 == 1 {
        let n: i64 = syscall(217, fd, buf, 32768);
        if n <= 0 { break; }
        let off: i64 = 0;
        while off < n {
            let dlen: i64 = load16(buf + off + 16);
            let np: i64 = buf + off + 19;
            let c0: i64 = load8(np);
            if c0 >= 48 {
                if c0 <= 57 {
                    emit("  ");
                    emit(np);
                    emit(" ");
                    let cfd: i64 = syscall(257, -100, np, 0, 0);
                    if cfd >= 0 {
                        let cb: [256] byte;
                        let rn: i64 = syscall(0, cfd, cb, 255);
                        if rn > 0 {
                            if load8(cb + rn - 1) == 10 { store8(cb + rn - 1, 0); }
                            emit(cb);
                        }
                        syscall(3, cfd);
                    }
                    emit("\n");
                }
            }
            off = off + dlen;
        }
    }
    syscall(3, fd);
    return 0;
}
