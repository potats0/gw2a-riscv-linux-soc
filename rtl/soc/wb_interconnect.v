// =============================================================================
// Wishbone B4 2-Master (dBus / iBus) to 10-Slave Interconnect
// Memory Map (VexRiscv_Linux_8K: addr[31]=0 cached, addr[31]=1 uncached IO):
//   0x0000_0000 - 0x0000_3FFF : BootROM (16 KiB)
//   0x1000_0000 - 0x1000_3FFF : BootSRAM (16 KiB)
//   0x4000_0000 - 0x4FFF_FFFF : DDR3 Main RAM (256 MiB)
//   0xF000_0000 - 0xF000_FFFF : CLINT (1 MHz mtime + hardware utime)
//   0xF0C0_0000 - 0xF0FF_FFFF : PLIC (7 IRQs, M/S contexts)
//   0xF100_0000 - 0xF100_00FF : UART0 (NS16550A, IRQ 1)
//   0xF101_0000 - 0xF101_00FF : SPI0 Flash Master (W25Q64, IRQ 2)
//   0xF102_0000 - 0xF102_1FFF : GD32 ARM-SD Bridge (4 KiB batch, IRQ 3)
//   0xF103_0000 - 0xF103_00FF : GPIO / SysCtrl (IRQ 4)
//   0xF104_0000 - 0xF104_1FFF : USB 1.1 CDC-ECM Virtual NIC (IRQ 5)
// =============================================================================
`timescale 1ns/1ps

module wb_interconnect (
    input  wire        clk,
    input  wire        rst,

    // Master 0: VexRiscv iBus (Instruction)
    input  wire        ibus_cyc_i,
    input  wire        ibus_stb_i,
    input  wire        ibus_we_i,
    input  wire [29:0] ibus_adr_i,
    input  wire [31:0] ibus_dat_i,
    input  wire [3:0]  ibus_sel_i,
    output wire [31:0] ibus_dat_o,
    output wire        ibus_ack_o,
    output wire        ibus_err_o,

    // Master 1: VexRiscv dBus (Data / MMU PTW, higher priority)
    input  wire        dbus_cyc_i,
    input  wire        dbus_stb_i,
    input  wire        dbus_we_i,
    input  wire [29:0] dbus_adr_i,
    input  wire [31:0] dbus_dat_i,
    input  wire [3:0]  dbus_sel_i,
    output wire [31:0] dbus_dat_o,
    output wire        dbus_ack_o,
    output wire        dbus_err_o,

    // Shared bus outputs to slaves
    output wire        s_we_o,
    output wire [29:0] s_adr_o,
    output wire [31:0] s_dat_o,
    output wire [3:0]  s_sel_o,

    // Slave 0: BootROM
    output wire        rom_cyc_o,
    output wire        rom_stb_o,
    input  wire [31:0] rom_dat_i,
    input  wire        rom_ack_i,

    // Slave 1: BootSRAM
    output wire        sram_cyc_o,
    output wire        sram_stb_o,
    input  wire [31:0] sram_dat_i,
    input  wire        sram_ack_i,

    // Slave 2: DDR3
    output wire        ddr_cyc_o,
    output wire        ddr_stb_o,
    input  wire [31:0] ddr_dat_i,
    input  wire        ddr_ack_i,

    // Slave 3: CLINT
    output wire        clint_cyc_o,
    output wire        clint_stb_o,
    input  wire [31:0] clint_dat_i,
    input  wire        clint_ack_i,

    // Slave 4: PLIC
    output wire        plic_cyc_o,
    output wire        plic_stb_o,
    input  wire [31:0] plic_dat_i,
    input  wire        plic_ack_i,

    // Slave 5: UART0
    output wire        uart_cyc_o,
    output wire        uart_stb_o,
    input  wire [31:0] uart_dat_i,
    input  wire        uart_ack_i,

    // Slave 6: SPI0 Flash
    output wire        spi_cyc_o,
    output wire        spi_stb_o,
    input  wire [31:0] spi_dat_i,
    input  wire        spi_ack_i,

    // Slave 7: GD32 SD Bridge
    output wire        gd32_cyc_o,
    output wire        gd32_stb_o,
    input  wire [31:0] gd32_dat_i,
    input  wire        gd32_ack_i,

    // Slave 8: GPIO / SysCtrl
    output wire        gpio_cyc_o,
    output wire        gpio_stb_o,
    input  wire [31:0] gpio_dat_i,
    input  wire        gpio_ack_i,

    // Slave 9: USB CDC-ECM Virtual NIC (0xF104_0000 - 0xF104_FFFF)
    output wire        usb_cyc_o,
    output wire        usb_stb_o,
    input  wire [31:0] usb_dat_i,
    input  wire        usb_ack_i
);

    // -------------------------------------------------------------------------
    // Lock-until-CYC-deasserted Arbiter (preserves VexRiscv cache-line bursts)
    // grant_d = 1 -> dBus owns bus; grant_d = 0 -> iBus owns bus
    // -------------------------------------------------------------------------
    reg grant_d;
    reg bus_locked;

    wire active_d = bus_locked ? grant_d : dbus_cyc_i;

    always @(posedge clk) begin
        if (rst) begin
            grant_d    <= 1'b1;
            bus_locked <= 1'b0;
        end else begin
            if (!bus_locked) begin
                if (dbus_cyc_i) begin
                    grant_d    <= 1'b1;
                    bus_locked <= 1'b1;
                end else if (ibus_cyc_i) begin
                    grant_d    <= 1'b0;
                    bus_locked <= 1'b1;
                end
            end else begin
                if (grant_d && !dbus_cyc_i) begin
                    if (ibus_cyc_i) begin
                        grant_d    <= 1'b0;
                        bus_locked <= 1'b1;
                    end else begin
                        bus_locked <= 1'b0;
                    end
                end else if (!grant_d && !ibus_cyc_i) begin
                    if (dbus_cyc_i) begin
                        grant_d    <= 1'b1;
                        bus_locked <= 1'b1;
                    end else begin
                        bus_locked <= 1'b0;
                    end
                end
            end
        end
    end

    wire        m_cyc = active_d ? dbus_cyc_i : ibus_cyc_i;
    wire        m_stb = active_d ? dbus_stb_i : ibus_stb_i;
    wire        m_we  = active_d ? dbus_we_i  : ibus_we_i;
    wire [29:0] m_adr = active_d ? dbus_adr_i : ibus_adr_i;
    wire [31:0] m_dat = active_d ? dbus_dat_i : ibus_dat_i;
    wire [3:0]  m_sel = active_d ? dbus_sel_i : ibus_sel_i;

    assign s_we_o  = m_we;
    assign s_adr_o = m_adr;
    assign s_dat_o = m_dat;
    assign s_sel_o = m_sel;

    // -------------------------------------------------------------------------
    // Address Decoder (byte_addr = {m_adr, 2'b00})
    // -------------------------------------------------------------------------
    wire [31:0] byte_addr = {m_adr, 2'b00};

    wire sel_rom   = (byte_addr[31:14] == 18'h00000);         // 0x0000_0000..0x0000_3FFF
    wire sel_sram  = (byte_addr[31:14] == 18'h04000);         // 0x1000_0000..0x1000_3FFF
    wire sel_ddr   = (byte_addr[31:28] == 4'h4);              // 0x4000_0000..0x4FFF_FFFF
    wire sel_clint = (byte_addr[31:16] == 16'hF000);          // 0xF000_0000..0xF000_FFFF
    wire sel_plic  = (byte_addr[31:22] == 10'b1111_0000_11);  // 0xF0C0_0000..0xF0FF_FFFF
    wire sel_uart  = (byte_addr[31:16] == 16'hF100);          // 0xF100_0000..0xF100_FFFF
    wire sel_spi   = (byte_addr[31:16] == 16'hF101);          // 0xF101_0000..0xF101_FFFF
    wire sel_gd32  = (byte_addr[31:16] == 16'hF102);          // 0xF102_0000..0xF102_FFFF
    wire sel_gpio  = (byte_addr[31:16] == 16'hF103);          // 0xF103_0000..0xF103_FFFF
    wire sel_usb   = (byte_addr[31:16] == 16'hF104);          // 0xF104_0000..0xF104_FFFF

    wire sel_any = sel_rom | sel_sram | sel_ddr | sel_clint | sel_plic |
                   sel_uart | sel_spi | sel_gd32 | sel_gpio | sel_usb;

    assign rom_cyc_o   = m_cyc && sel_rom;
    assign rom_stb_o   = m_stb && sel_rom;
    assign sram_cyc_o  = m_cyc && sel_sram;
    assign sram_stb_o  = m_stb && sel_sram;
    assign ddr_cyc_o   = m_cyc && sel_ddr;
    assign ddr_stb_o   = m_stb && sel_ddr;
    assign clint_cyc_o = m_cyc && sel_clint;
    assign clint_stb_o = m_stb && sel_clint;
    assign plic_cyc_o  = m_cyc && sel_plic;
    assign plic_stb_o  = m_stb && sel_plic;
    assign uart_cyc_o  = m_cyc && sel_uart;
    assign uart_stb_o  = m_stb && sel_uart;
    assign spi_cyc_o   = m_cyc && sel_spi;
    assign spi_stb_o   = m_stb && sel_spi;
    assign gd32_cyc_o  = m_cyc && sel_gd32;
    assign gd32_stb_o  = m_stb && sel_gd32;
    assign gpio_cyc_o  = m_cyc && sel_gpio;
    assign gpio_stb_o  = m_stb && sel_gpio;
    assign usb_cyc_o   = m_cyc && sel_usb;
    assign usb_stb_o   = m_stb && sel_usb;

    // Unmapped address returns single-cycle ERR (never hangs bus)
    reg unmapped_err;
    always @(posedge clk) begin
        if (rst) unmapped_err <= 1'b0;
        else     unmapped_err <= m_cyc && m_stb && !sel_any && !unmapped_err;
    end

    wire [31:0] m_dat_r =
        sel_rom   ? rom_dat_i   :
        sel_sram  ? sram_dat_i  :
        sel_ddr   ? ddr_dat_i   :
        sel_clint ? clint_dat_i :
        sel_plic  ? plic_dat_i  :
        sel_uart  ? uart_dat_i  :
        sel_spi   ? spi_dat_i   :
        sel_gd32  ? gd32_dat_i  :
        sel_gpio  ? gpio_dat_i  :
        sel_usb   ? usb_dat_i   : 32'd0;

    wire m_ack =
        (sel_rom   && rom_ack_i)   ||
        (sel_sram  && sram_ack_i)  ||
        (sel_ddr   && ddr_ack_i)   ||
        (sel_clint && clint_ack_i) ||
        (sel_plic  && plic_ack_i)  ||
        (sel_uart  && uart_ack_i)  ||
        (sel_spi   && spi_ack_i)   ||
        (sel_gd32  && gd32_ack_i)  ||
        (sel_gpio  && gpio_ack_i)  ||
        (sel_usb   && usb_ack_i);

    assign dbus_dat_o = m_dat_r;
    assign ibus_dat_o = m_dat_r;
    assign dbus_ack_o =  active_d && m_ack;
    assign ibus_ack_o = !active_d && m_ack;
    assign dbus_err_o =  active_d && unmapped_err;
    assign ibus_err_o = !active_d && unmapped_err;

endmodule
