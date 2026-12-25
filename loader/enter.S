// SPDX-License-Identifier: GPL-2.0-or-later
// The last instructions of the loader: from the firmware's world into the state that
// docs/boot-info.md section 5 promises to the kernel.

.intel_syntax noprefix
.text

// enter_kernel(rdi = cr3, rsi = stack_top, rdx = gdt_pointer, rcx = entry, r8 = boot_info)
.global enter_kernel
enter_kernel:
    cli
    cld
    mov r9, rdx                     // rdmsr and wrmsr use rax, rcx and rdx
    mov r10, rcx

    // NXE first: with it off, bit 63 of a page table entry is reserved and faults.
    mov ecx, 0xc0000080
    rdmsr
    or eax, 1 << 11
    wrmsr

    // Whatever else the firmware used must not follow us: CET would fault at the retfq
    // below, and global pages survive a CR3 load until PGE goes off. No SSE from here on.
    mov rax, cr4
    and eax, 1 << 6                 // MCE as it was
    or eax, 1 << 5                  // PAE, which long mode needs
    mov cr4, rax

    // The old stack does not exist in the new address space. No memory access in between.
    mov cr3, rdi
    mov rsp, rsi

    mov rax, cr0
    or rax, 1 << 16                 // WP: read-only pages also bind the kernel
    mov cr0, rax

    lgdt [r9]
    push 0x08                       // CS can only be loaded by a far transfer
    lea rax, [rip + reload_segments]
    push rax
    retfq
reload_segments:
    mov eax, 0x10
    mov ss, eax
    mov ds, eax
    mov es, eax
    xor eax, eax
    mov fs, eax
    mov gs, eax

    // As after a call: the slot of the return address is at rsp, and rsp % 16 is 8. The
    // address is 0, which ends every stack trace.
    push rax
    mov rdi, r8
    xor ebx, ebx
    xor ecx, ecx
    xor edx, edx
    xor esi, esi
    xor ebp, ebp
    xor r8d, r8d
    xor r9d, r9d
    xor r11d, r11d
    xor r12d, r12d
    xor r13d, r13d
    xor r14d, r14d
    xor r15d, r15d
    jmp r10
.global enter_kernel_end
enter_kernel_end:
