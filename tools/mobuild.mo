# mobuild —— 墨语言开发工具：多形态构建（功能1：六形态一等公民）
#
# 用墨语言写的构建驱动。读项目清单 mo.mod，按 -t 指定的形态直接产出：
#   elf     静态 freestanding ELF（moc 直出，x86_64）
#   dynamic 动态链接 ELF（libc.so.6，mo2x c → gcc 动态）
#   so      共享库 lib<name>.so（mo2x cso → gcc -shared -fPIC，顶层 fn 全导出）
#   obj     C 可链接目标 <name>.o（mo2x cso → gcc -c）
#   a64     aarch64 静态 ELF（mo2x cfs-aarch64 → 交叉 gcc -static）
#   musl    x86_64 musl 静态 ELF（mo2x cfs → musl-gcc）
#   wasm    WASI（mo2x c → zig cc，zig 缺失时报错退出）
#   interp  解释器形态 <name>.moapp（主文件+依赖+清单打包，seed/mosh 直接解释）
#   all     依次产出以上全部（wasm 失败不阻断其余形态）
#
# 用法：mobuild [项目目录] [-t 形态] ；默认读 cwd/mo.mod，默认形态 elf。
# 返回码：0 全部成功；1 构建失败；2 用法/清单错误。

import "io.mo";
import "str.mo";
import "fs.mo";
import "heap.mo";

# ---------- 全局缓冲（坑㉗类：大缓冲一律全局） ----------
var MDIR: [256] byte = 0;      # 项目目录
var G_NAME: [64] byte = 0;
var G_VER:  [32] byte = 0;
var G_MAIN: [256] byte = 0;
var G_TARGET: [32] byte = 0;
var CMDBUF: [4096] byte = 0;
var PATHBUF: [256] byte = 0;
var LINEBUF: [512] byte = 0;
var SRCLIST: [16384] byte = 0; # interp 形态收集的源文件清单（\n 分隔）
var SRCN: i64 = 0;
var DISTD: [64] byte = 0;      # "<dir>/dist-mobuild"
var OUTD: [64] byte = 0;       # "<dir>/dist-mobuild/<name>"
var G_MOBIN: [256] byte = 0;   # 工具链目录（mo.mod toolbin= 或自动探测）

# ---------- 子进程：sh -c，返回退出码 ----------
var ENVPATH: [128] byte = 0;

fn run_sh(cmd: i64) -> i64 {
    let ab: i64 = malloc(4 * 8);
    store64(ab, "sh");
    store64(ab + 8, "-c");
    store64(ab + 16, cmd);
    store64(ab + 24, 0);
    # envp 不能是 0：空环境会让 gcc 找不到 cc1、musl-gcc 找不到真实 gcc
    strcpy(&ENVPATH, "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin");
    let ep: i64 = malloc(2 * 8);
    store64(ep, &ENVPATH);
    store64(ep + 8, 0);
    let pid: i64 = syscall(57, 0, 0, 0, 0, 0, 0);          # fork
    if pid == 0 {
        syscall(59, "/bin/sh", ab, ep, 0, 0, 0);           # execve 带环境
        syscall(60, 127, 0, 0, 0, 0, 0);
    }
    if pid < 0 { print("mobuild: fork 失败\n"); return 126; }
    let st: i64 = 0;
    syscall(61, pid, &st, 0, 0, 0, 0);                     # wait4
    return (st >> 8) % 256;
}

# ---------- mo.mod 清单解析 ----------
fn trim_copy(dst: i64, src: i64) -> i64 {
    let s: i64 = src;
    while load8(s) == 32 || load8(s) == 9 { s = s + 1; }
    let e: i64 = s + strlen(s);
    while e > s { let c: i64 = load8(e - 1); if c != 32 && c != 9 && c != 10 && c != 13 { break; } e = e - 1; }
    memcpy(dst, s, e - s);
    store8(dst + (e - s), 0);
    return 0;
}

fn read_manifest() -> i64 {
    strcpy(&MDIR, ".");
    let ai: i64 = 1;
    while ai < argc() {
        let a: i64 = argv(ai);
        if streq(a, "-t") == 1 {
            if ai + 1 >= argc() { print("mobuild: -t 缺形态参数\n"); return 2; }
            strcpy(&G_TARGET, argv(ai + 1));
            ai = ai + 2;
        } else {
            if streq(a, "help") == 1 { return 9; }
            strcpy(&MDIR, a);
            ai = ai + 1;
        }
    }
    if G_TARGET[0] == 0 { strcpy(&G_TARGET, "elf"); }
    strcpy(&PATHBUF, &MDIR);
    strcat(&PATHBUF, "/mo.mod");
    let buf: i64 = malloc(16384);
    let n: i64 = read_file(&PATHBUF, buf, 16384);
    if n <= 0 { print("mobuild: 找不到清单 "); print(&PATHBUF); print("\n"); return 2; }
    store8(buf + n, 0);
    strcpy(&DISTD, &MDIR);
    strcat(&DISTD, "/dist-mobuild");
    strcpy(&OUTD, &DISTD);
    strcat(&OUTD, "/");
    strcat(&OUTD, &G_NAME);
    # 逐行 key = value
    let p: i64 = buf;
    let end: i64 = buf + n;
    let ok_main: i64 = 0;
    while p < end {
        let le: i64 = p;
        while le < end && load8(le) != 10 { le = le + 1; }
        if le - p < 512 {
            memcpy(&LINEBUF, p, le - p);
            store8(&LINEBUF + (le - p), 0);
            if load8(&LINEBUF) != 35 {
                let eq: i64 = strstr(&LINEBUF, "=");   # strstr 返回下标（找不到 -1），不是指针
                if eq >= 0 {
                    store8(&LINEBUF + eq, 0);
                    let kb: i64 = malloc(64);
                    let vb: i64 = malloc(256);
                    trim_copy(kb, &LINEBUF);
                    trim_copy(vb, &LINEBUF + eq + 1);
                    if streq(kb, "name") == 1 { strcpy(&G_NAME, vb); }
                    if streq(kb, "version") == 1 { strcpy(&G_VER, vb); }
                    if streq(kb, "main") == 1 { strcpy(&G_MAIN, vb); ok_main = 1; }
                    if streq(kb, "toolbin") == 1 { strcpy(&G_MOBIN, vb); }
                }
            }
        }
        p = le + 1;
    }
    if ok_main != 1 { print("mobuild: mo.mod 缺 main= 条目\n"); return 2; }
    if G_NAME[0] == 0 { strcpy(&G_NAME, "app"); }
    strcpy(&OUTD, &DISTD);
    strcat(&OUTD, "/");
    strcat(&OUTD, &G_NAME);
    return 0;
}

# 递归收集 import 的源文件（interp 形态用；清单去重防循环）
fn collect_src(path: i64) -> i64 {
    let probe: i64 = strstr(&SRCLIST, path);
    if probe >= 0 { return 0; }
    let buf: i64 = malloc(65536);
    let n: i64 = read_file(path, buf, 65536);
    if n <= 0 { print("mobuild: 缺源文件 "); print(path); print("\n"); return 1; }
    store8(buf + n, 0);
    strcat(&SRCLIST, path);
    strcat(&SRCLIST, "\n");
    SRCN = SRCN + 1;
    let q: i64 = buf;
    let end: i64 = buf + n;
    while q < end {
        let iq: i64 = strstr(q, "import \"");          # 下标（相对 q）
        if iq < 0 { break; }
        let s0: i64 = q + iq + 8;
        let s1: i64 = s0;
        while s1 < end && load8(s1) != 34 { s1 = s1 + 1; }
        if s1 > s0 && s1 - s0 < 128 {
            let nb: i64 = malloc(256);
            memcpy(nb, s0, s1 - s0);
            store8(nb + (s1 - s0), 0);
            let cand: i64 = malloc(256);
            strcpy(cand, "lib/");
            strcat(cand, nb);
            let hit: i64 = malloc(256);
            if fs_file_exists(cand) == 1 {
                strcpy(hit, cand);
            } else {
                strcpy(hit, &MDIR);
                strcat(hit, "/");
                strcat(hit, nb);
                if fs_file_exists(hit) != 1 {
                    print("mobuild: import 缺失 "); print(nb); print("\n");
                    return 1;
                }
            }
            if collect_src(hit) != 0 { return 1; }
        }
        q = s1 + 1;
    }
    return 0;
}

# ---------- 形态构建（cmd 分派，每个形态一段 sh） ----------
fn build_elf() -> i64 {
    strcpy(&CMDBUF, &G_MOBIN);
    strcat(&CMDBUF, "/moc ");
    strcat(&CMDBUF, &MDIR);
    strcat(&CMDBUF, "/");
    strcat(&CMDBUF, &G_MAIN);
    strcat(&CMDBUF, " ");
    strcat(&CMDBUF, &OUTD);
    strcat(&CMDBUF, ".elf");
    print("mobuild[elf] moc 直出静态 freestanding\n");
    if run_sh(&CMDBUF) != 0 { print("mobuild: elf 构建失败\n"); return 1; }
    return 0;
}

fn gen_c(target: i64) -> i64 {
    # mo2x → C（target: c=动态/完整, cso=导出库）
    strcpy(&CMDBUF, &G_MOBIN);
    strcat(&CMDBUF, "/mo2x ");
    strcat(&CMDBUF, &MDIR);
    strcat(&CMDBUF, "/");
    strcat(&CMDBUF, &G_MAIN);
    strcat(&CMDBUF, " ");
    strcat(&CMDBUF, target);
    strcat(&CMDBUF, " > ");
    strcat(&CMDBUF, &OUTD);
    strcat(&CMDBUF, "_c.c");
    if run_sh(&CMDBUF) != 0 { print("mobuild: mo2x 失败\n"); return 1; }
    return 0;
}

fn build_dynamic() -> i64 {
    if gen_c("c") != 0 { return 1; }
    strcpy(&CMDBUF, "gcc -w -O2 -fno-lto -fcf-protection=none -fno-strict-aliasing -Wno-everything -o ");
    strcat(&CMDBUF, &OUTD);
    strcat(&CMDBUF, "-dynamic ");
    strcat(&CMDBUF, &OUTD);
    strcat(&CMDBUF, "_c.c");
    print("mobuild[dynamic] mo2x c → gcc 动态 libc ELF\n");
    if run_sh(&CMDBUF) != 0 { print("mobuild: dynamic 构建失败\n"); return 1; }
    return 0;
}

fn build_so() -> i64 {
    if gen_c("cso") != 0 { return 1; }
    strcpy(&CMDBUF, "gcc -w -shared -fPIC -O2 -fno-lto -fcf-protection=none -fno-strict-aliasing -Wno-everything -o ");
    strcat(&CMDBUF, &DISTD);
    strcat(&CMDBUF, "/lib");
    strcat(&CMDBUF, &G_NAME);
    strcat(&CMDBUF, ".so ");
    strcat(&CMDBUF, &OUTD);
    strcat(&CMDBUF, "_c.c");
    print("mobuild[so] mo2x cso → gcc -shared（顶层 fn 全导出）\n");
    if run_sh(&CMDBUF) != 0 { print("mobuild: so 构建失败\n"); return 1; }
    return 0;
}

fn build_obj() -> i64 {
    strcpy(&CMDBUF, "gcc -w -c -O2 -fno-lto -fcf-protection=none -fno-strict-aliasing -Wno-everything -o ");
    strcat(&CMDBUF, &OUTD);
    strcat(&CMDBUF, ".o ");
    strcat(&CMDBUF, &OUTD);
    strcat(&CMDBUF, "_c.c");
    print("mobuild[obj] gcc -c（C 可链接 .o）\n");
    if run_sh(&CMDBUF) != 0 { print("mobuild: obj 构建失败（需先构建 so/obj 的 C 源）\n"); return 1; }
    return 0;
}

fn build_a64() -> i64 {
    strcpy(&CMDBUF, &G_MOBIN);
    strcat(&CMDBUF, "/mo2x ");
    strcat(&CMDBUF, &MDIR);
    strcat(&CMDBUF, "/");
    strcat(&CMDBUF, &G_MAIN);
    strcat(&CMDBUF, " cfs-aarch64 > ");
    strcat(&CMDBUF, &OUTD);
    strcat(&CMDBUF, "_a64.c && aarch64-linux-gnu-gcc -w -static -nostdlib -fno-builtin -O2 -fno-lto -fcf-protection=none -fno-strict-aliasing -Wno-everything -o ");
    strcat(&CMDBUF, &OUTD);
    strcat(&CMDBUF, "-aarch64 ");
    strcat(&CMDBUF, &OUTD);
    strcat(&CMDBUF, "_a64.c");
    print("mobuild[a64] mo2x cfs-aarch64 → 交叉静态\n");
    if run_sh(&CMDBUF) != 0 { print("mobuild: aarch64 构建失败\n"); return 1; }
    return 0;
}

fn build_musl() -> i64 {
    strcpy(&CMDBUF, &G_MOBIN);
    strcat(&CMDBUF, "/mo2x ");
    strcat(&CMDBUF, &MDIR);
    strcat(&CMDBUF, "/");
    strcat(&CMDBUF, &G_MAIN);
    strcat(&CMDBUF, " cfs > ");
    strcat(&CMDBUF, &OUTD);
    strcat(&CMDBUF, "_musl.c && musl-gcc -w -static -nostdlib -fno-builtin -O2 -fno-lto -fcf-protection=none -fno-strict-aliasing -Wno-everything -o ");
    strcat(&CMDBUF, &OUTD);
    strcat(&CMDBUF, "-musl ");
    strcat(&CMDBUF, &OUTD);
    strcat(&CMDBUF, "_musl.c");
    print("mobuild[musl] mo2x cfs → musl 静态\n");
    if run_sh(&CMDBUF) != 0 { print("mobuild: musl 构建失败\n"); return 1; }
    return 0;
}

fn build_wasm() -> i64 {
    if gen_c("c") != 0 { return 1; }
    strcpy(&CMDBUF, "python3 -m ziglang cc -target wasm32-wasi -O2 -o ");
    strcat(&CMDBUF, &OUTD);
    strcat(&CMDBUF, ".wasm ");
    strcat(&CMDBUF, &OUTD);
    strcat(&CMDBUF, "_c.c");
    print("mobuild[wasm] mo2x c → zig cc wasm32-wasi\n");
    if run_sh(&CMDBUF) != 0 { print("mobuild: wasm 构建失败（zig 不可用或源用 syscall）\n"); return 1; }
    return 0;
}

fn build_interp() -> i64 {
    strcpy(&SRCLIST, "");
    SRCN = 0;
    let mp: i64 = malloc(256);
    strcpy(mp, &MDIR);
    strcat(mp, "/");
    strcat(mp, &G_MAIN);
    if collect_src(mp) != 0 { return 1; }
    strcpy(&CMDBUF, "rm -rf ");
    strcat(&CMDBUF, &OUTD);
    strcat(&CMDBUF, ".moapp && mkdir -p ");
    strcat(&CMDBUF, &OUTD);
    strcat(&CMDBUF, ".moapp");
    if run_sh(&CMDBUF) != 0 { return 1; }
    let p: i64 = &SRCLIST;
    while load8(p) != 0 {
        let e: i64 = strstr(p, "\n");                  # 下标（相对 p）
        if e < 0 { break; }
        memcpy(&PATHBUF, p, e);
        store8(&PATHBUF + e, 0);
        strcpy(&CMDBUF, "cp ");
        strcat(&CMDBUF, &PATHBUF);
        strcat(&CMDBUF, " ");
        strcat(&CMDBUF, &OUTD);
        strcat(&CMDBUF, ".moapp/");
        if run_sh(&CMDBUF) != 0 { print("mobuild: 拷贝源失败\n"); return 1; }
        p = p + e + 1;
    }
    let rf: i64 = malloc(256);
    strcpy(rf, &OUTD);
    strcat(rf, ".moapp/RUN.mo");
    let note: i64 = malloc(256);
    strcpy(note, "# 解释器形态：用 bin/seed 或 bin/mosh 运行\n# 主文件: ");
    strcat(note, &G_MAIN);
    let fd: i64 = fopen(rf, 65, 0);
    if fd > 0 { fwrite(fd, note, strlen(note)); syscall(3, fd, 0, 0, 0, 0, 0); }
    strcpy(&CMDBUF, "cd ");
    strcat(&CMDBUF, &DISTD);
    strcat(&CMDBUF, " && tar czf ");
    strcat(&CMDBUF, &G_NAME);
    strcat(&CMDBUF, ".moapp.tar.gz ");
    strcat(&CMDBUF, &G_NAME);
    strcat(&CMDBUF, ".moapp && rm -rf ");
    strcat(&CMDBUF, &G_NAME);
    strcat(&CMDBUF, ".moapp");
    if run_sh(&CMDBUF) != 0 { print("mobuild: 打包失败\n"); return 1; }
    print("mobuild[interp] 源文件 ");
    print_i64(SRCN);
    print(" 个 → moapp.tar.gz\n");
    return 0;
}

# ---------- 功能2：多语言混合构建（mo+C 单一二进制；py/sh/js 收编进包） ----------
# 目录约定（项目目录下）：src/ 墨语言、native/ C（native/main.c 可选，extern 调 mo 导出 fn）、
# scripts/ shell、py/ python、web/ js。产出：<name>-mixed 可执行 + <name>.mo.tar.gz 混合语言包。
fn pkg_top_field(txt: i64, key: i64, out: i64) -> i64 {
    # 顶层 key = value（跳过 # 注释），写 out
    let p: i64 = txt;
    while load8(p) != 0 {
        let le: i64 = p;
        while load8(le) != 10 && load8(le) != 0 { le = le + 1; }
        if le - p < 512 && load8(p) != 35 {
            memcpy(&LINEBUF, p, le - p);
            store8(&LINEBUF + (le - p), 0);
            let eq: i64 = strstr(&LINEBUF, "=");
            if eq >= 0 {
                store8(&LINEBUF + eq, 0);
                let kb: i64 = malloc(64);
                trim_copy(kb, &LINEBUF);
                if streq(kb, key) == 1 {
                    trim_copy(out, &LINEBUF + eq + 1);
                    return 0;
                }
            }
        }
        if load8(le) == 0 { break; }
        p = le + 1;
    }
    store8(out, 0);
    return 0 - 1;
}

fn build_mixed() -> i64 {
    let langs: i64 = malloc(256);
    # 语言清单：按目录存在性自动判定
    strcpy(langs, "mo");
    strcpy(&PATHBUF, &MDIR); strcat(&PATHBUF, "/native"); if fs_file_exists(&PATHBUF) == 1 { strcat(langs, ",c"); }
    strcpy(&PATHBUF, &MDIR); strcat(&PATHBUF, "/py"); if fs_file_exists(&PATHBUF) == 1 { strcat(langs, ",python"); }
    strcpy(&PATHBUF, &MDIR); strcat(&PATHBUF, "/scripts"); if fs_file_exists(&PATHBUF) == 1 { strcat(langs, ",sh"); }
    strcpy(&PATHBUF, &MDIR); strcat(&PATHBUF, "/web"); if fs_file_exists(&PATHBUF) == 1 { strcat(langs, ",js"); }
    strcpy(&LINEBUF, "mobuild[mixed] 语言组合: ");   # 注意：print(变量) 被分派为 print_i64，字符串须经缓冲
    strcat(&LINEBUF, langs);
    print(&LINEBUF);
    print("\n");
    # 1. mo 部分 → 导出 .o（cso：顶层 fn 全导出）
    if gen_c("cso") != 0 { return 1; }
    strcpy(&CMDBUF, "gcc -w -c -fPIC -O2 -fno-lto -fcf-protection=none -fno-strict-aliasing -o ");
    strcat(&CMDBUF, &OUTD);
    strcat(&CMDBUF, "_mo.o ");
    strcat(&CMDBUF, &OUTD);
    strcat(&CMDBUF, "_c.c");
    if run_sh(&CMDBUF) != 0 { print("mobuild: mo→.o 失败\n"); return 1; }
    # 2. 链接：native/*.c（含可选 main.c）+ mo .o → 单一二进制
    # 2. 链接：native/*.c（含可选 main.c）+ mo .o → 单一二进制
    strcpy(&CMDBUF, "gcc -w -O2 -fno-lto -o ");
    strcat(&CMDBUF, &OUTD);
    strcat(&CMDBUF, "-mixed ");
    strcpy(&PATHBUF, &MDIR);
    strcat(&PATHBUF, "/native");
    if fs_file_exists(&PATHBUF) == 1 {
        strcat(&CMDBUF, &MDIR);
        strcat(&CMDBUF, "/native/*.c ");
    }
    strcat(&CMDBUF, &OUTD);
    strcat(&CMDBUF, "_mo.o");
    if run_sh(&CMDBUF) != 0 { print("mobuild: mixed 链接失败\n"); return 1; }
    # 3. 冒烟运行
    strcpy(&CMDBUF, &OUTD);
    strcat(&CMDBUF, "-mixed");
    let rrc: i64 = run_sh(&CMDBUF);
    if rrc != 0 { print("mobuild: mixed 冒烟运行失败 rc="); print_i64(rrc); print("\n"); return 1; }
    # 4. 组包：staging 目录（bin/py/scripts/web/mo.toml）
    strcpy(&CMDBUF, "rm -rf ");
    strcat(&CMDBUF, &OUTD);
    strcat(&CMDBUF, ".pkg && mkdir -p ");
    strcat(&CMDBUF, &OUTD);
    strcat(&CMDBUF, ".pkg/bin");
    if run_sh(&CMDBUF) != 0 { return 1; }
    strcpy(&CMDBUF, "cp ");
    strcat(&CMDBUF, &OUTD);
    strcat(&CMDBUF, "-mixed ");
    strcat(&CMDBUF, &OUTD);
    strcat(&CMDBUF, ".pkg/bin/");
    strcat(&CMDBUF, &G_NAME);
    if run_sh(&CMDBUF) != 0 { return 1; }
    strcpy(&PATHBUF, &MDIR);
    strcat(&PATHBUF, "/py");
    if fs_file_exists(&PATHBUF) == 1 {
        strcpy(&CMDBUF, "mkdir -p ");
        strcat(&CMDBUF, &OUTD);
        strcat(&CMDBUF, ".pkg/py && cp ");
        strcat(&CMDBUF, &MDIR);
        strcat(&CMDBUF, "/py/* ");
        strcat(&CMDBUF, &OUTD);
        strcat(&CMDBUF, ".pkg/py/");
        run_sh(&CMDBUF);
    }
    strcpy(&PATHBUF, &MDIR);
    strcat(&PATHBUF, "/scripts");
    if fs_file_exists(&PATHBUF) == 1 {
        strcpy(&CMDBUF, "mkdir -p ");
        strcat(&CMDBUF, &OUTD);
        strcat(&CMDBUF, ".pkg/scripts && cp ");
        strcat(&CMDBUF, &MDIR);
        strcat(&CMDBUF, "/scripts/* ");
        strcat(&CMDBUF, &OUTD);
        strcat(&CMDBUF, ".pkg/scripts/");
        run_sh(&CMDBUF);
    }
    strcpy(&PATHBUF, &MDIR);
    strcat(&PATHBUF, "/web");
    if fs_file_exists(&PATHBUF) == 1 {
        strcpy(&CMDBUF, "mkdir -p ");
        strcat(&CMDBUF, &OUTD);
        strcat(&CMDBUF, ".pkg/web && cp ");
        strcat(&CMDBUF, &MDIR);
        strcat(&CMDBUF, "/web/* ");
        strcat(&CMDBUF, &OUTD);
        strcat(&CMDBUF, ".pkg/web/");
        run_sh(&CMDBUF);
    }
    # 5. 写 mo.toml（mpkg 兼容：name/version/langs/入口）
    let tf: i64 = malloc(256);
    strcpy(tf, &OUTD);
    strcat(tf, ".pkg/mo.toml");
    let fd: i64 = fopen(tf, 65, 0);
    if fd <= 0 { print("mobuild: 写 mo.toml 失败\n"); return 1; }
    strcpy(&LINEBUF, "name = \"");
    strcat(&LINEBUF, &G_NAME);
    strcat(&LINEBUF, "\"\nversion = \"");
    strcat(&LINEBUF, &G_VER);
    strcat(&LINEBUF, "\"\nlangs = \"");
    strcat(&LINEBUF, langs);
    strcat(&LINEBUF, "\"\n\n[dependencies]\n");
    fwrite(fd, &LINEBUF, strlen(&LINEBUF));
    syscall(3, fd, 0, 0, 0, 0, 0);
    # 6. mpkg pack → 混合语言包（.mo.tar.gz）
    strcpy(&CMDBUF, &G_MOBIN);
    strcat(&CMDBUF, "/mopkg pack ");
    strcat(&CMDBUF, &OUTD);
    strcat(&CMDBUF, ".pkg ");
    strcat(&CMDBUF, &OUTD);
    strcat(&CMDBUF, ".mo.tar.gz");
    if run_sh(&CMDBUF) != 0 { print("mobuild: mopkg pack 失败（需 bin/mopkg）\n"); return 1; }
    print("mobuild[mixed] 包已产出（mpkg 兼容）\n");
    return 0;
}

# ---------- 产物核验（存在 + 报大小） ----------
fn verify(name: i64) -> i64 {
    strcpy(&PATHBUF, &DISTD);
    strcat(&PATHBUF, "/");
    strcat(&PATHBUF, name);
    if fs_file_exists(&PATHBUF) != 1 {
        print("mobuild: 核验失败，产物不存在 "); print(&PATHBUF); print("\n");
        return 1;
    }
    print("  产物 "); print(&PATHBUF); print(" 大小 ");
    print_i64(fs_file_size(&PATHBUF));
    print(" 字节\n");
    return 0;
}

fn usage() -> i64 {
    print("用法: mobuild [项目目录] [-t elf|dynamic|so|obj|a64|musl|wasm|interp|mixed|all]\n");
    print("读项目目录下 mo.mod（name/version/main），按形态构建到 <dir>/dist-mobuild/\n");
    return 2;
}

fn run_one(t: i64) -> i64 {
    let r: i64 = 0;
    let nm: i64 = malloc(64);
    if streq(t, "elf") == 1 {
        r = build_elf();
        strcpy(nm, &G_NAME); strcat(nm, ".elf");
        if r == 0 { r = verify(nm); }
        return r;
    }
    if streq(t, "dynamic") == 1 {
        r = build_dynamic();
        strcpy(nm, &G_NAME); strcat(nm, "-dynamic");
        if r == 0 { r = verify(nm); }
        return r;
    }
    if streq(t, "so") == 1 {
        r = build_so();
        strcpy(nm, "lib"); strcat(nm, &G_NAME); strcat(nm, ".so");
        if r == 0 { r = verify(nm); }
        return r;
    }
    if streq(t, "obj") == 1 {
        r = build_obj();
        strcpy(nm, &G_NAME); strcat(nm, ".o");
        if r == 0 { r = verify(nm); }
        return r;
    }
    if streq(t, "a64") == 1 {
        r = build_a64();
        strcpy(nm, &G_NAME); strcat(nm, "-aarch64");
        if r == 0 { r = verify(nm); }
        return r;
    }
    if streq(t, "musl") == 1 {
        r = build_musl();
        strcpy(nm, &G_NAME); strcat(nm, "-musl");
        if r == 0 { r = verify(nm); }
        return r;
    }
    if streq(t, "wasm") == 1 {
        r = build_wasm();
        strcpy(nm, &G_NAME); strcat(nm, ".wasm");
        if r == 0 { r = verify(nm); }
        return r;
    }
    if streq(t, "interp") == 1 {
        r = build_interp();
        strcpy(nm, &G_NAME); strcat(nm, ".moapp.tar.gz");
        if r == 0 { r = verify(nm); }
        return r;
    }
    if streq(t, "mixed") == 1 {
        r = build_mixed();
        strcpy(nm, &G_NAME); strcat(nm, ".mo.tar.gz");
        if r == 0 { r = verify(nm); }
        return r;
    }
    if streq(t, "help") == 1 { usage(); return 2; }
    print("mobuild: 未知形态 "); print(t); print("\n");
    return 2;
}

fn main() -> i64 {
    heap2_init();                                           # heap.mo malloc 需 heap2_init（mem.mo 的 heap_init 是另一套 bump 分配器，混用即段错误）
    let rc: i64 = read_manifest();
    if rc == 9 { return usage(); }
    if rc != 0 { return rc; }
    print("mobuild: 项目 "); print(&G_NAME); print(" v"); print(&G_VER);
    print(" 形态 "); print(&G_TARGET); print("\n");
    strcpy(&CMDBUF, "mkdir -p ");
    strcat(&CMDBUF, &DISTD);
    run_sh(&CMDBUF);
    # 工具链解析：G_MOBIN 未指定时，cwd 有 bin/moc 用相对（仓库根运行），否则期望 PATH 里有 moc
    if G_MOBIN[0] == 0 {
        if fs_file_exists("bin/moc") == 1 {
            strcpy(&G_MOBIN, "bin");
        } else {
            strcpy(&G_MOBIN, "/root/mo-lang/bin");
        }
    }
    if strcmp(&G_TARGET, "all") != 0 {
        return run_one(&G_TARGET);
    }
    # all：依次全形态；obj 依赖 so 的 C 源（顺序保证）；wasm 失败不阻断
    let order: [9] i64 = 0;
    order[0] = "elf"; order[1] = "dynamic"; order[2] = "so"; order[3] = "obj";
    order[4] = "a64"; order[5] = "musl"; order[6] = "wasm"; order[7] = "interp"; order[8] = "mixed";
    let failed: i64 = 0;
    let si: i64 = 0;
    while si < 9 {
        let r: i64 = run_one(order[si]);
        if r != 0 { failed = failed + 1; }
        si = si + 1;
    }
    if failed > 0 { print("mobuild: all 完成，失败形态数 "); print_i64(failed); print("\n"); return 1; }
    print("mobuild: 全形态完成\n");
    return 0;
}
