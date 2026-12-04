// =============================================================================
// Compact SPI Mode-0 Master for W25Q64JVSSIQ SPI NOR Flash
// Base Address: 0xF101_0000
//   +0x00 : TXRX8   (W: start 8-bit xfer, R: last received 8-bit byte)
//   +0x04 : STATUS  (bit0=BUSY, bit1=IRQ_PENDING)
//   +0x08 : CTRL    (bit0=CS_N [1=high/idle], bit1=IRQ_EN, bit[15:8]=CLK_DIV)
//   +0x0C : TXRX32  (W: start 32-bit MSB-first xfer, R: last 32-bit word)
// =============================================================================
`timescale 1ns/1ps

module spi_master #(
    parameter [7:0] DEFAULT_DIV = 8'd1  // SCK = clk / (2*(div+1)) -> 12.5MHz @ 50MHz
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

    output wire        irq_o,
    output reg         spi_cs_n_o,
    output reg         spi_sck_o,
    output wire        spi_mosi_o,
    input  wire        spi_miso_i
);

    reg        irq_en;
    reg        irq_pend;
    reg [7:0]  clk_div;
    reg [7:0]  div_cnt;

    reg        busy;
    reg [5:0]  bit_cnt;
    reg [31:0] tx_shift;
    reg [31:0] rx_shift;
    reg [31:0] rx_result;

    assign spi_mosi_o = tx_shift[31];
    assign irq_o      = irq_en && irq_pend;

    wire wb_valid = wb_cyc_i && wb_stb_i && !wb_ack_o;

    always @(posedge clk) begin
        if (rst) begin
            spi_cs_n_o <= 1'b1;
            spi_sck_o  <= 1'b0;
            irq_en     <= 1'b0;
            irq_pend   <= 1'b0;
            clk_div    <= DEFAULT_DIV;
            div_cnt    <= 8'd0;
            busy       <= 1'b0;
            bit_cnt    <= 6'd0;
            tx_shift   <= 32'd0;
            rx_shift   <= 32'd0;
            rx_result  <= 32'd0;
            wb_ack_o   <= 1'b0;
            wb_dat_o   <= 32'd0;
        end else begin
            wb_ack_o <= 1'b0;

            // SPI shift engine (true Mode 0: sample MISO on rising, shift MOSI on falling)
            if (busy) begin
                if (div_cnt == 8'd0) begin
                    div_cnt <= clk_div;
                    if (spi_sck_o == 1'b0) begin
                        // Rising edge: sample MISO (hold MOSI stable!)
                        spi_sck_o <= 1'b1;
                        rx_shift  <= {rx_shift[30:0], spi_miso_i};
                    end else begin
                        // Falling edge: shift out next MOSI bit
                        spi_sck_o <= 1'b0;
                        tx_shift  <= {tx_shift[30:0], 1'b0};
                        if (bit_cnt == 6'd1) begin
                            busy      <= 1'b0;
                            rx_result <= rx_shift;
                            irq_pend  <= 1'b1;
                        end
                        bit_cnt <= bit_cnt - 6'd1;
                    end
                end else begin
                    div_cnt <= div_cnt - 8'd1;
                end
            end

            // Wishbone access
            if (wb_valid) begin
                wb_ack_o <= 1'b1;
                if (wb_we_i) begin
                    case (wb_adr_i)
                        2'd0: begin
                            if (!busy) begin
                                tx_shift  <= {wb_dat_i[7:0], 24'd0};
                                rx_shift  <= 32'd0;
                                bit_cnt   <= 6'd8;
                                div_cnt   <= clk_div;
                                spi_sck_o <= 1'b0;
                                busy      <= 1'b1;
                                irq_pend  <= 1'b0;
                            end
                        end
                        2'd1: begin
                            if (wb_sel_i[0] && wb_dat_i[1]) irq_pend <= 1'b0;
                        end
                        2'd2: begin
                            if (wb_sel_i[0]) begin
                                spi_cs_n_o <= wb_dat_i[0];
                                irq_en     <= wb_dat_i[1];
                            end
                            if (wb_sel_i[1]) begin
                                clk_div <= wb_dat_i[15:8];
                            end
                        end
                        2'd3: begin
                            if (!busy) begin
                                tx_shift  <= wb_dat_i;
                                rx_shift  <= 32'd0;
                                bit_cnt   <= 6'd32;
                                div_cnt   <= clk_div;
                                spi_sck_o <= 1'b0;
                                busy      <= 1'b1;
                                irq_pend  <= 1'b0;
                            end
                        end
                    endcase
                end else begin
                    case (wb_adr_i)
                        2'd0: wb_dat_o <= {24'd0, rx_result[7:0]};
                        2'd1: wb_dat_o <= {30'd0, irq_pend, busy};
                        2'd2: wb_dat_o <= {16'd0, clk_div, 6'd0, irq_en, spi_cs_n_o};
                        2'd3: wb_dat_o <= rx_result;
                    endcase
                end
            end
        end
    end

endmodule
