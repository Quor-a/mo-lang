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
# id（uid/euid/gid）
fn main() -> i64 {
    let buf: [64] byte;
    let uid: i64 = syscall(102, 0, 0, 0);
    let gid: i64 = syscall(104, 0, 0, 0);
    fmt3("uid=", uid, " gid=", gid, buf);
    emit(buf);
    emit("\n");
    return 0;
}
fn fmt3(pfx: i64, v: i64, mid: i64, v2: i64, buf: i64) -> i64 {
    let n: i64 = 0;
    let i: i64 = 0;
    while load8(pfx + i) != 0 { store8(buf + n, load8(pfx + i)); n = n + 1; i = i + 1; }
    n = n + ntoa_at(v, buf + n);
    i = 0;
    while load8(mid + i) != 0 { store8(buf + n, load8(mid + i)); n = n + 1; i = i + 1; }
    n = n + ntoa_at(v2, buf + n);
    store8(buf + n, 0);
    return 0;
}
fn ntoa_at(n: i64, buf: i64) -> i64 {
    let tmp: [24] byte;
    let i: i64 = 0;
    let v: i64 = n;
    if v == 0 { store8(buf, 48); store8(buf + 1, 0); return 1; }
    while v > 0 {
        store8(tmp + i, 48 + (v - (v / 10) * 10));
        i = i + 1;
        v = v / 10;
    }
    let j: i64 = 0;
    while j < i {
        store8(buf + j, load8(tmp + i - 1 - j));
        j = j + 1;
    }
    store8(buf + i, 0);
    return i;
}
