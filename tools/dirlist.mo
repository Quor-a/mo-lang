import "io.mo";
import "dir.mo";
import "vec.mo";
import "mem.mo";

fn main() -> i64 {
    heap_init();
    let v: i64 = dir_list("/tmp");
    print("dir_list(/tmp)=");
    print_i64(v);
    print(" len=");
    print_i64(vec_len(v));
    print_nl();
    let i: i64 = 0;
    while i < 3 {
        if vec_len(v) > i {
            print("  ");
            print(vec_get(v, i));
            print_nl();
        }
        i = i + 1;
    }
    let d: i64 = dir_list_type("/tmp", 4);
    print("dir_list_type(dir) len=");
    print_i64(vec_len(d));
    print_nl();
    print("mem_total=");
    print_i64(mem_total());
    print(" uptime=");
    print_i64(uptime_secs());
    print_nl();
    return 0;
}
