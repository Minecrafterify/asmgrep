%include "internal.inc"

default rel
bits 64

extern ag_find_scalar
extern ag_find_sse2

section .text

; int ag_dispatch_plan(
;     struct ag_exec_plan *plan,  ; rdi
;     uint64_t cpu_caps,          ; rsi
;     const uint8_t *pattern,     ; rdx
;     size_t pattern_len,         ; rcx
;     size_t buffer_len,          ; r8
;     unsigned flags              ; r9d
; )
;
; Builds an immutable execution plan.
; Does not execute the search.

export_fn ag_dispatch_plan
    test    rdi, rdi
    jz      .invalid

    ; Explicit scalar mode always wins.
    test    r9d, FLAG_SCALAR
    jnz     .scalar

    ; Select SSE2 only when the CPU detector reports support.
    test    rsi, CAP_SSE2
    jnz     .sse2

.scalar:
    lea     rax, [rel ag_find_scalar]
    mov     [rdi + PLAN_SEARCH_FN], rax
    mov     [rdi + PLAN_HIGHLIGHT_FN], rax
    mov     qword [rdi + PLAN_FLAGS], PLAN_USE_SCALAR
    jmp     .success

.sse2:
    lea     rax, [rel ag_find_sse2]
    mov     [rdi + PLAN_SEARCH_FN], rax
    mov     [rdi + PLAN_HIGHLIGHT_FN], rax
    mov     qword [rdi + PLAN_FLAGS], PLAN_USE_SSE2

.success:
    mov     qword [rdi + PLAN_RESERVED], 0
    xor     eax, eax
    ret

.invalid:
    mov     eax, -1
    ret

gnu_stack
