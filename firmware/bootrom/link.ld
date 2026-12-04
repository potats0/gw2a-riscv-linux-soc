OUTPUT_ARCH("riscv")
ENTRY(_start)

MEMORY {
    ROM  (rx)  : ORIGIN = 0x00000000, LENGTH = 8K
    SRAM (rwx) : ORIGIN = 0x10000000, LENGTH = 8K
}

SECTIONS {
    .text : {
        *(.text.start)
        *(.text .text.*)
        *(.rodata .rodata.*)
    } > ROM

    _data_load = LOADADDR(.data);
    .data : {
        _data_start = .;
        *(.data .data.*)
        _data_end = .;
    } > SRAM AT > ROM

    .bss (NOLOAD) : {
        _bss_start = .;
        *(.bss .bss.*)
        *(COMMON)
        _bss_end = .;
    } > SRAM
}
