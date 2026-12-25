# Break test

`make breaks`: change one place in a copy of the loader or the probe, build it, boot it, and compare what is reported with what is expected ([tests/break_test.py](../tests/break_test.py)). 68 breaks, commit `fac2df3`, KVM, 256 MiB. With TCG the same checks fail.

Exit status 33: all checks passed. 35: a check failed, or panic. 0: the machine reset itself. Addresses differ from build to build.

| break | what the probe reported | exit status |
|---|---|---|
| nothing broken | all checks pass | 33 |
| read-only data mapped writable | `CHECK kernel_pages FAIL ffffffff80012000 is writable` | 35 |
| code mapped writable | `CHECK kernel_pages FAIL ffffffff80000000 is writable` | 35 |
| data mapped executable | `CHECK kernel_pages FAIL ffffffff80014000 is executable` | 35 |
| direct map executable | `CHECK direct_map FAIL 0 is executable` | 35 |
| everything open to user mode | `CHECK page_tables FAIL e36c000 is open to user mode` | 35 |
| identity mapping open to user mode | `CHECK page_tables FAIL e36c000 is open to user mode` | 35 |
| user bit in the last level only | not detected: it takes the bit on every level, so no page is open | 33 |
| direct map not cached | `CHECK page_tables FAIL pd entry for ffff800000200000 has cache bits 10` | 35 |
| identity mapping not cached | `CHECK page_tables FAIL pt entry for e36c000 has cache bits 10` | 35 |
| reserved bit in the 2 MiB entry for 64 MiB | `CHECK page_tables FAIL pd entry for ffff800004000000 has reserved bits 2000`<br>`CHECK direct_map FAIL 4000000 is not mapped` | 35 |
| address bit 51 in the 4 KiB entry for page 1 | `CHECK page_tables FAIL pt entry for ffff800000001000 has reserved bits 8000000000000`<br>`CHECK direct_map FAIL 1000 is not mapped` | 35 |
| direct map leads to a table where there is no memory | `CHECK page_tables FAIL pdpt entry for ffff800040000000 leads to a table at 8000000000, outside the direct map`<br>`CHECK ownership FAIL page table at 8000000000 is not BootloaderReclaimable` | 35 |
| reserved memory in the direct map | `CHECK direct_map FAIL faed000 is mapped, but should not be` | 35 |
| ACPI NVS not in the direct map | `CHECK direct_map FAIL 800000 is not mapped` | 35 |
| framebuffer not in the direct map | `CHECK direct_map FAIL 80000000 is not mapped` | 35 |
| last page of .bss not mapped | `PANIC exception 14 error=0 rip=ffffffff80000085 cr2=ffffffff80025000` | 35 |
| writable and executable page beside the kernel | `CHECK page_tables FAIL ffffffff90000000 is mapped, but belongs to neither the direct map nor the kernel` | 35 |
| switch code not mapped in the new tables | `nothing after LOADER_START` | 0 |
| .bss not cleared | not detected: QEMU hands out RAM that is already zero | 33 |
| .bss not cleared, RAM full of 0xAA | `CHECK bss FAIL not zero at ffffffff80015258` | 35 |
| kernel_phys_base one page off | `CHECK ownership FAIL kernel at e1eb000+26000 is not all Kernel`<br>`CHECK kernel_pages FAIL ffffffff80000000 is at e1ea000, not e1eb000`<br>`CHECK memory_kinds FAIL e1ea000 is Kernel, but UEFI type 2 must be BootloaderReclaimable` | 35 |
| kernel reported as Usable | `CHECK ownership FAIL kernel at e1ea000+26000 is not all Kernel`<br>`CHECK memory_kinds FAIL e1ea000 is Usable, but UEFI type 2 must be Kernel` | 35 |
| ACPI NVS reported as Usable | `CHECK memory_kinds FAIL 800000 is Usable, but UEFI type 10 must be AcpiNvs` | 35 |
| reserved memory reported as Usable | `CHECK memory_kinds FAIL faed000 is Usable, but UEFI type 0 must be Reserved` | 35 |
| last region left out | `CHECK memory_kinds FAIL ff70000 is not listed, but UEFI type 10 must be AcpiNvs` | 35 |
| last reserved region left out | not detected: the format allows it: what is not listed is Reserved | 33 |
| last region one page too long | `CHECK memory_kinds FAIL 10000000 is AcpiNvs, but not in the UEFI map` | 35 |
| memory map not sorted | `CHECK memory_map FAIL entry 1 at ffc00000 starts before 10000000000` | 35 |
| memory map 4 bytes off | `CHECK memory_map FAIL address e375004 is not 8-byte aligned` | 35 |
| firmware reports overlapping entries | not detected: the loader gives the page the stricter kind, as it should | 33 |
| overlap resolved to the weaker kind | `CHECK memory_kinds FAIL 7ff000 is Usable, but UEFI type 10 must be AcpiNvs` | 35 |
| page tables in memory reported as Usable | `CHECK ownership FAIL page table at df74000 is not BootloaderReclaimable` | 35 |
| UEFI map read at sizeof instead of DescriptorSize | `LOADER_ERROR preparing the handoff: MemoryMapNotWholeDescriptors` | none, back in the firmware |
| sizeof handed over instead of DescriptorSize | `CHECK efi_tables FAIL map size 6096 is not a multiple of 40`<br>`CHECK memory_kinds FAIL UEFI map of 6096 bytes cannot have entries of 40` | 35 |
| wrong magic | `PANIC boot info at ffff80000ea01000: magic is eea6e7b41e726fd5` | 35 |
| BootInfo 4 bytes off | `CHECK boot_info FAIL address ffff80000ea01804 is not 8-byte aligned` | 35 |
| reserved field not 0 | `CHECK boot_info FAIL reserved1 is 1` | 35 |
| pitch in pixels instead of bytes | `CHECK framebuffer FAIL pitch 1280 is too small for width 1280` | 35 |
| framebuffer without its flag | `CHECK direct_map FAIL 80000000 is mapped, but should not be`<br>`CHECK framebuffer FAIL fb_addr is 80000000 without a framebuffer` | 35 |
| framebuffer address in usable memory | `CHECK direct_map FAIL 80000000 is mapped, but should not be`<br>`CHECK framebuffer FAIL overlaps Usable memory at 900000` | 35 |
| framebuffer address inside the kernel | `CHECK direct_map FAIL 80000000 is mapped, but should not be`<br>`CHECK framebuffer FAIL overlaps Kernel memory at e1ea000` | 35 |
| framebuffer beyond the end of the address space | `CHECK direct_map FAIL 80000000 is mapped, but should not be`<br>`CHECK framebuffer FAIL fffffffffffff000+2000 is not physical memory` | 35 |
| RSDP address 16 bytes off | `CHECK acpi FAIL rsdp_addr is fb7e024, but UEFI has the ACPI 2.0 table at fb7e014` | 35 |
| RSDP address is virtual | `CHECK acpi FAIL rsdp_addr is ffff80000fb7e014, but UEFI has the ACPI 2.0 table at fb7e014` | 35 |
| ACPI 1.0 table although there is a newer one | `CHECK acpi FAIL rsdp_addr is fb7e000, but UEFI has the ACPI 2.0 table at fb7e014` | 35 |
| no RSDP | `CHECK acpi FAIL no RSDP` | 35 |
| stack pointer 8 bytes off | `CHECK stack FAIL rsp=ffff80000e36b000, rsp%16 is 0` | 35 |
| return address not 0 | `CHECK stack FAIL return address is ffffffff80000000` | 35 |
| stack on top of the page tables | `CHECK ownership FAIL page table at df87000+1000 overlaps the stack at df7aff8+10008` | 35 |
| stack of 32 KiB | `CHECK stack FAIL 64 KiB below rsp=ffff80000e36aff8 are not all BootloaderReclaimable` | 35 |
| interrupts not turned off | not detected: OVMF already leaves them off | 33 |
| interrupts turned on | `CHECK flags FAIL IF is 1, rflags=246` | 35 |
| direction flag set | `CHECK flags FAIL DF is 1, rflags=446` | 35 |
| segment registers of the firmware kept | `CHECK segments FAIL cs is 38` | 35 |
| CR0.WP not set | not detected: OVMF has already set it | 33 |
| CR0.WP cleared | `CHECK control FAIL CR0.WP is 0` | 35 |
| CR4 of the firmware kept | `CHECK control FAIL CR4 is 668, but only PAE and MCE may be set` | 35 |
| EFER.NXE not set | not detected: OVMF has already set it | 33 |
| EFER.NXE cleared | `nothing after LOADER_START` | 0 |
| kernel entered with the UEFI calling convention | `nothing after LOADER_START` | none, the machine hangs |
| three times a stale key for ExitBootServices | not detected: the loader reads the map again and retries, as it should | 33 |
| always a stale key for ExitBootServices | `nothing after LOADER_START` | none, the machine hangs |
| 5-level paging reported by the CPU | `LOADER_ERROR checking the CPU: FiveLevelPagingActive` | none, back in the firmware |
| loader reads out of bounds before leaving | `LOADER_ERROR leaving the firmware: panic: index out of bounds: index 8195, len 8192` | none, back in the firmware |
| loader reads out of bounds after leaving | `nothing after LOADER_START` | none, the machine hangs |
| probe runs an undefined instruction | `PANIC exception 6 error=0 rip=ffffffff80001994 cr2=0` | 35 |
| probe loads a bad segment | `PANIC exception 13 error=50 rip=ffffffff80001998 cr2=0` | 35 |
| probe reads out of bounds | `PANIC index out of bounds: index 792, len 792 at=ffffffff80001588` | 35 |

## Not detected

| Break | Why that is right, or what hides it |
|---|---|
| user bit in the last level only | Harmless. User access takes the bit on every level |
| last reserved region left out | Allowed. What is not listed is Reserved |
| firmware reports overlapping entries | The loader handles it |
| three times a stale key for ExitBootServices | The loader handles it |
| .bss not cleared | Hidden by QEMU, which hands out zeroed RAM. Detected when the RAM is filled with 0xAA first |
| interrupts not turned off | Hidden by OVMF, which leaves them off |
| CR0.WP not set, EFER.NXE not set | Hidden by OVMF, which sets both. Clearing them on purpose is detected (`CR0.WP`) or resets the machine (`EFER.NXE`) |

The last two rows are steps of the loader that no test here can prove necessary. They need other firmware.
