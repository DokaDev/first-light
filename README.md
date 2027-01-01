# uefi-elf-loader

Research notes: what happens on an x86_64 PC between UEFI and the first text on the screen.
To try it out, a loader (`loader/`) and a small kernel that only checks what it was handed (`probe/`).

2026-12-26: works in QEMU. Not tried on a real PC.

## Questions

- Who owns the machine at each step, and what can be relied on?
- What has to be handed over so that a kernel in any language can start?
- How to test the handoff itself, not only that text appears?

Not looked at: legacy BIOS, Secure Boot, anything after the first text.

## From reading

- `ExitBootServices` fails if the memory map changed. After the first attempt only memory services may be called, so not even a message can be printed.
- UEFI passes the first argument in `RCX`, System V code (the kernel) expects it in `RDI`.
- Found no statement in the UEFI specification that the framebuffer stays usable after `ExitBootServices`. In QEMU it does, seen in a screen capture.

Details and sources: [boot process](docs/boot-process.md), [other boot protocols](docs/boot-protocols.md), [compiler on UEFI](docs/compiler-on-uefi.md), [real PCs](docs/real-hardware.md).

## From trying

- Missed by the checks at first: with 13 checks, ACPI NVS memory reported as Usable passed. With 14, so did identity mappings open to user mode, a stack on top of the page tables, and a virtual instead of a physical RSDP address. Each was found by breaking the loader on purpose, not by reading the checks. Now covered by `memory_kinds`, `page_tables`, `ownership` and `acpi`.
- OVMF hides missing steps. It already has interrupts off, `CR0.WP` and `EFER.NXE` on, and QEMU gives zeroed RAM. A loader that forgets these steps works here. Filling the RAM with 0xAA uncovers the `.bss` case; the others are still hidden.
- Bit 8 of a PML4 entry faults with KVM on an AMD CPU and does nothing in TCG.
- The panic state was in `.bss`. If `.bss` was the broken part, the panic handler faulted as well and the machine reset without a message. The state is in `.data` now.
- The paging test took its expected values from functions of the loader and missed two mistakes. The values are written out in the test now.
- A second kernel in another language, written from [boot-info.md](docs/boot-info.md) alone, booted at the first try and reads the same memory map ([its source](https://github.com/DokaDev/page-allocators/tree/main/kernel)). Eight things were missing in the document, for example that the map can end far above the memory. They are in it now.
- The memory map depends on the size of the kernel file. The loader's buffer for the file is free again before the stack is allocated, and the stack goes into that hole if it is large enough.
- In 3 to 9 % of boots the probe never saw `Q`, the byte that ends the test. It tests the serial port in loopback mode, and QEMU seems to stop reading its input when a byte arrives during that time. One more read of the data register after the loopback test fixed it (240 of 240 boots).

## Measurements

QEMU 10.0.13, OVMF 2025.02, commit `e765f2f`.

Boots. "Same" means that every pixel is equal to a picture the test draws from the font file.

| Accelerator | RAM | Display | Failed checks (of 15) | Screen |
|---|---|---|---:|---|
| KVM | 256 MiB, 777 MiB, 5 GiB | std | 0 | same |
| KVM | 256 MiB, filled with 0xAA first | std | 0 | same |
| KVM | 256 MiB | none | 0 | nothing drawn, `SCREEN_NONE` |
| TCG | 256 MiB, 5 GiB | std | 0 | same |

Broken on purpose:

| What | Tried | Noticed | Not noticed |
|---|---:|---:|---:|
| Kernel file | 25 | 25 | 0 |
| Loader or probe, one mistake at a time | 68 | 60 | 8 |

Of the 8, 4 are harmless or handled by the loader. The other 4 are hidden by QEMU or OVMF, which already leave the machine in the right state. All cases: [break-test.md](docs/break-test.md).

Time per stage in ms, median of 10 boots (minimum to maximum), 256 MiB:

| Stage | KVM | TCG |
|---|---:|---:|
| Firmware, start of QEMU to `LOADER_START` | 1226 (1136 to 1365) | 1508 (1417 to 1601) |
| Loader, to `KERNEL_START` | 25 (24 to 28) | 31 (27 to 35) |
| Probe: checks and drawing, to `SCREEN_READY` | 51 (48 to 59) | 34 (30 to 47) |
| Total | 1303 (1212 to 1438) | 1575 (1484 to 1663) |

About 95 % is firmware. The probe is slower with KVM than with TCG. Not examined; a guess is that every access to the serial port leaves the virtual machine.

Screen after a boot with KVM and 256 MiB:

<img src="docs/images/first-screen.png" width="480" alt="Five lines of text: screen, memory, map, kernel, checks">

## Open

- Any real PC. Expected differences: [real-hardware.md](docs/real-hardware.md).
- The memory map really changing while leaving the firmware. Only simulated with a stale key.
- Firmware that does not already turn off interrupts and set `CR0.WP` and `EFER.NXE`.
- Time to fill a large uncached framebuffer.

## To repeat

Handoff format: [boot-info.md](docs/boot-info.md). Serial lines and checks: [test-signals.md](docs/test-signals.md). Tools and QEMU settings: [test-environment.md](docs/test-environment.md).

Needs Linux on x86_64, podman and make.

```sh
make test      # one boot
make check     # unit tests, all boots and kernel files of the tables above
make breaks    # the 68 mistakes
make measure   # time per stage
make run       # VNC on 127.0.0.1:5901
```

GPL-2.0-or-later. The font is [Spleen](https://github.com/fcambus/spleen), [BSD 2-Clause](assets/font/LICENSE.spleen).
