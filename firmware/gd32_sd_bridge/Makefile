CROSS   ?= arm-none-eabi-
CC      := $(CROSS)gcc
OBJCOPY := $(CROSS)objcopy
SIZE    := $(CROSS)size

CFLAGS  := -mcpu=cortex-m4 -mthumb -Os -ffreestanding -nostdlib -Wall -Wextra
LDFLAGS := -T gd32f303cb.ld -nostdlib -Wl,--gc-sections

all: gd32_sd_bridge.bin gd32_sd_bridge.hex

gd32_sd_bridge.elf: startup_gd32f303.S main.c sd_spi2.c gd32f303cb.ld
	$(CC) $(CFLAGS) $(LDFLAGS) startup_gd32f303.S main.c sd_spi2.c -o $@
	$(SIZE) $@

gd32_sd_bridge.bin: gd32_sd_bridge.elf
	$(OBJCOPY) -O binary $< $@

gd32_sd_bridge.hex: gd32_sd_bridge.elf
	$(OBJCOPY) -O ihex $< $@

clean:
	rm -f gd32_sd_bridge.elf gd32_sd_bridge.bin gd32_sd_bridge.hex
