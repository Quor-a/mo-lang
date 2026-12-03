import "io.mo";
import "archive.mo";
import "dir.mo";
fn main() -> i64 {
    print("mkdir="); print_i64(mkdir("/tmp/tu", 493)); print_nl();
    print("chdir="); print_i64(syscall(80, "/tmp/tu", 0, 0, 0, 0, 0)); print_nl();
    print("tar="); print_i64(tar_unpack("/tmp/mpk64.tar")); print_nl();
    print("payload="); print_i64(is_dir("/tmp/tu/payload")); print_nl();
    return 0;
}
