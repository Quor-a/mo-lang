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
# ls [目录...] —— getdents64 枚举，目录名带 /
fn main() -> i64 {
    if argc() < 2 { return ls1("."); }
    let i: i64 = 1;
    while i < argc() {
        ls1(argv(i));
        i = i + 1;
    }
    return 0;
}
fn ls1(path: i64) -> i64 {
    let fd: i64 = syscall(2, path, 0, 0);
    if fd < 0 { emit("ls: cannot open\n"); return 1; }
    let buf: [32768] byte;
    while 1 == 1 {
        let n: i64 = syscall(217, fd, buf, 32768);
        if n <= 0 { break; }
        let off: i64 = 0;
        while off < n {
            let dino: i64 = load64(buf + off);
            let dlen: i64 = load16(buf + off + 16);
            let nname: i64 = load16(buf + off + 18);
            let np: i64 = buf + off + 19;
            emit(np);
            if load8(np + nname - 1) != 10 { emit("\n"); }
            off = off + dlen;
        }
    }
    syscall(3, fd);
    return 0;
}
