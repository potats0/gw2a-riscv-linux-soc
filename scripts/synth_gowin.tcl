# =============================================================================
# Headless Gowin Synthesis + Place & Route Script for 立创·逻辑派 FPGA-G1
# Run from IDE/bin:
#   LD_LIBRARY_PATH=../lib ./gw_sh lichuang_fpga/scripts/synth_gowin.tcl
# =============================================================================
open_project lichuang_fpga/lichuang_fpga.gprj
set_device -name GW2A-18C GW2A-LV18PG256C8/I7

# Configure project options (aggressive timing-driven placement & routing)
set_option -top_module lichuang_g1_top
set_option -verilog_std sysv2017
set_option -use_mspi_as_gpio 1
set_option -use_sspi_as_gpio 1
set_option -place_option 2
set_option -route_option 2
catch {set_option -route_maxfan 16}
catch {set_option -replicate_resources 1}
set_option -gen_sdf 0
set_option -gen_posp 0

# Add RTL, DDR3 IP, and Constraints (ignore errors if already added)
set files [list \
    rtl/cpu/VexRiscv_Linux.v \
    rtl/soc/boot_rom.v \
    rtl/soc/boot_sram.v \
    rtl/soc/clint.v \
    rtl/soc/plic.v \
    rtl/soc/uart_16550.v \
    rtl/soc/spi_master.v \
    rtl/soc/gd32_sd_bridge.v \
    rtl/soc/gpio_sysctrl.v \
    rtl/soc/usb_fs_phy.v \
    rtl/soc/usb_cdc_ecm_dev.v \
    rtl/soc/wb_interconnect.v \
    rtl/soc/ddr3_wb_bridge.v \
    rtl/soc/riscv_linux_soc.v \
    rtl/top/lichuang_g1_top.v \
    gowin_ip/ddr3_memory_interface/ddr3_memory_interface.v \
    constraints/lichuang_g1.cst \
    constraints/lichuang_g1.sdc \
]

foreach f $files {
    catch {add_file $f}
}

run syn
run pnr
puts "=== SYNTHESIS & PNR COMPLETED ==="
exit
