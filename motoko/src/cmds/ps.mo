# motoko LTS coreutil (Mo 语言原生实现)
fn load16(p: i64) -> i64 {
    return load8(p) + load8(p + 1) * 256;
}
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
        if c < 48 { if c != 0 { if neg == 1 { return 0 - n; } return n; } if neg == 1 { return 0 - n; } return n; }
        if c > 57 { if neg == 1 { return 0 - n; } return n; }
        n = n * 10 + (c - 48);
        i = i + 1;
    }
    if neg == 1 { return 0 - n; } return n;
}
# ps：枚举 /proc/[pid]/comm（getdents64 + openat）
var PS_PB: [128] byte = 0;
var PS_COMM: [5] byte = 0;

fn main() -> i64 {
    # PS_COMM = "/comm"（47,99,111,109,109），常量下标初始化
    store8(PS_COMM + 0, 47);
    store8(PS_COMM + 1, 99);
    store8(PS_COMM + 2, 111);
    store8(PS_COMM + 3, 109);
    store8(PS_COMM + 4, 109);
    emit("  PID\n");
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
                    # TODO: /proc/<pid>/comm 读取——变量偏移多段拼接的 codegen 问题待查，先只列 PID
                    # '/proc/' 与 '/comm' 逐字节写入（str 字面量不能下标）
                    store8(PS_PB + 0, 47); store8(PS_PB + 1, 112); store8(PS_PB + 2, 114);
                    store8(PS_PB + 3, 111); store8(PS_PB + 4, 99); store8(PS_PB + 5, 47);
                    let pi: i64 = 6;
                    let pj: i64 = 0;
                    while load8(np + pj) != 0 { store8(PS_PB + pi + pj, load8(np + pj)); pj = pj + 1; }
                    store8(PS_PB + pi + pj, 47);
                    let pk: i64 = 0;
                    while pk < 5 {
                        # "/comm"
                        if pk == 1 { store8(PS_PB + pi + pj + 1 + pk, 99); }
                        if pk == 2 { store8(PS_PB + pi + pj + 1 + pk, 111); }
                        if pk == 3 { store8(PS_PB + pi + pj + 1 + pk, 109); }
                        if pk == 4 { store8(PS_PB + pi + pj + 1 + pk, 109); }
                        pk = pk + 1;
                    }
                    store8(PS_PB + pi + pj + 6, 0);
                    let cfd: i64 = syscall(257, -100, PS_PB, 0, 0);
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

