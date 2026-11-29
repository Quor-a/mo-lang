import "archive.mo";
import "io.mo";
import "fs.mo";
import "dir.mo";
# expect: 0

# 自包含：测试内生成输入数据，gzip_write → gunzip_file round-trip，
# 并逐字节比对。旧版依赖外部 /tmp/gzsrc/blob.bin（无任何脚本生成它），
# 在干净环境必失败。

fn main() -> i64 {
    mkdir("/tmp/gzsrc", 493);
    let fd: i64 = fopen("/tmp/gzsrc/blob.bin", 577, 438);
    if fd < 0 { print("openfail\n"); return 1; }
    let buf: [8192] byte = 0;
    let i: i64 = 0;
    while i < 4096 { buf[i] = 65 + (i % 26); i = i + 1; }
    let total: i64 = 0;
    while total < 32768 {
        if fwrite(fd, buf, 4096) != 4096 { fclose(fd); print("writefail\n"); return 1; }
        total = total + 4096;
    }
    fclose(fd);
    let rc: i64 = gzip_write("/tmp/gzsrc/blob.bin", "/tmp/mo242.gz");
    if rc != 0 { print("w="); print_i64(rc); print("\n"); return 1; }
    let rc2: i64 = gunzip_file("/tmp/mo242.gz", "/tmp/mo242.bin");
    if rc2 != 0 { print("g="); print_i64(rc2); print("\n"); return 1; }
    # round-trip 逐字节比对
    let a: [65536] byte = 0;
    let b: [65536] byte = 0;
    let na: i64 = read_file("/tmp/gzsrc/blob.bin", a, 65536);
    let nb: i64 = read_file("/tmp/mo242.bin", b, 65536);
    if na != nb { print("size mismatch\n"); return 1; }
    i = 0;
    while i < na {
        if a[i] != b[i] { print("byte mismatch\n"); return 1; }
        i = i + 1;
    }
    print("GZW_OK\n");
    return 0;
}
