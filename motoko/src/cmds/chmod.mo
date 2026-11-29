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
# chmod 八进制模式 路径
fn main() -> i64 {
    if argc() < 3 { emit("usage: chmod 755 path\n"); return 1; }
    let mode: i64 = octal(argv(1));
    if syscall(90, argv(2), mode, 0) < 0 { emit("chmod: failed\n"); return 1; }
    return 0;
}
fn octal(s: i64) -> i64 {
    let n: i64 = 0;
    let i: i64 = 0;
    while i < 12 {
        let c: i64 = load8(s + i);
        if c == 0 { break; }
        n = n * 8 + (c - 48);
        i = i + 1;
    }
    return n;
}
