// =============================================================================
// Verilator Full-System Testbench for Lichuang-G1 VexRiscv Linux SoC
// Models:
//   - 256 MiB DDR3 RAM (0x4000_0000 .. 0x4FFF_FFFF)
//   - UART0 Console (16 clocks/bit in sim_top -> fast interactive Linux shell)
//   - W25Q64 SPI NOR Flash (optional --flash <file>)
//   - GD32F303 ARM-SD Bridge (optional --sdcard <file>, exact wire protocol)
// =============================================================================
#include <verilated.h>
#include "Vsim_top.h"

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <fstream>
#include <iostream>
#include <string>
#include <unistd.h>
#include <vector>

static constexpr size_t DDR_SIZE_BYTES = 256ULL * 1024 * 1024;
static constexpr uint32_t DDR_BASE     = 0x40000000U;
static constexpr int UART_BIT_CLKS     = 16; // Matches UART_BAUD_RATE=3125000 @ 50MHz

// -----------------------------------------------------------------------------
// Simple UART TX/RX Monitor (16 cycles/bit)
// -----------------------------------------------------------------------------
struct UartSim {
    // RX from DUT (DUT's uart_tx_o)
    int rx_state = 0; // 0=idle, 1..8=data, 9=stop
    int rx_cnt   = 0;
    uint8_t rx_byte = 0;
    std::string rx_tail;
    std::string queued_tx;
    bool prompt_seen = false;
    bool init_seen = false;
    uint64_t init_seen_cyc = 0;
    uint64_t done_after_cyc = 0;

    // TX to DUT (DUT's uart_rx_i)
    int tx_busy = 0;
    int tx_cnt  = 0;
    int tx_bit  = 0;
    uint16_t tx_shift = 0x3FF;

    uint8_t tick(uint8_t dut_tx, uint64_t cyc, const std::string &auto_cmds) {
        // Decode DUT TX -> host stdout
        if (rx_state == 0) {
            if (dut_tx == 0) {
                rx_state = 1;
                rx_cnt   = UART_BIT_CLKS + UART_BIT_CLKS / 2;
                rx_byte  = 0;
            }
        } else {
            if (--rx_cnt == 0) {
                if (rx_state <= 8) {
                    rx_byte |= (dut_tx & 1) << (rx_state - 1);
                    rx_state++;
                    rx_cnt = UART_BIT_CLKS;
                } else {
                    putchar(rx_byte);
                    fflush(stdout);
                    rx_tail.push_back((char)rx_byte);
                    if (rx_tail.size() > 64) rx_tail.erase(0, rx_tail.size() - 64);
                    if (!init_seen && rx_tail.find("Run /init") != std::string::npos) {
                        init_seen = true;
                        init_seen_cyc = cyc;
                        fprintf(stderr, "\n[TRACE] Saw 'Run /init' at cyc=%llu!\n", (unsigned long long)cyc);
                    }
                    if (!auto_cmds.empty()) {
                        if (!prompt_seen && (rx_tail.find("g1-linux# ") != std::string::npos ||
                                             rx_tail.find("]# ") != std::string::npos ||
                                             rx_tail.find("/ # ") != std::string::npos)) {
                            prompt_seen = true;
                            queued_tx = auto_cmds;
                        }
                    }
                    rx_state = 0;
                }
            }
        }

        // Encode queued auto_cmds or host stdin -> DUT RX
        if (!tx_busy) {
            unsigned char ch = 0;
            bool has_ch = false;
            if (!queued_tx.empty()) {
                ch = (unsigned char)queued_tx[0];
                queued_tx.erase(0, 1);
                has_ch = true;
                if (queued_tx.empty()) done_after_cyc = cyc + 25000000ULL;
            } else if (auto_cmds.empty() && read(STDIN_FILENO, &ch, 1) == 1) {
                has_ch = true;
            }
            if (has_ch) {
                tx_shift = (1U << 9) | ((uint16_t)ch << 1) | 0U;
                tx_busy  = 1;
                tx_bit   = 0;
                tx_cnt   = UART_BIT_CLKS;
            }
        } else {
            if (--tx_cnt == 0) {
                tx_shift >>= 1;
                tx_bit++;
                if (tx_bit >= 10) {
                    tx_busy = 0;
                } else {
                    tx_cnt = UART_BIT_CLKS;
                }
            }
        }
        return tx_busy ? (tx_shift & 1) : 1;
    }
};

// -----------------------------------------------------------------------------
// GD32F303 ARM-SD Bridge SPI0 Slave Model (matches gd32_sd_bridge.v protocol)
// -----------------------------------------------------------------------------
struct Gd32SdSim {
    std::vector<uint8_t> image;
    uint8_t prev_cs = 1, prev_sck = 0;
    int bit_cnt = 0;
    uint8_t rx_shift = 0, tx_shift = 0xFF;
    std::vector<uint8_t> rx_buf;
    std::vector<uint8_t> tx_buf;
    size_t tx_idx = 0;
    int busy_delay = 0;
    bool ready = false;
    bool irq   = false;
    bool sending_resp = false;

    void load(const std::string &path) {
        std::ifstream f(path, std::ios::binary | std::ios::ate);
        if (!f) { fprintf(stderr, "[GD32-SIM] Cannot open %s\n", path.c_str()); return; }
        size_t sz = f.tellg();
        f.seekg(0);
        image.resize(sz);
        f.read((char *)image.data(), sz);
        fprintf(stderr, "[GD32-SIM] Loaded SD card image %s (%zu bytes, %zu sectors)\n",
                path.c_str(), sz, sz / 512);
    }

    void process_frame() {
        if (rx_buf.size() < 8 || rx_buf[0] != 0xA5) return;
        uint8_t x = 0;
        for (int i = 0; i < 7; i++) x ^= rx_buf[i];
        tx_buf.clear();
        tx_idx = 0;
        if (x != rx_buf[7] || image.empty()) {
            tx_buf = {0x01, 0x00}; // Error
            busy_delay = 20;
            ready = false;
            return;
        }
        uint8_t cmd = rx_buf[1];
        uint32_t lba = rx_buf[2] | ((uint32_t)rx_buf[3] << 8) |
                       ((uint32_t)rx_buf[4] << 16) | ((uint32_t)rx_buf[5] << 24);
        uint32_t sec_cnt = rx_buf[6];
        if (sec_cnt == 0) sec_cnt = 1;
        if (sec_cnt > 8)  sec_cnt = 8;
        uint32_t total_sec = (uint32_t)(image.size() / 512);

        if (cmd == 1) { // GET_INFO
            tx_buf.push_back(0x00);
            tx_buf.push_back(0x00);
            tx_buf.push_back(total_sec & 0xFF);
            tx_buf.push_back((total_sec >> 8) & 0xFF);
            tx_buf.push_back((total_sec >> 16) & 0xFF);
            tx_buf.push_back((total_sec >> 24) & 0xFF);
            tx_buf.push_back(1); tx_buf.push_back(8); tx_buf.push_back(0); tx_buf.push_back(0);
        } else if (cmd == 2) { // READ_SECTORS (1..8)
            if (lba + sec_cnt > total_sec) {
                tx_buf = {0x02, 0x00};
            } else {
                tx_buf.push_back(0x00);
                tx_buf.push_back(0x00);
                tx_buf.insert(tx_buf.end(), image.begin() + (size_t)lba * 512,
                              image.begin() + ((size_t)lba + sec_cnt) * 512);
            }
        } else if (cmd == 3 && rx_buf.size() >= (size_t)(8 + sec_cnt * 512)) { // WRITE_SECTORS (1..8)
            if (lba + sec_cnt > total_sec) {
                tx_buf = {0x02, 0x00};
            } else {
                std::memcpy(image.data() + (size_t)lba * 512, rx_buf.data() + 8, (size_t)sec_cnt * 512);
                tx_buf = {0x00, 0x00};
            }
        } else {
            tx_buf = {0x03, 0x00};
        }
        busy_delay = 40;
        ready = false;
        irq   = false;
    }

    uint8_t tick(uint8_t cs_n, uint8_t sck, uint8_t mosi) {
        if (busy_delay > 0) {
            if (--busy_delay == 0) {
                ready = true;
                irq   = true;
            }
        }
        if (prev_cs == 1 && cs_n == 0) {
            // CS falling edge
            bit_cnt = 0;
            rx_buf.clear();
            if (ready) {
                sending_resp = true;
                tx_shift = (tx_idx < tx_buf.size()) ? tx_buf[tx_idx++] : 0xFF;
            } else {
                sending_resp = false;
                tx_shift = 0xFF;
            }
        } else if (prev_cs == 0 && cs_n == 1) {
            // CS rising edge
            if (sending_resp) {
                sending_resp = false;
                ready = false;
                irq   = false;
            } else if (!rx_buf.empty() && rx_buf[0] == 0xA5 && rx_buf.size() >= 8) {
                process_frame();
            }
        } else if (cs_n == 0) {
            if (prev_sck == 0 && sck == 1) {
                rx_shift = (rx_shift << 1) | (mosi & 1);
                bit_cnt++;
                if (bit_cnt == 8) {
                    rx_buf.push_back(rx_shift);
                    bit_cnt = 0;
                }
            } else if (prev_sck == 1 && sck == 0) {
                if (bit_cnt == 0) {
                    tx_shift = (tx_idx < tx_buf.size()) ? tx_buf[tx_idx++] : 0xFF;
                } else {
                    tx_shift <<= 1;
                }
            }
        }
        prev_cs  = cs_n;
        prev_sck = sck;
        return (tx_shift >> 7) & 1;
    }
};

// -----------------------------------------------------------------------------
// W25Q64 SPI NOR Flash Model (supports 0x9F JEDEC ID and 0x03 READ DATA)
// -----------------------------------------------------------------------------
struct W25Q64Sim {
    std::vector<uint8_t> mem;
    uint8_t prev_cs = 1, prev_sck = 0;
    int bit_cnt = 0, byte_cnt = 0;
    uint8_t cmd = 0, rx_shift = 0, tx_shift = 0xFF;
    uint32_t addr = 0;

    void load_at(const std::string &path, size_t offset) {
        std::ifstream f(path, std::ios::binary | std::ios::ate);
        if (!f) { fprintf(stderr, "[FLASH-SIM] Cannot open %s\n", path.c_str()); return; }
        size_t sz = f.tellg();
        f.seekg(0);
        if (mem.size() < 8 * 1024 * 1024) mem.assign(8 * 1024 * 1024, 0xFF);
        if (offset + sz <= mem.size()) f.read((char *)mem.data() + offset, sz);
        fprintf(stderr, "[FLASH-SIM] Loaded %s (%zu B) @ 0x%06zX\n", path.c_str(), sz, offset);
    }

    uint8_t next_tx_byte() {
        if (cmd == 0x9F) {
            static const uint8_t jedec[3] = {0xEF, 0x40, 0x17};
            int idx = byte_cnt - 1;
            return (idx >= 0 && idx < 3) ? jedec[idx] : 0xFF;
        }
        if (cmd == 0x03 && byte_cnt >= 4) {
            uint32_t a = addr++;
            return (a < mem.size()) ? mem[a] : 0xFF;
        }
        return 0xFF;
    }

    uint8_t tick(uint8_t cs_n, uint8_t sck, uint8_t mosi) {
        if (prev_cs == 1 && cs_n == 0) {
            bit_cnt = 0; byte_cnt = 0; cmd = 0; addr = 0; tx_shift = 0xFF;
        } else if (cs_n == 0) {
            if (prev_sck == 0 && sck == 1) {
                rx_shift = (rx_shift << 1) | (mosi & 1);
                if (++bit_cnt == 8) {
                    bit_cnt = 0;
                    if (byte_cnt == 0) cmd = rx_shift;
                    else if (cmd == 0x03 && byte_cnt >= 1 && byte_cnt <= 3) addr = (addr << 8) | rx_shift;
                    byte_cnt++;
                }
            } else if (prev_sck == 1 && sck == 0) {
                if (bit_cnt == 0) tx_shift = next_tx_byte();
                else tx_shift <<= 1;
            }
        }
        prev_cs = cs_n; prev_sck = sck;
        return (tx_shift >> 7) & 1;
    }
};

static bool load_bin_into_ddr(std::vector<uint8_t> &ddr, const std::string &path, uint32_t addr) {
    if (addr < DDR_BASE || addr - DDR_BASE >= ddr.size()) return false;
    std::ifstream f(path, std::ios::binary | std::ios::ate);
    if (!f) {
        fprintf(stderr, "ERROR: Cannot open %s\n", path.c_str());
        return false;
    }
    size_t sz = f.tellg();
    f.seekg(0);
    size_t off = addr - DDR_BASE;
    if (off + sz > ddr.size()) {
        fprintf(stderr, "ERROR: %s (%zu B) overflows DDR3\n", path.c_str(), sz);
        return false;
    }
    f.read((char *)ddr.data() + off, sz);
    fprintf(stderr, "[SIM] Loaded %-30s (%8zu B) -> 0x%08X\n", path.c_str(), sz, addr);
    return true;
}

int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);

    std::string opensbi_path, kernel_path, dtb_path, sdcard_path, flash_path, auto_cmds;
    uint64_t max_cycles = 0; // 0 = unlimited
    bool debug_bus = false;

    for (int i = 1; i < argc; i++) {
        std::string a = argv[i];
        if (a == "--opensbi" && i + 1 < argc) opensbi_path = argv[++i];
        else if (a == "--kernel" && i + 1 < argc) kernel_path = argv[++i];
        else if (a == "--dtb" && i + 1 < argc) dtb_path = argv[++i];
        else if (a == "--sdcard" && i + 1 < argc) sdcard_path = argv[++i];
        else if (a == "--flash" && i + 1 < argc) flash_path = argv[++i];
        else if (a == "--auto-cmds" && i + 1 < argc) auto_cmds = argv[++i];
        else if (a == "--max-cycles" && i + 1 < argc) max_cycles = std::stoull(argv[++i]);
        else if (a == "--debug") debug_bus = true;
    }

    // Non-blocking stdin for interactive Linux console
    int flags = fcntl(STDIN_FILENO, F_GETFL, 0);
    if (flags >= 0) fcntl(STDIN_FILENO, F_SETFL, flags | O_NONBLOCK);

    std::vector<uint8_t> ddr(DDR_SIZE_BYTES, 0);
    if (!opensbi_path.empty()) load_bin_into_ddr(ddr, opensbi_path, 0x40000000U);
    if (!kernel_path.empty())  load_bin_into_ddr(ddr, kernel_path,  0x40400000U);
    if (!dtb_path.empty())     load_bin_into_ddr(ddr, dtb_path,     0x41F00000U);

    Gd32SdSim gd32;
    if (!sdcard_path.empty()) gd32.load(sdcard_path);

    W25Q64Sim flash;
    if (!flash_path.empty()) flash.load_at(flash_path, 0x200000);

    UartSim uart;
    auto *top = new Vsim_top;

    top->clk             = 0;
    top->rst             = 1;
    top->ddr_wb_dat_i    = 0;
    top->ddr_wb_ack_i    = 0;
    top->uart_rx_i       = 1;
    top->flash_miso_i    = 1;
    top->gd32_spi_miso_i = 1;
    top->gd32_ready_i    = 0;
    top->gd32_irq_i      = 0;
    top->key_n_i         = 3; // Keys released

    uint32_t ddr_ack_next = 0;
    uint32_t ddr_dat_next = 0;
    uint32_t last_rd_addr = 0, last_wr_addr = 0;
    uint64_t ddr_ops = 0;
    uint32_t rd_ring[32] = {0};
    int rd_ring_idx = 0;
    uint8_t prev_led = 0;
    int linux_hits = 0;

    for (uint64_t cyc = 0; max_cycles == 0 || cyc < max_cycles; cyc++) {
        if (cyc == 16) top->rst = 0;

        // Rising edge
        top->clk = 1;
        top->ddr_wb_ack_i = ddr_ack_next;
        top->ddr_wb_dat_i = ddr_dat_next;
        top->eval();

        if (top->dbg_wb_valid_o) {
            uint32_t pc = top->dbg_pc_o;
            rd_ring[rd_ring_idx++ & 31] = pc;
            if (debug_bus && pc == 0x00000000U && cyc > 100000) {
                fprintf(stderr, "\n[DEBUG] JUMPED TO PC=0x00000000 at cyc=%llu!\n", (unsigned long long)cyc);
                fprintf(stderr, "  mtvec=0x%08X stvec=0x%08X mepc=0x%08X sepc=0x%08X priv=%u mcause=%u\n",
                        top->dbg_mtvec_o, top->dbg_stvec_o, top->dbg_mepc_o, top->dbg_sepc_o,
                        (top->dbg_trap_info_o >> 6) & 3, (top->dbg_trap_info_o >> 2) & 0xF);
                fprintf(stderr, "  Last 16 retired PCs:\n");
                for (int k = 16; k >= 1; k--) {
                    fprintf(stderr, "  [-%2d] 0x%08X\n", k, rd_ring[(rd_ring_idx - k) & 31]);
                }
                break;
            }
        }

        // Service DDR3 Wishbone transaction (1-cycle latency in sim)
        ddr_ack_next = 0;
        if (!top->rst && top->ddr_wb_cyc_o && top->ddr_wb_stb_o && !top->ddr_wb_ack_i) {
            size_t byte_off = ((size_t)top->ddr_wb_adr_o) << 2;
            ddr_ops++;
            uint32_t full_addr = DDR_BASE + byte_off;
            if (top->ddr_wb_we_o) {
                last_wr_addr = full_addr;
            } else {
                last_rd_addr = full_addr;
            }
            if (byte_off + 4 <= ddr.size()) {
                if (top->ddr_wb_we_o) {
                    uint32_t wdat = top->ddr_wb_dat_o;
                    uint8_t  wsel = top->ddr_wb_sel_o;
                    for (int b = 0; b < 4; b++) {
                        if (wsel & (1 << b)) ddr[byte_off + b] = (wdat >> (b * 8)) & 0xFF;
                    }
                } else {
                    ddr_dat_next = (uint32_t)ddr[byte_off] |
                                   ((uint32_t)ddr[byte_off + 1] << 8) |
                                   ((uint32_t)ddr[byte_off + 2] << 16) |
                                   ((uint32_t)ddr[byte_off + 3] << 24);
                }
            }
            ddr_ack_next = 1;
        }

        // Tick UART, W25Q64 Flash & GD32 SD Bridge
        top->uart_rx_i       = uart.tick(top->uart_tx_o, cyc, auto_cmds);
        top->flash_miso_i    = flash.tick(top->flash_cs_n_o, top->flash_sck_o, top->flash_mosi_o);
        top->gd32_spi_miso_i = gd32.tick(top->gd32_spi_cs_n_o, top->gd32_spi_sck_o, top->gd32_spi_mosi_o);
        top->gd32_ready_i    = gd32.image.empty() ? 0 : (gd32.ready ? 1 : 0);
        top->gd32_irq_i      = gd32.irq ? 1 : 0;

        if (uart.done_after_cyc > 0 && cyc >= uart.done_after_cyc) break;

        if (debug_bus && uart.init_seen) {
            uint64_t dt = cyc - uart.init_seen_cyc;
            if (dt > 0 && (dt % 1000000 == 0)) {
                fprintf(stderr, "[INIT +%lluM] pc=0x%08X priv=%u mcause=%u sepc=0x%08X mepc=0x%08X\n",
                        (unsigned long long)(dt / 1000000), top->dbg_pc_o,
                        (top->dbg_trap_info_o >> 6) & 3, (top->dbg_trap_info_o >> 2) & 0xF,
                        top->dbg_sepc_o, top->dbg_mepc_o);
            }
            if (dt >= 25000000ULL) break;
        }

        uint8_t cur_led = (~top->led_n_o) & 0xFF;
        if (debug_bus && prev_led == 0x07 && cur_led == 0x03) {
            fprintf(stderr, "\n[DEBUG] RE-ENTERED BOOTROM at cyc=%llu! Last 16 DDR reads:\n", (unsigned long long)cyc);
            for (int k = 16; k >= 1; k--) {
                fprintf(stderr, "  [-%2d] 0x%08X\n", k, rd_ring[(rd_ring_idx - k) & 31]);
            }
            break;
        }
        prev_led = cur_led;

        if (debug_bus && cyc > 0 && (cyc % 10000000 == 0)) {
            fprintf(stderr, "[SIM cyc=%llu] pc=0x%08X priv=%u mcause=%u ddr_ops=%llu\n",
                    (unsigned long long)cyc, top->dbg_pc_o,
                    (top->dbg_trap_info_o >> 6) & 3, (top->dbg_trap_info_o >> 2) & 0xF,
                    (unsigned long long)ddr_ops);
        }

        // Falling edge
        top->clk = 0;
        top->eval();
    }

    delete top;
    return 0;
}
