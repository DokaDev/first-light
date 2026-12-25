# What a bootloader hands to a kernel, and how

Four existing boot protocols, compared before deciding on [our format](boot-info.md).
Based on reading the documents on 2026-12-25; we have not implemented these protocols.

## Comparison

| | Limine | Multiboot2 | Linux x86 | `bootloader` crate |
|---|---|---|---|---|
| How information is passed | Requests embedded in the kernel; the loader fills in the answers | List of tagged pieces | One fixed structure (4096 bytes) | Address of one structure |
| How it is extended | Protocol revision and a revision for each request | New tags; unknown ones are skipped | Version number and a linked list (`setup_data`) | Loader and kernel must be the same version |
| Kernel at a high address | Supported | Not specified | The kernel does it itself | Supported |
| Direct map of physical memory | Supported; the location must be asked for | None | The kernel does it itself | Optional; the location is reported |
| Waking other CPUs | Supported | None | The kernel does it through ACPI | None |
| License of the document | 0BSD | Copying and modification allowed | GPL-2.0 | MIT or Apache-2.0 |

Sources: [Limine](https://github.com/Limine-Bootloader/limine-protocol/blob/trunk/PROTOCOL.md), [Multiboot2](https://www.gnu.org/software/grub/manual/multiboot2/multiboot.html), [Linux](https://docs.kernel.org/arch/x86/boot.html), [bootloader crate](https://docs.rs/bootloader_api/latest/bootloader_api/info/struct.BootInfo.html)

## Why not an existing one

For a real product, Limine would be the right choice. Here the object of research is **doing every step ourselves** from power-on to the first screen, so the loader is our own too.
The format takes proven ideas from the protocols above instead of starting from zero.

## Decisions and reasons

| Decision | Learned from | Reason |
|---|---|---|
| One fixed structure, passed in `RDI` | Linux, `bootloader` | All sizes and offsets can be checked at compile time |
| Starts with `magic`, `major`, `minor`, `total_size` | Linux, Limine | A mismatched pair is refused at the very start; later versions only append |
| Arrays as address, count and **stride** | `DescriptorSize` in UEFI | An older kernel can still read the array when entries grow |
| The location of the direct map is reported | Limine | If kernels hard-code the value, it cannot be changed later |
| "Memory the loader was using" is marked separately | Limine | Makes clear when it may be reused |
| Fixed-size integers only | Our judgement | Same layout even if loader and kernel differ in language and calling convention. C `long` has a different size in the two conventions |
| Other CPUs are left alone | Linux | The kernel can start them itself through ACPI, and the first screen does not need them |
| The raw UEFI memory map is passed too | Our judgement | For when information dropped in the conversion is needed later |

## Rejected

- **Tag list (as in Multiboot2).** Easiest to extend, but the reading code gets longer and the overall layout cannot be checked at compile time. Worth reconsidering if there are many optional items.
- **One C header as the reference, converted automatically.** Only one place to edit, but one more tool for the conversion. Too much for twenty-nine fields. Instead there are sample files (`vectors/`) whose bytes both sides read.

## Mistakes the sample files catch

Size and offset checks alone do not catch **swapped names**. For example, `fb_width` and `fb_height` have the same size, so writing them in the wrong order still passes.
In `vectors/boot_info.bin` every address, size and count has a different value; only the version, flag and reserved fields are fixed. Comparing the values by name exposes swapped fields.
