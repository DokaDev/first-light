# Compiler and standard library on UEFI

As of 2026-12-25, version 0.17.1 of the compiler and its standard library.
Markers: **[source]** confirmed in their source or official documentation, **[observed]** seen first-hand while building this repository, **[inferred]** concluded from those.

## Assessment

Good enough for a small bootloader. The UEFI structures and functions are in the standard library, and the compiler alone produces an `.efi` file.
The risk is not missing features but **code that breaks with every new version**. The version is therefore pinned, and the build script stops on any other.

## Before starting

**The C calling convention is the Windows one. [source]**
For UEFI targets `callconv(.c)` becomes the Microsoft x64 convention ([source](https://codeberg.org/ziglang/zig/src/tag/0.17.1/lib/std/Target.zig)). The jump to an ELF kernel must name System V explicitly: `callconv(.{ .x86_64_sysv = .{} })`.

**`exitBootServices` does not retry. [source]**
With a wrong key it only returns `error.InvalidParameter` ([source](https://codeberg.org/ziglang/zig/src/tag/0.17.1/lib/std/os/uefi/tables/boot_services.zig)). The loop that fetches the map again and repeats the call has to be written by hand.

**`std.debug.print` cannot be used. [inferred]**
Input and output moved to `std.Io` in 0.16, and 0.17.1 has no implementation of it for UEFI. [A change to add one](https://codeberg.org/ziglang/zig/pulls/37108) was closed without being merged (checked on 2026-12-25). Console output and panic handling have to be written by hand.

**The minimum compiler version in the package file is not enforced. [source]**
It is only advisory at present ([documentation](https://codeberg.org/ziglang/zig/src/tag/0.17.1/doc/build.zig.zon.md)).

**Pin the CPU to `baseline`. [source]**
Code compiled for the development machine may contain instructions that another PC does not have. There is a [case](https://github.com/ziglang/zig/issues/7885) of a UEFI program stopping on an AVX instruction.

**Use the default backend, LLVM with LLD. [source]**
The compiler's own x86_64 backend is not the default for this target, and it has open issues such as the [assembly constraint for I/O ports](https://codeberg.org/ziglang/zig/issues/37761), which a bootloader needs.

## Learned while using it

**Small enough even with safety checks on. [observed]**
Built with `.safe`, the loader is 32 KB and still catches out-of-bounds accesses and integer overflow at run time. With `.debug` it was 214 KB. `.safe` was chosen because in a loader and a kernel, stopping is better than going on with a wrong value.

**Do not take firmware values directly as an enum. [source]**
`PixelFormat` in the standard library is an enum with exactly four values. A fifth value from the firmware would be undefined behaviour, so it is read as a number and checked before use.

**`handleProtocol` cannot see a protocol without an interface. [source]**
Some protocols are only a mark on a handle and are installed with a null interface, `EFI_CONSOLE_OUT_DEVICE_GUID` in OVMF for example. `handleProtocol` then returns null, the same as for a protocol that is missing. `openProtocol` with `.test_protocol` tells the two apart.

**A structure cannot be passed to inline assembly. [observed]**
For instructions that read a structure from memory, such as `lgdt`, pass the address or use a `.S` file. The last step, which replaces the whole state, is kept separately in `loader/enter.S` so that the compiler has no chance to interfere.

**Two errors found in the standard library. [source]**
Neither is used here. Both are in 0.17.1 and in the development version of 2026-12-25.
- `seekBy` of the file protocol ([source](https://codeberg.org/ziglang/zig/src/tag/0.17.1/lib/std/os/uefi/protocol/file.zig)) has the sign reversed. Asked to go back it goes forward, and asked to go forward it goes back.
- `sal_system_table_guid` of the configuration table ([source](https://codeberg.org/ziglang/zig/src/tag/0.17.1/lib/std/os/uefi/tables/configuration_table.zig)) says `0x113d`. The value in the [UEFI specification](https://uefi.org/specs/UEFI/2.11/04_EFI_System_Table.html) is `0x11d3`.
