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
        if c < 48 { if c != 0 { if neg == 1 { return 0 - n; } return n; } if neg == 1 { return 0 - n; } return n; }
        if c > 57 { if neg == 1 { return 0 - n; } return n; }
        n = n * 10 + (c - 48);
        i = i + 1;
    }
    if neg == 1 { return 0 - n; } return n;
}
# cp 源 目标
fn main() -> i64 {
    if argc() != 3 { emit("usage: cp src dst\n"); return 1; }
    let s: i64 = syscall(2, argv(1), 0, 0);
    if s < 0 { emit("cp: cannot open src\n"); return 1; }
    let d: i64 = syscall(2, argv(2), 577, 438);
    if d < 0 { emit("cp: cannot open dst\n"); return 1; }
    let buf: [65536] byte;
    while 1 == 1 {
        let n: i64 = syscall(0, s, buf, 65536);
        if n <= 0 { break; }
        let w: i64 = syscall(1, d, buf, n);
        if w < n { emit("cp: write error\n"); return 1; }
    }
    syscall(3, s);
    syscall(3, d);
    return 0;
}
