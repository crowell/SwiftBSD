/* Each loadable ELF file offset matches its flash offset. */
OUTPUT_ARCH(arm)
ENTRY(native_start)
MEMORY {
    FLASH (rx) : ORIGIN = 0x40000, LENGTH = 32K
    STATE (rw) : ORIGIN = 0x20038000, LENGTH = 4K
}
PHDRS {
    code PT_LOAD FLAGS(5);
    data PT_LOAD FLAGS(6);
}
SECTIONS {
    .text ORIGIN(FLASH) + 256 : {
        KEEP(*(.text.native))
        *(.text .text.*)
        *(.rodata .rodata.*)
        . = ALIGN(256);
    } > FLASH :code
    .data : {
        init_start = .;
        *(.data .data.* .got .got.*)
        init_end = .;
    } > STATE AT> FLASH :data
    ASSERT(SIZEOF(.data) == 0, "initialize writable globals at startup")
    .bss (NOLOAD) : { *(.bss .bss.* COMMON) } > STATE :data
    ASSERT(native_start == ORIGIN(FLASH) + 257, "bad Thumb start address")
    /DISCARD/ : { *(.ARM.exidx* .ARM.extab* .comment .note* .eh_frame* .swift*) }
}
