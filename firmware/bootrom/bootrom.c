/* ============================================================================
 * Lichuang G1 RISC-V Linux BootROM (Stage 1: SPI Flash / UART + Stage 2: GD32 SD)
 * ============================================================================ */
#include <stdint.h>

#define DDR_BASE        0x40000000UL
#define OPENSBI_ADDR    0x40000000UL
#define KERNEL_ADDR     0x40400000UL
#define DTB_ADDR        0x41F00000UL

#define UART_BASE       0xF1000000UL
#define UART_RBR_THR    (*(volatile uint32_t *)(UART_BASE + 0x00))
#define UART_IER        (*(volatile uint32_t *)(UART_BASE + 0x04))
#define UART_FCR        (*(volatile uint32_t *)(UART_BASE + 0x08))
#define UART_LCR        (*(volatile uint32_t *)(UART_BASE + 0x0C))
#define UART_LSR        (*(volatile uint32_t *)(UART_BASE + 0x14))

#define SPI_BASE        0xF1010000UL
#define SPI_TXRX8       (*(volatile uint32_t *)(SPI_BASE + 0x00))
#define SPI_STATUS      (*(volatile uint32_t *)(SPI_BASE + 0x04))
#define SPI_CTRL        (*(volatile uint32_t *)(SPI_BASE + 0x08))
#define SPI_TXRX32      (*(volatile uint32_t *)(SPI_BASE + 0x0C))

#define GD32_BASE       0xF1020000UL
#define GD32_CTRL       (*(volatile uint32_t *)(GD32_BASE + 0x000))
#define GD32_STATUS     (*(volatile uint32_t *)(GD32_BASE + 0x004))
#define GD32_LBA        (*(volatile uint32_t *)(GD32_BASE + 0x008))
#define GD32_SECTORS    (*(volatile uint32_t *)(GD32_BASE + 0x00C))
#define GD32_BUF        ((volatile uint32_t *)(GD32_BASE + 0x200))

#define GPIO_BASE       0xF1030000UL
#define GPIO_LED        (*(volatile uint32_t *)(GPIO_BASE + 0x00))
#define GPIO_KEY        (*(volatile uint32_t *)(GPIO_BASE + 0x04))
#define GPIO_SYS_STATUS (*(volatile uint32_t *)(GPIO_BASE + 0x08))
#define GPIO_SOC_ID     (*(volatile uint32_t *)(GPIO_BASE + 0x0C))

#define BOOT_MAGIC      0x47314C58UL /* "G1LX" */
#define FLASH_HDR_OFF   0x00200000UL
#define SD_HDR_LBA      2048UL       /* 1 MiB offset on TF card */

typedef struct {
    uint32_t offset;     /* Byte offset in Flash, or LBA sector in TF card */
    uint32_t load_addr;  /* Target address in DDR3 */
    uint32_t size;       /* Length in bytes */
    uint32_t reserved;
} boot_entry_t;

typedef struct {
    uint32_t     magic;       /* 0x47314C58 */
    uint32_t     version;     /* 1 */
    uint32_t     num_entries; /* 1..4 */
    uint32_t     entry_pc;    /* Usually 0x40000000 (OpenSBI) */
    uint32_t     dtb_addr;    /* Usually 0x41F00000 */
    uint32_t     reserved[3];
    boot_entry_t entries[4];
} boot_header_t;

extern void jump_to_opensbi(uint32_t entry_addr, uint32_t hartid, uint32_t dtb_addr);

/* ---------- UART Helpers ---------- */
static void uart_putc(char c) {
    while ((UART_LSR & 0x20U) == 0) {}
    UART_RBR_THR = (uint32_t)(uint8_t)c;
}

static void uart_puts(const char *s) {
    while (*s) {
        if (*s == '\n') uart_putc('\r');
        uart_putc(*s++);
    }
}

static void uart_puthex(uint32_t v) {
    static const char hex[] = "0123456789ABCDEF";
    uart_puts("0x");
    for (int i = 28; i >= 0; i -= 4) {
        uart_putc(hex[(v >> i) & 0xF]);
    }
}

static int uart_rx_ready(void) {
    return (UART_LSR & 0x01U) != 0;
}

static uint8_t uart_getc(void) {
    while (!uart_rx_ready()) {}
    return (uint8_t)(UART_RBR_THR & 0xFFU);
}

/* ---------- W25Q64 SPI NOR Flash Helpers ---------- */
static uint8_t spi_xfer8(uint8_t tx) {
    SPI_TXRX8 = tx;
    while (SPI_STATUS & 1U) {}
    return (uint8_t)(SPI_TXRX8 & 0xFFU);
}

static uint32_t spi_xfer32(uint32_t tx) {
    SPI_TXRX32 = tx;
    while (SPI_STATUS & 1U) {}
    return SPI_TXRX32;
}

static uint32_t flash_jedec_id(void) {
    SPI_CTRL = (1U << 8) | 0U; /* CS_N = 0, div = 1 (12.5 MHz @ 50 MHz) */
    spi_xfer8(0x9F);
    uint32_t id = ((uint32_t)spi_xfer8(0xFF) << 16) |
                  ((uint32_t)spi_xfer8(0xFF) << 8) |
                  ((uint32_t)spi_xfer8(0xFF));
    SPI_CTRL = (1U << 8) | 1U; /* CS_N = 1 */
    return id;
}

static void flash_read(uint32_t flash_off, uint8_t *dst, uint32_t len, int show_progress) {
    SPI_CTRL = (1U << 8) | 0U; /* CS_N = 0, div = 1 (12.5 MHz @ 50 MHz) */
    spi_xfer8(0x03);           /* READ DATA */
    spi_xfer8((uint8_t)(flash_off >> 16));
    spi_xfer8((uint8_t)(flash_off >> 8));
    spi_xfer8((uint8_t)(flash_off));

    uint32_t i = 0;
    if ((((uintptr_t)dst) & 3U) == 0U) {
        volatile uint32_t *wout = (volatile uint32_t *)dst;
        uint32_t nwords = len >> 2;
        for (uint32_t w = 0; w < nwords; w++) {
            uint32_t be = spi_xfer32(0xFFFFFFFFUL);
            uint32_t le = ((be & 0x000000FFUL) << 24) |
                          ((be & 0x0000FF00UL) << 8)  |
                          ((be & 0x00FF0000UL) >> 8)  |
                          ((be & 0xFF000000UL) >> 24);
            wout[w] = le;
            if (show_progress && ((w & 0x3FFFU) == 0U)) uart_putc('.');
        }
        i = nwords << 2;
    }
    for (; i < len; i++) {
        dst[i] = spi_xfer8(0xFF);
    }
    SPI_CTRL = (1U << 8) | 1U; /* CS_N = 1 */
}

/* ---------- GD32 ARM-SD Bridge Helpers ---------- */
static int gd32_cmd(uint32_t cmd, uint32_t lba) {
    GD32_LBA  = lba;
    GD32_CTRL = (9U << 8) | (cmd << 2) | 1U; /* 2.5 MHz SPI0, START */
    while (GD32_STATUS & 1U) {}              /* Wait !BUSY */
    return (GD32_STATUS & 4U) ? -1 : 0;      /* Bit 2 = ERR */
}

static int boot_from_gd32_sd(void) {
    uart_puts("[SD] Probing GD32 ARM-SD Bridge...\n");
    int ok = 0;
    for (int tries = 0; tries < 3; tries++) {
        if (gd32_cmd(1, 0) == 0) {
            ok = 1;
            break;
        }
        uint32_t st = GD32_STATUS;
        uart_puts("[SD] Probe try ");
        uart_putc('1' + tries);
        uart_puts(" failed, status=");
        uart_puthex(st);
        uart_puts("\n");
        for (volatile uint32_t d = 0; d < 2000000U; d++) {}
    }
    if (!ok) {
        uart_puts("[SD] Bridge not ready or no card.\n");
        return -1;
    }
    uint32_t sectors = GD32_SECTORS;
    uart_puts("[SD] Card detected, sectors=");
    uart_puthex(sectors);
    uart_puts("\n");
    if (sectors < SD_HDR_LBA + 16) return -1;

    if (gd32_cmd(2, SD_HDR_LBA) != 0) {
        uart_puts("[SD] Failed to read header sector.\n");
        return -1;
    }
    boot_header_t hdr;
    uint32_t *hp = (uint32_t *)&hdr;
    for (uint32_t i = 0; i < sizeof(hdr) / 4; i++) hp[i] = GD32_BUF[i];

    if (hdr.magic != BOOT_MAGIC || hdr.num_entries == 0 || hdr.num_entries > 4) {
        uart_puts("[SD] No valid G1LX header at LBA 2048.\n");
        return -1;
    }

    for (uint32_t e = 0; e < hdr.num_entries; e++) {
        uint32_t lba  = hdr.entries[e].offset;
        uint32_t dst  = hdr.entries[e].load_addr;
        uint32_t nsec = (hdr.entries[e].size + 511U) >> 9;
        uart_puts("[SD] Loading ");
        uart_puthex(hdr.entries[e].size);
        uart_puts(" B -> ");
        uart_puthex(dst);
        uart_puts("\n");
        volatile uint32_t *out = (volatile uint32_t *)dst;
        for (uint32_t s = 0; s < nsec; s++) {
            if (gd32_cmd(2, lba + s) != 0) {
                uart_puts("[SD] Sector read error!\n");
                return -1;
            }
            for (uint32_t w = 0; w < 128; w++) {
                *out++ = GD32_BUF[w];
            }
            if ((s & 63U) == 0) uart_putc('.');
        }
        uart_puts(" OK\n");
    }

    GPIO_LED = 0x55;
    uart_puts("[SD] Jumping to OpenSBI @ ");
    uart_puthex(hdr.entry_pc);
    uart_puts("\n");
    jump_to_opensbi(hdr.entry_pc, 0, hdr.dtb_addr);
    return 0;
}

static int boot_from_flash(void) {
    uart_puts("[FLASH] Probing W25Q64... JEDEC ID=");
    uart_puthex(flash_jedec_id());
    uart_puts("\n[FLASH] Checking G1LX header @ 0x200000...\n");
    boot_header_t hdr;
    flash_read(FLASH_HDR_OFF, (uint8_t *)&hdr, sizeof(hdr), 0);
    if (hdr.magic != BOOT_MAGIC || hdr.num_entries == 0 || hdr.num_entries > 4) {
        uart_puts("[FLASH] No valid G1LX header (magic=");
        uart_puthex(hdr.magic);
        uart_puts(")\n");
        return -1;
    }
    for (uint32_t e = 0; e < hdr.num_entries; e++) {
        uart_puts("[FLASH] Loading ");
        uart_puthex(hdr.entries[e].size);
        uart_puts(" B -> ");
        uart_puthex(hdr.entries[e].load_addr);
        uart_puts("\n");
        flash_read(hdr.entries[e].offset, (uint8_t *)hdr.entries[e].load_addr, hdr.entries[e].size, 1);
        uart_puts(" OK\n");
    }
    GPIO_LED = 0xAA;
    uart_puts("[FLASH] Jumping to OpenSBI @ ");
    uart_puthex(hdr.entry_pc);
    uart_puts("\n");
    jump_to_opensbi(hdr.entry_pc, 0, hdr.dtb_addr);
    return 0;
}

static void uart_load_binary(void) {
    uart_puts("[UART] Send [addr(4B LE)][len(4B LE)][payload...] now:\n");
    uint32_t addr = 0, len = 0;
    for (int i = 0; i < 4; i++) addr |= ((uint32_t)uart_getc()) << (i * 8);
    for (int i = 0; i < 4; i++) len  |= ((uint32_t)uart_getc()) << (i * 8);
    uint8_t *dst = (uint8_t *)addr;
    for (uint32_t i = 0; i < len; i++) {
        dst[i] = uart_getc();
    }
    uart_puts("[UART] Loaded ");
    uart_puthex(len);
    uart_puts(" B @ ");
    uart_puthex(addr);
    uart_puts("\n");
}

static void ddr_memtest(void) {
    uart_puts("[DDR3] Testing 0x40000000..0x40010000...\n");
    volatile uint32_t *p = (volatile uint32_t *)DDR_BASE;
    for (uint32_t i = 0; i < 16384; i++) p[i] = 0xA5A50000UL ^ i;
    uint32_t err = 0;
    for (uint32_t i = 0; i < 16384; i++) {
        if (p[i] != (0xA5A50000UL ^ i)) err++;
    }
    uart_puts("[DDR3] Errors = ");
    uart_puthex(err);
    uart_puts("\n");
}

void boot_main(void) {
    GPIO_LED = 0x03;
    UART_FCR = 0x07; /* Enable & reset FIFOs */
    UART_LCR = 0x03; /* 8N1 */

    uart_puts("\n========================================\n");
    uart_puts(" Lichuang-G1 VexRiscv Linux BootROM\n");
    uart_puts(" SoC ID: ");
    uart_puthex(GPIO_SOC_ID);
    uart_puts("\n========================================\n");

    /* Wait for DDR3 calibration complete */
    if ((GPIO_SYS_STATUS & 1U) == 0) {
        uart_puts("[DDR3] Waiting for calibration...\n");
        while ((GPIO_SYS_STATUS & 1U) == 0) {}
    }
    GPIO_LED = 0x07;
    uart_puts("[DDR3] Calibration OK (256 MiB @ 0x40000000)\n");

    /* Fast path for Verilator simulation: if OpenSBI preloaded at 0x40000000, jump! */
    if (GPIO_SYS_STATUS & 2U) {
        volatile uint32_t *ddr = (volatile uint32_t *)OPENSBI_ADDR;
        if (*ddr != 0U) {
            uart_puts("[SIM] Preloaded image found, jumping to 0x40000000...\n");
            jump_to_opensbi(OPENSBI_ADDR, 0, DTB_ADDR);
        }
    }

    /* Auto-boot: W25Q64 Flash first (instant ~3s boot), fallback to GD32 TF card */
    if ((GPIO_KEY & 1U) == 0) {
        if (boot_from_flash() != 0) {
            boot_from_gd32_sd();
        }
    }

    /* Interactive Boot Monitor */
    for (;;) {
        uart_puts("\nG1-BOOT> [f]lash [s]d-bridge [u]art-load [t]est-ddr [g]o: ");
        char c = (char)uart_getc();
        uart_putc(c);
        uart_puts("\n");
        if (c == 'f') boot_from_flash();
        else if (c == 's') boot_from_gd32_sd();
        else if (c == 'u') uart_load_binary();
        else if (c == 't') ddr_memtest();
        else if (c == 'g') jump_to_opensbi(OPENSBI_ADDR, 0, DTB_ADDR);
    }
}
