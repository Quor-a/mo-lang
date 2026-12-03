import "io.mo";
import "archive.mo";
fn main() -> i64 {
    let r: i64 = gunzip_file("/tmp/t2.mpk", "/tmp/t2.out.tar");
    print("ret="); print_i64(r); print_nl();
    return 0;
}
