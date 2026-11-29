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
# head [-n N] [file]：默认前 10 行
fn main() -> i64 {
    let nl: i64 = 10;
    let argi: i64 = 1;
    if argc() >= 3 {
        if load8(argv(1) + 1) == 110 { nl = stoi(argv(2)); argi = 3; }
    }
    # 兼容 head -3 [file]（-N 直接是行数）—— argc 必须 >= 2 才能 argv(1)
    if argi == 1 {
        if argc() >= 2 {
            if load8(argv(1)) == 45 {
                if load8(argv(1) + 1) != 110 {
                    if load8(argv(1) + 1) >= 48 {
                        if load8(argv(1) + 1) <= 57 { nl = stoi(argv(1) + 1); argi = 2; }
                    }
                }
            }
        }
    }
    # 兼容 head -3 形式（无文件时读 stdin）
    if argc() == 2 {
        if load8(argv(1)) == 45 { nl = stoi(argv(1) + 1); argi = 2; }
    }
    let fd: i64 = 0;
    if argi < argc() {
        fd = syscall(2, argv(argi), 0, 0);
        if fd < 0 { emit("head: cannot open\n"); return 1; }
    }
    let buf: [1048576] byte;
    let n: i64 = syscall(0, fd, buf, 1048576);
    let ls: i64 = 0;
    let cnt: i64 = 0;
    let i: i64 = 0;
    while i < n {
        if cnt >= nl { break; }
        if load8(buf + i) == 10 {
            syscall(1, 1, buf + ls, i - ls + 1);
            cnt = cnt + 1;
            ls = i + 1;
        }
        i = i + 1;
    }
    return 0;
}
