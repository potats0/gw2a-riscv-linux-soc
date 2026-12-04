#!/usr/bin/env python3
"""
Pack OpenSBI + DTB + Linux Image into a G1LX Boot Image for either:
  - Stage 1: W25Q64 SPI NOR Flash (burn at Flash offset 0x0020_0000)
  - Stage 2: MicroSD / TF Card    (dd at LBA 2048 = 1 MiB offset)

Usage:
  python3 pack_boot_image.py --mode flash --opensbi out/fw_jump.bin --dtb out/lichuang_g1.dtb --kernel out/Image -o out/flash_linux_0x200000.bin
  python3 pack_boot_image.py --mode sd    --opensbi out/fw_jump.bin --dtb out/lichuang_g1.dtb --kernel out/Image -o out/sd_boot_lba2048.bin
"""
import argparse, struct

BOOT_MAGIC   = 0x47314C58  # "G1LX"
OPENSBI_ADDR = 0x40000000
KERNEL_ADDR  = 0x40400000
DTB_ADDR     = 0x41F00000

def align_up(v, a):
    return (v + a - 1) & ~(a - 1)

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--mode", choices=["flash", "sd"], required=True)
    ap.add_argument("--opensbi", required=True)
    ap.add_argument("--dtb", required=True)
    ap.add_argument("--kernel", required=True)
    ap.add_argument("-o", "--output", required=True)
    args = ap.parse_args()

    sbi = open(args.opensbi, "rb").read()
    dtb = open(args.dtb, "rb").read()
    krn = open(args.kernel, "rb").read()

    if args.mode == "flash":
        base_off = 0x00200000
        hdr_size = 0x1000  # 4 KiB
        off_sbi = hdr_size
        off_dtb = align_up(off_sbi + len(sbi), 0x1000)
        off_krn = align_up(off_dtb + len(dtb), 0x1000)
        total   = off_krn + len(krn)
        assert base_off + total <= 8 * 1024 * 1024, f"Exceeds 8 MiB W25Q64! Need {(base_off+total)/1048576:.2f} MiB"

        entries = [
            (base_off + off_sbi, OPENSBI_ADDR, len(sbi), 0),
            (base_off + off_dtb, DTB_ADDR,     len(dtb), 0),
            (base_off + off_krn, KERNEL_ADDR,  len(krn), 0),
            (0, 0, 0, 0),
        ]
        blob = bytearray(total)
        blob[off_sbi:off_sbi+len(sbi)] = sbi
        blob[off_dtb:off_dtb+len(dtb)] = dtb
        blob[off_krn:off_krn+len(krn)] = krn
    else:
        base_lba = 2048
        lba_sbi  = 1
        lba_dtb  = lba_sbi + align_up(len(sbi), 512) // 512
        lba_krn  = lba_dtb + align_up(len(dtb), 512) // 512
        total_lb = lba_krn + align_up(len(krn), 512) // 512

        entries = [
            (base_lba + lba_sbi, OPENSBI_ADDR, len(sbi), 0),
            (base_lba + lba_dtb, DTB_ADDR,     len(dtb), 0),
            (base_lba + lba_krn, KERNEL_ADDR,  len(krn), 0),
            (0, 0, 0, 0),
        ]
        blob = bytearray(total_lb * 512)
        blob[lba_sbi*512 : lba_sbi*512 + len(sbi)] = sbi
        blob[lba_dtb*512 : lba_dtb*512 + len(dtb)] = dtb
        blob[lba_krn*512 : lba_krn*512 + len(krn)] = krn

    hdr = struct.pack("<8I", BOOT_MAGIC, 1, 3, OPENSBI_ADDR, DTB_ADDR, 0, 0, 0)
    for e in entries:
        hdr += struct.pack("<4I", *e)
    blob[0:len(hdr)] = hdr

    with open(args.output, "wb") as f:
        f.write(blob)
    print(f"Packed {args.mode} image -> {args.output} ({len(blob)} bytes, {len(blob)/1024:.1f} KiB)")

if __name__ == "__main__":
    main()
