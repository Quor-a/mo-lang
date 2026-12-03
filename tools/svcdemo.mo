import "io.mo";
import "thread.mo";

fn main() -> i64 {
    print("[svc] demo alive pid=");
    print_i64(syscall(39, 0, 0, 0, 0, 0, 0));
    print_nl();
    usleep(300000);
    print("[svc] demo done\n");
    return 0;
}
