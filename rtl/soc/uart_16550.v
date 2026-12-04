// =============================================================================
// NS16550A Compatible UART - Wishbone B4 Slave (reg-shift = 2)
// Base Address: 0xF100_0000
// Compatible with mainline OpenSBI (ns16550a) and Linux 8250 serial driver
// =============================================================================
`timescale 1ns/1ps

module uart_16550 #(
    parameter integer CLK_FREQ    = 50_000_000,
    parameter integer BAUD_RATE   = 115200,
    parameter integer FIFO_DEPTH  = 16,
    parameter         SIM_FAST    = 1'b0
)(
    input  wire        clk,
    input  wire        rst,

    // Wishbone B4 Slave (word offset [4:2] selects 16550 reg 0..7)
    input  wire        wb_cyc_i,
    input  wire        wb_stb_i,
    input  wire        wb_we_i,
    input  wire [2:0]  wb_adr_i,
    input  wire [31:0] wb_dat_i,
    input  wire [3:0]  wb_sel_i,
    output reg  [31:0] wb_dat_o,
    output reg         wb_ack_o,

    output wire        irq_o,
    output reg         tx_o,
    input  wire        rx_i
);

    localparam integer DEFAULT_DIV = (CLK_FREQ / (16 * BAUD_RATE)) < 1 ? 1 : (CLK_FREQ / (16 * BAUD_RATE));

    // 16550 Registers
    reg [7:0]  ier;
    reg [7:0]  lcr;
    reg [7:0]  mcr;
    reg [7:0]  scr;
    reg [7:0]  dll;
    reg [7:0]  dlm;
    reg        fcr_fifo_en;

    wire        dlab    = lcr[7];
    wire [15:0] divisor = SIM_FAST ? 16'd1 : (({dlm, dll} == 16'd0) ? 16'd1 : {dlm, dll});

    // 16x baud tick generator
    reg [15:0] baud_cnt;
    wire       tick_16x = (baud_cnt == 16'd0);

    always @(posedge clk) begin
        if (rst) begin
            baud_cnt <= DEFAULT_DIV[15:0] - 16'd1;
        end else if (baud_cnt == 16'd0) begin
            baud_cnt <= divisor - 16'd1;
        end else begin
            baud_cnt <= baud_cnt - 16'd1;
        end
    end

    // TX FIFO (16 bytes)
    reg [7:0] tx_fifo [0:FIFO_DEPTH-1];
    reg [4:0] tx_wr_ptr, tx_rd_ptr;
    wire [4:0] tx_count = tx_wr_ptr - tx_rd_ptr;
    wire       tx_empty = (tx_count == 5'd0);
    wire       tx_full  = (tx_count == FIFO_DEPTH[4:0]);

    // RX FIFO (16 bytes)
    reg [7:0] rx_fifo [0:FIFO_DEPTH-1];
    reg [4:0] rx_wr_ptr, rx_rd_ptr;
    wire [4:0] rx_count = rx_wr_ptr - rx_rd_ptr;
    wire       rx_empty = (rx_count == 5'd0);
    wire       rx_full  = (rx_count == FIFO_DEPTH[4:0]);

    // TX state machine (16x oversampling)
    reg        tx_busy;
    reg [3:0]  tx_sub_cnt;
    reg [3:0]  tx_bit_cnt;
    reg [9:0]  tx_shift; // {stop=1, data[7:0], start=0}
    reg        tx_pop;

    always @(posedge clk) begin
        if (rst) begin
            tx_busy    <= 1'b0;
            tx_sub_cnt <= 4'd0;
            tx_bit_cnt <= 4'd0;
            tx_shift   <= 10'h3FF;
            tx_o       <= 1'b1;
            tx_pop     <= 1'b0;
        end else begin
            tx_pop <= 1'b0;
            if (!tx_busy) begin
                tx_o <= 1'b1;
                if (!tx_empty) begin
                    tx_shift   <= {1'b1, tx_fifo[tx_rd_ptr[3:0]], 1'b0};
                    tx_busy    <= 1'b1;
                    tx_sub_cnt <= 4'd15;
                    tx_bit_cnt <= 4'd9;
                    tx_o       <= 1'b0; // start bit immediately
                    tx_pop     <= 1'b1;
                end
            end else if (tick_16x) begin
                if (tx_sub_cnt == 4'd0) begin
                    if (tx_bit_cnt == 4'd0) begin
                        tx_busy <= 1'b0;
                        tx_o    <= 1'b1;
                    end else begin
                        tx_shift   <= {1'b1, tx_shift[9:1]};
                        tx_o       <= tx_shift[1];
                        tx_bit_cnt <= tx_bit_cnt - 4'd1;
                        tx_sub_cnt <= 4'd15;
                    end
                end else begin
                    tx_sub_cnt <= tx_sub_cnt - 4'd1;
                end
            end
        end
    end

    // RX 2-FF synchronizer + 16x oversampling state machine
    reg [1:0]  rx_sync;
    wire       rx_in = rx_sync[1];
    reg        rx_busy;
    reg [3:0]  rx_sub_cnt;
    reg [3:0]  rx_bit_cnt;
    reg [7:0]  rx_shift;
    reg        rx_push;
    reg [7:0]  rx_push_data;

    always @(posedge clk) begin
        if (rst) begin
            rx_sync      <= 2'b11;
            rx_busy      <= 1'b0;
            rx_sub_cnt   <= 4'd0;
            rx_bit_cnt   <= 4'd0;
            rx_shift     <= 8'd0;
            rx_push      <= 1'b0;
            rx_push_data <= 8'd0;
        end else begin
            rx_sync <= {rx_sync[0], rx_i};
            rx_push <= 1'b0;
            if (!rx_busy) begin
                if (rx_in == 1'b0) begin
                    rx_busy    <= 1'b1;
                    rx_sub_cnt <= 4'd7; // sample mid start-bit
                    rx_bit_cnt <= 4'd0;
                end
            end else if (tick_16x) begin
                if (rx_sub_cnt == 4'd0) begin
                    if (rx_bit_cnt == 4'd0) begin
                        // Verify start bit still low
                        if (rx_in == 1'b0) begin
                            rx_bit_cnt <= 4'd1;
                            rx_sub_cnt <= 4'd15;
                        end else begin
                            rx_busy <= 1'b0;
                        end
                    end else if (rx_bit_cnt <= 4'd8) begin
                        rx_shift   <= {rx_in, rx_shift[7:1]};
                        rx_bit_cnt <= rx_bit_cnt + 4'd1;
                        rx_sub_cnt <= 4'd15;
                    end else begin
                        // Stop bit
                        rx_busy <= 1'b0;
                        if (rx_in == 1'b1) begin
                            rx_push      <= 1'b1;
                            rx_push_data <= rx_shift;
                        end
                    end
                end else begin
                    rx_sub_cnt <= rx_sub_cnt - 4'd1;
                end
            end
        end
    end

    // Interrupt logic (RX data available has higher priority than TX holding empty)
    wire irq_rx = ier[0] && !rx_empty;
    wire irq_tx = ier[1] && tx_empty;
    assign irq_o = irq_rx || irq_tx;

    wire [7:0] iir_val = irq_rx ? {fcr_fifo_en, fcr_fifo_en, 6'b00_0100} :
                         irq_tx ? {fcr_fifo_en, fcr_fifo_en, 6'b00_0010} :
                                  {fcr_fifo_en, fcr_fifo_en, 6'b00_0001};

    wire [7:0] lsr_val = {1'b0, (tx_empty && !tx_busy), !tx_full, 4'b0000, !rx_empty};

    // Wishbone register interface + FIFO pointer updates
    wire wb_valid = wb_cyc_i && wb_stb_i && !wb_ack_o;

    always @(posedge clk) begin
        if (rst) begin
            ier         <= 8'h00;
            lcr         <= 8'h03; // 8N1
            mcr         <= 8'h00;
            scr         <= 8'h00;
            dll         <= DEFAULT_DIV[7:0];
            dlm         <= DEFAULT_DIV[15:8];
            fcr_fifo_en <= 1'b1;
            tx_wr_ptr   <= 5'd0;
            tx_rd_ptr   <= 5'd0;
            rx_wr_ptr   <= 5'd0;
            rx_rd_ptr   <= 5'd0;
            wb_ack_o    <= 1'b0;
            wb_dat_o    <= 32'd0;
        end else begin
            wb_ack_o <= 1'b0;

            if (tx_pop) begin
                tx_rd_ptr <= tx_rd_ptr + 5'd1;
            end
            if (rx_push && !rx_full) begin
                rx_fifo[rx_wr_ptr[3:0]] <= rx_push_data;
                rx_wr_ptr               <= rx_wr_ptr + 5'd1;
            end

            if (wb_valid) begin
                wb_ack_o <= 1'b1;
                if (wb_we_i) begin
                    if (wb_sel_i[0]) begin
                        case (wb_adr_i)
                            3'd0: begin
                                if (dlab) begin
                                    dll <= wb_dat_i[7:0];
                                end else if (!tx_full) begin
                                    tx_fifo[tx_wr_ptr[3:0]] <= wb_dat_i[7:0];
                                    tx_wr_ptr               <= tx_wr_ptr + 5'd1;
                                end
                            end
                            3'd1: begin
                                if (dlab) dlm <= wb_dat_i[7:0];
                                else      ier <= wb_dat_i[7:0];
                            end
                            3'd2: begin
                                fcr_fifo_en <= wb_dat_i[0];
                                if (wb_dat_i[1]) begin
                                    rx_wr_ptr <= 5'd0;
                                    rx_rd_ptr <= 5'd0;
                                end
                                if (wb_dat_i[2]) begin
                                    tx_wr_ptr <= 5'd0;
                                    tx_rd_ptr <= 5'd0;
                                end
                            end
                            3'd3: lcr <= wb_dat_i[7:0];
                            3'd4: mcr <= wb_dat_i[7:0];
                            3'd7: scr <= wb_dat_i[7:0];
                            default: ;
                        endcase
                    end
                end else begin
                    case (wb_adr_i)
                        3'd0: begin
                            if (dlab) begin
                                wb_dat_o <= {24'd0, dll};
                            end else begin
                                wb_dat_o <= {24'd0, rx_empty ? 8'd0 : rx_fifo[rx_rd_ptr[3:0]]};
                                if (!rx_empty) rx_rd_ptr <= rx_rd_ptr + 5'd1;
                            end
                        end
                        3'd1: wb_dat_o <= {24'd0, dlab ? dlm : ier};
                        3'd2: wb_dat_o <= {24'd0, iir_val};
                        3'd3: wb_dat_o <= {24'd0, lcr};
                        3'd4: wb_dat_o <= {24'd0, mcr};
                        3'd5: wb_dat_o <= {24'd0, lsr_val};
                        3'd6: wb_dat_o <= 32'h0000_00B0; // MSR: DCD/DSR/CTS asserted
                        3'd7: wb_dat_o <= {24'd0, scr};
                    endcase
                end
            end
        end
    end

endmodule
