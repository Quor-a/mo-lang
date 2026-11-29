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
# date：UTC "YYYY-MM-DD HH:MM:SS"（gettimeofday(96) + 儒略日转历法）
fn main() -> i64 {
    let tv: [16] byte;
    syscall(96, tv, 0, 0);
    let t: i64 = load64(tv);
    let days: i64 = t / 86400;
    let secs: i64 = t - days * 86400;
    let hh: i64 = secs / 3600;
    let mi: i64 = (secs - hh * 3600) / 60;
    let ss: i64 = secs - hh * 3600 - mi * 60;
    let z: i64 = days + 134774;   # 1601-01-01 → 1970-01-01 的天数锚点
    # 直白历法换算：从 1601-01-01 起逐年/逐月扣减，可读可验证
    let y: i64 = 1601;
    let mut_d: i64 = z;
    # 400 年块
    while mut_d >= 146097 {
        mut_d = mut_d - 146097;
        y = y + 400;
    }
    # 100 年块（400 年块首是闰年块）
    while mut_d >= 36524 {
        mut_d = mut_d - 36524;
        y = y + 100;
    }
    while mut_d >= 1461 {
        mut_d = mut_d - 1461;
        y = y + 4;
    }
    while mut_d >= 365 {
        if y % 4 == 0 {
            if y % 100 != 0 {
                if mut_d < 366 { break; }
            } else {
                if y % 400 == 0 {
                    if mut_d < 366 { break; }
                }
            }
        }
        mut_d = mut_d - 365;
        y = y + 1;
    }
    # mut_d = 年内第几天（0 起）
    let leap: i64 = 0;
    if y % 4 == 0 {
        if y % 100 != 0 { leap = 1; } else {
            if y % 400 == 0 { leap = 1; }
        }
    }
    let feb: i64 = 28;
    if leap == 1 { feb = 29; }
    let mlen1: i64 = 31;
    let m: i64 = 1;
    let d: i64 = 0;
    # 逐月：1,3..12 月 31 天；4,6,9,11 月 30 天；2 月 feb
    while 1 == 1 {
        let ml: i64 = 30;
        if m == 1 { ml = 31; }
        if m == 2 { ml = feb; }
        if m == 3 { ml = 31; }
        if m == 4 { ml = 30; }
        if m == 5 { ml = 31; }
        if m == 6 { ml = 30; }
        if m == 7 { ml = 31; }
        if m == 8 { ml = 31; }
        if m == 9 { ml = 30; }
        if m == 10 { ml = 31; }
        if m == 11 { ml = 30; }
        if m == 12 { ml = 31; }
        if mut_d < ml { d = mut_d + 1; break; }
        mut_d = mut_d - ml;
        m = m + 1;
    }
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
    store8(buf + 16, 58);
    put2(ss, buf + 17);
    store8(buf + 19, 32);
    store8(buf + 20, 85);
    store8(buf + 21, 84);
    store8(buf + 22, 67);
    store8(buf + 23, 10);
    store8(buf + 24, 0);
    return 0;
}
fn put2(v: i64, p: i64) -> i64 { store8(p, 48 + (v - v / 10 * 10) + (0 - 0)); store8(p, 48 + v / 10); store8(p + 1, 48 + (v - v / 10 * 10)); return 0; }
fn put4(v: i64, p: i64) -> i64 { store8(p, 48 + v / 1000); store8(p + 1, 48 + v / 100 - v / 1000 * 10); store8(p + 2, 48 + v / 10 - v / 100 * 10); store8(p + 3, 48 + v - v / 10 * 10); return 0; }
