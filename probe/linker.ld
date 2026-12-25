/* SPDX-License-Identifier: GPL-2.0-or-later */
/* Three segments with different permissions. The last one is much larger in memory than in
   the file, so the loader has to clear the rest. */
ENTRY(_start)

PHDRS
{
    code     PT_LOAD FLAGS(5); /* read, execute */
    constant PT_LOAD FLAGS(4); /* read */
    variable PT_LOAD FLAGS(6); /* read, write */
}

SECTIONS
{
    . = 0xffffffff80000000;
    image_start = .;
    .text : { *(.text.entry) *(.text .text.*) } :code

    . = ALIGN(4096);
    rodata_start = .;
    .rodata : { *(.rodata .rodata.*) *(.data.rel.ro .data.rel.ro.*) *(.got .got.plt) } :constant

    . = ALIGN(4096);
    data_start = .;
    .data : { *(.data .data.*) . = ALIGN(8); } :variable

    /* Everything from here on is not in the file. */
    bss_start = .;
    .bss : { *(.bss .bss.*) *(COMMON) . = ALIGN(8); } :variable
    bss_end = .;

    /DISCARD/ : { *(.eh_frame .eh_frame.*) *(.note .note.*) }
}
