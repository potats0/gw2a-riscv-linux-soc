CROSS   ?= riscv64-linux-gnu-
CC      := $(CROSS)gcc
OBJCOPY := $(CROSS)objcopy
OBJDUMP := $(CROSS)objdump

CFLAGS  := -march=rv32ima_zicsr_zifencei -mabi=ilp32 -Os -ffreestanding -nostdlib \
           -fno-pic -fno-pie -mcmodel=medlow -Wall -Wextra -I.
LDFLAGS := -T link.ld -nostdlib -no-pie -Wl,--gc-sections -Wl,--build-id=none

all: bootrom.hex

bootrom.elf: start.S bootrom.c link.ld
	$(CC) $(CFLAGS) $(LDFLAGS) start.S bootrom.c -o $@

bootrom.bin: bootrom.elf
	$(OBJCOPY) -O binary $< $@
	$(OBJDUMP) -d $< > bootrom.dis

bootrom.hex: bootrom.bin
	python3 -c 'import struct; d=open("bootrom.bin","rb").read(); d+=b"\x00"*((4-len(d)%4)%4); ws=list(struct.unpack(f"<{len(d)//4}I",d)); ws+=[0x00000013]*(2048-len(ws)); open("bootrom.hex","w").write("\n".join(f"{w:08x}" for w in ws[:2048])+"\n")'
	@ls -lh bootrom.bin bootrom.hex

stub:
	python3 gen_stub_hex.py

clean:
	rm -f bootrom.elf bootrom.bin bootrom.dis bootrom.hex
