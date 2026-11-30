; CPU and OS execution capability detection.
;
; int ag_cpu_detect(uint64_t *caps)
;
; Returns:
;   0  success
;  -1  invalid output pointer
;
; Capability bit assignments:
;   bit 0  scalar baseline
;   bit 1  SSE2
;   bit 2  AVX (hardware + OS state)
;   bit 3  AVX2
;   bit 4  AVX-512F
;   bit 5  AVX-512BW
;   bit 6  AVX-512VL
;   bit 7  POPCNT
;   bit 8  BMI1
;   bit 9  BMI2
;
; RBX is callee saved under System V AMD64 and is preserved.
; XGETBV is executed only after confirming OSXSAVE.

%include "internal.inc"

default rel
bits 64

section .text

export_fn ag_cpu_detect
    test    rdi, rdi
    jz      .invalid

    push    rbx

    mov     r8, rdi                ; output pointer
    xor     r9d, r9d               ; capability mask
    xor     r11d, r11d             ; XCR0 snapshot, zero if unavailable

    ; Scalar is always a valid fallback.
    bts     r9, 0

    ; CPUID leaf 0: maximum supported basic leaf.
    xor     eax, eax
    cpuid
    mov     r10d, eax

    cmp     r10d, 1
    jb      .check_leaf7

    ; CPUID leaf 1: baseline SIMD and OSXSAVE/AVX capabilities.
    mov     eax, 1
    xor     ecx, ecx
    cpuid

    ; SSE2: EDX bit 26.
    test    edx, 1 << 26
    jz      .no_sse2
    bts     r9, 1
.no_sse2:

    ; POPCNT: ECX bit 23.
    test    ecx, 1 << 23
    jz      .no_popcnt
    bts     r9, 7
.no_popcnt:

    ; XGETBV requires XSAVE, OSXSAVE, and AVX support.
    test    ecx, 1 << 26
    jz      .check_leaf7
    test    ecx, 1 << 27
    jz      .check_leaf7
    test    ecx, 1 << 28
    jz      .check_leaf7

    ; OSXSAVE is confirmed. XGETBV(0) is now safe to execute.
    xor     ecx, ecx
    xgetbv

    ; Preserve the complete XCR0 value.
    shl     rdx, 32
    or      rax, rdx
    mov     r11, rax

    ; AVX requires XCR0 bits 1 and 2 (XMM and YMM state).
    mov     rax, r11
    and     eax, 0x6
    cmp     eax, 0x6
    jne     .check_leaf7

    bts     r9, 2

.check_leaf7:
    ; CPUID leaf 7 is needed for AVX2, AVX 512 and BMI features.
    cmp     r10d, 7
    jb      .finish

    mov     eax, 7
    xor     ecx, ecx
    cpuid

    ; BMI1: EBX bit 3.
    test    ebx, 1 << 3
    jz      .no_bmi1
    bts     r9, 8
.no_bmi1:

    ; BMI2: EBX bit 8.
    test    ebx, 1 << 8
    jz      .no_bmi2
    bts     r9, 9
.no_bmi2:

    ; AVX2 and AVX 512 require the safe AVX execution state.
    bt      r9, 2
    jnc     .finish

    ; AVX2: leaf 7 EBX bit 5.
    test    ebx, 1 << 5
    jz      .no_avx2
    bts     r9, 3
.no_avx2:

    ; AVX 512 additionally requires XCR0 bits 1,2,5,6,7.
    ; Mask 0xE6 represents XMM, YMM, opmask and ZMM state.
    mov     rax, r11
    and     eax, 0xE6
    cmp     eax, 0xE6
    jne     .finish

    ; AVX 512F: EBX bit 16.
    test    ebx, 1 << 16
    jz      .finish
    bts     r9, 4

    ; AVX 512BW: EBX bit 30.
    test    ebx, 1 << 30
    jz      .no_avx512bw
    bts     r9, 5
.no_avx512bw:

    ; AVX 512VL: EBX bit 31.
    test    ebx, 1 << 31
    jz      .finish
    bts     r9, 6

.finish:
    mov     [r8], r9
    xor     eax, eax
    pop     rbx
    ret

.invalid:
    mov     eax, -1
    ret

section .note.GNU-stack noalloc noexec nowrite progbits
