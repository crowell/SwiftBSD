/* ELF32 programs run directly from two MPU regions in SRAM. The kernel
 * supplies a separate stack, so neither load segment contains stack bytes. */
OUTPUT_ARCH(arm)
ENTRY(_start)
MEMORY {
    CODE (rx) : ORIGIN = 0x20020000, LENGTH = 32K
    DATA (rw) : ORIGIN = 0x20028000, LENGTH = 16K
}
PHDRS {
    code PT_LOAD FLAGS(5);
    data PT_LOAD FLAGS(6);
}
SECTIONS {
    .text : {
        KEEP(*(.text.start))
        *(.text .text.*)
        *(.rodata .rodata.*)
        . = ALIGN(4);
    } > CODE :code
    .data : {
        *(.data .data.* .got .got.*)
        . = ALIGN(8);
    } > DATA :data
    .bss (NOLOAD) : {
        *(.bss .bss.* COMMON)
        . = ALIGN(8);
    } > DATA :data
    /DISCARD/ : {
        *(.ARM.exidx* .ARM.extab* .comment .note* .eh_frame* .swift* swift*)
    }
}
