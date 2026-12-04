// =============================================================================
// GD32F303CBT6 ARM-to-MicroSD SPI0 Block Device Bridge - Wishbone B4 Slave
// Base Address: 0xF102_0000 (8 KiB aperture: +0x0000..+0x1FFF)
// Connects FPGA (SPI Master) <-> GD32F303 SPI0 (Slave) <-> MicroSD (GD32 SPI2)
//
// Registers:
//   +0x000 CTRL         : [0]=START(W1P), [1]=IRQ_EN, [3:2]=CMD(1=INFO,2=RD,3=WR),
//                         [7:4]=SEC_CNT (0 or 1 -> 1 sector, 2..8 -> 2..8 sectors),
//                         [15:8]=CLK_DIV (SCK = clk / (2*(div+1)))
//   +0x004 STATUS       : [0]=BUSY, [1]=DONE(W1C), [2]=ERR(W1C),
//                         [3]=GD32_READY, [4]=GD32_IRQ,
//                         [15:8]=RESP_CODE, [23:16]=RESP_FLAGS
//   +0x008 LBA          : 32-bit Logical Block Address (512B sector)
//   +0x00C INFO_SECTORS : Total TF card sectors from last GET_INFO
//   +0x010 CAPS         : 0x0001_0008 (v1, max 8 sectors = 4 KiB per transfer)
//   +0x200..+0x3FF      : Legacy 512B Sector-0 Window (BootROM compatible)
//   +0x1000..+0x1FFF    : Full 4 KiB (8-sector) Buffer (1024 x 32-bit LE words)
//
// 4-Phase Race-Free Handshake (PA0 = gd32_ready):
//   IDLE       : gd32_ready == 0 (GD32 armed in SPI0 Slave RX waiting for CS)
//   Phase 1    : FPGA pulls CS low (+setup), sends 8B CMD (+N*512B WR), raises CS
//   Wait Resp  : FPGA waits for gd32_ready == 1 (GD32 finished SD & armed TX[0])
//   Phase 2    : FPGA pulls CS low (+setup), clocks 2B hdr + payload, raises CS
//   Wait Idle  : FPGA waits for gd32_ready == 0 (GD32 re-armed SPI0 for next CMD)
// =============================================================================
`timescale 1ns/1ps

module gd32_sd_bridge #(
    parameter [7:0]  DEFAULT_DIV    = 8'd9,          // 2.5 MHz @ 50 MHz / 3.0 MHz @ 60 MHz
    parameter [7:0]  MIN_DIV        = 8'd9,          // Safe floor for GD32 polling slave
    parameter [25:0] WAIT_TIMEOUT   = 26'd60_000_000 // ~1.0s @ 60 MHz (covers SD init/multi-wr)
)(
    input  wire        clk,
    input  wire        rst,

    // Wishbone B4 Slave (word offset [12:2], 8 KiB)
    input  wire        wb_cyc_i,
    input  wire        wb_stb_i,
    input  wire        wb_we_i,
    input  wire [10:0] wb_adr_i,
    input  wire [31:0] wb_dat_i,
    input  wire [3:0]  wb_sel_i,
    output wire [31:0] wb_dat_o,
    output wire        wb_ack_o,

    output wire        irq_o,

    // GD32F303 SPI0 + Handshake Pins
    output reg         spi_cs_n_o,    // E15 -> PA4 (SPI0_NSS)
    output reg         spi_sck_o,     // L12 -> PA5 (SPI0_SCK)
    output wire        spi_mosi_o,    // L16 -> PA7 (SPI0_MOSI)
    input  wire        spi_miso_i,    // L13 <- PA6 (SPI0_MISO)
    input  wire        gd32_ready_i,  // J12 <- PA0 (BRIDGE_READY)
    input  wire        gd32_irq_i     // J11 <- PA1 (BRIDGE_IRQ)
);

    // 4 KiB (8-sector) single-port byte-lane BSRAM buffer (maps to 2 BSRAMs on GW2A-18)
    (* ram_style = "block" *) reg [7:0] buf_b0 [0:1023];
    (* ram_style = "block" *) reg [7:0] buf_b1 [0:1023];
    (* ram_style = "block" *) reg [7:0] buf_b2 [0:1023];
    (* ram_style = "block" *) reg [7:0] buf_b3 [0:1023];
    reg [31:0] buf_rd_word;

    // Control / Status registers
    reg        irq_en;
    reg [1:0]  cmd_reg;
    reg [3:0]  sec_cnt_reg;
    reg [7:0]  clk_div;
    reg [31:0] lba_reg;
    reg [31:0] info_sectors;
    reg        done_flag;
    reg        err_flag;
    reg [7:0]  resp_code;
    reg [7:0]  resp_flags;

    wire [7:0] eff_div = (clk_div < MIN_DIV) ? MIN_DIV : clk_div;
    wire [3:0] eff_sec_cnt = (cmd_reg == 2'd1) ? 4'd1 :
                             (sec_cnt_reg == 4'd0) ? 4'd1 :
                             (sec_cnt_reg > 4'd8)  ? 4'd8 : sec_cnt_reg;
    wire [12:0] last_byte_idx = {eff_sec_cnt, 9'd0} - 13'd1; // 511 .. 4095

    // 2-FF input synchronizers for GD32 handshake
    reg [1:0] ready_sync, irq_sync;
    wire gd32_ready = ready_sync[1];
    wire gd32_irq   = irq_sync[1];

    // FSM states
    localparam [3:0] ST_IDLE          = 4'd0;
    localparam [3:0] ST_CMD_CS_SETUP  = 4'd1;
    localparam [3:0] ST_SEND_CMD      = 4'd2;
    localparam [3:0] ST_SEND_DATA     = 4'd3;
    localparam [3:0] ST_CMD_CS_HOLD   = 4'd4;
    localparam [3:0] ST_WAIT_READY    = 4'd5;
    localparam [3:0] ST_RESP_CS_SETUP = 4'd6;
    localparam [3:0] ST_RECV_HDR      = 4'd7;
    localparam [3:0] ST_RECV_DATA     = 4'd8;
    localparam [3:0] ST_RESP_CS_HOLD  = 4'd9;
    localparam [3:0] ST_WAIT_ACK_LOW  = 4'd10;

    localparam [25:0] CS_GUARD_CYCLES  = 26'd40;      // ~667 ns @ 60 MHz / 800 ns @ 50 MHz
    localparam [25:0] ACK_LOW_TIMEOUT  = 26'd600_000; // ~10 ms safety cap

    reg [3:0]  state;
    reg [12:0] byte_idx;
    reg [25:0] wait_cnt;
    reg [7:0]  div_cnt;
    reg [3:0]  bit_cnt;
    reg [7:0]  spi_tx_shift;
    reg [7:0]  spi_rx_shift;
    reg        spi_active;
    reg        spi_done_pulse;

    wire busy = (state != ST_IDLE);
    assign irq_o      = irq_en && done_flag;
    assign spi_mosi_o = spi_tx_shift[7];

    // Command packet: byte 6 = sector count (0 for BootROM single-sector compat, 1..8 for multi)
    wire [7:0] cmd_byte     = {6'd0, cmd_reg};
    wire [7:0] cmd_sec_byte = (cmd_reg == 2'd1 || sec_cnt_reg == 4'd0) ? 8'h00 : {4'd0, eff_sec_cnt};
    wire [7:0] cmd_xor      = 8'hA5 ^ cmd_byte ^ lba_reg[7:0] ^ lba_reg[15:8] ^
                              lba_reg[23:16] ^ lba_reg[31:24] ^ cmd_sec_byte;

    // Wishbone interface decoding
    //   +0x1000..+0x1FFF -> wb_adr_i[10] == 1 -> full 1024-word 4 KiB buffer
    //   +0x0200..+0x03FF -> wb_adr_i[10] == 0 && wb_adr_i[7] == 1 -> legacy 512B sector-0 alias
    reg        wb_reg_ack;
    reg        wb_buf_rd_ack;
    reg [31:0] wb_reg_dat;

    wire       wb_ack_any = wb_reg_ack || wb_buf_rd_ack;
    wire       wb_valid   = wb_cyc_i && wb_stb_i && !wb_ack_any;
    wire       is_buf_4k  = wb_adr_i[10];
    wire       is_buf_512 = !wb_adr_i[10] && wb_adr_i[7];
    wire       is_buf     = is_buf_4k || is_buf_512;
    wire [9:0] wb_buf_idx = is_buf_4k ? wb_adr_i[9:0] : {3'd0, wb_adr_i[6:0]};

    assign wb_ack_o = wb_ack_any;
    assign wb_dat_o = wb_buf_rd_ack ? buf_rd_word : wb_reg_dat;

    // Single-port BSRAM mux between Wishbone (!busy) and SPI FSM (busy)
    wire       fsm_wr_en = (state == ST_RECV_DATA) && spi_done_pulse;
    wire [9:0] fsm_rd_idx = (state == ST_SEND_DATA) ?
                            ((byte_idx[1:0] == 2'd3) ? (byte_idx[11:2] + 10'd1) : byte_idx[11:2]) :
                            10'd0;
    wire [9:0] ram_addr = busy ? ((state == ST_RECV_DATA) ? byte_idx[11:2] : fsm_rd_idx) : wb_buf_idx;

    wire       wb_buf_wr = wb_valid && is_buf && wb_we_i && !busy;
    wire [3:0] ram_we = busy ? (fsm_wr_en ? (4'b0001 << byte_idx[1:0]) : 4'b0000)
                             : (wb_buf_wr ? wb_sel_i : 4'b0000);
    wire [31:0] ram_wdata = busy ? {4{spi_rx_shift}} : wb_dat_i;

    always @(posedge clk) begin
        if (ram_we[0]) buf_b0[ram_addr] <= ram_wdata[7:0];
        if (ram_we[1]) buf_b1[ram_addr] <= ram_wdata[15:8];
        if (ram_we[2]) buf_b2[ram_addr] <= ram_wdata[23:16];
        if (ram_we[3]) buf_b3[ram_addr] <= ram_wdata[31:24];
        buf_rd_word <= {buf_b3[ram_addr], buf_b2[ram_addr], buf_b1[ram_addr], buf_b0[ram_addr]};
    end

    reg start_req;

    always @(posedge clk) begin
        if (rst) begin
            ready_sync     <= 2'b00;
            irq_sync       <= 2'b00;
            irq_en         <= 1'b0;
            cmd_reg        <= 2'd1;
            sec_cnt_reg    <= 4'd0;
            clk_div        <= DEFAULT_DIV;
            lba_reg        <= 32'd0;
            info_sectors   <= 32'd0;
            done_flag      <= 1'b0;
            err_flag       <= 1'b0;
            resp_code      <= 8'd0;
            resp_flags     <= 8'd0;
            state          <= ST_IDLE;
            byte_idx       <= 13'd0;
            wait_cnt       <= 26'd0;
            div_cnt        <= 8'd0;
            bit_cnt        <= 4'd0;
            spi_tx_shift   <= 8'hFF;
            spi_rx_shift   <= 8'd0;
            spi_active     <= 1'b0;
            spi_done_pulse <= 1'b0;
            spi_cs_n_o     <= 1'b1;
            spi_sck_o      <= 1'b0;
            wb_reg_ack     <= 1'b0;
            wb_buf_rd_ack  <= 1'b0;
            wb_reg_dat     <= 32'd0;
            start_req      <= 1'b0;
        end else begin
            ready_sync     <= {ready_sync[0], gd32_ready_i};
            irq_sync       <= {irq_sync[0], gd32_irq_i};
            wb_reg_ack     <= 1'b0;
            wb_buf_rd_ack  <= 1'b0;
            spi_done_pulse <= 1'b0;
            start_req      <= 1'b0;

            // -----------------------------------------------------------------
            // Wishbone Register / 4 KiB Buffer Access
            // -----------------------------------------------------------------
            if (wb_valid) begin
                if (is_buf) begin
                    if (wb_we_i) begin
                        wb_reg_ack <= 1'b1; // BSRAM write completes on this edge
                    end else begin
                        wb_buf_rd_ack <= 1'b1; // BSRAM read data valid on next cycle
                    end
                end else begin
                    wb_reg_ack <= 1'b1;
                    if (wb_we_i) begin
                        case (wb_adr_i[3:0])
                            4'd0: begin
                                if (wb_sel_i[0]) begin
                                    irq_en <= wb_dat_i[1];
                                    if (!busy) begin
                                        if (wb_dat_i[3:2] != 2'b00) cmd_reg <= wb_dat_i[3:2];
                                        sec_cnt_reg <= wb_dat_i[7:4];
                                        if (wb_dat_i[0]) start_req <= 1'b1;
                                    end
                                end
                                if (wb_sel_i[1] && !busy) clk_div <= wb_dat_i[15:8];
                            end
                            4'd1: begin
                                if (wb_sel_i[0]) begin
                                    if (wb_dat_i[1]) done_flag <= 1'b0;
                                    if (wb_dat_i[2]) err_flag  <= 1'b0;
                                end
                            end
                            4'd2: begin
                                if (!busy) begin
                                    if (wb_sel_i[0]) lba_reg[7:0]   <= wb_dat_i[7:0];
                                    if (wb_sel_i[1]) lba_reg[15:8]  <= wb_dat_i[15:8];
                                    if (wb_sel_i[2]) lba_reg[23:16] <= wb_dat_i[23:16];
                                    if (wb_sel_i[3]) lba_reg[31:24] <= wb_dat_i[31:24];
                                end
                            end
                            default: ;
                        endcase
                    end else begin
                        case (wb_adr_i[3:0])
                            4'd0: wb_reg_dat <= {16'd0, clk_div, sec_cnt_reg, cmd_reg, irq_en, 1'b0};
                            4'd1: wb_reg_dat <= {8'd0, resp_flags, resp_code, 3'd0, gd32_irq, gd32_ready, err_flag, done_flag, busy};
                            4'd2: wb_reg_dat <= lba_reg;
                            4'd3: wb_reg_dat <= info_sectors;
                            4'd4: wb_reg_dat <= 32'h0001_0008; // v1, max 8 sectors (4 KiB)
                            default: wb_reg_dat <= 32'd0;
                        endcase
                    end
                end
            end

            // -----------------------------------------------------------------
            // SPI Byte Shifter Engine (Mode 0)
            // -----------------------------------------------------------------
            if (spi_active) begin
                if (div_cnt == 8'd0) begin
                    div_cnt <= eff_div;
                    if (spi_sck_o == 1'b0) begin
                        spi_sck_o    <= 1'b1;
                        spi_rx_shift <= {spi_rx_shift[6:0], spi_miso_i};
                    end else begin
                        spi_sck_o    <= 1'b0;
                        spi_tx_shift <= {spi_tx_shift[6:0], 1'b1};
                        if (bit_cnt == 4'd1) begin
                            spi_active     <= 1'b0;
                            spi_done_pulse <= 1'b1;
                        end
                        bit_cnt <= bit_cnt - 4'd1;
                    end
                end else begin
                    div_cnt <= div_cnt - 8'd1;
                end
            end

            // -----------------------------------------------------------------
            // Protocol State Machine (4-Phase Handshake, 1..8 Sectors)
            // -----------------------------------------------------------------
            case (state)
                ST_IDLE: begin
                    spi_cs_n_o <= 1'b1;
                    spi_sck_o  <= 1'b0;
                    if (start_req) begin
                        done_flag    <= 1'b0;
                        err_flag     <= 1'b0;
                        resp_code    <= 8'd0;
                        resp_flags   <= 8'd0;
                        byte_idx     <= 13'd0;
                        wait_cnt     <= 26'd0;
                        spi_cs_n_o   <= 1'b0;
                        spi_tx_shift <= 8'hA5;
                        state        <= ST_CMD_CS_SETUP;
                    end
                end

                ST_CMD_CS_SETUP: begin
                    if (wait_cnt >= CS_GUARD_CYCLES) begin
                        bit_cnt    <= 4'd8;
                        div_cnt    <= eff_div;
                        spi_active <= 1'b1;
                        state      <= ST_SEND_CMD;
                    end else begin
                        wait_cnt <= wait_cnt + 26'd1;
                    end
                end

                ST_SEND_CMD: begin
                    if (spi_done_pulse) begin
                        if (byte_idx == 13'd7) begin
                            if (cmd_reg == 2'd3) begin
                                // WRITE_SECTORS: stream N*512 bytes in same CS frame
                                // buf_rd_word already holds word 0 (ram_addr was 0 during ST_SEND_CMD)
                                byte_idx     <= 13'd0;
                                spi_tx_shift <= buf_rd_word[7:0];
                                bit_cnt      <= 4'd8;
                                div_cnt      <= eff_div;
                                spi_active   <= 1'b1;
                                state        <= ST_SEND_DATA;
                            end else begin
                                wait_cnt <= 26'd0;
                                state    <= ST_CMD_CS_HOLD;
                            end
                        end else begin
                            byte_idx <= byte_idx + 13'd1;
                            case (byte_idx[2:0] + 3'd1)
                                3'd1: spi_tx_shift <= cmd_byte;
                                3'd2: spi_tx_shift <= lba_reg[7:0];
                                3'd3: spi_tx_shift <= lba_reg[15:8];
                                3'd4: spi_tx_shift <= lba_reg[23:16];
                                3'd5: spi_tx_shift <= lba_reg[31:24];
                                3'd6: spi_tx_shift <= cmd_sec_byte;
                                3'd7: spi_tx_shift <= cmd_xor;
                                default: spi_tx_shift <= 8'h00;
                            endcase
                            bit_cnt    <= 4'd8;
                            div_cnt    <= eff_div;
                            spi_active <= 1'b1;
                        end
                    end
                end

                ST_SEND_DATA: begin
                    if (spi_done_pulse) begin
                        if (byte_idx == last_byte_idx) begin
                            wait_cnt <= 26'd0;
                            state    <= ST_CMD_CS_HOLD;
                        end else begin
                            byte_idx <= byte_idx + 13'd1;
                            // When byte_idx[1:0] == 3, buf_rd_word already pre-fetched word (byte_idx[11:2]+1)
                            case (byte_idx[1:0])
                                2'd0: spi_tx_shift <= buf_rd_word[15:8];
                                2'd1: spi_tx_shift <= buf_rd_word[23:16];
                                2'd2: spi_tx_shift <= buf_rd_word[31:24];
                                2'd3: spi_tx_shift <= buf_rd_word[7:0];
                            endcase
                            bit_cnt    <= 4'd8;
                            div_cnt    <= eff_div;
                            spi_active <= 1'b1;
                        end
                    end
                end

                ST_CMD_CS_HOLD: begin
                    if (wait_cnt >= CS_GUARD_CYCLES) begin
                        spi_cs_n_o <= 1'b1;
                        wait_cnt   <= 26'd0;
                        state      <= ST_WAIT_READY;
                    end else begin
                        wait_cnt <= wait_cnt + 26'd1;
                    end
                end

                ST_WAIT_READY: begin
                    if (gd32_ready) begin
                        spi_cs_n_o   <= 1'b0;
                        byte_idx     <= 13'd0;
                        wait_cnt     <= 26'd0;
                        spi_tx_shift <= 8'hFF;
                        state        <= ST_RESP_CS_SETUP;
                    end else if (wait_cnt >= WAIT_TIMEOUT) begin
                        resp_code  <= 8'hFF; // Timeout waiting for GD32 READY=1
                        resp_flags <= 8'hFE;
                        err_flag   <= 1'b1;
                        done_flag  <= 1'b1;
                        state      <= ST_IDLE;
                    end else begin
                        wait_cnt <= wait_cnt + 26'd1;
                    end
                end

                ST_RESP_CS_SETUP: begin
                    if (wait_cnt >= CS_GUARD_CYCLES) begin
                        bit_cnt    <= 4'd8;
                        div_cnt    <= eff_div;
                        spi_active <= 1'b1;
                        state      <= ST_RECV_HDR;
                    end else begin
                        wait_cnt <= wait_cnt + 26'd1;
                    end
                end

                ST_RECV_HDR: begin
                    if (spi_done_pulse) begin
                        if (byte_idx == 13'd0) begin
                            resp_code    <= spi_rx_shift;
                            byte_idx     <= 13'd1;
                            spi_tx_shift <= 8'hFF;
                            bit_cnt      <= 4'd8;
                            div_cnt      <= eff_div;
                            spi_active   <= 1'b1;
                        end else begin
                            resp_flags <= spi_rx_shift;
                            if (cmd_reg == 2'd3 || resp_code != 8'h00) begin
                                wait_cnt <= 26'd0;
                                state    <= ST_RESP_CS_HOLD;
                            end else begin
                                byte_idx     <= 13'd0;
                                spi_tx_shift <= 8'hFF;
                                bit_cnt      <= 4'd8;
                                div_cnt      <= eff_div;
                                spi_active   <= 1'b1;
                                state        <= ST_RECV_DATA;
                            end
                        end
                    end
                end

                ST_RECV_DATA: begin
                    if (spi_done_pulse) begin
                        // BSRAM write happens via ram_we on this exact clock edge!
                        if (cmd_reg == 2'd1 && byte_idx <= 13'd3) begin
                            case (byte_idx[1:0])
                                2'd0: info_sectors[7:0]   <= spi_rx_shift;
                                2'd1: info_sectors[15:8]  <= spi_rx_shift;
                                2'd2: info_sectors[23:16] <= spi_rx_shift;
                                2'd3: info_sectors[31:24] <= spi_rx_shift;
                            endcase
                        end
                        if ((cmd_reg == 2'd1 && byte_idx == 13'd7) || (byte_idx == last_byte_idx)) begin
                            wait_cnt <= 26'd0;
                            state    <= ST_RESP_CS_HOLD;
                        end else begin
                            byte_idx     <= byte_idx + 13'd1;
                            spi_tx_shift <= 8'hFF;
                            bit_cnt      <= 4'd8;
                            div_cnt      <= eff_div;
                            spi_active   <= 1'b1;
                        end
                    end
                end

                ST_RESP_CS_HOLD: begin
                    if (wait_cnt >= CS_GUARD_CYCLES) begin
                        spi_cs_n_o <= 1'b1;
                        wait_cnt   <= 26'd0;
                        state      <= ST_WAIT_ACK_LOW;
                    end else begin
                        wait_cnt <= wait_cnt + 26'd1;
                    end
                end

                ST_WAIT_ACK_LOW: begin
                    if (!gd32_ready || wait_cnt >= ACK_LOW_TIMEOUT) begin
                        err_flag  <= (resp_code != 8'h00);
                        done_flag <= 1'b1;
                        state     <= ST_IDLE;
                    end else begin
                        wait_cnt <= wait_cnt + 26'd1;
                    end
                end

                default: state <= ST_IDLE;
            endcase
        end
    end

endmodule
