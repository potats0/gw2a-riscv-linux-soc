// =============================================================================
// Standard RISC-V CLINT (Core-Local Interruptor) - Wishbone B4 Slave
// Base Address: 0xF000_0000
//   +0x0000 : msip (Hart 0 software interrupt, bit 0)
//   +0x4000 : mtimecmp low  (32-bit)
//   +0x4004 : mtimecmp high (32-bit)
//   +0xBFF8 : mtime low     (32-bit)
//   +0xBFFC : mtime high    (32-bit)
// =============================================================================
`timescale 1ns/1ps

module clint #(
    parameter integer MTIME_DIV = 50  // 50 MHz / 50 = 1 MHz timebase
)(
    input  wire        clk,
    input  wire        rst,

    // Wishbone B4 Slave (32-bit word-addressed: wb_adr_i is byte offset [15:2])
    input  wire        wb_cyc_i,
    input  wire        wb_stb_i,
    input  wire        wb_we_i,
    input  wire [13:0] wb_adr_i,
    input  wire [31:0] wb_dat_i,
    input  wire [3:0]  wb_sel_i,
    output reg  [31:0] wb_dat_o,
    output reg         wb_ack_o,

    output wire        timer_irq_o,
    output wire        sw_irq_o,
    output wire [63:0] mtime_o
);

    reg        msip;
    reg [63:0] mtime;
    reg [63:0] mtimecmp;
    reg [15:0] div_cnt;

    wire [15:0] byte_addr = {wb_adr_i, 2'b00};
    wire        wb_valid  = wb_cyc_i && wb_stb_i && !wb_ack_o;

    assign sw_irq_o    = msip;
    assign timer_irq_o = (mtime >= mtimecmp);
    assign mtime_o     = mtime;

    // Prescaled mtime counter
    always @(posedge clk) begin
        if (rst) begin
            div_cnt  <= 16'd0;
            mtime    <= 64'd0;
            mtimecmp <= 64'hFFFF_FFFF_FFFF_FFFF;
            msip     <= 1'b0;
            wb_ack_o <= 1'b0;
            wb_dat_o <= 32'd0;
        end else begin
            // Default ack clear
            wb_ack_o <= 1'b0;

            // Timebase tick
            if (MTIME_DIV <= 1) begin
                mtime <= mtime + 64'd1;
            end else if (div_cnt == MTIME_DIV - 1) begin
                div_cnt <= 16'd0;
                mtime   <= mtime + 64'd1;
            end else begin
                div_cnt <= div_cnt + 16'd1;
            end

            // Wishbone access
            if (wb_valid) begin
                wb_ack_o <= 1'b1;
                if (wb_we_i) begin
                    case (byte_addr)
                        16'h0000: begin
                            if (wb_sel_i[0]) msip <= wb_dat_i[0];
                        end
                        16'h4000: begin
                            if (wb_sel_i[0]) mtimecmp[7:0]   <= wb_dat_i[7:0];
                            if (wb_sel_i[1]) mtimecmp[15:8]  <= wb_dat_i[15:8];
                            if (wb_sel_i[2]) mtimecmp[23:16] <= wb_dat_i[23:16];
                            if (wb_sel_i[3]) mtimecmp[31:24] <= wb_dat_i[31:24];
                        end
                        16'h4004: begin
                            if (wb_sel_i[0]) mtimecmp[39:32] <= wb_dat_i[7:0];
                            if (wb_sel_i[1]) mtimecmp[47:40] <= wb_dat_i[15:8];
                            if (wb_sel_i[2]) mtimecmp[55:48] <= wb_dat_i[23:16];
                            if (wb_sel_i[3]) mtimecmp[63:56] <= wb_dat_i[31:24];
                        end
                        16'hBFF8: begin
                            if (wb_sel_i[0]) mtime[7:0]   <= wb_dat_i[7:0];
                            if (wb_sel_i[1]) mtime[15:8]  <= wb_dat_i[15:8];
                            if (wb_sel_i[2]) mtime[23:16] <= wb_dat_i[23:16];
                            if (wb_sel_i[3]) mtime[31:24] <= wb_dat_i[31:24];
                        end
                        16'hBFFC: begin
                            if (wb_sel_i[0]) mtime[39:32] <= wb_dat_i[7:0];
                            if (wb_sel_i[1]) mtime[47:40] <= wb_dat_i[15:8];
                            if (wb_sel_i[2]) mtime[55:48] <= wb_dat_i[23:16];
                            if (wb_sel_i[3]) mtime[63:56] <= wb_dat_i[31:24];
                        end
                        default: ;
                    endcase
                end else begin
                    case (byte_addr)
                        16'h0000: wb_dat_o <= {31'd0, msip};
                        16'h4000: wb_dat_o <= mtimecmp[31:0];
                        16'h4004: wb_dat_o <= mtimecmp[63:32];
                        16'hBFF8: wb_dat_o <= mtime[31:0];
                        16'hBFFC: wb_dat_o <= mtime[63:32];
                        default:  wb_dat_o <= 32'd0;
                    endcase
                end
            end
        end
    end

endmodule
