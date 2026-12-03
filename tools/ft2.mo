import "io.mo";
import "mem.mo";
import "sh.mo";
import "thread.mo";

fn main() -> i64 {
    heap_init();
    let ap: [4] i64 = 0;
    store64(&ap, "/bin/echo");
    store64(&ap + 8, "hi");
    store64(&ap + 16, 0);
    let p: i64 = sh_fork();
    if p == 0 {
        sh_execve("/bin/echo", &ap, 0);
        sh_exit(127);
    }
    let r: i64 = sh_wait(p);
    print("child="); print_i64(p); print(" r="); print_i64(r); print_nl();
    return 0;
}
