import "io.mo";
import "csp.mo";

var CH: i64 = 0;
var N: i64 = 32;
var SUM: [32] i64 = 0;

fn worker() -> i64 {
    let me: i64 = csp_arg();
    let k: i64 = 0;
    let s: i64 = 0;
    while k < 20 {
        s = s + me;
        csp_yield();
        k = k + 1;
    }
    SUM[me] = s;
    chan_send(CH, me);
    return csp_exit();
}

fn main() -> i64 {
    csp_init(1);
    CH = chan_make(64);
    let i: i64 = 0;
    while i < N { csp_go(&worker, i); i = i + 1; }
    let got: i64 = 0;
    let tot: i64 = 0;
    while got < N {
        let v: i64 = chan_recv(CH);
        if v >= 0 { if v < 32 { tot = tot + SUM[v]; } else { print("oob "); print_i64(v); print_nl(); } }
        got = got + 1;
    }
    print("got="); print_i64(got); print(" total="); print_i64(tot);
    print(" expect="); print_i64(20 * 496);
    print_nl();
    return 0;
}
