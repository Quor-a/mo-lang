import "io.mo";
import "archive.mo";
fn main() -> i64 {
    let r: i64 = gunzip_file("/tmp/big.gz", "/tmp/big.out");
    print("ret="); print_i64(r); print_nl();
    return 0;
}
