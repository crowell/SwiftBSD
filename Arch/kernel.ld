OUTPUT_ARCH(aarch64)
ENTRY(_start)
PHDRS {
    code PT_LOAD FLAGS(5);
    ro PT_LOAD FLAGS(4);
    rw PT_LOAD FLAGS(6);
}
SECTIONS {
    /* QEMU virt places the FDT at 0x40000000 for direct ELF boot. */
    . = 0x40200000;
    .text : { KEEP(*(.text.boot)) *(.text .text.*) } :code
    ASSERT(. <= 0x40400000, "kernel text exceeds its executable block")
    . = 0x40400000;
    .rodata : { *(.rodata .rodata.*) KEEP(*(.guest)) } :ro
    .world : {
        . = ALIGN(16);
        world_begin = .;
        KEEP(*(.world))
        world_end = .;
    } :ro
    . = ALIGN(2M);
    data_start = .;
    .data : { *(.data .data.*) *(.got .got.*) } :rw
    .bss (NOLOAD) : {
        . = ALIGN(16);
        bss_start = .;
        *(.bss .bss.* COMMON)
        . = ALIGN(16);
        bss_end = .;
        stack_bottom = .;
        . += 8M;
        stack_top = .;
    } :rw
    ASSERT(. <= 0x44000000, "kernel overlaps reserved translation tables")
    /DISCARD/ : { *(.comment .note* .eh_frame* .swift* swift*) }
}
