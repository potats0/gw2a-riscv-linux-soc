// =============================================================================
// Top-Level Module for 立创·逻辑派 FPGA-G1 (GW2A-LV18PG256C8/I7)
// RISC-V Linux SoC (VexRiscv RV32IMA + Sv32 MMU @ 60 MHz, 8 KiB 2-Way I$/D$) +
// 256 MiB DDR3 (300 MHz) + W25Q64 SPI NOR Flash + NS16550A UART +
// 4 KiB GD32F303 ARM-SD Bridge + USB 1.1 Full-Speed CDC-ECM Virtual NIC (48 MHz)
// =============================================================================
`timescale 1ns/1ps

module lichuang_g1_top (
    input  wire        osc_50m,       // T7  : 50 MHz on-board oscillator

    // Board Keys & LEDs
    input  wire [1:0]  key_n,         // D11 (SW2), F10 (SW3)
    output wire [7:0]  led_n,         // G11, G12, G13, H16, H12, H13, H14, L14

    // UART0 (8-pin JTAG/UART header U20)
    output wire        uart_tx,       // F12
    input  wire        uart_rx,       // F13

    // W25Q64JVSSIQ 8 MiB SPI NOR Flash (MSPI pins as GPIO)
    output wire        flash_cs_n,    // M9
    output wire        flash_sck,     // L10
    output wire        flash_mosi,    // R10
    input  wire        flash_miso,    // P10

    // GD32F303CBT6 ARM-SD Bridge (SPI0 + READY/IRQ handshake)
    output wire        gd32_spi_cs_n, // E15 -> PA4 (SPI0_NSS)
    output wire        gd32_spi_sck,  // L12 -> PA5 (SPI0_SCK)
    output wire        gd32_spi_mosi, // L16 -> PA7 (SPI0_MOSI)
    input  wire        gd32_spi_miso, // L13 <- PA6 (SPI0_MISO)
    input  wire        gd32_ready,    // J12 <- PA0 (BRIDGE_READY)
    input  wire        gd32_irq,      // J11 <- PA1 (BRIDGE_IRQ)

    // Board Type-C USB2 (USB 1.1 Full-Speed CDC-ECM Virtual NIC)
    inout  wire        usb_dp,        // M14 : USB_D+
    inout  wire        usb_dm,        // M15 : USB_D-
    output wire        usb_dp_pull,   // L15 : USB_DP_PULL (1.5k pull-up to D+)

    // DDR3 SDRAM (MT41J128M16JT-125-K, 256 MiB, 16-bit)
    output wire [13:0] O_ddr_addr,
    output wire [2:0]  O_ddr_ba,
    output wire        O_ddr_cs_n,
    output wire        O_ddr_ras_n,
    output wire        O_ddr_cas_n,
    output wire        O_ddr_we_n,
    output wire        O_ddr_clk,
    output wire        O_ddr_clk_n,
    output wire        O_ddr_cke,
    output wire        O_ddr_odt,
    output wire        O_ddr_reset_n,
    output wire [1:0]  O_ddr_dqm,
    inout  wire [15:0] IO_ddr_dq,
    inout  wire [1:0]  IO_ddr_dqs,
    inout  wire [1:0]  IO_ddr_dqs_n
);

    // =========================================================================
    // 1. Clocking:
    //    - u_ddr_pll (rPLL #1): 50 MHz -> 300 MHz DDR3 memory_clk (75 MHz user_clk)
    //    - u_cpu_pll (rPLL #2): 50 MHz * 6 / 5 -> 60 MHz SoC CPU clock
    // =========================================================================
    wire ddr_mem_clk;
    wire pll_lock;
    wire pll_clkoutp_unused, pll_clkoutd_unused, pll_clkoutd3_unused;

    wire soc_clk;
    wire cpu_pll_lock;
    wire cpu_clkoutp_unused, cpu_clkoutd_unused, cpu_clkoutd3_unused;

    wire usb_clk;
    wire usb_pll_lock;
    wire usb_clkoutp_unused, usb_clkoutd_unused, usb_clkoutd3_unused;

    // Power-on reset counter (~1.3 ms @ 50 MHz), also triggered by SW3 (key_n[1])
    reg [15:0] por_cnt = 16'd0;
    wire       por_done = &por_cnt;
    reg [1:0]  rst_btn_sync = 2'b11;

    always @(posedge osc_50m) begin
        rst_btn_sync <= {rst_btn_sync[0], key_n[1]};
        if (!rst_btn_sync[1]) begin
            por_cnt <= 16'd0;
        end else if (!por_done) begin
            por_cnt <= por_cnt + 16'd1;
        end
    end

    wire sys_rst_n = por_done;

    // GW2A-18 rPLL: 50 MHz * (FBDIV_SEL+1)/(IDIV_SEL+1) = 50 * 6 / 1 = 300 MHz
    // VCO = 300 * ODIV_SEL(2) = 600 MHz (within GW2A-18 VCO 400..1200 MHz spec)
    rPLL #(
        .FCLKIN         ("50"),
        .DYN_IDIV_SEL   ("false"),
        .IDIV_SEL       (0),
        .DYN_FBDIV_SEL  ("false"),
        .FBDIV_SEL      (5),
        .DYN_ODIV_SEL   ("false"),
        .ODIV_SEL       (2),
        .PSDA_SEL       ("0000"),
        .DYN_DA_EN      ("false"),
        .DUTYDA_SEL     ("1000"),
        .CLKOUT_FT_DIR  (1'b1),
        .CLKOUTP_FT_DIR (1'b1),
        .CLKOUT_DLY_STEP(0),
        .CLKOUTP_DLY_STEP(0),
        .CLKFB_SEL      ("internal"),
        .CLKOUT_BYPASS  ("false"),
        .CLKOUTP_BYPASS ("false"),
        .CLKOUTD_BYPASS ("false"),
        .DYN_SDIV_SEL   (2),
        .CLKOUTD_SRC    ("CLKOUT"),
        .CLKOUTD3_SRC   ("CLKOUT"),
        .DEVICE         ("GW2A-18C")
    ) u_ddr_pll (
        .CLKOUT   (ddr_mem_clk),
        .LOCK     (pll_lock),
        .CLKOUTP  (pll_clkoutp_unused),
        .CLKOUTD  (pll_clkoutd_unused),
        .CLKOUTD3 (pll_clkoutd3_unused),
        .RESET    (~sys_rst_n),
        .RESET_P  (1'b0),
        .CLKIN    (osc_50m),
        .CLKFB    (1'b0),
        .FBDSEL   (6'b0),
        .IDSEL    (6'b0),
        .ODSEL    (6'b0),
        .PSDA     (4'b0),
        .DUTYDA   (4'b0),
        .FDLY     (4'b0)
    );

    // GW2A-18 rPLL #2: 50 MHz * (FBDIV_SEL+1)/(IDIV_SEL+1) = 50 * 6 / 5 = 60 MHz
    // VCO = 60 * ODIV_SEL(16) = 960 MHz (within GW2A-18 VCO 400..1200 MHz spec)
    rPLL #(
        .FCLKIN         ("50"),
        .DYN_IDIV_SEL   ("false"),
        .IDIV_SEL       (4),
        .DYN_FBDIV_SEL  ("false"),
        .FBDIV_SEL      (5),
        .DYN_ODIV_SEL   ("false"),
        .ODIV_SEL       (16),
        .PSDA_SEL       ("0000"),
        .DYN_DA_EN      ("false"),
        .DUTYDA_SEL     ("1000"),
        .CLKOUT_FT_DIR  (1'b1),
        .CLKOUTP_FT_DIR (1'b1),
        .CLKOUT_DLY_STEP(0),
        .CLKOUTP_DLY_STEP(0),
        .CLKFB_SEL      ("internal"),
        .CLKOUT_BYPASS  ("false"),
        .CLKOUTP_BYPASS ("false"),
        .CLKOUTD_BYPASS ("false"),
        .DYN_SDIV_SEL   (2),
        .CLKOUTD_SRC    ("CLKOUT"),
        .CLKOUTD3_SRC   ("CLKOUT"),
        .DEVICE         ("GW2A-18C")
    ) u_cpu_pll (
        .CLKOUT   (soc_clk),
        .LOCK     (cpu_pll_lock),
        .CLKOUTP  (cpu_clkoutp_unused),
        .CLKOUTD  (cpu_clkoutd_unused),
        .CLKOUTD3 (cpu_clkoutd3_unused),
        .RESET    (~sys_rst_n),
        .RESET_P  (1'b0),
        .CLKIN    (osc_50m),
        .CLKFB    (1'b0),
        .FBDSEL   (6'b0),
        .IDSEL    (6'b0),
        .ODSEL    (6'b0),
        .PSDA     (4'b0),
        .DUTYDA   (4'b0),
        .FDLY     (4'b0)
    );

    // GW2A-18 rPLL #3: 60 MHz * 4 / 5 = exact 48.000000 MHz USB FS clock!
    // PFD = 60/5 = 12 MHz, VCO = 48 * 16 = 768 MHz (center of 400..1200 MHz spec)
    rPLL #(
        .FCLKIN         ("60"),
        .DYN_IDIV_SEL   ("false"),
        .IDIV_SEL       (4),
        .DYN_FBDIV_SEL  ("false"),
        .FBDIV_SEL      (3),
        .DYN_ODIV_SEL   ("false"),
        .ODIV_SEL       (16),
        .PSDA_SEL       ("0000"),
        .DYN_DA_EN      ("false"),
        .DUTYDA_SEL     ("1000"),
        .CLKOUT_FT_DIR  (1'b1),
        .CLKOUTP_FT_DIR (1'b1),
        .CLKOUT_DLY_STEP(0),
        .CLKOUTP_DLY_STEP(0),
        .CLKFB_SEL      ("internal"),
        .CLKOUT_BYPASS  ("false"),
        .CLKOUTP_BYPASS ("false"),
        .CLKOUTD_BYPASS ("false"),
        .DYN_SDIV_SEL   (2),
        .CLKOUTD_SRC    ("CLKOUT"),
        .CLKOUTD3_SRC   ("CLKOUT"),
        .DEVICE         ("GW2A-18C")
    ) u_usb_pll (
        .CLKOUT   (usb_clk),
        .LOCK     (usb_pll_lock),
        .CLKOUTP  (usb_clkoutp_unused),
        .CLKOUTD  (usb_clkoutd_unused),
        .CLKOUTD3 (usb_clkoutd3_unused),
        .RESET    (~sys_rst_n || ~cpu_pll_lock),
        .RESET_P  (1'b0),
        .CLKIN    (soc_clk),
        .CLKFB    (1'b0),
        .FBDSEL   (6'b0),
        .IDSEL    (6'b0),
        .ODSEL    (6'b0),
        .PSDA     (4'b0),
        .DUTYDA   (4'b0),
        .FDLY     (4'b0)
    );

    // Synchronized SoC reset (released after PLLs lock)
    reg [2:0] soc_rst_sync = 3'b111;
    always @(posedge soc_clk) begin
        if (!sys_rst_n || !pll_lock || !cpu_pll_lock) begin
            soc_rst_sync <= 3'b111;
        end else begin
            soc_rst_sync <= {soc_rst_sync[1:0], 1'b0};
        end
    end
    wire soc_rst = soc_rst_sync[2];

    // Synchronized USB 48 MHz reset
    reg [2:0] usb_rst_sync = 3'b111;
    always @(posedge usb_clk) begin
        if (!sys_rst_n || !cpu_pll_lock || !usb_pll_lock) begin
            usb_rst_sync <= 3'b111;
        end else begin
            usb_rst_sync <= {usb_rst_sync[1:0], 1'b0};
        end
    end
    wire usb_rst = usb_rst_sync[2];

    // =========================================================================
    // 2. Gowin DDR3 Memory Interface IP (MT41J128M16JT-125-K, 300MHz, 1:4)
    // =========================================================================
    wire         ddr_user_clk;
    wire         ddr_user_rst;
    wire         ddr_calib_done;
    wire         app_rdy;
    wire [2:0]   app_cmd;
    wire         app_en;
    wire [27:0]  app_addr;
    wire         app_wdf_rdy;
    wire [127:0] app_wdf_data;
    wire         app_wdf_wren;
    wire         app_wdf_end;
    wire [15:0]  app_wdf_mask;
    wire [127:0] app_rd_data;
    wire         app_rd_data_valid;
    wire         app_rd_data_end_unused;
    wire         sr_ack_unused, ref_ack_unused;

    DDR3_Memory_Interface_Top u_ddr3 (
        .clk                 (osc_50m),
        .memory_clk          (ddr_mem_clk),
        .pll_lock            (pll_lock),
        .rst_n               (sys_rst_n),
        .clk_out             (ddr_user_clk),
        .ddr_rst             (ddr_user_rst),
        .init_calib_complete (ddr_calib_done),

        .cmd_ready           (app_rdy),
        .cmd                 (app_cmd),
        .cmd_en              (app_en),
        .addr                (app_addr),

        .wr_data_rdy         (app_wdf_rdy),
        .wr_data             (app_wdf_data),
        .wr_data_en          (app_wdf_wren),
        .wr_data_end         (app_wdf_end),
        .wr_data_mask        (app_wdf_mask),

        .rd_data             (app_rd_data),
        .rd_data_valid       (app_rd_data_valid),
        .rd_data_end         (app_rd_data_end_unused),

        .sr_req              (1'b0),
        .ref_req             (1'b0),
        .sr_ack              (sr_ack_unused),
        .ref_ack             (ref_ack_unused),
        .burst               (1'b1),

        .O_ddr_addr          (O_ddr_addr),
        .O_ddr_ba            (O_ddr_ba),
        .O_ddr_cs_n          (O_ddr_cs_n),
        .O_ddr_ras_n         (O_ddr_ras_n),
        .O_ddr_cas_n         (O_ddr_cas_n),
        .O_ddr_we_n          (O_ddr_we_n),
        .O_ddr_clk           (O_ddr_clk),
        .O_ddr_clk_n         (O_ddr_clk_n),
        .O_ddr_cke           (O_ddr_cke),
        .O_ddr_odt           (O_ddr_odt),
        .O_ddr_reset_n       (O_ddr_reset_n),
        .O_ddr_dqm           (O_ddr_dqm),
        .IO_ddr_dq           (IO_ddr_dq),
        .IO_ddr_dqs          (IO_ddr_dqs),
        .IO_ddr_dqs_n        (IO_ddr_dqs_n)
    );

    // Synchronize ddr_calib_done into soc_clk domain
    reg [1:0] calib_sync;
    always @(posedge soc_clk) begin
        if (soc_rst) calib_sync <= 2'b00;
        else         calib_sync <= {calib_sync[0], ddr_calib_done};
    end

    // =========================================================================
    // 3. Wishbone <-> DDR3 Native Bridge (60 MHz SoC <-> 75 MHz DDR3 User Clk)
    // =========================================================================
    wire        ddr_wb_cyc, ddr_wb_stb, ddr_wb_we, ddr_wb_ack;
    wire [25:0] ddr_wb_adr;
    wire [31:0] ddr_wb_dat_mosi, ddr_wb_dat_miso;
    wire [3:0]  ddr_wb_sel;

    ddr3_wb_bridge u_ddr3_bridge (
        .soc_clk                   (soc_clk),
        .soc_rst                   (soc_rst),
        .wb_cyc_i                  (ddr_wb_cyc),
        .wb_stb_i                  (ddr_wb_stb),
        .wb_we_i                   (ddr_wb_we),
        .wb_adr_i                  (ddr_wb_adr),
        .wb_dat_i                  (ddr_wb_dat_mosi),
        .wb_sel_i                  (ddr_wb_sel),
        .wb_dat_o                  (ddr_wb_dat_miso),
        .wb_ack_o                  (ddr_wb_ack),

        .ddr_clk                   (ddr_user_clk),
        .ddr_rst                   (ddr_user_rst),
        .ddr_init_calib_complete_i (ddr_calib_done),

        .app_addr_o                (app_addr),
        .app_cmd_o                 (app_cmd),
        .app_en_o                  (app_en),
        .app_rdy_i                 (app_rdy),
        .app_wdf_data_o            (app_wdf_data),
        .app_wdf_wren_o            (app_wdf_wren),
        .app_wdf_end_o             (app_wdf_end),
        .app_wdf_mask_o            (app_wdf_mask),
        .app_wdf_rdy_i             (app_wdf_rdy),
        .app_rd_data_i             (app_rd_data),
        .app_rd_data_valid_i       (app_rd_data_valid)
    );

    // USB tri-state IO buffers
    wire usb_dp_o, usb_dm_o, usb_oe;
    assign usb_dp = usb_oe ? usb_dp_o : 1'bz;
    assign usb_dm = usb_oe ? usb_dm_o : 1'bz;

    // =========================================================================
    // 4. RISC-V Linux SoC Core (60 MHz, 8 KiB I$ + 8 KiB D$ + USB CDC-ECM NIC)
    // =========================================================================
    riscv_linux_soc #(
        .SYS_CLK_FREQ    (60_000_000),
        .UART_BAUD_RATE  (115200),
        .CLINT_MTIME_DIV (60),
        .SIM_MODE        (1'b0),
        .BOOTROM_HEX     ("firmware/bootrom/bootrom.hex"),
        .RESET_VECTOR    (32'h0000_0000)
    ) u_soc (
        .clk               (soc_clk),
        .rst               (soc_rst),

        .ddr_wb_cyc_o      (ddr_wb_cyc),
        .ddr_wb_stb_o      (ddr_wb_stb),
        .ddr_wb_we_o       (ddr_wb_we),
        .ddr_wb_adr_o      (ddr_wb_adr),
        .ddr_wb_dat_o      (ddr_wb_dat_mosi),
        .ddr_wb_sel_o      (ddr_wb_sel),
        .ddr_wb_dat_i      (ddr_wb_dat_miso),
        .ddr_wb_ack_i      (ddr_wb_ack),
        .ddr3_calib_done_i (calib_sync[1]),

        .uart_tx_o         (uart_tx),
        .uart_rx_i         (uart_rx),

        .flash_cs_n_o      (flash_cs_n),
        .flash_sck_o       (flash_sck),
        .flash_mosi_o      (flash_mosi),
        .flash_miso_i      (flash_miso),

        .gd32_spi_cs_n_o   (gd32_spi_cs_n),
        .gd32_spi_sck_o    (gd32_spi_sck),
        .gd32_spi_mosi_o   (gd32_spi_mosi),
        .gd32_spi_miso_i   (gd32_spi_miso),
        .gd32_ready_i      (gd32_ready),
        .gd32_irq_i        (gd32_irq),

        .key_n_i           (key_n),
        .led_n_o           (led_n),

        .usb_clk           (usb_clk),
        .usb_rst           (usb_rst),
        .usb_dp_i          (usb_dp),
        .usb_dm_i          (usb_dm),
        .usb_dp_o          (usb_dp_o),
        .usb_dm_o          (usb_dm_o),
        .usb_oe_o          (usb_oe),
        .usb_dp_pull_o     (usb_dp_pull)
    );

endmodule
