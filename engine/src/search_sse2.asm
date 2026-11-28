; SSE2 substring search with adaptive anchor selection.
;
; For sufficiently large buffers and patterns, sample 64 evenly
; spaced haystack bytes and select the least frequent byte among
; five positions in the pattern.
;
; SSE2 scans for that anchor. Candidate matches are verified
; against the complete pattern.
;
; Short patterns and small buffers retain the last-byte anchor.

%include "internal.inc"

default rel
bits 64

section .text

export_fn ag_find_sse2
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 8
    mov     [rsp], r8

    ; Empty pattern matches at offset zero.
    test    rcx, rcx
    jz      .empty

    ; Pattern longer than haystack cannot match.
    cmp     rcx, rsi
    ja      .none

    ; Dedicated one-byte SSE2 search.
    cmp     rcx, 1
    jne     .general

    movzx   eax, byte [rdx]
    movd    xmm1, eax
    punpcklbw xmm1, xmm1
    punpcklwd xmm1, xmm1
    pshufd  xmm1, xmm1, 0

    xor     eax, eax

.one_byte_block:
    lea     r8, [rax + 64]
    cmp     r8, rsi
    ja      .one_byte_tail

    ; First 16 bytes.
    movdqu  xmm0, [rdi + rax]
    pcmpeqb xmm0, xmm1
    pmovmskb r9d, xmm0
    test    r9d, r9d
    jnz     .one_byte_found

    ; Next 16 bytes.
    movdqu  xmm2, [rdi + rax + 16]
    pcmpeqb xmm2, xmm1
    pmovmskb r9d, xmm2
    test    r9d, r9d
    jnz     .one_byte_found_16

    ; Next 16 bytes.
    movdqu  xmm2, [rdi + rax + 32]
    pcmpeqb xmm2, xmm1
    pmovmskb r9d, xmm2
    test    r9d, r9d
    jnz     .one_byte_found_32

    ; Final 16 bytes.
    movdqu  xmm2, [rdi + rax + 48]
    pcmpeqb xmm2, xmm1
    pmovmskb r9d, xmm2
    test    r9d, r9d
    jnz     .one_byte_found_48

    add     rax, 64
    jmp     .one_byte_block

.one_byte_found_16:
    add     rax, 16
    jmp     .one_byte_found

.one_byte_found_32:
    add     rax, 32
    jmp     .one_byte_found

.one_byte_found_48:
    add     rax, 48

.one_byte_found:
    bsf     r9d, r9d
    add     rax, r9
    jmp     .return
.one_byte_tail:
    cmp     rax, rsi
    jae     .none

    mov     r8b, [rdi + rax]
    cmp     r8b, [rdx]
    je      .return

    inc     rax
    jmp     .one_byte_tail

.general:
      ; Reuse both cached anchors when available.
      mov     r8, [rsp]
      cmp     qword [r8], -1
      je      .select_anchor

      mov     r14, [r8]
      mov     r15, [r8 + 8]
      jmp     .scan_setup

  .select_anchor:
      ; Default primary anchor: final pattern byte.
      mov     r14, rcx
      dec     r14

      ; Adaptive selection is worthwhile only for larger inputs.
      cmp     rcx, 8
      jb      .anchor_selected

      cmp     rsi, 4096
      jb      .anchor_selected

      ; Sample 64 evenly spaced haystack positions.
      mov     r13, 64
      mov     r15, rsi
      shr     r15, 6

      ; Lowest observed frequency so far.
      mov     r11, -1
      xor     r8d, r8d

      ; Long patterns get 64 anchor candidates.
      cmp     rcx, 64
      jae     .sample_many

  .sample_candidate:
      cmp     r8d, 0
      je      .anchor_zero

      cmp     r8d, 1
      je      .anchor_quarter

      cmp     r8d, 2
      je      .anchor_middle

      cmp     r8d, 3
      je      .anchor_three_quarters

      mov     r12, rcx
      dec     r12
      jmp     .count_anchor

  .anchor_zero:
      xor     r12d, r12d
      jmp     .count_anchor

  .anchor_quarter:
      mov     r12, rcx
      shr     r12, 2
      jmp     .count_anchor

  .anchor_middle:
      mov     r12, rcx
      shr     r12, 1
      jmp     .count_anchor

  .anchor_three_quarters:
      lea     r12, [rcx + rcx*2]
      shr     r12, 2
      jmp     .count_anchor

  .sample_many:
      ; Position = index * (pattern_length - 1) / 63.
      push    rcx
      push    rdx

      mov     rbx, rcx
      dec     rbx

      mov     rax, r8
      mul     rbx

      mov     ebx, 63
      div     rbx

      mov     r12, rax

      pop     rdx
      pop     rcx

  .count_anchor:
      movzx   ebx, byte [rdx + r12]

      xor     r10d, r10d
      xor     r9d, r9d

  .sample_loop:
      mov     rax, r9
      imul    rax, r15

      cmp     byte [rdi + rax], bl
      jne     .sample_next_byte

      inc     r10

  .sample_next_byte:
      inc     r9
      cmp     r9, r13
      jb      .sample_loop

      cmp     r10, r11
      jae     .next_anchor

      mov     r11, r10
      mov     r14, r12

  .next_anchor:
      inc     r8

      cmp     rcx, 64
      jae     .many_next

      cmp     r8, 5
      jb      .sample_candidate
      jmp     .anchor_selected

  .many_next:
      cmp     r8, 64
      jb      .sample_many
      jmp     .anchor_selected

  .anchor_selected:
      ; Choose a distinct secondary anchor.
      ; Primary at zero -> final byte; otherwise -> byte zero.
      test    r14, r14
      jnz     .secondary_zero

      mov     r15, rcx
      dec     r15
      jmp     .cache_anchors

  .secondary_zero:
      xor     r15d, r15d

  .cache_anchors:
      mov     r8, [rsp]
      mov     [r8], r14
      mov     [r8 + 8], r15

  .scan_setup:
      ; Preserve pattern length for verification.
      mov     r13, rcx

      ; Broadcast primary anchor byte.
      movzx   eax, byte [rdx + r14]
      movd    xmm1, eax
      punpcklbw xmm1, xmm1
      punpcklwd xmm1, xmm1
      pshufd  xmm1, xmm1, 0

      ; Broadcast secondary anchor byte.
      movzx   eax, byte [rdx + r15]
      movd    xmm3, eax
      punpcklbw xmm3, xmm3
      punpcklwd xmm3, xmm3
      pshufd  xmm3, xmm3, 0

      ; Candidate starts are [0, hay_len - pat_len].
      ; r8 is the exclusive candidate-start limit.
      mov     r8, rsi
      sub     r8, rcx
      inc     r8

      xor     eax, eax

  .block:
      ; Process 16 candidate starts at a time.
      lea     r9, [rax + 16]
      cmp     r9, r8
      ja      .tail

      ; Compute the base pointer for this candidate block.
      lea     r9, [rdi + rax]

      ; Compare primary anchor across 16 candidate starts.
      movdqu  xmm0, [r9 + r14]
      pcmpeqb xmm0, xmm1
      pmovmskb r10d, xmm0

      ; Skip the secondary load if no primary candidates exist.
      test    r10d, r10d
      jz      .advance

      ; Compare secondary anchor only when needed.
      movdqu  xmm2, [r9 + r15]
      pcmpeqb xmm2, xmm3
      pmovmskb r11d, xmm2

      ; Keep only starts matching both anchor bytes.
      and     r10d, r11d
      test    r10d, r10d
      jz      .advance

  .candidate:
      bsf     r9d, r10d

      ; Candidate pointer = hay + block_offset + candidate_bit.
      lea     r12, [rdi + rax]
      add     r12, r9

      ; Verify the complete pattern.
      xor     r11d, r11d

  .verify:
      mov     r9, r13
      sub     r9, r11
      cmp     r9, 16
      jb      .verify_tail

      movdqu  xmm0, [r12 + r11]
      movdqu  xmm2, [rdx + r11]
      pcmpeqb xmm0, xmm2
      pmovmskb r9d, xmm0

      cmp     r9d, 0xffff
      jne     .next_bit

      add     r11, 16
      jmp     .verify

  .verify_tail:
      cmp     r11, r13
      jae     .found

      mov     bl, [r12 + r11]
      cmp     bl, [rdx + r11]
      jne     .next_bit

      inc     r11
      jmp     .verify_tail

  .next_bit:
      lea     r9d, [r10 - 1]
      and     r10d, r9d
      jnz     .candidate

  .advance:
      add     rax, 16
      jmp     .block

  .tail:
      ; Scalar candidate-start handling.
      cmp     rax, r8
      jae     .none

      ; Compute candidate pointer once.
      lea     r12, [rdi + rax]

      ; Check primary anchor.
      mov     bl, [r12 + r14]
      cmp     bl, [rdx + r14]
      jne     .tail_next

      ; Check secondary anchor.
      mov     bl, [r12 + r15]
      cmp     bl, [rdx + r15]
      jne     .tail_next

      ; Verify the complete pattern.
      xor     r11d, r11d

  .tail_verify:
      mov     r9, r13
      sub     r9, r11
      cmp     r9, 16
      jb      .tail_verify_scalar

      movdqu  xmm0, [r12 + r11]
      movdqu  xmm2, [rdx + r11]
      pcmpeqb xmm0, xmm2
      pmovmskb r9d, xmm0

      cmp     r9d, 0xffff
      jne     .tail_next

      add     r11, 16
      jmp     .tail_verify

  .tail_verify_scalar:
      cmp     r11, r13
      jae     .found

      mov     bl, [r12 + r11]
      cmp     bl, [rdx + r11]
      jne     .tail_next

      inc     r11
      jmp     .tail_verify_scalar

  .tail_next:
      inc     rax
      jmp     .tail

  .found:
      mov     rax, r12
      sub     rax, rdi
      jmp     .return

.empty:
    xor     eax, eax
    jmp     .return

.none:
    mov     rax, -1

.return:
    add     rsp, 8
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

gnu_stack
