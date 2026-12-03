import "io.mo";
import "csp.mo";

var ACC: [8] i64 = 0;
var CHAN: i64 = 0;

fn wsum() -> i64 {
    let a: i64 = csp_arg();
    let i: i64 = 0;
    let s: i64 = 0;
    while i < 250 { s = s + i; i = i + 1; }
    print("co "); print_i64(csp_self()); print(" arg="); print_i64(a); print_nl();
    if a >= 0 { if a < 8 { ACC[a] = s; } }
    chan_send(CHAN, a);
    return csp_exit();
}

fn main() -> i64 {
    csp_init(1);
    CHAN = chan_make(8);
    print("self="); print_i64(csp_self()); print(" chan="); print_i64(CHAN); print_nl();
    let i: i64 = 0;
    while i < 4 { csp_go(&wsum, i); i = i + 1; }
    let got: i64 = 0;
    let tot: i64 = 0;
    while got < 4 {
        let v: i64 = chan_recv(CHAN);
        print("recv "); print_i64(v); print_nl();
        if v >= 0 { if v < 8 { tot = tot + ACC[v]; } }
        got = got + 1;
    }
    print("total="); print_i64(tot); print(" expect="); print_i64(4 * 31125); print_nl();
    return 0;
}
