import "archive.mo";
import "io.mo";
import "fs.mo";
import "dir.mo";
# expect: 0

# 自包含：测试内生成高度重复数据（触发 LZ77 长匹配），
# gzip_write → gunzip_file round-trip，并逐字节比对。
# 旧版依赖外部 /tmp/gzsrc/blob.bin（无任何脚本生成它），干净环境必失败。

fn main() -> i64 {
    mkdir("/tmp/gzsrc", 493);
    let fd: i64 = fopen("/tmp/gzsrc/lz77.bin", 577, 438);
    if fd < 0 { print("openfail\n"); return 1; }
    let buf: [4096] byte = 0;
    let i: i64 = 0;
    while i < 4096 { buf[i] = 97 + (i % 7); i = i + 1; }
    let total: i64 = 0;
    while total < 32768 {
        if fwrite(fd, buf, 4096) != 4096 { fclose(fd); print("writefail\n"); return 1; }
        total = total + 4096;
    }
    fclose(fd);
    let rc: i64 = gzip_write("/tmp/gzsrc/lz77.bin", "/tmp/mo244.gz");
    if rc != 0 { print("w="); print_i64(rc); print("\n"); return 1; }
    let rc2: i64 = gunzip_file("/tmp/mo244.gz", "/tmp/mo244.bin");
    if rc2 != 0 { print("g="); print_i64(rc2); print("\n"); return 1; }
    let a: [32768] byte = 0;
    let b: [32768] byte = 0;
    let na: i64 = read_file("/tmp/gzsrc/lz77.bin", a, 32768);
    let nb: i64 = read_file("/tmp/mo244.bin", b, 32768);
    if na != nb { print("size mismatch\n"); return 1; }
    i = 0;
    while i < na {
        if a[i] != b[i] { print("byte mismatch\n"); return 1; }
        i = i + 1;
    }
    print("LZ77_OK\n");
    return 0;
}
