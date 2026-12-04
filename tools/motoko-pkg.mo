# motoko-pkg —— Motoko LTS 原生包管理（墨语言实现，第一刀：list / remove）
#
# 只走 syscall：openat / read / write / unlinkat。不 fork、不调 awk/tar。
#
#   motoko-pkg list [--root R]
#   motoko-pkg remove <name> [--root R]
#
# 数据库 /var/lib/motoko/native.tsv，每行 name<TAB>version<TAB>files('|' 分隔)。
import "io.mo";
import "str.mo";
import "fs.mo";
import "dir.mo";
import "archive.mo";

var ROOT: [512] byte = 0;
var DBP: [1024] byte = 0;
var DBF: [16384] byte = 0;
var CPB: [65536] byte = 0;
var OUT: [16384] byte = 0;
var LN: [2048] byte = 0;
var F1: [1024] byte = 0;
var F2: [1024] byte = 0;
var F3: [256] byte = 0;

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
    let m: i64 = pj(dst + n, c, "");
    return n + m;
}

fn dbpath() -> i64 {
    pj(&DBP, &ROOT, "/var/lib/motoko/native.tsv");
    return &DBP;
}

# 从最深一层起删空目录（遇到非空或失败就停）
fn clean_dirs(rel: i64) -> i64 {
    let l: i64 = 0;
    while load8(rel + l) != 0 { l = l + 1; }
    let k: i64 = l - 1;
    let run: i64 = 1;
    while run == 1 && k > 0 {
        if load8(rel + k) == 47 {
            let t: i64 = 0;
            while t < k { store8(&F3 + t, load8(rel + t)); t = t + 1; }
            store8(&F3 + t, 0);
            pj3(&F2, &ROOT, "/", &F3);
            if syscall(84, &F2, 512, 0, 0, 0, 0) < 0 { run = 0; }
        }
        k = k - 1;
    }
    return 0;
}

# 把文件清单里的相对路径删掉（'|' 分隔）
fn rm_files(files: i64) -> i64 {
    let p: i64 = 0;
    let st: i64 = 0;
    while 1 {
        let c0: i64 = load8(files + p);
        if c0 == 0 || c0 == 124 || c0 == 9 {
            if p > st {
                memcpy(&F1, files + st, p - st);
                store8(&F1 + (p - st), 0);
                pj3(&F2, &ROOT, "/", &F1);
                fs_rm(&F2); clean_dirs(&F1); clean_dirs(&F1);
            }
            if c0 != 124 { break; }
            st = p + 1;
        }
        p = p + 1;
    }
    return 0;
}

fn cmd_list() -> i64 {
    let n: i64 = read_file(dbpath(), &DBF, 16383);
    if n <= 0 {
        print("（没有已安装的原生包）\n");
        return 0;
    }
    let i: i64 = 0;
    while i < n {
        let s: i64 = i;
        while i < n && load8(&DBF + i) != 10 { i = i + 1; }
        let e: i64 = i;
        if e > s {
            print("  ");
            let p: i64 = 0;
            let t: i64 = 0;
            let nf: i64 = 1;
            while s + p < e && t < 2 {
                let c: i64 = load8(&DBF + s + p);
                if c == 9 {
                    t = t + 1;
                    print("  ");
                } else if t == 1 {
                    store8(&LN, c); store8(&LN + 1, 0); print(&LN);
                } else if t < 1 {
                    store8(&LN, c); store8(&LN + 1, 0); print(&LN);
                }
                p = p + 1;
            }
            while s + p < e && load8(&DBF + s + p) != 9 {
                if load8(&DBF + s + p) == 124 { nf = nf + 1; }
                p = p + 1;
            }
            print("  ");
            print_i64(nf);
            print(" 个文件");
            print_nl();
        }
        i = i + 1;
    }
    return 0;
}

fn cmd_remove(name: i64) -> i64 {
    let n: i64 = read_file(dbpath(), &DBF, 16383);
    if n <= 0 { print("未安装："); print(name); print_nl(); return 1; }

    let i: i64 = 0;
    let o: i64 = 0;
    let found: i64 = 0;
    while i < n {
        let s: i64 = i;
        while i < n && load8(&DBF + i) != 10 { i = i + 1; }
        let e: i64 = i;

        let m: i64 = 0;
        while load8(name + m) != 0 && load8(&DBF + s + m) == load8(name + m) { m = m + 1; }
        let hit: i64 = 0;
        if load8(name + m) == 0 && (e == s + m || load8(&DBF + s + m) == 9) { hit = 1; }

        if hit == 1 {
            found = 1;
            # 第三个制表符后的清单
            let t1: i64 = 0 - 1;
            let t2: i64 = 0 - 1;
            let k: i64 = s;
            while k < e {
                if load8(&DBF + k) == 9 {
                    if t1 < 0 { t1 = k; } else { if t2 < 0 { t2 = k; } }
                }
                k = k + 1;
            }
            if t2 >= 0 {
                let fp: i64 = t2 + 1;
                let fs2: i64 = fp;
                let run: i64 = 1;
                while run == 1 && fp < e {
                    let c9: i64 = load8(&DBF + fp);
                    if c9 == 124 || c9 == 9 || c9 == 10 {
                        if fp > fs2 {
                            memcpy(&F1, &DBF + fs2, fp - fs2);
                            store8(&F1 + (fp - fs2), 0);
                            pj3(&F2, &ROOT, "/", &F1);
                            fs_rm(&F2); clean_dirs(&F1);
                        }
                        if c9 == 124 { fs2 = fp + 1; } else { run = 0; }
                    }
                    fp = fp + 1;
                }
                if run == 1 && e > fs2 {
                    memcpy(&F1, &DBF + fs2, e - fs2);
                    store8(&F1 + (e - fs2), 0);
                    pj3(&F2, &ROOT, "/", &F1);
                    fs_rm(&F2); clean_dirs(&F1);
                }
            }
        } else {
            let z: i64 = 0;
            while s + z < e {
                store8(&OUT + o, load8(&DBF + s + z));
                o = o + 1;
                z = z + 1;
            }
            store8(&OUT + o, 10);
            o = o + 1;
        }
        i = i + 1;
    }

    if found == 0 { print("未安装："); print(name); print_nl(); return 1; }

    let fd: i64 = fopen(dbpath(), 577, 420);
    if fd >= 0 {
        fwrite(fd, &OUT, o);
        fclose(fd);
    }
    print("已移除 ");
    print(name);
    print_nl();
    return 0;
}



var MF: [2048] byte = 0;
var VAL: [256] byte = 0;

# 从 manifest 读 KEY=值（去引号）。同名则后写覆盖前值
fn mf_get(path: i64, k: i64) -> i64 {
    let n: i64 = read_file(path, &MF, 2047);
    if n <= 0 { return 0; }
    let i: i64 = 0;
    let ok: i64 = 0;
    while i < n {
        if i == 0 || load8(&MF + i - 1) == 10 {
            let j: i64 = 0;
            while load8(k + j) != 0 {
                if load8(&MF + i + j) != load8(k + j) { break; }
                j = j + 1;
            }
            if load8(k + j) == 0 && load8(&MF + i + j) == 61 {
                let p: i64 = i + j + 1;
                if load8(&MF + p) == 34 { p = p + 1; }
                let st: i64 = p;
                while load8(&MF + p) != 10 && load8(&MF + p) != 0 { p = p + 1; }
                let e: i64 = p;
                if e > st && load8(&MF + e - 1) == 34 { e = e - 1; }
                memcpy(&VAL, &MF + st, e - st);
                store8(&VAL + (e - st), 0);
                ok = 1;
            }
        }
        i = i + 1;
    }
    return ok;
}

# ---------- install ----------
var FLIST: [4096] byte = 0;
var FOFF: i64 = 0;

fn copy_file(src: i64, dst: i64) -> i64 {
    let sfd: i64 = fopen(src, 0, 0);
    if sfd < 0 { return 0 - 1; }
    let fd: i64 = fopen(dst, 577, 493);
    if fd < 0 { fclose(sfd); return 0 - 2; }
    let total: i64 = 0;
    while 1 {
        let n: i64 = fread(sfd, &CPB, 65536);
        if n <= 0 { break; }
        fwrite(fd, &CPB, n);
        total = total + n;
    }
    fclose(sfd);
    fclose(fd);
    return total;
}

fn rm_tree(p: i64) -> i64 {
    if is_dir(p) == 1 {
        let names: [2048] byte = 0;
        if dir_open(p) < 0 { return 0 - 1; }
        let nn: [64] byte = 0;
        let cnt: i64 = 0;
        while dir_next(&nn, 0) == 1 {
            if cnt >= 31 { break; }
            let i: i64 = 0;
            while load8(&nn + i) != 0 { store8(&names + cnt * 64 + i, load8(&nn + i)); i = i + 1; }
            store8(&names + cnt * 64 + i, 0);
            cnt = cnt + 1;
        }
        dir_close();
        let k: i64 = 0;
        while k < cnt {
            let nm2: [64] byte = 0;
            pj(&nm2, &names + k * 64, "");
            if strcmp(&nm2, ".") != 0 && strcmp(&nm2, "..") != 0 {
                let c: [1024] byte = 0;
                pj3(&c, p, "/", &nm2);
                rm_tree(&c);
            }
            k = k + 1;
        }
        return fs_rm(p);
    }
    return fs_rm(p);
}

fn copy_tree(src: i64, dst: i64) -> i64 {
    let names: [2048] byte = 0;
    if dir_open(src) < 0 { return 0 - 1; }
    let nn: [64] byte = 0;
    let cnt: i64 = 0;
    while dir_next(&nn, 0) == 1 {
        if cnt >= 31 { break; }
        let i: i64 = 0;
        while load8(&nn + i) != 0 { store8(&names + cnt * 64 + i, load8(&nn + i)); i = i + 1; }
        store8(&names + cnt * 64 + i, 0);
        cnt = cnt + 1;
    }
    dir_close();
    let i: i64 = 0;
    while i < cnt {
        let sp: [1024] byte = 0;
        let dp: [1024] byte = 0;
        pj3(&sp, src, "/", &names + i * 64);
        pj3(&dp, dst, "/", &names + i * 64);
        if is_dir(&sp) == 1 {
            fs_mkdir_p(&dp);
            copy_tree(&sp, &dp);
        } else {
            copy_file(&sp, &dp);
        }
        i = i + 1;
    }
    return 0;
}

fn collect(dirp: i64, base: i64) -> i64 {
    let names: [2048] byte = 0;
    if dir_open(dirp) < 0 { return 0 - 1; }
    let nn: [64] byte = 0;
    let cnt: i64 = 0;
    while dir_next(&nn, 0) == 1 {
        if cnt >= 31 { break; }
        let i: i64 = 0;
        while load8(&nn + i) != 0 { store8(&names + cnt * 64 + i, load8(&nn + i)); i = i + 1; }
        store8(&names + cnt * 64 + i, 0);
        cnt = cnt + 1;
    }
    dir_close();
    let i: i64 = 0;
    while i < cnt {
        let nm: i64 = &names + i * 64;
        let sp: [1024] byte = 0;
        pj3(&sp, dirp, "/", nm);
        if is_dir(&sp) == 1 {
            let nb: [1024] byte = 0;
            if strlen(base) > 0 { pj3(&nb, base, "/", nm); } else { pj(&nb, nm, ""); }
            collect(&sp, &nb);
        } else {
            if FOFF > 0 { store8(&FLIST + FOFF, 124); FOFF = FOFF + 1; }
            let j: i64 = 0;
            while load8(base + j) != 0 { store8(&FLIST + FOFF + j, load8(base + j)); j = j + 1; }
            FOFF = FOFF + j;
            if j > 0 { store8(&FLIST + FOFF, 47); FOFF = FOFF + 1; }
            j = 0;
            while load8(nm + j) != 0 { store8(&FLIST + FOFF + j, load8(nm + j)); j = j + 1; }
            FOFF = FOFF + j;
            store8(&FLIST + FOFF, 0);
        }
        i = i + 1;
    }
    return 0;
}


# 从数据库里去掉某个包的行（保留其余行原样）
fn db_filter(name: i64) -> i64 {
    let p: i64 = dbpath();
    let n: i64 = read_file(p, &DBF, 16383);
    if n <= 0 { return 0; }
    let o: i64 = 0;
    let i: i64 = 0;
    while i < n {
        let s: i64 = i;
        while i < n && load8(&DBF + i) != 10 { i = i + 1; }
        let e: i64 = i;
        let m: i64 = 0;
        while load8(name + m) != 0 && load8(&DBF + s + m) == load8(name + m) { m = m + 1; }
        let hit: i64 = 0;
        if load8(name + m) == 0 && (e == s + m || load8(&DBF + s + m) == 9) { hit = 1; }
        if hit == 0 && e > s {
            let z: i64 = 0;
            while s + z < e { store8(&OUT + o, load8(&DBF + s + z)); o = o + 1; z = z + 1; }
            store8(&OUT + o, 10); o = o + 1;
        }
        i = i + 1;
    }
    let fd: i64 = fopen(p, 577, 420);
    if fd < 0 { return 0 - 1; }
    fwrite(fd, &OUT, o);
    fclose(fd);
    return 0;
}

fn db_add_line4(name: i64, ver: i64, files: i64, dep: i64) -> i64 {
    let ln: i64 = pj3(&LN, name, "\t", ver);
    store8(&LN + ln, 9);
    let i: i64 = 0;
    while load8(files + i) != 0 { store8(&LN + ln + 1 + i, load8(files + i)); i = i + 1; }
    store8(&LN + ln + 1 + i, 9);
    let k: i64 = 0;
    while load8(dep + k) != 0 { store8(&LN + ln + 2 + i + k, load8(dep + k)); k = k + 1; }
    store8(&LN + ln + 2 + i + k, 10);
    store8(&LN + ln + 3 + i + k, 0);
    let fd: i64 = fopen(dbpath(), 1089, 420);
    if fd < 0 { return 0 - 1; }
    fwrite(fd, &LN, ln + i + k + 3);
    fclose(fd);
    return 0;
}

fn s_prefix(s: i64, pre: i64) -> i64 {
    let i: i64 = 0;
    while load8(pre + i) != 0 {
        if load8(s + i) != load8(pre + i) { return 0; }
        i = i + 1;
    }
    return 1;
}

# 包后缀长度：`.mpk` = 4，`.mpkg` = 5（真机仓库里的文件是 .mpkg，
# 早先只认 .mpk 导致整个 repo 被扫成空目录），不是包 → 0
fn mpk_ext(nm: i64) -> i64 {
    let l: i64 = 0;
    while load8(nm + l) != 0 { l = l + 1; }
    if l >= 6 && load8(nm + l - 5) == 46 && load8(nm + l - 4) == 109
       && load8(nm + l - 3) == 112 && load8(nm + l - 2) == 107
       && load8(nm + l - 1) == 103 { return 5; }
    if l >= 5 && load8(nm + l - 4) == 46 && load8(nm + l - 3) == 109
       && load8(nm + l - 2) == 112 && load8(nm + l - 1) == 107 { return 4; }
    return 0;
}

fn is_mpk(nm: i64) -> i64 {
    if mpk_ext(nm) > 0 { return 1; }
    return 0;
}

fn repo_find(prefix: i64, out: i64) -> i64 {
    let rd: [1024] byte = 0;
    pj3(&rd, &ROOT, "/usr/lib/motoko/repo", "");
    if dir_open(&rd) < 0 { return 0; }
    let nn: [128] byte = 0;
    let hit: i64 = 0;
    while dir_next(&nn, 0) == 1 {
        if s_prefix(&nn, prefix) == 1 && is_mpk(&nn) == 1 {
            pj3(out, &rd, "/", &nn);
            hit = 1;
        }
    }
    dir_close();
    return hit;
}

# 仓库里同名前缀的包里挑版本最高的那个（repo_find 只给「最后一个」，
# 目录扫描顺序不可靠，1.2.9 和 1.2.10 谁先到全看运气）
fn repo_best(prefix: i64, out: i64) -> i64 {
    let rd: [1024] byte = 0;
    pj3(&rd, &ROOT, "/usr/lib/motoko/repo", "");
    if dir_open(&rd) < 0 { return 0; }
    let nn: [128] byte = 0;
    let best: [64] byte = 0;
    let hit: i64 = 0;
    while dir_next(&nn, 0) == 1 {
        if s_prefix(&nn, prefix) == 1 && is_mpk(&nn) == 1 {
            let nb: [128] byte = 0;
            let l: i64 = strlen(&nn);
            let ex: i64 = mpk_ext(&nn);
            memcpy(&nb, &nn, l - ex);
            store8(&nb + (l - ex), 0);
            let nm: [128] byte = 0;
            let vr: [64] byte = 0;
            split_name(&nb, &nm, &vr);
            if hit == 0 || ver_cmp(&vr, &best) > 0 {
                pj(&best, &vr, "");
                pj3(out, &rd, "/", &nn);
                hit = 1;
            }
        }
    }
    dir_close();
    return hit;
}

# 按「包名 + 精确版本」在仓库里找同名 mpk：已装包才走这条，
# 否则 repo 里存在更高版本时 info 会指向没装的那个（真机 3 号 bug）
fn repo_find_exact(name: i64, ver: i64, out: i64) -> i64 {
    let rd: [1024] byte = 0;
    pj3(&rd, &ROOT, "/usr/lib/motoko/repo", "");
    if dir_open(&rd) < 0 { return 0; }
    let nn: [128] byte = 0;
    let hit: i64 = 0;
    while dir_next(&nn, 0) == 1 {
        if is_mpk(&nn) == 1 {
            let b: [128] byte = 0;
            let l: i64 = strlen(&nn);
            let ex: i64 = mpk_ext(&nn);
            memcpy(&b, &nn, l - ex);
            store8(&b + (l - ex), 0);
            let nm: [128] byte = 0;
            let vr: [64] byte = 0;
            split_name(&b, &nm, &vr);
            if strcmp(&nm, name) == 0 && strcmp(&vr, ver) == 0 {
                pj3(out, &rd, "/", &nn);
                hit = 1;
            }
        }
    }
    dir_close();
    return hit;
}

fn cmd_available() -> i64 {
    let rd: [1024] byte = 0;
    pj3(&rd, &ROOT, "/usr/lib/motoko/repo", "");
    if dir_open(&rd) < 0 { print("仓库为空\n"); return 0; }
    let nn: [128] byte = 0;
    print("可用包：\n");
    while dir_next(&nn, 0) == 1 {
        if is_mpk(&nn) == 1 { print("  "); print(&nn); print_nl(); }
    }
    dir_close();
    return 0;
}

# ── v3：依赖求解 / 版本比较 / upgrade ──
#
# 原生包 manifest 可以写 `DEPENDS=a,b,c`。install 先做依赖闭包：
#   - 已装的跳过（看 native.tsv 第一列）
#   - 没装的在 /usr/lib/motoko/repo 里找 <name>-*.mpk 递归安装
#   - 递归栈按名字去重，命中就是循环依赖，明确报错而不是死递归
# 装完再回到本层重读 manifest（递归会覆盖全局缓冲，不能图省事）。

var PKSTK: [2560] byte = 0;     # 递归栈：10 层 × 256 字节名字
var PKDEPTH: i64 = 0;
var PKSEQ: i64 = 0;             # 临时解包目录序号
var PKW3: [1024] byte = 0;
var PKN3: [256] byte = 0;
var PKV3: [64] byte = 0;
var PKD3: [1024] byte = 0;
var PKP3: [1024] byte = 0;
var PKP4: [1024] byte = 0;
var PKR3: [1024] byte = 0;
var PKL3: [4096] byte = 0;
var PKEMPTY: [1] byte = 0;

fn dep_push(nm: i64) -> i64 {
    if PKDEPTH >= 10 {
        print("依赖层数超过 10，可能是循环依赖\n");
        return 0 - 1;
    }
    let o: i64 = PKDEPTH * 256;
    let i: i64 = 0;
    while load8(nm + i) != 0 { store8(&PKSTK + o + i, load8(nm + i)); i = i + 1; }
    store8(&PKSTK + o + i, 0);
    PKDEPTH = PKDEPTH + 1;
    return 0;
}

fn dep_has(nm: i64) -> i64 {
    let i: i64 = 0;
    while i < PKDEPTH {
        if strcmp(&PKSTK + i * 256, nm) == 0 { return 1; }
        i = i + 1;
    }
    return 0;
}

fn dep_pop() -> i64 {
    if PKDEPTH > 0 { PKDEPTH = PKDEPTH - 1; }
    return 0;
}

# 版本比较：按数字段比，1.2.10 > 1.2.9（不按字符串）
fn ver_cmp(a: i64, b: i64) -> i64 {
    let ia: i64 = 0;
    let ib: i64 = 0;
    while 1 {
        let na: i64 = 0;
        while load8(a + ia) >= 48 && load8(a + ia) <= 57 {
            na = na * 10 + (load8(a + ia) - 48);
            ia = ia + 1;
        }
        let nb: i64 = 0;
        while load8(b + ib) >= 48 && load8(b + ib) <= 57 {
            nb = nb * 10 + (load8(b + ib) - 48);
            ib = ib + 1;
        }
        if na > nb { return 1; }
        if na < nb { return 0 - 1; }
        while load8(a + ia) != 0 && (load8(a + ia) < 48 || load8(a + ia) > 57) { ia = ia + 1; }
        while load8(b + ib) != 0 && (load8(b + ib) < 48 || load8(b + ib) > 57) { ib = ib + 1; }
        if load8(a + ia) == 0 && load8(b + ib) == 0 { return 0; }
        if load8(a + ia) == 0 { return 0 - 1; }
        if load8(b + ib) == 0 { return 1; }
    }
    return 0;
}

fn install_one(path: i64, deps: i64) -> i64 {
    PKSEQ = PKSEQ + 1;
    pj(&PKW3, "tmp/mpkw", "");
    strcat_i64(&PKW3, PKSEQ);
    pj3(&PKR3, &ROOT, "/", &PKW3);

    let fd: i64 = fopen(path, 0, 0);
    if fd < 0 { print("打不开包文件："); print(path); print_nl(); return 1; }
    let mb: [2] byte = 0;
    fread(fd, &mb, 2);
    fclose(fd);

    rm_tree(&PKR3);
    fs_mkdir_p(&PKR3);
    if syscall(80, &PKR3, 0, 0, 0, 0, 0) < 0 { print("无法进入解包目录\n"); return 1; }
    let t: i64 = 0 - 1;
    if load8(&mb) == 31 && load8(&mb + 1) == 139 {
        let ptar: [1024] byte = 0;
        pj(&ptar, &PKR3, "/p.tar");
        let g: i64 = gunzip_file(path, &ptar);
        if g < 0 {
            print("不是有效的 .mpk（gzip 解压失败）\n");
            syscall(80, &ROOT, 0, 0, 0, 0, 0);
            rm_tree(&PKR3);
            return 1;
        }
        t = tar_unpack("p.tar");
    } else {
        t = tar_unpack(path);
    }
    if t < 0 {
        print("不是有效的 .mpk（tar 解包失败）\n");
        syscall(80, &ROOT, 0, 0, 0, 0, 0);
        rm_tree(&PKR3);
        return 1;
    }

    let mfp: [1024] byte = 0;
    pj(&mfp, &PKR3, "/manifest");
    if mf_get(&mfp, "NAME") == 0 {
        print(".mpk 缺少 manifest NAME\n");
        syscall(80, &ROOT, 0, 0, 0, 0, 0);
        rm_tree(&PKR3);
        return 1;
    }
    pj(&PKN3, &VAL, "");
    pj(&PKV3, "0", "");
    if mf_get(&mfp, "VERSION") == 1 { pj(&PKV3, &VAL, ""); }
    pj(&PKD3, "", "");
    if mf_get(&mfp, "DEPENDS") == 1 { pj(&PKD3, &VAL, ""); }

    let pl: [1024] byte = 0;
    pj(&pl, &PKR3, "/payload");
    if is_dir(&pl) == 0 {
        print(".mpk 缺少 payload/\n");
        syscall(80, &ROOT, 0, 0, 0, 0, 0);
        rm_tree(&PKR3);
        return 1;
    }

    if dep_push(&PKN3) < 0 {
        syscall(80, &ROOT, 0, 0, 0, 0, 0);
        rm_tree(&PKR3);
        return 1;
    }

    if deps == 1 {
        let p: i64 = 0;
        let done: i64 = 0;
        while done == 0 {
            let st: i64 = p;
            let run: i64 = 1;
            while run == 1 {
                if load8(&PKD3 + p) == 0 || load8(&PKD3 + p) == 44 { run = 0; }
                else { p = p + 1; }
            }
            if p > st {
                memcpy(&PKN3, &PKD3 + st, p - st);
                store8(&PKN3 + (p - st), 0);
                if db_find(&PKN3, &PKL3) == 0 {
                    if dep_has(&PKN3) == 1 {
                        print("依赖循环："); print(&PKN3); print_nl();
                        dep_pop();
                        syscall(80, &ROOT, 0, 0, 0, 0, 0);
                        rm_tree(&PKR3);
                        return 1;
                    }
                    pj(&PKP3, &PKN3, "-");
                    let hit: i64 = repo_best(&PKP3, &PKP4);
                    if hit == 0 {
                        print("缺少依赖 "); print(&PKN3);
                        print("：把 "); print(&PKN3); print("-<版本>.mpk 放进 /usr/lib/motoko/repo 再装\n");
                        dep_pop();
                        syscall(80, &ROOT, 0, 0, 0, 0, 0);
                        rm_tree(&PKR3);
                        return 1;
                    }
                    print("  依赖 "); print(&PKN3); print(" 未装，先装它\n");
                    let rc: i64 = install_one(&PKP4, 1);
                    if rc != 0 {
                        dep_pop();
                        syscall(80, &ROOT, 0, 0, 0, 0, 0);
                        rm_tree(&PKR3);
                        return rc;
                    }
                }
            }
            if load8(&PKD3 + p) == 0 { done = 1; } else { p = p + 1; }
        }
        syscall(80, &ROOT, 0, 0, 0, 0, 0);
    }

    # 递归期间全局缓冲被覆盖过，装之前重读一遍 manifest（文件还在 temp 目录里）
    if mf_get(&mfp, "NAME") == 1 { pj(&PKN3, &VAL, ""); }
    pj(&PKV3, "0", "");
    if mf_get(&mfp, "VERSION") == 1 { pj(&PKV3, &VAL, ""); }
    pj(&PKD3, "", "");
    if mf_get(&mfp, "DEPENDS") == 1 { pj(&PKD3, &VAL, ""); }

    let dbd: [1024] byte = 0;
    pj3(&dbd, &ROOT, "/var/lib/motoko", "");
    fs_mkdir_p(&dbd);
    db_filter(&PKN3);
    copy_tree(&pl, &ROOT);

    FOFF = 0;
    store8(&FLIST, 0);
    collect(&pl, "");
    store8(&FLIST + FOFF, 0);
    db_add_line4(&PKN3, &PKV3, &FLIST, &PKD3);

    rm_tree(&PKR3);
    dep_pop();
    print("已安装 ");
    print(&PKN3);
    print(" ");
    print(&PKV3);
    if strlen(&PKD3) > 0 { print("（依赖 "); print(&PKD3); print("）"); }
    print_nl();
    return 0;
}

fn cmd_install(spec: i64) -> i64 {
    let abs: [1024] byte = 0;
    if fs_file_exists(spec) == 1 { pj(&abs, spec, ""); return install_one(&abs, 1); }
    if load8(spec) == 47 {
        pj(&abs, spec, "");
    } else {
        let cw: [1024] byte = 0;
        if syscall(79, &cw, 1023, 0, 0, 0, 0) <= 0 { print("getcwd 失败\n"); return 1; }
        pj3(&abs, &cw, "/", spec);
    }
    if fs_file_exists(&abs) == 0 {
        let pre: [256] byte = 0;
        let ok: i64 = 0;
        if load8(spec) != 47 {
            let l: i64 = 0;
            while load8(spec + l) != 0 { l = l + 1; }
            let i: i64 = 0;
            while i < l { store8(&pre + i, load8(spec + i)); i = i + 1; }
            store8(&pre + l, 45);
            store8(&pre + l + 1, 0);
            ok = repo_best(&pre, &abs);
        }
        if ok == 0 {
            print("仓库里没有这个包："); print(spec); print_nl();
            print("提示：motoko pkg available\n");
            return 1;
        }
    }
    PKDEPTH = 0;
    return install_one(&abs, 1);
}

fn cmd_upgrade() -> i64 {
    let n: i64 = read_file(dbpath(), &DBF, 16383);
    if n <= 0 { print("（没有已安装的原生包）\n"); return 0; }
    let up: i64 = 0;
    let i: i64 = 0;
    while i < n {
        let s: i64 = i;
        while i < n && load8(&DBF + i) != 10 { i = i + 1; }
        let e: i64 = i;
        if e > s {
            let p: i64 = s;
            while p < e && load8(&DBF + p) != 9 { p = p + 1; }
            memcpy(&PKN3, &DBF + s, p - s);
            store8(&PKN3 + (p - s), 0);
            let vs: i64 = p + 1;
            let ve: i64 = vs;
            while ve < e && load8(&DBF + ve) != 9 { ve = ve + 1; }
            memcpy(&PKV3, &DBF + vs, ve - vs);
            store8(&PKV3 + (ve - vs), 0);
            pj(&PKP3, &PKN3, "-");
            if repo_best(&PKP3, &PKP4) == 1 {
                let l: i64 = strlen(&PKP4);
                let k: i64 = 0;
                let st2: i64 = 0;
                while k < l {
                    if load8(&PKP4 + k) == 47 { st2 = k + 1; }
                    k = k + 1;
                }
                let hb: [128] byte = 0;
                memcpy(&hb, &PKP4 + st2, l - st2);
                store8(&hb + (l - st2), 0);
                let base: [128] byte = 0;
                if fn_base(&hb, &base) > 0 {
                    let rn: [128] byte = 0;
                    let rv: [64] byte = 0;
                    split_name(&base, &rn, &rv);
                    if ver_cmp(&rv, &PKV3) > 0 {
                        print("升级 "); print(&PKN3); print(" "); print(&PKV3);
                        print(" → "); print(&rv); print_nl();
                        let rc: i64 = install_one(&PKP4, 1);
                        if rc != 0 { return rc; }
                        up = up + 1;
                    }
                }
            }
        }
        i = i + 1;
    }
    if up == 0 { print("全部已是最新（仓库里的版本不高于已装版本）\n"); }
    else { print("已升级 "); print_i64(up); print(" 个包\n"); }
    return 0;
}


# ── v2：search / info / files / owner / verify（仍纯 syscall，不 fork）──

fn lower_c(c: i64) -> i64 {
    if c >= 65 && c <= 90 { return c + 32; }
    return c;
}

fn s_has(s: i64, q: i64) -> i64 {
    let sl: i64 = 0;
    while load8(s + sl) != 0 { sl = sl + 1; }
    let ql: i64 = 0;
    while load8(q + ql) != 0 { ql = ql + 1; }
    if ql == 0 { return 1; }
    let i: i64 = 0;
    while i + ql <= sl {
        let k: i64 = 0;
        let ok: i64 = 1;
        while k < ql {
            if lower_c(load8(s + i + k)) != lower_c(load8(q + k)) { ok = 0; k = ql; } else { k = k + 1; }
        }
        if ok == 1 { return 1; }
        i = i + 1;
    }
    return 0;
}

fn fn_base(nn: i64, out: i64) -> i64 {
    let l: i64 = 0;
    while load8(nn + l) != 0 { l = l + 1; }
    let ex: i64 = mpk_ext(nn);
    if ex == 0 { return 0; }
    memcpy(out, nn, l - ex);
    store8(out + (l - ex), 0);
    return l - ex;
}

fn split_name(base: i64, name: i64, ver: i64) -> i64 {
    let l: i64 = 0;
    while load8(base + l) != 0 { l = l + 1; }
    let k: i64 = l - 1;
    let cut: i64 = 0 - 1;
    while k > 0 {
        if load8(base + k) == 45 && load8(base + k + 1) >= 48 && load8(base + k + 1) <= 57 {
            cut = k;
            k = 0;
        } else {
            k = k - 1;
        }
    }
    if cut < 0 {
        memcpy(name, base, l);
        store8(name + l, 0);
        store8(ver, 0);
        return 0;
    }
    memcpy(name, base, cut);
    store8(name + cut, 0);
    memcpy(ver, base + cut + 1, l - cut - 1);
    store8(ver + (l - cut - 1), 0);
    return 1;
}

fn db_find(name: i64, out: i64) -> i64 {
    let n: i64 = read_file(dbpath(), &DBF, 16383);
    if n <= 0 { return 0; }
    let nl: i64 = 0;
    while load8(name + nl) != 0 { nl = nl + 1; }
    let i: i64 = 0;
    while i < n {
        let s: i64 = i;
        while i < n && load8(&DBF + i) != 10 { i = i + 1; }
        let e: i64 = i;
        if e - s > nl && load8(&DBF + s + nl) == 9 {
            let k: i64 = 0;
            let ok: i64 = 1;
            while k < nl {
                if load8(&DBF + s + k) != load8(name + k) { ok = 0; k = nl; } else { k = k + 1; }
            }
            if ok == 1 {
                memcpy(out, &DBF + s, e - s);
                store8(out + (e - s), 0);
                return 1;
            }
        }
        i = i + 1;
    }
    return 0;
}

fn cmd_search(q: i64) -> i64 {
    let rd: [1024] byte = 0;
    pj3(&rd, &ROOT, "/usr/lib/motoko/repo", "");
    if dir_open(&rd) < 0 { print("仓库为空\n"); return 0; }
    let nn: [128] byte = 0;
    let hits: i64 = 0;
    while dir_next(&nn, 0) == 1 {
        if is_mpk(&nn) == 1 {
            let b: [128] byte = 0;
            fn_base(&nn, &b);
            if s_has(&b, q) == 1 {
                let nm: [128] byte = 0;
                let vr: [64] byte = 0;
                split_name(&b, &nm, &vr);
                let row: [2048] byte = 0;
                print("  ");
                print(&nm);
                print("  ");
                print(&vr);
                if db_find(&nm, &row) == 1 { print("  [已装]"); }
                print_nl();
                hits = hits + 1;
            }
        }
    }
    dir_close();
    if hits == 0 { print("（没有匹配的包）\n"); }
    return 0;
}

fn cmd_files(name: i64) -> i64 {
    let row: [2048] byte = 0;
    if db_find(name, &row) == 0 { print("未安装："); print(name); print_nl(); return 1; }
    # 跳过 name<TAB>ver<TAB>
    let p: i64 = 0;
    let t: i64 = 0;
    while load8(&row + p) != 0 && t < 2 {
        if load8(&row + p) == 9 { t = t + 1; }
        p = p + 1;
    }
    while load8(&row + p) != 0 && load8(&row + p) != 9 {
        let c: i64 = load8(&row + p);
        if c == 124 { print_nl(); } else { store8(&LN, c); store8(&LN + 1, 0); print(&LN); }
        p = p + 1;
    }
    print_nl();
    return 0;
}

fn cmd_owner(pt: i64) -> i64 {
    let want: [1024] byte = 0;
    if load8(pt) == 47 { memcpy(&want, pt + 1, 1023); store8(&want + 1023, 0); } else { pj(&want, pt, ""); }
    let n: i64 = read_file(dbpath(), &DBF, 16383);
    if n <= 0 { print("（没有已安装的原生包）\n"); return 0; }
    let i: i64 = 0;
    while i < n {
        let s: i64 = i;
        while i < n && load8(&DBF + i) != 10 { i = i + 1; }
        let e: i64 = i;
        let p: i64 = 0;
        let t: i64 = 0;
        while load8(&DBF + s + p) != 0 && s + p < e && t < 2 {
            if load8(&DBF + s + p) == 9 { t = t + 1; }
            p = p + 1;
        }
        while s + p < e {
            let fs0: i64 = s + p;
            let fe: i64 = fs0;
            while fe < e && load8(&DBF + fe) != 124 && load8(&DBF + fe) != 9 { fe = fe + 1; }
            let l: i64 = fe - fs0;
            let wl: i64 = 0;
            while load8(&want + wl) != 0 { wl = wl + 1; }
            if l == wl {
                let k: i64 = 0;
                let ok: i64 = 1;
                while k < l {
                    if load8(&DBF + fs0 + k) != load8(&want + k) { ok = 0; k = l; } else { k = k + 1; }
                }
                if ok == 1 {
                    let m: i64 = 0;
                    print("  ");
                    while load8(&DBF + s + m) != 0 && load8(&DBF + s + m) != 9 { store8(&LN, load8(&DBF + s + m)); store8(&LN + 1, 0); print(&LN); m = m + 1; }
                    print("  ");
                    let m2: i64 = m + 1;
                    while load8(&DBF + s + m2) != 0 && load8(&DBF + s + m2) != 9 { store8(&LN, load8(&DBF + s + m2)); store8(&LN + 1, 0); print(&LN); m2 = m2 + 1; }
                    print_nl();
                }
            }
            p = fe - s + 1;
        }
        i = i + 1;
    }
    return 0;
}

fn cmd_verify() -> i64 {
    let n: i64 = read_file(dbpath(), &DBF, 16383);
    if n <= 0 { print("（没有已安装的原生包）\n"); return 0; }
    let tot: i64 = 0;
    let miss: i64 = 0;
    let i: i64 = 0;
    while i < n {
        let s: i64 = i;
        while i < n && load8(&DBF + i) != 10 { i = i + 1; }
        let e: i64 = i;
        let p: i64 = 0;
        let t: i64 = 0;
        while s + p < e && t < 2 {
            if load8(&DBF + s + p) == 9 { t = t + 1; }
            p = p + 1;
        }
        let run3: i64 = 1;
        while s + p < e && run3 == 1 {
            let fs0: i64 = s + p;
            let fe: i64 = fs0;
            while fe < e && load8(&DBF + fe) != 124 && load8(&DBF + fe) != 9 { fe = fe + 1; }
            if fe > fs0 {
                memcpy(&F1, &DBF + fs0, fe - fs0);
                store8(&F1 + (fe - fs0), 0);
                pj3(&F2, &ROOT, "/", &F1);
                tot = tot + 1;
                if fs_file_exists(&F2) == 0 {
                    print("  缺失: /");
                    print(&F1);
                    print_nl();
                    miss = miss + 1;
                }
            }
            if fe < e && load8(&DBF + fe) == 9 { run3 = 0; } else { p = fe - s + 1; }
        }
        i = i + 1;
    }
    print("校验完成：");
    print_i64(tot);
    print(" 个文件，缺失 ");
    print_i64(miss);
    print(" 个\n");
    return 0;
}

fn cmd_info(name: i64) -> i64 {
    let abs: [1024] byte = 0;
    if fs_file_exists(name) == 1 {
        pj(&abs, name, "");
    } else {
        # 已装包先按 native.tsv 里的版本号定位，只有没装过才回退到仓库扫最高版本
        let hitdb: i64 = 0;
        let row: [2048] byte = 0;
        if db_find(name, &row) == 1 {
            let s1: i64 = 0;
            while load8(&row + s1) != 0 && load8(&row + s1) != 9 { s1 = s1 + 1; }
            let v0: i64 = s1 + 1;
            let v1: i64 = v0;
            while load8(&row + v1) != 0 && load8(&row + v1) != 9 { v1 = v1 + 1; }
            if v1 > v0 {
                let ver: [64] byte = 0;
                memcpy(&ver, &row + v0, v1 - v0);
                store8(&ver + (v1 - v0), 0);
                hitdb = repo_find_exact(name, &ver, &abs);
            }
        }
        if hitdb == 0 {
            let pre: [256] byte = 0;
            pj(&pre, name, "-");
            if repo_best(&pre, &abs) == 0 { print("仓库里没有这个包："); print(name); print_nl(); return 1; }
        }
    }
    let w: [1024] byte = 0;
    pj3(&w, &ROOT, "/tmp/mpki", "");
    rm_tree(&w);
    fs_mkdir_p(&w);
    print("包文件: ");
    print(&abs);
    print_nl();
    let fd: i64 = fopen(&abs, 0, 0);
    if fd < 0 { print("打不开包文件\n"); return 1; }
    let mb: [2] byte = 0;
    fread(fd, &mb, 2);
    fclose(fd);
    syscall(80, &w, 0, 0, 0, 0, 0);
    let t: i64 = 0 - 1;
    if load8(&mb) == 31 && load8(&mb + 1) == 139 {
        let ptar: [1024] byte = 0;
        pj(&ptar, &w, "/p.tar");
        let g: i64 = gunzip_file(&abs, &ptar);
        if g < 0 { print("不是有效的 .mpk（gzip 解压失败）\n"); return 1; }
        t = tar_unpack("p.tar");
    } else {
        t = tar_unpack(&abs);
    }
    if t < 0 { print("不是有效的 .mpk（tar 解包失败）\n"); return 1; }
    let mfp: [1024] byte = 0;
    pj(&mfp, &w, "/manifest");
    let mf: [4096] byte = 0;
    let mn: i64 = read_file(&mfp, &mf, 4095);
    if mn <= 0 { print(".mpk 缺少 manifest\n"); return 1; }
    print(&mf);
    print_nl();
    rm_tree(&w);
    syscall(80, "/", 0, 0, 0, 0, 0);
    return 0;
}


# ---------------------------------------------------------------- 仓库 / 状态 / 打包
# 这些子命令此前只有 bash 版（靠 tar/awk/sed 拼 index.tsv）。这里全部用墨语言做：
# 目录现扫 + 真 tar 打包 + 真 gzip 压缩。index.tsv 这一层被取消了 —— 只有 3 个包时，
# 维护一份可能过期的索引收益为负，现扫永远是真的。
var PKC: i64 = 0;
var PKN: [256] byte = 0;
var PKP: [8192] byte = 0;
var PKPP: i64 = 0;
var PKSN: [4096] byte = 0;
var PKSNP: i64 = 0;
var PKSO: [512] i64 = 0;
var PKSC: i64 = 0;
var PKL: [256 * 8] i64 = 0;
var PKLN: i64 = 0;
var PKM: [8192] byte = 0;
var PKNM: [256] byte = 0;
var PKVR: [256] byte = 0;
var PKOUT: [512] byte = 0;

fn pk_path(rel: i64, nm: i64, base: i64) -> i64 {
    let n: i64 = 0;
    let isroot: i64 = 0;
    if load8(rel) == 46 && load8(rel + 1) == 0 { isroot = 1; }
    let i: i64 = 0;
    if isroot == 0 {
        while load8(rel + i) != 0 { store8(&PKP + base + i, load8(rel + i)); i = i + 1; }
        store8(&PKP + base + i, 47);
        i = i + 1;
    }
    let j: i64 = 0;
    while load8(nm + j) != 0 { store8(&PKP + base + i + j, load8(nm + j)); j = j + 1; }
    store8(&PKP + base + i + j, 0);
    PKPP = base + i + j + 1;
    return base;
}

# 两阶段遍历：lib/dir 的 getdents 是单例状态，递归里直接 dir_next 会把父层游标冲掉。
# 所以先把本层名字快照进池，关目录，再逐个下钻。
fn pk_walk(rel: i64, depth: i64, base: i64) -> i64 {
    if depth > 8 { return 0; }
    let d: i64 = dir_open(rel);
    if d < 0 { return 0; }
    PKSC = 0;
    let on: i64 = 0;
    while on == 0 {
        let r: i64 = dir_next(&PKN, 0);
        if r <= 0 { on = 1; } else {
            if strcmp(&PKN, ".") != 0 && strcmp(&PKN, "..") != 0 {
                if PKSC < 120 {
                    PKSO[base + PKSC] = PKSNP;
                    let i: i64 = 0;
                    while load8(&PKN + i) != 0 {
                        store8(&PKSN + PKSNP + i, load8(&PKN + i));
                        i = i + 1;
                    }
                    store8(&PKSN + PKSNP + i, 0);
                    PKSNP = PKSNP + i + 1;
                    PKSC = PKSC + 1;
                }
            }
        }
    }
    dir_close();
    let cnt: i64 = PKSC;
    let k: i64 = 0;
    while k < cnt {
        let off: i64 = pk_path(rel, &PKSN + PKSO[base + k], PKPP);
        let p: i64 = &PKP + off;
        if is_dir(p) == 1 {
            pk_walk(p, depth + 1, PKPP);
        } else {
            if PKLN < 256 {
                PKL[PKLN] = p;
                PKLN = PKLN + 1;
            }
        }
        k = k + 1;
    }
    return 0;
}

fn pk_mf(mf: i64, key: i64, out: i64) -> i64 {
    let n: i64 = strlen(mf);
    let kl: i64 = strlen(key);
    let i: i64 = 0;
    while i < n {
        if i == 0 || load8(mf + i - 1) == 10 {
            let j: i64 = 0;
            let m: i64 = 1;
            while j < kl {
                if load8(mf + i + j) != load8(key + j) { m = 0; j = kl; } else { j = j + 1; }
            }
            if m == 1 && load8(mf + i + kl) == 61 {
                let v0: i64 = i + kl + 1;
                let q: i64 = v0;
                let w: i64 = 0;
                let st: i64 = 0;
                while st == 0 {
                    if q >= n { st = 1; } else {
                        if load8(mf + q) == 10 { st = 1; } else {
                            let c: i64 = load8(mf + q);
                            if c != 34 { store8(out + w, c); w = w + 1; }
                            q = q + 1;
                        }
                    }
                }
                store8(out + w, 0);
                return w;
            }
        }
        i = i + 1;
    }
    store8(out, 0);
    return 0;
}

fn pk_count_mpk(rd: i64) -> i64 {
    PKC = 0;
    if dir_open(rd) < 0 { return 0; }
    let on: i64 = 0;
    while on == 0 {
        let r: i64 = dir_next(&PKN, 0);
        if r <= 0 { on = 1; } else {
            if is_mpk(&PKN) == 1 { PKC = PKC + 1; }
        }
    }
    dir_close();
    return PKC;
}

fn cmd_repo() -> i64 {
    let rd: [1024] byte = 0;
    pj3(&rd, &ROOT, "/usr/lib/motoko/repo", "");
    if dir_open(&rd) < 0 { print("仓库为空\n"); return 0; }
    let fp: [1024] byte = 0;
    print("仓库：");
    print(&rd);
    print_nl();
    let on: i64 = 0;
    let hits: i64 = 0;
    while on == 0 {
        let r: i64 = dir_next(&PKN, 0);
        if r <= 0 { on = 1; } else {
            if is_mpk(&PKN) == 1 {
                pj3(&fp, &rd, "/", &PKN);
                let sz: i64 = fs_file_size(&fp);
                print("  ");
                print(&PKN);
                print("   ");
                print_i64(sz);
                print(" B\n");
            }
        }
    }
    dir_close();
    return 0;
}


var PKR: [1024] byte = 0;
var PKQ: [1024] byte = 0;
var PKMAN: [1024] byte = 0;

fn cmd_status() -> i64 {
    let db: i64 = dbpath();
    let dn: i64 = read_file(db, &PKM, 8000);
    PKC = 0;
    if dn > 0 {
        let i: i64 = 0;
        while i < dn {
            if load8(&PKM + i) == 10 { PKC = PKC + 1; }
            i = i + 1;
        }
    }
    pj3(&PKR, &ROOT, "/usr/lib/motoko/repo", "");
    print("Motoko 包管理\n");
    print("  引擎     : motoko pkg（原生 .mpk，自有安装数据库）\n");
    print("  原生包   : "); print_i64(PKC); print(" 个\n");
    let nmk: i64 = pk_count_mpk(&PKR);
    print("  仓库     : "); print(&PKR); print("（"); print_i64(nmk); print(" 个包）\n");
    pj3(&PKQ, &ROOT, "/opt/compat/deb/root", "");
    print("  deb 兼容 : ");
    if is_dir(&PKQ) == 1 { print("已启用"); } else { print("未启用"); }
    print("（/opt/compat/deb/root）\n");
    pj3(&PKQ, &ROOT, "/opt/compat/apk/root", "");
    print("  apk 兼容 : ");
    if is_dir(&PKQ) == 1 { print("已启用"); } else { print("未启用"); }
    print("（/opt/compat/apk/root）\n");
    print("  说明     : apt / dpkg / apk 只是兼容命令，不是 Motoko 的系统包管理器\n");
    return 0;
}

fn cmd_reindex() -> i64 {
    pj3(&PKR, &ROOT, "/usr/lib/motoko/repo", "");
    let n: i64 = pk_count_mpk(&PKR);
    print("原生仓库索引：");
    print_i64(n);
    print(" 个 .mpk 包（现扫；不再维护 index.tsv —— 索引会过期，扫描不会）\n");
    return 0;
}

fn cmd_build(arg: i64) -> i64 {
    pj3(&PKMAN, arg, "/manifest", "");
    if fs_file_exists(&PKMAN) == 0 { print("目录缺少 manifest："); print(arg); print_nl(); return 1; }
    let mn: i64 = read_file(&PKMAN, &PKM, 8000);
    if mn <= 0 { print("manifest 读不到\n"); return 1; }
    pk_mf(&PKM, "NAME", &PKNM);
    pk_mf(&PKM, "VERSION", &PKVR);
    if load8(&PKNM) == 0 { print("manifest 缺少 NAME\n"); return 1; }

    PKLN = 0; PKPP = 0; PKSNP = 0;
    store64(&PKL, "manifest");
    PKLN = 1;
    if syscall(80, arg, 0, 0, 0, 0, 0) < 0 { print("进不去目录："); print(arg); print_nl(); return 1; }
    if fs_file_exists("post-install") == 1 {
        store64(&PKL + PKLN * 8, "post-install");
        PKLN = PKLN + 1;
    }
    pk_walk("payload", 0, 0);
    if PKLN < 2 { print("payload/ 是空的\n"); syscall(80, "/", 0, 0, 0, 0, 0); return 1; }

    strcpy(&PKOUT, &PKNM); strcat(&PKOUT, "-");
    if load8(&PKVR) > 0 { strcat(&PKOUT, &PKVR); } else { strcat(&PKOUT, "0"); }
    strcat(&PKOUT, ".mpk");
    pj3(&PKR, &ROOT, "/usr/lib/motoko/repo/", &PKOUT);
    let tp: i64 = "/tmp/.motoko-build.tar";
    fs_rm(tp);
    let t1: i64 = tar_pack(tp, &PKL, PKLN);
    if t1 < 0 { print("打包失败（tar）\n"); syscall(80, "/", 0, 0, 0, 0, 0); return 1; }
    let g1: i64 = gzip_write(tp, &PKR);
    fs_rm(tp);
    if g1 < 0 { print("压缩失败（gzip）\n"); syscall(80, "/", 0, 0, 0, 0, 0); return 1; }
    print("已生成 ");
    print(&PKR);
    print("（");
    print_i64(PKLN);
    print(" 个条目）\n");
    syscall(80, "/", 0, 0, 0, 0, 0);
    return 0;
}

fn usage() -> i64 {
    print("motoko pkg — Motoko 原生包管理器（墨语言实现，纯 syscall）\n");
    print("  install <包|文件>   .mpk 安装，自动装 DEPENDS 依赖\n");
    print("  remove <包>         卸载\n");
    print("  list                已安装\n");
    print("  repo | available    仓库全部 .mpk\n");
    print("  search <词>         按名字/说明搜索\n");
    print("  info <文件>         看 manifest\n");
    print("  files <包>          包内文件\n");
    print("  owner <路径>        反查归属\n");
    print("  verify              校验落地文件\n");
    print("  status              包管理状态\n");
    print("  upgrade             仓库里版本更高就重装（依赖闭包）\n");
    print("  update              重扫仓库（不再有 index.tsv）\n");
    print("  build <目录>        由 manifest + payload/ 打 .mpk\n");
    print("  [--root R]          在替身根目录里操作（测试用）\n");
    return 0;
}

fn main() -> i64 {
    let i: i64 = 1;
    let sub: i64 = 0;
    let arg: i64 = 0;
    while i < argc() {
        if strcmp(argv(i), "--root") == 0 && i + 1 < argc() {
            pj(&ROOT, argv(i + 1), "");
            i = i + 2;
        } else {
            if sub == 0 { sub = argv(i); }
            else if arg == 0 { arg = argv(i); }
            i = i + 1;
        }
    }
    if sub == 0 { return usage(); }
    if strcmp(sub, "install") == 0 {
        if arg == 0 { return usage(); }
        return cmd_install(arg);
    }
    if strcmp(sub, "list") == 0 { return cmd_list(); }
    if strcmp(sub, "upgrade") == 0 { return cmd_upgrade(); }
    if strcmp(sub, "available") == 0 { return cmd_available(); }
    if strcmp(sub, "search") == 0 {
        if arg == 0 { return usage(); }
        return cmd_search(arg);
    }
    if strcmp(sub, "info") == 0 {
        if arg == 0 { return usage(); }
        return cmd_info(arg);
    }
    if strcmp(sub, "files") == 0 {
        if arg == 0 { return usage(); }
        return cmd_files(arg);
    }
    if strcmp(sub, "owner") == 0 || strcmp(sub, "which") == 0 {
        if arg == 0 { return usage(); }
        return cmd_owner(arg);
    }
    if strcmp(sub, "verify") == 0 { return cmd_verify(); }
    if strcmp(sub, "repo") == 0 || strcmp(sub, "available") == 0 { return cmd_repo(); }
    if strcmp(sub, "status") == 0 { return cmd_status(); }
    if strcmp(sub, "update") == 0 || strcmp(sub, "reindex") == 0 { return cmd_reindex(); }
    if strcmp(sub, "build") == 0 {
        if arg == 0 { return usage(); }
        return cmd_build(arg);
    }
    if strcmp(sub, "remove") == 0 {
        if arg == 0 { return usage(); }
        return cmd_remove(arg);
    }
    return usage();
}
