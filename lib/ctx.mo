import "mem.mo";
# ctx.mo —— aarch64 原生协程上下文（不依赖 ucontext）
# 布局 168 字节：0..79 x19-x28，80 x29，88 x30，96 sp，104.. d8-d15
extern fn mo_ctx_swap(a: ptr, b: ptr) -> i64;

fn ctx_make(c: ptr, ent: ptr, top: i64) -> i64 {
    let i: i64 = 0;
    while i < 168 { store8(c + i, 0); i = i + 1; }
    store64(c + 88, ent);
    store64(c + 96, top);
    return 0;
}

fn ctx_swap(a: ptr, b: ptr) -> i64 { return mo_ctx_swap(a, b); }
