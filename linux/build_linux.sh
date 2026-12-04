#!/usr/bin/env bash
# =============================================================================
# End-to-End Build Script: OpenSBI + DTB + BusyBox Initramfs + Linux (RV32IMA)
# Prerequisites (Ubuntu 24.04):
#   sudo apt install gcc-riscv64-linux-gnu device-tree-compiler bc bison flex \
#                    libssl-dev libelf-dev cpio gzip make git
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILD_DIR="${SCRIPT_DIR}/build"
OUT_DIR="${SCRIPT_DIR}/out"
CROSS_COMPILE="${CROSS_COMPILE:-riscv64-linux-gnu-}"
JOBS="${JOBS:-$(nproc)}"

mkdir -p "${BUILD_DIR}" "${OUT_DIR}"

echo "=== [1/4] Compiling Device Trees (lichuang_g1.dtb & lichuang_g1_sim.dtb) ==="
dtc -I dts -O dtb -o "${OUT_DIR}/lichuang_g1.dtb" "${SCRIPT_DIR}/lichuang_g1.dts"
dtc -I dts -O dtb -o "${OUT_DIR}/lichuang_g1_sim.dtb" "${SCRIPT_DIR}/lichuang_g1_sim.dts"

echo "=== [2/4] Building OpenSBI (RV32IMA, FW_TEXT_START=0x40000000) ==="
if [ ! -d "${BUILD_DIR}/opensbi" ]; then
    git clone --depth=1 --branch v1.5.1 https://github.com/riscv-software-src/opensbi.git "${BUILD_DIR}/opensbi"
fi
make -C "${BUILD_DIR}/opensbi" -j"${JOBS}" \
    CROSS_COMPILE="${CROSS_COMPILE}" \
    PLATFORM=generic \
    PLATFORM_RISCV_XLEN=32 \
    PLATFORM_RISCV_ISA=rv32ima_zicsr_zifencei \
    PLATFORM_RISCV_ABI=ilp32 \
    FW_TEXT_START=0x40000000 \
    FW_JUMP_ADDR=0x40400000 \
    FW_JUMP_FDT_ADDR=0x41F00000
cp "${BUILD_DIR}/opensbi/build/platform/generic/firmware/fw_jump.bin" "${OUT_DIR}/fw_jump.bin"

echo "=== [3/4] Building Minimal RV32IMA /init Initramfs ==="
if [ ! -f "${OUT_DIR}/initramfs.cpio.gz" ]; then
    mkdir -p "${BUILD_DIR}/rootfs"/{proc,sys,dev,etc,tmp,mnt}
    "${CROSS_COMPILE}gcc" -march=rv32ima_zicsr_zifencei -mabi=ilp32 -Os -ffreestanding -nostdlib \
        -static -no-pie -Wl,--build-id=none \
        "${SCRIPT_DIR}/mini_init/init.c" -o "${BUILD_DIR}/rootfs/init"
    (cd "${BUILD_DIR}/rootfs" && find . -print0 | cpio --null -ov --format=newc 2>/dev/null | gzip -9 > "${OUT_DIR}/initramfs.cpio.gz")
fi

echo "=== [4/4] Building Mainline Linux Kernel (RV32IMA + Sv32 + Built-in Initramfs) ==="
if [ ! -d "${BUILD_DIR}/linux" ]; then
    git clone --depth=1 --branch v6.6 https://git.kernel.org/pub/scm/linux/kernel/git/stable/linux.git "${BUILD_DIR}/linux"
fi
pushd "${BUILD_DIR}/linux" >/dev/null
# Copy GD32 ARM-SD Bridge block driver into drivers/block/
cp "${SCRIPT_DIR}/drivers/g1_sdbridge_blk.c" drivers/block/g1_sdbridge_blk.c
if ! grep -q "g1_sdbridge_blk" drivers/block/Makefile; then
    echo "obj-y += g1_sdbridge_blk.o" >> drivers/block/Makefile
fi
# Copy USB CDC-ECM Virtual NIC driver into drivers/net/
cp "${SCRIPT_DIR}/drivers/g1_usbnet.c" drivers/net/g1_usbnet.c
if ! grep -q "g1_usbnet" drivers/net/Makefile; then
    echo "obj-y += g1_usbnet.o" >> drivers/net/Makefile
fi

make ARCH=riscv CROSS_COMPILE="${CROSS_COMPILE}" rv32_defconfig
scripts/kconfig/merge_config.sh -m .config "${SCRIPT_DIR}/linux_rv32_fragment.cfg"
echo "CONFIG_INITRAMFS_SOURCE=\"${OUT_DIR}/initramfs_mini.cpio\"" >> .config
echo "CONFIG_INITRAMFS_COMPRESSION_NONE=y" >> .config
make ARCH=riscv CROSS_COMPILE="${CROSS_COMPILE}" olddefconfig
make -j"${JOBS}" ARCH=riscv CROSS_COMPILE="${CROSS_COMPILE}" Image
cp arch/riscv/boot/Image "${OUT_DIR}/Image"
popd >/dev/null

echo "=== Packing Stage 1 (Flash) & Stage 2 (GD32 SD) Boot Images ==="
python3 "${SCRIPT_DIR}/pack_boot_image.py" --mode sd \
    --opensbi "${OUT_DIR}/fw_jump.bin" \
    --dtb "${OUT_DIR}/lichuang_g1.dtb" \
    --kernel "${OUT_DIR}/Image" \
    -o "${OUT_DIR}/sd_boot_lba2048.bin"

if [ "$(stat -c%s "${OUT_DIR}/Image")" -le 6000000 ]; then
    python3 "${SCRIPT_DIR}/pack_boot_image.py" --mode flash \
        --opensbi "${OUT_DIR}/fw_jump.bin" \
        --dtb "${OUT_DIR}/lichuang_g1.dtb" \
        --kernel "${OUT_DIR}/Image" \
        -o "${OUT_DIR}/flash_linux_0x200000.bin"
    python3 -c '
import sys
d = open(sys.argv[1], "rb").read()
assert 0x200000 + len(d) <= 8 * 1024 * 1024, "Exceeds 8 MiB W25Q64!"
with open(sys.argv[2], "wb") as f:
    f.write(b"\xff" * 0x200000)
    f.write(d)
print(f"Packed W25Q64 8 MiB image -> {sys.argv[2]} ({0x200000+len(d)} B, free {8*1024*1024-0x200000-len(d)} B)")
' "${OUT_DIR}/flash_linux_0x200000.bin" "${OUT_DIR}/w25q64_linux_at_2m.bin"
fi

echo "DONE! Outputs in ${OUT_DIR}:"
ls -lh "${OUT_DIR}"
