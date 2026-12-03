import "mem.mo";
import "io.mo";
import "ctx.mo";

var CM: [168] i64 = 0;
var CA: [168] i64 = 0;
var CB: [168] i64 = 0;
var SA: [65536] i64 = 0;
var SB: [65536] i64 = 0;
var DONE_A: i64 = 0;
var DONE_B: i64 = 0;

fn co_a() -> i64 {
    let k: i64 = 0;
    while k < 3 {
        print("A "); print_i64(k); print_nl();
        ctx_swap(&CA, &CM);
        k = k + 1;
    }
    DONE_A = 1;
    ctx_swap(&CA, &CM);
    while 1 { }
    return 0;
}

fn co_b() -> i64 {
    let k: i64 = 0;
    while k < 3 {
        print("B "); print_i64(k); print_nl();
        ctx_swap(&CB, &CM);
        k = k + 1;
    }
    DONE_B = 1;
    ctx_swap(&CB, &CM);
    while 1 { }
    return 0;
}

fn main() -> i64 {
    ctx_make(&CA, &co_a, &SA + 524288 - 64);
    ctx_make(&CB, &co_b, &SB + 524288 - 64);
    let k: i64 = 0;
    while k < 4 { ctx_swap(&CM, &CA); k = k + 1; }
    print("A done="); print_i64(DONE_A); print_nl();
    k = 0;
    while k < 4 { ctx_swap(&CM, &CB); k = k + 1; }
    print("B done="); print_i64(DONE_B); print_nl();
    print("协程上下文 OK\n");
    return 0;
}
