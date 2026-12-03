# motoko-compat —— 外部格式兼容层（deb / apk / glibc），编排全用墨语言
#
# 为什么单独一个二进制：兼容域是"加载别人的包"，与主控面（init/pkg/linux）职责不同，
# 分开后 motoko.mo 不会因为多背 800 行而变慢，出问题也好定位。
#
#   motoko-compat status
#   motoko-compat path [deb|apk|glibc|all]
#   motoko-compat deb install <file.deb|目录>...
#   motoko-compat deb list | info <包> | remove <包> | run <命令> [参数...]
#   motoko-compat apk install <file.apk> | list [包] | info <包> | remove <包>
#   motoko-compat glibc status | run <二进制> [参数...] | selftest | path
#
# 事实边界（写清楚，免得以后误以为支持全格式）：
#   - tar 载荷：.tar / .tar.gz(纯墨语言 inflate) / .tar.xz(调 xzdec) 三种
#   - .tar.zst / .tar.bz2 明确拒绝，返回 4 并说清楚，绝不解出半个包
#   - .deb 的 ar 容器、control 字段、架构校验、index/status 索引全部墨语言做
#   - 依赖检查只做"名字是否在 status.tsv"，不做版本求解
#
# 环境变量 MOTOKO_COMPAT 可整体重定向兼容根（默认 /opt/compat），测试用。
import "io.mo";
import "str.mo";
import "fs.mo";
import "dir.mo";
import "vec.mo";
import "sh.mo";
import "archive.mo";

var ROOT: [256] byte = 0;
var P1: [1024] byte = 0;
var P2: [1024] byte = 0;
var P3: [1024] byte = 0;
var P4: [1024] byte = 0;
var FW: [256] byte = 0;
var FLD: [512] byte = 0;
var TB: [32768] byte = 0;
var TL: [32768] byte = 0;
var AHDR: [64] byte = 0;
var MAGIC: [8] byte = 0;
var ANAME_C: [64] byte = 0;
var ANAME_D: [64] byte = 0;
var AV: [16] i64 = 0;
var ARC_OFF: i64 = 0;
var ARC_LEN: i64 = 0;
var ARD_OFF: i64 = 0;
var ARD_LEN: i64 = 0;
var TAB: [1024] byte = 0;


fn ok(s: i64) -> i64 {
    print("\033[32m"); print("ok "); print("\033[0m"); print(s); print_nl();
    return 0;
}

fn bad(s: i64) -> i64 {
    print("\033[31m"); print("bad "); print("\033[0m"); print(s); print_nl();
    return 0;
}

fn warn(s: i64) -> i64 {
    print("\033[33m"); print("warn "); print("\033[0m"); print(s); print_nl();
    return 0;
}

# 拼接：把 b 接到 a 后面，dst 里得到 a+b
fn pj(dst: i64, a: i64, b: i64) -> i64 {
    let i: i64 = 0;
    while load8(a + i) != 0 { store8(dst + i, load8(a + i)); i = i + 1; }
    let j: i64 = 0;
    while load8(b + j) != 0 { store8(dst + i, load8(b + j)); i = i + 1; j = j + 1; }
    store8(dst + i, 0);
    return i;
}

fn pj3(dst: i64, a: i64, b: i64, c: i64) -> i64 {
    let n: i64 = pj(dst, a, b);
    return n + pj(dst + n, c, "");
}

fn pad(dst: i64, s: i64, w: i64) -> i64 {
    let n: i64 = pj(dst, s, "");
    while n < w { store8(dst + n, 32); n = n + 1; }
    store8(dst + n, 0);
    return n;
}

# 简版 getenv：读 /proc/self/environ。零拷贝返回指针，找不到返回 0。
var ENVB: [8192] byte = 0;

fn env_get(nm: i64) -> i64 {
    let fd: i64 = fopen("/proc/self/environ", 0, 0);
    if fd < 0 { return 0; }
    let n: i64 = 0;
    let r: i64 = 0;
    let tries: i64 = 0;
    while n < 8191 && tries < 32 {
        tries = tries + 1;
        r = syscall(0, fd, &ENVB + n, 1024, 0, 0, 0);
        if r <= 0 { break; }
        n = n + r;
    }
    fclose(fd);
    store8(&ENVB + n, 0);
    if n == 0 { return 0; }
    let nl: i64 = strlen(nm);
    let p: i64 = 0;
    while p < n {
        if p == 0 || load8(&ENVB + p - 1) == 0 {
            let m: i64 = 1;
            let k: i64 = 0;
            while k < nl {
                if load8(&ENVB + p + k) != load8(nm + k) { m = 0; }
                k = k + 1;
            }
            if m == 1 && load8(&ENVB + p + nl) == 61 { return &ENVB + p + nl + 1; }
        }
        p = p + 1;
    }
    return 0;
}

fn init_root() -> i64 {
    let e: i64 = env_get("MOTOKO_COMPAT");
    if e != 0 { pj(&ROOT, e, ""); } else { pj(&ROOT, "/opt/compat", ""); }
    return 0;
}

# 兼容域下的子路径
fn sub(dst: i64, suffix: i64) -> i64 {
    return pj(dst, &ROOT, suffix);
}

fn read_all(path: i64, buf: i64, cap: i64) -> i64 {
    let fd: i64 = fopen(path, 0, 0);
    if fd < 0 { return -1; }
    let n: i64 = fread(fd, buf, cap - 1);
    fclose(fd);
    if n < 0 { n = 0; }
    store8(buf + n, 0);
    return n;
}

fn append_line(path: i64, line: i64) -> i64 {
    let fd: i64 = fopen(path, 1089, 420);   # O_WRONLY|O_CREAT|O_APPEND
    if fd < 0 { return -1; }
    fwrite(fd, line, strlen(line));
    fclose(fd);
    return 0;
}

fn write_all(path: i64, buf: i64) -> i64 {
    let fd: i64 = fopen(path, 577, 420);
    if fd < 0 { return -1; }
    fwrite(fd, buf, strlen(buf));
    fclose(fd);
    return 0;
}

# 在 control 文本里取 "Key: value" 的 value（写进 dst，去首尾空白/CR）
fn ctl_field(text: i64, key: i64, dst: i64) -> i64 {
    let klen: i64 = strlen(key);
    let p: i64 = 0;
    while load8(text + p) != 0 {
        let at_line: i64 = 0;
        if p == 0 { at_line = 1; }
        else { if load8(text + p - 1) == 10 { at_line = 1; } }
        if at_line == 1 {
            let m: i64 = 1;
            let k: i64 = 0;
            while k < klen {
                if load8(text + p + k) != load8(key + k) { m = 0; }
                k = k + 1;
            }
            if m == 1 {
                let q: i64 = p + klen;
                while load8(text + q) == 32 || load8(text + q) == 9 { q = q + 1; }
                let e: i64 = q;
                while load8(text + e) != 0 && load8(text + e) != 10 && load8(text + e) != 13 { e = e + 1; }
                let n: i64 = 0;
                while q + n < e { store8(dst + n, load8(text + q + n)); n = n + 1; }
                store8(dst + n, 0);
                return n;
            }
        }
        p = p + 1;
    }
    store8(dst, 0);
    return 0;
}

# ---------- ar 容器 ----------

fn skip_bytes(fd: i64, n: i64) -> i64 {
    let left: i64 = n;
    while left > 0 {
        let k: i64 = 8192;
        if left < k { k = left; }
        let r: i64 = fread(fd, &TB, k);
        if r <= 0 { return -1; }
        left = left - r;
    }
    return 0;
}

# 扫 .deb 的 ar 容器：定位 control.tar* 与 data.tar* 成员的 (offset,len,name)。
# 返回 0 成功；<0 表示不是 ar 或缺成员。只用顺序读，不 seek（proot 下更稳）。
fn ar_scan(src: i64) -> i64 {
    let fd: i64 = fopen(src, 0, 0);
    if fd < 0 { return -1; }
    if fread(fd, &MAGIC, 8) != 8 { fclose(fd); return -2; }
    if load8(&MAGIC) != 33 { fclose(fd); return -3; }        # '!'
    if load8(&MAGIC + 7) != 10 { fclose(fd); return -3; }
    let pos: i64 = 8;
    ARC_LEN = -1;
    ARD_LEN = -1;
    let stop: i64 = 0;
    while stop == 0 {
        let n: i64 = fread(fd, &AHDR, 60);
        if n < 60 { stop = 1; } else {
            if load8(&AHDR + 58) != 96 || load8(&AHDR + 59) != 10 { stop = 1; } else {
                let i: i64 = 0;
                while i < 16 { store8(&FW + i, load8(&AHDR + i)); i = i + 1; }
                store8(&FW + 16, 0);
                let l: i64 = 16;
                while l > 0 {
                    let c: i64 = load8(&FW + l - 1);
                    if c == 32 || c == 47 { store8(&FW + l - 1, 0); l = l - 1; } else { l = 0; }
                }
                let sz: i64 = 0;
                let j: i64 = 48;
                while j < 58 {
                    let c: i64 = load8(&AHDR + j);
                    if c >= 48 && c <= 57 { sz = sz * 10 + (c - 48); }
                    j = j + 1;
                }
                if str_starts_with(&FW, "control.tar") == 1 {
                    ARC_OFF = pos + 60;
                    ARC_LEN = sz;
                    pj(&ANAME_C, &FW, "");
                }
                if str_starts_with(&FW, "data.tar") == 1 {
                    ARD_OFF = pos + 60;
                    ARD_LEN = sz;
                    pj(&ANAME_D, &FW, "");
                }
                # ar 成员按偶数对齐：奇数长度尾部有 1 字节填充。
                # 不跳这一字节，下一个成员头就会错位一格，magic 校验失败 →
                # 表现为"容器解析失败"，其实只是漏读了 padding（zstd 包 199/171 就踩了）。
                if skip_bytes(fd, sz + (sz & 1)) < 0 { stop = 1; }
                pos = pos + 60 + sz + (sz & 1);
            }
        }
    }
    fclose(fd);
    if ARC_LEN < 0 || ARD_LEN < 0 { return -4; }
    return 0;
}

# 把 ar 的某个成员原样抽成一个文件（流式跳过 + 拷贝，不把整个 deb 读进内存）
fn ar_extract(src: i64, off: i64, ln: i64, dst: i64) -> i64 {
    let fd: i64 = fopen(src, 0, 0);
    if fd < 0 { return -1; }
    if skip_bytes(fd, off) < 0 { fclose(fd); return -2; }
    let out: i64 = fopen(dst, 577, 420);
    if out < 0 { fclose(fd); return -3; }
    let left: i64 = ln;
    while left > 0 {
        let k: i64 = 8192;
        if left < k { k = left; }
        let r: i64 = fread(fd, &TB, k);
        if r <= 0 { left = 0; } else {
            fwrite(out, &TB, r);
            left = left - r;
        }
    }
    fclose(out);
    fclose(fd);
    return 0;
}

# ---------- 载荷解包 ----------

fn run_xzdec(src: i64, dst: i64) -> i64 {
    pj(&GD, "/usr/lib/motoko/bin/xzdec", "");
    if sh_is_exec(&GD) == 1 {
        AV[0] = &GD; AV[1] = src; AV[2] = dst; AV[3] = 0;
        if sh_run(&AV) == 0 { return 0; }
    }
    let x: i64 = sh_which("xz");
    if x != 0 {
        AV[0] = x; AV[1] = "-dc"; AV[2] = src; AV[3] = 0;
        if sh_redirect_out(&AV, dst, 0) == 0 { return 0; }
    }
    return -1;
}

# 解 tar 到目标目录：chdir 进去解，解完回 /（本工具是短命进程，不需要恢复调用方 cwd）
fn tar_into(tp: i64, dest: i64) -> i64 {
    if fs_file_exists(dest) != 1 {
        if fs_mkdir_p(dest) < 0 { return -1; }
    }
    if sh_chdir(dest) != 0 { return -2; }
    let n: i64 = tar_unpack(tp);
    sh_chdir("/");
    return n;
}

# 按后缀分发。返回 >=0 表示解出的条目数，<0 表示失败：
#   -4 .tar.zst 不支持，-5 .tar.bz2 不支持，-6 gzip 超 4MB 缓冲
fn unpack_any(src: i64, dest: i64) -> i64 {
    if str_ends_with(src, ".tar") == 1 { return tar_into(src, dest); }
    if str_ends_with(src, ".tar.gz") == 1 {
        pj3(&P4, src, ".", "dtar");
        let g: i64 = gunzip_file(src, &P4);
        if g < 0 { return -6; }
        let n: i64 = tar_into(&P4, dest);
        fs_rm(&P4);
        return n;
    }
    if str_ends_with(src, ".tar.xz") == 1 {
        pj3(&P4, src, ".", "dtar");
        if run_xzdec(src, &P4) != 0 { return -7; }
        let n: i64 = tar_into(&P4, dest);
        fs_rm(&P4);
        return n;
    }
    if str_ends_with(src, ".tar.zst") == 1 { return -4; }
    if str_ends_with(src, ".tzst") == 1 { return -4; }
    if str_ends_with(src, ".tar.bz2") == 1 { return -5; }
    return -1;
}

fn unpack_err_msg(r: i64, dst: i64) -> i64 {
    if r == -4 { pj(&FLD, "载荷是 zstd 压缩，本机不支持（可先 zstd -dc 转 .tar）", ""); }
    else if r == -5 { pj(&FLD, "载荷是 bzip2 压缩，本机不支持（可先 bzip2 -dc 转 .tar）", ""); }
    else if r == -6 { pj(&FLD, "gzip 载荷超过 4MB 解压缓冲上限", ""); }
    else if r == -7 { pj(&FLD, "xz 解压失败（xzdec 缺失或数据损坏）", ""); }
    else if r == -2 { pj(&FLD, "目标目录进不去", ""); }
    else { pj(&FLD, "未知的载荷格式", ""); }
    bad(&FLD);
    return 0;
}

# ---------- 架构 ----------

fn native_arch(dst: i64) -> i64 {
    uname_machine(dst);
    return 0;
}

# 归一化 deb/pkg 的 arch 字符串
fn arch_norm(s: i64, dst: i64) -> i64 {
    if s == 0 { store8(dst, 0); return 0; }
    if streq(s, "amd64") == 1 { pj(dst, "x86_64", ""); return 0; }
    if streq(s, "x86_64") == 1 { pj(dst, "x86_64", ""); return 0; }
    if streq(s, "arm64") == 1 { pj(dst, "aarch64", ""); return 0; }
    if streq(s, "aarch64") == 1 { pj(dst, "aarch64", ""); return 0; }
    if streq(s, "all") == 1 { store8(dst, 0); return 0; }
    if streq(s, "any") == 1 { store8(dst, 0); return 0; }
    if strlen(s) == 0 { store8(dst, 0); return 0; }
    pj(dst, "?", "");
    return 0;
}

# ---------- 索引 ----------

# 在一张 tsv 里找第一列 == name 的行，返回整行（\t 分隔，无换行）或 0
fn tsv_find(path: i64, name: i64) -> i64 {
    let n: i64 = read_all(path, &TB, 32768);
    if n <= 0 { return 0; }
    let p: i64 = 0;
    let nl: i64 = strlen(name);
    while p < n {
        let m: i64 = 1;
        let k: i64 = 0;
        while k < nl {
            if load8(&TB + p + k) != load8(name + k) { m = 0; }
            k = k + 1;
        }
        if m == 1 && (load8(&TB + p + nl) == 9 || load8(&TB + p + nl) == 10) {
            return &TB + p;
        }
        while p < n && load8(&TB + p) != 10 { p = p + 1; }
        p = p + 1;
    }
    return 0;
}

# 按第一列过滤掉 name 的行，写回原文件
fn tsv_drop(path: i64, name: i64) -> i64 {
    let n: i64 = read_all(path, &TB, 32768);
    if n <= 0 { return 0; }
    let nl: i64 = strlen(name);
    let o: i64 = 0;
    let p: i64 = 0;
    while p < n {
        let ls: i64 = p;
        while p < n && load8(&TB + p) != 10 { p = p + 1; }
        let le: i64 = p;
        let m: i64 = 1;
        let k: i64 = 0;
        while k < nl {
            if load8(&TB + ls + k) != load8(name + k) { m = 0; }
            k = k + 1;
        }
        if m == 1 && (load8(&TB + ls + nl) == 9 || load8(&TB + ls + nl) == 10) { m = 0; } else { m = 1; }
        if m == 1 {
            let q: i64 = ls;
            while q < le { store8(&TL + o, load8(&TB + q)); o = o + 1; q = q + 1; }
            if le < n { store8(&TL + o, 10); o = o + 1; }
        }
        p = p + 1;
    }
    store8(&TL + o, 0);
    return write_all(path, &TL);
}

# ---------- 目录/文件遍历 ----------

fn join_at(depth: i64, a: i64, b: i64) -> i64 {
    let base: i64 = &JPOOL + (depth & 7) * 1024;
    let n: i64 = pj(base, a, "/");
    pj(base + n, b, "");
    return base;
}

fn join_dup(a: i64, b: i64) -> i64 {
    return str_dup(join_at(1, a, b));
}

# 递归收集 root 下所有普通文件的绝对路径到 outv（显式栈，避免 mo 的递归缓冲冲突）
fn walk_files(root: i64, outv: i64) -> i64 {
    let stack: i64 = vec_new();
    vec_push(stack, str_dup(root));
    while vec_len(stack) > 0 {
        let cur: i64 = vec_pop(stack);
        let v: i64 = dir_list(cur);
        if v >= 0 {
            let i: i64 = 0;
            while i < vec_len(v) {
                let nm: i64 = vec_get(v, i);
                let q: i64 = join_dup(cur, nm);
                if is_dir(q) == 1 { vec_push(stack, q); } else { vec_push(outv, q); }
                i = i + 1;
            }
        }
    }
    return vec_len(outv);
}

fn rm_tree_d(p: i64, depth: i64) -> i64 {
    if is_dir(p) == 1 {
            let v: i64 = dir_list(p);
            if v >= 0 {
            let i: i64 = 0;
            while i < vec_len(v) {
                let q: i64 = join_at(depth, p, vec_get(v, i));
                rm_tree_d(q, depth + 1);
                i = i + 1;
            }
        }
        syscall(84, p, 0, 0, 0, 0, 0);      # rmdir
    } else {
        syscall(87, p, 0, 0, 0, 0, 0);      # unlink
    }
    return 0;
}

fn rm_tree(p: i64) -> i64 { return rm_tree_d(p, 0); }

# 删掉已安装载荷里的这些文件（按 tmp/<rel> 的相对路径映射回 root/<rel>）
fn remove_payload(tmp_root: i64, dst_root: i64) -> i64 {
    let tl: i64 = strlen(tmp_root);
    let files: i64 = vec_new();
    walk_files(tmp_root, files);
    let i: i64 = 0;
    let removed: i64 = 0;
    while i < vec_len(files) {
        let f: i64 = vec_get(files, i);
        let rel: i64 = f + tl;
        if load8(rel) == 47 { rel = rel + 1; }
        pj(&P1, dst_root, "/");
        let n: i64 = strlen(&P1);
        pj(&P1 + n, rel, "");
        if syscall(87, &P1, 0, 0, 0, 0, 0) == 0 { removed = removed + 1; }
        i = i + 1;
    }
    return removed;
}

# 以下缓冲专用于子命令（与上面的解析缓冲分开，避免互相覆盖）
var SRCB: [1024] byte = 0;
var PKG: [256] byte = 0;
var VER: [256] byte = 0;
var ARC: [64] byte = 0;
var DEP: [1024] byte = 0;
var NAT: [64] byte = 0;
var HB: [8] byte = 0;
var DDT: [256] byte = 0;
var GP: [512] byte = 0;
var JPOOL: [8192] byte = 0;
var GA: [64] byte = 0;
var GB: [512] byte = 0;
var GC: [512] byte = 0;
var GD: [512] byte = 0;
var DDIR: [512] byte = 0;

fn path_deb_status(dst: i64) -> i64 { pj3(dst, &ROOT, "/deb/", "status.tsv"); return dst; }
fn path_deb_index(dst: i64) -> i64 { pj3(dst, &ROOT, "/deb/", "index.tsv"); return dst; }
fn path_apk_index(dst: i64) -> i64 { pj3(dst, &ROOT, "/apk/", "index.tsv"); return dst; }
fn path_deb_root(dst: i64) -> i64 { pj3(dst, &ROOT, "/deb/", "root"); return dst; }
fn path_apk_root(dst: i64) -> i64 { pj3(dst, &ROOT, "/apk/", "root"); return dst; }
fn path_glibc(dst: i64, a: i64) -> i64 {
    let n: i64 = pj(dst, &ROOT, "/glibc/");
    pj(dst + n, a, "");
    return dst;
}

fn basename_of(s: i64, dst: i64) -> i64 {
    let l: i64 = strlen(s);
    let k: i64 = 0;
    let i: i64 = 0;
    while i < l {
        if load8(s + i) == 47 { k = i + 1; }
        i = i + 1;
    }
    pj(dst, s + k, "");
    return 0;
}

fn pr_col(ls: i64, le: i64, w: i64) -> i64 {
    let n: i64 = 0;
    let q: i64 = ls;
    while q < le { store8(&P2 + n, load8(&TB + q)); n = n + 1; q = q + 1; }
    store8(&P2 + n, 0);
    pad(&P4, &P2, w);
    print(&P4);
    return 0;
}

fn print_row(line: i64) -> i64 {
    let p: i64 = line;
    while load8(p) != 0 && load8(p) != 10 {
        let le: i64 = p;
        while load8(le) != 0 && load8(le) != 9 && load8(le) != 10 { le = le + 1; }
        print(&HB[0] == 0 ? "" : "");   # 占位，无输出
        p = le;
        if load8(p) == 9 { p = p + 1; }
    }
    return 0;
}

fn list_tsv(path: i64) -> i64 {
    let n: i64 = read_all(path, &TB, 32768);
    if n <= 0 { print("（无）\n"); return 0; }
    pad(&P4, "包名", 24); print(&P4);
    pad(&P4, "版本", 14); print(&P4);
    pad(&P4, "架构", 8); print(&P4); print_nl();
    let p: i64 = 0;
    while p < n {
        let le: i64 = p;
        while le < n && load8(&TB + le) != 10 { le = le + 1; }
        let c1s: i64 = p;
        let c1e: i64 = c1s;
        while c1e < le && load8(&TB + c1e) != 9 { c1e = c1e + 1; }
        let c2s: i64 = c1e + 1;
        let c2e: i64 = c2s;
        while c2e < le && load8(&TB + c2e) != 9 { c2e = c2e + 1; }
        let c3s: i64 = c2e + 1;
        let c3e: i64 = c3s;
        while c3e < le && load8(&TB + c3e) != 9 { c3e = c3e + 1; }
        pr_col(c1s, c1e, 24);
        pr_col(c2s, c2e, 14);
        pr_col(c3s, c3e, 8);
        print_nl();
        p = le + 1;
    }
    return 0;
}

fn row_col(line: i64, idx: i64, dst: i64) -> i64 {
    let p: i64 = line;
    let c: i64 = 0;
    let run: i64 = 1;
    while run == 1 {
        let le: i64 = p;
        while load8(le) != 0 && load8(le) != 9 && load8(le) != 10 { le = le + 1; }
        if c == idx {
            let n: i64 = 0;
            let q: i64 = p;
            while q < le { store8(dst + n, load8(q)); n = n + 1; q = q + 1; }
            store8(dst + n, 0);
            return n;
        }
        if load8(le) == 9 { p = le + 1; c = c + 1; }
        else { run = 0; }
    }
    store8(dst, 0);
    return 0;
}

# ---------- deb ----------

fn deb_check_depends(dep: i64) -> i64 {
    if load8(dep) == 0 { return 0; }
    let miss: i64 = vec_new();
    let p: i64 = 0;
    let n: i64 = 0;
    let run: i64 = 1;
    while run == 1 {
        let c: i64 = load8(dep + p);
        if c == 0 {
            run = 0;
        }
        let flush: i64 = 0;
        if c == 0 || c == 44 { flush = 1; }        # ',' 结束一项
        if c == 40 { flush = 2; }                  # '(' 起版本约束，整段跳过
        if flush == 2 {
            while load8(dep + p) != 0 && load8(dep + p) != 41 { p = p + 1; }
            n = 0;
        } else if flush == 1 {
            if n > 0 {
                store8(&DDT + n, 0);
                let skip: i64 = 0;
                if streq(&DDT, "libc6") == 1 { skip = 1; }
                if streq(&DDT, "libc-bin") == 1 { skip = 1; }
                if streq(&DDT, "libgcc-s1") == 1 { skip = 1; }
                if streq(&DDT, "libstdc++6") == 1 { skip = 1; }
                if streq(&DDT, "base-files") == 1 { skip = 1; }
                if streq(&DDT, "dpkg") == 1 { skip = 1; }
                if skip == 0 {
                    let sp: i64 = path_deb_status(&P1);
                    if tsv_find(sp, &DDT) == 0 { vec_push(miss, str_dup(&DDT)); }
                }
                n = 0;
            }
        } else {
            if c != 32 && c != 9 && c != 124 { store8(&DDT + n, c); n = n + 1; }
            p = p + 1;
        }
        if flush == 1 { p = p + 1; }
        if flush == 2 { p = p + 1; }
    }
    if vec_len(miss) > 0 {
        print("\033[33m"); print("warn "); print("\033[0m"); print("未满足的 deb 依赖：");
        let i: i64 = 0;
        while i < vec_len(miss) {
            print(" "); print(vec_get(miss, i));
            i = i + 1;
        }
        print("（已解包，运行前需补齐）\n");
    }
    return 0;
}

fn deb_install(src: i64) -> i64 {
    if fs_file_exists(src) != 1 {
        pj3(&FLD, "找不到 .deb：", src, "");
        bad(&FLD);
        return 1;
    }
    let ars: i64 = ar_scan(src);
    if ars != 0 {
        bad("不是有效的 .deb（ar 容器解析失败）");
        return 1;
    }

    pj(&P1, "/tmp/mo-compat-", "");
    strcat_i64(&P1, syscall(39, 0, 0, 0, 0, 0, 0));
    rm_tree(&P1);
    fs_mkdir_p(&P1);

    # control
    pj3(&P2, &P1, "/", &ANAME_C);
    pj3(&P3, &P1, "/", "control");
    fs_mkdir_p(&P3);
    let axx: i64 = ar_extract(src, ARC_OFF, ARC_LEN, &P2);
    if axx != 0 {
        bad("control.tar 抽取失败");
        rm_tree(&P1);
        return 1;
    }
    let u: i64 = unpack_any(&P2, &P3);
    if u < 0 { unpack_err_msg(u, &P3); rm_tree(&P1); return 1; }

    pj3(&P4, &P3, "/", "control");
    let cn: i64 = read_all(&P4, &TL, 32768);
    if cn <= 0 {
        bad("control 文件缺失");
        rm_tree(&P1);
        return 1;
    }
    ctl_field(&TL, "Package:", &PKG);
    ctl_field(&TL, "Version:", &VER);
    ctl_field(&TL, "Architecture:", &ARC);
    ctl_field(&TL, "Depends:", &DEP);

    arch_norm(&ARC, &P2);
    native_arch(&NAT);
    if strlen(&P2) > 0 {
        if strlen(&P2) == 1 && load8(&P2) == 63 {
            pj(&FLD, "deb 声明架构 ", &ARC);
            strcat(&FLD, "，未识别，按当前 ");
            strcat(&FLD, &NAT);
            strcat(&FLD, " 尝试");
            warn(&FLD);
        } else if streq(&P2, &NAT) != 1 {
            pj(&FLD, "deb 架构是 ", &ARC);
            strcat(&FLD, "，当前是 ");
            strcat(&FLD, &NAT);
            strcat(&FLD, "，拒绝安装");
            bad(&FLD);
            rm_tree(&P1);
            return 1;
        }
    }

    # data
    pj3(&P2, &P1, "/", &ANAME_D);
    sub(&P3, "/deb/root");
    fs_mkdir_p(&P3);
    if ar_extract(src, ARD_OFF, ARD_LEN, &P2) != 0 {
        bad("data.tar 抽取失败");
        rm_tree(&P1);
        return 1;
    }
    let w: i64 = unpack_any(&P2, &P3);
    if w < 0 { unpack_err_msg(w, &P3); rm_tree(&P1); return 1; }

    # 索引
    sub(&P2, "/deb");
    fs_mkdir_p(&P2);
    if strlen(&PKG) == 0 { basename_of(src, &PKG); }
    if strlen(&VER) == 0 { pj(&VER, "compat", ""); }
    pj(&P4, &PKG, "\t");
    pj(&P4 + strlen(&P4), &VER, "\t");
    pj(&P4 + strlen(&P4), src, "\n");
    append_line(path_deb_index(&P3), &P4);

    pj(&P4, &PKG, "\t");
    pj(&P4 + strlen(&P4), &VER, "\t");
    if strlen(&ARC) == 0 { pj(&P4 + strlen(&P4), "?", "\t"); }
    else { pj(&P4 + strlen(&P4), &ARC, "\t"); }
    pj(&P4 + strlen(&P4), src, "\n");
    append_line(path_deb_status(&P3), &P4);

    deb_check_depends(&DEP);

    pj(&FLD, "deb 兼容安装：", &PKG);
    if strlen(&ARC) > 0 { strcat(&FLD, " ("); strcat(&FLD, &ARC); strcat(&FLD, ")"); }
    strcat(&FLD, " → ");
    sub(&P2, "/deb/root");
    strcat(&FLD, &P2);
    ok(&FLD);
    warn("deb 二进制需 glibc 兼容运行库：motoko compat glibc run <二进制>");
    rm_tree(&P1);
    return 0;
}

fn deb_list() -> i64 {
    return list_tsv(path_deb_status(&P1));
}

fn deb_info(name: i64) -> i64 {
    let row: i64 = tsv_find(path_deb_status(&P1), name);
    if row == 0 {
        pj3(&FLD, "未安装（deb 兼容域）：", name, "");
        bad(&FLD);
        return 1;
    }
    row_col(row, 0, &P2); print("名称: "); print(&P2); print_nl();
    row_col(row, 1, &P2); print("版本: "); print(&P2); print_nl();
    row_col(row, 2, &P2); print("架构: "); print(&P2); print_nl();
    row_col(row, 3, &P2); print("来源: "); print(&P2); print_nl();
    return 0;
}

fn deb_remove(name: i64) -> i64 {
    let row: i64 = tsv_find(path_deb_status(&P1), name);
    if row == 0 {
        pj3(&FLD, "未安装（deb 兼容域）：", name, "");
        bad(&FLD);
        return 1;
    }
    row_col(row, 3, &SRCB);
    if fs_file_exists(&SRCB) != 1 {
        pj3(&FLD, "源 deb 已不存在，无法精确卸载：", &SRCB, "");
        bad(&FLD);
        return 1;
    }
    if ar_scan(&SRCB) != 0 {
        bad("无法解析 deb");
        return 1;
    }
    pj(&P1, "/tmp/mo-rm-", "");
    strcat_i64(&P1, syscall(39, 0, 0, 0, 0, 0, 0));
    rm_tree(&P1);
    fs_mkdir_p(&P1);
    pj3(&P2, &P1, "/", &ANAME_D);
    if ar_extract(&SRCB, ARD_OFF, ARD_LEN, &P2) != 0 {
        bad("无法抽取 deb 载荷");
        rm_tree(&P1);
        return 1;
    }
    pj3(&P3, &P1, "/", "rm");
    let r: i64 = unpack_any(&P2, &P3);
    if r < 0 { unpack_err_msg(r, &P3); rm_tree(&P1); return 1; }
    sub(&P4, "/deb/root");
    let removed: i64 = remove_payload(&P3, &P4);
    rm_tree(&P1);
    tsv_drop(path_deb_status(&P2), name);
    tsv_drop(path_deb_index(&P2), name);
    pj3(&FLD, "已移除 deb 兼容包：", name, "");
    ok(&FLD);
    print("  删除文件: "); print_i64(removed); print_nl();
    return 0;
}

# ---------- glibc ----------

fn glibc_arch(dst: i64) -> i64 {
    native_arch(dst);
    if streq(dst, "x86_64") == 1 { return 0; }
    if streq(dst, "aarch64") == 1 { return 0; }
    pj(dst, "", "");
    return -1;
}

fn glibc_libdir(dst: i64) -> i64 {
    if glibc_arch(&GA) != 0 { store8(dst, 0); return -1; }
    let n: i64 = pj(dst, &ROOT, "/glibc/");
    n = n + pj(dst + n, &GA, "/usr/lib/");
    n = n + pj(dst + n, &GA, "-linux-gnu");
    return 0;
}

fn glibc_loader(dst: i64) -> i64 {
    if glibc_libdir(&GP) != 0 { store8(dst, 0); return -1; }
    native_arch(&GA);
    pj(dst, &GP, "/");
    if streq(&GA, "x86_64") == 1 { strcat(dst, "ld-linux-x86-64.so.2"); }
    else if streq(&GA, "aarch64") == 1 { strcat(dst, "ld-linux-aarch64.so.1"); }
    else { store8(dst, 0); return -1; }
    return 0;
}

fn glibc_exec(bin: i64, argstart: i64) -> i64 {
    if fs_file_exists(bin) != 1 {
        pj3(&FLD, "找不到二进制：", bin, "");
        bad(&FLD);
        return 1;
    }
    # shebang 脚本不能给 loader 跑，交回 msh/bash
    let fd: i64 = fopen(bin, 0, 0);
    let two: i64 = 0;
    if fd >= 0 {
        if fread(fd, &HB, 2) == 2 { two = 1; }
        fclose(fd);
    }
    if two == 1 && load8(&HB) == 35 && load8(&HB + 1) == 33 {
        AV[0] = "/bin/bash"; AV[1] = bin;
        let k: i64 = argstart;
        let i: i64 = 2;
        while k < argc() && i < 15 { AV[i] = argv(k); i = i + 1; k = k + 1; }
        AV[i] = 0;
        sh_execve(AV[0], &AV, sh_envp());
        return 127;
    }
    if glibc_loader(&P1) != 0 || fs_file_exists(&P1) != 1 {
        pj3(&FLD, "glibc 运行库缺失：", &P1, "");
        bad(&FLD);
        return 1;
    }
    glibc_libdir(&P2);
    AV[0] = &P1;
    AV[1] = "--library-path";
    AV[2] = &P2;
    AV[3] = bin;
    let k2: i64 = argstart;
    let i2: i64 = 4;
    while k2 < argc() && i2 < 15 { AV[i2] = argv(k2); i2 = i2 + 1; k2 = k2 + 1; }
    AV[i2] = 0;
    sh_execve(AV[0], &AV, sh_envp());
    return 127;
}

fn glibc_status() -> i64 {
    print("\033[1m"); print("glibc 兼容运行库"); print("\033[0m"); print_nl();
    let ar: i64 = glibc_arch(&GA);
    print("  架构     : ");
    if ar != 0 { print("不支持"); } else { print(&GA); }
    print_nl();
    glibc_libdir(&GD);
    pj(&GB, &ROOT, "/glibc/");
    if ar == 0 { strcat(&GB, &GA); }
    print("  根目录   : "); print(&GB); print_nl();
    glibc_loader(&GC);
    print("  loader   : "); print(&GC); print_nl();
    if fs_file_exists(&GC) == 1 {
        ok("loader 存在");
        # 库文件数：数 usr/GD/<GA>-linux-gnu 下普通文件
        let v: i64 = dir_list(&GD);
        print("  库文件   : ");
        if v >= 0 { print_i64(vec_len(v)); } else { print("0"); }
        print(" 个");
        print_nl();
    } else {
        bad("glibc loader 缺失");
    }
    print("  用法     : motoko compat glibc run <二进制> [参数]\n");
    print("            motoko compat deb run <命令> [参数]（自动走 glibc loader）\n");
    return 0;
}

fn glibc_selftest() -> i64 {
    if glibc_arch(&GA) != 0 { bad("不支持的架构"); return 1; }
    pj(&GC, &ROOT, "/glibc/");
    strcat(&GC, &GA);
    if streq(&GA, "x86_64") == 1 { pj3(&GB, &GC, "/bin/", "glibc-hello"); }
    else { pj3(&GB, &GC, "/bin/", "glibc-printf"); }
    if fs_file_exists(&GB) != 1 || sh_is_exec(&GB) != 1 {
        pj3(&FLD, "自检程序缺失：", &GB, "");
        bad(&FLD);
        return 1;
    }
    print("glibc selftest ("); print(&GA); print(")："); print(&GB); print_nl();
    return glibc_exec(&GB, argc());
}

# ---------- deb run ----------

fn deb_find_bin(name: i64, dst: i64) -> i64 {
    if strchr(name, 47) >= 0 {
        if fs_file_exists(name) == 1 && sh_is_exec(name) == 1 { pj(dst, name, ""); return 0; }
    }
    sub(&P1, "/deb/root/usr/bin/");
    pj3(dst, &P1, name, "");
    if sh_is_exec(dst) == 1 { return 0; }
    sub(&P1, "/deb/root/usr/sbin/");
    pj3(dst, &P1, name, "");
    if sh_is_exec(dst) == 1 { return 0; }
    sub(&P1, "/deb/root/bin/");
    pj3(dst, &P1, name, "");
    if sh_is_exec(dst) == 1 { return 0; }
    sub(&P1, "/deb/root/sbin/");
    pj3(dst, &P1, name, "");
    if sh_is_exec(dst) == 1 { return 0; }
    return -1;
}

# ---------- apk ----------

fn apk_unpack(src: i64, dest: i64) -> i64 {
    pj3(&P4, src, ".", "dtar");
    let g: i64 = gunzip_file(src, &P4);
    if g < 0 { return -6; }
    let n: i64 = tar_into(&P4, dest);
    fs_rm(&P4);
    return n;
}

fn apk_install(src: i64) -> i64 {
    if fs_file_exists(src) != 1 {
        pj3(&FLD, "找不到 .apk：", src, "");
        bad(&FLD);
        return 1;
    }
    sub(&P3, "/apk/root");
    fs_mkdir_p(&P3);
    let n: i64 = apk_unpack(src, &P3);
    if n < 0 {
        if n == -6 { bad("apk 载荷超过 4MB 解压缓冲上限"); } else { bad("不是有效的 .apk"); }
        return 1;
    }
    # .PKGINFO 已随载荷落地，直接读
    pj3(&P4, &P3, "/", ".PKGINFO");
    let pn: i64 = read_all(&P4, &TL, 32768);
    store8(&VER, 0);
    store8(&ARC, 0);
    store8(&PKG, 0);
    if pn > 0 {
        ctl_field(&TL, "pkgver=", &VER);
        ctl_field(&TL, "arch=", &ARC);
        ctl_field(&TL, "pkgname=", &PKG);
    }
    # .PKGINFO 是元数据，不是载荷，装完删掉
    syscall(87, &P4, 0, 0, 0, 0, 0);
    if strlen(&PKG) == 0 { basename_of(src, &PKG); }
    sub(&P2, "/apk");
    fs_mkdir_p(&P2);
    pj(&P4, &PKG, "\t");
    if strlen(&VER) == 0 { pj(&P4 + strlen(&P4), "compat", "\t"); }
    else { pj(&P4 + strlen(&P4), &VER, "\t"); }
    if strlen(&ARC) == 0 { pj(&P4 + strlen(&P4), "?", "\t"); }
    else { pj(&P4 + strlen(&P4), &ARC, "\t"); }
    pj(&P4 + strlen(&P4), src, "\n");
    append_line(path_apk_index(&P2), &P4);
    pj3(&FLD, "apk 兼容安装：", &PKG, "");
    strcat(&FLD, " → ");
    sub(&P2, "/apk/root");
    strcat(&FLD, &P2);
    ok(&FLD);
    return 0;
}

fn apk_list() -> i64 {
    return list_tsv(path_apk_index(&P1));
}

fn apk_info(name: i64) -> i64 {
    let row: i64 = tsv_find(path_apk_index(&P1), name);
    if row == 0 {
        pj3(&FLD, "未安装（apk 兼容域）：", name, "");
        bad(&FLD);
        return 1;
    }
    row_col(row, 0, &P2); print("名称: "); print(&P2); print_nl();
    row_col(row, 1, &P2); print("版本: "); print(&P2); print_nl();
    row_col(row, 2, &P2); print("架构: "); print(&P2); print_nl();
    row_col(row, 3, &P2); print("来源: "); print(&P2); print_nl();
    return 0;
}

fn apk_remove(name: i64) -> i64 {
    let row: i64 = tsv_find(path_apk_index(&P1), name);
    if row == 0 {
        pj3(&FLD, "未安装（apk 兼容域）：", name, "");
        bad(&FLD);
        return 1;
    }
    row_col(row, 3, &SRCB);
    if fs_file_exists(&SRCB) != 1 {
        pj3(&FLD, "源 apk 已不存在，无法精确卸载：", &SRCB, "");
        bad(&FLD);
        return 1;
    }
    pj(&P1, "/tmp/mo-rm-", "");
    strcat_i64(&P1, syscall(39, 0, 0, 0, 0, 0, 0));
    rm_tree(&P1);
    fs_mkdir_p(&P1);
    let r: i64 = apk_unpack(&SRCB, &P1);
    if r < 0 { bad("无法展开 apk"); rm_tree(&P1); return 1; }
    sub(&P4, "/apk/root");
    let removed: i64 = remove_payload(&P1, &P4);
    rm_tree(&P1);
    tsv_drop(path_apk_index(&P2), name);
    pj3(&FLD, "已移除 apk 兼容包：", name, "");
    ok(&FLD);
    print("  删除文件: "); print_i64(removed); print_nl();
    return 0;
}

# ---------- status / path ----------

fn cmd_status() -> i64 {
    print("\033[1m"); print("Motoko 兼容层"); print("\033[0m"); print_nl();
    sub(&P1, "/deb/root");
    print("  Ubuntu / Debian : deb 文件安装域 "); print(&P1); print_nl();
    sub(&P1, "/apk/root");
    print("  Alpine          : apk 文件安装域 "); print(&P1); print_nl();
    print("  glibc 运行库    : ");
    if glibc_arch(&GA) != 0 { print("不支持"); } else {
        pj(&GB, &ROOT, "/glibc/"); strcat(&GB, &GA);
        print(&GB); print("（"); print(&GA); print("）");
    }
    print_nl();
    print("  规则            : 兼容层只加载外部格式，不改变 /etc/os-release、msh、motoko pkg\n");
    print("  命令            : motoko compat deb install <file.deb|目录>\n");
    print("                    motoko compat deb run <命令> [参数]\n");
    print("                    motoko compat glibc run <二进制> [参数]\n");
    print("                    motoko compat glibc status|selftest\n");
    print("                    motoko compat apk install <file.apk>\n");
    print("                    motoko compat path [deb|apk|glibc]\n");
    return 0;
}

fn cmd_path(which: i64) -> i64 {
    if streq(which, "deb") == 1 || streq(which, "all") == 1 {
        pj3(&GB, &ROOT, "/deb/root/", "usr/bin");
        pj3(&GC, &ROOT, "/deb/root/", "usr/sbin");
        pj3(&GD, &ROOT, "/deb/root/", "bin");
        print(&GB); print(":"); print(&GC); print(":"); print(&GD); print(":");
        pj3(&GD, &ROOT, "/deb/root/", "sbin");
        print(&GD);
    }
    if streq(which, "apk") == 1 || streq(which, "all") == 1 {
        if streq(which, "all") == 1 { print(":"); }
        pj3(&GB, &ROOT, "/apk/root/", "usr/bin");
        pj3(&GC, &ROOT, "/apk/root/", "usr/sbin");
        pj3(&GD, &ROOT, "/apk/root/", "bin");
        print(&GB); print(":"); print(&GC); print(":"); print(&GD); print(":");
        pj3(&GD, &ROOT, "/apk/root/", "sbin");
        print(&GD);
    }
    if streq(which, "glibc") == 1 {
        if glibc_arch(&GA) == 0 { pj(&GD, &ROOT, "/glibc/"); strcat(&GD, &GA); print(&GD); }
    }
    print_nl();
    return 0;
}

fn cmd_help() -> i64 {
    print("motoko compat — 外部格式兼容层（不改变 Motoko 系统身份）\n");
    print("  motoko compat status                         查看兼容层与路径\n");
    print("  motoko compat path [deb|apk|glibc|all]       输出兼容 PATH\n");
    print("  motoko compat deb install <file.deb|目录>    安装 deb 到 /opt/compat/deb/root\n");
    print("  motoko compat deb list                       列出 deb\n");
    print("  motoko compat deb info <包>                  查看 deb\n");
    print("  motoko compat deb remove <包>                移除 deb\n");
    print("  motoko compat deb run <命令> [参数]          用 root 内命令或 glibc loader 运行\n");
    print("  motoko compat apk install <file.apk>         安装 apk 到 /opt/compat/apk/root\n");
    print("  motoko compat apk list [包]                  列出 apk\n");
    print("  motoko compat apk info <包>                  查看 apk\n");
    print("  motoko compat apk remove <包>                移除 apk\n");
    print("  motoko compat glibc status                   查看 glibc 运行库\n");
    print("  motoko compat glibc selftest                 运行 glibc 自检\n");
    print("  motoko compat glibc run <二进制> [参数]      用对应架构 loader 运行 glibc ELF\n");
    return 0;
}

# 目录里的 .deb 批量安装
fn deb_install_dir(dir: i64) -> i64 {
    let v: i64 = dir_list(dir);
    let okn: i64 = 0;
    let failn: i64 = 0;
    if v >= 0 {
        let i: i64 = 0;
        while i < vec_len(v) {
            let nm: i64 = vec_get(v, i);
            if str_ends_with(nm, ".deb") == 1 {
                let q: i64 = join_dup(dir, nm);
                if deb_install(q) == 0 { okn = okn + 1; } else { failn = failn + 1; }
                i = i + 1;
            } else { i = i + 1; }
        }
    } else {
        pj3(&FLD, "目录打不开：", dir, "");
        bad(&FLD);
        return 1;
    }
    print("deb 批量安装：成功 "); print_i64(okn);
    print("，失败 "); print_i64(failn); print_nl();
    if failn > 0 { return 1; }
    return 0;
}

fn dispatch_deb() -> i64 {
    let sub_cmd: i64 = argv(2);
    if sub_cmd == 0 || streq(sub_cmd, "list") == 1 { return deb_list(); }
    if streq(sub_cmd, "install") == 1 {
        if argc() < 4 { print("用法：motoko compat deb install <.deb|目录> [...]\n"); return 1; }
        let i: i64 = 3;
        let okn: i64 = 0;
        let failn: i64 = 0;
        while i < argc() {
            let f: i64 = argv(i);
            if is_dir(f) == 1 { if deb_install_dir(f) == 0 { okn = okn + 1; } else { failn = failn + 1; } }
            else { if deb_install(f) == 0 { okn = okn + 1; } else { failn = failn + 1; } }
            i = i + 1;
        }
        if argc() > 4 { print("deb 批量安装：成功 "); print_i64(okn); print("，失败 "); print_i64(failn); print_nl(); }
        if failn > 0 { return 1; }
        return 0;
    }
    if streq(sub_cmd, "info") == 1 || streq(sub_cmd, "status") == 1 {
        if argc() < 4 { print("用法：motoko compat deb info <包名>\n"); return 1; }
        return deb_info(argv(3));
    }
    if streq(sub_cmd, "remove") == 1 || streq(sub_cmd, "uninstall") == 1 || streq(sub_cmd, "purge") == 1 {
        if argc() < 4 { print("用法：motoko compat deb remove <包名>\n"); return 1; }
        return deb_remove(argv(3));
    }
    if streq(sub_cmd, "run") == 1 || streq(sub_cmd, "exec") == 1 {
        if argc() < 4 { print("用法：motoko compat deb run <命令|二进制> [参数...]\n"); return 1; }
        let bin: i64 = 0;
        if deb_find_bin(argv(3), &SRCB) != 0 {
            pj3(&FLD, "deb 兼容域找不到命令：", argv(3), "");
            bad(&FLD);
            return 1;
        }
        return glibc_exec(&SRCB, 4);
    }
    if streq(sub_cmd, "path") == 1 { return cmd_path("deb"); }
    print("用法：motoko compat deb install|run|info|remove|list|path\n");
    return 1;
}

fn dispatch_apk() -> i64 {
    let sub_cmd: i64 = argv(2);
    if sub_cmd == 0 || streq(sub_cmd, "list") == 1 {
        if argc() > 3 { return apk_info(argv(3)); }
        return apk_list();
    }
    if streq(sub_cmd, "install") == 1 || streq(sub_cmd, "add") == 1 {
        if argc() < 4 { print("用法：motoko compat apk install <.apk>\n"); return 1; }
        let i: i64 = 3;
        let rc: i64 = 0;
        while i < argc() { if apk_install(argv(i)) != 0 { rc = 1; } i = i + 1; }
        return rc;
    }
    if streq(sub_cmd, "info") == 1 {
        if argc() < 4 { print("用法：motoko compat apk info <包名>\n"); return 1; }
        return apk_info(argv(3));
    }
    if streq(sub_cmd, "remove") == 1 || streq(sub_cmd, "del") == 1 || streq(sub_cmd, "uninstall") == 1 {
        if argc() < 4 { print("用法：motoko compat apk remove <包名>\n"); return 1; }
        return apk_remove(argv(3));
    }
    if streq(sub_cmd, "path") == 1 { return cmd_path("apk"); }
    print("用法：motoko compat apk install|list|info|remove|path\n");
    return 1;
}

fn glibc_info_line() -> i64 {
    if glibc_arch(&GA) != 0 { print("未启用"); print_nl(); return 0; }
    glibc_loader(&GC);
    if fs_file_exists(&GC) != 1 || sh_is_exec(&GC) != 1 { print("未启用"); print_nl(); return 0; }
    print("已启用（"); print(&GA); print("）"); print_nl();
    return 0;
}

fn dispatch_glibc() -> i64 {
    let sub_cmd: i64 = argv(2);
    if sub_cmd == 0 || streq(sub_cmd, "status") == 1 { return glibc_status(); }
    if streq(sub_cmd, "run") == 1 {
        if argc() < 4 { print("用法：motoko compat glibc run <二进制> [参数...]\n"); return 1; }
        return glibc_exec(argv(3), 4);
    }
    if streq(sub_cmd, "selftest") == 1 { return glibc_selftest(); }
    if streq(sub_cmd, "path") == 1 { return cmd_path("glibc"); }
    # 单行摘要，给 bash 前端 cmd_info 用（避免它自己拼路径）
    if streq(sub_cmd, "info") == 1 { return glibc_info_line(); }
    print("用法：motoko compat glibc status|run|selftest|path\n");
    return 1;
}

fn main() -> i64 {
    if heap_ready() == 0 { heap_init(); }
    init_root();
    if argc() < 2 { return cmd_help(); }
    let a: i64 = argv(1);
    if streq(a, "status") == 1 { return cmd_status(); }
    if streq(a, "path") == 1 { if argc() > 2 { return cmd_path(argv(2)); } return cmd_path("all"); }
    if streq(a, "deb") == 1 { return dispatch_deb(); }
    if streq(a, "apk") == 1 { return dispatch_apk(); }
    if streq(a, "glibc") == 1 { return dispatch_glibc(); }
    if streq(a, "help") == 1 || streq(a, "--help") == 1 || streq(a, "-h") == 1 { return cmd_help(); }
    print("\033[31m"); print("bad "); print("\033[0m"); print("未知 compat 子命令："); print(a); print("\n");
    print("用法：motoko compat status|deb|apk|glibc|path\n");
    return 1;
}
