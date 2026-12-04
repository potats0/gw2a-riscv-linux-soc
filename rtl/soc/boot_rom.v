// =============================================================================
// On-Chip BootROM (8 KiB = 2048 x 32-bit BSRAM) - Wishbone B4 Slave
// Base Address: 0x0000_0000
// Initialized from firmware/bootrom/bootrom.hex
// =============================================================================
`timescale 1ns/1ps

module boot_rom #(
    parameter INIT_FILE = "firmware/bootrom/bootrom.hex"
)(
    input  wire        clk,
    input  wire        rst,

    input  wire        wb_cyc_i,
    input  wire        wb_stb_i,
    input  wire [10:0] wb_adr_i,  // 2048 words = 8 KiB
    output reg  [31:0] wb_dat_o,
    output reg         wb_ack_o
);

    reg [31:0] rom [0:2047];

    initial begin
        $readmemh(INIT_FILE, rom);
    end

    wire wb_valid = wb_cyc_i && wb_stb_i && !wb_ack_o;

    always @(posedge clk) begin
        if (rst) begin
            wb_ack_o <= 1'b0;
            wb_dat_o <= 32'd0;
        end else begin
            wb_ack_o <= wb_valid;
            if (wb_valid) begin
                wb_dat_o <= rom[wb_adr_i];
            end
        end
    end

endmodule
