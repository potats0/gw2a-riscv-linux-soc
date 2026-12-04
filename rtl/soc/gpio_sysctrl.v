// =============================================================================
// GPIO & System Control Register Block - Wishbone B4 Slave
// Base Address: 0xF103_0000
//   +0x00 : LED_OUT    (bits [7:0], 1 = LED ON, active-low on board inverted here)
//   +0x04 : KEY_IN     (bits [1:0] = synchronized SW2/SW3, 1 = pressed)
//   +0x08 : SYS_STATUS (bit0=ddr3_calib_done, bit1=sim_mode, bits[31:16]=CLK_MHZ)
//   +0x0C : SOC_ID     (0x4731_5256 = "G1RV")
// =============================================================================
`timescale 1ns/1ps

module gpio_sysctrl #(
    parameter [15:0] SYS_CLK_MHZ = 16'd50,
    parameter        SIM_MODE    = 1'b0
)(
    input  wire        clk,
    input  wire        rst,

    input  wire        wb_cyc_i,
    input  wire        wb_stb_i,
    input  wire        wb_we_i,
    input  wire [1:0]  wb_adr_i,
    input  wire [31:0] wb_dat_i,
    input  wire [3:0]  wb_sel_i,
    output reg  [31:0] wb_dat_o,
    output reg         wb_ack_o,

    input  wire        ddr3_calib_done_i,
    input  wire [1:0]  key_n_i,     // Active-low board keys (SW2, SW3)
    output wire [7:0]  led_n_o,     // Active-low board LEDs
    output wire        irq_o
);

    reg [7:0] led_reg;
    reg [1:0] key_sync0, key_sync1, key_prev;
    reg       key_irq_pend;

    assign led_n_o = ~led_reg;
    assign irq_o   = key_irq_pend;

    wire [1:0] key_pressed = ~key_sync1;
    wire       wb_valid    = wb_cyc_i && wb_stb_i && !wb_ack_o;

    always @(posedge clk) begin
        if (rst) begin
            led_reg      <= 8'h01; // Power-on indicator LED0
            key_sync0    <= 2'b11;
            key_sync1    <= 2'b11;
            key_prev     <= 2'b00;
            key_irq_pend <= 1'b0;
            wb_ack_o     <= 1'b0;
            wb_dat_o     <= 32'd0;
        end else begin
            wb_ack_o  <= 1'b0;
            key_sync0 <= key_n_i;
            key_sync1 <= key_sync0;
            key_prev  <= key_pressed;

            if ((key_pressed & ~key_prev) != 2'b00) begin
                key_irq_pend <= 1'b1;
            end

            if (wb_valid) begin
                wb_ack_o <= 1'b1;
                if (wb_we_i) begin
                    case (wb_adr_i)
                        2'd0: if (wb_sel_i[0]) led_reg <= wb_dat_i[7:0];
                        2'd1: if (wb_sel_i[0] && wb_dat_i[0]) key_irq_pend <= 1'b0;
                        default: ;
                    endcase
                end else begin
                    case (wb_adr_i)
                        2'd0: wb_dat_o <= {24'd0, led_reg};
                        2'd1: wb_dat_o <= {29'd0, key_irq_pend, key_pressed};
                        2'd2: wb_dat_o <= {SYS_CLK_MHZ, 14'd0, SIM_MODE, ddr3_calib_done_i};
                        2'd3: wb_dat_o <= 32'h4731_5256; // "G1RV"
                    endcase
                end
            end
        end
    end

endmodule
