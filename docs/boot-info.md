# Boot info format v0.1

Target: x86_64, UEFI. This document is the whole contract between the loader and the kernel; neither needs to know the other's code. The kernel may be written in any language.
Reasons for the design: [boot-protocols.md](boot-protocols.md).

## 1. General rules

- Little-endian, fixed-size integers only. No bool, enum, pointer types, `usize` or C `long`.
- Every address is a physical address unless stated otherwise. The kernel adds `hhdm_offset` to access it.
- The loader fills `reserved` fields with 0 and the kernel ignores them.
- The kernel checks `magic`, then `major`, then `total_size`. If one is wrong, the fields after it mean nothing. If `magic` or `major` differs, the kernel stops booting. When `minor` goes up, fields are only added at the end.
- The kernel does not read fields beyond `total_size`. If `total_size` is less than 168, it stops booting.
- The kernel ignores `flags` bits it does not know.

## 2. BootInfo (168 bytes, 8-byte aligned)

| Offset | Size | Name | Meaning |
|---:|---:|---|---|
| 0 | 8 | `magic` | `0xeea6e7b41e726fd4` |
| 8 | 2 | `major` | 0 |
| 10 | 2 | `minor` | 1 |
| 12 | 4 | `total_size` | Size of this structure in bytes |
| 16 | 8 | `flags` | Bit 0: framebuffer present. All other bits are 0 |
| 24 | 8 | `hhdm_offset` | Virtual address where the direct map of physical memory starts. 1 GiB aligned |
| 32 | 8 | `memmap_addr` | Array of MemoryRegion |
| 40 | 8 | `memmap_count` | Number of entries |
| 48 | 8 | `memmap_stride` | Distance between entries in bytes. At least 24, a multiple of 8 |
| 56 | 8 | `fb_addr` | Framebuffer. 0 if there is none |
| 64 | 8 | `fb_size` | Size in bytes |
| 72 | 4 | `fb_width` | Width in pixels |
| 76 | 4 | `fb_height` | Height in pixels |
| 80 | 4 | `fb_pitch` | Bytes per line. May differ from width × pixel size |
| 84 | 2 | `fb_bpp` | Bits per pixel |
| 86 | 2 | `reserved0` | 0 |
| 88 | 4 | `fb_red_mask` | Mask of the red bits |
| 92 | 4 | `fb_green_mask` | Mask of the green bits |
| 96 | 4 | `fb_blue_mask` | Mask of the blue bits |
| 100 | 4 | `reserved1` | 0 |
| 104 | 8 | `rsdp_addr` | ACPI RSDP. 0 if there is none. The ACPI 2.0 GUID is looked up first |
| 112 | 8 | `kernel_phys_base` | Physical address the kernel is loaded at |
| 120 | 8 | `kernel_virt_base` | Virtual address of the kernel |
| 128 | 8 | `kernel_size` | Size of the loaded kernel in bytes. A multiple of 4 KiB |
| 136 | 8 | `efi_system_table` | UEFI system table |
| 144 | 8 | `efi_memmap_addr` | Raw UEFI memory map |
| 152 | 8 | `efi_memmap_size` | Size of the raw map in bytes |
| 160 | 4 | `efi_desc_size` | Distance between entries of the raw map |
| 164 | 4 | `efi_desc_version` | Entry version of the raw map |

Without a framebuffer, bit 0 of `flags` and all `fb_` fields are 0. The kernel continues with serial output only.

## 3. MemoryRegion (24 bytes, 8-byte aligned)

| Offset | Size | Name | Meaning |
|---:|---:|---|---|
| 0 | 8 | `base` | Physical start address |
| 8 | 8 | `length` | Size in bytes |
| 16 | 4 | `kind` | See the table below |
| 20 | 4 | `reserved` | 0 |

| `kind` | Name | What the kernel may do |
|---:|---|---|
| 0 | Reserved | Do not use. Unknown values are treated as this kind too |
| 1 | Usable | Use immediately |
| 2 | BootloaderReclaimable | Use after switching to its own stack, GDT and page tables and reading all of BootInfo and both memory maps |
| 3 | Kernel | The kernel itself is here |
| 4 | AcpiReclaimable | Use after ACPI is enabled and nothing in the tables is needed any more |
| 5 | AcpiNvs | Preserve |
| 6 | EfiRuntime | Preserve |
| 7 | Unusable | Do not use |

- Entries are sorted by `base` and do not overlap. No entry has length 0. All entries are 4 KiB aligned.
- Adjacent entries of the same kind may or may not be merged, so free memory in one piece can go on in the next entry. Addresses missing from the map count as Reserved.
- The map can end far above the memory. In QEMU a machine with 256 MiB has a Reserved entry that ends at 1 TiB. Tables for the memory are sized by the entries the kernel may use, not by the end of the map.
- Where entries of the UEFI map overlap, each page gets the most restrictive kind any of them gives it. From weakest to strongest: Usable, AcpiReclaimable, AcpiNvs, EfiRuntime, Unusable, Reserved. If LoaderCode/Data overlaps an entry of any type other than these two, the loader refuses to boot.
- A UEFI entry that ends at or beyond 2^64 is left out.
- UEFI ConventionalMemory and BootServicesCode/Data are Usable. The loader stops using the firmware's stack, GDT and page tables before it enters the kernel. Tables reached through `efi_system_table` (SMBIOS, for example) may lie in BootServicesData, so in Usable: copy them before allocating memory.
- In LoaderCode/Data, only the part that holds the kernel is Kernel; the rest is BootloaderReclaimable.
- BootInfo, the memory map, the raw UEFI map, the initial stack, the page tables and the GDT are placed in BootloaderReclaimable.
- PersistentMemory, memory that has not been accepted (UnacceptedMemory), MMIO and unknown UEFI types are Reserved.
- Physical address 0 may be inside Usable. It is safer for the kernel not to allocate this page.
- Starting other CPUs needs a page below 1 MiB. Nothing is set aside for it: the kernel takes one from Usable before its allocator does, if there is one.

## 4. Kernel file

- `\boot\kernel.elf` on the same ESP as the loader.
- ELF64, little-endian, x86_64, `ET_EXEC`, static. `p_paddr` and all segments other than `PT_LOAD` (dynamic linking, TLS) are ignored. Only `PT_LOAD` is loaded, and one with memory size 0 is skipped; where the memory size is larger than the file size, the rest is filled with 0.
- The link address is `0xffffffff80000000` or higher and fixed, without relocations. Some compilers make a static PIE by default for a target without an operating system; they need the static relocation model and a linker script.
- The virtual addresses of `PT_LOAD` are 4 KiB aligned, and different segments do not share a page.
- The whole kernel is placed in contiguous physical memory. Virtual address `v` is at physical address `v - kernel_virt_base + kernel_phys_base`.
- Segment permissions (read, write, execute) are applied to the pages as they are. A segment that asks for both write and execute is rejected, and so is one without read.
- The entry point is inside an executable `PT_LOAD`.
- `kernel_virt_base` is the lowest and `kernel_virt_base + kernel_size` the highest address of all `PT_LOAD`, rounded to pages. Gaps between segments are part of `kernel_size`, but not mapped.
- File offset and virtual address of a `PT_LOAD` are equal modulo `p_align`. A `p_align` of 0 or 1 asks for nothing. The physical address is only aligned to 4 KiB, whatever `p_align` says.
- Built without SSE, x87 and red zone (`-mno-sse -mno-red-zone` or the same in other compilers) until the kernel has set up FPU state and interrupt stacks itself.
- Limits: 16 `PT_LOAD` segments, 256 MiB for the file, 256 MiB for the loaded image. The last page of the address space is not used. Section headers are not needed, but if the header names them they must lie inside the file.

## 5. State at kernel entry

| Item | State |
|---|---|
| Entry | ELF entry point, System V calling convention, does not return |
| `RDI` | Virtual address of BootInfo (with `hhdm_offset` added) |
| Stack | At least 64 KiB below `RSP`, virtual address inside the direct map. `RSP` modulo 16 is 8, and the value at that location is 0. There is no guard page below it |
| Interrupts | Off (`IF` = 0). There is no usable IDT: until the kernel loads its own, any exception or NMI resets the machine |
| `DF` | 0 |
| GDT | Built by the loader. `CS` = 0x08 (64-bit code), `SS`/`DS`/`ES` = 0x10 (data), `FS`/`GS` = 0. The bases of `FS` and `GS`, `TR` and `LDTR` are unspecified |
| CR4 | `PAE` is 1, `MCE` as the firmware left it, all other bits 0. Other bits of CR0 than those named here are unspecified |
| Not supported | CPUs without NX, firmware running with 5-level paging, memory to be mapped above 127.5 TiB. The loader refuses them before ExitBootServices |
| Paging | 4 levels. The kernel, the direct map and the framebuffer are mapped. `CR0.WP` and `EFER.NXE` are on |
| Direct map | Usable, BootloaderReclaimable, Kernel, AcpiReclaimable, AcpiNvs and EfiRuntime regions and the framebuffer are at `hhdm_offset + physical address`. Read/write, no execute |
| Upper half | From `ffff800000000000` upwards only the direct map and the kernel image are mapped |
| Reserved bits | 0 in every page table entry. This includes bit 8 of a PML4 entry, which AMD reserves and Intel ignores |
| Access | Every mapping is supervisor-only (the U/S bit is 0) |
| Caching | The PWT, PCD and PAT bits of every mapping are 0, which selects PAT entry 0. The loader does not touch the PAT and the MTRRs; it relies on entry 0 being write-back (the reset value) and on the MTRRs making the framebuffer uncached. A kernel that maps the framebuffer as write-combining also has to change or remove its alias in the direct map |
| Identity mapping of low addresses | May still be present, but the kernel does not rely on it |
| SSE/x87 | The kernel does not rely on it |
| Devices | Unspecified. Serial ports, interrupt controllers and timers are as the firmware left them |
| Other CPUs | Not started. The kernel finds them through the ACPI MADT and wakes them |
| UEFI | ExitBootServices is done. SetVirtualAddressMap is not called |

Physical addresses outside the direct map (MMIO such as the LAPIC) are mapped by the kernel itself. The RSDP may also be in a Reserved region, so the kernel checks the kind of that address before reading it.
The direct map contains the kernel too, read/write: read-only kernel pages are writable through that alias.

## 6. Order the loader must follow

1. Read and load the kernel, find the framebuffer and the RSDP, allocate everything the later steps need, page tables with room to spare included.
2. Call `GetMemoryMap` with a buffer that has room to spare. Step through the entries by `DescriptorSize`, not by `sizeof`.
3. Call `ExitBootServices`. If the key does not match, start again from `GetMemoryMap`. After the first call, call nothing but the memory allocation services. Do not print to the screen either.
4. Convert the final map to the MemoryRegion array, build the page tables from it, turn interrupts off, switch page tables and stack, and enter the kernel.

On a failure before the first call to ExitBootServices, the loader writes the reason to the console and returns to the firmware with an error status. On a failure after the first call, the loader halts.

## 7. How it is checked

- Code that uses the structures checks every size and offset in the tables above at compile time.
- A test reads the binaries in `vectors/` and checks that each field has the value given in `expected.json`. This catches fields whose size is right but whose meaning has changed. A kernel in another language can be checked against the same files.
- The state after a real boot is checked from the inside by `probe/`. The checks are listed in [test-signals.md](test-signals.md).

## 8. Not covered by v0.1

5-level paging, a kernel command line, an initial ramdisk, calling UEFI runtime services (EfiRuntime regions are mapped no-execute and only in the direct map; MMIO ones are not mapped). To be added with a higher `minor` when needed.
