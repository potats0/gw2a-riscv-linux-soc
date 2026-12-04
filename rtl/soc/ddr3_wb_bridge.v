// =============================================================================
// Wishbone B4 (32-bit) <-> Gowin DDR3 Memory Interface IP (128-bit Native)
// Supports 256 MiB MT41J128M16JT-125-K (128M x 16-bit, 1:4 ratio = 128-bit user)
//
// Features:
//   - Built-in 128-bit (4-word) Read Line Buffer: turns VexRiscv's 8-word
//     cache-line fills into just 2 DDR3 bursts + 6 single-cycle hits!
//   - Clean toggle-based CDC handshake when soc_clk != ddr_clk (e.g. 50MHz SoC
//     talking to 75MHz/100MHz DDR3 user_clk), with zero metastability risk.
//   - Write-through with byte-masking and automatic read-buffer invalidation.
// =============================================================================
`timescale 1ns/1ps

module ddr3_wb_bridge (
    // SoC Clock Domain (e.g., 50 MHz)
    input  wire         soc_clk,
    input  wire         soc_rst,

    input  wire         wb_cyc_i,
    input  wire         wb_stb_i,
    input  wire         wb_we_i,
    input  wire [25:0]  wb_adr_i,    // Word address inside 256 MiB (64M words)
    input  wire [31:0]  wb_dat_i,
    input  wire [3:0]   wb_sel_i,
    output reg  [31:0]  wb_dat_o,
    output reg          wb_ack_o,

    // DDR3 Controller User Clock Domain (Gowin DDR3 IP clk_x1, e.g., 75/100 MHz)
    input  wire         ddr_clk,
    input  wire         ddr_rst,
    input  wire         ddr_init_calib_complete_i,

    output reg  [27:0]  app_addr_o,     // 16-bit halfword address (128M x 16)
    output reg  [2:0]   app_cmd_o,      // 3'b000 = WRITE, 3'b001 = READ
    output reg          app_en_o,
    input  wire         app_rdy_i,
    output reg  [127:0] app_wdf_data_o,
    output reg          app_wdf_wren_o,
    output reg          app_wdf_end_o,
    output reg  [15:0]  app_wdf_mask_o, // Active-high mask (1 = do not write byte)
    input  wire         app_wdf_rdy_i,
    input  wire [127:0] app_rd_data_i,
    input  wire         app_rd_data_valid_i
);

    // =========================================================================
    // SoC Clock Domain: 128-bit Read Buffer + CDC Req/Ack Master
    // =========================================================================
    reg         rbuf_valid;
    reg [23:0]  rbuf_tag;     // wb_adr_i[25:2] identifies 16-byte DDR3 burst
    reg [127:0] rbuf_data;

    // CDC request payload (held stable while req_tog != ack_sync)
    reg         req_tog;
    reg         req_we;
    reg [23:0]  req_line_adr; // 16-byte aligned line index
    reg [1:0]   req_word_idx; // word 0..3 inside 16-byte line
    reg [31:0]  req_wdata;
    reg [3:0]   req_wsel;

    // Synchronize ddr_ack_tog -> soc_clk
    reg         ddr_ack_tog;
    reg [2:0]   ack_sync_soc;
    wire        cdc_done = (ack_sync_soc[2] == req_tog);

    // Response data latched in ddr_clk domain (stable when ack_tog toggles)
    reg [127:0] rsp_rdata;

    localparam [1:0] S_IDLE  = 2'd0;
    localparam [1:0] S_WAIT  = 2'd1;
    localparam [1:0] S_WR_BG = 2'd2; // Posted write draining in background to DDR3
    reg [1:0] s_state;

    wire wb_req   = wb_cyc_i && wb_stb_i && !wb_ack_o;
    wire rbuf_hit = rbuf_valid && (rbuf_tag == wb_adr_i[25:2]);

    function [31:0] select_word;
        input [127:0] line;
        input [1:0]   widx;
        begin
            case (widx)
                2'd0: select_word = line[31:0];
                2'd1: select_word = line[63:32];
                2'd2: select_word = line[95:64];
                2'd3: select_word = line[127:96];
            endcase
        end
    endfunction

    function [127:0] update_line;
        input [127:0] line;
        input [1:0]   widx;
        input [31:0]  wdat;
        input [3:0]   wsel;
        reg [31:0] old_w, new_w;
        begin
            update_line = line;
            case (widx)
                2'd0: old_w = line[31:0];
                2'd1: old_w = line[63:32];
                2'd2: old_w = line[95:64];
                2'd3: old_w = line[127:96];
            endcase
            new_w = {
                wsel[3] ? wdat[31:24] : old_w[31:24],
                wsel[2] ? wdat[23:16] : old_w[23:16],
                wsel[1] ? wdat[15:8]  : old_w[15:8],
                wsel[0] ? wdat[7:0]   : old_w[7:0]
            };
            case (widx)
                2'd0: update_line[31:0]   = new_w;
                2'd1: update_line[63:32]  = new_w;
                2'd2: update_line[95:64]  = new_w;
                2'd3: update_line[127:96] = new_w;
            endcase
        end
    endfunction

    always @(posedge soc_clk) begin
        if (soc_rst) begin
            rbuf_valid   <= 1'b0;
            rbuf_tag     <= 24'd0;
            rbuf_data    <= 128'd0;
            req_tog      <= 1'b0;
            req_we       <= 1'b0;
            req_line_adr <= 24'd0;
            req_word_idx <= 2'd0;
            req_wdata    <= 32'd0;
            req_wsel     <= 4'd0;
            ack_sync_soc <= 3'b000;
            s_state      <= S_IDLE;
            wb_ack_o     <= 1'b0;
            wb_dat_o     <= 32'd0;
        end else begin
            ack_sync_soc <= {ack_sync_soc[1:0], ddr_ack_tog};
            wb_ack_o     <= 1'b0;

            case (s_state)
                S_IDLE: begin
                    if (wb_req) begin
                        if (!wb_we_i && rbuf_hit) begin
                            // Fast single-cycle hit in 16-byte line buffer!
                            wb_dat_o <= select_word(rbuf_data, wb_adr_i[1:0]);
                            wb_ack_o <= 1'b1;
                        end else if (wb_we_i) begin
                            // Posted 1-cycle write! Update read buffer coherently on hit.
                            if (rbuf_hit) begin
                                rbuf_data <= update_line(rbuf_data, wb_adr_i[1:0], wb_dat_i, wb_sel_i);
                            end
                            req_we       <= 1'b1;
                            req_line_adr <= wb_adr_i[25:2];
                            req_word_idx <= wb_adr_i[1:0];
                            req_wdata    <= wb_dat_i;
                            req_wsel     <= wb_sel_i;
                            req_tog      <= ~req_tog;
                            wb_ack_o     <= 1'b1;
                            s_state      <= S_WR_BG;
                        end else begin
                            // Read miss: fetch 16-byte line from DDR3
                            req_we       <= 1'b0;
                            req_line_adr <= wb_adr_i[25:2];
                            req_word_idx <= wb_adr_i[1:0];
                            req_wdata    <= 32'd0;
                            req_wsel     <= 4'd0;
                            req_tog      <= ~req_tog;
                            s_state      <= S_WAIT;
                        end
                    end
                end

                S_WR_BG: begin
                    // Background posted write in flight; reads hitting rbuf still succeed in 1 cycle!
                    if (wb_req && !wb_we_i && rbuf_hit) begin
                        wb_dat_o <= select_word(rbuf_data, wb_adr_i[1:0]);
                        wb_ack_o <= 1'b1;
                        if (cdc_done) s_state <= S_IDLE;
                    end else if (cdc_done) begin
                        if (wb_req) begin
                            if (wb_we_i) begin
                                if (rbuf_hit) begin
                                    rbuf_data <= update_line(rbuf_data, wb_adr_i[1:0], wb_dat_i, wb_sel_i);
                                end
                                req_we       <= 1'b1;
                                req_line_adr <= wb_adr_i[25:2];
                                req_word_idx <= wb_adr_i[1:0];
                                req_wdata    <= wb_dat_i;
                                req_wsel     <= wb_sel_i;
                                req_tog      <= ~req_tog;
                                wb_ack_o     <= 1'b1;
                                s_state      <= S_WR_BG;
                            end else begin
                                req_we       <= 1'b0;
                                req_line_adr <= wb_adr_i[25:2];
                                req_word_idx <= wb_adr_i[1:0];
                                req_wdata    <= 32'd0;
                                req_wsel     <= 4'd0;
                                req_tog      <= ~req_tog;
                                s_state      <= S_WAIT;
                            end
                        end else begin
                            s_state <= S_IDLE;
                        end
                    end
                end

                S_WAIT: begin
                    if (cdc_done) begin
                        rbuf_valid <= 1'b1;
                        rbuf_tag   <= req_line_adr;
                        rbuf_data  <= rsp_rdata;
                        wb_dat_o   <= select_word(rsp_rdata, req_word_idx);
                        wb_ack_o   <= 1'b1;
                        s_state    <= S_IDLE;
                    end
                end

                default: s_state <= S_IDLE;
            endcase
        end
    end

    // =========================================================================
    // DDR3 Clock Domain: Gowin Native App Interface FSM
    // =========================================================================
    reg [2:0] req_sync_ddr;
    wire      ddr_new_req = (req_sync_ddr[2] != ddr_ack_tog);

    localparam [2:0] D_IDLE    = 3'd0;
    localparam [2:0] D_WR_BOTH = 3'd1;
    localparam [2:0] D_WR_CMD  = 3'd2;
    localparam [2:0] D_WR_DATA = 3'd3;
    localparam [2:0] D_RD_CMD  = 3'd4;
    localparam [2:0] D_RD_WAIT = 3'd5;

    reg [2:0] d_state;
    reg [15:0] wmask_calc;
    reg [127:0] wdata_calc;

    always @(*) begin
        wdata_calc = {4{req_wdata}};
        wmask_calc = 16'hFFFF;
        case (req_word_idx)
            2'd0: wmask_calc[3:0]   = ~req_wsel;
            2'd1: wmask_calc[7:4]   = ~req_wsel;
            2'd2: wmask_calc[11:8]  = ~req_wsel;
            2'd3: wmask_calc[15:12] = ~req_wsel;
        endcase
    end

    always @(posedge ddr_clk) begin
        if (ddr_rst) begin
            req_sync_ddr   <= 3'b000;
            ddr_ack_tog    <= 1'b0;
            rsp_rdata      <= 128'd0;
            d_state        <= D_IDLE;
            app_addr_o     <= 28'd0;
            app_cmd_o      <= 3'b001;
            app_en_o       <= 1'b0;
            app_wdf_data_o <= 128'd0;
            app_wdf_wren_o <= 1'b0;
            app_wdf_end_o  <= 1'b0;
            app_wdf_mask_o <= 16'hFFFF;
        end else begin
            req_sync_ddr <= {req_sync_ddr[1:0], req_tog};

            case (d_state)
                D_IDLE: begin
                    app_en_o       <= 1'b0;
                    app_wdf_wren_o <= 1'b0;
                    app_wdf_end_o  <= 1'b0;
                    if (ddr_new_req && ddr_init_calib_complete_i) begin
                        // Each 128-bit burst = 8 x 16-bit DDR3 halfwords -> {line_adr, 3'b000}
                        // Wait: 128M x 16-bit = 2^27 halfwords -> app_addr[26:0] = {req_line_adr[23:0], 3'b000}
                        app_addr_o <= {1'b0, req_line_adr, 3'b000};
                        if (req_we) begin
                            app_cmd_o      <= 3'b000; // WRITE
                            app_en_o       <= 1'b1;
                            app_wdf_data_o <= wdata_calc;
                            app_wdf_mask_o <= wmask_calc;
                            app_wdf_wren_o <= 1'b1;
                            app_wdf_end_o  <= 1'b1;
                            d_state        <= D_WR_BOTH;
                        end else begin
                            app_cmd_o <= 3'b001; // READ
                            app_en_o  <= 1'b1;
                            d_state   <= D_RD_CMD;
                        end
                    end
                end

                D_WR_BOTH: begin
                    if (app_rdy_i && app_wdf_rdy_i) begin
                        app_en_o       <= 1'b0;
                        app_wdf_wren_o <= 1'b0;
                        app_wdf_end_o  <= 1'b0;
                        ddr_ack_tog    <= req_sync_ddr[2];
                        d_state        <= D_IDLE;
                    end else if (app_rdy_i) begin
                        app_en_o <= 1'b0;
                        d_state  <= D_WR_DATA;
                    end else if (app_wdf_rdy_i) begin
                        app_wdf_wren_o <= 1'b0;
                        app_wdf_end_o  <= 1'b0;
                        d_state        <= D_WR_CMD;
                    end
                end

                D_WR_CMD: begin
                    if (app_rdy_i) begin
                        app_en_o    <= 1'b0;
                        ddr_ack_tog <= req_sync_ddr[2];
                        d_state     <= D_IDLE;
                    end
                end

                D_WR_DATA: begin
                    if (app_wdf_rdy_i) begin
                        app_wdf_wren_o <= 1'b0;
                        app_wdf_end_o  <= 1'b0;
                        ddr_ack_tog    <= req_sync_ddr[2];
                        d_state        <= D_IDLE;
                    end
                end

                D_RD_CMD: begin
                    if (app_rdy_i) begin
                        app_en_o <= 1'b0;
                        d_state  <= D_RD_WAIT;
                    end
                end

                D_RD_WAIT: begin
                    if (app_rd_data_valid_i) begin
                        rsp_rdata   <= app_rd_data_i;
                        ddr_ack_tog <= req_sync_ddr[2];
                        d_state     <= D_IDLE;
                    end
                end

                default: d_state <= D_IDLE;
            endcase
        end
    end

endmodule
