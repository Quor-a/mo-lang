# mpkg —— motoko LTS 统一包管理器（墨语言原生）
# 支持：.deb（Ubuntu 24.04 LTS 生态）/.apk（Alpine 生态）/墨语言源码包（lib/mopkg.mo）
#   mpkg install <file.deb|file.apk>   安装到 --root（默认 /tmp/motoko-root）
#   mpkg list                          列出已装包（dpkg 风格数据库）
#   mpkg remove <name>                 按数据库卸载（按记录删文件）
#   mpkg show <name>                   显示包信息
#   mpkg mo-init / mo-fetch ...        墨语言源码包（透传 lib/mopkg 能力见 mopkglib）
# 数据库：$ROOT/var/lib/mpkg/status（dpkg 兼容格式：Package/Version/Architecture/Files）
# data.tar.xz 支持：纯墨 xz 解码器（lib/xz.mo）流式解包（xz_file）。
# 已知限制（如实）：data.tar.zst 暂不支持（当前支持 gzip/xz 与未压缩成员）；
#   依赖解析不做（装 .deb 不检查 Depends）；不执行维护脚本。
import "archive.mo";
import "xz.mo";
import "io.mo";
import "fs.mo";
import "dir.mo";
import "str.mo";

# ---------------------------------------------------------------- 小工具
var ITOA_B: [32] byte;
fn itoa(v: i64) -> ptr { let b: ptr = &ITOA_B; let i: i64 = 0; let v2: i64 = v; if v2 < 0 { store8(b, 45); i = 1; v2 = 0 - v2; } if v2 == 0 { store8(b + i, 48); i = i + 1; } let d: [24] byte; let j: i64 = 0; while v2 > 0 { store8(&d + j, 48 + (v2 - v2 / 10 * 10)); j = j + 1; v2 = v2 / 10; } while j > 0 { j = j - 1; store8(b + i, load8(&d + j)); i = i + 1; } store8(b + i, 0); return b; }
var MOVE_SRC: [64] byte = 0;
fn gzs(t: ptr) -> i64 { syscall(1, 2, t, strlen(t)); return 0; }
fn eputs(s: ptr) -> i64 { syscall(1, 1, s, strlen(s)); return 0; }
fn slen(p: ptr) -> i64 { return strlen(p); }
fn seq(s: ptr, k: ptr) -> i64 {
    let i: i64 = 0;
    while load8(k + i) != 0 {
        if load8(s + i) != load8(k + i) { return 0; }
        i = i + 1;
    }
    return 1;
}
fn seql(s: ptr, k: ptr, n: i64) -> i64 {
    let i: i64 = 0;
    while i < n {
        if load8(s + i) != load8(k + i) { return 0; }
        i = i + 1;
    }
    return 1;
}
fn scpy(d: ptr, s: ptr, n: i64) -> i64 {
    let i: i64 = 0;
    while i < n { store8(d + i, load8(s + i)); i = i + 1; }
    store8(d + n, 0);
    return 0;
}
fn scat(d: ptr, s: ptr) -> i64 {
    let n: i64 = strlen(d);
    scpy(d + n, s, strlen(s));
    return 0;
}

# ---------------------------------------------------------------- 全局
var ROOT: [512] byte = "/tmp/motoko-root";
var PKG: [256] byte;
var VER: [128] byte;
var ARCH: [64] byte;
var FILES: [65536] byte;
var FILES_N: i64 = 0;
var DBB: [262144] byte;
var RAW: [8388608] byte;
var DBN: i64 = 0;
var TMPA: [512] byte;
var TMPB: [512] byte;

# ---------------------------------------------------------------- ar 归档
# .deb = "!<arch>\n" + 60 字节头（name[16] ... size[10]）+ 数据（2 字节对齐）
# 成员内容流式写到 dstpath（不经大缓冲）
fn ar_find_member(deb: ptr, name: ptr, dstpath: ptr) -> i64 {
    let fd: i64 = fopen(deb, 0, 0);
    if fd < 0 { eputs("mpkg: cannot open "); eputs(deb); eputs("\n"); return -1; }
    let magic: [8] byte;
    fread(fd, magic, 8);
    if load8(&magic) != 33 { fclose(fd); return -2; }
    let hdr: [64] byte;
    let ofd: i64 = 0 - 1;
    while 1 == 1 {
        let n: i64 = fread(fd, hdr, 60);
        if n < 60 { break; }
        let sz: i64 = dec_read(&hdr + 48, 10);
        let hname: [20] byte;
        scpy(hname, &hdr, 16);
        trim_sp(hname, 16);
        if seql(hname, name, strlen(name)) == 1 {
            let nx: i64 = load8(hname + strlen(name));
            if nx == 47 || nx == 0 {                # "data.tar.gz" 或旧版 "data.tar.gz/x"
                ofd = fopen(dstpath, 577, 420);
                if ofd < 0 { fclose(fd); return -4; }
                let t: i64 = 0;
                let buf: [65536] byte;
                while t < sz {
                    let chunk: i64 = 65536;
                    if sz - t < chunk { chunk = sz - t; }
                    let m: i64 = fread(fd, buf, chunk);
                    if m <= 0 { break; }
                    fwrite(ofd, buf, m);
                    t = t + m;
                }
                fclose(ofd);
                fclose(fd);
                return sz;
            }
        }
        let pad: i64 = sz & 1;
        if pad == 1 { fread(fd, &magic, 1); }
        syscall(8, fd, sz, 1);   # lseek(fd, sz, SEEK_CUR=1)
    }
    fclose(fd);
    return -3;
}
fn dec_read(buf: ptr, w: i64) -> i64 {
    let n: i64 = 0;
    let i: i64 = 0;
    while i < w {
        let c: i64 = load8(buf + i);
        if c == 32 { if n == 0 { i = i + 1; continue; } }
        if c == 0 { break; }
        if c < 48 { break; }
        if c > 57 { break; }
        n = n * 10 + (c - 48);
        i = i + 1;
    }
    return n;
}
fn trim_sp(buf: ptr, n: i64) -> i64 {
    let e: i64 = n;
    while e > 0 {
        let c: i64 = load8(buf + e - 1);
        if c == 32 { e = e - 1; } else { break; }
    }
    store8(buf + e, 0);
    return 0;
}

# ---------------------------------------------------------------- 控制字段
# 从 control 文本中取 "Field: value"
fn ctrl_get(txt: ptr, field: ptr, out: ptr) -> i64 {
    let pos: i64 = 0;
    let line: [256] byte;
    while 1 == 1 {
        pos = line_at(txt, pos, &line);
        if pos < 0 { return 0; }
        if seq(&line, field) == 1 {
            # deb: "Field: value"（58=':'）；apk .PKGINFO: "field = value"（61='='）
            # 字段名后可能先有空格，跳过再判分隔符
            let v: i64 = &line + strlen(field);
            while load8(v) == 32 { v = v + 1; }
            let c: i64 = load8(v);
            if c == 58 || c == 61 {
                v = v + 1;
                while load8(v) == 32 { v = v + 1; }
                scpy(out, v, strlen(v));
                return 1;
            }
        }
    }
    return 0;
}
fn line_at(txt: ptr, pos: i64, line: ptr) -> i64 {
    if load8(txt + pos) == 0 { return -1; }
    let i: i64 = 0;
    while load8(txt + pos + i) != 0 {
        if load8(txt + pos + i) == 10 { break; }
        store8(line + i, load8(txt + pos + i));
        i = i + 1;
    }
    store8(line + i, 0);
    if load8(txt + pos + i) == 0 { return -1; }
    return pos + i + 1;
}

# ---------------------------------------------------------------- 数据库
fn db_path(out: ptr) -> i64 {
    scpy(out, &ROOT, strlen(&ROOT));
    scat(out, "/var/lib/mpkg/status");
    return 0;
}
fn db_load() -> i64 {
    let p: [512] byte;
    db_path(&p);
    return read_file(&p, DBB, 262144);
}
fn db_save() -> i64 {
    let d1: [512] byte;
    db_path(&d1);
    mkdir_p_parent(&d1);
    let fd: i64 = fopen(&d1, 577, 493);
    if fd < 0 { eputs("mpkg: cannot write status\n"); return 1; }
    fwrite(fd, DBB, DBN);
    fclose(fd);
    return 0;
}
fn mkdir_p_dir(path: ptr) -> i64 {
    # 逐级建目录
    let i: i64 = 1;
    while load8(path + i) != 0 {
        if load8(path + i) == 47 {
            store8(path + i, 0);
            syscall(83, path, 493, 0);
            store8(path + i, 47);
        }
        i = i + 1;
    }
    syscall(83, path, 493, 0);
    return 0;
}
fn root_sub(out: ptr, sub: ptr) -> i64 {
    scpy(out, &ROOT, strlen(&ROOT));
    scat(out, sub);
    return 0;
}

# ---------------------------------------------------------------- install
fn install_deb(deb: ptr) -> i64 {
    FILES_N = 0;
    store8(&FILES, 0);
    # 1) 提取 control.tar.gz → 解出 control 字段
    let cn: i64 = ar_find_member(deb, "control.tar.gz", "/tmp/mpkg_ctrl.tgz");
    if cn < 0 { eputs("mpkg: no control.tar.gz\n"); return 1; }
    if gunzip_file("/tmp/mpkg_ctrl.tgz", "/tmp/mpkg_ctrl.tar") != 0 { eputs("mpkg: gunzip control failed\n"); return 1; }
    read_tmp("/tmp/mpkg_ctrl.tar");
    syscall(80, "/tmp/mpkg_ctrl_x", 0);          # chdir
    mkdir_p_dir("/tmp/mpkg_ctrl_x");
    syscall(80, "/tmp/mpkg_ctrl_x", 0);
    tar_unpack("/tmp/mpkg_ctrl.tar");
    syscall(80, "/", 0);
    let ctrl: [65536] byte;
    read_file("/tmp/mpkg_ctrl_x/./control", &ctrl, 65536);
    if load8(&ctrl) == 0 { read_file("/tmp/mpkg_ctrl_x/control", &ctrl, 65536); }
    ctrl_get(&ctrl, "Package", &PKG);
    ctrl_get(&ctrl, "Version", &VER);
    ctrl_get(&ctrl, "Architecture", &ARCH);
    if load8(&PKG) == 0 { eputs("mpkg: no Package field\n"); return 1; }
    eputs("Installing "); eputs(&PKG); eputs(" "); eputs(&VER); eputs(" ("); eputs(&ARCH); eputs(")\n");
    # 2) 提取 data.tar.gz（或未压缩 data.tar）→ 解包到 ROOT
    let dn: i64 = ar_find_member(deb, "data.tar.gz", "/tmp/mpkg_data.tgz");
    let gzipped: i64 = 1;
    if dn < 0 { dn = ar_find_member(deb, "data.tar.xz", "/tmp/mpkg_data.xz"); gzipped = 2; }
    if dn < 0 {
        dn = ar_find_member(deb, "data.tar", "/tmp/mpkg_data.tar");
        gzipped = 0;
    }
    if dn < 0 { eputs("mpkg: no data.tar(.gz/.xz)\n"); return 1; }
    if gzipped == 2 {
        let xr: i64 = xz_file("/tmp/mpkg_data.xz", "/tmp/mpkg_data.tar");
        if xr != 0 { eputs("mpkg: xz decode data.tar.xz failed rc="); eputs(itoa(xr)); eputs("\n"); return 1; }
    }
    if gzipped == 1 {
        let gr: i64 = gunzip_file("/tmp/mpkg_data.tgz", "/tmp/mpkg_data.tar");
    if gr != 0 { eputs("mpkg: gunzip data failed rc="); eputs(itoa(gr)); eputs("\n"); return 1; }
    }
    tar_list_files("/tmp/mpkg_data.tar");
    mkdir_p_dir(&ROOT);
    let sub: [512] byte;
    root_sub(&sub, "/tmp/extract");
    syscall(83, "/tmp/mpkg_x", 493, 0);
    syscall(80, "/tmp/mpkg_x", 0);
    tar_unpack("/tmp/mpkg_data.tar");
    syscall(80, "/", 0);
    scpy(&MOVE_SRC, "/tmp/mpkg_x/", 12);
    # 3) /tmp/mpkg_x 内容移动进 ROOT（按 tar 记录的文件名）
    move_into_root();
    # 4) 写数据库
    return db_record();
}
fn write_tmp(path: ptr, buf: ptr, n: i64) -> i64 {
    let fd: i64 = fopen(path, 577, 420);
    if fd < 0 { return -1; }
    fwrite(fd, buf, n);
    fclose(fd);
    return 0;
}
fn read_tmp(path: ptr) -> i64 { return 0; }
fn tar_list_files(tarpath: ptr) -> i64 {
    # 扫 tar 头，把每个条目名登记进 FILES（供 move + 卸载）
    let fd: i64 = fopen(tarpath, 0, 0);
    if fd < 0 { return 0; }
    let hdr: [512] byte;
    let skb: [65536] byte;
    while 1 == 1 {
        let n: i64 = fread(fd, &hdr, 512);
        if n < 512 { break; }
        if load8(&hdr) == 0 { break; }
        let sz: i64 = octv(&hdr + 124, 12);
        let typ: i64 = load8(&hdr + 156);
        let nam: [256] byte;
        scpy(&nam, &hdr, 100);
        trim_sp(&nam, 100);
        if typ == 48 || typ == 0 {
            let l: i64 = strlen(&nam);
            if load8(&nam + 1) == 47 { scpy(&FILES + FILES_N, &nam + 2, l - 2); }
            else { scpy(&FILES + FILES_N, &nam, l); }
            FILES_N = FILES_N + strlen(&FILES + FILES_N) + 1;
            if FILES_N > 60000 { break; }
        }
        let pad: i64 = (512 - (sz & 511)) & 511;
        if pad > 0 { fread(fd, &hdr, pad); }
        let sk: i64 = sz;
        while sk > 0 {
            let chunk: i64 = 65536;
            if sk < chunk { chunk = sk; }
            fread(fd, skb, chunk);
            sk = sk - chunk;
        }
    }
    fclose(fd);
    store8(&FILES + FILES_N, 0);
    return 0;
}
fn octv(buf: ptr, w: i64) -> i64 {
    let n: i64 = 0;
    let i: i64 = 0;
    while i < w {
        let c: i64 = load8(buf + i);
        if c == 0 || c == 32 { break; }
        if c < 48 || c > 55 { break; }
        n = n * 8 + (c - 48);
        i = i + 1;
    }
    return n;
}
fn move_into_root() -> i64 {
    let i: i64 = 0;
    let dst: [1024] byte;
    while i < FILES_N {
        let f: ptr = &FILES + i;
        root_sub(&dst, "/");
        scat(&dst, f);
        let p: [1024] byte;
        scpy(&p, &MOVE_SRC, strlen(&MOVE_SRC));
        scat(&p, f);
        mkdir_p_parent(&dst);
        if rename(&p, &dst) != 0 {
            eputs("mpkg: move failed: "); eputs(&dst); eputs("\n");
        }
        i = i + strlen(f) + 1;
    }
    return 0;
}
fn mkdir_p_parent(path: ptr) -> i64 {
    let i: i64 = strlen(path);
    while i > 0 {
        if load8(path + i) == 47 { break; }
        i = i - 1;
    }
    if i == 0 { return 0; }
    store8(path + i, 0);
    mkdir_p_dir(path);
    store8(path + i, 47);
    return 0;
}
fn db_record() -> i64 {
    DBN = db_load();
    if DBN < 0 { DBN = 0; }
    scat2("Package: ");
    scat2(&PKG);
    scat2("\nVersion: ");
    scat2(&VER);
    scat2("\nArchitecture: ");
    scat2(&ARCH);
    scat2("\nStatus: install ok installed\nFiles:\n");
    let j: i64 = 0;
    while j < FILES_N {
        scat2(&FILES + j);
        scat2("\n");
        j = j + strlen(&FILES + j) + 1;
    }
    scat2("\n");
    return db_save();
}
fn scat2(s: ptr) -> i64 {
    let l: i64 = strlen(s);
    scpy(DBB + DBN, s, l);
    DBN = DBN + l;
    return 0;
}

# ---------------------------------------------------------------- install apk
# .apk = 多个 tar.gz 段拼接：signature / control.tar.gz / data.tar.gz
# 本实现取第 2 段为 control（.PKGINFO）、第 3 段为 data
fn install_apk(apk: ptr) -> i64 {
    FILES_N = 0;
    store8(&FILES, 0);
    # 全文读入（≤8MB，数据段预算内）
    let n: i64 = read_all(apk, RAW, 8388608);
    if n < 0 { eputs("mpkg: cannot open\n"); return 1; }
    # 找第 2、3 个 gzip 成员起点（1f 8b 08 扫描，成员头后首字节是 tar 名字段 '0' 或 global header）
    # apk = 3 个 gzip 成员：0=签名 1=control.tar 2=data.tar（按成员号解）
    if load8(RAW) != 31 { eputs("mpkg: not gzip\n"); return 1; }
    write_tmp("/tmp/mpkg_apk_full", RAW, n);
    GZ_ONLY = 1;
    GZ_TGT = 1;
    if gunzip_file("/tmp/mpkg_apk_full", "/tmp/mpkg_apk_ctrl.tar") != 0 { eputs("mpkg: ctrl gunzip failed\n"); return 1; }
    GZ_TGT = 2;
    if gunzip_file("/tmp/mpkg_apk_full", "/tmp/mpkg_apk_data.tar") != 0 { eputs("mpkg: data gunzip failed\n"); return 1; }
    GZ_ONLY = 0;
    GZ_TGT = 1073741822;
    # control：.PKGINFO
    syscall(83, "/tmp/mpkg_ak", 493, 0);
    syscall(80, "/tmp/mpkg_ak", 0);
    tar_unpack("/tmp/mpkg_apk_ctrl.tar");
    syscall(80, "/", 0);
    let ctrl: [65536] byte;
    let r: i64 = read_file("/tmp/mpkg_ak/.PKGINFO", &ctrl, 65536);
    if r <= 0 { read_file("/tmp/mpkg_ak/./.PKGINFO", &ctrl, 65536); }
    ctrl_get(&ctrl, "pkgname", &PKG);
    ctrl_get(&ctrl, "pkgver", &VER);
    ctrl_get(&ctrl, "arch", &ARCH);
    if load8(&PKG) == 0 { eputs("mpkg: no pkgname\n"); return 1; }
    eputs("Installing "); eputs(&PKG); eputs(" "); eputs(&VER); eputs(" (apk)\n");
    tar_list_files("/tmp/mpkg_apk_data.tar");
    mkdir_p_dir(&ROOT);
    syscall(83, "/tmp/mpkg_ax", 493, 0);
    syscall(80, "/tmp/mpkg_ax", 0);
    tar_unpack("/tmp/mpkg_apk_data.tar");
    syscall(80, "/", 0);
    scpy(&MOVE_SRC, "/tmp/mpkg_ax/", 13);
    move_into_root();
    return db_record();
}
fn read_all(path: ptr, buf: ptr, cap: i64) -> i64 {
    let fd: i64 = fopen(path, 0, 0);
    if fd < 0 { return -1; }
    let got: i64 = 0;
    while 1 == 1 {
        let m: i64 = fread(fd, buf + got, 1048576);
        if m <= 0 { break; }
        got = got + m;
        if got > cap - 65536 { break; }
    }
    fclose(fd);
    return got;
}
fn gz_member(buf: ptr, n: i64, want: i64) -> i64 {
    let i: i64 = 0;
    let cnt: i64 = 0;
    while i + 2 < n {
        if load8(buf + i) == 31 {
            if load8(buf + i + 1) == 139 {
                if load8(buf + i + 2) == 8 {   # deflate
                    # tar 成员名首字节是 '0'(0x30) 或 '\0'（global header）
                    let nb: i64 = load8(buf + i + 10);
                    if nb == 48 || nb == 0 {
                        if cnt == want { return i; }
                        cnt = cnt + 1;
                    }
                }
            }
        }
        i = i + 1;
    }
    return -1;
}
fn slice_to(buf: ptr, a: i64, b: i64, path: ptr) -> i64 {
    let fd: i64 = fopen(path, 577, 420);
    if fd < 0 { return -1; }
    fwrite(fd, buf + a, b - a);
    fclose(fd);
    return 0;
}

# ---------------------------------------------------------------- list / remove / show
fn cmd_list() -> i64 {
    let n: i64 = db_load();
    if n <= 0 { eputs("mpkg: no packages installed\n"); return 0; }
    let i: i64 = 0;
    while i < n {
        if seql(DBB + i, "Package: ", 9) == 1 {
            let e: i64 = i + 9;
            while e < n {
                if load8(DBB + e) == 10 { break; }
                e = e + 1;
            }
            syscall(1, 1, DBB + i + 9, e - i - 9);
            eputs("\n");
        }
        i = i + 1;
    }
    return 0;
}
fn cmd_show(name: ptr) -> i64 {
    let n: i64 = db_load();
    if n <= 0 { eputs("mpkg: not installed\n"); return 1; }
    let key: [64] byte;
    scpy(&key, "Package: ", 9);
    scat(&key, name);
    let i: i64 = 0;
    while i < n {
        if seq(DBB + i, &key) == 1 {
            let s: i64 = i;
            let e: i64 = i;
            let nl2: i64 = 0;
            while e < n {
                if load8(DBB + e) == 10 {
                    nl2 = nl2 + 1;
                    if e + 1 < n {
                        if load8(DBB + e + 1) == 10 { e = e + 1; break; }
                    }
                    if e + 1 >= n { break; }
                }
                e = e + 1;
            }
            syscall(1, 1, DBB + s, e - s + 1);
            return 0;
        }
        i = i + 1;
    }
    eputs("mpkg: not installed\n");
    return 1;
}
fn cmd_remove(name: ptr) -> i64 {
    let n: i64 = db_load();
    if n <= 0 { eputs("mpkg: not installed\n"); return 1; }
    let key: [64] byte;
    scpy(&key, "Package: ", 9);
    scat(&key, name);
    let i: i64 = 0;
    let found: i64 = -1;
    while i < n {
        if seq(DBB + i, &key) == 1 { found = i; break; }
        i = i + 1;
    }
    if found < 0 { eputs("mpkg: not installed\n"); return 1; }
    # 从记录里取文件列表删除
    let e: i64 = found;
    let sec: i64 = 0;
    while e < n {
        if load8(DBB + e) == 10 {
            if e > 0 { if load8(DBB + e - 1) == 10 { if load8(DBB + e - 2) == 10 { break; } } }
        }
        e = e + 1;
    }
    # 找 Files:\n 段
    let j: i64 = found;
    let fl: i64 = -1;
    while j < e {
        if seq(DBB + j, "Files:\n") == 1 { fl = j + 7; break; }
        j = j + 1;
    }
    if fl >= 0 {
        while fl < e {
            let s: i64 = fl;
            while fl < e {
                if load8(DBB + fl) == 10 { break; }
                fl = fl + 1;
            }
            if fl > s {
                let dst: [1024] byte;
                let el: i64 = fl - s;
                root_sub(&dst, "/");
                scpy(&dst + strlen(&dst), DBB + s, el);
                store8(&dst + strlen(&ROOT) + 1 + el, 0);
                unlink(&dst);
            }
            fl = fl + 1;
        }
    }
    eputs("removed "); eputs(name); eputs("\n");
    # 从库里删记录
    DBN = 0;
    j = 0;
    while j < n {
        # 找记录边界：包记录到空行结束
        let rs: i64 = j;
        let re: i64 = j;
        while re < n {
            if load8(DBB + re) == 10 {
                if re + 1 < n { if load8(DBB + re + 1) == 10 { re = re + 1; break; } }
                if re == n - 1 { break; }
            }
            re = re + 1;
        }
        if seq(DBB + rs, &key) == 0 {
            scpy(DBB + DBN, DBB + rs, re - rs + 1);
            DBN = DBN + (re - rs + 1);
        }
        j = re + 1;
    }
    return db_save();
}

# ---------------------------------------------------------------- main
fn main() -> i64 {
    if argc() < 2 { eputs("mpkg (motoko LTS) — deb/apk/mo package manager\nusage: mpkg install <file.deb|file.apk> [--root DIR] | list | show NAME | remove NAME\n"); return 2; }
    # 全局扫描 --root=（install/list/show/remove 都支持）
    let ai: i64 = 1;
    while ai < argc() {
        if seq(argv(ai), "--root=") == 1 { scpy(&ROOT, argv(ai) + 7, strlen(argv(ai)) - 7); }
        ai = ai + 1;
    }
    let cmd: ptr = argv(1);
    if seq(cmd, "install") == 1 {
        if argc() < 3 { eputs("mpkg: install needs a file\n"); return 2; }
        let i: i64 = 2;
        let f: ptr = argv(2);
        while i < argc() {
            if seq(argv(i), "--root=") == 0 { f = argv(i); }
            i = i + 1;
        }
        let t: [8] byte;
        scpy(&t, f + strlen(f) - 4, 4);
        if seql(&t, ".deb", 4) == 1 { return install_deb(f); }
        if seql(&t, ".apk", 4) == 1 { return install_apk(f); }
        eputs("mpkg: unsupported format (need .deb/.apk)\n");
        return 2;
    }
    if seq(cmd, "list") == 1 { return cmd_list(); }
    if seq(cmd, "show") == 1 {
        if argc() < 3 { eputs("mpkg: show needs a name\n"); return 2; }
        return cmd_show(argv(2));
    }
    if seq(cmd, "remove") == 1 {
        if argc() < 3 { eputs("mpkg: remove needs a name\n"); return 2; }
        return cmd_remove(argv(2));
    }
    eputs("mpkg: unknown command\n");
    return 2;
}
