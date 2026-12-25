# Differences on real PCs

Everything so far ran in QEMU with OVMF. Nothing here has been tried on a real PC.
The loader was compared with the source of Linux, EDK2 and Limine as of 2026-12-25.

## Compared

| Topic | This loader | Compared with |
|---|---|---|
| Several GOP handles | Of those with a usable framebuffer, the first that carries `EFI_CONSOLE_OUT_DEVICE_GUID`, otherwise the first | Linux does the same ([gop.c](https://github.com/torvalds/linux/blob/a79543c10b2022bbe6bc557a4c2f945f3b959e9e/drivers/firmware/efi/libstub/gop.c#L427)). In OVMF with two displays both carry it and the console splitter does not; with the mark removed from the first one the loader took the second |
| Overlapping memory map entries | Each page gets the most restrictive kind. Refused only if loader memory is claimed by another entry | Limine cuts the usable entry back and stops if another entry lies inside it ([pmm.s2.c](https://github.com/limine-bootloader/limine/blob/6f9722ed66e47498626edc20fff88aaa8b1de85a/common/mm/pmm.s2.c#L124)) |
| Memory map entry that ends at or beyond 2^64 | Dropped | Linux drops an entry that ends beyond 2^64 and reports a firmware bug ([efi.c](https://github.com/torvalds/linux/blob/a79543c10b2022bbe6bc557a4c2f945f3b959e9e/arch/x86/platform/efi/efi.c#L243)) |
| Room for the memory map to grow | 32 entries | Linux: `EFI_MMAP_NR_SLACK_SLOTS` is 32 ([efistub.h](https://github.com/torvalds/linux/blob/a79543c10b2022bbe6bc557a4c2f945f3b959e9e/drivers/firmware/efi/libstub/efistub.h#L178)) |
| `CR4` | Keeps `MCE`, sets `PAE`, clears the rest, `VMXE` and `CET` included | Linux masks it the same way and also keeps `LA57` ([head_64.S](https://github.com/torvalds/linux/blob/a79543c10b2022bbe6bc557a4c2f945f3b959e9e/arch/x86/kernel/head_64.S#L203)) |
| Pixel size with `PixelBitMask` | Highest bit set in any mask, rounded up to bytes | EDK2 does the same ([FrameBufferBltLib.c](https://github.com/tianocore/edk2/blob/ad79787acf3995160bfb2656b2dfccc1658b52cb/MdeModulePkg/Library/FrameBufferBltLib/FrameBufferBltLib.c#L88)) |
| Watchdog | Left alone. The firmware arms it for 5 minutes, `ExitBootServices` disables it, and nothing before that waits for input | [UEFI 2.11, 7.5](https://uefi.org/specs/UEFI/2.11/07_Services_Boot_Services.html) |
| Image written to a larger USB stick | The backup GPT stays at the end of the image, not of the stick | EDK2 looks for it where the primary header points, not at the end of the disk ([Gpt.c](https://github.com/tianocore/edk2/blob/ad79787acf3995160bfb2656b2dfccc1658b52cb/MdeModulePkg/Universal/Disk/PartitionDxe/Gpt.c#L174)). Other firmware: not checked. `sgdisk -e` moves it |

## Known limits

- Secure Boot must be off. The loader is not signed.
- The disk image assumes 512-byte sectors. It does not work on a disk with 4096-byte logical sectors.
- Firmware that runs with 5-level paging is refused.
- The probe draws only on 32-bit pixels. With 16 or 24 bits the loader hands the framebuffer over, and the probe reports `SCREEN_NONE`.
- A panic in the probe goes to the serial port only.
- With AMD memory encryption the CPU has fewer physical address bits than CPUID `80000008` says (CPUID `8000001F` has the difference). `page_tables` reads only the first, so it does not notice those bits.
- A panel that is mounted sideways shows the picture sideways.
- An NMI or machine check between the page table switch and the first `lidt` of the kernel resets the machine.

## Seen in unit tests only

- Refusing a map in which another entry claims loader memory.
- Dropping an entry that ends at or beyond 2^64.

## Open

- Time to fill a 4K screen. The probe writes each pixel with one 32-bit store, about 8.3 million for 3840x2160, and the framebuffer is normally uncached. Not measurable in QEMU, where the framebuffer is ordinary memory.
- Does any firmware report 32-bit pixels as `PixelBitMask` with an empty reserved mask? The rule above would read them as 24 bits.
