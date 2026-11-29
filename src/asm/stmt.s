    .include "consts.s"
##############################################################################
#  stmt.s -- 语句 / 块 / 函数 / 顶层
##############################################################################
    .section .data
    .globl frame_patch
frame_patch: .quad 0

    .text

##############################################################################
#  parse_program
##############################################################################
    .globl parse_program
parse_program:
    call predeclare
    call next_token
.Lt1:
    movq tok_kind(%rip), %rax
    testq %rax, %rax
    jz .Lt_done
    leaq S_var(%rip), %rsi
    call tok_is
    testq %rax, %rax
    jnz .Lt_var
    leaq S_fn(%rip), %rsi
    call tok_is
    testq %rax, %rax
    jnz .Lt_fn
    call syntax_error
.Lt_var:
    call parse_global
    jmp .Lt1
.Lt_fn:
    call parse_func
    jmp .Lt1
.Lt_done:
    ret

##############################################################################
#  parse_global :  var name : i64 = <整数|字符串> ;
##############################################################################
    .globl parse_global
parse_global:
    pushq %rbx
    subq $272, %rsp
    call next_token                  # 吃掉 'var'
    movq tok_kind(%rip), %rax
    cmpq $1, %rax
    je .Lg_ok
    call syntax_error
.Lg_ok:
    leaq tokbuf(%rip), %rsi
    leaq (%rsp), %rdi
    call memcpy_ex
    call next_token
    leaq S_colon(%rip), %rsi
    call expect
    # ---- 数组全局：var name : [ N ] i64|byte = 0 ; ----
    leaq S_lbrack(%rip), %rsi
    call tok_is
    testq %rax, %rax
    jnz .Lg_array
    movq $8, cur_esz(%rip)
    movq $0, cur_arr(%rip)
    leaq S_i64(%rip), %rsi
    call expect
    leaq S_eq(%rip), %rsi
    call expect
    jmp .Lg_alloc
.Lg_array:
    call next_token                  # 吃 '['
    movq tok_kind(%rip), %rax
    cmpq $2, %rax
    je .Lg_arr_n
    call syntax_error
.Lg_arr_n:
    movq tok_ival(%rip), %rbx        # rbx = N
    call next_token
    leaq S_rbrack(%rip), %rsi
    call expect
    leaq S_i64(%rip), %rsi
    call tok_is
    testq %rax, %rax
    jnz .Lg_arr_8
    leaq S_byte(%rip), %rsi
    call tok_is
    testq %rax, %rax
    jnz .Lg_arr_1
    call syntax_error
.Lg_arr_8:
    movq $8, cur_esz(%rip)
    movq $1, cur_arr(%rip)
    jmp .Lg_arr_t
.Lg_arr_1:
    movq $1, cur_esz(%rip)
    movq $1, cur_arr(%rip)
.Lg_arr_t:
    call next_token                  # 吃类型名
    leaq S_eq(%rip), %rsi
    call expect
    movq tok_kind(%rip), %rax        # 只支持 "= 0"
    cmpq $2, %rax
    je .Lg_arr_z
    call syntax_error
.Lg_arr_z:
    call next_token                  # 吃 0
    leaq S_semi(%rip), %rsi
    call expect
    # 预留 N*esz 字节（databuf 是 BSS 零页：推进 data_len 即零初始化）
    movq data_len(%rip), %rax
    addq $15, %rax
    andq $-16, %rax                  # 对齐 16（与 moc data_align 一致）
    movq cur_esz(%rip), %rcx
    imulq %rcx, %rbx                 # rbx = N*esz
    addq %rbx, %rax
    movq %rax, data_len(%rip)
    subq %rbx, %rax                  # start
    addq $DATA_VADDR, %rax
    movq %rax, 256(%rsp)
    leaq (%rsp), %rdi
    movq $2, %rsi
    movq 256(%rsp), %rdx
    xorq %rcx, %rcx
    call sym_add
    movq $8, cur_esz(%rip)
    movq $0, cur_arr(%rip)
    addq $272, %rsp
    popq %rbx
    ret
.Lg_alloc:
    # 分配数据槽
    # 🔴 必须对齐到 16，与 moc 的 data_align(16) 完全一致。
    #    不对齐的话 seed 与 moc 编译 compiler.mo 得到的数据段布局不同
    #    —— 自举直接不一致（"改编译期副作用要两边同步"再次应验）。
    #    对齐的原因见 compiler_part5.mo 里 data_align 的注释
    #    （pthread_mutex_t 里的 futex word 要求地址对齐）。
    movq data_len(%rip), %rbx
    addq $15, %rbx
    andq $-16, %rbx
    movq %rbx, data_len(%rip)
    movq %rbx, %rax
    addq $DATA_VADDR, %rax           # 绝对地址
    movq %rax, 256(%rsp)
    # 值
    movq tok_kind(%rip), %rax
    cmpq $2, %rax
    je .Lg_int
    cmpq $3, %rax
    je .Lg_str
    call syntax_error
.Lg_int:
    movq tok_ival(%rip), %rdi
    jmp .Lg_emit
.Lg_str:
    movq tok_ival(%rip), %rdi
.Lg_emit:
    call dquad
    call next_token
    leaq S_semi(%rip), %rsi
    call expect
    # sym_add(name, kind=2, addr, 0)
    leaq (%rsp), %rdi
    movq $2, %rsi
    movq 256(%rsp), %rdx
    xorq %rcx, %rcx
    call sym_add
    addq $272, %rsp
    popq %rbx
    ret

##############################################################################
#  parse_func
##############################################################################
    .globl parse_func
parse_func:
    pushq %rbx
    subq $560, %rsp
    #  (%rsp)[0..255]   函数名
    #  256(%rsp)        nsym_base
    #  264(%rsp)        nparams
    #  272(%rsp)        函数地址
    #  280(%rsp)        nsym_after_fn
    #  288(%rsp)[0..255] 参数名
    call next_token                  # 吃掉 'fn'
    movq tok_kind(%rip), %rax
    cmpq $1, %rax
    je .Lf_nok
    call syntax_error
.Lf_nok:
    leaq tokbuf(%rip), %rsi
    leaq (%rsp), %rdi
    call memcpy_ex
    call next_token
    leaq S_lp(%rip), %rsi
    call expect
    movq nsym(%rip), %rax
    movq %rax, 256(%rsp)
    movq $1, cur_depth(%rip)
    # 🔴 rbx 保存槽固定占 [rbp-8]（g_prologue 里 push rbx 在 sub rsp 之前）。
    #    局部变量必须从 [rbp-16] 起 —— 沿用 -8 会把第一个局部变量写进
    #    rbx 槽（与 moc 必须一致，否则自举挂）。
    movq $-16, cur_fn_off(%rip)
    movq $0, 264(%rsp)
    # --- 先登记函数符号（允许递归/前向调用） ---
    movq code_len(%rip), %rax
    addq $CODE_OFF, %rax
    addq $CODE_VADDR, %rax
    movq %rax, 272(%rsp)
    leaq (%rsp), %rdi
    call sym_lookup_func
    cmpq $-1, %rax
    je .Lf_new
    # 已预声明：更新地址
    leaq sym_addr(%rip), %r9
    movq 272(%rsp), %r10
    movq %r10, (%r9,%rax,8)
    jmp .Lf_after
.Lf_new:
    leaq (%rsp), %rdi
    movq $0, %rsi
    movq 272(%rsp), %rdx
    movq $0, %rcx
    call sym_add
.Lf_after:
    movq nsym(%rip), %rax
    movq %rax, 280(%rsp)
    # --- 参数 ---
    movq $16, %rbx
.Lf_p1:
    leaq S_rp(%rip), %rsi
    call tok_is
    testq %rax, %rax
    jnz .Lf_pdone
    movq tok_kind(%rip), %rax
    cmpq $1, %rax
    je .Lf_pok
    call syntax_error
.Lf_pok:
    leaq tokbuf(%rip), %rsi
    leaq 288(%rsp), %rdi
    call memcpy_ex
    call next_token
    leaq S_colon(%rip), %rsi
    call expect
    leaq S_i64(%rip), %rsi
    call expect
    leaq 288(%rsp), %rdi
    movq $1, %rsi
    movq cur_fn_off(%rip), %rdx
    movq %rdx, %rax
    subq $8, %rax
    movq %rax, cur_fn_off(%rip)
    xorq %rcx, %rcx
    call sym_add
    movq 264(%rsp), %rax
    incq %rax
    movq %rax, 264(%rsp)
    leaq S_comma(%rip), %rsi
    call accept
    testq %rax, %rax
    jnz .Lf_p1
.Lf_pdone:
    leaq S_rp(%rip), %rsi
    call expect
    leaq S_arrow(%rip), %rsi
    call expect
    leaq S_i64(%rip), %rsi
    call expect
    # 回填 npar
    movq nsym(%rip), %rax
    decq %rax                        # 参数区里没有函数符号，需定位函数符号
    # 函数符号索引
    leaq (%rsp), %rdi
    call sym_lookup_func
    movq %rax, 288+256(%rsp)
    leaq sym_npar(%rip), %r9
    movq 264(%rsp), %r10
    movq %r10, (%r9,%rax,8)
    # --- prologue ---
    movb $0x55, %dil
    call emit1
    movb $0x48, %dil
    call emit1
    movb $0x89, %dil
    call emit1
    movb $0xe5, %dil
    call emit1
    movb $0x53, %dil                 # push rbx（callee-saved，栈顶缓存会改它）
    call emit1
    movb $0x48, %dil
    call emit1
    movb $0x81, %dil
    call emit1
    movb $0xec, %dil
    call emit1
    movq code_len(%rip), %rax
    movq %rax, frame_patch(%rip)
    xorq %rdi, %rdi
    call emit4
    # --- 把寄存器传入的参数写入各自栈槽 ---
    pushq %r14
    movq $0, %r14
.Lf_save:
    movq 272(%rsp), %rax
    movq %rax, %r15                # 参数总数，供 emit_store_arg 计算栈上偏移
    cmpq %r14, %rax
    jbe .Lf_save_done
    movq %r14, %rdi
    imulq $8, %rdi
    addq $16, %rdi              # 🔴 参数槽从 [rbp-16] 起：[rbp-8] 是 rbx 保存槽
    negq %rdi
    movq %r14, %rsi
    movq %r15, %rdx
    call emit_store_arg
    incq %r14
    jmp .Lf_save
.Lf_save_done:
    popq %r14
    # --- body ---
    movq $2, %rdi
    call parse_block
    # --- 回填帧大小 ---
    movq cur_fn_off(%rip), %rax
    negq %rax
    # 🔴 序言多了一个 push rbx：进入函数体时 rsp = rbp - 8 - frame，
    #    要满足 call 时 rsp%16==0，frame 必须 ≡ 8 (mod 16)。
    #    仍按 ≡ 0 对齐会整体偏 8 字节（与 moc 不一致，自举直接挂）。
    addq $7, %rax
    andq $-16, %rax
    addq $8, %rax
    leaq codebuf(%rip), %r8
    movq frame_patch(%rip), %r9
    movl %eax, (%r8,%r9)
    # --- epilogue ---
    call g_epilogue
    # --- 恢复符号表 ---
    movq 280(%rsp), %rax
    movq %rax, nsym(%rip)
    movq $0, cur_depth(%rip)
    addq $560, %rsp
    popq %rbx
    ret

##############################################################################
#  parse_block(rdi=depth)
##############################################################################
    .globl parse_block
parse_block:
    pushq %rbx
    pushq %r12
    movq %rdi, %rbx
    movq cur_depth(%rip), %r12
    movq %rbx, cur_depth(%rip)
    leaq S_lb(%rip), %rsi
    call expect
.Lb1:
    leaq S_rb(%rip), %rsi
    call tok_is
    testq %rax, %rax
    jnz .Lb_done
    call parse_stmt
    jmp .Lb1
.Lb_done:
    call next_token
    movq %rbx, %rdi
    call sym_pop_scope
    movq %r12, cur_depth(%rip)
    popq %r12
    popq %rbx
    ret

##############################################################################
#  parse_stmt
##############################################################################
    .globl parse_stmt
    .globl compound_op
compound_op:
    leaq S_addeq(%rip), %rsi
    call tok_is
    testq %rax, %rax
    jnz .Lco1
    leaq S_subeq(%rip), %rsi
    call tok_is
    testq %rax, %rax
    jnz .Lco2
    leaq S_muleq(%rip), %rsi
    call tok_is
    testq %rax, %rax
    jnz .Lco3
    leaq S_diveq(%rip), %rsi
    call tok_is
    testq %rax, %rax
    jnz .Lco4
    leaq S_modeq(%rip), %rsi
    call tok_is
    testq %rax, %rax
    jnz .Lco5
    leaq S_andeq(%rip), %rsi
    call tok_is
    testq %rax, %rax
    jnz .Lco6
    leaq S_oreq(%rip), %rsi
    call tok_is
    testq %rax, %rax
    jnz .Lco7
    leaq S_xoreq(%rip), %rsi
    call tok_is
    testq %rax, %rax
    jnz .Lco8
    xorq %rax, %rax
    ret
.Lco1:
    movq $1, %rax
    ret
.Lco2:
    movq $2, %rax
    ret
.Lco3:
    movq $3, %rax
    ret
.Lco4:
    movq $4, %rax
    ret
.Lco5:
    movq $5, %rax
    ret
.Lco6:
    movq $6, %rax
    ret
.Lco7:
    movq $7, %rax
    ret
.Lco8:
    movq $8, %rax
    ret

parse_stmt:
    subq $288, %rsp
    #  (%rsp)[0..255]  名字/label 槽
    #  256(%rsp) label A / 264(%rsp) label B / 272(%rsp) sym / 280(%rsp) pos
    leaq S_break(%rip), %rsi
    call accept
    testq %rax, %rax
    jnz .Ls_break
    leaq S_cont(%rip), %rsi
    call accept
    testq %rax, %rax
    jnz .Ls_cont
    leaq S_let(%rip), %rsi
    call tok_is
    testq %rax, %rax
    jnz .Ls_let
    leaq S_if(%rip), %rsi
    call tok_is
    testq %rax, %rax
    jnz .Ls_if
    leaq S_while(%rip), %rsi
    call tok_is
    testq %rax, %rax
    jnz .Ls_while
    leaq S_return(%rip), %rsi
    call tok_is
    testq %rax, %rax
    jnz .Ls_return
    # ---- 裸 { } 块语句（punct kind 4，须在 kind==1 判断前）----
    leaq S_lb(%rip), %rsi
    call tok_is
    testq %rax, %rax
    jnz .Ls_block
    movq tok_kind(%rip), %rax
    cmpq $1, %rax
    jne .Ls_exprstmt
    leaq tokbuf(%rip), %rsi
    leaq (%rsp), %rdi
    call memcpy_ex
    movq tok_pos(%rip), %rax
    movq %rax, 280(%rsp)
    call next_token
    leaq S_eq(%rip), %rsi
    call tok_is
    testq %rax, %rax
    jnz .Ls_assign
    leaq S_lbrack(%rip), %rsi
    call tok_is
    testq %rax, %rax
    jnz .Lsa_index
    call compound_op
    testq %rax, %rax
    jnz .Ls_compound
    movq 280(%rsp), %rdi
    call set_pos
    jmp .Ls_exprstmt
.Ls_block:
    movq cur_depth(%rip), %rdi
    call parse_block
    jmp .Ls_done
.Ls_done:
    addq $288, %rsp
    ret

    # ---- let ----
.Ls_let:
    call next_token
    movq tok_kind(%rip), %rax
    cmpq $1, %rax
    je .Lsl_ok
    call syntax_error
.Lsl_ok:
    leaq tokbuf(%rip), %rsi
    leaq (%rsp), %rdi
    call memcpy_ex
    call next_token
    # 有类型标注 ":" 走 typed；否则 let n = 0; 直接推断 i64
    leaq S_colon(%rip), %rsi
    call tok_is
    testq %rax, %rax
    jnz .Lsl_typed
    movq $8, cur_esz(%rip)
    movq $0, cur_arr(%rip)
    leaq S_eq(%rip), %rsi
    call expect
    jmp .Lsl_have_eq
.Lsl_typed:
    leaq S_colon(%rip), %rsi
    call expect
    # ---- 数组局部：let name : [ N ] i64|byte = 0 ; ----
    leaq S_lbrack(%rip), %rsi
    call tok_is
    testq %rax, %rax
    jnz .Lsl_arr
    movq $8, cur_esz(%rip)
    movq $0, cur_arr(%rip)
    leaq S_i64(%rip), %rsi
    call expect
    leaq S_eq(%rip), %rsi
    call expect
.Lsl_have_eq:
    call parse_expr
    leaq S_semi(%rip), %rsi
    call expect
    # 分配局部槽
    movq cur_fn_off(%rip), %rdx
    movq %rdx, %rax
    subq $8, %rax
    movq %rax, cur_fn_off(%rip)
    leaq (%rsp), %rdi
    movq $1, %rsi
    xorq %rcx, %rcx
    call sym_add
    movq %rdx, %rdi
    call g_store_local
    movq $8, cur_esz(%rip)
    movq $0, cur_arr(%rip)
    jmp .Ls_done
.Lsl_arr:
    call next_token                  # 吃 '['
    movq tok_kind(%rip), %rax
    cmpq $2, %rax
    je .Lsl_arr_n
    call syntax_error
.Lsl_arr_n:
    movq tok_ival(%rip), %rbx        # N
    call next_token
    leaq S_rbrack(%rip), %rsi
    call expect
    leaq S_i64(%rip), %rsi
    call tok_is
    testq %rax, %rax
    jnz .Lsl_arr_8
    leaq S_byte(%rip), %rsi
    call tok_is
    testq %rax, %rax
    jnz .Lsl_arr_1
    call syntax_error
.Lsl_arr_8:
    movq $8, 264(%rsp)
    movq $1, cur_arr(%rip)               # esz 存栈（跨 next_token 安全）
    jmp .Lsl_arr_t
.Lsl_arr_1:
    movq $1, 264(%rsp)
    movq $1, cur_arr(%rip)
.Lsl_arr_t:
    call next_token                  # 吃类型名
    leaq S_semi(%rip), %rsi
    call tok_is
    testq %rax, %rax
    jnz .Lsl_arr_eatsemi             # let a: [N] T;  无初始化
    leaq S_eq(%rip), %rsi
    call expect
    movq tok_kind(%rip), %rax        # "= 0"
    cmpq $2, %rax
    je .Lsl_arr_z
    call syntax_error
.Lsl_arr_z:
    call next_token                  # 吃 0
    leaq S_semi(%rip), %rsi
    call expect
    jmp .Lsl_arr_noi
.Lsl_arr_eatsemi:
    call next_token                  # 吃 ';'
.Lsl_arr_noi:
    # 栈槽：cur_fn_off -= align8(N*esz)
    movq 264(%rsp), %rcx
    imulq %rcx, %rbx                 # N*esz
    addq $7, %rbx
    andq $-8, %rbx
    movq cur_fn_off(%rip), %rax
    subq %rbx, %rax
    movq %rax, cur_fn_off(%rip)
    leaq (%rsp), %rdi
    movq $1, %rsi
    movq %rax, %rdx                  # addr = cur_fn_off（负偏移）
    xorq %rcx, %rcx
    movq 264(%rsp), %rax
    movq %rax, cur_esz(%rip)         # sym_add 会把 cur_esz 写入 sym_esz
    call sym_add
    movq $8, cur_esz(%rip)
    movq $0, cur_arr(%rip)
    jmp .Ls_done

    # ---- 赋值 ----
.Ls_assign:
    call next_token
    call parse_expr
    leaq S_semi(%rip), %rsi
    call expect
    leaq (%rsp), %rdi
    call sym_lookup
    cmpq $-1, %rax
    je .Ls_undef
    movq %rax, 272(%rsp)
    movq %rax, %rdi
    call sym_kind_of
    cmpq $1, %rax
    je .Lsa_local
    movq 272(%rsp), %rdi
    call sym_addr_of
    movq %rax, %rdi
    call g_store_global
    jmp .Ls_done
.Lsa_local:
    movq 272(%rsp), %rdi
    call sym_addr_of
    movq %rax, %rdi
    call g_store_local
    jmp .Ls_done
    # ---- 复合赋值 x OP= e ----
    # 序列必须与 moc 的复合赋值分支**逐字节一致**：
    #   load → push → parse_expr → expect(';') → 读 last/lastv → pop_rcx → op → store
    #
    # 🔴 读 last/lastv 必须在 g_pop_rcx **之前**：g_pop_rcx 会清掉 last。
.Lsa_index:
    # A[i] = e （不支持复合）
    leaq (%rsp), %rdi
    call sym_lookup
    cmpq $-1, %rax
    je .Ls_undef
    movq %rax, 272(%rsp)
    movq %rax, %rdi
    call sym_kind_of
    movq %rax, 256(%rsp)             # kind
    leaq sym_esz(%rip), %r9
    movq 272(%rsp), %r10
    movq (%r9,%r10,8), %r11
    movq %r11, 264(%rsp)             # esz
    call next_token                  # 吃 '['
    call parse_expr                  # rax = 下标
    leaq S_rbrack(%rip), %rsi
    call expect
    call next_token                  # 吃 '='
    cmpq $1, 264(%rsp)
    je .Lsa_ns
    movb $0x48, %dil
    call emit1
    movb $0xc1, %dil
    call emit1
    movb $0xe0, %dil
    call emit1
    movb $0x03, %dil
    call emit1                       # shl rax,3
.Lsa_ns:
    cmpq $2, 256(%rsp)
    je .Lsa_g
    movq 272(%rsp), %rdi
    call sym_addr_of
    movb $0x48, %dil
    call emit1
    movb $0x89, %dil
    call emit1
    movb $0xe9, %dil
    call emit1                       # mov rcx,rbp
    movb $0x48, %dil
    call emit1
    movb $0x81, %dil
    call emit1
    movb $0xc1, %dil
    call emit1                       # add rcx,imm32
    movq %rax, %rdi
    call emit4
    jmp .Lsa_bd
.Lsa_g:
    movq 272(%rsp), %rdi
    call sym_addr_of
    movb $0x48, %dil
    call emit1
    movb $0xb9, %dil
    call emit1                       # movabs rcx,imm64
    movq %rax, %rdi
    call emit8
.Lsa_bd:
    movb $0x48, %dil
    call emit1
    movb $0x01, %dil
    call emit1
    movb $0xc8, %dil
    call emit1                       # add rax,rcx（rax = 元素地址）
    call g_push_rax                  # 暂存地址
    call parse_expr                  # rax = RHS
    leaq S_semi(%rip), %rsi
    call expect
    call g_pop_rdi                   # rdi = 元素地址
    cmpq $1, 264(%rsp)
    je .Lsa_by
    movb $0x48, %dil
    call emit1
    movb $0x89, %dil
    call emit1
    movb $0x07, %dil
    call emit1                       # mov [rdi],rax
    jmp .Lsa_st
.Lsa_by:
    movb $0x88, %dil
    call emit1
    movb $0x07, %dil
    call emit1                       # mov [rdi],al
.Lsa_st:
    jmp .Ls_done

.Ls_compound:
    movq %rax, 256(%rsp)             # op（复用 label A 槽）
    call next_token
    leaq (%rsp), %rdi
    call sym_lookup
    cmpq $-1, %rax
    je .Ls_undef
    movq %rax, 272(%rsp)
    movq %rax, %rdi
    call sym_kind_of
    cmpq $1, %rax
    je .Lsc_local
    movq 272(%rsp), %rdi
    call sym_addr_of
    movq %rax, %rdi
    call g_load_global
    jmp .Lsc_go
.Lsc_local:
    movq 272(%rsp), %rdi
    call sym_addr_of
    movq %rax, %rdi
    call g_load_local
.Lsc_go:
    call g_push_rax
    call parse_expr
    leaq S_semi(%rip), %rsi
    call expect
    movq $-1, pow2k(%rip)
    movq $0, pow2d(%rip)
    movq 256(%rsp), %rax
    cmpq $4, %rax
    je .Lsc_div
    cmpq $5, %rax
    jne .Lsc_pop
.Lsc_div:
    movq last(%rip), %rax
    cmpq $1, %rax
    jne .Lsc_pop
    movq lastv(%rip), %rax
    movq %rax, pow2d(%rip)
    movq %rax, %rdi
    call is_pow2
    movq %rax, pow2k(%rip)
.Lsc_pop:
    call g_pop_rcx
    movq 256(%rsp), %rax
    cmpq $1, %rax
    je .Lsc_add
    cmpq $2, %rax
    je .Lsc_sub
    cmpq $3, %rax
    je .Lsc_mul
    cmpq $6, %rax
    je .Lsc_and
    cmpq $7, %rax
    je .Lsc_or
    cmpq $8, %rax
    je .Lsc_xor
    # 4=/ 5=%
    cmpq $4, %rax
    je .Lsc_d0
    movq pow2k(%rip), %rsi
    cmpq $0, %rsi
    jl .Lsc_magic
    movq $1, %rdi
    call g_div_pow2
    jmp .Lsc_st
.Lsc_d0:
    movq pow2k(%rip), %rsi
    cmpq $0, %rsi
    jl .Lsc_magic
    movq $0, %rdi
    call g_div_pow2
    jmp .Lsc_st
.Lsc_magic:
    movq pow2d(%rip), %rdi
    call magic_ok
    testq %rax, %rax
    jz .Lsc_plain
    movq pow2d(%rip), %rsi
    movq 256(%rsp), %rax
    cmpq $4, %rax
    je .Lsc_m0
    movq $1, %rdi
    call g_div_magic
    jmp .Lsc_st
.Lsc_m0:
    movq $0, %rdi
    call g_div_magic
    jmp .Lsc_st
.Lsc_plain:
    movq 256(%rsp), %rax
    cmpq $4, %rax
    je .Lsc_p0
    call g_mod
    jmp .Lsc_st
.Lsc_p0:
    call g_div
    jmp .Lsc_st
.Lsc_add:
    call g_add_rax_rcx
    jmp .Lsc_st
.Lsc_sub:
    call g_sub
    jmp .Lsc_st
.Lsc_mul:
    call g_imul
    jmp .Lsc_st
.Lsc_and:
    call g_and
    jmp .Lsc_st
.Lsc_or:
    call g_or
    jmp .Lsc_st
.Lsc_xor:
    call g_xor
    jmp .Lsc_st
.Lsc_st:
    movq 272(%rsp), %rdi
    call sym_kind_of
    cmpq $1, %rax
    je .Lsc_stl
    movq 272(%rsp), %rdi
    call sym_addr_of
    movq %rax, %rdi
    call g_store_global
    jmp .Ls_done
.Lsc_stl:
    movq 272(%rsp), %rdi
    call sym_addr_of
    movq %rax, %rdi
    call g_store_local
    jmp .Ls_done

.Ls_undef:
    leaq (%rsp), %rdi
    call err_undef

    # ---- if ----
.Ls_if:
    call next_token
    call new_label
    movq %rax, 264(%rsp)          # Lend —— 整条 if/else if 链共用的出口
    movq cur_depth(%rip), %rax
    incq %rax
    movq %rax, 272(%rsp)          # d
.Lif_iter:
    call parse_expr
    call g_cmp_rax_0
    call new_label
    movq %rax, 256(%rsp)          # Lelse —— 本轮的「下一分支」
    movq $0x84, %rdi
    movq 256(%rsp), %rsi
    call emit_jcc
    movq 272(%rsp), %rdi
    call parse_block
    movq 264(%rsp), %rdi
    call emit_jmp
    movq 256(%rsp), %rdi
    call place_label
    leaq S_else(%rip), %rsi
    call tok_is
    testq %rax, %rax
    jz .Lif_tail
    call next_token
    leaq S_if(%rip), %rsi
    call tok_is
    testq %rax, %rax
    jz .Lif_els
    call next_token
    jmp .Lif_iter
.Lif_els:
    movq 272(%rsp), %rdi
    call parse_block
.Lif_tail:
    movq 264(%rsp), %rdi
    call place_label
    jmp .Ls_done

    # ---- break ----
.Ls_break:
    leaq S_semi(%rip), %rsi
    call expect
    call loop_brk
    cmpq $-1, %rax
    je .Ls_brk_err
    movq %rax, %rdi
    call emit_jmp
    jmp .Ls_done
.Ls_brk_err:
    leaq E_BRK(%rip), %rdi
    movq $22, %rsi
    call die

    # ---- continue ----
.Ls_cont:
    leaq S_semi(%rip), %rsi
    call expect
    call loop_cnt
    cmpq $-1, %rax
    je .Ls_cnt_err
    movq %rax, %rdi
    call emit_jmp
    jmp .Ls_done
.Ls_cnt_err:
    leaq E_CNT(%rip), %rdi
    movq $25, %rsi
    call die

.Ls_while:
    call next_token
    call new_label
    movq %rax, 256(%rsp)          # Lstart
    call new_label
    movq %rax, 264(%rsp)          # Lend
    movq 256(%rsp), %rdi
    movq 264(%rsp), %rsi
    call loop_push
    movq 256(%rsp), %rdi
    call place_label
    call parse_expr
    call g_cmp_rax_0
    movq $0x84, %rdi
    movq 264(%rsp), %rsi
    call emit_jcc
    movq cur_depth(%rip), %rax
    incq %rax
    movq %rax, %rdi
    call parse_block
    movq 256(%rsp), %rdi
    call emit_jmp
    movq 264(%rsp), %rdi
    call place_label
    call loop_pop
    jmp .Ls_done

    # ---- return ----
.Ls_return:
    call next_token
    leaq S_semi(%rip), %rsi
    call tok_is
    testq %rax, %rax
    jnz .Lsr_void
    call parse_expr
.Lsr_void:
    leaq S_semi(%rip), %rsi
    call expect
    call g_epilogue
    jmp .Ls_done

    # ---- 表达式语句 ----
.Ls_exprstmt:
    call parse_expr
    leaq S_semi(%rip), %rsi
    call expect
    jmp .Ls_done

##############################################################################
#  predeclare : 扫描源码，把所有顶层 fn 名登记为函数符号（addr=0，稍后填真实地址）
##############################################################################
    .globl predeclare
predeclare:
    pushq %rbx
    subq $288, %rsp
    movq $0, %rbx                  # pos
.Lpd0:
    movq srclen(%rip), %rax
    cmpq %rax, %rbx
    jae .Lpd_done
    leaq srcbuf(%rip), %r10
    movb (%r10,%rbx), %al
    cmpb $32, %al
    je .Lpd_ws
    cmpb $9, %al
    je .Lpd_ws
    cmpb $10, %al
    je .Lpd_ws
    cmpb $13, %al
    je .Lpd_ws
    cmpb $35, %al
    je .Lpd_comment
    jmp .Lpd_chk
.Lpd_ws:
    incq %rbx
    jmp .Lpd0
.Lpd_comment:
    incq %rbx
.Lpd_c1:
    leaq srcbuf(%rip), %r10
    movq srclen(%rip), %rax
    cmpq %rax, %rbx
    jae .Lpd_done
    movb (%r10,%rbx), %al
    incq %rbx
    cmpb $10, %al
    jne .Lpd_c1
    jmp .Lpd0
.Lpd_chk:
    # 检查是否 "fn "
    movb (%r10,%rbx), %al
    cmpb $102, %al                 # 'f'
    jne .Lpd_skip
    movb 1(%r10,%rbx), %al
    cmpb $110, %al                 # 'n'
    jne .Lpd_skip
    movb 2(%r10,%rbx), %al
    cmpb $32, %al
    jne .Lpd_skip
    # 读标识符
    addq $3, %rbx
    leaq (%rsp), %r11
    xorq %rcx, %rcx
.Lpd_id:
    leaq srcbuf(%rip), %r10
    movb (%r10,%rbx), %al
    movzbq %al, %rdi
    pushq %rcx
    call is_alnum
    popq %rcx
    testq %rax, %rax
    jz .Lpd_idend
    movb (%r10,%rbx), %al
    movb %al, (%r11,%rcx)
    incq %rbx
    incq %rcx
    jmp .Lpd_id
.Lpd_idend:
    movb $0, (%r11,%rcx)
    # 必须是 '(' 才是函数定义
    movb (%r10,%rbx), %al
    cmpb $40, %al
    jne .Lpd_skip
    leaq (%rsp), %rdi
    movq $0, %rsi
    xorq %rdx, %rdx
    xorq %rcx, %rcx
    call sym_add
.Lpd_skip:
    # 跳到下一行
.Lpd_sk1:
    leaq srcbuf(%rip), %r10
    movq srclen(%rip), %rax
    cmpq %rax, %rbx
    jae .Lpd_done
    movb (%r10,%rbx), %al
    incq %rbx
    cmpb $10, %al
    je .Lpd0
    jmp .Lpd_sk1
.Lpd_done:
    addq $288, %rsp
    popq %rbx
    ret
