OUTPUT_ARCH(arm)
ENTRY(reset)
MEMORY {
    /* MPS2 resets at zero. The XIAO S140 v7 bootloader calls us at 0x27000. */
    FLASH (rx) : ORIGIN = APP_BASE, LENGTH = 0xea000 - APP_BASE
    /* Keep low RAM, including the bootloader's double-reset word, untouched. */
    RAM (rw) : ORIGIN = 0x20008000, LENGTH = 96K
    /* User RX 32K, RW 16K and stack 16K at 0x20020000..0x2002ffff. */
    VFS (rw) : ORIGIN = 0x20030000, LENGTH = 32K
    GUEST (rw) : ORIGIN = 0x20038000, LENGTH = 12K
    MSP (rw) : ORIGIN = 0x2003b000, LENGTH = 20K
}
SECTIONS {
    .vectors : { KEEP(*(.vectors)) } > FLASH
    .text : {
        *(.text .text.*)
        *(.rodata .rodata.*)
        . = ALIGN(4);
    } > FLASH
    .staging (NOLOAD) : { *(.staging) } > RAM
    /* Reserve 8 KiB for handler mode after rescue's upload buffer.
       This releases the top 20 KiB for the unprivileged shell. */
    .handler (NOLOAD) : {
        . += SIZEOF(.staging) ? 8K : 0;
    } > RAM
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
    .vfsram (NOLOAD) : { *(.vfsram .vfsram.*) } > VFS
    .guest (NOLOAD) : { *(.guest) } > GUEST
    .rescue 0x40000 : { KEEP(*(.rescue)) } > FLASH
    native_file_size = SIZEOF(.rescue);
    ASSERT(!SIZEOF(.staging) || (ADDR(.staging) == 0x20008000 && SIZEOF(.staging) == 24K), "bad staging area")
    ASSERT(!SIZEOF(.rescue) || (LOADADDR(.data) + SIZEOF(.data) <= 0x40000), "native image overlap")
    stack_top = SIZEOF(.handler) ? ADDR(.handler) + SIZEOF(.handler) : ORIGIN(MSP) + LENGTH(MSP);
    ASSERT(!SIZEOF(.rescue) || (stack_top == 0x20010000 && !SIZEOF(.guest)), "native stack layout")
    ASSERT(SIZEOF(.vectors) == 256, "incomplete Cortex-M4 vector table")
    ASSERT(ram_end <= ORIGIN(RAM) + LENGTH(RAM), "kernel overlaps user code")
    /DISCARD/ : { *(.ARM.exidx* .ARM.extab* .comment .note* .eh_frame* .swift* swift*) }
}
