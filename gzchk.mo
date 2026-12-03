import "io.mo";
import "archive.mo";
fn main() -> i64 {
    let r: i64 = gunzip_file("/home/user/Doubao/chats/38457318216236034/motoko-lts/overlay-motoko/usr/lib/motoko/repo/motoko-hello-1.0.mpk", "/tmp/mpk64.tar");
    print("ret="); print_i64(r); print_nl();
    return 0;
}
