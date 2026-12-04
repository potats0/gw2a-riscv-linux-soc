/* ============================================================================
 * MicroSD (SDv1 / SDv2 / SDHC / SDXC) SPI2 Driver for GD32F303CBT6
 * Board Wiring (Page 10 GD32_MicroSD):
 *   PA15 = SPI2_NSS (GPIO CS), PB3 = SPI2_SCK, PB4 = SPI2_MISO, PB5 = SPI2_MOSI
 * ============================================================================ */
#include "gd32f303_regs.h"
#include <stdint.h>

static int      sd_is_sdhc = 0;
static uint32_t sd_sectors = 0;
static uint8_t  sd_csd[16];
static uint32_t sd_active_psc = 6U;

static inline void sd_cs_low(void)  { GPIO_BC(GPIOA_BASE)  = (1U << 15); }
static inline void sd_cs_high(void) { GPIO_BOP(GPIOA_BASE) = (1U << 15); }

static uint8_t spi2_xfer(uint8_t tx) {
    while ((SPI_STAT(SPI2_BASE) & SPI_STAT_TBE) == 0) {}
    SPI_DATA(SPI2_BASE) = tx;
    while ((SPI_STAT(SPI2_BASE) & SPI_STAT_RBNE) == 0) {}
    return (uint8_t)SPI_DATA(SPI2_BASE);
}

/* psc: 1=9MHz, 2=4.5MHz, 3=2.25MHz, 4=1.125MHz, 5=562kHz, 6=281kHz (@36MHz APB1) */
static void spi2_set_psc(uint32_t psc) {
    while (SPI_STAT(SPI2_BASE) & SPI_STAT_TRANS) {}
    SPI_CTL0(SPI2_BASE) &= ~(1U << 6); /* Disable SPI2 */
    (void)SPI_DATA(SPI2_BASE);         /* Drain stale RX */
    (void)SPI_STAT(SPI2_BASE);         /* Clear OVR */
    /* Master, SW NSS (SSM+SSI), Mode 0 */
    SPI_CTL0(SPI2_BASE) = (1U << 9) | (1U << 8) | (1U << 2) | ((psc & 0x7U) << 3);
    SPI_CTL0(SPI2_BASE) |= (1U << 6);  /* Enable SPI2 */
    sd_cs_high();
    spi2_xfer(0xFF);
    spi2_xfer(0xFF);
}

static int sd_wait_ready(uint32_t tries) {
    while (tries--) {
        if (spi2_xfer(0xFF) == 0xFF) return 0;
    }
    return -1;
}

static uint8_t sd_send_cmd(uint8_t cmd, uint32_t arg, uint8_t crc) {
    sd_cs_high();
    spi2_xfer(0xFF);
    sd_cs_low();
    if (cmd != 0 && sd_wait_ready(50000) != 0) {
        sd_cs_high();
        return 0xFF;
    }
    spi2_xfer(0x40U | cmd);
    spi2_xfer((uint8_t)(arg >> 24));
    spi2_xfer((uint8_t)(arg >> 16));
    spi2_xfer((uint8_t)(arg >> 8));
    spi2_xfer((uint8_t)(arg));
    spi2_xfer(crc);

    uint8_t r = 0xFF;
    for (int i = 0; i < 16; i++) {
        r = spi2_xfer(0xFF);
        if ((r & 0x80U) == 0) break;
    }
    return r;
}

static int sd_read_csd_raw(uint8_t out[16]) {
    if (sd_send_cmd(9, 0, 0xFF) != 0x00) {
        sd_cs_high();
        spi2_xfer(0xFF);
        return -1;
    }
    uint32_t t = 50000;
    while (t-- && spi2_xfer(0xFF) != 0xFE) {}
    if (t == 0) {
        sd_cs_high();
        spi2_xfer(0xFF);
        return -1;
    }
    for (int i = 0; i < 16; i++) out[i] = spi2_xfer(0xFF);
    spi2_xfer(0xFF);
    spi2_xfer(0xFF);
    sd_cs_high();
    spi2_xfer(0xFF);
    return 0;
}

static int sd_read_csd_sectors(void) {
    if (sd_read_csd_raw(sd_csd) != 0) return -1;

    if ((sd_csd[0] >> 6) == 1) {
        /* CSD Version 2.0 (SDHC/SDXC) */
        uint32_t csize = ((uint32_t)(sd_csd[7] & 0x3FU) << 16) |
                         ((uint32_t)sd_csd[8] << 8) | sd_csd[9];
        sd_sectors = (csize + 1U) * 1024U;
    } else if ((sd_csd[0] >> 6) == 0) {
        /* CSD Version 1.0 (SDSC) */
        uint32_t read_bl_len = sd_csd[5] & 0x0FU;
        uint32_t csize = ((uint32_t)(sd_csd[6] & 0x03U) << 10) |
                         ((uint32_t)sd_csd[7] << 2) | ((sd_csd[8] >> 6) & 0x03U);
        uint32_t csize_mult = ((uint32_t)(sd_csd[9] & 0x03U) << 1) | ((sd_csd[10] >> 7) & 0x01U);
        if (read_bl_len < 9U || read_bl_len > 11U) return -2;
        uint32_t blocknr = (csize + 1U) << (csize_mult + 2U);
        sd_sectors = blocknr << (read_bl_len - 9U);
    } else {
        return -2;
    }
    return (sd_sectors >= 4096U) ? 0 : -3;
}

int sd_read_sector(uint32_t lba, uint8_t *buf);

int sd_init(void) {
    sd_is_sdhc = 0;
    sd_sectors = 0;
    sd_active_psc = 6U;
    spi2_set_psc(6U); /* 281 kHz safe init clock */

    /* >= 80 dummy clocks with CS high */
    sd_cs_high();
    for (int i = 0; i < 16; i++) spi2_xfer(0xFF);

    /* CMD0: Enter SPI Idle state */
    uint8_t r = 0xFF;
    for (int i = 0; i < 10; i++) {
        r = sd_send_cmd(0, 0, 0x95);
        sd_cs_high();
        spi2_xfer(0xFF);
        if (r == 0x01) break;
    }
    if (r != 0x01) return -1;

    /* CMD8: Check SDv2 voltage range */
    r = sd_send_cmd(8, 0x000001AAU, 0x87);
    uint8_t r7[4] = {0};
    if (r == 0x01) {
        for (int i = 0; i < 4; i++) r7[i] = spi2_xfer(0xFF);
    }
    sd_cs_high();
    spi2_xfer(0xFF);

    int is_v2 = (r == 0x01 && r7[2] == 0x01 && r7[3] == 0xAA);

    /* ACMD41 loop until card leaves idle state */
    for (int i = 0; i < 2000; i++) {
        sd_send_cmd(55, 0, 0x65);
        sd_cs_high();
        spi2_xfer(0xFF);
        r = sd_send_cmd(41, is_v2 ? 0x40000000U : 0U, is_v2 ? 0x77 : 0xE5);
        sd_cs_high();
        spi2_xfer(0xFF);
        if (r == 0x00) break;
    }
    if (r != 0x00) return -2;

    if (is_v2) {
        /* CMD58: Read OCR to check CCS (SDHC/SDXC block addressing) */
        r = sd_send_cmd(58, 0, 0xFF);
        uint8_t ocr0 = spi2_xfer(0xFF);
        spi2_xfer(0xFF); spi2_xfer(0xFF); spi2_xfer(0xFF);
        sd_cs_high();
        spi2_xfer(0xFF);
        if (r == 0x00 && (ocr0 & 0x40U)) sd_is_sdhc = 1;
    } else {
        /* Force 512-byte block length for SDSC */
        sd_send_cmd(16, 512, 0xFF);
        sd_cs_high();
        spi2_xfer(0xFF);
    }

    /* Read golden CSD at 281 kHz before auto-tuning fast SPI2 clock */
    int csd_ok = (sd_read_csd_sectors() == 0);
    if (!csd_ok) sd_sectors = 0x00100000U; /* fallback 512 MiB */

    /* Auto-tune highest reliable SPI2 clock: 9MHz -> 4.5 -> 2.25 -> 1.125 -> 562k -> 281k */
    uint8_t test_csd[16];
    for (uint32_t psc = 1U; psc <= 6U; psc++) {
        spi2_set_psc(psc);
        if (!csd_ok) {
            sd_active_psc = psc;
            break;
        }
        if (sd_read_csd_raw(test_csd) == 0) {
            int match = 1;
            for (int i = 0; i < 16; i++) {
                if (test_csd[i] != sd_csd[i]) { match = 0; break; }
            }
            if (match) {
                sd_active_psc = psc;
                break;
            }
        }
    }
    return 0;
}

uint32_t sd_get_active_psc(void) {
    return sd_active_psc;
}

uint32_t sd_get_sectors(void) {
    return sd_sectors;
}

int sd_read_sector(uint32_t lba, uint8_t *buf) {
    uint32_t addr = sd_is_sdhc ? lba : (lba << 9);
    if (sd_send_cmd(17, addr, 0xFF) != 0x00) {
        sd_cs_high();
        spi2_xfer(0xFF);
        return -1;
    }
    uint32_t t = 100000;
    while (t--) {
        uint8_t tok = spi2_xfer(0xFF);
        if (tok == 0xFE) break;
    }
    if (t == 0) {
        sd_cs_high();
        spi2_xfer(0xFF);
        return -2;
    }
    for (int i = 0; i < 512; i++) buf[i] = spi2_xfer(0xFF);
    spi2_xfer(0xFF); /* CRC hi */
    spi2_xfer(0xFF); /* CRC lo */
    sd_cs_high();
    spi2_xfer(0xFF);
    return 0;
}

int sd_read_sectors(uint32_t lba, uint32_t count, uint8_t *buf) {
    if (count <= 1U) return sd_read_sector(lba, buf);

    /* Fast path: CMD18 (READ_MULTIPLE_BLOCK) + CMD12 (STOP_TRANSMISSION) */
    uint32_t addr = sd_is_sdhc ? lba : (lba << 9);
    if (sd_send_cmd(18, addr, 0xFF) == 0x00) {
        int ok = 1;
        for (uint32_t s = 0; s < count; s++) {
            uint32_t t = 100000;
            while (t--) {
                if (spi2_xfer(0xFF) == 0xFE) break;
            }
            if (t == 0) { ok = 0; break; }
            uint8_t *dst = buf + (s << 9);
            for (int i = 0; i < 512; i++) dst[i] = spi2_xfer(0xFF);
            spi2_xfer(0xFF); /* CRC hi */
            spi2_xfer(0xFF); /* CRC lo */
        }
        /* CMD12 STOP_TRANSMISSION (no prior CS toggle; 1 stuff byte before R1b) */
        spi2_xfer(0x40U | 12U);
        spi2_xfer(0); spi2_xfer(0); spi2_xfer(0); spi2_xfer(0);
        spi2_xfer(0xFF);
        spi2_xfer(0xFF); /* stuff byte */
        for (int i = 0; i < 16; i++) {
            if ((spi2_xfer(0xFF) & 0x80U) == 0) break;
        }
        sd_wait_ready(100000);
        sd_cs_high();
        spi2_xfer(0xFF);
        if (ok) return 0;
    } else {
        sd_cs_high();
        spi2_xfer(0xFF);
    }

    /* Fallback: single-sector CMD17 loop */
    for (uint32_t s = 0; s < count; s++) {
        int rc = sd_read_sector(lba + s, buf + (s << 9));
        if (rc != 0) return rc;
    }
    return 0;
}

int sd_write_sector(uint32_t lba, const uint8_t *buf) {
    uint32_t addr = sd_is_sdhc ? lba : (lba << 9);
    if (sd_send_cmd(24, addr, 0xFF) != 0x00) {
        sd_cs_high();
        spi2_xfer(0xFF);
        return -1;
    }
    spi2_xfer(0xFF);
    spi2_xfer(0xFE); /* Data start token */
    for (int i = 0; i < 512; i++) spi2_xfer(buf[i]);
    spi2_xfer(0xFF); /* Dummy CRC */
    spi2_xfer(0xFF);
    uint8_t resp = spi2_xfer(0xFF);
    int rc = ((resp & 0x1FU) == 0x05) ? 0 : -2;
    if (rc == 0 && sd_wait_ready(200000) != 0) rc = -3;
    sd_cs_high();
    spi2_xfer(0xFF);
    return rc;
}

int sd_write_sectors(uint32_t lba, uint32_t count, const uint8_t *buf) {
    if (count <= 1U) return sd_write_sector(lba, buf);

    /* Fast path: CMD25 (WRITE_MULTIPLE_BLOCK) with 0xFC data tokens + 0xFD stop token */
    uint32_t addr = sd_is_sdhc ? lba : (lba << 9);
    if (sd_send_cmd(25, addr, 0xFF) == 0x00) {
        int rc = 0;
        for (uint32_t s = 0; s < count; s++) {
            spi2_xfer(0xFF);
            spi2_xfer(0xFC); /* Multi-block data start token */
            const uint8_t *src = buf + (s << 9);
            for (int i = 0; i < 512; i++) spi2_xfer(src[i]);
            spi2_xfer(0xFF); /* Dummy CRC */
            spi2_xfer(0xFF);
            uint8_t resp = spi2_xfer(0xFF);
            if ((resp & 0x1FU) != 0x05) { rc = -2; break; }
            if (sd_wait_ready(200000) != 0) { rc = -3; break; }
        }
        spi2_xfer(0xFF);
        spi2_xfer(0xFD); /* STOP_TRAN token */
        spi2_xfer(0xFF);
        if (rc == 0 && sd_wait_ready(200000) != 0) rc = -4;
        sd_cs_high();
        spi2_xfer(0xFF);
        if (rc == 0) return 0;
    } else {
        sd_cs_high();
        spi2_xfer(0xFF);
    }

    /* Fallback: single-sector CMD24 loop */
    for (uint32_t s = 0; s < count; s++) {
        int rc = sd_write_sector(lba + s, buf + (s << 9));
        if (rc != 0) return rc;
    }
    return 0;
}
