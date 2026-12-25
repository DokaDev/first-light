// SPDX-License-Identifier: GPL-2.0-or-later
// First instructions of the probe. Everything the loader promised about the CPU is saved
// here before the probe changes anything.

.intel_syntax noprefix

// Offsets in cpu.EntryState, which checks them at compile time.
.set state_rsp, 0
.set state_rdi, 8
.set state_rflags, 16
.set state_cr0, 24
.set state_cr3, 32
.set state_cr4, 40
.set state_efer, 48
.set state_cs, 56
.set state_ss, 58
.set state_ds, 60
.set state_es, 62
.set state_dirty_bss, 64

.section .text.entry, "ax", @progbits
.global _start
_start:
    mov [rip + entry_state + state_rsp], rsp
    mov [rip + entry_state + state_rdi], rdi
    // MOV and LEA leave the flags alone. The loader's stack is not written to, so that the
    // check sees it as it was.
    lea rsp, [rip + early_stack_top]
    pushfq
    pop qword ptr [rip + entry_state + state_rflags]
    cli
    cld

    mov word ptr [rip + entry_state + state_cs], cs
    mov word ptr [rip + entry_state + state_ss], ss
    mov word ptr [rip + entry_state + state_ds], ds
    mov word ptr [rip + entry_state + state_es], es
    mov rax, cr0
    mov [rip + entry_state + state_cr0], rax
    mov rax, cr3
    mov [rip + entry_state + state_cr3], rax
    mov rax, cr4
    mov [rip + entry_state + state_cr4], rax
    mov ecx, 0xc0000080
    rdmsr
    shl rdx, 32
    or rax, rdx
    mov [rip + entry_state + state_efer], rax

    // Uses only .data: .bss must stay untouched until it has been examined.
    call install_exception_handlers

    // Address of the first word of .bss that is not zero, or 0.
    lea rdi, [rip + bss_start]
    lea rcx, [rip + bss_end]
    sub rcx, rdi
    shr rcx, 3
    xor eax, eax                    // also sets ZF, which an empty .bss would leave alone
    repe scasq
    je 1f
    lea rax, [rdi - 8]
1:  mov [rip + entry_state + state_dirty_bss], rax

    lea rsp, [rip + stack_top]
    xor ebp, ebp
    call probe_main
    ud2

// Exceptions. Every stub has the same size, so the address of number n is
// exception_stubs + 16 * n. The CPU pushes an error code for some vectors only.
.macro exception vector, has_error_code=0
    .balign 16
    .if \has_error_code == 0
    push 0
    .endif
    push \vector
    jmp exception_common
.endm

.balign 16
.global exception_stubs
exception_stubs:
    exception 0
    exception 1
    exception 2
    exception 3
    exception 4
    exception 5
    exception 6
    exception 7
    exception 8, 1
    exception 9
    exception 10, 1
    exception 11, 1
    exception 12, 1
    exception 13, 1
    exception 14, 1
    exception 15
    exception 16
    exception 17, 1
    exception 18
    exception 19
    exception 20
    exception 21, 1
    exception 22
    exception 23
    exception 24
    exception 25
    exception 26
    exception 27
    exception 28
    exception 29, 1
    exception 30, 1
    exception 31
    .balign 16

exception_common:
    mov rdi, [rsp]                  // vector
    mov rsi, [rsp + 8]              // error code
    mov rdx, [rsp + 16]             // rip
    mov rcx, cr2
    cld
    and rsp, -16
    call exception_panic
    ud2

// In .data on purpose, although all of it is zero: used before .bss has been examined.
.section .data
.balign 16
.global exception_gates
exception_gates:
    .fill 32 * 2, 8, 0
.global entry_state
entry_state:
    .fill 9, 8, 0
.balign 16
    .fill 4096, 1, 0
early_stack_top:

.section .bss
.balign 16
    .skip 64 * 1024
stack_top:
