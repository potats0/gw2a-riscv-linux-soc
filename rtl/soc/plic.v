// =============================================================================
// Standard RISC-V PLIC (riscv,plic0 / SiFive PLIC compatible)
// Base Address: 0xF0C0_0000 (4 MiB window)
// Supports 7 interrupt sources (IDs 1..7) and 2 contexts (0=M-mode, 1=S-mode)
//   +0x000000 + 4*id : Priority[id] (3-bit, 0..7)
//   +0x001000        : Pending bitmap (RO, bit id = pending[id])
//   +0x002000        : Context 0 (M-mode) Enable bitmap
//   +0x002080        : Context 1 (S-mode) Enable bitmap
//   +0x200000        : Context 0 Threshold (3-bit)
//   +0x200004        : Context 0 Claim (R) / Complete (W)
//   +0x201000        : Context 1 Threshold (3-bit)
//   +0x201004        : Context 1 Claim (R) / Complete (W)
// =============================================================================
`timescale 1ns/1ps

module plic #(
    parameter integer NUM_SOURCES = 7
)(
    input  wire                   clk,
    input  wire                   rst,

    // Wishbone B4 Slave (word offset [21:2], covering 4 MiB)
    input  wire                   wb_cyc_i,
    input  wire                   wb_stb_i,
    input  wire                   wb_we_i,
    input  wire [19:0]            wb_adr_i,
    input  wire [31:0]            wb_dat_i,
    input  wire [3:0]             wb_sel_i,
    output reg  [31:0]            wb_dat_o,
    output reg                    wb_ack_o,

    // Level-sensitive interrupt inputs: bit 0 = IRQ 1, ..., bit N-1 = IRQ N
    input  wire [NUM_SOURCES-1:0] irq_sources_i,

    output wire                   meip_o,
    output wire                   seip_o
);

    reg [2:0] prio [1:NUM_SOURCES];
    reg [NUM_SOURCES:1] claimed;
    reg [NUM_SOURCES:1] enable_m;
    reg [NUM_SOURCES:1] enable_s;
    reg [2:0] thresh_m;
    reg [2:0] thresh_s;

    wire [NUM_SOURCES:1] pending;
    genvar g;
    generate
        for (g = 1; g <= NUM_SOURCES; g = g + 1) begin : gen_pend
            assign pending[g] = irq_sources_i[g-1] && !claimed[g];
        end
    endgenerate

    // Combinational highest-priority selection for Context 0 (M) and Context 1 (S)
    reg [3:0] best_id_m, best_id_s;
    reg [2:0] best_prio_m, best_prio_s;
    integer i;

    always @(*) begin
        best_id_m   = 4'd0;
        best_prio_m = thresh_m;
        best_id_s   = 4'd0;
        best_prio_s = thresh_s;
        for (i = 1; i <= NUM_SOURCES; i = i + 1) begin
            if (pending[i] && enable_m[i] && (prio[i] > best_prio_m)) begin
                best_prio_m = prio[i];
                best_id_m   = i[3:0];
            end
            if (pending[i] && enable_s[i] && (prio[i] > best_prio_s)) begin
                best_prio_s = prio[i];
                best_id_s   = i[3:0];
            end
        end
    end

    assign meip_o = (best_id_m != 4'd0);
    assign seip_o = (best_id_s != 4'd0);

    wire [21:0] byte_addr = {wb_adr_i, 2'b00};
    wire        wb_valid  = wb_cyc_i && wb_stb_i && !wb_ack_o;

    always @(posedge clk) begin
        if (rst) begin
            for (i = 1; i <= NUM_SOURCES; i = i + 1) begin
                prio[i] <= 3'd0;
            end
            claimed  <= {NUM_SOURCES{1'b0}};
            enable_m <= {NUM_SOURCES{1'b0}};
            enable_s <= {NUM_SOURCES{1'b0}};
            thresh_m <= 3'd0;
            thresh_s <= 3'd0;
            wb_ack_o <= 1'b0;
            wb_dat_o <= 32'd0;
        end else begin
            wb_ack_o <= 1'b0;
            if (wb_valid) begin
                wb_ack_o <= 1'b1;
                if (wb_we_i) begin
                    // Priority registers: 0x000004 .. 0x00001C
                    if (byte_addr[21:6] == 16'h0000) begin
                        if (byte_addr[5:2] >= 4'd1 && byte_addr[5:2] <= NUM_SOURCES[3:0]) begin
                            if (wb_sel_i[0]) prio[byte_addr[5:2]] <= wb_dat_i[2:0];
                        end
                    end else begin
                        case (byte_addr)
                            22'h002000: if (wb_sel_i[0]) enable_m <= wb_dat_i[NUM_SOURCES:1];
                            22'h002080: if (wb_sel_i[0]) enable_s <= wb_dat_i[NUM_SOURCES:1];
                            22'h200000: if (wb_sel_i[0]) thresh_m <= wb_dat_i[2:0];
                            22'h201000: if (wb_sel_i[0]) thresh_s <= wb_dat_i[2:0];
                            22'h200004,
                            22'h201004: begin
                                // Complete: clear claimed bit
                                if (wb_dat_i[3:0] >= 4'd1 && wb_dat_i[3:0] <= NUM_SOURCES[3:0]) begin
                                    claimed[wb_dat_i[3:0]] <= 1'b0;
                                end
                            end
                            default: ;
                        endcase
                    end
                end else begin
                    // Read
                    wb_dat_o <= 32'd0;
                    if (byte_addr[21:6] == 16'h0000) begin
                        if (byte_addr[5:2] >= 4'd1 && byte_addr[5:2] <= NUM_SOURCES[3:0]) begin
                            wb_dat_o <= {29'd0, prio[byte_addr[5:2]]};
                        end
                    end else begin
                        case (byte_addr)
                            22'h001000: wb_dat_o <= {{(31-NUM_SOURCES){1'b0}}, pending, 1'b0};
                            22'h002000: wb_dat_o <= {{(31-NUM_SOURCES){1'b0}}, enable_m, 1'b0};
                            22'h002080: wb_dat_o <= {{(31-NUM_SOURCES){1'b0}}, enable_s, 1'b0};
                            22'h200000: wb_dat_o <= {29'd0, thresh_m};
                            22'h201000: wb_dat_o <= {29'd0, thresh_s};
                            22'h200004: begin
                                wb_dat_o <= {28'd0, best_id_m};
                                if (best_id_m != 4'd0) claimed[best_id_m] <= 1'b1;
                            end
                            22'h201004: begin
                                wb_dat_o <= {28'd0, best_id_s};
                                if (best_id_s != 4'd0) claimed[best_id_s] <= 1'b1;
                            end
                            default: wb_dat_o <= 32'd0;
                        endcase
                    end
                end
            end
        end
    end

endmodule
