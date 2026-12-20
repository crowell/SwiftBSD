/* MPS2: put the simulated stack vectors, identity words and application at
 * their physical XIAO addresses. QEMU loads .data directly into RAM. */
ENTRY(reset)
SECTIONS {
    .vectors 0 : { KEEP(*(.vectors)) }
    .metadata 0x3000 : { KEEP(*(.metadata)) }
    .text 0x27000 : { KEEP(*(.application)) *(.text .text.* .rodata .rodata.*) }
    .data 0x20008000 : { data_start = .; *(.data .data.*) }
    .bss (NOLOAD) : { *(.bss .bss.*) }
    /DISCARD/ : { *(.ARM.exidx* .ARM.extab* .comment .note* .eh_frame*) }
}
