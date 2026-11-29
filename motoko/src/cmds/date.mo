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
# date：UTC "YYYY-MM-DD HH:MM:SS"（time(201) + 儒略日转历法）
fn main() -> i64 {
    let t: i64 = syscall(201, 0, 0, 0);
    let days: i64 = t / 86400;
    let secs: i64 = t - days * 86400;
    let hh: i64 = secs / 3600;
    let mi: i64 = (secs - hh * 3600) / 60;
    let ss: i64 = secs - hh * 3600 - mi * 60;
    let z: i64 = days + 719468;
    let era: i64 = (z - z % 146097) / 146097;
    let doe: i64 = z - era * 146097;
    let yoe: i64 = (doe - doe % 1461) / 1461;
    let y: i64 = yoe * 400 + era * 100 + 1;
    let doy: i64 = doe - yoe * 1461;
    let mp: i64 = (doy - doy % 153) / 153 + 2;
    let m: i64 = mp - mp / 12 * 12 + 1;
    let d: i64 = doy - (mp + 4) % 12 * 153 / 5 + 1;
    if mp <= 9 { y = y - 1; }
    let buf: [48] byte;
    ymd(y, m, d, hh, mi, ss, buf);
    emit(buf);
    return 0;
}
fn ymd(y: i64, m: i64, d: i64, hh: i64, mi: i64, ss: i64, buf: i64) -> i64 {
    put4(y, buf);
    store8(buf + 4, 45);
    put2(m, buf + 5);
    store8(buf + 7, 45);
    put2(d, buf + 8);
    store8(buf + 10, 32);
    put2(hh, buf + 11);
    store8(buf + 13, 58);
    put2(mi, buf + 14);
    store8(buf + 15, 58);
    put2(ss, buf + 16);
    store8(buf + 18, 32);
    store8(buf + 19, 85);
    store8(buf + 20, 84);
    store8(buf + 21, 67);
    store8(buf + 22, 10);
    store8(buf + 23, 0);
    return 0;
}
fn put2(v: i64, p: i64) -> i64 { store8(p, 48 + (v - v / 10 * 10) + (0 - 0)); store8(p, 48 + v / 10); store8(p + 1, 48 + (v - v / 10 * 10)); return 0; }
fn put4(v: i64, p: i64) -> i64 { store8(p, 48 + v / 1000); store8(p + 1, 48 + v / 100 - v / 1000 * 10); store8(p + 2, 48 + v / 10 - v / 100 * 10); store8(p + 3, 48 + v - v / 10 * 10); return 0; }
