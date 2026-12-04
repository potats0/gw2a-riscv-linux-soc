// =============================================================================
// USB 1.1 Full-Speed CDC-ECM Virtual Ethernet Device Controller
// For 立创·逻辑派 FPGA-G1 (Board Type-C USB2: M14=D+, M15=D-, L15=DP_PULL)
//
// Features:
//   - Hardware SIE + Full Auto-Enumeration EP0 (Linux mainline cdc_ether!)
//   - VID:PID = 1209:4731, Host MAC = 02:47:31:00:00:01, Dev MAC = 02:47:31:00:00:02
//   - EP1 IN (Interrupt 16B): CDC NETWORK_CONNECTION(1) carrier notification
//   - EP2 OUT/IN (Bulk 64B): Raw Ethernet frames (14..1536B) w/ ZLP framing
//   - 2 KiB Dual-Clock BSRAM RX buffer (+0x0800..+0x0FFF)
//   - 2 KiB Dual-Clock BSRAM TX buffer (+0x1000..+0x17FF)
//   - Wishbone B4 Slave (60 MHz soc_clk) <-> USB SIE (48 MHz clk_48m)
//
// MMIO Map (0xF104_0000, 8 KiB aperture, word adr[10:0]):
//   +0x000 CTRL     : [0] CONNECT (default 1), [1] IRQ_EN, [2] RX_ACK (W1P), [3] TX_START (W1P)
//   +0x004 STATUS   : [0] RX_READY, [1] TX_BUSY, [2] CONFIGURED (if1_alt==1),
//                     [3] CONNECT_STATE, [15:8] DEV_ADDR, [31:16] RX_LEN
//   +0x008 TX_LEN   : [11:0] Ethernet TX frame length (1..1536)
//   +0x00C IRQ_STAT : [0] RX_DONE, [1] TX_DONE, [2] CFG_CHG (W1C)
//   +0x010 DBG_CNT  : [15:0] setup_cnt, [31:16] token_cnt (48 MHz domain snapshot)
//   +0x0800..+0x0FFF: RX 2 KiB Frame Buffer (32-bit RO)
//   +0x1000..+0x17FF: TX 2 KiB Frame Buffer (32-bit R/W)
// =============================================================================
`timescale 1ns/1ps

module usb_cdc_ecm_dev #(
    parameter integer PHY_RESET_CYCLES = 480
)(
    // SoC Wishbone Clock Domain (60 MHz)
    input  wire        soc_clk,
    input  wire        soc_rst,

    input  wire        wb_cyc_i,
    input  wire        wb_stb_i,
    input  wire        wb_we_i,
    input  wire [10:0] wb_adr_i,
    input  wire [31:0] wb_dat_i,
    input  wire [3:0]  wb_sel_i,
    output reg  [31:0] wb_dat_o,
    output reg         wb_ack_o,
    output wire        irq_o,

    // USB 48.000 MHz Clock Domain
    input  wire        usb_clk,
    input  wire        usb_rst,

    input  wire        usb_dp_i,
    input  wire        usb_dm_i,
    output wire        usb_dp_o,
    output wire        usb_dm_o,
    output wire        usb_oe_o,
    output wire        usb_dp_pull_o
);

    // =========================================================================
    // 1. USB 1.1 Full-Speed Soft PHY Instance
    // =========================================================================
    wire       usb_bus_reset;
    wire       phy_rx_active;
    wire       phy_rx_valid;
    wire [7:0] phy_rx_data;
    wire       phy_rx_eop;
    wire       phy_rx_err;

    reg        phy_tx_valid;
    reg  [7:0] phy_tx_data;
    wire       phy_tx_ready;
    wire       phy_tx_busy;

    usb_fs_phy #(
        .RESET_CYCLES (PHY_RESET_CYCLES)
    ) u_phy (
        .clk_48m     (usb_clk),
        .rst         (usb_rst),
        .usb_dp_i    (usb_dp_i),
        .usb_dm_i    (usb_dm_i),
        .usb_dp_o    (usb_dp_o),
        .usb_dm_o    (usb_dm_o),
        .usb_oe_o    (usb_oe_o),
        .usb_reset_o (usb_bus_reset),
        .rx_active_o (phy_rx_active),
        .rx_valid_o  (phy_rx_valid),
        .rx_data_o   (phy_rx_data),
        .rx_eop_o    (phy_rx_eop),
        .rx_err_o    (phy_rx_err),
        .tx_valid_i  (phy_tx_valid),
        .tx_data_i   (phy_tx_data),
        .tx_ready_o  (phy_tx_ready),
        .tx_busy_o   (phy_tx_busy)
    );

    // =========================================================================
    // 2. Dual-Clock 2 KiB RX & TX Frame Buffers (BSRAM-friendly byte-lanes)
    // =========================================================================
    // RX Buffer: USB (48 MHz) writes bytes -> SoC (60 MHz) reads 32-bit words
    (* no_rw_check, ram_style = "block" *) reg [7:0] rx_b0 [0:511];
    (* no_rw_check, ram_style = "block" *) reg [7:0] rx_b1 [0:511];
    (* no_rw_check, ram_style = "block" *) reg [7:0] rx_b2 [0:511];
    (* no_rw_check, ram_style = "block" *) reg [7:0] rx_b3 [0:511];

    reg        rx_mem_we;
    reg [10:0] rx_mem_waddr;
    reg [7:0]  rx_mem_wdata;

    always @(posedge usb_clk) begin
        if (rx_mem_we) begin
            case (rx_mem_waddr[1:0])
                2'd0: rx_b0[rx_mem_waddr[10:2]] <= rx_mem_wdata;
                2'd1: rx_b1[rx_mem_waddr[10:2]] <= rx_mem_wdata;
                2'd2: rx_b2[rx_mem_waddr[10:2]] <= rx_mem_wdata;
                2'd3: rx_b3[rx_mem_waddr[10:2]] <= rx_mem_wdata;
            endcase
        end
    end

    reg [7:0] rx_r0, rx_r1, rx_r2, rx_r3;
    always @(posedge soc_clk) begin
        rx_r0 <= rx_b0[wb_adr_i[8:0]];
        rx_r1 <= rx_b1[wb_adr_i[8:0]];
        rx_r2 <= rx_b2[wb_adr_i[8:0]];
        rx_r3 <= rx_b3[wb_adr_i[8:0]];
    end

    // TX Buffer: SoC (60 MHz) writes 32-bit words (WO) -> USB (48 MHz) reads bytes (RO) -> pure SDPB!
    (* no_rw_check, ram_style = "block" *) reg [7:0] tx_b0 [0:511];
    (* no_rw_check, ram_style = "block" *) reg [7:0] tx_b1 [0:511];
    (* no_rw_check, ram_style = "block" *) reg [7:0] tx_b2 [0:511];
    (* no_rw_check, ram_style = "block" *) reg [7:0] tx_b3 [0:511];

    wire wb_req    = wb_cyc_i && wb_stb_i && !wb_ack_o;
    wire sel_regs  = (wb_adr_i[10:9] == 2'b00);
    wire sel_rxbuf = (wb_adr_i[10:9] == 2'b01); // +0x0800..+0x0FFF
    wire sel_txbuf = (wb_adr_i[10:9] == 2'b10); // +0x1000..+0x17FF

    always @(posedge soc_clk) begin
        if (wb_req && wb_we_i && sel_txbuf) begin
            if (wb_sel_i[0]) tx_b0[wb_adr_i[8:0]] <= wb_dat_i[7:0];
            if (wb_sel_i[1]) tx_b1[wb_adr_i[8:0]] <= wb_dat_i[15:8];
            if (wb_sel_i[2]) tx_b2[wb_adr_i[8:0]] <= wb_dat_i[23:16];
            if (wb_sel_i[3]) tx_b3[wb_adr_i[8:0]] <= wb_dat_i[31:24];
        end
    end

    reg [10:0] tx_mem_raddr;
    reg [7:0]  tx_u0, tx_u1, tx_u2, tx_u3;
    reg [1:0]  tx_u_lane;
    always @(posedge usb_clk) begin
        tx_u0     <= tx_b0[tx_mem_raddr[10:2]];
        tx_u1     <= tx_b1[tx_mem_raddr[10:2]];
        tx_u2     <= tx_b2[tx_mem_raddr[10:2]];
        tx_u3     <= tx_b3[tx_mem_raddr[10:2]];
        tx_u_lane <= tx_mem_raddr[1:0];
    end

    wire [7:0] tx_mem_rdata =
        (tx_u_lane == 2'd0) ? tx_u0 :
        (tx_u_lane == 2'd1) ? tx_u1 :
        (tx_u_lane == 2'd2) ? tx_u2 : tx_u3;

    // =========================================================================
    // 3. Cross-Domain Handshake Registers (SoC 60 MHz <-> USB 48 MHz)
    // =========================================================================
    // SoC -> USB
    reg        soc_connect;
    reg        soc_irq_en;
    reg        soc_rx_ack_tog;
    reg        soc_tx_req_tog;
    reg [11:0] soc_tx_len;
    reg [2:0]  soc_irq_stat;

    // USB -> SoC
    reg        usb_rx_ready_tog;
    reg [11:0] usb_rx_frame_len;
    reg        usb_tx_done_tog;
    reg        usb_configured;   // cfg_val == 1 && if1_alt == 1
    reg [6:0]  usb_dev_addr;
    reg [15:0] usb_setup_cnt;
    reg [15:0] usb_token_cnt;

    // Synchronizers in SoC domain
    reg [2:0]  sync_rx_rdy_soc;
    reg [2:0]  sync_tx_done_soc;
    reg [2:0]  sync_cfg_soc;
    reg [6:0]  soc_addr_snap;
    reg [11:0] soc_rx_len_snap;

    wire soc_rx_ready = (sync_rx_rdy_soc[2] != soc_rx_ack_tog);
    wire soc_tx_busy  = (sync_tx_done_soc[2] != soc_tx_req_tog);
    wire soc_rx_edge  = (sync_rx_rdy_soc[2] != sync_rx_rdy_soc[1]);
    wire soc_tx_edge  = (sync_tx_done_soc[2] != sync_tx_done_soc[1]);
    wire soc_cfg_edge = (sync_cfg_soc[2] != sync_cfg_soc[1]);

    // Synchronizers in USB domain
    reg [2:0] sync_connect_usb;
    reg [2:0] sync_rx_ack_usb;
    reg [2:0] sync_tx_req_usb;

    assign usb_dp_pull_o = sync_connect_usb[2];
    assign irq_o         = soc_irq_en && (|soc_irq_stat);

    // =========================================================================
    // 4. SoC Wishbone Slave Interface (60 MHz)
    // =========================================================================
    reg wb_rd_wait;
    reg [1:0] wb_rd_sel;

    always @(posedge soc_clk) begin
        if (soc_rst) begin
            soc_connect      <= 1'b1; // Auto-connect on power-up so host enumerates immediately
            soc_irq_en       <= 1'b0;
            soc_rx_ack_tog   <= 1'b0;
            soc_tx_req_tog   <= 1'b0;
            soc_tx_len       <= 12'd0;
            soc_irq_stat     <= 3'b000;
            sync_rx_rdy_soc  <= 3'b000;
            sync_tx_done_soc <= 3'b000;
            sync_cfg_soc     <= 3'b000;
            soc_addr_snap    <= 7'd0;
            soc_rx_len_snap  <= 12'd0;
            wb_dat_o         <= 32'd0;
            wb_ack_o         <= 1'b0;
            wb_rd_wait       <= 1'b0;
            wb_rd_sel        <= 2'd0;
        end else begin
            sync_rx_rdy_soc  <= {sync_rx_rdy_soc[1:0], usb_rx_ready_tog};
            sync_tx_done_soc <= {sync_tx_done_soc[1:0], usb_tx_done_tog};
            sync_cfg_soc     <= {sync_cfg_soc[1:0], usb_configured};
            soc_addr_snap    <= usb_dev_addr;
            soc_rx_len_snap  <= usb_rx_frame_len;

            if (soc_rx_edge)  soc_irq_stat[0] <= 1'b1;
            if (soc_tx_edge)  soc_irq_stat[1] <= 1'b1;
            if (soc_cfg_edge) soc_irq_stat[2] <= 1'b1;

            wb_ack_o <= 1'b0;

            if (wb_rd_wait) begin
                wb_rd_wait <= 1'b0;
                wb_ack_o   <= 1'b1;
                wb_dat_o   <= {rx_r3, rx_r2, rx_r1, rx_r0};
            end else if (wb_req) begin
                if (sel_rxbuf) begin
                    // 1-cycle BSRAM read latency
                    wb_rd_wait <= 1'b1;
                end else if (sel_txbuf) begin
                    wb_ack_o <= 1'b1;
                    wb_dat_o <= 32'd0;
                end else if (sel_regs) begin
                    wb_ack_o <= 1'b1;
                    if (wb_we_i) begin
                        case (wb_adr_i[3:0])
                            4'h0: begin // CTRL
                                soc_connect <= wb_dat_i[0];
                                soc_irq_en  <= wb_dat_i[1];
                                if (wb_dat_i[2] && soc_rx_ready)
                                    soc_rx_ack_tog <= sync_rx_rdy_soc[2];
                                if (wb_dat_i[3] && !soc_tx_busy && (soc_tx_len != 12'd0))
                                    soc_tx_req_tog <= ~soc_tx_req_tog;
                            end
                            4'h2: begin // TX_LEN (+0x008)
                                soc_tx_len <= wb_dat_i[11:0];
                            end
                            4'h3: begin // IRQ_STAT (+0x00C, W1C)
                                soc_irq_stat <= soc_irq_stat & ~wb_dat_i[2:0];
                            end
                            default: ;
                        endcase
                    end else begin
                        case (wb_adr_i[3:0])
                            4'h0: wb_dat_o <= {30'd0, soc_irq_en, soc_connect};
                            4'h1: wb_dat_o <= {4'd0, soc_rx_len_snap, 1'b0, soc_addr_snap,
                                               4'd0, soc_connect, sync_cfg_soc[2], soc_tx_busy, soc_rx_ready};
                            4'h2: wb_dat_o <= {20'd0, soc_tx_len};
                            4'h3: wb_dat_o <= {29'd0, soc_irq_stat};
                            4'h4: wb_dat_o <= {usb_token_cnt, usb_setup_cnt};
                            default: wb_dat_o <= 32'd0;
                        endcase
                    end
                end else begin
                    wb_ack_o <= 1'b1;
                    wb_dat_o <= 32'd0;
                end
            end
        end
    end

    // =========================================================================
    // 5. USB CRC5 / CRC16 Combinational Byte-Update Helpers (LSB-First)
    // =========================================================================
    function [4:0] crc5_byte;
        input [4:0] crc_in;
        input [7:0] data_in;
        integer i;
        reg [4:0] c;
        reg fb;
        begin
            c = crc_in;
            for (i = 0; i < 8; i = i + 1) begin
                fb = c[0] ^ data_in[i];
                c  = {1'b0, c[4:1]} ^ (fb ? 5'h14 : 5'h00);
            end
            crc5_byte = c;
        end
    endfunction

    function [15:0] crc16_byte;
        input [15:0] crc_in;
        input [7:0]  data_in;
        integer i;
        reg [15:0] c;
        reg fb;
        begin
            c = crc_in;
            for (i = 0; i < 8; i = i + 1) begin
                fb = c[0] ^ data_in[i];
                c  = {1'b0, c[15:1]} ^ (fb ? 16'hA001 : 16'h0000);
            end
            crc16_byte = c;
        end
    endfunction

    // =========================================================================
    // 6. Constant Descriptor ROM (178 bytes: Dev + Config(80B) + Strings 0..4)
    // =========================================================================
    function [7:0] desc_rom;
        input [7:0] addr;
        begin
            case (addr)
                // --- Device Descriptor (18 bytes, addr 0..17) ---
                8'd0:  desc_rom = 8'h12; // bLength = 18
                8'd1:  desc_rom = 8'h01; // bDescriptorType = DEVICE
                8'd2:  desc_rom = 8'h10; // bcdUSB = 0x0110 (USB 1.1)
                8'd3:  desc_rom = 8'h01;
                8'd4:  desc_rom = 8'h02; // bDeviceClass = CDC
                8'd5:  desc_rom = 8'h00; // bDeviceSubClass
                8'd6:  desc_rom = 8'h00; // bDeviceProtocol
                8'd7:  desc_rom = 8'h40; // bMaxPacketSize0 = 64
                8'd8:  desc_rom = 8'h09; // idVendor = 0x1209
                8'd9:  desc_rom = 8'h12;
                8'd10: desc_rom = 8'h31; // idProduct = 0x4731 ("G1")
                8'd11: desc_rom = 8'h47;
                8'd12: desc_rom = 8'h00; // bcdDevice = 0x0100
                8'd13: desc_rom = 8'h01;
                8'd14: desc_rom = 8'h01; // iManufacturer = 1
                8'd15: desc_rom = 8'h02; // iProduct = 2
                8'd16: desc_rom = 8'h03; // iSerialNumber = 3
                8'd17: desc_rom = 8'h01; // bNumConfigurations = 1

                // --- Configuration Descriptor (80 bytes, addr 18..97) ---
                // Config Header (9 bytes)
                8'd18: desc_rom = 8'h09;
                8'd19: desc_rom = 8'h02; // CONFIGURATION
                8'd20: desc_rom = 8'h50; // wTotalLength = 80 (0x0050)
                8'd21: desc_rom = 8'h00;
                8'd22: desc_rom = 8'h02; // bNumInterfaces = 2
                8'd23: desc_rom = 8'h01; // bConfigurationValue = 1
                8'd24: desc_rom = 8'h00; // iConfiguration
                8'd25: desc_rom = 8'h80; // bmAttributes (Bus Powered)
                8'd26: desc_rom = 8'hFA; // bMaxPower = 500 mA

                // Interface 0: CDC Control (ECM, 9 bytes)
                8'd27: desc_rom = 8'h09;
                8'd28: desc_rom = 8'h04; // INTERFACE
                8'd29: desc_rom = 8'h00; // bInterfaceNumber = 0
                8'd30: desc_rom = 8'h00; // bAlternateSetting = 0
                8'd31: desc_rom = 8'h01; // bNumEndpoints = 1 (EP1 IN Interrupt)
                8'd32: desc_rom = 8'h02; // bInterfaceClass = CDC
                8'd33: desc_rom = 8'h06; // bInterfaceSubClass = ECM
                8'd34: desc_rom = 8'h00; // bInterfaceProtocol = 0
                8'd35: desc_rom = 8'h00;

                // CDC Header Functional Descriptor (5 bytes)
                8'd36: desc_rom = 8'h05;
                8'd37: desc_rom = 8'h24; // CS_INTERFACE
                8'd38: desc_rom = 8'h00; // Header
                8'd39: desc_rom = 8'h10; // bcdCDC = 1.10
                8'd40: desc_rom = 8'h01;

                // CDC Union Functional Descriptor (5 bytes)
                8'd41: desc_rom = 8'h05;
                8'd42: desc_rom = 8'h24; // CS_INTERFACE
                8'd43: desc_rom = 8'h06; // Union
                8'd44: desc_rom = 8'h00; // bControlInterface = 0
                8'd45: desc_rom = 8'h01; // bSubordinateInterface0 = 1

                // CDC Ethernet Networking Functional Descriptor (13 bytes)
                8'd46: desc_rom = 8'h0D;
                8'd47: desc_rom = 8'h24; // CS_INTERFACE
                8'd48: desc_rom = 8'h0F; // Ethernet Networking
                8'd49: desc_rom = 8'h04; // iMACAddress = String 4 ("024731000001")
                8'd50: desc_rom = 8'h00; // bmEthernetStatistics[0..3]
                8'd51: desc_rom = 8'h00;
                8'd52: desc_rom = 8'h00;
                8'd53: desc_rom = 8'h00;
                8'd54: desc_rom = 8'hEA; // wMaxSegmentSize = 1514 (0x05EA)
                8'd55: desc_rom = 8'h05;
                8'd56: desc_rom = 8'h00; // wNumberMCFilters
                8'd57: desc_rom = 8'h00;
                8'd58: desc_rom = 8'h00; // bNumberPowerFilters

                // Endpoint 1 IN: Interrupt Notification (7 bytes)
                8'd59: desc_rom = 8'h07;
                8'd60: desc_rom = 8'h05; // ENDPOINT
                8'd61: desc_rom = 8'h81; // EP1 IN
                8'd62: desc_rom = 8'h03; // Interrupt
                8'd63: desc_rom = 8'h10; // wMaxPacketSize = 16
                8'd64: desc_rom = 8'h00;
                8'd65: desc_rom = 8'h20; // bInterval = 32 ms

                // Interface 1 Alt 0: CDC Data Inactive (9 bytes, 0 endpoints)
                8'd66: desc_rom = 8'h09;
                8'd67: desc_rom = 8'h04; // INTERFACE
                8'd68: desc_rom = 8'h01; // bInterfaceNumber = 1
                8'd69: desc_rom = 8'h00; // bAlternateSetting = 0
                8'd70: desc_rom = 8'h00; // bNumEndpoints = 0
                8'd71: desc_rom = 8'h0A; // bInterfaceClass = CDC Data
                8'd72: desc_rom = 8'h00;
                8'd73: desc_rom = 8'h00;
                8'd74: desc_rom = 8'h00;

                // Interface 1 Alt 1: CDC Data Active (9 bytes, 2 bulk endpoints)
                8'd75: desc_rom = 8'h09;
                8'd76: desc_rom = 8'h04; // INTERFACE
                8'd77: desc_rom = 8'h01; // bInterfaceNumber = 1
                8'd78: desc_rom = 8'h01; // bAlternateSetting = 1
                8'd79: desc_rom = 8'h02; // bNumEndpoints = 2
                8'd80: desc_rom = 8'h0A; // bInterfaceClass = CDC Data
                8'd81: desc_rom = 8'h00;
                8'd82: desc_rom = 8'h00;
                8'd83: desc_rom = 8'h00;

                // Endpoint 2 OUT: Bulk RX (7 bytes)
                8'd84: desc_rom = 8'h07;
                8'd85: desc_rom = 8'h05; // ENDPOINT
                8'd86: desc_rom = 8'h02; // EP2 OUT
                8'd87: desc_rom = 8'h02; // Bulk
                8'd88: desc_rom = 8'h40; // wMaxPacketSize = 64
                8'd89: desc_rom = 8'h00;
                8'd90: desc_rom = 8'h00;

                // Endpoint 2 IN: Bulk TX (7 bytes)
                8'd91: desc_rom = 8'h07;
                8'd92: desc_rom = 8'h05; // ENDPOINT
                8'd93: desc_rom = 8'h82; // EP2 IN
                8'd94: desc_rom = 8'h02; // Bulk
                8'd95: desc_rom = 8'h40; // wMaxPacketSize = 64
                8'd96: desc_rom = 8'h00;
                8'd97: desc_rom = 8'h00;

                // --- String 0: LangID US English (4 bytes, addr 98..101) ---
                8'd98:  desc_rom = 8'h04;
                8'd99:  desc_rom = 8'h03;
                8'd100: desc_rom = 8'h09;
                8'd101: desc_rom = 8'h04;

                // --- String 1: "Lichuang" (18 bytes, addr 102..119) ---
                8'd102: desc_rom = 8'h12; 8'd103: desc_rom = 8'h03;
                8'd104: desc_rom = "L";   8'd105: desc_rom = 8'h00;
                8'd106: desc_rom = "i";   8'd107: desc_rom = 8'h00;
                8'd108: desc_rom = "c";   8'd109: desc_rom = 8'h00;
                8'd110: desc_rom = "h";   8'd111: desc_rom = 8'h00;
                8'd112: desc_rom = "u";   8'd113: desc_rom = 8'h00;
                8'd114: desc_rom = "a";   8'd115: desc_rom = 8'h00;
                8'd116: desc_rom = "n";   8'd117: desc_rom = 8'h00;
                8'd118: desc_rom = "g";   8'd119: desc_rom = 8'h00;

                // --- String 2: "G1-USB-NIC" (22 bytes, addr 120..141) ---
                8'd120: desc_rom = 8'h16; 8'd121: desc_rom = 8'h03;
                8'd122: desc_rom = "G";   8'd123: desc_rom = 8'h00;
                8'd124: desc_rom = "1";   8'd125: desc_rom = 8'h00;
                8'd126: desc_rom = "-";   8'd127: desc_rom = 8'h00;
                8'd128: desc_rom = "U";   8'd129: desc_rom = 8'h00;
                8'd130: desc_rom = "S";   8'd131: desc_rom = 8'h00;
                8'd132: desc_rom = "B";   8'd133: desc_rom = 8'h00;
                8'd134: desc_rom = "-";   8'd135: desc_rom = 8'h00;
                8'd136: desc_rom = "N";   8'd137: desc_rom = 8'h00;
                8'd138: desc_rom = "I";   8'd139: desc_rom = 8'h00;
                8'd140: desc_rom = "C";   8'd141: desc_rom = 8'h00;

                // --- String 3: "0001" (10 bytes, addr 142..151) ---
                8'd142: desc_rom = 8'h0A; 8'd143: desc_rom = 8'h03;
                8'd144: desc_rom = "0";   8'd145: desc_rom = 8'h00;
                8'd146: desc_rom = "0";   8'd147: desc_rom = 8'h00;
                8'd148: desc_rom = "0";   8'd149: desc_rom = 8'h00;
                8'd150: desc_rom = "1";   8'd151: desc_rom = 8'h00;

                // --- String 4: Host MAC "024731000001" (26 bytes, addr 152..177) ---
                8'd152: desc_rom = 8'h1A; 8'd153: desc_rom = 8'h03;
                8'd154: desc_rom = "0";   8'd155: desc_rom = 8'h00;
                8'd156: desc_rom = "2";   8'd157: desc_rom = 8'h00;
                8'd158: desc_rom = "4";   8'd159: desc_rom = 8'h00;
                8'd160: desc_rom = "7";   8'd161: desc_rom = 8'h00;
                8'd162: desc_rom = "3";   8'd163: desc_rom = 8'h00;
                8'd164: desc_rom = "1";   8'd165: desc_rom = 8'h00;
                8'd166: desc_rom = "0";   8'd167: desc_rom = 8'h00;
                8'd168: desc_rom = "0";   8'd169: desc_rom = 8'h00;
                8'd170: desc_rom = "0";   8'd171: desc_rom = 8'h00;
                8'd172: desc_rom = "0";   8'd173: desc_rom = 8'h00;
                8'd174: desc_rom = "0";   8'd175: desc_rom = 8'h00;
                8'd176: desc_rom = "1";   8'd177: desc_rom = 8'h00;

                default: desc_rom = 8'h00;
            endcase
        end
    endfunction

    // =========================================================================
    // 7. USB Serial Interface Engine (SIE) & CDC-ECM Protocol FSM (48 MHz)
    // =========================================================================
    localparam [3:0] PID_OUT   = 4'b0001;
    localparam [3:0] PID_IN    = 4'b1001;
    localparam [3:0] PID_SOF   = 4'b0101;
    localparam [3:0] PID_SETUP = 4'b1101;
    localparam [3:0] PID_DATA0 = 4'b0011;
    localparam [3:0] PID_DATA1 = 4'b1011;
    localparam [3:0] PID_ACK   = 4'b0010;
    localparam [3:0] PID_NAK   = 4'b1010;
    localparam [3:0] PID_STALL = 4'b1110;

    localparam [3:0] S_IDLE        = 4'd0;
    localparam [3:0] S_RX_TOK1     = 4'd1;
    localparam [3:0] S_RX_TOK2     = 4'd2;
    localparam [3:0] S_RX_TOK_EOP  = 4'd3;
    localparam [3:0] S_WAIT_DATA   = 4'd4;
    localparam [3:0] S_RX_DATA     = 4'd5;
    localparam [3:0] S_TURNAROUND  = 4'd6;
    localparam [3:0] S_TX_HS       = 4'd7;  // Send ACK / NAK / STALL
    localparam [3:0] S_TX_DATA_PID = 4'd8;
    localparam [3:0] S_TX_DATA_PAY = 4'd9;
    localparam [3:0] S_TX_DATA_C0  = 4'd10;
    localparam [3:0] S_TX_DATA_C1  = 4'd11;
    localparam [3:0] S_TX_WAIT_END = 4'd12;
    localparam [3:0] S_WAIT_ACK    = 4'd13;

    reg [3:0]  sie_state;
    reg [3:0]  turn_cnt;
    reg [7:0]  wait_timeout;

    // Decoded token state
    reg [3:0]  tok_pid;
    reg [7:0]  tok_b0;
    reg [6:0]  tok_addr;
    reg [3:0]  tok_ep;
    reg [4:0]  tok_crc5;

    // Received data packet state
    reg [3:0]  rx_pkt_pid;
    reg [15:0] rx_crc16;
    reg [6:0]  rx_pkt_bytes; // total bytes received including 2 CRC bytes
    reg [7:0]  rx_pipe0, rx_pipe1;
    reg [7:0]  setup_buf [0:7];

    // Response plan
    reg [3:0]  rsp_mode; // 0=none, 1=HS, 2=EP0_IN, 3=EP1_IN, 4=EP2_IN
    reg [7:0]  rsp_hs_pid;
    reg [7:0]  tx_pid_byte;
    reg [6:0]  tx_pkt_rem; // bytes left to transmit in current USB packet (0..64)
    reg [15:0] tx_crc16;
    reg [2:0]  tx_src_sel; // 0=ROM, 1=SINGLE_BYTE, 2=EP1_NOTIFY, 3=TX_BSRAM
    reg [7:0]  tx_single_byte;
    reg [2:0]  ep1_idx;

    // USB Device & Endpoint states
    reg [6:0]  pending_addr;
    reg        set_addr_pending;
    reg [7:0]  cfg_val;
    reg        if1_alt;

    // EP0 control transfer state
    reg [7:0]  ep0_rom_ptr;
    reg [7:0]  ep0_rem;
    reg        ep0_need_zlp;
    reg        ep0_stall;
    reg        ep0_tog;
    reg [1:0]  ep0_src;     // 0=ROM, 1=SINGLE_BYTE (GET_CONFIG/IF/STATUS), 2=ZERO
    reg [7:0]  ep0_val0;
    reg [6:0]  ep0_last_sent;

    // EP1 Interrupt IN (send NETWORK_CONNECTION=1 once after configured)
    reg        ep1_notify_pending;
    reg        ep1_tog;

    // EP2 Bulk OUT (RX Ethernet frame assembly)
    reg        ep2_out_tog;
    reg [11:0] rx_cur_len;       // committed bytes in current Ethernet frame
    reg [11:0] rx_pkt_start_len; // rollback pointer if CRC fails
    wire       usb_rx_busy_soc = (usb_rx_ready_tog != sync_rx_ack_usb[2]);

    // EP2 Bulk IN (TX Ethernet frame segmentation)
    reg        ep2_in_tog;
    reg        tx_active;
    reg [11:0] tx_frame_pos;
    reg [11:0] tx_frame_rem;
    reg        tx_need_zlp;
    reg [6:0]  tx_last_chunk;
    reg        tx_last_was_zlp;
    wire       usb_tx_new_req = (sync_tx_req_usb[2] != usb_tx_done_tog);

    // Helper: EP1 8-byte CDC NETWORK_CONNECTION(connected=1) notification
    function [7:0] ep1_notify_byte;
        input [2:0] idx;
        begin
            case (idx)
                3'd0: ep1_notify_byte = 8'hA1; // bmRequestType
                3'd1: ep1_notify_byte = 8'h00; // bNotification = NETWORK_CONNECTION
                3'd2: ep1_notify_byte = 8'h01; // wValue = 1 (Connected)
                3'd3: ep1_notify_byte = 8'h00;
                3'd4: ep1_notify_byte = 8'h00; // wIndex = Interface 0
                3'd5: ep1_notify_byte = 8'h00;
                3'd6: ep1_notify_byte = 8'h00; // wLength = 0
                3'd7: ep1_notify_byte = 8'h00;
            endcase
        end
    endfunction

    // Combinational Setup decoder signals
    wire [7:0] su_bmReqType = setup_buf[0];
    wire [7:0] su_bRequest  = setup_buf[1];
    wire [15:0] su_wValue   = {setup_buf[3], setup_buf[2]};
    wire [15:0] su_wIndex   = {setup_buf[5], setup_buf[4]};
    wire [15:0] su_wLength  = {setup_buf[7], setup_buf[6]};

    reg [7:0] dec_rom_base;
    reg [7:0] dec_desc_len;
    reg       dec_valid_desc;

    always @(*) begin
        dec_rom_base   = 8'd0;
        dec_desc_len   = 8'd0;
        dec_valid_desc = 1'b0;
        case (su_wValue[15:8])
            8'h01: begin // DEVICE
                dec_rom_base   = 8'd0;
                dec_desc_len   = 8'd18;
                dec_valid_desc = 1'b1;
            end
            8'h02: begin // CONFIGURATION
                dec_rom_base   = 8'd18;
                dec_desc_len   = 8'd80;
                dec_valid_desc = 1'b1;
            end
            8'h03: begin // STRING
                case (su_wValue[7:0])
                    8'd0: begin dec_rom_base = 8'd98;  dec_desc_len = 8'd4;  dec_valid_desc = 1'b1; end
                    8'd1: begin dec_rom_base = 8'd102; dec_desc_len = 8'd18; dec_valid_desc = 1'b1; end
                    8'd2: begin dec_rom_base = 8'd120; dec_desc_len = 8'd22; dec_valid_desc = 1'b1; end
                    8'd3: begin dec_rom_base = 8'd142; dec_desc_len = 8'd10; dec_valid_desc = 1'b1; end
                    8'd4: begin dec_rom_base = 8'd152; dec_desc_len = 8'd26; dec_valid_desc = 1'b1; end
                    default: dec_valid_desc = 1'b0;
                endcase
            end
            default: dec_valid_desc = 1'b0;
        endcase
    end

    // Next byte to feed into PHY during S_TX_DATA_PAY
    reg [7:0] cur_tx_byte;
    always @(*) begin
        case (tx_src_sel)
            3'd0: cur_tx_byte = desc_rom(ep0_rom_ptr);
            3'd1: cur_tx_byte = tx_single_byte;
            3'd2: cur_tx_byte = ep1_notify_byte(ep1_idx);
            3'd3: cur_tx_byte = tx_mem_rdata;
            default: cur_tx_byte = 8'h00;
        endcase
    end

    // Main 48 MHz SIE FSM
    always @(posedge usb_clk) begin
        if (usb_rst) begin
            sync_connect_usb   <= 3'b111;
            sync_rx_ack_usb    <= 3'b000;
            sync_tx_req_usb    <= 3'b000;
            usb_rx_ready_tog   <= 1'b0;
            usb_rx_frame_len   <= 12'd0;
            usb_tx_done_tog    <= 1'b0;
            usb_configured     <= 1'b0;
            usb_dev_addr       <= 7'd0;
            usb_setup_cnt      <= 16'd0;
            usb_token_cnt      <= 16'd0;

            sie_state          <= S_IDLE;
            turn_cnt           <= 4'd0;
            wait_timeout       <= 8'd0;
            phy_tx_valid       <= 1'b0;
            phy_tx_data        <= 8'd0;
            rx_mem_we          <= 1'b0;
            rx_mem_waddr       <= 11'd0;
            rx_mem_wdata       <= 8'd0;
            tx_mem_raddr       <= 11'd0;

            pending_addr       <= 7'd0;
            set_addr_pending   <= 1'b0;
            cfg_val            <= 8'd0;
            if1_alt            <= 1'b0;
            ep0_rom_ptr        <= 8'd0;
            ep0_rem            <= 8'd0;
            ep0_need_zlp       <= 1'b0;
            ep0_stall          <= 1'b0;
            ep0_tog            <= 1'b1;
            ep0_src            <= 2'd0;
            ep0_val0           <= 8'd0;
            ep0_last_sent      <= 7'd0;

            ep1_notify_pending <= 1'b0;
            ep1_tog            <= 1'b0;
            ep2_out_tog        <= 1'b0;
            rx_cur_len         <= 12'd0;
            rx_pkt_start_len   <= 12'd0;

            ep2_in_tog         <= 1'b0;
            tx_active          <= 1'b0;
            tx_frame_pos       <= 12'd0;
            tx_frame_rem       <= 12'd0;
            tx_need_zlp        <= 1'b0;
            tx_last_chunk      <= 7'd0;
            tx_last_was_zlp    <= 1'b0;
        end else begin
            sync_connect_usb <= {sync_connect_usb[1:0], soc_connect};
            sync_rx_ack_usb  <= {sync_rx_ack_usb[1:0], soc_rx_ack_tog};
            sync_tx_req_usb  <= {sync_tx_req_usb[1:0], soc_tx_req_tog};

            rx_mem_we <= 1'b0;

            // Load new TX frame request from SoC when idle
            if (!tx_active && usb_tx_new_req) begin
                tx_active    <= 1'b1;
                tx_frame_pos <= 12'd0;
                tx_frame_rem <= soc_tx_len;
                tx_need_zlp  <= 1'b0;
            end

            // USB Bus Reset clears protocol state (keeps CDC toggles coherent)
            if (usb_bus_reset) begin
                sie_state          <= S_IDLE;
                phy_tx_valid       <= 1'b0;
                usb_dev_addr       <= 7'd0;
                pending_addr       <= 7'd0;
                set_addr_pending   <= 1'b0;
                cfg_val            <= 8'd0;
                if1_alt            <= 1'b0;
                usb_configured     <= 1'b0;
                ep0_stall          <= 1'b0;
                ep0_rem            <= 8'd0;
                ep0_need_zlp       <= 1'b0;
                ep1_notify_pending <= 1'b0;
                ep1_tog            <= 1'b0;
                ep2_out_tog        <= 1'b0;
                ep2_in_tog         <= 1'b0;
                rx_cur_len         <= 12'd0;
            end else begin
                case (sie_state)
                    // ---------------------------------------------------------
                    // Wait for Token PID (OUT / IN / SETUP)
                    // ---------------------------------------------------------
                    S_IDLE: begin
                        phy_tx_valid <= 1'b0;
                        if (phy_rx_valid) begin
                            // Check valid PID complement: upper nibble == ~lower nibble
                            if (phy_rx_data[7:4] == ~phy_rx_data[3:0]) begin
                                tok_pid <= phy_rx_data[3:0];
                                if (phy_rx_data[3:0] == PID_OUT ||
                                    phy_rx_data[3:0] == PID_IN  ||
                                    phy_rx_data[3:0] == PID_SETUP) begin
                                    tok_crc5  <= 5'h1F;
                                    sie_state <= S_RX_TOK1;
                                end
                            end
                        end
                    end

                    S_RX_TOK1: begin
                        if (phy_rx_err || phy_rx_eop) begin
                            sie_state <= S_IDLE;
                        end else if (phy_rx_valid) begin
                            tok_b0    <= phy_rx_data;
                            tok_crc5  <= crc5_byte(5'h1F, phy_rx_data);
                            sie_state <= S_RX_TOK2;
                        end
                    end

                    S_RX_TOK2: begin
                        if (phy_rx_err || phy_rx_eop) begin
                            sie_state <= S_IDLE;
                        end else if (phy_rx_valid) begin
                            tok_addr  <= tok_b0[6:0];
                            tok_ep    <= {phy_rx_data[2:0], tok_b0[7]};
                            tok_crc5  <= crc5_byte(tok_crc5, phy_rx_data);
                            sie_state <= S_RX_TOK_EOP;
                        end
                    end

                    S_RX_TOK_EOP: begin
                        if (phy_rx_err || phy_rx_valid) begin
                            sie_state <= S_IDLE;
                        end else if (phy_rx_eop) begin
                            if (tok_crc5 == 5'h06 && tok_addr == usb_dev_addr) begin
                                usb_token_cnt <= usb_token_cnt + 16'd1;

                                if (tok_pid == PID_SETUP || tok_pid == PID_OUT) begin
                                    // Expect DATA0/DATA1 packet next
                                    wait_timeout <= 8'd200;
                                    sie_state    <= S_WAIT_DATA;
                                end else if (tok_pid == PID_IN) begin
                                    // Prepare IN response after short turnaround
                                    turn_cnt  <= 4'd4;
                                    sie_state <= S_TURNAROUND;

                                    if (tok_ep == 4'd0) begin
                                        // EP0 Control IN
                                        if (ep0_stall) begin
                                            rsp_mode   <= 4'd1;
                                            rsp_hs_pid <= {~PID_STALL, PID_STALL};
                                        end else begin
                                            rsp_mode    <= 4'd2;
                                            tx_pid_byte <= ep0_tog ? {~PID_DATA1, PID_DATA1} : {~PID_DATA0, PID_DATA0};
                                            if (ep0_rem >= 8'd64) begin
                                                tx_pkt_rem    <= 7'd64;
                                                ep0_last_sent <= 7'd64;
                                            end else begin
                                                tx_pkt_rem    <= ep0_rem[6:0];
                                                ep0_last_sent <= ep0_rem[6:0];
                                            end
                                            tx_src_sel     <= (ep0_src == 2'd0) ? 3'd0 : 3'd1;
                                            tx_single_byte <= ep0_val0;
                                        end
                                    end else if (tok_ep == 4'd1) begin
                                        // EP1 Interrupt IN: send NETWORK_CONNECTION(1) once
                                        if (usb_configured && ep1_notify_pending) begin
                                            rsp_mode    <= 4'd3;
                                            tx_pid_byte <= ep1_tog ? {~PID_DATA1, PID_DATA1} : {~PID_DATA0, PID_DATA0};
                                            tx_pkt_rem  <= 7'd8;
                                            tx_src_sel  <= 3'd2;
                                            ep1_idx     <= 3'd0;
                                        end else begin
                                            rsp_mode   <= 4'd1;
                                            rsp_hs_pid <= {~PID_NAK, PID_NAK};
                                        end
                                    end else if (tok_ep == 4'd2) begin
                                        // EP2 Bulk IN: Ethernet TX frame
                                        if (usb_configured && tx_active) begin
                                            rsp_mode     <= 4'd4;
                                            tx_pid_byte  <= ep2_in_tog ? {~PID_DATA1, PID_DATA1} : {~PID_DATA0, PID_DATA0};
                                            tx_src_sel   <= 3'd3;
                                            tx_mem_raddr <= tx_frame_pos[10:0];
                                            if (tx_need_zlp) begin
                                                tx_pkt_rem      <= 7'd0;
                                                tx_last_chunk   <= 7'd0;
                                                tx_last_was_zlp <= 1'b1;
                                            end else if (tx_frame_rem >= 12'd64) begin
                                                tx_pkt_rem      <= 7'd64;
                                                tx_last_chunk   <= 7'd64;
                                                tx_last_was_zlp <= 1'b0;
                                            end else begin
                                                tx_pkt_rem      <= tx_frame_rem[6:0];
                                                tx_last_chunk   <= tx_frame_rem[6:0];
                                                tx_last_was_zlp <= 1'b0;
                                            end
                                        end else begin
                                            rsp_mode   <= 4'd1;
                                            rsp_hs_pid <= {~PID_NAK, PID_NAK};
                                        end
                                    end else begin
                                        rsp_mode   <= 4'd1;
                                        rsp_hs_pid <= {~PID_STALL, PID_STALL};
                                    end
                                end
                            end else begin
                                sie_state <= S_IDLE;
                            end
                        end
                    end

                    // ---------------------------------------------------------
                    // Wait for DATA0 / DATA1 PID after SETUP or OUT token
                    // ---------------------------------------------------------
                    S_WAIT_DATA: begin
                        if (phy_rx_valid) begin
                            if (phy_rx_data[7:4] == ~phy_rx_data[3:0] &&
                                (phy_rx_data[3:0] == PID_DATA0 || phy_rx_data[3:0] == PID_DATA1)) begin
                                rx_pkt_pid       <= phy_rx_data[3:0];
                                rx_crc16         <= 16'hFFFF;
                                rx_pkt_bytes     <= 7'd0;
                                rx_pkt_start_len <= rx_cur_len;
                                sie_state        <= S_RX_DATA;
                            end else begin
                                sie_state <= S_IDLE;
                            end
                        end else if (phy_rx_err || phy_rx_eop) begin
                            sie_state <= S_IDLE;
                        end else if (!phy_rx_active) begin
                            if (wait_timeout == 8'd0)
                                sie_state <= S_IDLE;
                            else
                                wait_timeout <= wait_timeout - 8'd1;
                        end
                    end

                    // ---------------------------------------------------------
                    // Receive DATA payload + 2-byte CRC16 (2-byte delay pipeline)
                    // ---------------------------------------------------------
                    S_RX_DATA: begin
                        if (phy_rx_err) begin
                            rx_cur_len <= rx_pkt_start_len;
                            sie_state  <= S_IDLE;
                        end else if (phy_rx_valid) begin
                            rx_crc16 <= crc16_byte(rx_crc16, phy_rx_data);
                            rx_pipe0 <= phy_rx_data;
                            rx_pipe1 <= rx_pipe0;

                            if (rx_pkt_bytes >= 7'd2) begin
                                // rx_pipe1 is a genuine payload byte (index = rx_pkt_bytes - 2)
                                if (tok_pid == PID_SETUP && tok_ep == 4'd0) begin
                                    if (rx_pkt_bytes < 7'd10)
                                        setup_buf[rx_pkt_bytes - 7'd2] <= rx_pipe1;
                                end else if (tok_pid == PID_OUT && tok_ep == 4'd2) begin
                                    // Write to RX BSRAM only if EP2 ready, toggle matches, and space available
                                    if (usb_configured && !usb_rx_busy_soc &&
                                        ((rx_pkt_pid == PID_DATA1) == ep2_out_tog) &&
                                        (rx_cur_len < 12'd1600)) begin
                                        rx_mem_we    <= 1'b1;
                                        rx_mem_waddr <= rx_cur_len[10:0];
                                        rx_mem_wdata <= rx_pipe1;
                                        rx_cur_len   <= rx_cur_len + 12'd1;
                                    end
                                end
                            end

                            if (rx_pkt_bytes < 7'd127)
                                rx_pkt_bytes <= rx_pkt_bytes + 7'd1;
                        end else if (phy_rx_eop) begin
                            // Verify CRC16 residual (0xB001) and at least 2 CRC bytes
                            if (rx_pkt_bytes >= 7'd2 && rx_crc16 == 16'hB001) begin
                                turn_cnt  <= 4'd4;
                                sie_state <= S_TURNAROUND;
                                rsp_mode  <= 4'd1;

                                if (tok_pid == PID_SETUP && tok_ep == 4'd0) begin
                                    // Valid 8-byte SETUP packet -> ALWAYS ACK!
                                    usb_setup_cnt <= usb_setup_cnt + 16'd1;
                                    rsp_hs_pid    <= {~PID_ACK, PID_ACK};
                                    ep0_tog       <= 1'b1; // Next IN/OUT stage starts with DATA1
                                    ep0_stall     <= 1'b0;
                                    ep0_rem       <= 8'd0;
                                    ep0_need_zlp  <= 1'b0;
                                    ep0_src       <= 2'd0;
                                    ep0_val0      <= 8'd0;

                                    if (su_bmReqType[6:5] == 2'b00) begin
                                        // Standard Device/Interface/Endpoint Requests
                                        case (su_bRequest)
                                            8'h00: begin // GET_STATUS -> 2 zero bytes
                                                ep0_src  <= 2'd1;
                                                ep0_val0 <= 8'h00;
                                                ep0_rem  <= (su_wLength < 16'd2) ? su_wLength[7:0] : 8'd2;
                                            end
                                            8'h01: begin // CLEAR_FEATURE (e.g. ENDPOINT_HALT)
                                                if (su_wIndex[3:0] == 4'd2) begin
                                                    if (su_wIndex[7]) ep2_in_tog  <= 1'b0;
                                                    else              ep2_out_tog <= 1'b0;
                                                end else if (su_wIndex[3:0] == 4'd1) begin
                                                    ep1_tog <= 1'b0;
                                                end
                                            end
                                            8'h03: begin // SET_FEATURE
                                                // Accept with ZLP
                                            end
                                            8'h05: begin // SET_ADDRESS
                                                pending_addr     <= su_wValue[6:0];
                                                set_addr_pending <= 1'b1;
                                            end
                                            8'h06: begin // GET_DESCRIPTOR
                                                if (dec_valid_desc) begin
                                                    ep0_src     <= 2'd0;
                                                    ep0_rom_ptr <= dec_rom_base;
                                                    if (su_wLength < {8'd0, dec_desc_len}) begin
                                                        ep0_rem      <= su_wLength[7:0];
                                                        ep0_need_zlp <= 1'b0;
                                                    end else begin
                                                        ep0_rem      <= dec_desc_len;
                                                        ep0_need_zlp <= (su_wLength > {8'd0, dec_desc_len}) &&
                                                                        (dec_desc_len[5:0] == 6'd0);
                                                    end
                                                end else begin
                                                    ep0_stall <= 1'b1;
                                                end
                                            end
                                            8'h08: begin // GET_CONFIGURATION
                                                ep0_src  <= 2'd1;
                                                ep0_val0 <= cfg_val;
                                                ep0_rem  <= 8'd1;
                                            end
                                            8'h09: begin // SET_CONFIGURATION
                                                cfg_val            <= su_wValue[7:0];
                                                if1_alt            <= 1'b0;
                                                usb_configured     <= 1'b0;
                                                ep1_tog            <= 1'b0;
                                                ep2_out_tog        <= 1'b0;
                                                ep2_in_tog         <= 1'b0;
                                                rx_cur_len         <= 12'd0;
                                                ep1_notify_pending <= (su_wValue[7:0] == 8'd1);
                                            end
                                            8'h0A: begin // GET_INTERFACE
                                                ep0_src  <= 2'd1;
                                                ep0_val0 <= (su_wIndex[7:0] == 8'd1) ? {7'd0, if1_alt} : 8'h00;
                                                ep0_rem  <= 8'd1;
                                            end
                                            8'h0B: begin // SET_INTERFACE
                                                if (su_wIndex[7:0] == 8'd1) begin
                                                    if1_alt        <= su_wValue[0];
                                                    usb_configured <= (cfg_val == 8'd1) && su_wValue[0];
                                                    ep2_out_tog    <= 1'b0;
                                                    ep2_in_tog     <= 1'b0;
                                                    rx_cur_len     <= 12'd0;
                                                    if (su_wValue[0])
                                                        ep1_notify_pending <= 1'b1;
                                                end
                                            end
                                            default: begin
                                                ep0_stall <= 1'b1;
                                            end
                                        endcase
                                    end else if (su_bmReqType[6:5] == 2'b01) begin
                                        // CDC Class Requests (e.g., SET_ETHERNET_PACKET_FILTER 0x43) -> accept ZLP
                                        ep0_rem <= 8'd0;
                                    end else begin
                                        ep0_stall <= 1'b1;
                                    end

                                end else if (tok_pid == PID_OUT && tok_ep == 4'd0) begin
                                    // EP0 Status OUT or Data OUT
                                    rsp_hs_pid <= ep0_stall ? {~PID_STALL, PID_STALL} : {~PID_ACK, PID_ACK};

                                end else if (tok_pid == PID_OUT && tok_ep == 4'd2) begin
                                    // EP2 Bulk OUT (Ethernet frame RX)
                                    if (!usb_configured) begin
                                        rsp_hs_pid <= {~PID_STALL, PID_STALL};
                                    end else if (usb_rx_busy_soc) begin
                                        // SoC hasn't drained previous frame yet -> NAK for flow control!
                                        rsp_hs_pid <= {~PID_NAK, PID_NAK};
                                    end else if ((rx_pkt_pid == PID_DATA1) != ep2_out_tog) begin
                                        // Duplicate packet (host missed our previous ACK) -> re-ACK & drop
                                        rsp_hs_pid <= {~PID_ACK, PID_ACK};
                                    end else begin
                                        // Good new packet!
                                        rsp_hs_pid  <= {~PID_ACK, PID_ACK};
                                        ep2_out_tog <= ~ep2_out_tog;
                                        // Short packet (< 64 payload bytes, i.e., rx_pkt_bytes < 66) ends Ethernet frame!
                                        if (rx_pkt_bytes < 7'd66) begin
                                            if (rx_cur_len != 12'd0) begin
                                                usb_rx_frame_len <= rx_cur_len;
                                                usb_rx_ready_tog <= ~usb_rx_ready_tog;
                                                rx_cur_len       <= 12'd0;
                                            end
                                        end else if (rx_cur_len >= 12'd1600) begin
                                            // Oversized frame protection: discard
                                            rx_cur_len <= 12'd0;
                                        end
                                    end
                                end else begin
                                    rsp_hs_pid <= {~PID_STALL, PID_STALL};
                                end
                            end else begin
                                // Bad CRC16 -> drop packet, rollback rx_cur_len, send NO handshake (host retries)
                                rx_cur_len <= rx_pkt_start_len;
                                sie_state  <= S_IDLE;
                            end
                        end
                    end

                    // ---------------------------------------------------------
                    // Brief Turnaround Delay (~1 bit-time after trailing J)
                    // ---------------------------------------------------------
                    S_TURNAROUND: begin
                        if (turn_cnt != 4'd0) begin
                            turn_cnt <= turn_cnt - 4'd1;
                        end else begin
                            if (rsp_mode == 4'd1) begin
                                // Send Handshake (ACK / NAK / STALL)
                                phy_tx_valid <= 1'b1;
                                phy_tx_data  <= rsp_hs_pid;
                                sie_state    <= S_TX_HS;
                            end else begin
                                // Send DATA0/DATA1 packet + payload + CRC16
                                phy_tx_valid <= 1'b1;
                                phy_tx_data  <= tx_pid_byte;
                                tx_crc16     <= 16'hFFFF;
                                sie_state    <= S_TX_DATA_PID;
                            end
                        end
                    end

                    S_TX_HS: begin
                        if (phy_tx_ready) begin
                            phy_tx_valid <= 1'b0;
                            sie_state    <= S_TX_WAIT_END;
                        end
                    end

                    S_TX_DATA_PID: begin
                        if (phy_tx_ready) begin
                            if (tx_pkt_rem == 7'd0) begin
                                phy_tx_data <= ~tx_crc16[7:0];
                                sie_state   <= S_TX_DATA_C0;
                            end else begin
                                phy_tx_data <= cur_tx_byte;
                                tx_crc16    <= crc16_byte(tx_crc16, cur_tx_byte);
                                tx_pkt_rem  <= tx_pkt_rem - 7'd1;
                                // Advance read pointer for next byte
                                if (tx_src_sel == 3'd0)      ep0_rom_ptr  <= ep0_rom_ptr + 8'd1;
                                else if (tx_src_sel == 3'd2) ep1_idx      <= ep1_idx + 3'd1;
                                else if (tx_src_sel == 3'd3) tx_mem_raddr <= tx_mem_raddr + 11'd1;
                                sie_state   <= S_TX_DATA_PAY;
                            end
                        end
                    end

                    S_TX_DATA_PAY: begin
                        if (phy_tx_ready) begin
                            if (tx_pkt_rem == 7'd0) begin
                                phy_tx_data <= ~tx_crc16[7:0];
                                sie_state   <= S_TX_DATA_C0;
                            end else begin
                                phy_tx_data <= cur_tx_byte;
                                tx_crc16    <= crc16_byte(tx_crc16, cur_tx_byte);
                                tx_pkt_rem  <= tx_pkt_rem - 7'd1;
                                if (tx_src_sel == 3'd0)      ep0_rom_ptr  <= ep0_rom_ptr + 8'd1;
                                else if (tx_src_sel == 3'd2) ep1_idx      <= ep1_idx + 3'd1;
                                else if (tx_src_sel == 3'd3) tx_mem_raddr <= tx_mem_raddr + 11'd1;
                            end
                        end
                    end

                    S_TX_DATA_C0: begin
                        if (phy_tx_ready) begin
                            phy_tx_data <= ~tx_crc16[15:8];
                            sie_state   <= S_TX_DATA_C1;
                        end
                    end

                    S_TX_DATA_C1: begin
                        if (phy_tx_ready) begin
                            phy_tx_valid <= 1'b0;
                            sie_state    <= S_TX_WAIT_END;
                        end
                    end

                    S_TX_WAIT_END: begin
                        if (!phy_tx_busy) begin
                            if (rsp_mode == 4'd1) begin
                                sie_state <= S_IDLE;
                            end else begin
                                // Wait for Host ACK after IN DATA packet
                                wait_timeout <= 8'd200;
                                sie_state    <= S_WAIT_ACK;
                            end
                        end
                    end

                    // ---------------------------------------------------------
                    // Wait for Host ACK after sending IN DATA packet
                    // ---------------------------------------------------------
                    S_WAIT_ACK: begin
                        if (phy_rx_valid) begin
                            if (phy_rx_data == {~PID_ACK, PID_ACK}) begin
                                // Commit pointer advancement ONLY on valid ACK!
                                if (rsp_mode == 4'd2) begin
                                    // EP0 IN ACKed
                                    ep0_tog <= ~ep0_tog;
                                    if (set_addr_pending) begin
                                        usb_dev_addr     <= pending_addr;
                                        set_addr_pending <= 1'b0;
                                    end
                                    if (ep0_rem >= {1'b0, ep0_last_sent})
                                        ep0_rem <= ep0_rem - {1'b0, ep0_last_sent};
                                    else
                                        ep0_rem <= 8'd0;
                                end else if (rsp_mode == 4'd3) begin
                                    // EP1 Interrupt Notification ACKed
                                    ep1_tog            <= ~ep1_tog;
                                    ep1_notify_pending <= 1'b0;
                                end else if (rsp_mode == 4'd4) begin
                                    // EP2 Bulk IN ACKed
                                    ep2_in_tog <= ~ep2_in_tog;
                                    if (tx_last_was_zlp) begin
                                        tx_need_zlp     <= 1'b0;
                                        tx_active       <= 1'b0;
                                        usb_tx_done_tog <= sync_tx_req_usb[2];
                                    end else begin
                                        tx_frame_pos <= tx_frame_pos + {5'd0, tx_last_chunk};
                                        tx_frame_rem <= tx_frame_rem - {5'd0, tx_last_chunk};
                                        if (tx_frame_rem == 12'd64) begin
                                            // Exact 64B multiple -> send trailing ZLP to terminate Ethernet frame!
                                            tx_need_zlp <= 1'b1;
                                        end else if (tx_frame_rem < 12'd64) begin
                                            // Short packet sent -> frame complete!
                                            tx_active       <= 1'b0;
                                            usb_tx_done_tog <= sync_tx_req_usb[2];
                                        end
                                    end
                                end
                            end else begin
                                // Unexpected PID -> rollback EP0 ROM pointer if needed
                                if (rsp_mode == 4'd2 && tx_src_sel == 3'd0)
                                    ep0_rom_ptr <= ep0_rom_ptr - {1'b0, ep0_last_sent};
                            end
                            sie_state <= S_IDLE;
                        end else if (phy_rx_err || phy_rx_eop) begin
                            if (rsp_mode == 4'd2 && tx_src_sel == 3'd0)
                                ep0_rom_ptr <= ep0_rom_ptr - {1'b0, ep0_last_sent};
                            sie_state <= S_IDLE;
                        end else if (!phy_rx_active) begin
                            if (wait_timeout == 8'd0) begin
                                // Host didn't ACK -> rollback EP0 ROM pointer so retry resends same chunk
                                if (rsp_mode == 4'd2 && tx_src_sel == 3'd0)
                                    ep0_rom_ptr <= ep0_rom_ptr - {1'b0, ep0_last_sent};
                                sie_state <= S_IDLE;
                            end else begin
                                wait_timeout <= wait_timeout - 8'd1;
                            end
                        end
                    end

                    default: sie_state <= S_IDLE;
                endcase
            end
        end
    end

endmodule
