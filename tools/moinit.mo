# moinit —— Motoko LTS init 层 v0：actor 监督树拉起核心服务
# 判据：服务崩溃后由监督者重启（gen 递增），且重启强度超限时监督者自己放弃。
import "io.mo";
import "thread.mo";
import "csp.mo";
import "actor.mo";
import "fs.mo";

var CRASHV2: i64 = 999;

fn svc_conf() -> i64 {
    let b: [512] byte = 0;
    let n: i64 = read_file("/etc/motoko/motoko.conf", &b, 511);
    print("[init] conf-loader pid="); print_i64(act_self());
    if n > 0 { print(" 配置="); print_i64(n); print("字节"); } else { print(" 无配置"); }
    print_nl();
    let m: i64 = 0;
    while 1 {
        m = act_recv();
        if m == ACT_STOPV { return act_leave(0); }
        if m == CRASHV2 { return act_crash(1); }
        act_bump(1);
    }
    return act_leave(0);
}

fn svc_pkgdb() -> i64 {
    let b: [512] byte = 0;
    let n: i64 = read_file("/var/lib/motoko/native.tsv", &b, 511);
    print("[init] pkgdb pid="); print_i64(act_self());
    if n > 0 { print(" 已装包记录="); print_i64(n); print("字节"); } else { print(" 空库"); }
    print_nl();
    let m: i64 = 0;
    while 1 {
        m = act_recv();
        if m == ACT_STOPV { return act_leave(0); }
        act_bump(1);
    }
    return act_leave(0);
}

fn main() -> i64 {
    print("moinit v0 —— 监督树启动\n");
    csp_init(2);
    let sup: i64 = sup_new(0, 3, 10000);
    let a: i64 = sup_addch(sup, &svc_conf, 0);
    sup_addch(sup, &svc_pkgdb, 0);
    sup_start(sup);
    usleep(120000);
    print("[init] 通知 conf-loader 崩溃，验证重启\n");
    act_send(a, CRASHV2);
    usleep(200000);
    print("[init] gen="); print_i64(ACT_GEN[a]);
    print(" msgn="); print_i64(ACT_MSGN[a]);
    print(" state="); print_i64(ACT_STATE[a]);
    print(" dup="); print_i64(ACT_DUP);
    print_nl();
    sup_stop(sup);
    act_join(200);
    print("[init] 监督树已停止\n");
    return 0;
}
