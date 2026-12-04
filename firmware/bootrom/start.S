/* ============================================================================
 * Lichuang G1 VexRiscv_Linux BootROM Startup (RV32IMA, NO C extension)
 * Reset Vector: 0x0000_0000
 * ============================================================================ */
    .section .text.start, "ax"
    .global _start
    .global jump_to_opensbi

_start:
    /* Disable M-mode interrupts */
    csrci mstatus, 0x8
    csrw  mie, zero

    /* Initialize stack pointer at top of 8 KiB BootSRAM (0x1000_2000) */
    li    sp, 0x10002000

    /* Clear .bss in BootSRAM */
    la    t0, _bss_start
    la    t1, _bss_end
1:
    bgeu  t0, t1, 2f
    sw    zero, 0(t0)
    addi  t0, t0, 4
    j     1b
2:
    /* Copy .data from BootROM to BootSRAM */
    la    t0, _data_load
    la    t1, _data_start
    la    t2, _data_end
3:
    bgeu  t1, t2, 4f
    lw    t3, 0(t0)
    sw    t3, 0(t1)
    addi  t0, t0, 4
    addi  t1, t1, 4
    j     3b
4:
    call  boot_main

halt:
    wfi
    j     halt

/* void jump_to_opensbi(uint32_t entry_addr, uint32_t hartid, uint32_t dtb_addr) */
jump_to_opensbi:
    /* Flush I-cache & D-cache via fence + fence.i before entering DDR3 */
    fence iorw, iorw
    fence.i
    mv    t0, a0       /* entry_addr (0x4000_0000) */
    mv    a0, a1       /* hartid = 0 */
    mv    a1, a2       /* dtb_addr = 0x41F0_0000 */
    jr    t0
