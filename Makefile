# =============================================================================
# Top-Level Convenience Makefile for Lichuang-G1 RISC-V Linux SoC
# =============================================================================
.PHONY: help bootrom gd32 test-usb sim run-linux userspace rootfs linux clean

help:
	@echo "Lichuang-G1 (GW2A-LV18) RISC-V Linux SoC Build Targets:"
	@echo "  make bootrom    - Build RV32 BootROM (firmware/bootrom/bootrom.hex)"
	@echo "  make gd32       - Build GD32F303 ARM-SD 4 KiB bridge firmware"
	@echo "  make test-usb   - Run Verilator bit-level USB 1.1 CDC-ECM unit tests"
	@echo "  make sim        - Build full-SoC Verilator simulator (sim/obj_dir/Vsim_top)"
	@echo "  make run-linux  - Boot Linux 6.6 + ext4 TF image in Verilator"
	@echo "  make userspace  - Download & build RV32IMA musl + BusyBox + Dropbear SSH"
	@echo "  make rootfs     - Assemble mini Flash initramfs, ext4 rootfs, & SSH overlay"
	@echo "  make linux      - Build OpenSBI + DTB + Linux 6.6 + W25Q64 8 MiB image"
	@echo "  make clean      - Clean simulation and firmware build artifacts"

bootrom:
	$(MAKE) -C firmware/bootrom

gd32:
	$(MAKE) -C firmware/gd32_sd_bridge

test-usb:
	$(MAKE) -C sim test-usb

sim:
	$(MAKE) -C sim build

run-linux:
	$(MAKE) -C sim run-linux

userspace:
	bash linux/build_userspace.sh

rootfs:
	bash linux/build_rootfs.sh

linux:
	bash linux/build_linux.sh

clean:
	$(MAKE) -C sim clean
	$(MAKE) -C firmware/bootrom clean || true
	$(MAKE) -C firmware/gd32_sd_bridge clean || true
