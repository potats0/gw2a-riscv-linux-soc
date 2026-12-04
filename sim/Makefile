VERILATOR ?= verilator
RTL_DIR   := ../rtl

RTL_SRCS := \
	$(RTL_DIR)/cpu/VexRiscv_Linux.v \
	$(RTL_DIR)/soc/boot_rom.v \
	$(RTL_DIR)/soc/boot_sram.v \
	$(RTL_DIR)/soc/clint.v \
	$(RTL_DIR)/soc/plic.v \
	$(RTL_DIR)/soc/uart_16550.v \
	$(RTL_DIR)/soc/spi_master.v \
	$(RTL_DIR)/soc/gd32_sd_bridge.v \
	$(RTL_DIR)/soc/gpio_sysctrl.v \
	$(RTL_DIR)/soc/usb_fs_phy.v \
	$(RTL_DIR)/soc/usb_cdc_ecm_dev.v \
	$(RTL_DIR)/soc/wb_interconnect.v \
	$(RTL_DIR)/soc/riscv_linux_soc.v \
	sim_top.v

.PHONY: all build test-usb run-stub run-linux clean

all: build

build: obj_dir/Vsim_top

obj_dir/Vsim_top: $(RTL_SRCS) tb_soc.cpp
	$(VERILATOR) --cc --exe --build --build-jobs $$(nproc) -O3 -CFLAGS "-O3" \
		-Wno-WIDTH -Wno-CASEINCOMPLETE -Wno-UNUSED -Wno-UNOPTFLAT -Wno-SYNCASYNCNET \
		--top-module sim_top \
		$(RTL_SRCS) tb_soc.cpp

test-usb: $(RTL_DIR)/soc/usb_fs_phy.v $(RTL_DIR)/soc/usb_cdc_ecm_dev.v tb_usb_unit.cpp
	$(VERILATOR) --cc --exe --build --build-jobs $$(nproc) -O2 \
		-Wno-WIDTHEXPAND -Wno-WIDTHTRUNC -GPHY_RESET_CYCLES=64 \
		--Mdir obj_dir_usb --top-module usb_cdc_ecm_dev \
		$(RTL_DIR)/soc/usb_fs_phy.v $(RTL_DIR)/soc/usb_cdc_ecm_dev.v tb_usb_unit.cpp
	./obj_dir_usb/Vusb_cdc_ecm_dev

run-stub: build
	./obj_dir/Vsim_top --max-cycles 20000

run-linux: build
	./obj_dir/Vsim_top \
		--opensbi ../linux/out/fw_jump.bin \
		--kernel  ../linux/out/Image \
		--dtb     ../linux/out/lichuang_g1_sim.dtb \
		--sdcard  ../linux/out/sd_test_ext4.img

clean:
	rm -rf obj_dir obj_dir_usb
