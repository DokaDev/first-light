# From power-on to the first screen

x86_64 PC with UEFI.

Markers: **[docs]** confirmed in official documentation, **[convention]** not guaranteed by the documentation but widely relied on, **[judgement]** our own interpretation.
Results of our own tests: [README](../README.md).

## Overview

| Stage | In control | What happens |
|---|---|---|
| 1. Firmware | UEFI | Turns on memory and devices, finds the loader on the disk |
| 2. Loader, first half | UEFI | Reads the kernel file, collects screen and ACPI information, reserves memory |
| 3. `ExitBootServices` | UEFI → us | The firmware gives up control of the machine |
| 4. Loader, second half | us | Switches to its own page tables, GDT and stack, jumps to the kernel |
| 5. Kernel | us | Draws on the screen using the information it was handed |

## 1. The firmware finds our file

The firmware looks for the EFI system partition (ESP) in the GPT of the disk and reads the FAT file system in it.
Without a boot entry that works, it falls back to a file with a fixed name, as on removable disks. On x86_64 that is `\EFI\BOOT\BOOTx64.EFI`. **[docs]** ([UEFI 2.11, 3.5.1.1](https://uefi.org/specs/UEFI/2.11/03_Boot_Manager.html))

The file is PE32+, the format of Windows executables. The loader therefore also uses the Windows calling convention (Microsoft x64); see section 5.

## 2. State when the loader starts

Guaranteed by the firmware. **[docs]** ([UEFI 2.11, 2.3.4](https://uefi.org/specs/UEFI/2.11/02_Overview.html))

- Only one CPU runs, already in 64-bit mode. The old transition from 16-bit to 64-bit mode is not needed.
- Paging is on. For addresses in the memory map, virtual and physical address are the same.
- Interrupts are on, but only the firmware's timer uses them.
- The stack is at least 128 KiB and 16-byte aligned. It may be non-executable.
- `RCX` holds the image handle, `RDX` the system table.

From here on, firmware functions (boot services) can be called like ordinary functions.

**Read the kernel file.** Open the device the loader came from and read `\boot\kernel.elf`. The file may be corrupt, so no offset or size is trusted before it has been checked.

**Collect screen information.** GOP (Graphics Output Protocol) reports the address and layout of the framebuffer. **[docs]** ([UEFI 2.11, 12.9](https://uefi.org/specs/UEFI/2.11/12_Protocols_Console_Support.html))
- The length of a line is `PixelsPerScanLine`, not the width in pixels. Treating them as equal skews the picture.
- Three colour layouts: RGB, BGR, arbitrary bit masks. The fourth value, `PixelBltOnly`, means that there is no framebuffer.

**Find the ACPI tables.** Look for the ACPI 2.0 GUID in the configuration table first, then for 1.0. Needed later to find the other CPUs and the interrupt controllers. **[docs]** ([UEFI 2.11, 4.6](https://uefi.org/specs/UEFI/2.11/04_EFI_System_Table.html))

**Reserve memory.** Getting new memory is difficult in the next stage, so all buffers are allocated here.

## 3. Leaving the firmware: ExitBootServices

The loader gets the memory map and passes the key of that map (`MapKey`) to `ExitBootServices`.
If the map has changed even once in between, the key does not match and the call is refused.

Rules: **[docs]** ([UEFI 2.11, 7.4.6](https://uefi.org/specs/UEFI/2.11/07_Services_Boot_Services.html))
- With a wrong key the call returns `EFI_INVALID_PARAMETER`; the map must be fetched again and the call repeated.
- The firmware may already shut down some functions during the first call. After the first call, nothing but the memory allocation services may be called.

Traps:
- **Do not print to the screen while retrying.** Screen output is a boot service too. A message such as "failed, trying again" breaks the rule.
- **Allocating the buffer for the map changes the map.** The buffer must be allocated in advance, with room to spare.
- **The size of a map entry may differ from the size of the structure.** Step through the entries by the `DescriptorSize` the firmware reports. ([7.2.3](https://uefi.org/specs/UEFI/2.11/07_Services_Boot_Services.html))

After success, screen output, file access and memory allocation are all gone. In return, the memory used by boot services becomes available.
It may contain **the stack and the page tables in use right now**. It is really free only after those have been replaced with our own. **[judgement]**

### Does the framebuffer stay usable?

`ExitBootServices` ends GOP as well. By convention, writing directly to the framebuffer address still changes the screen. **[convention]**
We searched the GOP chapter of the UEFI specification and found no sentence that guarantees this. The test in this repository therefore checks by screen capture that the screen really changed, not that something was written.

## 4. Switching to our own structures

**Page tables.** The kernel is mapped at a high address (`0xffffffff80000000`), and all physical memory is mapped once more at another high address.
The second mapping is called the direct map (HHDM). The kernel reaches physical memory by adding a fixed value to the physical address.

**The moment of the switch.** The **instruction after** the one that replaces the page tables (`mov cr3`) must be visible in the new tables too.
The low addresses that hold the loader code are therefore mapped as well for a while. The kernel must not rely on this.

**Permissions.** Code gets read and execute, data gets read and write, nothing more. Two bits must be on first for this to have an effect. **[judgement]**
- `EFER.NXE`: while it is off, the no-execute bit is a reserved bit, and setting it causes a fault.
- `CR0.WP`: while it is off, the kernel can write to read-only pages too.

**GDT and stack.** If they still point to the firmware's, everything breaks as soon as the kernel reuses that memory. Both are replaced with ones made by the loader.

## 5. Jumping to the kernel

The loader and the kernel are separate programs with different calling conventions.

| | Loader (UEFI) | Kernel (ELF) |
|---|---|---|
| Calling convention | Microsoft x64 | System V |
| First argument | `RCX` | `RDI` |

If the call is made "like a C function" without naming the convention, the loader puts the argument in `RCX` and the kernel reads `RDI`. The kernel then takes a wrong address for the boot info.
The loader therefore names the convention explicitly at the jump. Exact state: [boot-info.md](boot-info.md).

The first screen appears when the kernel writes pixels to the framebuffer.

## Sources

uefi.org blocks automated access, so the statements above were checked against copies of the same pages at web.archive.org (2026-12-25). The links are the original addresses.
The UEFI specification is paraphrased, not quoted.
