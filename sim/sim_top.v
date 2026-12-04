// =============================================================================
// Simulation Top Wrapper for Lichuang-G1 RISC-V Linux SoC
// Exposes Wishbone DDR3 port directly to C++ 256 MiB RAM model for fast sim
// =============================================================================
`timescale 1ns/1ps

module sim_top #(
    parameter BOOTROM_HEX = "../firmware/bootrom/bootrom.hex"
)(
    input  wire        clk,
    input  wire        rst,

    // DDR3 Wishbone Port -> C++ 256 MiB RAM Model
    output wire        ddr_wb_cyc_o,
    output wire        ddr_wb_stb_o,
    output wire        ddr_wb_we_o,
    output wire [25:0] ddr_wb_adr_o,
    output wire [31:0] ddr_wb_dat_o,
    output wire [3:0]  ddr_wb_sel_o,
    input  wire [31:0] ddr_wb_dat_i,
    input  wire        ddr_wb_ack_i,

    // UART0
    output wire        uart_tx_o,
    input  wire        uart_rx_i,

    // SPI0 Flash (W25Q64)
    output wire        flash_cs_n_o,
    output wire        flash_sck_o,
    output wire        flash_mosi_o,
    input  wire        flash_miso_i,

    // GD32 ARM-SD Bridge
    output wire        gd32_spi_cs_n_o,
    output wire        gd32_spi_sck_o,
    output wire        gd32_spi_mosi_o,
    input  wire        gd32_spi_miso_i,
    input  wire        gd32_ready_i,
    input  wire        gd32_irq_i,

    // LEDs & Keys
    input  wire [1:0]  key_n_i,
    output wire [7:0]  led_n_o,

    // Debug PC / trap probe for Verilator
    output wire [31:0] dbg_pc_o,
    output wire        dbg_wb_valid_o,
    output wire [31:0] dbg_mtvec_o,
    output wire [31:0] dbg_stvec_o,
    output wire [31:0] dbg_mepc_o,
    output wire [31:0] dbg_sepc_o,
    output wire [7:0]  dbg_trap_info_o
);

    assign dbg_pc_o        = u_soc.u_cpu.u_core.writeBack_PC;
    assign dbg_wb_valid_o  = u_soc.u_cpu.u_core.writeBack_arbitration_isFiring;
    assign dbg_mtvec_o     = {u_soc.u_cpu.u_core.CsrPlugin_mtvec_base, u_soc.u_cpu.u_core.CsrPlugin_mtvec_mode};
    assign dbg_stvec_o     = {u_soc.u_cpu.u_core.CsrPlugin_stvec_base, u_soc.u_cpu.u_core.CsrPlugin_stvec_mode};
    assign dbg_mepc_o      = u_soc.u_cpu.u_core.CsrPlugin_mepc;
    assign dbg_sepc_o      = u_soc.u_cpu.u_core.CsrPlugin_sepc;
    assign dbg_trap_info_o = {u_soc.u_cpu.u_core.CsrPlugin_privilege, u_soc.u_cpu.u_core.CsrPlugin_mcause_exceptionCode, u_soc.u_cpu.u_core.CsrPlugin_scause_exceptionCode[1:0]};

    riscv_linux_soc #(
        .SYS_CLK_FREQ    (50_000_000),
        // Fast baud in sim: divisor=1 -> 3.125 Mbaud (16 clocks per bit)
        .UART_BAUD_RATE  (3_125_000),
        .CLINT_MTIME_DIV (50),
        .SIM_MODE        (1'b1),
        .BOOTROM_HEX     (BOOTROM_HEX),
        .RESET_VECTOR    (32'h0000_0000)
    ) u_soc (
        .clk               (clk),
        .rst               (rst),
        .ddr_wb_cyc_o      (ddr_wb_cyc_o),
        .ddr_wb_stb_o      (ddr_wb_stb_o),
        .ddr_wb_we_o       (ddr_wb_we_o),
        .ddr_wb_adr_o      (ddr_wb_adr_o),
        .ddr_wb_dat_o      (ddr_wb_dat_o),
        .ddr_wb_sel_o      (ddr_wb_sel_o),
        .ddr_wb_dat_i      (ddr_wb_dat_i),
        .ddr_wb_ack_i      (ddr_wb_ack_i),
        .ddr3_calib_done_i (1'b1),
        .uart_tx_o         (uart_tx_o),
        .uart_rx_i         (uart_rx_i),
        .flash_cs_n_o      (flash_cs_n_o),
        .flash_sck_o       (flash_sck_o),
        .flash_mosi_o      (flash_mosi_o),
        .flash_miso_i      (flash_miso_i),
        .gd32_spi_cs_n_o   (gd32_spi_cs_n_o),
        .gd32_spi_sck_o    (gd32_spi_sck_o),
        .gd32_spi_mosi_o   (gd32_spi_mosi_o),
        .gd32_spi_miso_i   (gd32_spi_miso_i),
        .gd32_ready_i      (gd32_ready_i),
        .gd32_irq_i        (gd32_irq_i),
        .key_n_i           (key_n_i),
        .led_n_o           (led_n_o),
        .usb_clk           (clk),
        .usb_rst           (rst),
        .usb_dp_i          (1'b1),
        .usb_dm_i          (1'b0),
        .usb_dp_o          (),
        .usb_dm_o          (),
        .usb_oe_o          (),
        .usb_dp_pull_o     ()
    );

endmodule
