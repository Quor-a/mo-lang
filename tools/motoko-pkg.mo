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
        if load8(files + p) == 0 || load8(files + p) == 124 {
            if p > st {
                memcpy(&F1, files + st, p - st);
                store8(&F1 + (p - st), 0);
                pj3(&F2, &ROOT, "/", &F1);
                fs_rm(&F2); clean_dirs(&F1); clean_dirs(&F1);
            }
            if load8(files + p) == 0 { break; }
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
            while s + p < e {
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
                while fp < e {
                    if load8(&DBF + fp) == 124 {
                        memcpy(&F1, &DBF + fs2, fp - fs2);
                        store8(&F1 + (fp - fs2), 0);
                        pj3(&F2, &ROOT, "/", &F1);
                        fs_rm(&F2); clean_dirs(&F1);
                        fs2 = fp + 1;
                    }
                    fp = fp + 1;
                }
                if e > fs2 {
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

fn db_add_line(name: i64, ver: i64, files: i64) -> i64 {
    let ln: i64 = pj3(&LN, name, "\t", ver);
    store8(&LN + ln, 9);
    let i: i64 = 0;
    while load8(files + i) != 0 { store8(&LN + ln + 1 + i, load8(files + i)); i = i + 1; }
    store8(&LN + ln + 1 + i, 10);
    store8(&LN + ln + 2 + i, 0);
    let fd: i64 = fopen(dbpath(), 1089, 420);
    if fd < 0 { return 0 - 1; }
    fwrite(fd, &LN, ln + i + 2);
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

fn is_mpk(nm: i64) -> i64 {
    let l: i64 = 0;
    while load8(nm + l) != 0 { l = l + 1; }
    if l < 5 { return 0; }
    if load8(nm + l - 4) != 46 { return 0; }
    if load8(nm + l - 3) != 109 { return 0; }
    if load8(nm + l - 2) != 112 { return 0; }
    if load8(nm + l - 1) != 107 { return 0; }
    return 1;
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

fn cmd_install(spec: i64) -> i64 {
    # 相对路径先解析成绝对（后面要 chdir）
    let abs: [1024] byte = 0;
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
            ok = repo_find(&pre, &abs);
        }
        if ok == 0 {
            print("仓库里没有这个包："); print(spec); print_nl();
            print("提示：motoko pkg available\n");
            return 1;
        }
    }

    let w: [1024] byte = 0;
    pj3(&w, &ROOT, "/tmp/mpkw", "");
    fs_mkdir_p(&w);

    # 容器判定：gzip（1f 8b）先解压；裸 tar 直接读
    let fd: i64 = fopen(&abs, 0, 0);
    if fd < 0 { print("打不开包文件\n"); return 1; }
    let mb: [2] byte = 0;
    fread(fd, &mb, 2);
    fclose(fd);

    if syscall(80, &w, 0, 0, 0, 0, 0) < 0 { print("无法进入解包目录\n"); return 1; }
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
    if mf_get(&mfp, "NAME") == 0 { print(".mpk 缺少 manifest NAME\n"); return 1; }
    let name: [256] byte = 0;
    pj(&name, &VAL, "");
    let ver: [64] byte = 0;
    if mf_get(&mfp, "VERSION") == 1 { pj(&ver, &VAL, ""); } else { pj(&ver, "0", ""); }

    let pl: [1024] byte = 0;
    pj(&pl, &w, "/payload");
    if is_dir(&pl) == 0 { print(".mpk 缺少 payload/\n"); return 1; }

    let dbd: [1024] byte = 0;
    pj3(&dbd, &ROOT, "/var/lib/motoko", "");
    fs_mkdir_p(&dbd);
    db_filter(&name);

    # 覆盖到根
    copy_tree(&pl, &ROOT);

    FOFF = 0;
    store8(&FLIST, 0);
    collect(&pl, "");
    store8(&FLIST + FOFF, 0);
    db_add_line(&name, &ver, &FLIST);

    rm_tree(&w);
    print("已安装 ");
    print(&name);
    print(" ");
    print(&ver);
    print("（墨语言实现，纯 syscall）\n");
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
    if l < 5 { return 0; }
    memcpy(out, nn, l - 4);
    store8(out + (l - 4), 0);
    return l - 4;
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
    while load8(&row + p) != 0 {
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
            while fe < e && load8(&DBF + fe) != 124 { fe = fe + 1; }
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
        while s + p < e {
            let fs0: i64 = s + p;
            let fe: i64 = fs0;
            while fe < e && load8(&DBF + fe) != 124 { fe = fe + 1; }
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
            p = fe - s + 1;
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
    let pre: [256] byte = 0;
    pj(&pre, name, "-");
    let abs: [1024] byte = 0;
    if repo_find(&pre, &abs) == 0 { print("仓库里没有这个包："); print(name); print_nl(); return 1; }
    let w: [1024] byte = 0;
    pj3(&w, &ROOT, "/tmp/mpki", "");
    fs_mkdir_p(&w);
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
    print("包文件: ");
    print(&abs);
    print_nl();
    print(&mf);
    print_nl();
    rm_tree(&w);
    syscall(80, "/", 0, 0, 0, 0, 0);
    return 0;
}

fn usage() -> i64 {
    print("用法：motoko-pkg install <包|文件> | list | available | search <词> | info <包> | files <包> | owner <路径> | verify | remove <包>  [--root R]\n");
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
    if strcmp(sub, "remove") == 0 {
        if arg == 0 { return usage(); }
        return cmd_remove(arg);
    }
    return usage();
}
