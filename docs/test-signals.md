# Boot test signals v1

Contract between the loader (`loader/`), the small kernel that checks the state it is handed (`probe/`) and the automated test (`tests/`).

## Serial

COM1 (0x3F8), 115200 8N1. A line ends with `\n`. The test ignores whitespace and `\r` at both ends of a line.
The firmware writes to the same port, so the test looks only at the part that starts with one of the words below. Everything is ASCII.

| Order | Line | From | Meaning |
|---|---|---|---|
| 1 | `LOADER_START v1` | loader | Our code runs for the first time. Written to the UEFI console |
| 2 | `KERNEL_START v1 nonce=<16 lowercase hex digits>` | probe | The kernel has been entered. The nonce is the value of this build |
| 3 | `MEMMAP entries=<decimal> usable_kib=<decimal>` | probe | The memory map has been read |
| 4 | `CHECK <name> ok` or `CHECK <name> FAIL <description>` | probe | One line for each check below, in the order of the table |
| 5 | `TEXT <x> <y> <scale> <RRGGBB> <text>` | probe | Text drawn on the screen. One per line. The text runs to the end of the line |
| 6 | `SCREEN_READY w=<decimal> h=<decimal> background=<RRGGBB>` | probe | Drawing is done. If the probe cannot draw: no line 5, and `SCREEN_NONE` instead (see [Screen](#screen)) |

- The nonce is set with the build option `-Dnonce=`. The default is `0000000000000000`. It prevents a pass when a kernel from an earlier build was booted.
- After line 6 the probe waits for serial input. It ends when it receives `Q` (0x51). Other bytes are ignored.
- If the loader fails before the first call to ExitBootServices, it writes `LOADER_ERROR <description>` to the UEFI console and returns with an error status.
- If the probe cannot go on, it writes `PANIC <description>` and ends with failure.

## Checks

The probe checks the promises of [boot-info.md](boot-info.md) in the state it was handed, before changing anything. It is stricter than a kernel has to be: it expects a loader of exactly this version, and an RSDP.

| Name | What is checked |
|---|---|
| `boot_info` | `magic`, `major`, `minor`, `total_size`; undefined `flags` bits and `reserved` are 0; BootInfo is 8-byte aligned |
| `segments` | `CS` = 0x08, `SS`/`DS`/`ES` = 0x10 |
| `flags` | `IF` and `DF` in `RFLAGS` are 0 |
| `stack` | At entry `RSP` modulo 16 is 8, the value at that location is 0, and the 64 KiB below are inside BootloaderReclaimable |
| `control` | `CR0.WP`, `CR0.PG`, `CR4.PAE`, `EFER.LME`, `EFER.NXE` are 1; no bit of `CR4` other than `PAE` and `MCE` is 1 |
| `page_tables` | Every present entry of all four levels, low addresses included: no reserved bit, no PWT, PCD or PAT bit (`CR3` included), no page open to user mode, no table outside the direct map. In the upper half nothing is mapped except the direct map and the kernel image |
| `memory_map` | The array is 8-byte aligned. Its entries are sorted, no overlaps, 4 KiB aligned, no length 0, known `kind`, `reserved` is 0 |
| `ownership` | The kernel is inside Kernel; the Kernel regions add up to `kernel_size`; BootInfo, the memory map, the raw UEFI map, the GDT and all page tables are inside BootloaderReclaimable. None of them overlaps another or the 64 KiB of stack |
| `bss` | The part that was not in the file is filled with 0 |
| `kernel_pages` | Every page of the kernel has exactly the permissions of its segment and the right physical address |
| `direct_map` | All regions of the promised kinds and the framebuffer are mapped at `hhdm_offset + physical address`, read/write, no execute. Other regions are not in the direct map |
| `framebuffer` | Size, `pitch`, `bpp` and masks are consistent with each other. The whole range has physical addresses that the CPU supports. It does not overlap Usable, BootloaderReclaimable or Kernel. Without a framebuffer all `fb_` fields are 0 |
| `acpi` | `rsdp_addr` is the address of the ACPI 2.0 entry in the configuration table of UEFI, or of the 1.0 entry if there is no 2.0 entry. Signature and checksum of the RSDP, if the direct map covers it. Fails if `rsdp_addr` is 0 |
| `efi_tables` | Signature of the system table; the size of the raw memory map is a multiple of the entry distance, and the entry version is 1 |
| `memory_kinds` | Every page of the raw memory map is classified by the rules of [boot-info.md](boot-info.md) section 3. No memory missing from the raw map is reported as available |

If any check fails, the probe still puts out all remaining lines and the screen, and then ends with failure.

A page table entry with a reserved bit counts as not mapped, so the check of the range it belongs to fails as well. The probe reads the page tables through the direct map. If the tables of the direct map itself are broken, it ends with `PANIC` and not with a failed check. The same goes for a wrong `hhdm_offset`, an unusable `memmap_stride` and a memory map that is not mapped: the probe cannot read on without them.

## Exit

Through `isa-debug-exit` (port 0xF4, 32-bit write). The exit status of QEMU is `(value << 1) | 1`.

| Result | Value written | Exit status |
|---|---:|---:|
| All checks passed, `Q` received | 0x10 | 33 |
| A check failed (after receiving `Q`) or panic (immediately) | 0x11 | 35 |

Any other exit status (including 0) and a timeout are failures. Port and `Q` belong to the test in QEMU. A real PC normally ignores the write; the probe then halts with interrupts off. Without a serial port the screen is still drawn.

## Screen

The probe draws only on a framebuffer with 32 bpp that is mapped writable, whose lines do not overlap, and that does not lie on the kernel or on BootloaderReclaimable memory. Otherwise it reports `SCREEN_NONE`.

The font is Spleen 8x16. At scale `n`, one pixel of the font is drawn as `n`×`n`. Empty pixels of a character cell have the background colour.

| Line | Position | Scale | Colour | Text |
|---|---|---:|---|---|
| Background | Whole screen | - | `102040` | - |
| Title | (48, 48) | 4 | `FFFFFF` | `FIRST LIGHT` |
| Body line `i` (from 0) | (48, 144 + 40`i`) | 2 | `C8D4E8` | See below |

The body has five lines in this order. Names are left-aligned in 10 columns.

```
screen    1280x800, 32 bpp
memory    230 MiB usable
map       19 regions
kernel    ffffffff80000000
checks    15 of 15 passed
```

If a check failed, a sixth line `failed` lists the names of the failed checks, separated by spaces. It is cut at 64 characters or at the edge of the screen, whichever comes first.

A line that does not fit on the screen completely is not drawn and not reported as `TEXT`.

The test draws the `TEXT` lines separately from the font source (BDF) and compares the result with the **whole** captured screen, pixel by pixel. The drawing code is different on each side, so a mistake on one side does not stay hidden.
