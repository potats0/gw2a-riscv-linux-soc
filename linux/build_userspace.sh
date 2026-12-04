#!/usr/bin/env bash
# =============================================================================
# Reproducible RV32IMA Static Userspace Builder (No Hardcoded Paths)
# Downloads and cross-compiles:
#   1. musl 1.2.5 (RV32IMA ilp32 static C library) + rv32-musl-gcc wrapper
#   2. BusyBox 1.36.1 (full networking + passwd + shell applets)
#   3. Dropbear 2024.86 (dropbear + dropbearkey + scp static multi-binary)
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILD_DIR="${SCRIPT_DIR}/build"
SYSROOT="${BUILD_DIR}/musl-rv32"
JOBS="${JOBS:-$(nproc)}"

mkdir -p "${BUILD_DIR}"

echo "=== [1/4] Building musl 1.2.5 RV32IMA sysroot & rv32-musl-gcc ==="
if [ ! -f "${SYSROOT}/lib/libc.a" ]; then
    cd "${BUILD_DIR}"
    [ -f musl-1.2.5.tar.gz ] || curl -fsSL -o musl-1.2.5.tar.gz https://musl.libc.org/releases/musl-1.2.5.tar.gz
    rm -rf musl-1.2.5 && tar xzf musl-1.2.5.tar.gz
    cd musl-1.2.5
    CC="riscv64-linux-gnu-gcc" CFLAGS="-march=rv32ima_zicsr_zifencei -mabi=ilp32 -Os" \
        ./configure --target=riscv32-linux-musl --prefix="${SYSROOT}" --disable-shared
    make -j"${JOBS}" && make install
    mkdir -p "${SYSROOT}/lib"
    riscv64-linux-gnu-gcc -march=rv32ima_zicsr_zifencei -mabi=ilp32 -Os -c \
        "${SCRIPT_DIR}/toolchain/libgcc_rv32.c" -o "${BUILD_DIR}/libgcc_rv32.o"
    riscv64-linux-gnu-gcc -march=rv32ima_zicsr_zifencei -mabi=ilp32 -Os -c \
        "${SCRIPT_DIR}/toolchain/tf_shim.c" -o "${BUILD_DIR}/tf_shim.o"
    riscv64-linux-gnu-ar rcs "${SYSROOT}/lib/libgcc_rv32.a" \
        "${BUILD_DIR}/libgcc_rv32.o" "${BUILD_DIR}/tf_shim.o"
fi

cat > "${BUILD_DIR}/rv32-musl-gcc" << 'WRAPEOF'
#!/usr/bin/env bash
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SYSROOT="${DIR}/musl-rv32"
GCC_INC="$(riscv64-linux-gnu-gcc -print-file-name=include)"
is_link=1
for a in "$@"; do
    case "$a" in
        -c|-S|-E|-M|-MM|-r|-Wl,-r|-nostdlib|-shared|--version|-v|-dumpmachine|-dumpversion) is_link=0 ;;
    esac
done
if [ "$is_link" = "1" ]; then
    exec riscv64-linux-gnu-gcc \
        -march=rv32ima_zicsr_zifencei -mabi=ilp32 -no-pie -static \
        -nostdinc -isystem "${SYSROOT}/include" -isystem "${GCC_INC}" \
        -nostdlib "${SYSROOT}/lib/crt1.o" "${SYSROOT}/lib/crti.o" \
        "$@" \
        -Wl,--start-group "${SYSROOT}/lib/libc.a" "${SYSROOT}/lib/libgcc_rv32.a" -Wl,--end-group \
        "${SYSROOT}/lib/crtn.o"
else
    exec riscv64-linux-gnu-gcc \
        -march=rv32ima_zicsr_zifencei -mabi=ilp32 -fno-pie \
        -nostdinc -isystem "${SYSROOT}/include" -isystem "${GCC_INC}" \
        "$@"
fi
WRAPEOF
chmod +x "${BUILD_DIR}/rv32-musl-gcc"

echo "=== [2/4] Building BusyBox 1.36.1 (RV32IMA static, full networking + passwd) ==="
if [ ! -x "${BUILD_DIR}/busybox-1_36_1/busybox" ]; then
    cd "${BUILD_DIR}"
    [ -f busybox-1.36.1.tar.gz ] || curl -fsSL -o busybox-1.36.1.tar.gz https://busybox.net/downloads/busybox-1.36.1.tar.bz2
    rm -rf busybox-1_36_1 && mkdir -p busybox-1_36_1
    tar xf busybox-1.36.1.tar.gz -C busybox-1_36_1 --strip-components=1
    cd busybox-1_36_1
    make defconfig
    sed -i 's/^# CONFIG_STATIC is not set/CONFIG_STATIC=y/' .config
    sed -i 's/^CONFIG_TC=y/# CONFIG_TC is not set/' .config
    sed -i 's/^CONFIG_SHA1_HWACCEL=y/# CONFIG_SHA1_HWACCEL is not set/' .config
    sed -i 's/^CONFIG_SHA256_HWACCEL=y/# CONFIG_SHA256_HWACCEL is not set/' .config
    yes "" | make oldconfig >/dev/null
    make -j"${JOBS}" CC="${BUILD_DIR}/rv32-musl-gcc" CROSS_COMPILE=riscv64-linux-gnu- ARCH=riscv
fi

echo "=== [3/4] Building Dropbear 2024.86 SSH Server (dropbear + dropbearkey + scp) ==="
if [ ! -x "${BUILD_DIR}/dropbear-2024.86/dropbearmulti" ]; then
    cd "${BUILD_DIR}"
    [ -f dropbear-2024.86.tar.bz2 ] || curl -fsSL -o dropbear-2024.86.tar.bz2 https://matt.ucc.asn.au/dropbear/releases/dropbear-2024.86.tar.bz2
    rm -rf dropbear-2024.86 && tar xjf dropbear-2024.86.tar.bz2
    cd dropbear-2024.86
    CC="${BUILD_DIR}/rv32-musl-gcc" AR=riscv64-linux-gnu-ar RANLIB=riscv64-linux-gnu-ranlib \
        STRIP=riscv64-linux-gnu-strip CFLAGS="-Os" \
        ./configure --host=riscv32-unknown-linux-musl \
        --disable-zlib --disable-lastlog --disable-utmp --disable-utmpx \
        --disable-wtmp --disable-wtmpx --disable-harden --disable-syslog
    make -j"${JOBS}" PROGRAMS="dropbear dropbearkey scp" MULTI=1 STATIC=1
    riscv64-linux-gnu-strip dropbearmulti
fi

echo "=== [4/4] Userspace dependencies ready! Next run: bash linux/build_rootfs.sh ==="
ls -lh "${BUILD_DIR}/busybox-1_36_1/busybox" "${BUILD_DIR}/dropbear-2024.86/dropbearmulti"
