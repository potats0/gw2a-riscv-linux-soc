#!/usr/bin/env bash
# =============================================================================
# Build BusyBox 1.36.1 (RV32IMA) Initramfs + Persistent ext4 TF Card Rootfs
# Outputs:
#   out/initramfs.cpio.gz  - Built into Flash Linux Image (auto switch_root to TF ext4, fallback to BusyBox)
#   out/rootfs_ext4.img    - 32 MiB ext4 rootfs image (write to TF card partition e.g. /dev/mmcblk0p1)
#   out/sd_test_ext4.img   - 34 MiB MBR disk image (partition 1 @ LBA 2048 = rootfs_ext4.img, for Verilator/raw dd)
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILD_DIR="${SCRIPT_DIR}/build"
OUT_DIR="${SCRIPT_DIR}/out"
BB_DIR="${BUILD_DIR}/busybox-1_36_1"
INITRAMFS_DIR="${BUILD_DIR}/initramfs_bb"
EXT4_DIR="${BUILD_DIR}/rootfs_ext4"

if [ ! -x "${BB_DIR}/busybox" ]; then
    echo "ERROR: ${BB_DIR}/busybox not found!"
    exit 1
fi

echo "=== [1/3] Assembling Flash Initramfs (BusyBox + auto switch_root /init) ==="
rm -rf "${INITRAMFS_DIR}"
mkdir -p "${INITRAMFS_DIR}"/{bin,sbin,usr/bin,usr/sbin,proc,sys,dev,tmp,mnt,newroot,etc,root}
make -C "${BB_DIR}" CC="${BUILD_DIR}/rv32-musl-gcc" CROSS_COMPILE=riscv64-linux-gnu- ARCH=riscv CONFIG_PREFIX="${INITRAMFS_DIR}" install >/dev/null

cat > "${INITRAMFS_DIR}/init" << 'EOF'
#!/bin/sh
export PATH=/bin:/sbin:/usr/bin:/usr/sbin

mount -t devtmpfs devtmpfs /dev 2>/dev/null
mount -t proc     proc     /proc 2>/dev/null
mount -t sysfs    sysfs    /sys 2>/dev/null

# Attach PID 1 stdin/stdout/stderr to /dev/console (or /dev/ttyS0)
if [ -c /dev/console ]; then
    exec </dev/console >/dev/console 2>&1
elif [ -c /dev/ttyS0 ]; then
    exec </dev/ttyS0 >/dev/ttyS0 2>&1
fi

echo ""
echo "=========================================================="
echo " Lichuang-G1 RISC-V Linux Initramfs (BusyBox 1.36.1)"
echo "=========================================================="

# Wait briefly if g1sd block device is settling, then probe ext4 rootfs
ROOT_DEV=""
for dev in /dev/g1sd1 /dev/g1sd2 /dev/g1sd; do
    if [ -b "$dev" ]; then
        echo "[initramfs] Probing $dev for ext4 rootfs..."
        if mount -t ext4 -o rw "$dev" /newroot 2>/dev/null; then
            if [ -x /newroot/sbin/init ]; then
                ROOT_DEV="$dev"
                break
            fi
            echo "[initramfs] $dev mounted, but /sbin/init not found (skipping)."
            umount /newroot 2>/dev/null
        fi
    fi
done

if [ -n "$ROOT_DEV" ]; then
    echo "[initramfs] Found persistent ext4 rootfs on $ROOT_DEV!"
    echo "[initramfs] Executing switch_root -> /sbin/init ..."
    mount --move /dev  /newroot/dev  2>/dev/null || umount /dev  2>/dev/null
    mount --move /proc /newroot/proc 2>/dev/null || umount /proc 2>/dev/null
    mount --move /sys  /newroot/sys  2>/dev/null || umount /sys  2>/dev/null
    exec switch_root -c /dev/console /newroot /sbin/init
fi

echo "[initramfs] No TF card ext4 rootfs found; running from built-in Flash BusyBox."
echo "[initramfs] Insert a TF card with ext4 rootfs on /dev/g1sd1 to switch_root."
echo ""
hostname lichuang-g1
export HOME=/root
export PS1='[flash@\h \W]# '
exec /bin/sh
EOF
chmod 755 "${INITRAMFS_DIR}/init"

(cd "${INITRAMFS_DIR}" && find . -print0 | cpio --null -ov --format=newc 2>/dev/null > "${OUT_DIR}/initramfs.cpio")
gzip -9 -c "${OUT_DIR}/initramfs.cpio" > "${OUT_DIR}/initramfs.cpio.gz"

echo "=== [1b/3] Building Ultra-Minimal C /init Initramfs (~30 KiB) for W25Q64 Flash ==="
MINI_DIR="${BUILD_DIR}/initramfs_mini"
rm -rf "${MINI_DIR}"
mkdir -p "${MINI_DIR}"/{dev,proc,sys,newroot}
"${BUILD_DIR}/rv32-musl-gcc" -Os -s -o "${MINI_DIR}/init" "${SCRIPT_DIR}/mini_init/switch_init.c"
(cd "${MINI_DIR}" && find . -print0 | cpio --null -ov --format=newc 2>/dev/null > "${OUT_DIR}/initramfs_mini.cpio")
ls -lh "${OUT_DIR}/initramfs.cpio" "${OUT_DIR}/initramfs_mini.cpio"

echo "=== [2/3] Assembling Persistent TF Card ext4 Rootfs (32 MiB, BusyBox + Dropbear SSH) ==="
rm -rf "${EXT4_DIR}"
mkdir -p "${EXT4_DIR}"/{bin,sbin,usr/bin,usr/sbin,proc,sys,dev/pts,tmp,mnt,etc/init.d,etc/dropbear,root/.ssh,home/g1/.ssh,var/log,var/run}
make -C "${BB_DIR}" CC="${BUILD_DIR}/rv32-musl-gcc" CROSS_COMPILE=riscv64-linux-gnu- ARCH=riscv CONFIG_PREFIX="${EXT4_DIR}" install >/dev/null

# Install static RV32IMA Dropbear SSH server (dropbear + dropbearkey + scp) & CRNG seeder
if [ -x "${BUILD_DIR}/dropbear-2024.86/dropbearmulti" ]; then
    install -m 755 "${BUILD_DIR}/dropbear-2024.86/dropbearmulti" "${EXT4_DIR}/usr/sbin/dropbearmulti"
    ln -sf dropbearmulti "${EXT4_DIR}/usr/sbin/dropbear"
    ln -sf ../sbin/dropbearmulti "${EXT4_DIR}/usr/bin/dropbearkey"
    ln -sf ../sbin/dropbearmulti "${EXT4_DIR}/usr/bin/scp"
fi
"${BUILD_DIR}/rv32-musl-gcc" -Os -s -o "${EXT4_DIR}/usr/sbin/g1_seedrng" "${SCRIPT_DIR}/mini_init/seedrng.c"
dd if=/dev/urandom of="${EXT4_DIR}/etc/random-seed" bs=64 count=1 2>/dev/null
chmod 600 "${EXT4_DIR}/etc/random-seed"

echo "lichuang-g1" > "${EXT4_DIR}/etc/hostname"

cat > "${EXT4_DIR}/etc/shells" << 'EOF'
/bin/sh
/bin/ash
EOF

cat > "${EXT4_DIR}/etc/resolv.conf" << 'EOF'
nameserver 223.5.5.5
nameserver 8.8.8.8
EOF

cat > "${EXT4_DIR}/etc/passwd" << 'EOF'
root:x:0:0:root:/root:/bin/sh
g1:x:1000:1000:Lichuang G1 User:/home/g1:/bin/sh
EOF

# Default password for both root and g1: lichuang (change anytime with 'passwd')
cat > "${EXT4_DIR}/etc/shadow" << 'EOF'
root:$6$g1fpga26$qicOj1p/9CUAd2ye7sul0kIkYU.f6wzFTEYcFtFbwVj1CFXjXX7yhSOpVi4Fi4xP2IF.hPqtjYc2XYIaB6prC1:20000:0:99999:7:::
g1:$6$g1fpga26$qicOj1p/9CUAd2ye7sul0kIkYU.f6wzFTEYcFtFbwVj1CFXjXX7yhSOpVi4Fi4xP2IF.hPqtjYc2XYIaB6prC1:20000:0:99999:7:::
EOF
chmod 600 "${EXT4_DIR}/etc/shadow"
chmod 700 "${EXT4_DIR}/root/.ssh" "${EXT4_DIR}/home/g1/.ssh"

cat > "${EXT4_DIR}/etc/group" << 'EOF'
root:x:0:
g1:x:1000:
EOF

cat > "${EXT4_DIR}/etc/fstab" << 'EOF'
proc      /proc     proc      defaults  0 0
sysfs     /sys      sysfs     defaults  0 0
devtmpfs  /dev      devtmpfs  defaults  0 0
devpts    /dev/pts  devpts    gid=0,mode=620 0 0
tmpfs     /tmp      tmpfs     defaults  0 0
tmpfs     /var/run  tmpfs     defaults  0 0
EOF

cat > "${EXT4_DIR}/etc/inittab" << 'EOF'
::sysinit:/etc/init.d/rcS
ttyS0::respawn:-/bin/sh
::ctrlaltdel:/sbin/reboot
::shutdown:/bin/umount -a -r
EOF

cat > "${EXT4_DIR}/etc/profile" << 'EOF'
export PATH=/bin:/sbin:/usr/bin:/usr/sbin
export HOME=/root
export TERM=vt100
export PS1='[\u@\h \W]# '
EOF

cat > "${EXT4_DIR}/etc/init.d/rcS" << 'EOF'
#!/bin/sh
export PATH=/bin:/sbin:/usr/bin:/usr/sbin

mount -t proc     proc     /proc     2>/dev/null
mount -t sysfs    sysfs    /sys      2>/dev/null
mount -t devtmpfs devtmpfs /dev      2>/dev/null
mkdir -p /dev/pts /tmp /var/log /var/run /etc/dropbear
mount -t devpts   devpts   /dev/pts  2>/dev/null
mount -t tmpfs    tmpfs    /tmp      2>/dev/null
mount -t tmpfs    tmpfs    /var/run  2>/dev/null
hostname -F /etc/hostname

# Bring up loopback and USB CDC-ECM virtual NIC (usb0 -> 192.168.7.2/24)
ifconfig lo 127.0.0.1 up 2>/dev/null
if ip link show usb0 >/dev/null 2>&1 || ifconfig usb0 >/dev/null 2>&1; then
    ifconfig usb0 192.168.7.2 netmask 255.255.255.0 up 2>/dev/null
    route add default gw 192.168.7.1 usb0 2>/dev/null
fi

# Initialize kernel CRNG entropy pool immediately so Dropbear/getrandom never blocks
[ -x /usr/sbin/g1_seedrng ] && /usr/sbin/g1_seedrng

# Generate persistent Ed25519 SSH host key once & start Dropbear SSH on port 22
if [ -x /usr/sbin/dropbear ]; then
    if [ ! -f /etc/dropbear/dropbear_ed25519_host_key ]; then
        echo "[ssh] Generating persistent Ed25519 host key..."
        /usr/bin/dropbearkey -t ed25519 -f /etc/dropbear/dropbear_ed25519_host_key >/dev/null 2>&1
        sync
    fi
    /usr/sbin/dropbear -R -p 22
fi

echo ""
echo "=========================================================="
echo " Welcome to Lichuang-G1 RISC-V Linux (Persistent ext4 /)"
echo " $(uname -a)"
echo " USB NIC: usb0 = 192.168.7.2/24 | SSH: root / lichuang"
echo "=========================================================="
df -h /
free -h
echo "Type 'busybox' to list all available Linux commands."
echo ""
EOF
chmod 755 "${EXT4_DIR}/etc/init.d/rcS"

cat > "${EXT4_DIR}/root/README_G1.txt" << 'EOF'
Hello from Lichuang LogicPi FPGA-G1 (GW2A-LV18 VexRiscv RV32IMA + Sv32 MMU)!
This file lives persistently on your MicroSD/TF card ext4 root filesystem (/dev/g1sd1).
Try creating files here and running 'sync' — they survive power cycles!
EOF

rm -f "${OUT_DIR}/rootfs_ext4.img"
truncate -s 32M "${OUT_DIR}/rootfs_ext4.img"
/usr/sbin/mkfs.ext4 -q -F -L "G1_ROOTFS" -d "${EXT4_DIR}" "${OUT_DIR}/rootfs_ext4.img"
ls -lh "${OUT_DIR}/rootfs_ext4.img"

echo "=== [3/3] Creating MBR-Partitioned TF Card Image (out/sd_test_ext4.img) ==="
# 34 MiB raw disk image: MBR partition 1 starts at LBA 2048 (1 MiB), length 65536 sectors (32 MiB)
python3 - "${OUT_DIR}/rootfs_ext4.img" "${OUT_DIR}/sd_test_ext4.img" << 'PYEOF'
import sys, struct
ext4_path, out_path = sys.argv[1], sys.argv[2]
ext4 = open(ext4_path, "rb").read()
assert len(ext4) % 512 == 0
start_lba = 2048
num_sectors = len(ext4) // 512

mbr = bytearray(512)
# Partition 1 entry at offset 446: bootable=0x80, CHS, type=0x83 (Linux), CHS, start_lba, num_sectors
mbr[446:462] = struct.pack("<BBBBBBBBII", 0x80, 0xFE, 0xFF, 0xFF, 0x83, 0xFE, 0xFF, 0xFF, start_lba, num_sectors)
mbr[510:512] = b"\x55\xAA"

with open(out_path, "wb") as f:
    f.write(mbr)
    f.write(b"\x00" * (start_lba * 512 - 512))
    f.write(ext4)
print(f"Created MBR SD image -> {out_path} ({(start_lba + num_sectors)*512 // 1048576} MiB, p1=ext4 @ LBA {start_lba})")
PYEOF
ls -lh "${OUT_DIR}/sd_test_ext4.img"
