#include <cstdio>
#include <cstdint>
#include <cstring>
#include <vector>
#include <cassert>
#include "Vusb_cdc_ecm_dev.h"
#include "verilated.h"

static uint8_t crc5_calc(uint16_t v11) {
    uint8_t c = 0x1F;
    for (int i = 0; i < 11; i++) {
        int fb = (c & 1) ^ ((v11 >> i) & 1);
        c >>= 1;
        if (fb) c ^= 0x14;
    }
    return (~c) & 0x1F;
}

static uint16_t crc16_calc(const std::vector<uint8_t>& d) {
    uint16_t c = 0xFFFF;
    for (uint8_t b : d) {
        for (int i = 0; i < 8; i++) {
            int fb = (c & 1) ^ ((b >> i) & 1);
            c >>= 1;
            if (fb) c ^= 0xA001;
        }
    }
    return (~c) & 0xFFFF;
}

struct UsbSim {
    Vusb_cdc_ecm_dev* dut;
    uint64_t t = 0;
    int host_oe = 0, host_dp = 1, host_dm = 0;

    UsbSim(Vusb_cdc_ecm_dev* d) : dut(d) {}

    void step48() {
        // Bus resolution: if host drives, host wins; else if dev drives, dev wins; else J (pull-up on D+)
        int dp, dm;
        if (host_oe) {
            dp = host_dp; dm = host_dm;
        } else if (dut->usb_oe_o) {
            dp = dut->usb_dp_o; dm = dut->usb_dm_o;
        } else {
            dp = dut->usb_dp_pull_o ? 1 : 0; dm = 0;
        }
        dut->usb_dp_i = dp;
        dut->usb_dm_i = dm;

        // Tick 48 MHz (and 60 MHz every cycle / ratio ~5:4)
        dut->usb_clk = 1;
        dut->soc_clk = 1;
        dut->eval();
        dut->usb_clk = 0;
        dut->soc_clk = 0;
        dut->eval();
        t++;
    }

    void idle_bits(int n) {
        host_oe = 0;
        for (int i = 0; i < n * 4; i++) step48();
    }

    void bus_reset() {
        host_oe = 1; host_dp = 0; host_dm = 0;
        for (int i = 0; i < 120; i++) step48(); // > PHY_RESET_CYCLES(64)
        host_oe = 0;
        idle_bits(16);
    }

    void send_pkt(const std::vector<uint8_t>& raw) {
        host_oe = 1;
        int j = 1; // Idle J
        int ones = 0;
        auto emit_bit = [&](int bit) {
            if (bit == 0) { j = !j; ones = 0; }
            else { ones++; }
            host_dp = j; host_dm = !j;
            for (int k = 0; k < 4; k++) step48();
        };
        // SYNC 0x80: 7 zeros then 1 one
        for (int i = 0; i < 7; i++) emit_bit(0);
        emit_bit(1);
        for (uint8_t b : raw) {
            for (int i = 0; i < 8; i++) {
                int bit = (b >> i) & 1;
                emit_bit(bit);
                if (ones == 6) emit_bit(0); // bit-stuff
            }
        }
        // EOP: 2 bits SE0 + 1 bit J
        host_dp = 0; host_dm = 0;
        for (int k = 0; k < 8; k++) step48();
        host_dp = 1; host_dm = 0;
        for (int k = 0; k < 4; k++) step48();
        host_oe = 0;
    }

    bool recv_pkt(std::vector<uint8_t>& out, int timeout_ticks = 400) {
        out.clear();
        host_oe = 0;
        // Wait for device usb_oe_o == 1
        int w = 0;
        while (!dut->usb_oe_o && w < timeout_ticks) { step48(); w++; }
        if (!dut->usb_oe_o) return false;
        // Decode NRZI stream directly from device pins while oe==1
        int prev_dp = 1, prev_dm = 0;
        int dpll = 0;
        int sync_k = 0;
        bool in_sync = false, active = false;
        int prev_j = 1, ones = 0, bit_cnt = 0;
        uint8_t cur = 0;
        for (int k = 0; k < 4000; k++) {
            step48();
            int dp = dut->usb_oe_o ? dut->usb_dp_o : 1;
            int dm = dut->usb_oe_o ? dut->usb_dm_o : 0;
            bool edge = (dp != prev_dp) || (dm != prev_dm);
            prev_dp = dp; prev_dm = dm;
            if (edge) dpll = 0; else dpll = (dpll + 1) & 3;
            if (dpll == 1) {
                bool is_j = dp && !dm, is_k = !dp && dm, is_se0 = !dp && !dm;
                if (!active) {
                    if (!in_sync && is_k) { in_sync = true; sync_k = 1; prev_j = 0; }
                    else if (in_sync) {
                        if (is_k && !prev_j && sync_k >= 3) { active = true; ones = 1; bit_cnt = 0; cur = 0; }
                        else if (is_j != prev_j) { prev_j = is_j; sync_k++; }
                        else { in_sync = false; }
                    }
                } else {
                    if (is_se0) {
                        // Consume EOP
                        for (int e = 0; e < 12; e++) step48();
                        return true;
                    }
                    int bit = (is_j == prev_j) ? 1 : 0;
                    prev_j = is_j;
                    if (ones == 6) {
                        assert(bit == 0 && "Device bit-stuff violation!");
                        ones = 0;
                    } else {
                        ones = bit ? (ones + 1) : 0;
                        cur = (cur >> 1) | (bit << 7);
                        if (++bit_cnt == 8) {
                            out.push_back(cur);
                            bit_cnt = 0; cur = 0;
                        }
                    }
                }
            }
            if (!dut->usb_oe_o && !active && k > 40) return false;
        }
        return false;
    }

    void send_token(uint8_t pid4, uint8_t addr, uint8_t ep) {
        uint8_t pid = ((~pid4 & 0xF) << 4) | (pid4 & 0xF);
        uint16_t v11 = ((ep & 0xF) << 7) | (addr & 0x7F);
        uint16_t w = v11 | (crc5_calc(v11) << 11);
        send_pkt({pid, uint8_t(w & 0xFF), uint8_t(w >> 8)});
    }

    void send_data(uint8_t pid4, const std::vector<uint8_t>& pay) {
        uint8_t pid = ((~pid4 & 0xF) << 4) | (pid4 & 0xF);
        uint16_t c = crc16_calc(pay);
        std::vector<uint8_t> pkt;
        pkt.push_back(pid);
        pkt.insert(pkt.end(), pay.begin(), pay.end());
        pkt.push_back(c & 0xFF);
        pkt.push_back(c >> 8);
        send_pkt(pkt);
    }

    void send_hs(uint8_t pid4) {
        uint8_t pid = ((~pid4 & 0xF) << 4) | (pid4 & 0xF);
        send_pkt({pid});
    }

    bool ctrl_in(uint8_t addr, const std::vector<uint8_t>& setup8, std::vector<uint8_t>& resp) {
        resp.clear();
        send_token(0xD, addr, 0); // SETUP
        idle_bits(3);
        send_data(0x3, setup8);   // DATA0
        std::vector<uint8_t> hs;
        if (!recv_pkt(hs) || hs.size() != 1 || hs[0] != 0xD2) return false; // ACK
        idle_bits(6);

        uint16_t wLen = setup8[6] | (setup8[7] << 8);
        uint8_t exp_pid = 0x4B; // DATA1
        while (resp.size() < wLen) {
            send_token(0x9, addr, 0); // IN
            std::vector<uint8_t> dpkt;
            if (!recv_pkt(dpkt)) return false;
            if (dpkt.size() == 1 && dpkt[0] == 0x1E) return false; // STALL
            assert(dpkt.size() >= 3 && dpkt[0] == exp_pid);
            std::vector<uint8_t> pay(dpkt.begin() + 1, dpkt.end() - 2);
            uint16_t got_crc = dpkt[dpkt.size()-2] | (dpkt[dpkt.size()-1] << 8);
            assert(got_crc == crc16_calc(pay));
            idle_bits(3);
            send_hs(0x2); // ACK
            idle_bits(6);
            resp.insert(resp.end(), pay.begin(), pay.end());
            exp_pid = (exp_pid == 0x4B) ? 0xC3 : 0x4B;
            if (pay.size() < 64) break;
        }
        // Status OUT (0-byte DATA1)
        send_token(0x1, addr, 0);
        idle_bits(3);
        send_data(0xB, {});
        if (!recv_pkt(hs) || hs.size() != 1 || hs[0] != 0xD2) return false;
        idle_bits(6);
        return true;
    }

    bool ctrl_nodata(uint8_t addr, const std::vector<uint8_t>& setup8) {
        send_token(0xD, addr, 0);
        idle_bits(3);
        send_data(0x3, setup8);
        std::vector<uint8_t> hs;
        if (!recv_pkt(hs) || hs.size() != 1 || hs[0] != 0xD2) return false;
        idle_bits(6);
        // Status IN (0-byte DATA1)
        send_token(0x9, addr, 0);
        std::vector<uint8_t> dpkt;
        if (!recv_pkt(dpkt) || dpkt.size() != 3 || dpkt[0] != 0x4B) return false;
        idle_bits(3);
        send_hs(0x2); // ACK
        idle_bits(8);
        return true;
    }

    uint32_t wb_rd(uint32_t byte_off) {
        dut->wb_cyc_i = 1; dut->wb_stb_i = 1; dut->wb_we_i = 0;
        dut->wb_adr_i = (byte_off >> 2) & 0x7FF; dut->wb_sel_i = 0xF;
        for (int i = 0; i < 10; i++) {
            step48();
            if (dut->wb_ack_o) {
                uint32_t v = dut->wb_dat_o;
                dut->wb_cyc_i = 0; dut->wb_stb_i = 0;
                step48();
                return v;
            }
        }
        assert(0 && "WB read timeout");
        return 0;
    }

    void wb_wr(uint32_t byte_off, uint32_t val) {
        dut->wb_cyc_i = 1; dut->wb_stb_i = 1; dut->wb_we_i = 1;
        dut->wb_adr_i = (byte_off >> 2) & 0x7FF; dut->wb_dat_i = val; dut->wb_sel_i = 0xF;
        for (int i = 0; i < 10; i++) {
            step48();
            if (dut->wb_ack_o) {
                dut->wb_cyc_i = 0; dut->wb_stb_i = 0; dut->wb_we_i = 0;
                step48();
                return;
            }
        }
        assert(0 && "WB write timeout");
    }
};

int main() {
    auto* dut = new Vusb_cdc_ecm_dev;
    dut->soc_rst = 1; dut->usb_rst = 1;
    dut->wb_cyc_i = 0; dut->wb_stb_i = 0;
    UsbSim sim(dut);
    for (int i = 0; i < 20; i++) sim.step48();
    dut->soc_rst = 0; dut->usb_rst = 0;
    sim.idle_bits(10);
    assert(dut->usb_dp_pull_o == 1);

    // 1. USB Reset
    sim.bus_reset();

    // 2. GET_DESCRIPTOR(DEVICE, 18)
    std::vector<uint8_t> desc;
    assert(sim.ctrl_in(0, {0x80, 0x06, 0x00, 0x01, 0x00, 0x00, 18, 0}, desc));
    assert(desc.size() == 18 && desc[0] == 18 && desc[1] == 1 && desc[8] == 0x09 && desc[9] == 0x12);
    printf("[PASS] GET_DESCRIPTOR(DEVICE) = 18B, VID=%02x%02x PID=%02x%02x\n", desc[9], desc[8], desc[11], desc[10]);

    // 3. SET_ADDRESS(7)
    assert(sim.ctrl_nodata(0, {0x00, 0x05, 0x07, 0x00, 0x00, 0x00, 0, 0}));
    printf("[PASS] SET_ADDRESS(7)\n");

    // 4. GET_DESCRIPTOR(CONFIG, 80) at addr 7 (tests 64B + 16B multi-packet DATA1/DATA0!)
    assert(sim.ctrl_in(7, {0x80, 0x06, 0x00, 0x02, 0x00, 0x00, 0xFF, 0}, desc));
    assert(desc.size() == 80 && desc[2] == 80);
    printf("[PASS] GET_DESCRIPTOR(CONFIG) = 80B (64B+16B)\n");

    // 5. GET_DESCRIPTOR(STRING 4 = MAC)
    assert(sim.ctrl_in(7, {0x80, 0x06, 0x04, 0x03, 0x09, 0x04, 64, 0}, desc));
    assert(desc.size() == 26 && desc[2] == '0' && desc[4] == '2' && desc[6] == '4');
    printf("[PASS] GET_DESCRIPTOR(STRING 4 MAC) = 26B\n");

    // 6. SET_CONFIGURATION(1), SET_INTERFACE(1,1), SET_ETHERNET_PACKET_FILTER
    assert(sim.ctrl_nodata(7, {0x00, 0x09, 0x01, 0x00, 0x00, 0x00, 0, 0}));
    assert(sim.ctrl_nodata(7, {0x01, 0x0B, 0x01, 0x00, 0x01, 0x00, 0, 0}));
    assert(sim.ctrl_nodata(7, {0x21, 0x43, 0x0F, 0x00, 0x00, 0x00, 0, 0}));
    sim.idle_bits(10);
    uint32_t st = sim.wb_rd(0x04);
    assert((st & 0x4) && ((st >> 8) & 0x7F) == 7);
    printf("[PASS] CONFIGURED=1, DEV_ADDR=7 (STATUS=0x%08x)\n", st);

    // 7. EP1 Interrupt IN -> NETWORK_CONNECTION(1)
    sim.send_token(0x9, 7, 1);
    std::vector<uint8_t> ep1;
    assert(sim.recv_pkt(ep1) && ep1.size() == 11 && ep1[1] == 0xA1 && ep1[3] == 0x01);
    sim.idle_bits(3); sim.send_hs(0x2); sim.idle_bits(6);
    printf("[PASS] EP1 Interrupt IN NETWORK_CONNECTION(1)\n");

    // 8. EP2 Bulk OUT (PC -> FPGA): 128B frame (64B + 64B + ZLP!)
    std::vector<uint8_t> frame_rx(128);
    for (int i = 0; i < 128; i++) frame_rx[i] = (uint8_t)(0xA0 + i);
    uint8_t out_tog = 0x3; // DATA0
    for (int off = 0; off <= 128; off += 64) {
        std::vector<uint8_t> chunk;
        if (off < 128) chunk.assign(frame_rx.begin() + off, frame_rx.begin() + off + 64);
        sim.send_token(0x1, 7, 2);
        sim.idle_bits(3);
        sim.send_data(out_tog, chunk);
        std::vector<uint8_t> hs;
        assert(sim.recv_pkt(hs) && hs.size() == 1 && hs[0] == 0xD2);
        sim.idle_bits(6);
        out_tog = (out_tog == 0x3) ? 0xB : 0x3;
    }
    sim.idle_bits(10);
    st = sim.wb_rd(0x04);
    assert((st & 1) && ((st >> 16) == 128));
    for (int w = 0; w < 32; w++) {
        uint32_t got = sim.wb_rd(0x800 + w * 4);
        uint32_t exp = frame_rx[w*4] | (frame_rx[w*4+1]<<8) | (frame_rx[w*4+2]<<16) | (frame_rx[w*4+3]<<24);
        assert(got == exp);
    }
    sim.wb_wr(0x00, 0x05); // CONNECT=1, RX_ACK=1
    sim.idle_bits(10);
    assert((sim.wb_rd(0x04) & 1) == 0);
    printf("[PASS] EP2 Bulk OUT 128B+ZLP -> Wishbone RX BSRAM verified 100%%!\n");

    // 9. EP2 Bulk IN (FPGA -> PC): 64B exact frame (must append ZLP!)
    std::vector<uint8_t> frame_tx(64);
    for (int i = 0; i < 64; i++) frame_tx[i] = (uint8_t)(0x30 + i);
    for (int w = 0; w < 16; w++) {
        uint32_t v = frame_tx[w*4] | (frame_tx[w*4+1]<<8) | (frame_tx[w*4+2]<<16) | (frame_tx[w*4+3]<<24);
        sim.wb_wr(0x1000 + w * 4, v);
    }
    sim.wb_wr(0x08, 64);
    sim.wb_wr(0x00, 0x09); // CONNECT=1, TX_START=1
    sim.idle_bits(10);
    std::vector<uint8_t> rx_from_dev;
    uint8_t in_pid = 0xC3; // DATA0
    while (true) {
        sim.send_token(0x9, 7, 2);
        std::vector<uint8_t> dpkt;
        assert(sim.recv_pkt(dpkt));
        if (dpkt.size() == 1 && dpkt[0] == 0x5A) { sim.idle_bits(6); continue; } // NAK
        assert(dpkt.size() >= 3 && dpkt[0] == in_pid);
        std::vector<uint8_t> pay(dpkt.begin() + 1, dpkt.end() - 2);
        uint16_t got_crc = dpkt[dpkt.size()-2] | (dpkt[dpkt.size()-1] << 8);
        assert(got_crc == crc16_calc(pay));
        sim.idle_bits(3); sim.send_hs(0x2); sim.idle_bits(6);
        rx_from_dev.insert(rx_from_dev.end(), pay.begin(), pay.end());
        in_pid = (in_pid == 0xC3) ? 0x4B : 0xC3;
        if (pay.size() < 64) break;
    }
    assert(rx_from_dev == frame_tx);
    sim.idle_bits(10);
    assert((sim.wb_rd(0x04) & 2) == 0); // TX_BUSY cleared!
    printf("[PASS] EP2 Bulk IN 64B+ZLP <- Wishbone TX BSRAM verified 100%%!\n");

    printf("\nALL USB CDC-ECM UNIT TESTS PASSED!\n");
    delete dut;
    return 0;
}
