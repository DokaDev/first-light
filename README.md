# first-light

x86_64 UEFI bootloader, and a small kernel that checks what it was handed. Research notes.

State: boots in QEMU with KVM and with TCG, all 15 checks of the handoff pass, the first screen is drawn. CI repeats this with TCG on every push. Not tried on a real PC.

![First screen, 1280x800](docs/images/first-screen.png)

## Questions

- Who owns the machine at each step from power-on to the first screen, and what can be relied on?
- What has to be handed over so that a kernel in any language can start?
- How to test the handoff itself, not only that text appears?

Out of scope: existing bootloaders as a base, legacy BIOS, Secure Boot, anything after the first screen.

## Notes

- [boot-process.md](docs/boot-process.md): steps from power-on to the first pixel
- [boot-protocols.md](docs/boot-protocols.md): Limine, Multiboot2, Linux, `bootloader` crate; what was taken, what was dropped
- [compiler-on-uefi.md](docs/compiler-on-uefi.md): compiler 0.17.1 and its standard library on UEFI
- [test-environment.md](docs/test-environment.md): pinned tools, QEMU, OVMF
- [real-hardware.md](docs/real-hardware.md): not tried yet; compared with Linux, EDK2, Limine
- [boot-info.md](docs/boot-info.md): handoff format, 168-byte struct and CPU state at entry
- [test-signals.md](docs/test-signals.md): serial lines, checks, exit codes
- [break-test.md](docs/break-test.md): 68 deliberate mistakes and what was reported

Main findings from reading:

- `ExitBootServices` fails if the memory map changed. After the first attempt only memory services may be called, so not even a message can be printed.
- UEFI passes the first argument in `RCX`, System V code (the kernel) expects it in `RDI`.
- Found no statement in the UEFI specification that the framebuffer stays usable after `ExitBootServices`. Tested with a screen capture.

## Results

QEMU 10.0.13 with OVMF 2025.02, commit `fac2df3`.

**Boots.** The test draws the expected picture itself from the font file and compares every pixel.

| Accelerator | RAM | Display | Checks | Screen |
|---|---|---|---|---|
| KVM | 256 MiB, 777 MiB, 5 GiB | std | 15 of 15 | matches |
| KVM | 256 MiB, filled with 0xAA first | std | 15 of 15 | matches |
| KVM | 256 MiB | none | 15 of 15 | `SCREEN_NONE`, as expected |
| TCG | 256 MiB, 5 GiB | std | 15 of 15 | matches |

**Broken kernel files.** 25 of 25 are refused with the right reason, and the loader returns to the firmware.

**Broken loader and probe.** 68 deliberate mistakes, one at a time. 60 are reported or stop the boot. 8 are not detected: 4 are harmless or handled by the loader, 4 are hidden by QEMU or OVMF, which already leave the machine in the right state ([table](docs/break-test.md)).

**Time per stage**, median of 10 boots (minimum to maximum), 256 MiB:

| Stage | KVM (ms) | TCG (ms) |
|---|---:|---:|
| Firmware, start of QEMU to `LOADER_START` | 1261 (1239 to 1317) | 1478 (1448 to 1627) |
| Loader, to `KERNEL_START` | 27 (25 to 32) | 31 (27 to 35) |
| Probe: checks and drawing, to `SCREEN_READY` | 53 (49 to 64) | 33 (31 to 42) |
| Total | 1340 (1321 to 1397) | 1540 (1519 to 1686) |

About 95 % is firmware. The probe is slower with KVM than with TCG. Not examined; a guess is that every access to the serial port leaves the virtual machine.

## What went wrong

- **Checks that could not fail.** With 13 checks, ACPI NVS memory reported as Usable passed. With 14, so did identity mappings open to user mode, a stack on top of the page tables, and a virtual instead of a physical RSDP address. Each was found by breaking the loader on purpose, not by reading the checks. Now covered by `memory_kinds`, `page_tables`, `ownership` and `acpi`.
- **OVMF hides missing steps.** It already has interrupts off, `CR0.WP` and `EFER.NXE` on, and QEMU gives zeroed RAM. A loader that forgets these steps works here. Filling the RAM with 0xAA uncovers the `.bss` case; the others are still hidden.
- **TCG accepts what a CPU refuses.** Bit 8 of a PML4 entry faults with KVM on an AMD CPU and does nothing in TCG.
- **Panic state in `.bss`.** If `.bss` was the broken part, the panic handler faulted as well and the machine reset without a message. The state is in `.data` now.
- **A test that asked the code under test.** The paging test took its expected values from functions of the loader and missed two mistakes. The values are written out in the test now.
- **Lost `Q`.** In 3 to 9 % of boots the probe never saw the byte that ends the test. It tests the serial port in loopback mode, and QEMU seems to stop reading its input when a byte arrives during that time. One more read of the data register after the loopback test fixed it (240 of 240 boots).

## Open

- Any real PC. Expected differences: [real-hardware.md](docs/real-hardware.md).
- A kernel in another language. The format is meant for any language, but only the probe, which shares the struct definition with the loader, has read it. `vectors/` has sample bytes for a second reader.
- The memory map really changing while leaving the firmware. Only simulated with a stale key.
- Firmware that does not already turn off interrupts and set `CR0.WP` and `EFER.NXE`.
- Time to fill a large uncached framebuffer.

## Layout

| Path | |
|---|---|
| `loader/` | UEFI bootloader: ELF64, page tables, leaving the firmware |
| `probe/` | kernel that checks the handoff and draws the first screen |
| `vectors/` | sample `BootInfo` bytes and expected values |
| `tests/` | boots the image in QEMU, compares every pixel |

## Run

Linux on x86_64, podman, make. Tools are pinned in a container.

```sh
make test      # build, boot once, compare the screen
make check     # unit tests, KVM and TCG, several memory sizes, no display, broken kernels
make breaks    # break loader and probe in one place at a time
make run       # VNC on 127.0.0.1:5901
make measure   # time per stage
```

Logs and `screen.png` of each run: `build/run/`.

## License

[GPL-2.0-or-later](LICENSE). Font: [Spleen](https://github.com/fcambus/spleen), [BSD 2-Clause](assets/font/LICENSE.spleen).
