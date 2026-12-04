// =============================================================================
// USB 1.1 Full-Speed (12 Mbps) Soft PHY for 48.000 MHz Clock Domain
// - 4x oversampling DPLL clock recovery
// - NRZI encode/decode + bit-stuffing / bit-unstuffing
// - SYNC / EOP / USB Reset (SE0) detection and generation
// =============================================================================
`timescale 1ns/1ps

module usb_fs_phy #(
    parameter integer RESET_CYCLES = 480  // 10 us @ 48 MHz (real USB reset >= 10 ms)
)(
    input  wire       clk_48m,
    input  wire       rst,

    // Raw differential pins (3.3V CMOS)
    input  wire       usb_dp_i,
    input  wire       usb_dm_i,
    output reg        usb_dp_o,
    output reg        usb_dm_o,
    output reg        usb_oe_o,

    // Bus Reset indicator (high while SE0 >= RESET_CYCLES)
    output reg        usb_reset_o,

    // Receiver byte stream (48 MHz domain)
    output reg        rx_active_o,
    output reg        rx_valid_o,
    output reg  [7:0] rx_data_o,
    output reg        rx_eop_o,
    output reg        rx_err_o,

    // Transmitter byte stream (48 MHz domain)
    input  wire       tx_valid_i,
    input  wire [7:0] tx_data_i,
    output reg        tx_ready_o,
    output reg        tx_busy_o
);

    // -------------------------------------------------------------------------
    // 1. 2-Stage Input Synchronizer & Bus State Decode
    // -------------------------------------------------------------------------
    reg [2:0] dp_sync, dm_sync;
    always @(posedge clk_48m) begin
        if (rst) begin
            dp_sync <= 3'b111;
            dm_sync <= 3'b000;
        end else begin
            dp_sync <= {dp_sync[1:0], usb_dp_i};
            dm_sync <= {dm_sync[1:0], usb_dm_i};
        end
    end

    wire dp_cur  = dp_sync[1];
    wire dm_cur  = dm_sync[1];
    wire dp_prev = dp_sync[2];
    wire dm_prev = dm_sync[2];

    wire line_j   =  dp_cur && !dm_cur;
    wire line_k   = !dp_cur &&  dm_cur;
    wire line_se0 = !dp_cur && !dm_cur;
    wire line_se1 =  dp_cur &&  dm_cur;
    wire line_edge = (dp_cur != dp_prev) || (dm_cur != dm_prev);

    // -------------------------------------------------------------------------
    // 2. USB Reset Detector (sustained SE0 while not transmitting)
    // -------------------------------------------------------------------------
    reg [15:0] se0_cnt;
    always @(posedge clk_48m) begin
        if (rst || usb_oe_o) begin
            se0_cnt     <= 16'd0;
            usb_reset_o <= 1'b0;
        end else if (line_se0) begin
            if (se0_cnt < RESET_CYCLES[15:0])
                se0_cnt <= se0_cnt + 16'd1;
            else
                usb_reset_o <= 1'b1;
        end else begin
            se0_cnt     <= 16'd0;
            usb_reset_o <= 1'b0;
        end
    end

    // -------------------------------------------------------------------------
    // 3. 4x Oversampling DPLL & Receiver FSM
    // -------------------------------------------------------------------------
    reg [1:0] dpll_cnt;
    wire      sample_en = (dpll_cnt == 2'd1);

    always @(posedge clk_48m) begin
        if (rst || usb_oe_o) begin
            dpll_cnt <= 2'd0;
        end else if (line_edge) begin
            dpll_cnt <= 2'd0;
        end else begin
            dpll_cnt <= dpll_cnt + 2'd1;
        end
    end

    localparam [1:0] RX_IDLE = 2'd0;
    localparam [1:0] RX_SYNC = 2'd1;
    localparam [1:0] RX_DATA = 2'd2;
    localparam [1:0] RX_WAIT_J = 2'd3;

    reg [1:0] rx_state;
    reg [3:0] sync_k_cnt;
    reg       nrzi_prev_j;
    reg [2:0] rx_ones;
    reg [2:0] rx_bit_cnt;
    reg [7:0] rx_shift;
    reg       rx_eop_pending;

    always @(posedge clk_48m) begin
        if (rst || usb_oe_o || usb_reset_o) begin
            rx_state       <= RX_IDLE;
            rx_active_o    <= 1'b0;
            rx_valid_o     <= 1'b0;
            rx_data_o      <= 8'd0;
            rx_eop_o       <= 1'b0;
            rx_err_o       <= 1'b0;
            sync_k_cnt     <= 4'd0;
            nrzi_prev_j    <= 1'b1;
            rx_ones        <= 3'd0;
            rx_bit_cnt     <= 3'd0;
            rx_shift       <= 8'd0;
            rx_eop_pending <= 1'b0;
        end else begin
            rx_valid_o <= 1'b0;
            rx_eop_o   <= 1'b0;
            rx_err_o   <= 1'b0;

            if (sample_en) begin
                case (rx_state)
                    RX_IDLE: begin
                        rx_active_o    <= 1'b0;
                        rx_eop_pending <= 1'b0;
                        if (line_k) begin
                            rx_state    <= RX_SYNC;
                            sync_k_cnt  <= 4'd1;
                            nrzi_prev_j <= 1'b0; // K
                        end
                    end

                    RX_SYNC: begin
                        if (line_se0 || line_se1) begin
                            rx_state <= RX_WAIT_J;
                        end else if (line_k && !nrzi_prev_j) begin
                            // Two consecutive K's = end of SYNC (0x80)
                            if (sync_k_cnt >= 4'd3) begin
                                rx_state    <= RX_DATA;
                                rx_active_o <= 1'b1;
                                nrzi_prev_j <= 1'b0; // K
                                rx_ones     <= 3'd1; // SYNC ended with '1' (K->K)
                                rx_bit_cnt  <= 3'd0;
                                rx_shift    <= 8'd0;
                            end else begin
                                rx_state <= RX_WAIT_J;
                            end
                        end else if (line_j != nrzi_prev_j) begin
                            // Alternating J/K
                            nrzi_prev_j <= line_j;
                            if (sync_k_cnt < 4'd15)
                                sync_k_cnt <= sync_k_cnt + 4'd1;
                        end else begin
                            // Unexpected J-J
                            rx_state <= RX_IDLE;
                        end
                    end

                    RX_DATA: begin
                        if (line_se0) begin
                            // End of Packet (SE0): wait for trailing J before signaling rx_eop_o
                            rx_active_o <= 1'b0;
                            if (rx_bit_cnt != 3'd0) begin
                                rx_err_o       <= 1'b1;
                                rx_eop_pending <= 1'b0;
                            end else begin
                                rx_eop_pending <= 1'b1;
                            end
                            rx_state <= RX_WAIT_J;
                        end else if (line_se1) begin
                            rx_active_o    <= 1'b0;
                            rx_err_o       <= 1'b1;
                            rx_eop_pending <= 1'b0;
                            rx_state       <= RX_WAIT_J;
                        end else begin
                            // NRZI decode: same state = 1, transition = 0
                            nrzi_prev_j <= line_j;
                            if (rx_ones == 3'd6) begin
                                if (line_j == nrzi_prev_j) begin
                                    // Bit-stuff error (7th consecutive '1')
                                    rx_active_o    <= 1'b0;
                                    rx_err_o       <= 1'b1;
                                    rx_eop_pending <= 1'b0;
                                    rx_state       <= RX_WAIT_J;
                                end else begin
                                    // Valid stuffed '0' -> discard
                                    rx_ones <= 3'd0;
                                end
                            end else begin
                                if (line_j == nrzi_prev_j)
                                    rx_ones <= rx_ones + 3'd1;
                                else
                                    rx_ones <= 3'd0;

                                rx_shift <= {(line_j == nrzi_prev_j), rx_shift[7:1]};
                                if (rx_bit_cnt == 3'd7) begin
                                    rx_data_o  <= {(line_j == nrzi_prev_j), rx_shift[7:1]};
                                    rx_valid_o <= 1'b1;
                                    rx_bit_cnt <= 3'd0;
                                end else begin
                                    rx_bit_cnt <= rx_bit_cnt + 3'd1;
                                end
                            end
                        end
                    end

                    RX_WAIT_J: begin
                        rx_active_o <= 1'b0;
                        if (line_j) begin
                            if (rx_eop_pending)
                                rx_eop_o <= 1'b1;
                            rx_eop_pending <= 1'b0;
                            rx_state       <= RX_IDLE;
                        end
                    end
                endcase
            end
        end
    end

    // -------------------------------------------------------------------------
    // 4. Transmitter FSM (48 MHz / 4 = 12 Mbps, SYNC + NRZI + Bit-Stuff + EOP)
    // -------------------------------------------------------------------------
    localparam [2:0] TX_IDLE  = 3'd0;
    localparam [2:0] TX_SYNC  = 3'd1;
    localparam [2:0] TX_DATA  = 3'd2;
    localparam [2:0] TX_EOP0  = 3'd3;
    localparam [2:0] TX_EOP1  = 3'd4;
    localparam [2:0] TX_EOP_J = 3'd5;

    reg [2:0] tx_state;
    reg [1:0] tx_div;
    reg [2:0] tx_bit_idx;
    reg [7:0] tx_shift;
    reg       tx_nrzi_j;
    reg [2:0] tx_ones;

    wire tx_tick = (tx_div == 2'd3);

    always @(posedge clk_48m) begin
        if (rst) begin
            tx_state   <= TX_IDLE;
            tx_div     <= 2'd0;
            tx_bit_idx <= 3'd0;
            tx_shift   <= 8'd0;
            tx_nrzi_j  <= 1'b1;
            tx_ones    <= 3'd0;
            usb_dp_o   <= 1'b1;
            usb_dm_o   <= 1'b0;
            usb_oe_o   <= 1'b0;
            tx_ready_o <= 1'b0;
            tx_busy_o  <= 1'b0;
        end else begin
            tx_ready_o <= 1'b0;

            case (tx_state)
                TX_IDLE: begin
                    usb_oe_o  <= 1'b0;
                    usb_dp_o  <= 1'b1;
                    usb_dm_o  <= 1'b0;
                    tx_busy_o <= 1'b0;
                    tx_div    <= 2'd0;
                    if (tx_valid_i) begin
                        // Start SYNC (0x80 LSB-first -> K,J,K,J,K,J,K,K)
                        usb_oe_o   <= 1'b1;
                        tx_busy_o  <= 1'b1;
                        tx_state   <= TX_SYNC;
                        tx_bit_idx <= 3'd0;
                        tx_nrzi_j  <= 1'b0; // First SYNC bit is '0' -> toggle from J(1) to K(0)
                        usb_dp_o   <= 1'b0;
                        usb_dm_o   <= 1'b1;
                        tx_ones    <= 3'd0;
                        tx_div     <= 2'd0;
                    end
                end

                TX_SYNC: begin
                    tx_div <= tx_div + 2'd1;
                    if (tx_tick) begin
                        if (tx_bit_idx == 3'd7) begin
                            // SYNC finished (last bit was K = '1', so tx_ones = 1)
                            if (tx_valid_i) begin
                                tx_ready_o <= 1'b1;
                                // Transmit bit 0 of tx_data_i immediately
                                if (tx_data_i[0]) begin
                                    tx_ones <= tx_ones + 3'd1;
                                    // NRZI '1': keep level
                                    usb_dp_o <= tx_nrzi_j;
                                    usb_dm_o <= ~tx_nrzi_j;
                                end else begin
                                    tx_ones   <= 3'd0;
                                    tx_nrzi_j <= ~tx_nrzi_j;
                                    usb_dp_o  <= ~tx_nrzi_j;
                                    usb_dm_o  <= tx_nrzi_j;
                                end
                                tx_shift   <= {1'b0, tx_data_i[7:1]};
                                tx_bit_idx <= 3'd1;
                                tx_state   <= TX_DATA;
                            end else begin
                                tx_state <= TX_EOP0;
                                usb_dp_o <= 1'b0;
                                usb_dm_o <= 1'b0;
                            end
                        end else begin
                            tx_bit_idx <= tx_bit_idx + 3'd1;
                            // SYNC bits 0..6 are '0' (toggle), bit 7 is '1' (hold K)
                            if (tx_bit_idx == 3'd6) begin
                                // Next bit is bit 7 ('1') -> hold K
                                tx_ones  <= 3'd1;
                                usb_dp_o <= tx_nrzi_j;
                                usb_dm_o <= ~tx_nrzi_j;
                            end else begin
                                // Toggle J <-> K
                                tx_nrzi_j <= ~tx_nrzi_j;
                                usb_dp_o  <= ~tx_nrzi_j;
                                usb_dm_o  <= tx_nrzi_j;
                            end
                        end
                    end
                end

                TX_DATA: begin
                    tx_div <= tx_div + 2'd1;
                    if (tx_tick) begin
                        if (tx_ones == 3'd6) begin
                            // Mandatory bit-stuff '0' (toggle NRZI, do not advance byte)
                            tx_ones   <= 3'd0;
                            tx_nrzi_j <= ~tx_nrzi_j;
                            usb_dp_o  <= ~tx_nrzi_j;
                            usb_dm_o  <= tx_nrzi_j;
                        end else if (tx_bit_idx == 3'd0) begin
                            // Current byte finished; fetch next or send EOP
                            if (tx_valid_i) begin
                                tx_ready_o <= 1'b1;
                                if (tx_data_i[0]) begin
                                    tx_ones  <= tx_ones + 3'd1;
                                    usb_dp_o <= tx_nrzi_j;
                                    usb_dm_o <= ~tx_nrzi_j;
                                end else begin
                                    tx_ones   <= 3'd0;
                                    tx_nrzi_j <= ~tx_nrzi_j;
                                    usb_dp_o  <= ~tx_nrzi_j;
                                    usb_dm_o  <= tx_nrzi_j;
                                end
                                tx_shift   <= {1'b0, tx_data_i[7:1]};
                                tx_bit_idx <= 3'd1;
                            end else begin
                                tx_state <= TX_EOP0;
                                usb_dp_o <= 1'b0;
                                usb_dm_o <= 1'b0;
                            end
                        end else begin
                            if (tx_shift[0]) begin
                                tx_ones  <= tx_ones + 3'd1;
                                usb_dp_o <= tx_nrzi_j;
                                usb_dm_o <= ~tx_nrzi_j;
                            end else begin
                                tx_ones   <= 3'd0;
                                tx_nrzi_j <= ~tx_nrzi_j;
                                usb_dp_o  <= ~tx_nrzi_j;
                                usb_dm_o  <= tx_nrzi_j;
                            end
                            tx_shift   <= {1'b0, tx_shift[7:1]};
                            tx_bit_idx <= tx_bit_idx + 3'd1; // wraps 7 -> 0
                        end
                    end
                end

                TX_EOP0: begin
                    tx_div <= tx_div + 2'd1;
                    if (tx_tick) begin
                        tx_state <= TX_EOP1;
                        usb_dp_o <= 1'b0;
                        usb_dm_o <= 1'b0;
                    end
                end

                TX_EOP1: begin
                    tx_div <= tx_div + 2'd1;
                    if (tx_tick) begin
                        tx_state <= TX_EOP_J;
                        usb_dp_o <= 1'b1;
                        usb_dm_o <= 1'b0;
                    end
                end

                TX_EOP_J: begin
                    tx_div <= tx_div + 2'd1;
                    if (tx_tick) begin
                        tx_state  <= TX_IDLE;
                        usb_oe_o  <= 1'b0;
                        tx_busy_o <= 1'b0;
                    end
                end

                default: tx_state <= TX_IDLE;
            endcase
        end
    end

endmodule
