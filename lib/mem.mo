# 极简 bump 分配器：只增不减，按 16 字节对齐
# 用法：先 heap_init()，之后 alloc(n) 返回可用地址
#
# 注意：alloc 不会返回 0 表示失败 —— 它直接把 brk 往上推。
# 内存真正耗尽时是 brk 失败，而那没有被检查。
# 也就是说「分配成功」不代表后面真的有可写内存。
# 想要失败信号得自己加容量上限，这是当前实现的一个真实局限。

var hb: i64 = 0;
var hp: i64 = 0;

fn heap_init() -> i64 {
    hb = syscall(12, 0, 0, 0, 0, 0, 0);
    hp = hb;
    return hb;
}

# 堆是否已初始化。
#
# 为什么需要它：**未初始化就 alloc 是灾难性的** —— hb/hp 都是 0，
# alloc 会返回地址 0，同时把 brk 设为 hp+4096 = 4096，而这个值
# 几乎肯定低于实际数据段末尾，等于把数据段截掉了。
# 有了这个查询，调用方就能安全地做"只在需要时初始化"。
fn heap_ready() -> i64 {
    if hb == 0 { return 0; }
    return 1;
}

fn alloc(n: i64) -> i64 {
    let p: i64 = hp;
    hp = hp + ((n + 15) & -16);
    syscall(12, hp + 4096, 0, 0, 0, 0, 0);
    return p;
}

fn alloc8(n: i64) -> i64 {
    return alloc(n * 8);
}

fn heap_used() -> i64 {
    return hp - hb;
}

fn heap_reset() -> i64 {
    hp = hb;
    return hp;
}

# 堆水位标记/回拨：给「顶层调用入口」用 —— 调用前 heap_mark() 记下 hp，
# 调用后 heap_reset_to(mark) 把 hp 拨回 mark，本次调用产生的临时分配全部
# 作废复用。要求 mark 之下不能有本次调用还要继续用的活跃对象。
fn heap_mark() -> i64 {
    return hp;
}

fn heap_reset_to(m: i64) -> i64 {
    if m >= hb {
        if hp > m {
            hp = m;
        }
    }
    return 0;
}
