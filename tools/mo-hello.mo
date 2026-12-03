# motoko-hello 2.0 —— 真·墨语言原生二进制（用于验证 pkg 安装闭环）
import "io.mo";
import "fs.mo";

fn main() -> i64 {
    print("motoko-hello 2.0\n");
    print("这是墨语言（Mo）编译出的原生 ELF，直接走 syscall，不经 shell。\n");
    let b: [256] byte = 0;
    let n: i64 = read_file("/proc/version", &b, 255);
    if n > 0 { print("宿主内核: "); print(&b); }
    return 0;
}
