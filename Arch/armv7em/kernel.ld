OUTPUT_ARCH(arm)
ENTRY(reset)
MEMORY {
    /* MPS2 resets at zero. The XIAO S140 v7 bootloader calls us at 0x27000. */
    FLASH (rx) : ORIGIN = APP_BASE, LENGTH = 0xea000 - APP_BASE
    /* Keep low RAM, including the bootloader's double-reset word, untouched. */
    RAM (rw) : ORIGIN = 0x20008000, LENGTH = 224K
}
SECTIONS {
    .vectors : { KEEP(*(.vectors)) } > FLASH
    .text : {
        *(.text .text.*)
        *(.rodata .rodata.*)
        . = ALIGN(4);
    } > FLASH
    .data : {
        data_start = .;
        *(.data .data.* .got .got.*)
        . = ALIGN(4);
        data_end = .;
    } > RAM AT> FLASH
    data_load = LOADADDR(.data);
    .bss (NOLOAD) : {
        . = ALIGN(8);
        bss_start = .;
        *(.bss .bss.* COMMON)
        . = ALIGN(8);
        bss_end = .;
    } > RAM
    /* Record the last incomplete hardware handover across a pin reset. */
    .noinit (NOLOAD) : {
        *(.noinit .noinit.*)
        . = ALIGN(8);
        ram_end = .;
    } > RAM
    stack_top = ORIGIN(RAM) + LENGTH(RAM);
    ASSERT(SIZEOF(.vectors) == 256, "incomplete Cortex-M4 vector table")
    ASSERT(ram_end + 16K <= stack_top, "less than 16 KiB left for stack")
    /DISCARD/ : { *(.ARM.exidx* .ARM.extab* .comment .note* .eh_frame* .swift* swift*) }
}
