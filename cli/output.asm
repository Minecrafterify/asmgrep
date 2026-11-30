; Buffered output for the command-line front end.

%include "internal.inc"

default rel
bits 64

%define OUT_SIZE 65536

extern ag_utoa
extern ag_alloc
extern ag_free

section .bss
align 16
out_buf:  resb OUT_SIZE
out_used: resq 1

section .text

; long cli_write_all(int fd, const void *p, size_t n) -> 0 or -errno
cli_write_all:
.loop:
    test    rdx, rdx
    jz      .ok
    mov     eax, SYS_write
    mov     r8, rsi
    mov     r9, rdx
    syscall
    cmp     rax, -4                 ; EINTR
    je      .retry
    test    rax, rax
    js      .ret
    test    rax, rax
    jz      .zero_write
    add     r8, rax
    sub     r9, rax
    mov     rsi, r8
    mov     rdx, r9
    jmp     .loop
.retry:
    mov     rsi, r8
    mov     rdx, r9
    jmp     .loop
.ok:
    xor     eax, eax
    jmp     .ret

.zero_write:
    mov     rax, -5             ; -EIO
    jmp     .ret
.ret:
    ret

global cli_write_all:function hidden

; long cli_flush(void) -> 0 or -errno
global cli_flush:function hidden
cli_flush:
    mov     rdx, [out_used]
    mov     qword [out_used], 0
    lea     rsi, [out_buf]
    mov     edi, 1
    jmp     cli_write_all

; long cli_put(const void *p, size_t n) -> 0 or -errno
global cli_put:function hidden
cli_put:
    push    rbx
    push    r12
    sub     rsp, 8
    mov     rbx, rdi
    mov     r12, rsi

    mov     rax, OUT_SIZE
    sub     rax, [out_used]
    cmp     r12, rax
    jbe     .copy

    call    cli_flush
    test    rax, rax
    js      .out

    cmp     r12, OUT_SIZE
    jb      .copy

    mov     edi, 1
    mov     rsi, rbx
    mov     rdx, r12
    call    cli_write_all
    jmp     .out

.copy:
    lea     rdi, [out_buf]
    add     rdi, [out_used]
    mov     rsi, rbx
    mov     rcx, r12
    add     [out_used], r12
    rep movsb
    xor     eax, eax

.out:
    add     rsp, 8
    pop     r12
    pop     rbx
    ret


; long cli_put_ctx(ctx, data, len) -> 0 or -errno
; A zero CTX_OUT_PTR selects the original sequential output sink.
; Otherwise append to the context-owned buffer without writing stdout.
global cli_put_ctx:function hidden
cli_put_ctx:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 16

    mov     r13, rdi                ; context
    mov     rbx, rsi                ; source
    mov     r12, rdx                ; length

    mov     r15, [r13 + 144]        ; capacity also selects private mode
    test    r15, r15
    jz      .sequential

    mov     r14, [r13 + 136]        ; output pointer
    mov     rax, [r13 + 152]        ; bytes used
    mov     rcx, rax
    add     rcx, r12                ; required capacity
    jc      .fail

    cmp     rcx, r15
    ja      .grow

    ; A configured private sink may not have allocated its first buffer yet.
    test    r14, r14
    jnz     .append
    mov     rdx, r15
    jmp     .allocate

.grow:
    ; Grow by doubling with overflow protection.
    mov     rdx, r15

.grow_check:
    cmp     rdx, rcx
    jae     .allocate
    shl     rdx, 1
    jc      .fail
    test    rdx, rdx
    jz      .fail
    jmp     .grow_check

.allocate:
    mov     rdi, rdx
    mov     [rsp], rdx              ; new capacity
    call    ag_alloc
    test    rax, rax
    jz      .fail

    mov     [rsp + 8], rax          ; new pointer

    ; Preserve existing bytes before releasing the old mapping.
    mov     rdi, rax
    mov     rsi, r14
    mov     rcx, [r13 + 152]
    rep movsb

    mov     rdi, r14
    mov     rsi, r15
    test    rdi, rdi
    jz      .publish
    call    ag_free

.publish:
    mov     r14, [rsp + 8]
    mov     r15, [rsp]
    mov     [r13 + 136], r14
    mov     [r13 + 144], r15

.append:
    mov     rax, [r13 + 152]
    lea     rdi, [r14 + rax]
    mov     rsi, rbx
    mov     rcx, r12
    rep movsb
    add     [r13 + 152], r12
    xor     eax, eax
    jmp     .out

.sequential:
    mov     rdi, rbx
    mov     rsi, r12
    call    cli_put
    jmp     .out

.fail:
    mov     rax, -12                ; -ENOMEM / capacity overflow

.out:
    add     rsp, 16
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; Scan callback: prints "[lineno:]line\n".
; lineno 0 means no prefix.
global cli_line_cb:function hidden
cli_line_cb:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 64

    ; Arguments:
    ; rdi = callback context
    ; rsi = line number
    ; rdx = line pointer
    ; rcx = line length

    mov     r13, rdi
    mov     rbx, rdx
    mov     r12, rcx

    ; Load pattern information from callback context.
    mov     r14, [r13]
    mov     r15, [r13 + 8]

    ; Save line boundaries and line number.
    mov     [rsp + 32], rbx
    lea     rax, [rbx + r12]
    mov     [rsp + 40], rax
    mov     [rsp + 56], rsi

    ; Print filename prefix when provided.
    mov     rdi, [r13 + 24]
    test    rdi, rdi
    jz      .line_number

    mov     rsi, [r13 + 32]
    mov     rdx, rsi
    mov     rsi, rdi
    mov     rdi, r13
    call    cli_put_ctx
    test    rax, rax
    js      .fail

    lea     rdi, [filename_separator]
    mov     esi, 1
    mov     rdx, rsi
    mov     rsi, rdi
    mov     rdi, r13
    call    cli_put_ctx
    test    rax, rax
    js      .fail

.line_number:
    ; Print line number if requested.
    mov     rsi, [rsp + 56]
    test    rsi, rsi
    jz      .color_check

    mov     rdi, rsi
    lea     rsi, [rsp]
    call    ag_utoa

    mov     byte [rsp + rax], ':'
    lea     rdi, [rsp]
    lea     rsi, [rax + 1]
    mov     rdx, rsi
    mov     rsi, rdi
    mov     rdi, r13
    call    cli_put_ctx
    test    rax, rax
    js      .fail

.color_check:
    ; Color disabled?
    cmp     qword [r13 + 16], 0
    je      .plain

    ; Empty patterns are not highlighted.
    test    r15, r15
    jz      .plain

    ; Initialize the per-line anchor cache.
    ; Keep it away from the line-number formatting buffer at [rsp].
    mov     qword [rsp + 8], -1
    mov     qword [rsp + 16], -1

    ; Search for occurrences of the pattern.
.search:
    cmp     r12, r15
    jb      .tail

    mov     rdi, rbx
    mov     rsi, r12
    mov     rdx, r14
    mov     rcx, r15
    lea     r8, [rsp + 8]

    ; Use the highlighter selected by this file's execution plan.
    mov     rax, [r13 + 40]
    mov     rax, [rax + PLAN_HIGHLIGHT_FN]
    call    rax

    cmp     rax, -1
    je      .tail

    ; Convert the returned offset into the matching pointer.
    add     rbx, rax
    sub     r12, rax

.found:
    ; Save the matching position.
    mov     [rsp + 48], rbx

    ; Print uncolored text before the match.
    mov     rax, [rsp + 32]
    mov     rsi, rbx
    sub     rsi, rax
    jz      .highlight

    mov     rdi, rax
    mov     rdx, rsi
    mov     rsi, rdi
    mov     rdi, r13
    call    cli_put_ctx
    test    rax, rax
    js      .fail

.highlight:
    ; Start red highlighting.
    lea     rdi, [color_red]
    mov     esi, color_red_len
    mov     rdx, rsi
    mov     rsi, rdi
    mov     rdi, r13
    call    cli_put_ctx
    test    rax, rax
    js      .fail

    ; Print the matching text.
    mov     rdi, r14
    mov     rsi, r15
    mov     rdx, rsi
    mov     rsi, rdi
    mov     rdi, r13
    call    cli_put_ctx
    test    rax, rax
    js      .fail

    ; Reset terminal color.
    lea     rdi, [color_reset]
    mov     esi, color_reset_len
    mov     rdx, rsi
    mov     rsi, rdi
    mov     rdi, r13
    call    cli_put_ctx
    test    rax, rax
    js      .fail

    ; Continue after the matched substring.
    mov     rbx, [rsp + 48]
    add     rbx, r15
    sub     r12, r15
    mov     [rsp + 32], rbx
    jmp     .search

.tail:
    ; Print remaining uncolored text.
    mov     rax, [rsp + 40]
    sub     rax, [rsp + 32]
    jz      .newline

    mov     rdi, [rsp + 32]
    mov     rsi, rax
    mov     rdx, rsi
    mov     rsi, rdi
    mov     rdi, r13
    call    cli_put_ctx
    test    rax, rax
    js      .fail
    jmp     .newline

.plain:
    ; Print the entire line without highlighting.
    mov     rdi, rbx
    mov     rsi, r12
    mov     rdx, rsi
    mov     rsi, rdi
    mov     rdi, r13
    call    cli_put_ctx
    test    rax, rax
    js      .fail

.newline:
    lea     rdi, [newline]
    mov     esi, 1
    mov     rdx, rsi
    mov     rsi, rdi
    mov     rdi, r13
    call    cli_put_ctx
    test    rax, rax
    js      .fail

    xor     eax, eax
    jmp     .out

.fail:
    mov     eax, 1

.out:
    add     rsp, 64
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret



; ------------------------------------------------------------
; Context output
;
; Context ring entries:
;   +0 line pointer
;   +8 line length
;  +16 line number
;
; cli_context_emit(ctx, lineno, ptr, len, matched)
; ------------------------------------------------------------

cli_context_emit:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 64

    mov     r13, rdi
    mov     r12, rsi
    mov     rbx, rdx
    mov     r14, rcx
    mov     r15, r8

    ; Ignore lines already emitted by an overlapping range.
    cmp     r12, [r13 + 96]
    jbe     .emit_ok

    ; Start a new group if there is a gap.
    ; Group history survives file boundaries; line history does not.
    mov     rax, [r13 + 96]
    test    rax, rax
    jz      .first_group

    inc     rax
    cmp     r12, rax
    jbe     .emit_line
    jmp     .group_separator

.first_group:
    cmp     qword [r13 + 128], 0
    je      .emit_line

.group_separator:
    lea     rdi, [context_group_separator]
    mov     esi, context_group_separator_len
    mov     rdx, rsi
    mov     rsi, rdi
    mov     rdi, r13
    call    cli_put_ctx
    test    rax, rax
    js      .emit_fail

.emit_line:
    ; Match lines retain the existing formatter and highlighter.
    test    r15, r15
    jz      .emit_context

    mov     rdi, r13
    mov     rsi, r12
    cmp     qword [r13 + 120], 0
    jne     .emit_match_number
    xor     esi, esi

.emit_match_number:
    mov     rdx, rbx
    mov     rcx, r14
    call    cli_line_cb
    test    eax, eax
    jnz     .emit_fail

    jmp     .emit_record

.emit_context:
    ; Filename prefix uses '-' for context lines.
    mov     rdi, [r13 + 24]
    test    rdi, rdi
    jz      .context_number

    mov     rsi, [r13 + 32]
    mov     rdx, rsi
    mov     rsi, rdi
    mov     rdi, r13
    call    cli_put_ctx
    test    rax, rax
    js      .emit_fail

    lea     rdi, [context_separator]
    mov     esi, 1
    mov     rdx, rsi
    mov     rsi, rdi
    mov     rdi, r13
    call    cli_put_ctx
    test    rax, rax
    js      .emit_fail

.context_number:
    cmp     qword [r13 + 120], 0
    je      .context_text

    mov     rdi, r12
    lea     rsi, [rsp]
    call    ag_utoa

    mov     byte [rsp + rax], '-'
    lea     rdi, [rsp]
    lea     rsi, [rax + 1]
    mov     rdx, rsi
    mov     rsi, rdi
    mov     rdi, r13
    call    cli_put_ctx
    test    rax, rax
    js      .emit_fail

.context_text:
    mov     rdi, rbx
    mov     rsi, r14
    mov     rdx, rsi
    mov     rsi, rdi
    mov     rdi, r13
    call    cli_put_ctx
    test    rax, rax
    js      .emit_fail

    lea     rdi, [newline]
    mov     esi, 1
    mov     rdx, rsi
    mov     rsi, rdi
    mov     rdi, r13
    call    cli_put_ctx
    test    rax, rax
    js      .emit_fail

.emit_record:
    mov     [r13 + 96], r12
    mov     qword [r13 + 128], 1

.emit_ok:
    xor     eax, eax
    jmp     .emit_out

.emit_fail:
    mov     eax, 1

.emit_out:
    add     rsp, 64
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret


; ------------------------------------------------------------
; ag_scan_lines callback:
; cli_context_line_cb(ctx, lineno, ptr, len, matched)
; ------------------------------------------------------------

global cli_context_line_cb:function hidden
cli_context_line_cb:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 64

    mov     r13, rdi
    mov     [rsp], rsi
    mov     [rsp + 8], rdx
    mov     [rsp + 16], rcx
    mov     [rsp + 24], r8

    ; A matching line first flushes the saved before-context.
    test    r8, r8
    jz      .context_after_check

    mov     rax, [r13 + 80]
    mov     [rsp + 40], rax

    mov     rax, [r13 + 72]
    mov     rbx, [r13 + 64]
    add     rax, rbx
    sub     rax, [rsp + 40]
    cmp     rax, rbx
    jb      .oldest_ready
    sub     rax, rbx

.oldest_ready:
    mov     [rsp + 32], rax

.before_loop:
    cmp     qword [rsp + 40], 0
    je      .emit_match

    mov     rax, [rsp + 32]
    imul    rax, rax, 24
    mov     rbx, [r13 + 56]
    add     rbx, rax

    mov     rdi, r13
    mov     rsi, [rbx + 16]
    mov     rdx, [rbx]
    mov     rcx, [rbx + 8]
    xor     r8d, r8d
    call    cli_context_emit
    test    eax, eax
    jnz     .callback_fail

    inc     qword [rsp + 32]
    mov     rax, [r13 + 64]
    cmp     [rsp + 32], rax
    jb      .before_advance
    mov     qword [rsp + 32], 0

.before_advance:
    dec     qword [rsp + 40]
    jmp     .before_loop

.emit_match:
    mov     rdi, r13
    mov     rsi, [rsp]
    mov     rdx, [rsp + 8]
    mov     rcx, [rsp + 16]
    mov     r8, [rsp + 24]
    call    cli_context_emit
    test    eax, eax
    jnz     .callback_fail

    mov     rax, [r13 + 112]
    mov     [r13 + 88], rax
    jmp     .remember_line

.context_after_check:
    ; Emit a non-matching line if it is within -A.
    cmp     qword [r13 + 88], 0
    je      .remember_line

    mov     rdi, r13
    mov     rsi, [rsp]
    mov     rdx, [rsp + 8]
    mov     rcx, [rsp + 16]
    xor     r8d, r8d
    call    cli_context_emit
    test    eax, eax
    jnz     .callback_fail

    dec     qword [r13 + 88]

.remember_line:
    ; Save this line in the before-context ring.
    mov     rax, [r13 + 64]
    test    rax, rax
    jz      .callback_ok

    mov     rbx, [r13 + 72]
    imul    rdx, rbx, 24
    mov     r12, [r13 + 56]
    add     r12, rdx

    mov     rax, [rsp + 8]
    mov     [r12], rax
    mov     rax, [rsp + 16]
    mov     [r12 + 8], rax
    mov     rax, [rsp]
    mov     [r12 + 16], rax

    inc     rbx
    cmp     rbx, [r13 + 64]
    jb      .store_head
    xor     ebx, ebx

.store_head:
    mov     [r13 + 72], rbx

    mov     rax, [r13 + 80]
    cmp     rax, [r13 + 64]
    jae     .callback_ok
    inc     rax
    mov     [r13 + 80], rax

.callback_ok:
    xor     eax, eax
    jmp     .callback_out

.callback_fail:
    mov     eax, 1

.callback_out:
    add     rsp, 64
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret


section .rodata

newline: db 10
filename_separator: db ':'
context_separator: db '-'
context_group_separator: db '-', '-', 10
context_group_separator_len equ $ - context_group_separator
color_red:   db 27, "[31m"
color_red_len equ $ - color_red

color_reset: db 27, "[0m"
color_reset_len equ $ - color_reset

section .note.GNU-stack noalloc noexec nowrite progbits
