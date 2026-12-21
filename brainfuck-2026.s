.global brainfuck

# the 2026 version: instead of interpreting an invented bytecode this compiles the programme to
# x86-64 machine code in an mmap'd buffer (writable while we emit, executable when we run it).
# it replaces brainfuck.s, link either one with main.s and read_file.s.
#
# registers in the generated code: rbx points to the current cell, r12 to the next free byte of the
# output buffer (r15 is its start, r14 its end) and r13 is getchar.
#
# while compiling we keep a table of what we know about the tape: the pointer movement not yet
# applied to rbx, and per cell either a known value or a pending add, and whether memory has it yet.
# stores are only emitted (flushed) when the memory is needed. so +>-<+ is one add, [-]+++ is one
# store, adjacent stores are merged, loops on a known zero are not compiled and . of a known cell
# prints an immediate.
#
# loops: [>>>] is a scan, [->+>++<<] is straight-line multiply-adds, loops with inner loops
# ([->[->+>+<<]>>[-<<+>>]<<<]) are run symbolically and the rest is cmp / je ... cmp / jne.
#
# the tape is 1 MiB of zeroed memory and we start 64 KiB into it.
# the tb_ routines take a cell offset (relative to rbx) in rdx and a value in rdi, and clobber all
# caller-saved registers.

.section .rodata

jit_prologue:
        pushq   %rbx
        pushq   %r12
        pushq   %r13
        pushq   %r14
        pushq   %r15
        movq    %rdi, %rbx                              # tape ptr
        movq    %rsi, %r15                              # start of the output buffer
        movq    %rsi, %r12                              # where the next output byte goes
        movq    %rdx, %r13                              # getchar
        movq    %rcx, %r14                              # end of the output buffer
jit_prologue_end:

jit_epilogue_tail:
        popq    %r15
        popq    %r14
        popq    %r13
        popq    %r12
        popq    %rbx
        ret
jit_epilogue_tail_end:

# the body of a . : store the byte in al, call the flush routine when the buffer is full
jit_output:
        movb    %al, (%r12)
        addq    $1, %r12
        cmpq    %r14, %r12
        .byte   0x75, 0x05                              # jne <over the call>
        .byte   0xE8, 0, 0, 0, 0                        # call jit_flush
jit_output_end:

# writes out the output buffer and empties it
jit_flush:
        subq    $24, %rsp
        movq    %r15, (%rsp)                            # where we are in the buffer
        movq    %r12, %rax
        subq    %r15, %rax                              # how much is left to write
        jz      jit_flush_done
        movq    %rax, 8(%rsp)
jit_flush_again:
        movl    $1, %edi                                # stdout
        movq    (%rsp), %rsi
        movq    8(%rsp), %rdx
        movabsq $write, %rax
        call    *%rax
        testq   %rax, %rax
        jle     jit_flush_reset                         # an error: nothing sensible left to do but drop it
        addq    %rax, (%rsp)
        subq    %rax, 8(%rsp)
        jnz     jit_flush_again
jit_flush_reset:
        movq    %r15, %r12
jit_flush_done:
        addq    $24, %rsp
        ret
jit_flush_end:

.macro EMIT start, end
        leaq    \start(%rip), %rsi
        movq    %r14, %rdi
        movl    $(\end - \start), %ecx
        rep movsb
        movq    %rdi, %r14
.endm

# add rdx to rbx, in the shortest encoding
.macro EMIT_ADD_RBX
        movsbq  %dl, %rax
        cmpq    %rdx, %rax
        jne     .Lw\@
        movb    $0x48, (%r14)                           # add $imm8, %rbx
        movb    $0x83, 1(%r14)
        movb    $0xC3, 2(%r14)
        movb    %dl, 3(%r14)
        addq    $4, %r14
        jmp     .Lx\@
.Lw\@:
        movb    $0x48, (%r14)                           # add $imm32, %rbx
        movb    $0x81, 1(%r14)
        movb    $0xC3, 2(%r14)
        movl    %edx, 3(%r14)
        addq    $7, %r14
.Lx\@:
.endm

# the ModRM byte (and displacement) for disp(%rbx), with disp in rdx
.macro EMIT_MEM reg
        testq   %rdx, %rdx
        jnz     .Lm1\@
        movb    $(0x03 | (\reg << 3)), (%r14)
        addq    $1, %r14
        jmp     .Lm3\@
.Lm1\@:
        movsbq  %dl, %rax
        cmpq    %rdx, %rax
        jne     .Lm2\@
        movb    $(0x43 | (\reg << 3)), (%r14)
        movb    %dl, 1(%r14)
        addq    $2, %r14
        jmp     .Lm3\@
.Lm2\@:
        movb    $(0x83 | (\reg << 3)), (%r14)
        movl    %edx, 1(%r14)
        addq    $5, %r14
.Lm3\@:
.endm

# cmpb $0, (%rbx)
.macro EMIT_CMP_ZERO
        movb    $0x80, (%r14)
        movb    $0x3B, 1(%r14)
        movb    $0x00, 2(%r14)
        addq    $3, %r14
.endm

# a conditional jump with a placeholder, its rel32 is remembered in slot \slot
.macro EMIT_JCC cc, slot
        movb    $0x0F, (%r14)
        movb    $\cc, 1(%r14)
        movl    $0, 2(%r14)
        leaq    2(%r14), %rax
        movq    %rax, an_p + \slot * 8(%rip)
        addq    $6, %r14
.endm

# makes the jump in slot \slot land here
.macro PATCH_HERE slot
        movq    an_p + \slot * 8(%rip), %rax
        movq    %r14, %rcx
        subq    %rax, %rcx
        subq    $4, %rcx
        movl    %ecx, (%rax)
.endm

# the entry test of a loop, not needed when the cell is known to be non-zero
.macro EMIT_ENTRY_CHECK slot
        cmpq    $0, an_nz(%rip)
        jne     .Lnc\@
        EMIT_CMP_ZERO
        EMIT_JCC 0x84, \slot
        jmp     .Lnd\@
.Lnc\@:
        movq    $0, an_p + \slot * 8(%rip)
.Lnd\@:
.endm

# like PATCH_HERE, if the jump was emitted
.macro PATCH_HERE_IF slot
        movq    an_p + \slot * 8(%rip), %rax
        testq   %rax, %rax
        jz      .Lph\@
        movq    %r14, %rcx
        subq    %rax, %rcx
        subq    $4, %rcx
        movl    %ecx, (%rax)
.Lph\@:
.endm

# cmpb $0, disp(%rbx) with disp in rdx
.macro EMIT_CMP_ZERO_DISP
        movb    $0x80, (%r14)
        addq    $1, %r14
        EMIT_MEM 7
        movb    $0x00, (%r14)
        addq    $1, %r14
.endm

# call the flush routine, which sits at the start of the generated code
.macro EMIT_CALL_FLUSH
        leaq    2(%r13), %rax
        subq    %r14, %rax
        subq    $5, %rax
        movb    $0xE8, (%r14)
        movl    %eax, 1(%r14)
        addq    $5, %r14
.endm

# \x = minus the inverse of the odd number \d modulo 256 (newton iteration), \t is scratch
.macro NEG_INVERSE d, x, t
        movl    \d, \x
        .rept 3
        movl    \d, \t
        imull   \x, \t
        negl    \t
        addl    $2, \t
        imull   \t, \x
        .endr
        negl    \x
.endm

# writes out the owed stores and applies the pending pointer movement
.macro FLUSH
        call    tb_flush_ops
        call    tb_flush_ptr
.endm

.bss
.balign 8
jit_offs:       .skip   64 * 8                          # scratch for loop analysis: cell offsets
jit_dels:       .skip   64                              # ... and their net deltas
an_n:           .skip   8                               # number of analysis entries
an_end:         .skip   8                               # source ptr just after the analysed loop
an_shift:       .skip   8                               # net shift of the analysed loop
an_i:           .skip   8                               # loop counter that survives calls
an_nit:         .skip   8                               # iteration count of a constant-folded loop
an_f:           .skip   8                               # factor -inv(delta0) mod 256
an_nz:          .skip   8                               # 1: the loop being compiled starts on a known non-zero cell
an_once:        .skip   8                               # 1: the loop being closed ends on a known zero cell
an_p:           .skip   8 * 8                           # rel32 patch sites of the unrolled scan
an_t:           .skip   8 * 8                           # ... and their targets

.equ OUT_SIZE, 65536
.balign 16
out_buf:        .skip   OUT_SIZE                        # output is collected here and written in large pieces

sym_rows:       .skip   32 * 33                         # symbolic execution: per cell 32 coefficients and a constant
sym_r1:         .skip   32 * 33                         # ... the state after the first iteration
sym_r2:         .skip   32 * 33                         # ... and after the second
sym_var:        .skip   32                              # 1: the cell is changed by the loop
sym_f1:         .skip   40
sym_f2:         .skip   40
sym_ioffs:      .skip   16 * 8                          # the cells an inner loop touches
sym_idels:      .skip   16

.equ TB_MAX, 32
tb_off:         .skip   TB_MAX * 8                      # cell offset relative to rbx
tb_known:       .skip   TB_MAX                          # 1: the value is a compile-time constant
tb_val:         .skip   TB_MAX                          # known: the value; unknown: pending add
tb_dirty:       .skip   TB_MAX                          # 1: memory does not hold this yet
tb_n:           .skip   8
tb_zeroall:     .skip   8                               # 1: every cell not in the table is known 0
run_buf:        .skip   TB_MAX + 16

.text

# the table

# finds the entry of cell rdx (rsi = its index), creates it if it is not there
tb_get:
        leaq    tb_off(%rip), %r8
        movq    tb_n(%rip), %rcx
        xorq    %rsi, %rsi
tb_get_find:
        cmpq    %rcx, %rsi
        jae     tb_get_missing
        cmpq    %rdx, (%r8, %rsi, 8)
        je      tb_get_ret
        addq    $1, %rsi
        jmp     tb_get_find
tb_get_missing:
        cmpq    $TB_MAX, %rcx
        jb      tb_get_create
        pushq   %rdx                                    # table full: write everything out, forget everything
        pushq   %rdi
        call    tb_flush_ops
        movq    $0, tb_n(%rip)
        movq    $0, tb_zeroall(%rip)
        popq    %rdi
        popq    %rdx
        leaq    tb_off(%rip), %r8
        xorq    %rcx, %rcx
tb_get_create:
        movq    %rcx, %rsi
        movq    %rdx, (%r8, %rsi, 8)
        movq    tb_zeroall(%rip), %rax
        leaq    tb_known(%rip), %r9
        movb    %al, (%r9, %rsi, 1)
        leaq    tb_val(%rip), %r9
        movb    $0, (%r9, %rsi, 1)
        leaq    tb_dirty(%rip), %r9
        movb    $0, (%r9, %rsi, 1)
        addq    $1, %rcx
        movq    %rcx, tb_n(%rip)
tb_get_ret:
        ret

# cell rdx += dil
tb_add:
        testb   %dil, %dil
        jz      tb_add_ret
        call    tb_get
        leaq    tb_val(%rip), %r8
        addb    %dil, (%r8, %rsi, 1)
        leaq    tb_known(%rip), %r9
        cmpb    $0, (%r9, %rsi, 1)
        jne     tb_add_known
        cmpb    $0, (%r8, %rsi, 1)                      # unknown: owes an add only if the delta is not 0
        setne   %al
        leaq    tb_dirty(%rip), %r9
        movb    %al, (%r9, %rsi, 1)
        ret
tb_add_known:
        leaq    tb_dirty(%rip), %r9
        movb    $1, (%r9, %rsi, 1)
tb_add_ret:
        ret

# cell rdx = dil
tb_set:
        call    tb_get
        leaq    tb_known(%rip), %r8
        cmpb    $0, (%r8, %rsi, 1)
        je      tb_set_write
        leaq    tb_dirty(%rip), %r9
        cmpb    $0, (%r9, %rsi, 1)
        jne     tb_set_write
        leaq    tb_val(%rip), %r9
        cmpb    %dil, (%r9, %rsi, 1)
        je      tb_set_ret                              # memory already holds exactly this: nothing to do
tb_set_write:
        movb    $1, (%r8, %rsi, 1)
        leaq    tb_val(%rip), %r9
        movb    %dil, (%r9, %rsi, 1)
        leaq    tb_dirty(%rip), %r9
        movb    $1, (%r9, %rsi, 1)
tb_set_ret:
        ret

# cell rdx is known to be dil and memory has it
tb_setclean:
        call    tb_get
        leaq    tb_known(%rip), %r8
        movb    $1, (%r8, %rsi, 1)
        leaq    tb_val(%rip), %r8
        movb    %dil, (%r8, %rsi, 1)
        leaq    tb_dirty(%rip), %r8
        movb    $0, (%r8, %rsi, 1)
        ret

# cell rdx is overwritten with something unknown
tb_forget:
        call    tb_get
        leaq    tb_known(%rip), %r8
        movb    $0, (%r8, %rsi, 1)
        leaq    tb_val(%rip), %r8
        movb    $0, (%r8, %rsi, 1)
        leaq    tb_dirty(%rip), %r8
        movb    $0, (%r8, %rsi, 1)
        ret

# forget everything we know about the tape
tb_clear:
        movq    $0, tb_n(%rip)
        movq    $0, tb_zeroall(%rip)
        ret

# emits all owed stores
tb_flush_ops:
        # unknown cells with a pending add
        xorq    %r10, %r10
flush_adds_loop:
        cmpq    tb_n(%rip), %r10
        jae     flush_stores_start
        leaq    tb_dirty(%rip), %r8
        cmpb    $0, (%r8, %r10, 1)
        je      flush_adds_next
        leaq    tb_known(%rip), %r8
        cmpb    $0, (%r8, %r10, 1)
        jne     flush_adds_next
        leaq    tb_off(%rip), %r8
        movq    (%r8, %r10, 8), %rdx
        leaq    tb_val(%rip), %r8
        movzbl  (%r8, %r10, 1), %ecx
        movb    $0, (%r8, %r10, 1)
        leaq    tb_dirty(%rip), %r8
        movb    $0, (%r8, %r10, 1)
        movb    $0x80, (%r14)
        addq    $1, %r14
        EMIT_MEM 0
        movb    %cl, (%r14)
        addq    $1, %r14
flush_adds_next:
        addq    $1, %r10
        jmp     flush_adds_loop

        # known cells with an owed store, adjacent ones are written together
flush_stores_start:
        movq    $-1, %r11                               # r11 = index of the owed entry with the lowest offset
        xorq    %r10, %r10
flush_stores_min:
        cmpq    tb_n(%rip), %r10
        jae     flush_stores_have_min
        leaq    tb_dirty(%rip), %r8
        cmpb    $0, (%r8, %r10, 1)
        je      flush_stores_min_next
        leaq    tb_known(%rip), %r8
        cmpb    $0, (%r8, %r10, 1)
        je      flush_stores_min_next
        cmpq    $-1, %r11
        je      flush_stores_min_take
        leaq    tb_off(%rip), %r8
        movq    (%r8, %r10, 8), %rax
        cmpq    (%r8, %r11, 8), %rax
        jge     flush_stores_min_next
flush_stores_min_take:
        movq    %r10, %r11
flush_stores_min_next:
        addq    $1, %r10
        jmp     flush_stores_min
flush_stores_have_min:
        cmpq    $-1, %r11
        je      flush_compact_start
        leaq    tb_off(%rip), %r8
        movq    (%r8, %r11, 8), %r9                     # r9 = offset of the run
        xorq    %rsi, %rsi                              # rsi = run length so far
flush_stores_extend:
        leaq    (%r9, %rsi, 1), %rax                    # the offset we want next
        xorq    %r10, %r10
flush_stores_ext_find:
        cmpq    tb_n(%rip), %r10
        jae     flush_stores_run_done
        leaq    tb_off(%rip), %r8
        cmpq    %rax, (%r8, %r10, 8)
        jne     flush_stores_ext_next
        leaq    tb_dirty(%rip), %r8
        cmpb    $0, (%r8, %r10, 1)
        je      flush_stores_ext_next
        leaq    tb_known(%rip), %r8
        cmpb    $0, (%r8, %r10, 1)
        je      flush_stores_ext_next
        leaq    tb_val(%rip), %r8                       # claim it
        movzbl  (%r8, %r10, 1), %ecx
        leaq    run_buf(%rip), %rdi
        movb    %cl, (%rdi, %rsi, 1)
        leaq    tb_dirty(%rip), %r8
        movb    $0, (%r8, %r10, 1)
        addq    $1, %rsi
        jmp     flush_stores_extend
flush_stores_ext_next:
        addq    $1, %r10
        jmp     flush_stores_ext_find
flush_stores_run_done:
        xorq    %r10, %r10                              # r10 = position in the run
        leaq    run_buf(%rip), %rdi
flush_stores_emit:
        cmpq    %rsi, %r10
        jae     flush_stores_start
        movq    %rsi, %r8
        subq    %r10, %r8                               # r8 = bytes left
        leaq    (%r9, %r10, 1), %rdx                    # rdx = disp of this chunk
        cmpq    $16, %r8
        jb      flush_stores_try8
        movq    (%rdi, %r10, 1), %rax
        orq     8(%rdi, %r10, 1), %rax
        jnz     flush_stores_try8
        movb    $0x66, (%r14)                           # pxor %xmm0, %xmm0
        movb    $0x0F, 1(%r14)
        movb    $0xEF, 2(%r14)
        movb    $0xC0, 3(%r14)
        movb    $0x0F, 4(%r14)                          # movups %xmm0, disp(%rbx)
        movb    $0x11, 5(%r14)
        addq    $6, %r14
        EMIT_MEM 0
        addq    $16, %r10
        jmp     flush_stores_emit
flush_stores_try8:
        cmpq    $8, %r8
        jb      flush_stores_try4
        movq    (%rdi, %r10, 1), %rcx
        movslq  %ecx, %rax
        cmpq    %rcx, %rax                              # does it fit a sign extended imm32?
        jne     flush_stores_try4
        movb    $0x48, (%r14)                           # movq $imm32, disp(%rbx)
        movb    $0xC7, 1(%r14)
        addq    $2, %r14
        EMIT_MEM 0
        movl    %ecx, (%r14)
        addq    $4, %r14
        addq    $8, %r10
        jmp     flush_stores_emit
flush_stores_try4:
        cmpq    $4, %r8
        jb      flush_stores_try2
        movl    (%rdi, %r10, 1), %ecx
        movb    $0xC7, (%r14)                           # movl $imm32, disp(%rbx)
        addq    $1, %r14
        EMIT_MEM 0
        movl    %ecx, (%r14)
        addq    $4, %r14
        addq    $4, %r10
        jmp     flush_stores_emit
flush_stores_try2:
        cmpq    $2, %r8
        jb      flush_stores_one
        movzwl  (%rdi, %r10, 1), %ecx
        movb    $0x66, (%r14)                           # movw $imm16, disp(%rbx)
        movb    $0xC7, 1(%r14)
        addq    $2, %r14
        EMIT_MEM 0
        movw    %cx, (%r14)
        addq    $2, %r14
        addq    $2, %r10
        jmp     flush_stores_emit
flush_stores_one:
        movzbl  (%rdi, %r10, 1), %ecx
        movb    $0xC6, (%r14)                           # movb $imm8, disp(%rbx)
        addq    $1, %r14
        EMIT_MEM 0
        movb    %cl, (%r14)
        addq    $1, %r14
        addq    $1, %r10
        jmp     flush_stores_emit

        # drop the entries that say nothing
flush_compact_start:
        cmpq    $0, tb_zeroall(%rip)                    # while unlisted cells mean "known 0", an unknown
        jne     flush_compact_ret                       # entry is information and must stay
        movq    tb_n(%rip), %r10
flush_compact_loop:
        testq   %r10, %r10
        jz      flush_compact_ret
        subq    $1, %r10
        leaq    tb_known(%rip), %r8
        cmpb    $0, (%r8, %r10, 1)
        jne     flush_compact_loop
        leaq    tb_dirty(%rip), %r8
        cmpb    $0, (%r8, %r10, 1)
        jne     flush_compact_loop
        movq    tb_n(%rip), %r11                        # remove it: move the last entry into its place
        subq    $1, %r11
        movq    %r11, tb_n(%rip)
        leaq    tb_off(%rip), %r8
        movq    (%r8, %r11, 8), %rax
        movq    %rax, (%r8, %r10, 8)
        leaq    tb_known(%rip), %r8
        movzbl  (%r8, %r11, 1), %eax
        movb    %al, (%r8, %r10, 1)
        leaq    tb_val(%rip), %r8
        movzbl  (%r8, %r11, 1), %eax
        movb    %al, (%r8, %r10, 1)
        leaq    tb_dirty(%rip), %r8
        movzbl  (%r8, %r11, 1), %eax
        movb    %al, (%r8, %r10, 1)
        jmp     flush_compact_loop
flush_compact_ret:
        ret

# applies the pending pointer movement to rbx
tb_flush_ptr:
        movq    -56(%rbp), %rdx
        testq   %rdx, %rdx
        jz      flush_ptr_ret
        movq    %rdx, %r8
        EMIT_ADD_RBX
        movq    $0, -56(%rbp)
        leaq    tb_off(%rip), %r9
        xorq    %r10, %r10
flush_ptr_loop:
        cmpq    tb_n(%rip), %r10
        jae     flush_ptr_ret
        subq    %r8, (%r9, %r10, 8)
        addq    $1, %r10
        jmp     flush_ptr_loop
flush_ptr_ret:
        ret

# the compiler

# int brainfuck(char * code)   (code is zero terminated, and is modified in place)
brainfuck:
        pushq   %rbp
        movq    %rsp, %rbp
        pushq   %rbx
        pushq   %r12
        pushq   %r13
        pushq   %r14
        pushq   %r15
        subq    $24, %rsp                               # -48(%rbp) = tape; keeps rsp 16B aligned
        movq    %rsp, %r15                              # r15 = bottom of the compile-time loop stack
        movq    %rdi, %r12                              # r12 = source cursor
        movq    $0, -56(%rbp)                           # pending pointer movement
        movq    $0, tb_n(%rip)
        movq    $1, tb_zeroall(%rip)                    # a fresh tape is all zero

        # strip everything that is not a brainfuck command, so comments cannot break patterns
        movq    %rdi, %rsi
filter_loop:
        movzbl  (%rdi), %eax
        addq    $1, %rdi
        testb   %al, %al
        jz      filter_done
        cmpb    $43, %al
        je      filter_keep
        cmpb    $45, %al
        je      filter_keep
        cmpb    $62, %al
        je      filter_keep
        cmpb    $60, %al
        je      filter_keep
        cmpb    $91, %al
        je      filter_keep
        cmpb    $93, %al
        je      filter_keep
        cmpb    $46, %al
        je      filter_keep
        cmpb    $44, %al
        jne     filter_loop
filter_keep:
        movb    %al, (%rsi)
        addq    $1, %rsi
        jmp     filter_loop
filter_done:
        movb    $0, (%rsi)

        # code buffer size, generous: pages are only committed when touched
        movq    %rsi, %rbx
        subq    %r12, %rbx
        imulq   $256, %rbx, %rbx
        addq    $4096, %rbx                             # rbx = size of the code buffer

        xorq    %rdi, %rdi
        movq    %rbx, %rsi
        movl    $3, %edx                                # PROT_READ | PROT_WRITE
        movl    $0x22, %ecx                             # MAP_PRIVATE | MAP_ANONYMOUS
        movq    $-1, %r8
        xorq    %r9, %r9
        call    mmap
        cmpq    $-1, %rax
        je      jit_fail
        movq    %rax, %r13                              # r13 = code base
        movq    %rax, %r14                              # r14 = write pointer

        movb    $0xEB, (%r14)                           # jmp <over the flush routine>
        movb    $(jit_flush_end - jit_flush), 1(%r14)
        addq    $2, %r14
        EMIT    jit_flush, jit_flush_end
        EMIT    jit_prologue, jit_prologue_end

compile_loop:
        movzbl  (%r12), %eax
        addq    $1, %r12
        cmpb    $43, %al                                # +
        je      c_plus
        cmpb    $45, %al                                # -
        je      c_minus
        cmpb    $62, %al                                # >
        je      c_gt
        cmpb    $60, %al                                # <
        je      c_lt
        cmpb    $91, %al                                # [
        je      c_open
        cmpb    $93, %al                                # ]
        je      c_close
        cmpb    $46, %al                                # .
        je      c_dot
        cmpb    $44, %al                                # ,
        je      c_comma
        jmp     finish                                  # NUL

# compiles the . instruction, a known cell is printed from an immediate
c_dot:
        movq    -56(%rbp), %rdx
        call    tb_get
        leaq    tb_known(%rip), %r8
        cmpb    $0, (%r8, %rsi, 1)
        je      dot_from_memory
        leaq    tb_val(%rip), %r8
        movzbl  (%r8, %rsi, 1), %eax
        movb    $0xB0, (%r14)                           # movb $val, %al
        movb    %al, 1(%r14)
        addq    $2, %r14
        jmp     dot_store
dot_from_memory:
        call    tb_flush_ops
        movq    -56(%rbp), %rdx
        movb    $0x8A, (%r14)                           # movb disp(%rbx), %al
        addq    $1, %r14
        EMIT_MEM 0
dot_store:
        EMIT    jit_output, jit_output_end
        leaq    2(%r13), %rax                           # fill in the call to the flush routine
        subq    %r14, %rax
        movl    %eax, -4(%r14)
        jmp     compile_loop

# compiles the , instruction, the output is written first so a prompt is visible
c_comma:
        movq    -56(%rbp), %rdx
        call    tb_forget
        EMIT_CALL_FLUSH
        movb    $0x41, (%r14)                           # call *%r13
        movb    $0xFF, 1(%r14)
        movb    $0xD5, 2(%r14)
        movb    $0x88, 3(%r14)                          # movb %al, disp(%rbx)
        addq    $4, %r14
        movq    -56(%rbp), %rdx
        EMIT_MEM 0
        jmp     compile_loop

# compiles the + and - instructions and sequences thereof
c_plus:
        movl    $1, %edx
        jmp     arith_run
c_minus:
        movl    $-1, %edx
arith_run:
        movzbl  (%r12), %eax
        cmpb    $43, %al
        je      arith_inc
        cmpb    $45, %al
        jne     arith_done
        subl    $1, %edx
        addq    $1, %r12
        jmp     arith_run
arith_inc:
        addl    $1, %edx
        addq    $1, %r12
        jmp     arith_run
arith_done:
        movl    %edx, %edi
        movq    -56(%rbp), %rdx
        call    tb_add
        jmp     compile_loop

# compiles the > and < instructions and sequences thereof
c_gt:
        movq    $1, %rdx
        jmp     ptr_run
c_lt:
        movq    $-1, %rdx
ptr_run:
        movzbl  (%r12), %eax
        cmpb    $62, %al
        je      ptr_inc
        cmpb    $60, %al
        jne     ptr_done
        subq    $1, %rdx
        addq    $1, %r12
        jmp     ptr_run
ptr_inc:
        addq    $1, %rdx
        addq    $1, %r12
        jmp     ptr_run
ptr_done:
        addq    %rdx, -56(%rbp)
        jmp     compile_loop

# compiles the [ instruction and its optimizable variants
c_open:
        movzbl  (%r12), %eax
        cmpb    $45, %al                                # [-]
        je      open_maybe_zero
        cmpb    $43, %al                                # [+]
        jne     open_check_dead
open_maybe_zero:
        cmpb    $93, 1(%r12)
        jne     open_check_dead
        addq    $2, %r12
        movq    -56(%rbp), %rdx
        xorq    %rdi, %rdi
        call    tb_set
        jmp     compile_loop

# a loop on a known zero never runs
open_check_dead:
        movq    $0, an_nz(%rip)
        movq    -56(%rbp), %rdx
        call    tb_get
        leaq    tb_known(%rip), %r8
        cmpb    $0, (%r8, %rsi, 1)
        je      open_analyse
        leaq    tb_val(%rip), %r8
        cmpb    $0, (%r8, %rsi, 1)
        jne     open_nonzero
        movq    %r12, %r8
        movl    $1, %ecx
dead_skip:
        movzbl  (%r8), %eax
        testb   %al, %al
        jz      dead_done
        addq    $1, %r8
        cmpb    $91, %al
        jne     dead_skip_close
        addl    $1, %ecx
dead_skip_close:
        cmpb    $93, %al
        jne     dead_skip
        subl    $1, %ecx
        jnz     dead_skip
dead_done:
        movq    %r8, %r12
        jmp     compile_loop

# a loop on a known non-zero needs no entry test
open_nonzero:
        movq    $1, an_nz(%rip)
        jmp     open_analyse

# walks the loop body while it only contains + - < >
# r8 = scan ptr, r9 = current cell offset, rcx = number of (offset, delta) entries
open_analyse:
        movq    %r12, %r8
        xorq    %r9, %r9
        xorq    %rcx, %rcx
        leaq    jit_offs(%rip), %r10
        leaq    jit_dels(%rip), %r11
scan_loop:
        movzbl  (%r8), %eax
        addq    $1, %r8
        cmpb    $62, %al
        je      scan_gt
        cmpb    $60, %al
        je      scan_lt
        cmpb    $43, %al
        je      scan_plus
        cmpb    $45, %al
        je      scan_minus
        cmpb    $93, %al
        je      scan_end
        cmpb    $91, %al
        je      open_symbolic                           # an inner loop
        jmp     open_generic                            # I/O or end of input
scan_gt:
        addq    $1, %r9
        jmp     scan_loop
scan_lt:
        subq    $1, %r9
        jmp     scan_loop
scan_plus:
        movl    $1, %edx
        jmp     scan_adjust
scan_minus:
        movl    $-1, %edx
scan_adjust:
        xorq    %rsi, %rsi
scan_find:
        cmpq    %rcx, %rsi
        jae     scan_new
        cmpq    %r9, (%r10, %rsi, 8)
        je      scan_found
        addq    $1, %rsi
        jmp     scan_find
scan_found:
        addb    %dl, (%r11, %rsi, 1)
        jmp     scan_loop
scan_new:
        cmpq    $64, %rcx
        jae     open_generic
        movq    %r9, (%r10, %rcx, 8)
        movb    %dl, (%r11, %rcx, 1)
        addq    $1, %rcx
        jmp     scan_loop

scan_end:
        movq    %rcx, an_n(%rip)
        movq    %r8, an_end(%rip)
        movq    %r9, an_shift(%rip)
        testq   %r9, %r9
        jnz     open_shift

        # net shift 0: a copy/multiply loop if the start cell moves by an odd step
        testq   %rcx, %rcx
        jz      open_generic
        xorq    %rsi, %rsi
affine_find0:
        cmpq    %rcx, %rsi
        jae     open_generic
        cmpq    $0, (%r10, %rsi, 8)
        je      affine_got0
        addq    $1, %rsi
        jmp     affine_find0
affine_got0:
        movzbl  (%r11, %rsi, 1), %edi                   # delta0
        testb   $1, %dil
        jz      open_generic                            # an even step may never reach 0
        # f = -inv(delta0), so that iterations = cell * f
        movl    %edi, %eax
        movl    %edi, %r8d
        movl    %r8d, %edx
        imull   %eax, %edx
        movl    $2, %r9d
        subl    %edx, %r9d
        imull   %r9d, %eax
        movl    %r8d, %edx
        imull   %eax, %edx
        movl    $2, %r9d
        subl    %edx, %r9d
        imull   %r9d, %eax
        movl    %r8d, %edx
        imull   %eax, %edx
        movl    $2, %r9d
        subl    %edx, %r9d
        imull   %r9d, %eax
        negl    %eax
        movb    %al, an_f(%rip)

        movq    -56(%rbp), %rdx
        call    tb_get
        leaq    tb_known(%rip), %r8
        cmpb    $0, (%r8, %rsi, 1)
        je      affine_runtime

        # the start cell is a constant: evaluate the loop now
        leaq    tb_val(%rip), %r8
        movzbl  (%r8, %rsi, 1), %eax
        movzbl  an_f(%rip), %ecx
        imull   %ecx, %eax
        movzbl  %al, %eax
        movl    %eax, an_nit(%rip)
        movq    $0, an_i(%rip)
fold_loop:
        movq    an_i(%rip), %rsi
        cmpq    an_n(%rip), %rsi
        jae     fold_done
        addq    $1, an_i(%rip)
        leaq    jit_offs(%rip), %r10
        movq    (%r10, %rsi, 8), %rdx
        testq   %rdx, %rdx
        jz      fold_loop
        addq    -56(%rbp), %rdx
        leaq    jit_dels(%rip), %r10
        movzbl  (%r10, %rsi, 1), %edi
        imull   an_nit(%rip), %edi
        call    tb_add
        jmp     fold_loop
fold_done:
        movq    -56(%rbp), %rdx
        xorq    %rdi, %rdi
        call    tb_set
        movq    an_end(%rip), %r12
        jmp     compile_loop

affine_runtime:
        call    tb_flush_ops                            # memory must be exact: the loop reads and writes it
        leaq    jit_offs(%rip), %r10
        leaq    jit_dels(%rip), %r11
        movq    an_n(%rip), %rcx
        movzbl  an_f(%rip), %r9d
        movq    -56(%rbp), %rdx
        movb    $0x8A, (%r14)                           # movb disp(%rbx), %al
        addq    $1, %r14
        EMIT_MEM 0
        xorq    %rsi, %rsi
affine_loop:
        cmpq    %rcx, %rsi
        jae     affine_done
        movq    (%r10, %rsi, 8), %rdx                   # offset
        movzbl  (%r11, %rsi, 1), %edi                   # delta
        addq    $1, %rsi
        testq   %rdx, %rdx
        jz      affine_loop
        addq    -56(%rbp), %rdx                         # relative to the pending pointer
        imull   %r9d, %edi                              # factor = delta * -inv(delta0)
        testb   %dil, %dil
        jz      affine_loop
        cmpb    $1, %dil
        je      affine_add
        cmpb    $0xFF, %dil
        je      affine_sub
        movb    $0x6B, (%r14)                           # imul $k, %eax, %ecx
        movb    $0xC8, 1(%r14)
        movb    %dil, 2(%r14)
        movb    $0x00, 3(%r14)                          # addb %cl, disp(%rbx)
        addq    $4, %r14
        EMIT_MEM 1
        jmp     affine_loop
affine_add:
        movb    $0x00, (%r14)                           # addb %al, disp(%rbx)
        addq    $1, %r14
        EMIT_MEM 0
        jmp     affine_loop
affine_sub:
        movb    $0x28, (%r14)                           # subb %al, disp(%rbx)
        addq    $1, %r14
        EMIT_MEM 0
        jmp     affine_loop
affine_done:
        movq    -56(%rbp), %rdx
        movb    $0xC6, (%r14)                           # movb $0, disp(%rbx)
        addq    $1, %r14
        EMIT_MEM 0
        movb    $0x00, (%r14)
        addq    $1, %r14
        # the targets are unknown now, the start cell is 0
        movq    $0, an_i(%rip)
forget_loop:
        movq    an_i(%rip), %rsi
        cmpq    an_n(%rip), %rsi
        jae     forget_done
        addq    $1, an_i(%rip)
        leaq    jit_offs(%rip), %r10
        movq    (%r10, %rsi, 8), %rdx
        testq   %rdx, %rdx
        jz      forget_loop
        addq    -56(%rbp), %rdx
        call    tb_forget
        jmp     forget_loop
forget_done:
        movq    -56(%rbp), %rdx
        xorq    %rdi, %rdi
        call    tb_setclean
        movq    an_end(%rip), %r12
        jmp     compile_loop

# a loop with an inner loop: runs the body symbolically three times. cells -16 .. 15 around the
# start are rows (index 16 is the start) of 32 coefficients and a constant, modulo 256: the cell
# as a linear function of the initial cells. if the 3rd iteration changes things as much as the 2nd
# the loop is iterations = x0 * -inv(step), then one multiply-add per changed cell
open_symbolic:
        leaq    sym_rows(%rip), %rdi
        xorq    %rax, %rax
        movq    $(32 * 33), %rcx
        rep stosb
        leaq    sym_rows(%rip), %rdi
        xorq    %rsi, %rsi
sym_identity:
        cmpq    $32, %rsi
        jae     sym_run
        imulq   $34, %rsi, %rax                         # row i starts at i * 33, its own coefficient is i further
        movb    $1, (%rdi, %rax, 1)
        addq    $1, %rsi
        jmp     sym_identity
sym_run:
        call    sym_pass
        testq   %rax, %rax
        jnz     open_generic
        leaq    sym_rows(%rip), %rsi
        leaq    sym_r1(%rip), %rdi
        movq    $(32 * 33), %rcx
        rep movsb
        call    sym_pass
        testq   %rax, %rax
        jnz     open_generic
        leaq    sym_rows(%rip), %rsi
        leaq    sym_r2(%rip), %rdi
        movq    $(32 * 33), %rcx
        rep movsb
        call    sym_pass
        testq   %rax, %rax
        jnz     open_generic

        # r3 - r2 == r2 - r1
        leaq    sym_rows(%rip), %rsi
        leaq    sym_r1(%rip), %rdi
        leaq    sym_r2(%rip), %r8
        xorq    %rcx, %rcx
sym_uniform:
        cmpq    $(32 * 33), %rcx
        jae     sym_uniform_done
        movzbl  (%rsi, %rcx, 1), %eax
        addb    (%rdi, %rcx, 1), %al
        movzbl  (%r8, %rcx, 1), %edx
        addb    %dl, %dl
        cmpb    %dl, %al
        jne     open_generic
        addq    $1, %rcx
        jmp     sym_uniform
sym_uniform_done:
        # the start cell is x0 + step after one iteration and x0 + 2 * step after two
        xorq    %rsi, %rsi
sym_x0:
        cmpq    $32, %rsi
        jae     sym_x0_done
        xorq    %rcx, %rcx
        cmpq    $16, %rsi
        sete    %cl
        movzbl  528(%rdi, %rsi, 1), %eax
        cmpb    %cl, %al
        jne     open_generic
        movzbl  528(%r8, %rsi, 1), %eax
        cmpb    %cl, %al
        jne     open_generic
        addq    $1, %rsi
        jmp     sym_x0
sym_x0_done:
        movzbl  560(%rdi), %edx                         # the step
        testb   $1, %dl                                 # an even step may never reach 0
        jz      open_generic
        leal    (%rdx, %rdx, 1), %eax
        cmpb    560(%r8), %al
        jne     open_generic
        NEG_INVERSE %edx, %eax, %ecx
        movl    %eax, an_f(%rip)

        # which other cells change?
        xorq    %rsi, %rsi
sym_changed:
        cmpq    $32, %rsi
        jae     sym_changed_done
        leaq    sym_var(%rip), %rax
        movb    $0, (%rax, %rsi, 1)
        cmpq    $16, %rsi
        je      sym_changed_next
        imulq   $33, %rsi, %rcx
        xorq    %r10, %r10
        xorq    %r11, %r11                              # r11 = 1 when we found a difference
sym_changed_byte:
        cmpq    $33, %r10
        jae     sym_changed_set
        leaq    (%rcx, %r10, 1), %rax
        movzbl  (%rdi, %rax, 1), %edx                   # this byte after one iteration
        xorq    %r9, %r9
        cmpq    %rsi, %r10
        sete    %r9b                                    # ... and in the identity
        cmpb    %r9b, %dl
        jne     sym_changed_mark
        movzbl  (%r8, %rax, 1), %r9d                    # ... and after two iterations
        cmpb    %r9b, %dl
        je      sym_changed_skip
sym_changed_mark:
        movq    $1, %r11
sym_changed_skip:
        addq    $1, %r10
        jmp     sym_changed_byte
sym_changed_set:
        leaq    sym_var(%rip), %rax
        movb    %r11b, (%rax, %rsi, 1)
sym_changed_next:
        addq    $1, %rsi
        jmp     sym_changed
sym_changed_done:

        # n = x0 * f iterations, m = n - 1, and every changed cell j gets
        # (r1_j - e_j)(x) + m * (r2_j - r1_j)(x), evaluated on the initial values
        call    tb_flush_ops                            # memory has to be exact: we read and write it
        movq    -56(%rbp), %rdx
        movb    $0x0F, (%r14)                           # movzbl disp(%rbx), %eax
        movb    $0xB6, 1(%r14)
        addq    $2, %r14
        EMIT_MEM 0
        movl    an_f(%rip), %ecx
        movb    $0x69, (%r14)                           # imul $f, %eax, %eax
        movb    $0xC0, 1(%r14)
        movl    %ecx, 2(%r14)
        addq    $6, %r14
        cmpq    $0, an_nz(%rip)
        jne     sym_unguarded
        movb    $0x84, (%r14)                           # test %al, %al
        movb    $0xC0, 1(%r14)
        addq    $2, %r14
        EMIT_JCC 0x84, 0                                # je END: the loop is not entered
        jmp     sym_guard_done
sym_unguarded:
        movq    $0, an_p(%rip)
sym_guard_done:
        movb    $0x83, (%r14)                           # sub $1, %eax
        movb    $0xE8, 1(%r14)
        movb    $0x01, 2(%r14)
        addq    $3, %r14

        xorq    %rsi, %rsi
sym_emit_cell:
        cmpq    $32, %rsi
        jae     sym_emit_stores
        leaq    sym_var(%rip), %rax
        cmpb    $0, (%rax, %rsi, 1)
        je      sym_emit_next
        imulq   $33, %rsi, %rcx
        leaq    sym_r1(%rip), %rdi
        leaq    sym_r2(%rip), %r8
        leaq    sym_f1(%rip), %r9
        leaq    sym_f2(%rip), %r11
        xorq    %r10, %r10
sym_emit_forms:
        cmpq    $33, %r10
        jae     sym_emit_eval
        leaq    (%rcx, %r10, 1), %rax
        movzbl  (%rdi, %rax, 1), %edx                   # r1
        movzbl  (%r8, %rax, 1), %eax                    # r2
        subb    %dl, %al
        movb    %al, (%r11, %r10, 1)                    # f2 = r2 - r1
        xorq    %rax, %rax
        cmpq    %rsi, %r10
        sete    %al
        subb    %al, %dl
        movb    %dl, (%r9, %r10, 1)                     # f1 = r1 - e_j
        addq    $1, %r10
        jmp     sym_emit_forms
sym_emit_eval:
        movq    %rsi, an_i(%rip)
        movzbl  32(%r11), %eax
        movb    $0xB9, (%r14)                           # mov $const2, %ecx
        movl    %eax, 1(%r14)
        addq    $5, %r14
        leaq    sym_f2(%rip), %rsi
        call    sym_emit_terms
        movb    $0x0F, (%r14)                           # imul %eax, %ecx
        movb    $0xAF, 1(%r14)
        movb    $0xC8, 2(%r14)
        addq    $3, %r14
        leaq    sym_f1(%rip), %rsi
        movzbl  32(%rsi), %eax
        movb    $0x81, (%r14)                           # add $const1, %ecx
        movb    $0xC1, 1(%r14)
        movl    %eax, 2(%r14)
        addq    $6, %r14
        call    sym_emit_terms
        movb    $0x51, (%r14)                           # push %rcx
        addq    $1, %r14
        movq    an_i(%rip), %rsi
sym_emit_next:
        addq    $1, %rsi
        jmp     sym_emit_cell

sym_emit_stores:
        movq    $31, %rsi
sym_store_cell:
        leaq    sym_var(%rip), %rax
        cmpb    $0, (%rax, %rsi, 1)
        je      sym_store_next
        movb    $0x59, (%r14)                           # pop %rcx
        addq    $1, %r14
        movq    -56(%rbp), %rdx
        leaq    -16(%rdx, %rsi, 1), %rdx
        movb    $0x00, (%r14)                           # addb %cl, disp(%rbx)
        addq    $1, %r14
        EMIT_MEM 1
sym_store_next:
        subq    $1, %rsi
        jns     sym_store_cell
        movq    -56(%rbp), %rdx
        movb    $0xC6, (%r14)                           # movb $0, disp(%rbx)
        addq    $1, %r14
        EMIT_MEM 0
        movb    $0x00, (%r14)
        addq    $1, %r14
        PATCH_HERE_IF 0                                 # END:

        # the changed cells are unknown now, the start cell is 0
        movq    $0, an_i(%rip)
sym_forget:
        movq    an_i(%rip), %rsi
        cmpq    $32, %rsi
        jae     sym_forget_done
        addq    $1, an_i(%rip)
        leaq    sym_var(%rip), %rax
        cmpb    $0, (%rax, %rsi, 1)
        je      sym_forget
        movq    -56(%rbp), %rdx
        leaq    -16(%rdx, %rsi, 1), %rdx
        call    tb_forget
        jmp     sym_forget
sym_forget_done:
        movq    -56(%rbp), %rdx
        xorq    %rdi, %rdi
        call    tb_setclean
        movq    an_end(%rip), %r12
        jmp     compile_loop

# emits the code that adds the terms of the form at rsi to ecx
sym_emit_terms:
        xorq    %r10, %r10
sym_terms_loop:
        cmpq    $32, %r10
        jae     sym_terms_done
        movzbl  (%rsi, %r10, 1), %ecx
        testl   %ecx, %ecx
        jz      sym_terms_next
        movq    -56(%rbp), %rdx
        leaq    -16(%rdx, %r10, 1), %rdx
        movb    $0x0F, (%r14)
        movb    $0xB6, 1(%r14)
        addq    $2, %r14
        EMIT_MEM 2
        movb    $0x69, (%r14)
        movb    $0xD2, 1(%r14)
        movl    %ecx, 2(%r14)
        addq    $6, %r14
        movb    $0x01, (%r14)
        movb    $0xD1, 1(%r14)
        addq    $2, %r14
sym_terms_next:
        addq    $1, %r10
        jmp     sym_terms_loop
sym_terms_done:
        ret

# one iteration of the loop body on the rows, rax = -1 if the body is not something we can handle
sym_pass:
        movq    %r12, %r8
        leaq    sym_rows(%rip), %rdi
        movq    $16, %r9                                # the cell we are on
sym_pass_loop:
        movzbl  (%r8), %eax
        addq    $1, %r8
        cmpb    $43, %al
        je      sym_plus
        cmpb    $45, %al
        je      sym_minus
        cmpb    $62, %al
        je      sym_gt
        cmpb    $60, %al
        je      sym_lt
        cmpb    $91, %al
        je      sym_inner
        cmpb    $93, %al
        je      sym_pass_end
        jmp     sym_fail
sym_plus:
        movl    $1, %edx
        jmp     sym_add
sym_minus:
        movl    $-1, %edx
sym_add:
        imulq   $33, %r9, %rax
        addb    %dl, 32(%rdi, %rax, 1)
        jmp     sym_pass_loop
sym_gt:
        addq    $1, %r9
        cmpq    $31, %r9
        ja      sym_fail
        jmp     sym_pass_loop
sym_lt:
        subq    $1, %r9
        js      sym_fail
        jmp     sym_pass_loop
sym_pass_end:
        cmpq    $16, %r9
        jne     sym_fail
        movq    %r8, an_end(%rip)
        xorq    %rax, %rax
        ret
sym_fail:
        movq    $-1, %rax
        ret

# an inner loop [->+>++<<]: adds (delta * -inv(step)) * the cell to its targets and clears the cell
sym_inner:
        xorq    %rcx, %rcx
        xorq    %r10, %r10
        leaq    sym_ioffs(%rip), %r11
sym_inner_loop:
        movzbl  (%r8), %eax
        addq    $1, %r8
        cmpb    $62, %al
        je      sym_inner_gt
        cmpb    $60, %al
        je      sym_inner_lt
        cmpb    $43, %al
        je      sym_inner_plus
        cmpb    $45, %al
        je      sym_inner_minus
        cmpb    $93, %al
        je      sym_inner_end
        jmp     sym_fail
sym_inner_gt:
        addq    $1, %r10
        jmp     sym_inner_loop
sym_inner_lt:
        subq    $1, %r10
        jmp     sym_inner_loop
sym_inner_plus:
        movl    $1, %edx
        jmp     sym_inner_adjust
sym_inner_minus:
        movl    $-1, %edx
sym_inner_adjust:
        xorq    %rsi, %rsi
sym_inner_find:
        cmpq    %rcx, %rsi
        jae     sym_inner_new
        cmpq    %r10, (%r11, %rsi, 8)
        je      sym_inner_found
        addq    $1, %rsi
        jmp     sym_inner_find
sym_inner_found:
        leaq    sym_idels(%rip), %rax
        addb    %dl, (%rax, %rsi, 1)
        jmp     sym_inner_loop
sym_inner_new:
        cmpq    $16, %rcx
        jae     sym_fail
        movq    %r10, (%r11, %rcx, 8)
        leaq    sym_idels(%rip), %rax
        movb    %dl, (%rax, %rcx, 1)
        addq    $1, %rcx
        jmp     sym_inner_loop
sym_inner_end:
        testq   %r10, %r10
        jnz     sym_fail                                # it has to end where it started
        movq    %rcx, an_n(%rip)
        xorq    %rsi, %rsi
sym_inner_find0:
        cmpq    %rcx, %rsi
        jae     sym_fail
        cmpq    $0, (%r11, %rsi, 8)
        je      sym_inner_got0
        addq    $1, %rsi
        jmp     sym_inner_find0
sym_inner_got0:
        leaq    sym_idels(%rip), %rax
        movzbl  (%rax, %rsi, 1), %edx
        testb   $1, %dl
        jz      sym_fail
        NEG_INVERSE %edx, %eax, %ecx
        movl    %eax, an_f(%rip)
        movq    $0, an_i(%rip)
sym_inner_apply:
        movq    an_i(%rip), %rsi
        cmpq    an_n(%rip), %rsi
        jae     sym_inner_done
        addq    $1, an_i(%rip)
        movq    (%r11, %rsi, 8), %rdx
        testq   %rdx, %rdx
        jz      sym_inner_apply
        addq    %r9, %rdx                               # the row of the target
        cmpq    $31, %rdx
        ja      sym_fail
        leaq    sym_idels(%rip), %rax
        movzbl  (%rax, %rsi, 1), %eax
        imull   an_f(%rip), %eax
        movzbl  %al, %eax                               # the factor
        testl   %eax, %eax
        jz      sym_inner_apply
        imulq   $33, %rdx, %rsi
        leaq    (%rdi, %rsi, 1), %rsi                   # the target's row
        imulq   $33, %r9, %rcx
        leaq    (%rdi, %rcx, 1), %rcx                   # our row
        xorq    %r10, %r10
sym_inner_row:
        cmpq    $33, %r10
        jae     sym_inner_apply
        movzbl  (%rcx, %r10, 1), %edx
        imull   %eax, %edx
        addb    %dl, (%rsi, %r10, 1)
        addq    $1, %r10
        jmp     sym_inner_row
sym_inner_done:
        imulq   $33, %r9, %rcx
        leaq    (%rdi, %rcx, 1), %rcx
        xorq    %r10, %r10
sym_inner_zero:
        cmpq    $33, %r10
        jae     sym_pass_loop
        movb    $0, (%rcx, %r10, 1)
        addq    $1, %r10
        jmp     sym_inner_zero

# a loop that only moves, [>>>] and [<]
open_shift:
        testq   %rcx, %rcx
        jnz     open_generic
        FLUSH
        call    tb_clear
        movq    an_shift(%rip), %rdx
        cmpq    $1, %rdx
        je      open_shift_memchr
        cmpq    $-1, %rdx
        je      open_shift_sse
        cmpq    $3, %rdx                                # measured: for wider strides there are too few cells in a
        jg      open_shift_unrolled                     # window for the sse loop to beat the unrolled scalar one
        cmpq    $-3, %rdx
        jl      open_shift_unrolled
        jmp     open_shift_sse

# strides 2 and 3 and -1 to -3 look at 16 cells at a time: pcmpeqb finds the zeros, the mask keeps
# the ones that are cells of ours, bsf / bsr picks the first. wider strides fit too few cells in a
# window to be faster than the unrolled loop. the tape has spare bytes for the window to stick out.
open_shift_sse:
        movq    %rdx, %r8                               # r8 = |stride|
        xorq    %r11, %r11                              # r11 = 1 when scanning backwards
        testq   %rdx, %rdx
        jns     sse_forward
        negq    %r8
        movq    $1, %r11
sse_forward:
        xorq    %r9, %r9                                # r9 = mask
        xorq    %rsi, %rsi                              # rsi = distance of the next cell of ours
sse_mask_loop:
        cmpq    $15, %rsi
        ja      sse_mask_done
        movq    %rsi, %rcx
        testq   %r11, %r11
        jz      sse_mask_bit
        movq    $15, %rcx
        subq    %rsi, %rcx
sse_mask_bit:
        movq    $1, %rax
        shlq    %cl, %rax
        orq     %rax, %r9
        addq    %r8, %rsi
        jmp     sse_mask_loop
sse_mask_done:
        movq    %rsi, %r10                              # r10 = step: the first multiple of the stride past the window

        EMIT_ENTRY_CHECK 0
        movb    $0x66, (%r14)                           # pxor %xmm0, %xmm0
        movb    $0x0F, 1(%r14)
        movb    $0xEF, 2(%r14)
        movb    $0xC0, 3(%r14)
        addq    $4, %r14
        movq    %r14, an_t + 7 * 8(%rip)                # L
        movb    $0xF3, (%r14)                           # movdqu disp(%rbx), %xmm1
        movb    $0x0F, 1(%r14)
        movb    $0x6F, 2(%r14)
        testq   %r11, %r11
        jnz     sse_load_back
        movb    $0x0B, 3(%r14)
        addq    $4, %r14
        jmp     sse_load_done
sse_load_back:
        movb    $0x4B, 3(%r14)
        movb    $0xF1, 4(%r14)                          # disp8 = -15
        addq    $5, %r14
sse_load_done:
        movl    $0xC8740F66, (%r14)                     # pcmpeqb %xmm0, %xmm1
        movl    $0xC1D70F66, 4(%r14)                    # pmovmskb %xmm1, %eax
        addq    $8, %r14
        movb    $0x25, (%r14)                           # and $mask, %eax
        movl    %r9d, 1(%r14)
        addq    $5, %r14
        EMIT_JCC 0x85, 1                                # jnz F
        movq    %r10, %rax
        testq   %r11, %r11
        jz      sse_step_forward
        negq    %rax
sse_step_forward:
        movb    $0x48, (%r14)                           # add $step, %rbx
        movb    $0x83, 1(%r14)
        movb    $0xC3, 2(%r14)
        movb    %al, 3(%r14)
        addq    $4, %r14
        movq    an_t + 7 * 8(%rip), %rax                # jmp L
        subq    %r14, %rax
        subq    $5, %rax
        movb    $0xE9, (%r14)
        movl    %eax, 1(%r14)
        addq    $5, %r14
        PATCH_HERE 1                                    # F:
        testq   %r11, %r11
        jnz     sse_found_back
        movb    $0x0F, (%r14)                           # bsf %eax, %eax
        movb    $0xBC, 1(%r14)
        movb    $0xC0, 2(%r14)
        movb    $0x48, 3(%r14)                          # add %rax, %rbx
        movb    $0x01, 4(%r14)
        movb    $0xC3, 5(%r14)
        addq    $6, %r14
        jmp     sse_found_done
sse_found_back:
        movb    $0x0F, (%r14)                           # bsr %eax, %eax
        movb    $0xBD, 1(%r14)
        movb    $0xC0, 2(%r14)
        movb    $0x48, 3(%r14)                          # lea -15(%rbx, %rax), %rbx
        movb    $0x8D, 4(%r14)
        movb    $0x5C, 5(%r14)
        movb    $0x03, 6(%r14)
        movb    $0xF1, 7(%r14)
        addq    $8, %r14
sse_found_done:
        PATCH_HERE_IF 0                                 # END:
        jmp     shift_done

# the other strides are unrolled 4x: at L the cell at rbx is non-zero, so we check the next three
# and jump to a stub that moves rbx there, or move 4n and check again
open_shift_unrolled:
        EMIT_ENTRY_CHECK 0
        movq    %r14, an_t + 7 * 8(%rip)                # L
        movq    an_shift(%rip), %rdx
        EMIT_CMP_ZERO_DISP
        EMIT_JCC 0x84, 1                                # je E1
        movq    an_shift(%rip), %rdx
        addq    %rdx, %rdx
        EMIT_CMP_ZERO_DISP
        EMIT_JCC 0x84, 2                                # je E2
        movq    an_shift(%rip), %rdx
        leaq    (%rdx, %rdx, 2), %rdx
        EMIT_CMP_ZERO_DISP
        EMIT_JCC 0x84, 3                                # je E3
        movq    an_shift(%rip), %rdx
        shlq    $2, %rdx
        EMIT_ADD_RBX
        EMIT_CMP_ZERO
        movb    $0x0F, (%r14)                           # jne L
        movb    $0x85, 1(%r14)
        movq    an_t + 7 * 8(%rip), %rax
        subq    %r14, %rax
        subq    $6, %rax
        movl    %eax, 2(%r14)
        addq    $6, %r14
        movb    $0xE9, (%r14)                           # jmp END
        movl    $0, 1(%r14)
        leaq    1(%r14), %rax
        movq    %rax, an_p + 4 * 8(%rip)
        addq    $5, %r14
        PATCH_HERE 1                                    # E1:
        movq    an_shift(%rip), %rdx
        EMIT_ADD_RBX
        movb    $0xE9, (%r14)
        movl    $0, 1(%r14)
        leaq    1(%r14), %rax
        movq    %rax, an_p + 5 * 8(%rip)
        addq    $5, %r14
        PATCH_HERE 2                                    # E2:
        movq    an_shift(%rip), %rdx
        addq    %rdx, %rdx
        EMIT_ADD_RBX
        movb    $0xE9, (%r14)
        movl    $0, 1(%r14)
        leaq    1(%r14), %rax
        movq    %rax, an_p + 6 * 8(%rip)
        addq    $5, %r14
        PATCH_HERE 3                                    # E3:
        movq    an_shift(%rip), %rdx
        leaq    (%rdx, %rdx, 2), %rdx
        EMIT_ADD_RBX
        PATCH_HERE_IF 0                                 # END:
        PATCH_HERE 4
        PATCH_HERE 5
        PATCH_HERE 6
        jmp     shift_done

# [>] checks two cells and lets rawmemchr find the next zero
open_shift_memchr:
        EMIT_ENTRY_CHECK 0
        movb    $0x48, (%r14)                           # add $1, %rbx
        movb    $0x83, 1(%r14)
        movb    $0xC3, 2(%r14)
        movb    $0x01, 3(%r14)
        addq    $4, %r14
        EMIT_CMP_ZERO
        EMIT_JCC 0x84, 1                                # je END
        movb    $0x48, (%r14)                           # mov %rbx, %rdi
        movb    $0x89, 1(%r14)
        movb    $0xDF, 2(%r14)
        movb    $0x31, 3(%r14)                          # xor %esi, %esi
        movb    $0xF6, 4(%r14)
        movb    $0x48, 5(%r14)                          # movabs $rawmemchr, %rax
        movb    $0xB8, 6(%r14)
        movabsq $rawmemchr, %rax
        movq    %rax, 7(%r14)
        movb    $0xFF, 15(%r14)                         # call *%rax
        movb    $0xD0, 16(%r14)
        movb    $0x48, 17(%r14)                         # mov %rax, %rbx
        movb    $0x89, 18(%r14)
        movb    $0xC3, 19(%r14)
        addq    $20, %r14
        PATCH_HERE_IF 0                                 # END:
        PATCH_HERE 1
shift_done:
        movq    an_end(%rip), %r12
        xorq    %rdx, %rdx                              # after the loop the cell is 0
        xorq    %rdi, %rdi
        call    tb_setclean
        jmp     compile_loop

# compiles a plain [
# the loop stack gets the start of the body and the rel32 of the je (0 when there is none)
open_generic:
        FLUSH
        call    tb_clear
        cmpq    $0, an_nz(%rip)
        jne     generic_unchecked
        EMIT_CMP_ZERO
        movb    $0x0F, (%r14)
        movb    $0x84, 1(%r14)
        movl    $0, 2(%r14)
        leaq    2(%r14), %rax
        addq    $6, %r14
        pushq   %r14
        pushq   %rax
        jmp     compile_loop
generic_unchecked:
        pushq   %r14
        pushq   $0
        jmp     compile_loop

# compiles the ] instruction, without a jne when the cell is known to be 0 here
c_close:
        cmpq    %r15, %rsp
        je      compile_loop                            # unmatched ], ignore it
        movq    $0, an_once(%rip)
        movq    -56(%rbp), %rdx
        call    tb_get
        leaq    tb_known(%rip), %r8
        cmpb    $0, (%r8, %rsi, 1)
        je      close_flush
        leaq    tb_val(%rip), %r8
        cmpb    $0, (%r8, %rsi, 1)
        jne     close_flush
        movq    $1, an_once(%rip)
close_flush:
        FLUSH
        popq    %rax                                    # the je to patch, if there is one
        popq    %rsi                                    # the start of the body
        cmpq    $0, an_once(%rip)
        jne     close_patch
        EMIT_CMP_ZERO
        movb    $0x0F, (%r14)
        movb    $0x85, 1(%r14)
        movq    %rsi, %rcx
        leaq    6(%r14), %rdx                           # end of this jne
        subq    %rdx, %rcx
        movl    %ecx, 2(%r14)
        addq    $6, %r14
close_patch:
        testq   %rax, %rax
        jz      close_done
        movq    %r14, %rcx                              # patch the [ to jump here
        subq    %rax, %rcx
        subq    $4, %rcx
        movl    %ecx, (%rax)
close_done:
        call    tb_clear
        xorq    %rdx, %rdx                              # we left the loop: the cell is 0
        xorq    %rdi, %rdi
        call    tb_setclean
        jmp     compile_loop

finish:
        movq    %r15, %rsp                              # drop unmatched [ if there are any
        EMIT_CALL_FLUSH                                 # (owed stores at the very end are dead: not flushed)
        EMIT    jit_epilogue_tail, jit_epilogue_tail_end

        # make it executable
        movq    %r13, %rdi
        movq    %rbx, %rsi
        movl    $5, %edx                                # PROT_READ | PROT_EXEC
        call    mprotect
        testl   %eax, %eax
        jnz     jit_fail_unmap

        movq    $1048640, %rdi                          # zeroed tape, 1 MiB plus room for the sse windows
        movl    $1, %esi
        call    calloc
        testq   %rax, %rax
        jz      jit_fail_unmap
        movq    %rax, -48(%rbp)

        leaq    65536(%rax), %rdi                       # start 64 KiB in
        leaq    out_buf(%rip), %rsi
        movq    $getchar, %rdx
        leaq    OUT_SIZE(%rsi), %rcx
        call    *%r13

        movq    -48(%rbp), %rdi
        call    free
        movq    %r13, %rdi
        movq    %rbx, %rsi
        call    munmap
        xorq    %rax, %rax
        jmp     jit_return

jit_fail_unmap:
        movq    %r13, %rdi
        movq    %rbx, %rsi
        call    munmap
jit_fail:
        movl    $1, %eax
jit_return:
        leaq    -40(%rbp), %rsp
        popq    %r15
        popq    %r14
        popq    %r13
        popq    %r12
        popq    %rbx
        popq    %rbp
        ret
