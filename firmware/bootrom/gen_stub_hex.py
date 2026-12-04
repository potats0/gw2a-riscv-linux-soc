#!/usr/bin/env python3
"""
Generate a minimal, hand-assembled RV32IMA BootROM hex image (bootrom.hex)
so FPGA synthesis & Verilator simulation work out-of-the-box even before
installing riscv64-linux-gnu-gcc to build the full C BootROM.

What this minimal stub does:
  1. Enables VexRiscv PLIC external IRQ mask CSRs (0x9c0=1, 0xbc0=2)
  2. Sets LED=0x03 on GPIO (0xF103_0000)
  3. Prints "G1RV\r\n" to NS16550A UART (0xF100_0000)
  4. Waits for DDR3 calibration complete (GPIO_SYS_STATUS bit 0 at 0xF103_0008)
  5. Sets a0 = 0 (hartid), a1 = 0x41F0_0000 (DTB), flushes caches (fence.i),
     and jumps to OpenSBI @ 0x4000_0000!
"""
import os

def lui(rd, imm20):    return ((imm20 & 0xFFFFF) << 12) | (rd << 7) | 0x37
def addi(rd, rs1, imm):return ((imm & 0xFFF) << 20) | (rs1 << 15) | (0 << 12) | (rd << 7) | 0x13
def lw(rd, rs1, imm):  return ((imm & 0xFFF) << 20) | (rs1 << 15) | (2 << 12) | (rd << 7) | 0x03
def sw(rs2, rs1, imm): return (((imm >> 5) & 0x7F) << 25) | (rs2 << 20) | (rs1 << 15) | (2 << 12) | ((imm & 0x1F) << 7) | 0x23
def andi(rd, rs1, imm):return ((imm & 0xFFF) << 20) | (rs1 << 15) | (7 << 12) | (rd << 7) | 0x13
def beq(rs1, rs2, off):
    imm = off & 0x1FFF
    return (((imm >> 12) & 1) << 31) | (((imm >> 5) & 0x3F) << 25) | (rs2 << 20) | (rs1 << 15) | (0 << 12) | (((imm >> 1) & 0xF) << 8) | (((imm >> 11) & 1) << 7) | 0x63
def csrrw(rd, csr, rs1): return ((csr & 0xFFF) << 20) | (rs1 << 15) | (1 << 12) | (rd << 7) | 0x73
def csrrwi(rd, csr, zimm): return ((csr & 0xFFF) << 20) | ((zimm & 0x1F) << 15) | (5 << 12) | (rd << 7) | 0x73
def jalr(rd, rs1, imm=0): return ((imm & 0xFFF) << 20) | (rs1 << 15) | (0 << 12) | (rd << 7) | 0x67
def fence_i():         return 0x0000100F
def fence_all():       return 0x0FF0000F

x0, t0, t1, t2, a0, a1 = 0, 5, 6, 7, 10, 11

prog = [
    # Enable VexRiscv S-mode (0x9c0=1) and M-mode (0xbc0=2) PLIC routing
    csrrwi(x0, 0x9C0, 1),
    csrrwi(x0, 0xBC0, 2),
    # GPIO LED = 0x03
    lui(t0, 0xF1030),
    addi(t1, x0, 0x03),
    sw(t1, t0, 0x00),
    # UART base = 0xF100_0000
    lui(t2, 0xF1000),
]

for ch in b"G1RV\r\n":
    # Wait LSR.THRE (bit 5 = 0x20)
    prog += [
        lw(t1, t2, 0x14),
        andi(t1, t1, 0x20),
        beq(t1, x0, -8),
        addi(t1, x0, ch),
        sw(t1, t2, 0x00),
    ]

# Wait DDR3 calibration complete (GPIO_SYS_STATUS bit 0 at 0xF103_0008)
prog += [
    lw(t1, t0, 0x08),
    andi(t1, t1, 1),
    beq(t1, x0, -8),
    # LED = 0x55
    addi(t1, x0, 0x55),
    sw(t1, t0, 0x00),
    # Jump to OpenSBI @ 0x4000_0000 with a0 = 0 (hartid), a1 = 0x41F0_0000 (DTB)
    fence_all(),
    fence_i(),
    addi(a0, x0, 0),
    lui(a1, 0x41F00),
    lui(t0, 0x40000),
    jalr(x0, t0, 0),
]

out_path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "bootrom.hex")
with open(out_path, "w") as f:
    for i in range(2048):
        w = prog[i] if i < len(prog) else 0x00000013
        f.write(f"{w:08x}\n")
print(f"Generated {out_path} ({len(prog)} instructions, padded to 2048 words)")
