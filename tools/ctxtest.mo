import "io.mo";
import "ctx.mo";

var SCHED: [168] byte = 0;
var CO: [168] byte = 0;
var STK: [65536] byte = 0;
var CNT: i64 = 0;

fn co_ent() -> i64 {
    print("co: hello\n");
    CNT = CNT + 1;
    ctx_swap(&CO, &SCHED);
    print("co: resumed once\n");
    CNT = CNT + 2;
    ctx_swap(&CO, &SCHED);
    print("co: resumed twice\n");
    CNT = CNT + 4;
    ctx_swap(&CO, &SCHED);
    return 0;
}

fn main() -> i64 {
    ctx_make(&CO, &co_ent, (&STK + 65536) - 16);
    print("go\n");
    ctx_swap(&SCHED, &CO);
    print("back1 cnt="); print_i64(CNT); print_nl();
    ctx_swap(&SCHED, &CO);
    print("back2 cnt="); print_i64(CNT); print_nl();
    ctx_swap(&SCHED, &CO);
    print("back3 cnt="); print_i64(CNT); print_nl();
    return 0;
}
