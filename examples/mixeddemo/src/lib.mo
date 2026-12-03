import "str.mo";

fn mo_add(a: i64, b: i64) -> i64 { return a + b; }
fn mo_greet(who: i64) -> i64 { return strlen(who); }
fn mo_fib(n: i64) -> i64 {
    if n < 2 { return n; }
    return mo_fib(n - 1) + mo_fib(n - 2);
}
fn main() -> i64 { return 0; }
