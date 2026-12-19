OUTPUT_ARCH(i386:x86-64)
ENTRY(_start)
PHDRS {
    code PT_LOAD FLAGS(5);
    ro PT_LOAD FLAGS(4);
    rw PT_LOAD FLAGS(6);
}
SECTIONS {
    . = 0x10000000;
    .text : { KEEP(*(.text.boot)) *(.text .text.*) } :code
    ASSERT(_start == 0x10000000, "loader jumps to the first byte of the flat image")
    ASSERT(. <= 0x10200000, "kernel text exceeds executable block")
    . = 0x10200000;
    .rodata : {
        *(.rodata .rodata.*)
        . = ALIGN(16);
        guest_begin = .;
        KEEP(*(.guest))
        guest_end = .;
    } :ro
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
    ASSERT(. <= 0x14000000, "kernel overlaps reserved page tables")
    /DISCARD/ : { *(.comment .note* .eh_frame* .swift* swift*) }
}
