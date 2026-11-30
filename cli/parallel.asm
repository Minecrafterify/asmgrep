; Parallel CLI backend.
;
; The existing cli_traverse implementation remains the sequential
; reference backend. This module owns all parallel runtime state.
;
; Initial design:
;   - Linux clone based workers (no libc / pthread dependency).
;   - Bounded file work queue.
;   - One private scan context and output state per worker.
;   - Sequence numbered results for ordered output.
;   - Immutable search configuration shared by workers.

%include "internal.inc"
extern ag_alloc
extern ag_free
extern ag_map_file
extern ag_unmap
extern cli_scan_mapped_file

default rel
bits 64

; Linux x86-64 thread and synchronization syscalls.
%define SYS_futex           202
%define SYS_sched_getaffinity 204
%define SYS_gettid           186
%define SYS_exit             60
%define SYS_munmap            11
%define SYS_clone            56

; clone flags.
%define CLONE_VM             0x00000100
%define CLONE_FS             0x00000200
%define CLONE_FILES          0x00000400
%define CLONE_SIGHAND        0x00000800
%define CLONE_THREAD         0x00010000
%define CLONE_SYSVSEM        0x00040000
%define CLONE_PARENT_SETTID  0x00100000
%define CLONE_CHILD_CLEARTID 0x00200000

%define THREAD_CLONE_FLAGS \
    (CLONE_VM | CLONE_FS | CLONE_FILES | CLONE_SIGHAND | \
     CLONE_THREAD | CLONE_SYSVSEM)

; futex operations.
%define FUTEX_WAIT           0
%define FUTEX_WAKE           1
%define FUTEX_PRIVATE_FLAG   128

; Queue limits. These are initial implementation limits, not
; user visible thread count limits.
%define PAR_QUEUE_CAP        64
%define PAR_WORKER_STACK     1048576
%define PAR_OUTPUT_SIZE      65536
%define PAR_CONTEXT_SIZE     160

; Shared queue state.
%define Q_HEAD               0
%define Q_TAIL               8
%define Q_COUNT              16
%define Q_CLOSED             24
%define Q_MUTEX              32
%define Q_NOT_EMPTY          36
%define Q_NOT_FULL           40
%define Q_SEQUENCE           48
%define Q_ENTRIES             64

; Completion ring: 64 independently synchronized result slots.
%define PAR_RESULT_CAP       64
%define PAR_RESULT_STRIDE    80

%define R_SEQUENCE           0
%define R_READY              8
%define R_PAYLOAD            16

; Result payload (eight qwords, copied as one record).
%define RP_OUT_PTR           0
%define RP_OUT_LEN           8
%define RP_OUT_CAP           16
%define RP_ERR_PTR           24
%define RP_ERR_LEN           32
%define RP_ERR_CAP           40
%define RP_STATUS            48
%define RP_CONTEXT           56
%define RP_SIZE              64

; Per worker state.
%define W_STACK              0
%define W_STACK_SIZE         8
%define W_TID                16
%define W_STATE              24
%define W_OUTPUT             32
%define W_OUTPUT_USED        40
%define W_CONTEXT            48
%define W_PLAN               56
%define W_STATUS             64
%define W_SIZE               72

section .bss

align 64
parallel_queue:
    resb Q_ENTRIES + PAR_QUEUE_CAP * 24

align 64
parallel_results:
    resb PAR_RESULT_CAP * PAR_RESULT_STRIDE

section .text

; cli_parallel(opts, ctx)
;
; Temporary safe entry point. The worker runtime will replace this
; delegation once queueing, worker execution, and ordered emission
; are implemented and tested.
;
; Keeping the entry point linkable lets us build this module
; independently without changing the existing CLI behavior.
global cli_parallel:function hidden
extern cli_traverse

cli_parallel:
    call    cli_traverse wrt ..plt
    ret

; ------------------------------------------------------------
; parallel_workers_alloc(worker_count)
;
; Allocates worker_count * W_SIZE bytes.
;
; Returns:
;   RAX = allocated memory
;   RAX = 0 on invalid count or allocation failure
;
; ag_alloc uses anonymous mmap, so memory is zero-initialized.
; ------------------------------------------------------------

global parallel_workers_alloc:function hidden

parallel_workers_alloc:
    test    rdi, rdi
    jle     .alloc_fail

    ; Check multiplication for signed overflow.
    imul    rdi, rdi, W_SIZE
    jo      .alloc_fail

    ; ag_alloc(size)
    call    ag_alloc
    ret

.alloc_fail:
    xor     eax, eax
    ret

; ------------------------------------------------------------
; parallel_worker_stack_alloc(void)
;
; Allocates one worker stack.
;
; Returns:
;   RAX = stack base
;   RAX = 0 on allocation failure
; ------------------------------------------------------------

global parallel_worker_stack_alloc:function hidden

parallel_worker_stack_alloc:
    mov     edi, PAR_WORKER_STACK
    jmp     ag_alloc

; ------------------------------------------------------------
; parallel_workers_create(worker_count)
;
; Allocates worker records and one private stack per worker.
;
; Returns:
;   RAX = worker array
;   RAX = 0 on failure
;
; On failure, releases all previously allocated stacks
; and the worker array.
; ------------------------------------------------------------

global parallel_workers_create:function hidden

parallel_workers_create:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15

    mov     r13, rdi
    call    parallel_workers_alloc
    test    rax, rax
    jz      .create_fail

    mov     r12, rax
    xor     ebx, ebx

.allocate_loop:
    cmp     rbx, r13
    jae     .create_done

    ; Keep this worker record pointer across allocator calls.
    imul    rdx, rbx, W_SIZE
    lea     r14, [r12 + rdx]

    ; Allocate the worker's private stack.
    call    parallel_worker_stack_alloc
    test    rax, rax
    jz      .cleanup_partial

    mov     [r14 + W_STACK], rax
    mov     qword [r14 + W_STACK_SIZE], PAR_WORKER_STACK

    ; Allocate and zero its private CLI context.
    mov     edi, PAR_CONTEXT_SIZE
    call    ag_alloc
    test    rax, rax
    jz      .cleanup_partial

    mov     [r14 + W_CONTEXT], rax
    mov     r15, rax
    mov     rdi, r15
    xor     eax, eax
    mov     ecx, PAR_CONTEXT_SIZE / 8
    rep     stosq

    ; Allocate and zero its private execution plan storage.
    mov     edi, PLAN_SIZE
    call    ag_alloc
    test    rax, rax
    jz      .cleanup_partial

    mov     [r14 + W_PLAN], rax
    mov     rdi, rax
    xor     eax, eax
    mov     ecx, PLAN_SIZE / 8
    rep     stosq

    inc     rbx
    jmp     .allocate_loop

.cleanup_partial:
    ; Include the current record: it may contain partial allocations.
    lea     r14, [rbx + 1]

.cleanup_loop:
    test    r14, r14
    jz      .cleanup_records

    dec     r14
    imul    rdx, r14, W_SIZE
    lea     r15, [r12 + rdx]

    ; Release plan, if allocated.
    mov     rdi, [r15 + W_PLAN]
    test    rdi, rdi
    jz      .cleanup_context
    mov     rsi, PLAN_SIZE
    call    ag_free

.cleanup_context:
    ; Release context, if allocated.
    mov     rdi, [r15 + W_CONTEXT]
    test    rdi, rdi
    jz      .cleanup_stack
    mov     rsi, PAR_CONTEXT_SIZE
    call    ag_free

.cleanup_stack:
    ; Release stack, if allocated.
    mov     rdi, [r15 + W_STACK]
    test    rdi, rdi
    jz      .cleanup_loop
    mov     rsi, [r15 + W_STACK_SIZE]
    call    ag_free
    jmp     .cleanup_loop

.cleanup_records:
    mov     rdi, r12
    mov     rsi, r13
    imul    rsi, rsi, W_SIZE
    call    ag_free

.create_fail:
    xor     eax, eax
    jmp     .create_return

.create_done:
    mov     rax, r12

.create_return:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; ------------------------------------------------------------
; parallel_mutex_lock(uint32_t *mutex)
;
; State:
;   0 = unlocked
;   1 = locked, no known waiters
;   2 = locked, contended
; ------------------------------------------------------------


; ------------------------------------------------------------
; parallel_workers_start(workers, count)
;
; Starts one Linux clone thread per worker record.
; Each worker marks W_STATE=1 and enters the scan loop.
;
; Returns:
;    0 on success
;   <0 negative Linux errno on failure
;
; If creation partially fails, already created workers remain
; joinable through parallel_workers_join().
; ------------------------------------------------------------

global parallel_workers_start:function hidden

parallel_workers_start:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15

    mov     r12, rdi
    mov     r13, rsi
    xor     ebx, ebx

.start_loop:
    cmp     rbx, r13
    jae     .start_done

    imul    r14, rbx, W_SIZE
    lea     r15, [r12 + r14]

    ; Calculate aligned stack top.
    mov     rax, [r12 + r14 + W_STACK]
    add     rax, [r12 + r14 + W_STACK_SIZE]
    and     rax, -16

    ; clone(flags, stack, parent_tid, child_tid, tls)
    mov     rsi, rax
    lea     rdx, [r12 + r14 + W_TID]
    mov     r10, rdx
    mov     edi, THREAD_CLONE_FLAGS | CLONE_PARENT_SETTID | CLONE_CHILD_CLEARTID
    xor     r8d, r8d
    xor     r9d, r9d
    mov     eax, SYS_clone
    syscall

    test    rax, rax
    jz      .worker_entry

    ; Negative result means clone failed.
    cmp     rax, -4095
    jae     .start_return

    inc     rbx
    jmp     .start_loop

.start_done:
    xor     eax, eax
    jmp     .start_return

; Child execution begins here on its private stack.
.worker_entry:
    mov     qword [r15 + W_STATE], 1
    jmp     parallel_worker_scan_loop

.start_return:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret



; ------------------------------------------------------------
; parallel_worker_scan_loop(void)
;
; Real file search worker.
;
; Worker record handoff:
;   W_OUTPUT      = shared cli_opts pointer
;   W_OUTPUT_USED = shared main context pointer
;   W_STATUS      = FLAG_LINENO / FLAG_SCALAR scan flags
;
; Each worker owns its context, plan, and output buffer.
; Results transfer output buffer ownership to the ordered emitter.
; ------------------------------------------------------------

parallel_worker_scan_loop:
    sub     rsp, 112

.worker_next:
    ; Queue entry at [rsp + 16]:
    ;   +0 path, +8 path length, +16 sequence.
    lea     rdi, [rsp + 16]
    call    parallel_queue_pop
    test    eax, eax
    jz      .worker_exit

    mov     r12, [rsp + 16]     ; owned path
    mov     r13, [rsp + 24]     ; path length
    mov     r14, [rsp + 32]     ; sequence

    ; Initialize this worker's private context for this file.
    mov     rdi, [r15 + W_CONTEXT]
    mov     rbx, [r15 + W_OUTPUT_USED] ; main context

    mov     rax, [rbx + 0]
    mov     [rdi + 0], rax      ; CTX_PATTERN
    mov     rax, [rbx + 8]
    mov     [rdi + 8], rax      ; CTX_PATLEN
    mov     rax, [rbx + 16]
    mov     [rdi + 16], rax     ; CTX_COLOR

    ; Print filenames only when searching multiple operands.
    mov     rax, [r15 + W_OUTPUT] ; cli_opts
    cmp     qword [rax + 24], 1
    jbe     .no_filename
    mov     [rdi + 24], r12
    mov     [rdi + 32], r13
    jmp     .filename_ready

.no_filename:
    mov     qword [rdi + 24], 0
    mov     qword [rdi + 32], 0

.filename_ready:
    mov     rax, [r15 + W_PLAN]
    mov     [rdi + 40], rax     ; CTX_PLAN
    mov     rax, [rbx + 48]
    mov     [rdi + 48], rax     ; CTX_CAPS

    ; Ordinary search mode: no context ring.
    mov     qword [rdi + 56], 0
    mov     qword [rdi + 64], 0
    mov     qword [rdi + 72], 0
    mov     qword [rdi + 80], 0
    mov     qword [rdi + 88], 0
    mov     qword [rdi + 96], 0

    mov     rax, [rbx + 104]
    mov     [rdi + 104], rax    ; CTX_BEFORE
    mov     rax, [rbx + 112]
    mov     [rdi + 112], rax    ; CTX_AFTER
    mov     rax, [rbx + 120]
    mov     [rdi + 120], rax    ; CTX_SHOW_LINENO
    mov     qword [rdi + 128], 0 ; CTX_GROUP_EMITTED

    ; Configure a private output sink. Allocation is lazy.
    mov     qword [rdi + 136], 0
    mov     qword [rdi + 144], PAR_OUTPUT_SIZE
    mov     qword [rdi + 152], 0

    ; Map the queued file.
    mov     rdi, r12
    lea     rsi, [rsp]
    call    ag_map_file
    test    rax, rax
    js      .map_failed

    ; Scan using this worker's private context and plan.
    mov     rdi, [r15 + W_OUTPUT] ; opts
    mov     rsi, [r15 + W_CONTEXT]
    lea     rdx, [rsp]            ; mapping
    mov     rcx, [r15 + W_PLAN]
    mov     r8, [r15 + W_STATUS]  ; scan flags
    call    cli_scan_mapped_file

    ; Preserve the scan result as the per file status.
    test    rax, rax
    js      .scan_failed
    mov     ebx, 1                ; no match
    jz      .unmap_file
    xor     ebx, ebx              ; matched

.unmap_file:
    lea     rdi, [rsp]
    call    ag_unmap
    jmp     .publish_result

.scan_failed:
    mov     ebx, 2
    lea     rdi, [rsp]
    call    ag_unmap
    jmp     .publish_result

.map_failed:
    mov     ebx, 2

.publish_result:
    ; Build the eight qword result payload at [rsp + 40].
    ; Output buffer ownership transfers to the result consumer.
    lea     rdi, [rsp + 40]
    xor     eax, eax
    mov     ecx, RP_SIZE / 8
    rep     stosq

    mov     rdi, [r15 + W_CONTEXT]
    mov     rax, [rdi + 136]
    mov     [rsp + 40 + RP_OUT_PTR], rax
    mov     rax, [rdi + 152]
    mov     [rsp + 40 + RP_OUT_LEN], rax
    mov     rax, [rdi + 144]
    mov     [rsp + 40 + RP_OUT_CAP], rax
    mov     [rsp + 40 + RP_STATUS], rbx
    mov     [rsp + 40 + RP_CONTEXT], r14

    ; Clear the context's ownership before the next job/destructor.
    mov     qword [rdi + 136], 0
    mov     qword [rdi + 144], 0
    mov     qword [rdi + 152], 0

    ; Release the queue owned path copy.
    mov     rdi, r12
    lea     rsi, [r13 + 1]
    call    ag_free

    mov     rdi, r14
    lea     rsi, [rsp + 40]
    call    parallel_result_publish
    test    eax, eax
    jnz     .worker_exit_error

    jmp     .worker_next

.worker_exit:
    mov     eax, SYS_exit
    xor     edi, edi
    syscall
    ud2

.worker_exit_error:
    mov     eax, SYS_exit
    mov     edi, 1
    syscall
    ud2


; ------------------------------------------------------------
; parallel_workers_join(workers, count)
;
; Waits for every started worker's kernel cleared TID.
; Unstarted worker records (TID=0) are skipped.
;
; Returns:
;    0 on success
;   <0 negative Linux errno on futex failure
; ------------------------------------------------------------

global parallel_workers_join:function hidden

parallel_workers_join:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15

    mov     r12, rdi
    mov     r13, rsi
    xor     ebx, ebx

.join_loop:
    cmp     rbx, r13
    jae     .join_done

    imul    r14, rbx, W_SIZE
    lea     rdi, [r12 + r14 + W_TID]

.wait_tid:
    mov     r15d, [rdi]
    test    r15d, r15d
    jz      .next_worker

    ; FUTEX_WAIT on the child TID. Kernel clears it on exit.
    mov     eax, SYS_futex
    mov     esi, FUTEX_WAIT
    mov     edx, r15d
    xor     r10d, r10d
    xor     r8d, r8d
    xor     r9d, r9d
    syscall

    test    rax, rax
    jns     .wait_tid

    ; Retry if the TID changed before sleeping or we were interrupted.
    cmp     rax, -11
    je      .wait_tid
    cmp     rax, -4
    je      .wait_tid

    jmp     .join_return

.next_worker:
    inc     rbx
    jmp     .join_loop

.join_done:
    xor     eax, eax

.join_return:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; ------------------------------------------------------------
; parallel_workers_destroy(workers, count)
;
; Releases worker owned plans, contexts, stacks, and the array.
; Call only after every started worker has been joined.
; ------------------------------------------------------------

global parallel_workers_destroy:function hidden

parallel_workers_destroy:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15

    mov     r12, rdi
    mov     r13, rsi
    xor     ebx, ebx

.destroy_loop:
    cmp     rbx, r13
    jae     .destroy_array

    imul    rax, rbx, W_SIZE
    lea     r14, [r12 + rax]

    ; Free the worker's private plan.
    mov     rdi, [r14 + W_PLAN]
    test    rdi, rdi
    jz      .destroy_context
    mov     esi, PLAN_SIZE
    call    ag_free

.destroy_context:
    ; Release allocations owned by the private context.
    mov     r15, [r14 + W_CONTEXT]
    test    r15, r15
    jz      .destroy_stack

    ; Private output buffer: anonymous mmap via ag_alloc.
    mov     rdi, [r15 + 136]        ; CTX_OUT_PTR
    test    rdi, rdi
    jz      .destroy_ring
    mov     rsi, [r15 + 144]        ; CTX_OUT_CAP
    call    ag_free

.destroy_ring:
    ; Context ring: allocated with mmap, not ag_alloc.
    mov     rdi, [r15 + 56]         ; CTX_RING
    test    rdi, rdi
    jz      .destroy_context_record

    mov     rsi, [r15 + 64]         ; CTX_RING_CAP * 3 * 8
    lea     rsi, [rsi + rsi * 2]
    shl     rsi, 3
    mov     eax, SYS_munmap
    syscall

.destroy_context_record:
    mov     rdi, r15
    mov     esi, PAR_CONTEXT_SIZE
    call    ag_free

.destroy_stack:
    ; Free the worker's stack using its recorded allocation size.
    mov     rdi, [r14 + W_STACK]
    test    rdi, rdi
    jz      .destroy_next
    mov     rsi, [r14 + W_STACK_SIZE]
    call    ag_free

.destroy_next:
    inc     rbx
    jmp     .destroy_loop

.destroy_array:
    mov     rdi, r12
    mov     rsi, r13
    imul    rsi, rsi, W_SIZE
    call    ag_free

    xor     eax, eax
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret


global parallel_mutex_lock:function hidden
parallel_mutex_lock:
    xor     eax, eax
    mov     edx, 1
    lock cmpxchg dword [rdi], edx
    je      .acquired

.contended:
    mov     eax, 2
    xchg    dword [rdi], eax
    test    eax, eax
    jz      .acquired

    mov     eax, SYS_futex
    mov     esi, FUTEX_WAIT | FUTEX_PRIVATE_FLAG
    mov     edx, 2
    xor     r10d, r10d
    xor     r8d, r8d
    xor     r9d, r9d
    syscall

    jmp     .contended

.acquired:
    ret


; ------------------------------------------------------------
; parallel_mutex_unlock(uint32_t *mutex)
; ------------------------------------------------------------

global parallel_mutex_unlock:function hidden
parallel_mutex_unlock:
    xor     eax, eax
    xchg    dword [rdi], eax
    cmp     eax, 2
    jne     .done

    mov     eax, SYS_futex
    mov     esi, FUTEX_WAKE | FUTEX_PRIVATE_FLAG
    mov     edx, 1
    xor     r10d, r10d
    xor     r8d, r8d
    xor     r9d, r9d
    syscall

.done:
    ret

; ------------------------------------------------------------
; parallel_cpu_count(void)
;
; Returns the number of CPUs available to this process.
;
; Uses sched_getaffinity with a dynamically growing CPU mask.
; No fixed worker count or CPU mask size assumption.
;
; Returns:
;   > 0   available CPU count
;   < 0   negative Linux errno
;
; Preserves all System V callee saved registers.
; ------------------------------------------------------------

global parallel_cpu_count:function hidden

parallel_cpu_count:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15

    ; Initial mask size: 128 bytes.
    mov     r13, 128

.retry:
    ; Allocate a fresh mask.
    mov     rdi, r13
    call    ag_alloc

    test    rax, rax
    jz      .out_of_memory

    mov     r12, rax

    ; sched_getaffinity(0, mask_size, mask)
    xor     edi, edi
    mov     rsi, r13
    mov     rdx, r12
    mov     eax, SYS_sched_getaffinity
    syscall

    test    rax, rax
    jns     .affinity_ok

    ; EINVAL means the supplied mask is too small.
    cmp     rax, -22
    je      .grow_mask

    ; Preserve the original syscall error.
    mov     r15, rax
    jmp     .free_error

.grow_mask:
    mov     rdi, r12
    mov     rsi, r13
    call    ag_free

    ; Double mask size, checking for overflow.
    shl     r13, 1
    jz      .mask_overflow

    jmp     .retry

.affinity_ok:
    ; Linux returns the number of bytes in the affinity mask.
    ; Be defensive if a kernel returns zero.
    test    rax, rax
    jnz     .length_ready

    mov     rax, r13

.length_ready:
    mov     r14, rax

    ; Count set bits without requiring POPCNT.
    xor     r15d, r15d
    xor     ebx, ebx

.byte_loop:
    cmp     rbx, r14
    jae     .count_done

    movzx   eax, byte [r12 + rbx]
    mov     ecx, 8

.bit_loop:
    test    al, 1
    jz      .next_bit

    inc     r15

.next_bit:
    shr     al, 1
    dec     ecx
    jnz     .bit_loop

    inc     rbx
    jmp     .byte_loop

.count_done:
    ; Release the affinity mask.
    mov     rdi, r12
    mov     rsi, r13
    call    ag_free

    test    r15, r15
    jz      .invalid_mask

    mov     rax, r15
    jmp     .return

.free_error:
    mov     rdi, r12
    mov     rsi, r13
    call    ag_free

    mov     rax, r15
    jmp     .return

.out_of_memory:
    mov     rax, -12
    jmp     .return

.mask_overflow:
    mov     rax, -22
    jmp     .return

.invalid_mask:
    mov     rax, -22

.return:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret



; ------------------------------------------------------------
; Bounded file queue.
;
; Entry layout:
;   +0  owned path pointer
;   +8  path length
;   +16 sequence number
;
; push(path, length) -> sequence number or negative errno
; pop(output_entry)  -> 1 item, 0 closed and empty
; close()            -> wakes blocked producers/consumers
; init()             -> resets queue before starting workers
; ------------------------------------------------------------

global parallel_queue_init:function hidden
parallel_queue_init:
    lea     rdi, [rel parallel_queue]
    xor     eax, eax
    mov     ecx, (Q_ENTRIES + PAR_QUEUE_CAP * 24) / 8
    rep stosq
    ret

global parallel_queue_push:function hidden
parallel_queue_push:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15

    mov     r12, rdi
    mov     r13, rsi

    cmp     r13, -1
    je      .push_invalid

    lea     rdi, [r13 + 1]
    call    ag_alloc
    test    rax, rax
    jz      .push_nomem

    mov     r14, rax
    mov     rdi, r14
    mov     rsi, r12
    mov     rcx, r13
    rep movsb
    mov     byte [rdi], 0

.push_retry:
    lea     rdi, [rel parallel_queue + Q_MUTEX]
    call    parallel_mutex_lock

    cmp     qword [rel parallel_queue + Q_CLOSED], 0
    jne     .push_closed

    cmp     qword [rel parallel_queue + Q_COUNT], PAR_QUEUE_CAP
    jb      .push_room

    mov     ebx, [rel parallel_queue + Q_NOT_FULL]
    lea     rdi, [rel parallel_queue + Q_MUTEX]
    call    parallel_mutex_unlock

    lea     rdi, [rel parallel_queue + Q_NOT_FULL]
    mov     esi, FUTEX_WAIT | FUTEX_PRIVATE_FLAG
    mov     edx, ebx
    xor     r10d, r10d
    xor     r8d, r8d
    xor     r9d, r9d
    mov     eax, SYS_futex
    syscall
    jmp     .push_retry

.push_room:
    cmp     qword [rel parallel_queue + Q_CLOSED], 0
    jne     .push_closed

    mov     r15, [rel parallel_queue + Q_SEQUENCE]
    inc     qword [rel parallel_queue + Q_SEQUENCE]

    mov     rax, [rel parallel_queue + Q_TAIL]
    lea     rdx, [rax + rax * 2]
    shl     rdx, 3
    lea     r11, [rel parallel_queue + Q_ENTRIES]
    add     rdx, r11

    mov     [rdx], r14
    mov     [rdx + 8], r13
    mov     [rdx + 16], r15

    inc     rax
    and     eax, PAR_QUEUE_CAP - 1
    mov     [rel parallel_queue + Q_TAIL], rax
    inc     qword [rel parallel_queue + Q_COUNT]
    inc     dword [rel parallel_queue + Q_NOT_EMPTY]

    lea     rdi, [rel parallel_queue + Q_MUTEX]
    call    parallel_mutex_unlock

    lea     rdi, [rel parallel_queue + Q_NOT_EMPTY]
    mov     esi, FUTEX_WAKE | FUTEX_PRIVATE_FLAG
    mov     edx, 1
    xor     r10d, r10d
    xor     r8d, r8d
    xor     r9d, r9d
    mov     eax, SYS_futex
    syscall

    mov     rax, r15
    jmp     .push_return

.push_closed:
    lea     rdi, [rel parallel_queue + Q_MUTEX]
    call    parallel_mutex_unlock
    mov     rdi, r14
    lea     rsi, [r13 + 1]
    call    ag_free
    mov     rax, -32
    jmp     .push_return

.push_invalid:
    mov     rax, -22
    jmp     .push_return

.push_nomem:
    mov     rax, -12

.push_return:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret


global parallel_queue_pop:function hidden
parallel_queue_pop:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15

    mov     r12, rdi

.pop_retry:
    lea     rdi, [rel parallel_queue + Q_MUTEX]
    call    parallel_mutex_lock

    cmp     qword [rel parallel_queue + Q_COUNT], 0
    jne     .pop_item

    cmp     qword [rel parallel_queue + Q_CLOSED], 0
    jne     .pop_closed

    mov     ebx, [rel parallel_queue + Q_NOT_EMPTY]
    lea     rdi, [rel parallel_queue + Q_MUTEX]
    call    parallel_mutex_unlock

    lea     rdi, [rel parallel_queue + Q_NOT_EMPTY]
    mov     esi, FUTEX_WAIT | FUTEX_PRIVATE_FLAG
    mov     edx, ebx
    xor     r10d, r10d
    xor     r8d, r8d
    xor     r9d, r9d
    mov     eax, SYS_futex
    syscall
    jmp     .pop_retry

.pop_item:
    mov     rax, [rel parallel_queue + Q_HEAD]
    lea     rdx, [rax + rax * 2]
    shl     rdx, 3
    lea     r11, [rel parallel_queue + Q_ENTRIES]
    add     rdx, r11

    mov     r13, [rdx]
    mov     r14, [rdx + 8]
    mov     r15, [rdx + 16]

    mov     [r12], r13
    mov     [r12 + 8], r14
    mov     [r12 + 16], r15

    mov     qword [rdx], 0

    inc     rax
    and     eax, PAR_QUEUE_CAP - 1
    mov     [rel parallel_queue + Q_HEAD], rax
    dec     qword [rel parallel_queue + Q_COUNT]
    inc     dword [rel parallel_queue + Q_NOT_FULL]

    lea     rdi, [rel parallel_queue + Q_MUTEX]
    call    parallel_mutex_unlock

    lea     rdi, [rel parallel_queue + Q_NOT_FULL]
    mov     esi, FUTEX_WAKE | FUTEX_PRIVATE_FLAG
    mov     edx, 1
    xor     r10d, r10d
    xor     r8d, r8d
    xor     r9d, r9d
    mov     eax, SYS_futex
    syscall

    mov     eax, 1
    jmp     .pop_return

.pop_closed:
    lea     rdi, [rel parallel_queue + Q_MUTEX]
    call    parallel_mutex_unlock
    xor     eax, eax

.pop_return:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret


global parallel_queue_close:function hidden
parallel_queue_close:
    sub     rsp, 8
    lea     rdi, [rel parallel_queue + Q_MUTEX]
    call    parallel_mutex_lock

    mov     qword [rel parallel_queue + Q_CLOSED], 1
    inc     dword [rel parallel_queue + Q_NOT_EMPTY]
    inc     dword [rel parallel_queue + Q_NOT_FULL]

    lea     rdi, [rel parallel_queue + Q_MUTEX]
    call    parallel_mutex_unlock

    lea     rdi, [rel parallel_queue + Q_NOT_EMPTY]
    mov     esi, FUTEX_WAKE | FUTEX_PRIVATE_FLAG
    mov     edx, 0x7fffffff
    xor     r10d, r10d
    xor     r8d, r8d
    xor     r9d, r9d
    mov     eax, SYS_futex
    syscall

    lea     rdi, [rel parallel_queue + Q_NOT_FULL]
    mov     esi, FUTEX_WAKE | FUTEX_PRIVATE_FLAG
    mov     edx, 0x7fffffff
    xor     r10d, r10d
    xor     r8d, r8d
    xor     r9d, r9d
    mov     eax, SYS_futex
    syscall
    add     rsp, 8
    ret


; ------------------------------------------------------------
; parallel_results_init(void)
;
; Call only when no result publishers or consumers are active.
; ------------------------------------------------------------

global parallel_results_init:function hidden
parallel_results_init:
    lea     rdi, [rel parallel_results]
    xor     eax, eax
    mov     ecx, (PAR_RESULT_CAP * PAR_RESULT_STRIDE) / 8
    rep stosq
    ret


; ------------------------------------------------------------
; parallel_result_publish(sequence, record)
;
; rdi = sequence number
; rsi = pointer to 64 byte result payload
;
; Waits until the corresponding ring slot is empty, copies the
; payload, then publishes R_READY=1 and wakes its consumer.
; Returns 0.
; ------------------------------------------------------------

global parallel_result_publish:function hidden
parallel_result_publish:
    push    rbx
    push    r12
    push    r13
    push    r14
    sub     rsp, 8

    mov     r12, rdi
    mov     r13, rsi

    mov     rax, r12
    and     eax, PAR_RESULT_CAP - 1
    imul    rax, PAR_RESULT_STRIDE
    lea     r14, [rel parallel_results]
    add     r14, rax

.publish_wait:
    mov     eax, [r14 + R_READY]
    test    eax, eax
    jz      .publish_slot

    mov     ebx, eax
    lea     rdi, [r14 + R_READY]
    mov     esi, FUTEX_WAIT | FUTEX_PRIVATE_FLAG
    mov     edx, ebx
    xor     r10d, r10d
    xor     r8d, r8d
    xor     r9d, r9d
    mov     eax, SYS_futex
    syscall
    jmp     .publish_wait

.publish_slot:
    mov     [r14 + R_SEQUENCE], r12

    lea     rdi, [r14 + R_PAYLOAD]
    mov     rsi, r13
    mov     ecx, RP_SIZE / 8
    rep movsq

    ; Publish only after the entire payload is visible.
    mov     eax, 1
    xchg    dword [r14 + R_READY], eax

    lea     rdi, [r14 + R_READY]
    mov     esi, FUTEX_WAKE | FUTEX_PRIVATE_FLAG
    mov     edx, 1
    xor     r10d, r10d
    xor     r8d, r8d
    xor     r9d, r9d
    mov     eax, SYS_futex
    syscall

    xor     eax, eax
    add     rsp, 8
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret


; ------------------------------------------------------------
; parallel_result_take(sequence, record)
;
; rdi = expected sequence number
; rsi = destination for 64 byte result payload
;
; Waits for the corresponding slot, verifies its sequence,
; copies the payload, clears R_READY, and wakes publishers.
; Returns 0, or -22 if the slot contains an unexpected sequence.
; ------------------------------------------------------------

global parallel_result_take:function hidden
parallel_result_take:
    push    rbx
    push    r12
    push    r13
    push    r14
    sub     rsp, 8

    mov     r12, rdi
    mov     r13, rsi

    mov     rax, r12
    and     eax, PAR_RESULT_CAP - 1
    imul    rax, PAR_RESULT_STRIDE
    lea     r14, [rel parallel_results]
    add     r14, rax

.take_wait:
    mov     eax, [r14 + R_READY]
    cmp     eax, 1
    je      .take_ready

    mov     ebx, eax
    lea     rdi, [r14 + R_READY]
    mov     esi, FUTEX_WAIT | FUTEX_PRIVATE_FLAG
    mov     edx, ebx
    xor     r10d, r10d
    xor     r8d, r8d
    xor     r9d, r9d
    mov     eax, SYS_futex
    syscall
    jmp     .take_wait

.take_ready:
    cmp     [r14 + R_SEQUENCE], r12
    jne     .take_mismatch

    lea     rsi, [r14 + R_PAYLOAD]
    mov     rdi, r13
    mov     ecx, RP_SIZE / 8
    rep movsq

    ; Release the slot only after copying the complete payload.
    xor     eax, eax
    xchg    dword [r14 + R_READY], eax

    lea     rdi, [r14 + R_READY]
    mov     esi, FUTEX_WAKE | FUTEX_PRIVATE_FLAG
    mov     edx, 1
    xor     r10d, r10d
    xor     r8d, r8d
    xor     r9d, r9d
    mov     eax, SYS_futex
    syscall

    xor     eax, eax
    jmp     .take_return

.take_mismatch:
    mov     eax, -22

.take_return:
    add     rsp, 8
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret


section .note.GNU-stack noalloc noexec nowrite progbits
