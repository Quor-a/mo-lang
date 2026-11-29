import "archive.mo";
import "io.mo";
import "fs.mo";
import "dir.mo";
# expect: 0

# 自包含：测试内生成输入数据，gzip → gunzip round-trip，并逐字节比对。
# 旧版依赖外部 /tmp/gztest_in.tar.gz（无任何脚本生成它），在干净环境必失败。

fn mk_input() -> i64 {
    mkdir("/tmp/gzsrc", 493);
    let fd: i64 = fopen("/tmp/gzsrc/in.tar", 577, 438);
    if fd < 0 { return -1; }
    # 可压缩数据：重复文本块 + 结构化头部，让 LZ77/动态 Huffman 都有事可做
    let buf: [256] byte = 0;
    let msg: ptr = "MO-GZIP-ROUNDTRIP-PAYLOAD************************\n";
    let mlen: i64 = strlen(msg);
    let i: i64 = 0;
    while i < 64 {
        memcpy(buf, msg, mlen);
        if fwrite(fd, buf, mlen) != mlen { fclose(fd); return -1; }
        i = i + 1;
    }
    fclose(fd);
    return 0;
}

fn cmp_file(a_path: i64, b_path: i64) -> i64 {
    let a: [65536] byte = 0;
    let b: [65536] byte = 0;
    let na: i64 = read_file(a_path, a, 65536);
    let nb: i64 = read_file(b_path, b, 65536);
    if na < 0 { print("read a fail\n"); return -1; }
    if nb < 0 { print("read b fail\n"); return -1; }
    if na != nb { print("size mismatch\n"); return -1; }
    let i: i64 = 0;
    while i < na {
        if load8(a + i) != load8(b + i) { print("byte mismatch at "); print_i64(i); print("\n"); return -1; }
        i = i + 1;
    }
    return na;
}

fn main() -> i64 {
    if mk_input() != 0 { print("mk_input fail\n"); return 1; }
    let w: i64 = gzip_file("/tmp/gzsrc/in.tar", "/tmp/gztest_in.tar.gz");
    if w != 0 { print("w="); print_i64(w); print("\n"); return 1; }
    let rc: i64 = gunzip_file("/tmp/gztest_in.tar.gz", "/tmp/gztest_out.tar");
    if rc != 0 { print("rc="); print_i64(rc); print("\n"); return 1; }
    let n: i64 = cmp_file("/tmp/gzsrc/in.tar", "/tmp/gztest_out.tar");
    if n < 0 { return 1; }
    print("GZ_OK ");
    print_i64(n);
    print("\n");
    return 0;
}
