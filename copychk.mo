import "io.mo";
import "dir.mo";
import "archive.mo";
fn main() -> i64 {
    mkdir("/tmp/ct", 493);
    print("chdir="); print_i64(syscall(80, "/tmp/ct", 0, 0, 0, 0, 0)); print_nl();
    print("tar="); print_i64(tar_unpack("/tmp/mpk64.tar")); print_nl();
    print("open="); print_i64(dir_open("/tmp/ct/payload")); print_nl();
    let nm: [64] byte = 0;
    let k: i64 = 0;
    while k < 4 {
        let r: i64 = dir_next(&nm, 0);
        print("next="); print_i64(r); print(" name="); print(&nm); print_nl();
        if r != 1 { break; }
        k = k + 1;
    }
    return 0;
}
