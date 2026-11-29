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
# grep 固定串 [文件]（逐行子串匹配）
fn main() -> i64 {
    if argc() < 2 { emit("usage: grep STR [file]\n"); return 1; }
    let pat: i64 = argv(1);
    let plen: i64 = strlen(pat);
    let buf: [1048576] byte;
    let n: i64 = 0;
    if argc() >= 3 {
        let fd: i64 = syscall(2, argv(2), 0, 0);
        if fd < 0 { emit("grep: cannot open\n"); return 1; }
        n = syscall(0, fd, buf, 1048576);
        syscall(3, fd);
    } else {
        n = syscall(0, 0, buf, 1048576);
    }
    let ls: i64 = 0;
    let i: i64 = 0;
    while i <= n {
        if load8(buf + i) == 10 {
            store8(buf + i, 0);
            if match_str(buf + ls, pat, plen) == 1 { emit(buf + ls); emit("\n"); }
            ls = i + 1;
        }
        i = i + 1;
    }
    return 0;
}
fn match_str(s: i64, pat: i64, plen: i64) -> i64 {
    let slen: i64 = strlen(s);
    if plen > slen { return 0; }
    let i: i64 = 0;
    while i + plen <= slen {
        let j: i64 = 0;
        let ok: i64 = 1;
        while j < plen {
            if load8(s + i + j) != load8(pat + j) { ok = 0; break; }
            j = j + 1;
        }
        if ok == 1 { return 1; }
        i = i + 1;
    }
    return 0;
}
