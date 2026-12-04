// =============================================================================
// On-Chip BootSRAM (8 KiB = 2048 x 32-bit BSRAM with byte-write enables)
// Base Address: 0x1000_0000 (Used by BootROM before DDR3 calibration completes)
// =============================================================================
`timescale 1ns/1ps

module boot_sram (
    input  wire        clk,
    input  wire        rst,

    input  wire        wb_cyc_i,
    input  wire        wb_stb_i,
    input  wire        wb_we_i,
    input  wire [10:0] wb_adr_i,  // 2048 words = 8 KiB
    input  wire [31:0] wb_dat_i,
    input  wire [3:0]  wb_sel_i,
    output reg  [31:0] wb_dat_o,
    output reg         wb_ack_o
);

    reg [7:0] mem0 [0:2047];
    reg [7:0] mem1 [0:2047];
    reg [7:0] mem2 [0:2047];
    reg [7:0] mem3 [0:2047];

    wire wb_valid = wb_cyc_i && wb_stb_i && !wb_ack_o;

    always @(posedge clk) begin
        if (rst) begin
            wb_ack_o <= 1'b0;
            wb_dat_o <= 32'd0;
        end else begin
            wb_ack_o <= wb_valid;
            if (wb_valid) begin
                if (wb_we_i) begin
                    if (wb_sel_i[0]) mem0[wb_adr_i] <= wb_dat_i[7:0];
                    if (wb_sel_i[1]) mem1[wb_adr_i] <= wb_dat_i[15:8];
                    if (wb_sel_i[2]) mem2[wb_adr_i] <= wb_dat_i[23:16];
                    if (wb_sel_i[3]) mem3[wb_adr_i] <= wb_dat_i[31:24];
                end else begin
                    wb_dat_o <= {mem3[wb_adr_i], mem2[wb_adr_i], mem1[wb_adr_i], mem0[wb_adr_i]};
                end
            end
        end
    end

endmodule
