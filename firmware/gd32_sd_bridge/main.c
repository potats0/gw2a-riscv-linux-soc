/* ============================================================================
 * GD32F303CBT6 ARM-to-MicroSD SPI0 Slave Bridge Firmware
 * Bridges Board MicroSD (SPI2: PA15/PB3/PB4/PB5) to GW2A-LV18 FPGA
 * via SPI0 Slave (PA4=NSS, PA5=SCK, PA6=MISO, PA7=MOSI) +
 * Handshake GPIOs (PA0=BRIDGE_READY -> FPGA J12, PA1=BRIDGE_IRQ -> FPGA J11)
 *
 * Wire Protocol matches rtl/soc/gd32_sd_bridge.v byte-for-byte.
 * ============================================================================ */
#include "gd32f303_regs.h"
#include <stdint.h>

extern int      sd_init(void);
extern uint32_t sd_get_sectors(void);
extern uint32_t sd_get_active_psc(void);
extern int      sd_read_sector(uint32_t lba, uint8_t *buf);
extern int      sd_read_sectors(uint32_t lba, uint32_t count, uint8_t *buf);
extern int      sd_write_sector(uint32_t lba, const uint8_t *buf);
extern int      sd_write_sectors(uint32_t lba, uint32_t count, const uint8_t *buf);

#define MAX_BATCH_SECTORS 8U
static uint8_t rx_frame[8U + MAX_BATCH_SECTORS * 512U + 16U];
static uint8_t tx_frame[2U + MAX_BATCH_SECTORS * 512U + 16U];
static int     card_ok = 0;

static inline void bridge_ready_set(int high) {
    if (high) GPIO_BOP(GPIOA_BASE) = (1U << 0);
    else      GPIO_BC(GPIOA_BASE)  = (1U << 0);
}

static inline void bridge_irq_set(int high) {
    if (high) GPIO_BOP(GPIOA_BASE) = (1U << 1);
    else      GPIO_BC(GPIOA_BASE)  = (1U << 1);
}

static inline int spi0_cs_is_low(void) {
    return (GPIO_ISTAT(GPIOA_BASE) & (1U << 4)) == 0;
}

static void uart0_putc(char c) {
    while ((USART_STAT0(USART0_BASE) & (1U << 7)) == 0) {}
    USART_DATA(USART0_BASE) = (uint8_t)c;
}

static void uart0_puts(const char *s) {
    while (*s) {
        if (*s == '\n') uart0_putc('\r');
        uart0_putc(*s++);
    }
}

static void uart0_puthex(uint32_t v) {
    static const char hex[] = "0123456789ABCDEF";
    uart0_puts("0x");
    for (int i = 28; i >= 0; i -= 4) uart0_putc(hex[(v >> i) & 0xFU]);
}

static void spi0_reset_and_enable(uint8_t preload_tx) {
    SPI_CTL0(SPI0_BASE) = 0U;          /* Disable SPI0 (Slave, Mode 0, 8-bit, HW NSS) */
    (void)SPI_DATA(SPI0_BASE);         /* Drain stale RX byte */
    (void)SPI_STAT(SPI0_BASE);         /* Clear RXORERR / error flags */
    SPI_CTL0(SPI0_BASE) = (1U << 6);   /* SPIEN */
    SPI_DATA(SPI0_BASE) = preload_tx;  /* Arm TX shift register before CS falls */
}

static void clock_init_72mhz(void) {
    /* 2 wait states for 72 MHz Flash */
    FMC_WS = (FMC_WS & ~0x7U) | 2U;

    /* Try HSE (8 MHz crystal X1) */
    RCU_CTL |= (1U << 16); /* HXTALEN */
    uint32_t t = 100000;
    while (t-- && ((RCU_CTL & (1U << 17)) == 0)) {}

    if (RCU_CTL & (1U << 17)) {
        /* PLL = HSE (8 MHz) * 9 = 72 MHz, APB1 = 36 MHz, APB2 = 72 MHz */
        RCU_CFG0 = (7U << 18) | (1U << 16) | (4U << 8);
    } else {
        /* Fallback: HSI (8 MHz / 2) * 18 = 72 MHz */
        RCU_CFG0 = (1U << 27) | (1U << 18) | (4U << 8);
    }

    RCU_CTL |= (1U << 24); /* PLLEN */
    while ((RCU_CTL & (1U << 25)) == 0) {}
    RCU_CFG0 = (RCU_CFG0 & ~0x3U) | 2U; /* Select PLL as CK_SYS */
    while (((RCU_CFG0 >> 2) & 0x3U) != 2U) {}
}

static void peripherals_init(void) {
    /* Enable AFIO, GPIOA, GPIOB, GPIOC, SPI0, USART0, SPI2 */
    RCU_APB2EN |= RCU_APB2EN_AFEN | RCU_APB2EN_PAEN | RCU_APB2EN_PBEN |
                  RCU_APB2EN_PCEN | RCU_APB2EN_SPI0EN | RCU_APB2EN_USART0EN;
    RCU_APB1EN |= RCU_APB1EN_SPI2EN;

    /* CRITICAL: Disable JTAG-DP (keep SWD PA13/PA14 enabled) so PA15/PB3/PB4 work for SPI2! */
    AFIO_PCF0 = (AFIO_PCF0 & ~(0x7U << 24)) | (0x2U << 24);

    /* PA0 = BRIDGE_READY (out, low initially), PA1 = BRIDGE_IRQ (out, low) */
    gpio_config_pin(GPIOA_BASE, 0, GPIO_OUT_PP_50);
    gpio_config_pin(GPIOA_BASE, 1, GPIO_OUT_PP_50);
    bridge_ready_set(0);
    bridge_irq_set(0);

    /* PA4=SPI0_NSS (in pull-up), PA5=SCK (in), PA6=MISO (AF PP), PA7=MOSI (in) */
    gpio_config_pin(GPIOA_BASE, 4, GPIO_IN_PUPD);
    GPIO_BOP(GPIOA_BASE) = (1U << 4);
    gpio_config_pin(GPIOA_BASE, 5, GPIO_IN_FLOAT);
    gpio_config_pin(GPIOA_BASE, 6, GPIO_AF_PP_50);
    gpio_config_pin(GPIOA_BASE, 7, GPIO_IN_FLOAT);

    /* USART0 Debug: PA9=TX (AF PP), PA10=RX (in float), 115200 @ 72 MHz */
    gpio_config_pin(GPIOA_BASE, 9,  GPIO_AF_PP_50);
    gpio_config_pin(GPIOA_BASE, 10, GPIO_IN_FLOAT);
    USART_BAUD(USART0_BASE) = 72000000U / 115200U;
    USART_CTL0(USART0_BASE) = (1U << 13) | (1U << 3) | (1U << 2);

    /* SPI2 MicroSD: PA15=CS (GPIO out high), PB3=SCK, PB4=MISO (PU), PB5=MOSI */
    gpio_config_pin(GPIOA_BASE, 15, GPIO_OUT_PP_50);
    GPIO_BOP(GPIOA_BASE) = (1U << 15);
    gpio_config_pin(GPIOB_BASE, 3, GPIO_AF_PP_50);
    gpio_config_pin(GPIOB_BASE, 4, GPIO_IN_PUPD);
    GPIO_BOP(GPIOB_BASE) = (1U << 4);
    gpio_config_pin(GPIOB_BASE, 5, GPIO_AF_PP_50);

    /* PC13 activity LED */
    gpio_config_pin(GPIOC_BASE, 13, GPIO_OUT_PP_50);

    /* Configure SPI0 as Hardware-NSS Slave, Mode 0 (CPOL=0, CPHA=0) */
    spi0_reset_and_enable(0xFF);
}

/* Receive one SPI0 CS-framed command from FPGA (READY stays 0 while waiting) */
static uint32_t spi0_recv_frame(uint8_t *buf, uint32_t max_len) {
    /* Wait for CS falling edge */
    while (!spi0_cs_is_low()) {}

    uint32_t cnt = 0;
    while (spi0_cs_is_low()) {
        if (SPI_STAT(SPI0_BASE) & SPI_STAT_RBNE) {
            uint8_t b = (uint8_t)SPI_DATA(SPI0_BASE);
            if (cnt < max_len) buf[cnt++] = b;
        }
    }
    /* Drain any trailing byte clocked right before CS rose */
    while (SPI_STAT(SPI0_BASE) & SPI_STAT_RBNE) {
        uint8_t b = (uint8_t)SPI_DATA(SPI0_BASE);
        if (cnt < max_len) buf[cnt++] = b;
    }
    return cnt;
}

/* Stream prepared response buffer to FPGA using 4-phase READY handshake */
static void spi0_send_response(const uint8_t *buf, uint32_t len) {
    /* 1. Reset SPI0 and preload buf[0] BEFORE raising READY */
    spi0_reset_and_enable((len > 0) ? buf[0] : 0xFF);

    /* 2. Signal FPGA that response is armed (0 -> 1) */
    bridge_ready_set(1);
    bridge_irq_set(1);

    /* 3. Wait for FPGA to assert CS (timeout ~500 ms so reset self-recovers) */
    uint32_t t = 4000000U;
    while (!spi0_cs_is_low() && --t) {}

    if (t != 0) {
        uint32_t idx = 1;
        while (spi0_cs_is_low()) {
            uint32_t st = SPI_STAT(SPI0_BASE);
            if (st & SPI_STAT_TBE) {
                SPI_DATA(SPI0_BASE) = (idx < len) ? buf[idx++] : 0xFF;
            }
            if (st & SPI_STAT_RBNE) {
                (void)SPI_DATA(SPI0_BASE);
            }
        }
    }

    /* 4. Re-arm SPI0 for next incoming command BEFORE clearing READY (1 -> 0) */
    spi0_reset_and_enable(0xFF);
    bridge_irq_set(0);
    bridge_ready_set(0);
}

int main(void) {
    clock_init_72mhz();
    peripherals_init();

    uart0_puts("\n[GD32-BRIDGE] Lichuang-G1 ARM-SD Bridge Booting...\n");

    int last_sd_err = sd_init();
    if (last_sd_err == 0) {
        card_ok = 1;
        /* Self-test: read LBA 2048 (G1LX header) into tx_frame[2..513] & LBA 0 into rx_frame[0..511] */
        int rc2048 = sd_read_sector(2048U, &tx_frame[2]);
        int rc0    = sd_read_sector(0U, rx_frame);
        tx_frame[0] = (uint8_t)(-rc2048);
        tx_frame[1] = (uint8_t)(-rc0);
        uart0_puts("[GD32-BRIDGE] MicroSD OK! sectors=");
        uart0_puthex(sd_get_sectors());
        uart0_puts(" psc=");
        uart0_puthex(sd_get_active_psc());
        uart0_puts(" rc2048=");
        uart0_puthex((uint32_t)(-rc2048));
        uint32_t magic = (uint32_t)tx_frame[2] | ((uint32_t)tx_frame[3] << 8) |
                         ((uint32_t)tx_frame[4] << 16) | ((uint32_t)tx_frame[5] << 24);
        uart0_puts(" lba2048=");
        uart0_puthex(magic);
        uart0_puts("\n");
    } else {
        card_ok = 0;
        uart0_puts("[GD32-BRIDGE] MicroSD init failed err=");
        uart0_puthex((uint32_t)(-last_sd_err));
        uart0_puts(" (will retry on GET_INFO)\n");
    }

    /* Keep READY=0 while idle waiting for FPGA CMD frame */
    spi0_reset_and_enable(0xFF);
    bridge_ready_set(0);
    bridge_irq_set(0);

    for (;;) {
        uint32_t n = spi0_recv_frame(rx_frame, sizeof(rx_frame));
        if (n == 0) {
            spi0_reset_and_enable(0xFF);
            continue;
        }

        GPIO_OCTL(GPIOC_BASE) ^= (1U << 13);

        uint32_t resp_len = 2;
        if (n < 8 || rx_frame[0] != 0xA5) {
            tx_frame[0] = 0x06; /* Framing error */
            tx_frame[1] = (uint8_t)n;
            spi0_send_response(tx_frame, resp_len);
            continue;
        }

        uint8_t x = 0;
        for (int i = 0; i < 7; i++) x ^= rx_frame[i];

        uint8_t  cmd = rx_frame[1];
        uint32_t lba = (uint32_t)rx_frame[2] | ((uint32_t)rx_frame[3] << 8) |
                       ((uint32_t)rx_frame[4] << 16) | ((uint32_t)rx_frame[5] << 24);
        uint32_t sec_cnt = rx_frame[6];
        if (sec_cnt == 0U) sec_cnt = 1U;
        if (sec_cnt > MAX_BATCH_SECTORS) sec_cnt = MAX_BATCH_SECTORS;

        if (x != rx_frame[7]) {
            tx_frame[0] = 0x01; /* Checksum error */
            tx_frame[1] = rx_frame[7];
        } else if (cmd == 1) {
            /* CMD_GET_INFO: always re-init so hot-swapped TF cards work without pressing SW4 */
            last_sd_err = sd_init();
            card_ok = (last_sd_err == 0) ? 1 : 0;
            if (!card_ok) {
                tx_frame[0] = 0x02; /* No card / SD init failed */
                tx_frame[1] = (uint8_t)(-last_sd_err);
            } else {
                uint32_t sec = sd_get_sectors();
                tx_frame[0] = 0x00;
                tx_frame[1] = 0x00;
                tx_frame[2] = (uint8_t)(sec);
                tx_frame[3] = (uint8_t)(sec >> 8);
                tx_frame[4] = (uint8_t)(sec >> 16);
                tx_frame[5] = (uint8_t)(sec >> 24);
                tx_frame[6] = (uint8_t)sd_get_active_psc();
                tx_frame[7] = MAX_BATCH_SECTORS;
                tx_frame[8] = 0; tx_frame[9] = 0;
                resp_len = 10;
            }
        } else if (cmd == 2) {
            /* CMD_READ_SECTORS (1..8 sectors): auto-retry once after sd_init() */
            int rc = card_ok ? sd_read_sectors(lba, sec_cnt, &tx_frame[2]) : -9;
            if (rc != 0 && sd_init() == 0) {
                card_ok = 1;
                rc = sd_read_sectors(lba, sec_cnt, &tx_frame[2]);
            }
            if (rc != 0) {
                tx_frame[0] = 0x03; /* Read error */
                tx_frame[1] = (uint8_t)(-rc);
            } else {
                tx_frame[0] = 0x00;
                tx_frame[1] = 0x00;
                resp_len = 2U + (sec_cnt << 9);
            }
        } else if (cmd == 3 && n >= (8U + (sec_cnt << 9))) {
            /* CMD_WRITE_SECTORS (1..8 sectors) */
            int rc = card_ok ? sd_write_sectors(lba, sec_cnt, &rx_frame[8]) : -9;
            if (rc != 0 && sd_init() == 0) {
                card_ok = 1;
                rc = sd_write_sectors(lba, sec_cnt, &rx_frame[8]);
            }
            if (rc != 0) {
                tx_frame[0] = 0x04; /* Write error */
                tx_frame[1] = (uint8_t)(-rc);
            } else {
                tx_frame[0] = 0x00;
                tx_frame[1] = 0x00;
                resp_len = 2;
            }
        } else {
            tx_frame[0] = 0x05; /* Unknown command */
            tx_frame[1] = cmd;
        }

        spi0_send_response(tx_frame, resp_len);
    }
}
