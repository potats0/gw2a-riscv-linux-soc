// =============================================================================
// Top-level RISC-V Linux SoC Core (Board-agnostic, used in BOTH FPGA & Verilator)
// CPU: VexRiscv_Linux_8K (RV32IMA + Sv32 MMU + 8 KiB 2-Way VIPT I$/D$ + zicntr)
// Peripherals: BootROM, BootSRAM, DDR3 Wishbone Port, CLINT, PLIC, NS16550A UART,
//              W25Q64 SPI Flash Master, 4 KiB GD32 ARM-SD Bridge, GPIO,
//              USB 1.1 Full-Speed CDC-ECM Virtual NIC
// =============================================================================
`timescale 1ns/1ps

module riscv_linux_soc #(
    parameter integer SYS_CLK_FREQ     = 50_000_000,
    parameter integer UART_BAUD_RATE   = 115200,
    parameter integer CLINT_MTIME_DIV  = 50,
    parameter         SIM_MODE         = 1'b0,
    parameter         BOOTROM_HEX      = "firmware/bootrom/bootrom.hex",
    parameter [31:0]  RESET_VECTOR     = 32'h0000_0000
)(
    input  wire        clk,
    input  wire        rst,

    // External DDR3 / Main Memory Wishbone Master Port (256 MiB: 0x4000_0000..0x4FFF_FFFF)
    output wire        ddr_wb_cyc_o,
    output wire        ddr_wb_stb_o,
    output wire        ddr_wb_we_o,
    output wire [25:0] ddr_wb_adr_o,
    output wire [31:0] ddr_wb_dat_o,
    output wire [3:0]  ddr_wb_sel_o,
    input  wire [31:0] ddr_wb_dat_i,
    input  wire        ddr_wb_ack_i,
    input  wire        ddr3_calib_done_i,

    // UART0 (NS16550A)
    output wire        uart_tx_o,
    input  wire        uart_rx_i,

    // SPI0 Flash (W25Q64JVSSIQ)
    output wire        flash_cs_n_o,
    output wire        flash_sck_o,
    output wire        flash_mosi_o,
    input  wire        flash_miso_i,

    // GD32F303 ARM-SD Bridge (SPI0 + READY/IRQ)
    output wire        gd32_spi_cs_n_o,
    output wire        gd32_spi_sck_o,
    output wire        gd32_spi_mosi_o,
    input  wire        gd32_spi_miso_i,
    input  wire        gd32_ready_i,
    input  wire        gd32_irq_i,

    // Board LEDs & Keys
    input  wire [1:0]  key_n_i,
    output wire [7:0]  led_n_o,

    // USB 1.1 Full-Speed CDC-ECM Virtual NIC (48 MHz domain)
    input  wire        usb_clk,
    input  wire        usb_rst,
    input  wire        usb_dp_i,
    input  wire        usb_dm_i,
    output wire        usb_dp_o,
    output wire        usb_dm_o,
    output wire        usb_oe_o,
    output wire        usb_dp_pull_o
);

    // -------------------------------------------------------------------------
    // VexRiscv_Linux CPU Instance (RV32IMA + Sv32 MMU)
    // -------------------------------------------------------------------------
    wire        ibus_cyc, ibus_stb, ibus_we, ibus_ack, ibus_err;
    wire [29:0] ibus_adr;
    wire [31:0] ibus_dat_miso, ibus_dat_mosi;
    wire [3:0]  ibus_sel;
    wire [2:0]  ibus_cti;
    wire [1:0]  ibus_bte;

    wire        dbus_cyc, dbus_stb, dbus_we, dbus_ack, dbus_err;
    wire [29:0] dbus_adr;
    wire [31:0] dbus_dat_miso, dbus_dat_mosi;
    wire [3:0]  dbus_sel;
    wire [2:0]  dbus_cti;
    wire [1:0]  dbus_bte;

    wire        timer_irq;
    wire        sw_irq;
    wire        plic_meip;
    wire        plic_seip;
    wire [63:0] clint_mtime;

    VexRiscv_Linux_8K u_cpu (
        .timerInterrupt         (timer_irq),
        .softwareInterrupt      (sw_irq),
        .externalInterrupt      (plic_meip),
        .externalInterruptS     (plic_seip),
        .utime                  (clint_mtime),

        .iBusWishbone_CYC       (ibus_cyc),
        .iBusWishbone_STB       (ibus_stb),
        .iBusWishbone_ACK       (ibus_ack),
        .iBusWishbone_WE        (ibus_we),
        .iBusWishbone_ADR       (ibus_adr),
        .iBusWishbone_DAT_MISO  (ibus_dat_miso),
        .iBusWishbone_DAT_MOSI  (ibus_dat_mosi),
        .iBusWishbone_SEL       (ibus_sel),
        .iBusWishbone_ERR       (ibus_err),
        .iBusWishbone_CTI       (ibus_cti),
        .iBusWishbone_BTE       (ibus_bte),

        .dBusWishbone_CYC       (dbus_cyc),
        .dBusWishbone_STB       (dbus_stb),
        .dBusWishbone_ACK       (dbus_ack),
        .dBusWishbone_WE        (dbus_we),
        .dBusWishbone_ADR       (dbus_adr),
        .dBusWishbone_DAT_MISO  (dbus_dat_miso),
        .dBusWishbone_DAT_MOSI  (dbus_dat_mosi),
        .dBusWishbone_SEL       (dbus_sel),
        .dBusWishbone_ERR       (dbus_err),
        .dBusWishbone_CTI       (dbus_cti),
        .dBusWishbone_BTE       (dbus_bte),

        .clk                    (clk),
        .reset                  (rst)
    );

    // -------------------------------------------------------------------------
    // Wishbone Interconnect
    // -------------------------------------------------------------------------
    wire        s_we;
    wire [29:0] s_adr;
    wire [31:0] s_dat;
    wire [3:0]  s_sel;

    wire        rom_cyc,   rom_stb,   rom_ack;   wire [31:0] rom_dat;
    wire        sram_cyc,  sram_stb,  sram_ack;  wire [31:0] sram_dat;
    wire        clint_cyc, clint_stb, clint_ack; wire [31:0] clint_dat;
    wire        plic_cyc,  plic_stb,  plic_ack;  wire [31:0] plic_dat;
    wire        uart_cyc,  uart_stb,  uart_ack;  wire [31:0] uart_dat;
    wire        spi_cyc,   spi_stb,   spi_ack;   wire [31:0] spi_dat;
    wire        gd32_cyc,  gd32_stb,  gd32_ack;  wire [31:0] gd32_dat;
    wire        gpio_cyc,  gpio_stb,  gpio_ack;  wire [31:0] gpio_dat;
    wire        usb_cyc,   usb_stb,   usb_ack;   wire [31:0] usb_dat;

    assign ddr_wb_we_o  = s_we;
    assign ddr_wb_adr_o = s_adr[25:0];
    assign ddr_wb_dat_o = s_dat;
    assign ddr_wb_sel_o = s_sel;

    wb_interconnect u_interconnect (
        .clk        (clk),
        .rst        (rst),

        .ibus_cyc_i (ibus_cyc),
        .ibus_stb_i (ibus_stb),
        .ibus_we_i  (ibus_we),
        .ibus_adr_i (ibus_adr),
        .ibus_dat_i (ibus_dat_mosi),
        .ibus_sel_i (ibus_sel),
        .ibus_dat_o (ibus_dat_miso),
        .ibus_ack_o (ibus_ack),
        .ibus_err_o (ibus_err),

        .dbus_cyc_i (dbus_cyc),
        .dbus_stb_i (dbus_stb),
        .dbus_we_i  (dbus_we),
        .dbus_adr_i (dbus_adr),
        .dbus_dat_i (dbus_dat_mosi),
        .dbus_sel_i (dbus_sel),
        .dbus_dat_o (dbus_dat_miso),
        .dbus_ack_o (dbus_ack),
        .dbus_err_o (dbus_err),

        .s_we_o     (s_we),
        .s_adr_o    (s_adr),
        .s_dat_o    (s_dat),
        .s_sel_o    (s_sel),

        .rom_cyc_o  (rom_cyc),   .rom_stb_o  (rom_stb),   .rom_dat_i  (rom_dat),   .rom_ack_i  (rom_ack),
        .sram_cyc_o (sram_cyc),  .sram_stb_o (sram_stb),  .sram_dat_i (sram_dat),  .sram_ack_i (sram_ack),
        .ddr_cyc_o  (ddr_wb_cyc_o), .ddr_stb_o (ddr_wb_stb_o), .ddr_dat_i (ddr_wb_dat_i), .ddr_ack_i (ddr_wb_ack_i),
        .clint_cyc_o(clint_cyc), .clint_stb_o(clint_stb), .clint_dat_i(clint_dat), .clint_ack_i(clint_ack),
        .plic_cyc_o (plic_cyc),  .plic_stb_o (plic_stb),  .plic_dat_i (plic_dat),  .plic_ack_i (plic_ack),
        .uart_cyc_o (uart_cyc),  .uart_stb_o (uart_stb),  .uart_dat_i (uart_dat),  .uart_ack_i (uart_ack),
        .spi_cyc_o  (spi_cyc),   .spi_stb_o  (spi_stb),   .spi_dat_i  (spi_dat),   .spi_ack_i  (spi_ack),
        .gd32_cyc_o (gd32_cyc),  .gd32_stb_o (gd32_stb),  .gd32_dat_i (gd32_dat),  .gd32_ack_i (gd32_ack),
        .gpio_cyc_o (gpio_cyc),  .gpio_stb_o (gpio_stb),  .gpio_dat_i (gpio_dat),  .gpio_ack_i (gpio_ack),
        .usb_cyc_o  (usb_cyc),   .usb_stb_o  (usb_stb),   .usb_dat_i  (usb_dat),   .usb_ack_i  (usb_ack)
    );

    // -------------------------------------------------------------------------
    // Peripherals & On-chip Memories
    // -------------------------------------------------------------------------
    boot_rom #(
        .INIT_FILE (BOOTROM_HEX)
    ) u_boot_rom (
        .clk      (clk),
        .rst      (rst),
        .wb_cyc_i (rom_cyc),
        .wb_stb_i (rom_stb),
        .wb_adr_i (s_adr[10:0]),
        .wb_dat_o (rom_dat),
        .wb_ack_o (rom_ack)
    );

    boot_sram u_boot_sram (
        .clk      (clk),
        .rst      (rst),
        .wb_cyc_i (sram_cyc),
        .wb_stb_i (sram_stb),
        .wb_we_i  (s_we),
        .wb_adr_i (s_adr[10:0]),
        .wb_dat_i (s_dat),
        .wb_sel_i (s_sel),
        .wb_dat_o (sram_dat),
        .wb_ack_o (sram_ack)
    );

    clint #(
        .MTIME_DIV (CLINT_MTIME_DIV)
    ) u_clint (
        .clk         (clk),
        .rst         (rst),
        .wb_cyc_i    (clint_cyc),
        .wb_stb_i    (clint_stb),
        .wb_we_i     (s_we),
        .wb_adr_i    (s_adr[13:0]),
        .wb_dat_i    (s_dat),
        .wb_sel_i    (s_sel),
        .wb_dat_o    (clint_dat),
        .wb_ack_o    (clint_ack),
        .timer_irq_o (timer_irq),
        .sw_irq_o    (sw_irq),
        .mtime_o     (clint_mtime)
    );

    wire uart_irq, spi_irq, gd32_bridge_irq, gpio_irq, usb_irq;

    plic #(
        .NUM_SOURCES (7)
    ) u_plic (
        .clk           (clk),
        .rst           (rst),
        .wb_cyc_i      (plic_cyc),
        .wb_stb_i      (plic_stb),
        .wb_we_i       (s_we),
        .wb_adr_i      (s_adr[19:0]),
        .wb_dat_i      (s_dat),
        .wb_sel_i      (s_sel),
        .wb_dat_o      (plic_dat),
        .wb_ack_o      (plic_ack),
        // IRQ 1=UART, IRQ 2=SPI Flash, IRQ 3=GD32 SD Bridge, IRQ 4=GPIO, IRQ 5=USB NIC
        .irq_sources_i ({2'b00, usb_irq, gpio_irq, gd32_bridge_irq, spi_irq, uart_irq}),
        .meip_o        (plic_meip),
        .seip_o        (plic_seip)
    );

    uart_16550 #(
        .CLK_FREQ  (SYS_CLK_FREQ),
        .BAUD_RATE (UART_BAUD_RATE),
        .SIM_FAST  (SIM_MODE)
    ) u_uart0 (
        .clk      (clk),
        .rst      (rst),
        .wb_cyc_i (uart_cyc),
        .wb_stb_i (uart_stb),
        .wb_we_i  (s_we),
        .wb_adr_i (s_adr[2:0]),
        .wb_dat_i (s_dat),
        .wb_sel_i (s_sel),
        .wb_dat_o (uart_dat),
        .wb_ack_o (uart_ack),
        .irq_o    (uart_irq),
        .tx_o     (uart_tx_o),
        .rx_i     (uart_rx_i)
    );

    spi_master #(
        .DEFAULT_DIV (8'd1)
    ) u_spi0_flash (
        .clk        (clk),
        .rst        (rst),
        .wb_cyc_i   (spi_cyc),
        .wb_stb_i   (spi_stb),
        .wb_we_i    (s_we),
        .wb_adr_i   (s_adr[1:0]),
        .wb_dat_i   (s_dat),
        .wb_sel_i   (s_sel),
        .wb_dat_o   (spi_dat),
        .wb_ack_o   (spi_ack),
        .irq_o      (spi_irq),
        .spi_cs_n_o (flash_cs_n_o),
        .spi_sck_o  (flash_sck_o),
        .spi_mosi_o (flash_mosi_o),
        .spi_miso_i (flash_miso_i)
    );

    gd32_sd_bridge #(
        .DEFAULT_DIV  (SIM_MODE ? 8'd1 : 8'd9),
        .MIN_DIV      (SIM_MODE ? 8'd1 : 8'd9),
        .WAIT_TIMEOUT (SIM_MODE ? 26'd50_000 : 26'd60_000_000)
    ) u_gd32_sd_bridge (
        .clk          (clk),
        .rst          (rst),
        .wb_cyc_i     (gd32_cyc),
        .wb_stb_i     (gd32_stb),
        .wb_we_i      (s_we),
        .wb_adr_i     (s_adr[10:0]),
        .wb_dat_i     (s_dat),
        .wb_sel_i     (s_sel),
        .wb_dat_o     (gd32_dat),
        .wb_ack_o     (gd32_ack),
        .irq_o        (gd32_bridge_irq),
        .spi_cs_n_o   (gd32_spi_cs_n_o),
        .spi_sck_o    (gd32_spi_sck_o),
        .spi_mosi_o   (gd32_spi_mosi_o),
        .spi_miso_i   (gd32_spi_miso_i),
        .gd32_ready_i (gd32_ready_i),
        .gd32_irq_i   (gd32_irq_i)
    );

    gpio_sysctrl #(
        .SYS_CLK_MHZ (SYS_CLK_FREQ / 1_000_000),
        .SIM_MODE    (SIM_MODE)
    ) u_gpio_sysctrl (
        .clk               (clk),
        .rst               (rst),
        .wb_cyc_i          (gpio_cyc),
        .wb_stb_i          (gpio_stb),
        .wb_we_i           (s_we),
        .wb_adr_i          (s_adr[1:0]),
        .wb_dat_i          (s_dat),
        .wb_sel_i          (s_sel),
        .wb_dat_o          (gpio_dat),
        .wb_ack_o          (gpio_ack),
        .ddr3_calib_done_i (ddr3_calib_done_i),
        .key_n_i           (key_n_i),
        .led_n_o           (led_n_o),
        .irq_o             (gpio_irq)
    );

    usb_cdc_ecm_dev #(
        .PHY_RESET_CYCLES (SIM_MODE ? 64 : 480)
    ) u_usb_nic (
        .soc_clk       (clk),
        .soc_rst       (rst),
        .wb_cyc_i      (usb_cyc),
        .wb_stb_i      (usb_stb),
        .wb_we_i       (s_we),
        .wb_adr_i      (s_adr[10:0]),
        .wb_dat_i      (s_dat),
        .wb_sel_i      (s_sel),
        .wb_dat_o      (usb_dat),
        .wb_ack_o      (usb_ack),
        .irq_o         (usb_irq),

        .usb_clk       (usb_clk),
        .usb_rst       (usb_rst),
        .usb_dp_i      (usb_dp_i),
        .usb_dm_i      (usb_dm_i),
        .usb_dp_o      (usb_dp_o),
        .usb_dm_o      (usb_dm_o),
        .usb_oe_o      (usb_oe_o),
        .usb_dp_pull_o (usb_dp_pull_o)
    );

endmodule
