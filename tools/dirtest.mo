import "io.mo";
import "dir.mo";

fn main() -> i64 {
    let nm: [300] byte = 0;
    let ty: [8] i64 = 0;
    let r: i64 = dir_open("/tmp");
    print("dir_open=");
    print_i64(r);
    print_nl();
    if r == 0 {
        let k: i64 = 0;
        let cnt: i64 = 0;
        while k < 12 {
            let rr: i64 = dir_next(&nm, &ty);
            if rr != 1 { k = 12; } else {
                print("  ");
                print(&nm);
                print(" ty=");
                print_i64(load64(&ty));
                print_nl();
                cnt = cnt + 1;
                k = k + 1;
            }
        }
        print("count=");
        print_i64(cnt);
        print_nl();
        dir_close();
    }
    print("sizes: /etc=");
    print_i64(stat_size("/etc"));
    print(" /etc/passwd=");
    print_i64(stat_size("/etc/passwd"));
    print_nl();
    print("is_dir(/tmp)=");
    print_i64(is_dir("/tmp"));
    print(" is_file(/etc/passwd)=");
    print_i64(is_file("/etc/passwd"));
    print_nl();
    return 0;
}
