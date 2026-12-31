# Test environment

The tools and the virtual PC are both pinned.

## Tools: one container

`./dev <command>` runs a command inside the container built from the [Containerfile](../container/Containerfile). The host needs only podman and make.

| Pinned | How |
|---|---|
| Base image | Debian trixie, digest |
| apt packages | Date on [snapshot.debian.org](https://snapshot.debian.org/) |
| Compiler 0.17.1 | SHA-256 |

The image tag is the hash of the `Containerfile`, so editing the file triggers a rebuild.
Builds and tests run without network and within CPU and memory limits.

## Virtual PC

| Item | Value |
|---|---|
| Emulator | QEMU 10.0.13, `q35` |
| Firmware | OVMF 2025.02. The settings store (VARS) is copied fresh for every boot |
| Disk | 64 MiB image, GPT + FAT32. The same file can be written to a USB stick |
| Exit signal | `isa-debug-exit`. The exit status for success is 33, which cannot be confused with an accidental 0 |
| Screen | Captured with QMP `screendump` |

QEMU's `fat:` feature (presents a folder as a disk) is not used, because its documentation says it is meant for testing ([QEMU documentation](https://www.qemu.org/docs/master/system/images.html)).

## Why two accelerators

- **KVM** runs on the real CPU. Fast, and the CPU behaves like the real one. Firmware and devices are still virtual.
- **TCG** emulates the CPU in software. Slow, but it works where KVM is missing, and as a different implementation it exposes code that works on only one of the two by accident.

Both must pass before merging.

Example of a difference: a PML4 entry with bit 8 set. With KVM on an AMD CPU the first access through it faults (exception 14, reserved bit). TCG accepts it. A loader with this mistake would work in every TCG run and reset an AMD PC. `page_tables` refuses the bit on both.

## Caution: KVM inside a virtual machine

On an AMD CPU, while a guest started with KVM inside a virtual machine is running, the outer virtual machine must not be saved or migrated. The result is undefined, and the outer operating system may stop ([kernel documentation](https://docs.kernel.org/virt/kvm/x86/running-nested-guests.html)). Moving it while it runs works if the computer outside has Linux 7.2 and QEMU 11.1.0 or later ([L187-L190](https://github.com/torvalds/linux/blob/a79543c10b2022bbe6bc557a4c2f945f3b959e9e/Documentation/virt/kvm/x86/running-nested-guests.rst#L187-L190)).
One of the reasons why QEMU is always shut down when a test ends or fails.

## Guards against false passes

- Every build gets a different value (nonce), so a test cannot pass when an older kernel was booted.
- The expected screen is drawn again from the font source by code separate from the probe, and all pixels are compared.
- Only exit status 33 is success. A silent shutdown or a timeout is a failure.
- The test tools are tested too, with wrong screens and wrong lines (`tests/test_harness.py`).
- 25 broken kernel files are booted. The loader must give exactly the expected reason and return to the firmware (`tests/reject_test.py`).
- The loader and the probe themselves are broken in one place at a time, and the result is compared with a pinned expectation (`make breaks`, `tests/break_test.py`). Breaks that cannot be seen in this environment are pinned as not detected.
- One machine starts with RAM filled with `0xAA`. QEMU hands out zeroed RAM, which hides a missing `.bss` clear.
