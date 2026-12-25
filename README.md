# first-light

x86_64 UEFI bootloader, and a small kernel that checks what it was handed. Research notes.

State: in progress. Boots in QEMU with KVM and with TCG and draws the first screen; CI repeats this with TCG on every push. Not tried on a real PC. Results are not written up yet.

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

Main findings from reading:

- `ExitBootServices` fails if the memory map changed. After the first attempt only memory services may be called, so not even a message can be printed.
- UEFI passes the first argument in `RCX`, System V code (the kernel) expects it in `RDI`.
- Found no statement in the UEFI specification that the framebuffer stays usable after `ExitBootServices`. Tested with a screen capture.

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
