# cso_demo.mo —— 墨语言共享库形态（mo2x cso 目标）
#   ./bin/mo2x examples/cso_demo.mo cso > /tmp/d.c
#   cc -O2 -fPIC -shared -o libmo.so /tmp/d.c
#   顶层 fn 全部导出，无 main，可被 C / ctypes / 其他语言 dlopen。
fn mo_add(a: i64, b: i64) -> i64 { return a + b; }
fn mo_mul(a: i64, b: i64) -> i64 { return a * b; }
