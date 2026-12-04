/* ============================================================================
 * Minimal CMSIS-free Register Definitions for GD32F303CBT6 (Cortex-M4)
 * ============================================================================ */
#ifndef GD32F303_REGS_H
#define GD32F303_REGS_H

#include <stdint.h>

#define REG32(addr) (*(volatile uint32_t *)(addr))

/* RCU (Reset and Clock Unit) */
#define RCU_BASE        0x40021000UL
#define RCU_CTL         REG32(RCU_BASE + 0x00)
#define RCU_CFG0        REG32(RCU_BASE + 0x04)
#define RCU_APB2EN      REG32(RCU_BASE + 0x18)
#define RCU_APB1EN      REG32(RCU_BASE + 0x1C)

#define RCU_APB2EN_AFEN     (1U << 0)
#define RCU_APB2EN_PAEN     (1U << 2)
#define RCU_APB2EN_PBEN     (1U << 3)
#define RCU_APB2EN_PCEN     (1U << 4)
#define RCU_APB2EN_SPI0EN   (1U << 12)
#define RCU_APB2EN_USART0EN (1U << 14)
#define RCU_APB1EN_SPI2EN   (1U << 15)

/* AFIO */
#define AFIO_BASE       0x40010000UL
#define AFIO_PCF0       REG32(AFIO_BASE + 0x04)

/* GPIO */
#define GPIOA_BASE      0x40010800UL
#define GPIOB_BASE      0x40010C00UL
#define GPIOC_BASE      0x40011000UL

#define GPIO_CTL0(b)    REG32((b) + 0x00)
#define GPIO_CTL1(b)    REG32((b) + 0x04)
#define GPIO_ISTAT(b)   REG32((b) + 0x08)
#define GPIO_OCTL(b)    REG32((b) + 0x0C)
#define GPIO_BOP(b)     REG32((b) + 0x10)
#define GPIO_BC(b)      REG32((b) + 0x14)

/* SPI0 (APB2) & SPI2 (APB1) */
#define SPI0_BASE       0x40013000UL
#define SPI2_BASE       0x40003C00UL

#define SPI_CTL0(b)     REG32((b) + 0x00)
#define SPI_CTL1(b)     REG32((b) + 0x04)
#define SPI_STAT(b)     REG32((b) + 0x08)
#define SPI_DATA(b)     REG32((b) + 0x0C)

#define SPI_STAT_RBNE   (1U << 0)
#define SPI_STAT_TBE    (1U << 1)
#define SPI_STAT_TRANS  (1U << 7)

/* USART0 (APB2) */
#define USART0_BASE     0x40013800UL
#define USART_STAT0(b)  REG32((b) + 0x00)
#define USART_DATA(b)   REG32((b) + 0x04)
#define USART_BAUD(b)   REG32((b) + 0x08)
#define USART_CTL0(b)   REG32((b) + 0x0C)

/* FMC Wait States */
#define FMC_WS          REG32(0x40022000UL)

static inline void gpio_config_pin(uint32_t base, int pin, uint32_t mode4) {
    if (pin < 8) {
        uint32_t shift = (uint32_t)pin * 4U;
        GPIO_CTL0(base) = (GPIO_CTL0(base) & ~(0xFU << shift)) | (mode4 << shift);
    } else {
        uint32_t shift = (uint32_t)(pin - 8) * 4U;
        GPIO_CTL1(base) = (GPIO_CTL1(base) & ~(0xFU << shift)) | (mode4 << shift);
    }
}

/* GPIO 4-bit mode encodings (CTL[1:0] | MD[1:0]) */
#define GPIO_IN_FLOAT   0x4U
#define GPIO_IN_PUPD    0x8U
#define GPIO_OUT_PP_50  0x3U
#define GPIO_AF_PP_50   0xBU

#endif
