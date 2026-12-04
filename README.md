# Lichuang LogicPi FPGA-G1 (GW2A-LV18) RISC-V Linux SoC

**English** | [中文](README_CN.md)

A complete, real-hardware-verified **RISC-V Linux 6.6 SoC with Sv32 MMU** built from scratch for the **Lichuang LogicPi FPGA-G1** (`Gowin GW2A-LV18PG256C8/I7`) board. It features a **60 MHz VexRiscv RV32IMA CPU (8 KiB 2-Way VIPT I/D Caches + hardware `rdtime`)**, **256 MiB DDR3 SDRAM**, **8 MiB SPI NOR Flash**, a **4 KiB batched GD32F303 ARM-SD bridge (persistent `ext4` rootfs on MicroSD)**, and a **pure-Verilog, driverless USB 1.1 Full-Speed CDC-ECM Virtual Ethernet NIC + Dropbear SSH** — booting from power-on to a persistent Linux shell in **7.49 seconds** over a single USB Type-C cable (power + networking + SSH/SCP).

> **AI Disclosure:** Most of the engineering work in this repository (SoC RTL, pure-Verilog USB 1.1 PHY & CDC-ECM controller, Linux kernel drivers, timing closure, build scripts, and documentation) was developed with **Gemini**, then iteratively synthesized, flashed, and verified on real hardware.

<p align="center">
  <img src="pcb.jpg" width="420" alt="Lichuang LogicPi FPGA-G1 running RISC-V Linux 6.6 over a single USB Type-C cable" />
  <br />
  <em>Running Linux 6.6 + USB CDC-ECM virtual Ethernet + Dropbear SSH over a single USB Type-C cable on <code>USB2</code> (debugger unplugged).</em>
</p>

---

## Highlights & Real-Hardware Benchmarks

### 1. FPGA Implementation Summary (`GW2A-LV18PG256C8/I7`)

| Metric | Specification / Measured Result | Utilization / Timing |
|---|---|---|
| **CPU Core** | **VexRiscv RV32IMA + Sv32 MMU + `zicntr` hardware `rdtime` @ `60.0 MHz`** | Actual Fmax **71.22 MHz** (+2.63 ns margin, **0.000 ns TNS**) |
| **L1 Caches** | **8 KiB 2-Way VIPT I-Cache + 8 KiB 2-Way VIPT D-Cache** (64B lines) | 16-word Wishbone burst fills, zero Sv32 aliasing |
| **Main RAM (DDR3)** | **256 MiB MT41J128M16JT-125-K @ `300 MHz`** (600 MT/s, 1:4 → 75 MHz) | 128-bit read line buffer + 1-cycle posted write buffer, Fmax **131.1 MHz** (0 TNS) |
| **USB Virtual NIC** | **Pure-Verilog USB 1.1 FS Soft PHY + Hardware Auto-Enumerating CDC-ECM** (48 MHz) | Driverless Linux/macOS `cdc_ether`, Fmax **93.4 MHz** (0 TNS) |
| **MicroSD Bridge** | **GD32F303CBT6 4 KiB (8-sector) batched `CMD18`/`CMD25` SPI bridge** | **229 KB/s** sequential read, persistent `ext4` rootfs |
| **Logic (LUT/ALU)** | `10,548 / 20,736` | **51%** (~49% free) |
| **Registers (FF/Latch)** | `7,195 / 16,173` (0 Latches) | **45%** |
| **BSRAM / DSP / rPLL** | `37 / 46` (81%) / `4 / 24` (17%) / `3 / 4` (75%) | 9 BSRAMs, 20 DSPs, and 1 rPLL still free |

### 2. Live Board Performance

| Benchmark | Measured Result |
|---|---|
| **Power-on to `Run /init`** | **5.24 s** |
| **Power-on to persistent `ext4` rootfs shell** | **7.49 s** |
| **USB Virtual NIC `ping 192.168.7.2`** | **4.18 ms** average RTT, **0% packet loss** |
| **SSH / SCP over single Type-C cable** | `Dropbear 2024.86` (Ed25519) on `USB2`, instant login & file transfer |
| **DDR3 + L1 Cache Stress Test** | >100 MiB continuous random MD5 verification, **0 bit flips**, 0 kernel warnings |

---

## System Architecture

```text
                       +-----------------------------------------------------+
  USB Type-C (USB2)    |             GW2A-LV18 FPGA (60 MHz SoC)             |
  M14/M15/L15  <======>|  usb_fs_phy (48MHz) + usb_cdc_ecm_dev (0xF104_0000) |<-- IRQ 5
  (5V Power + cdc_ether)|                        |                           |
                       |   +---------------------+---------------------+     |
  8-Pin U20 UART <====>| UART0 16550A (IRQ 1)    |   VexRiscv_Linux_8K |     |
                       | SPI0 W25Q64  (IRQ 2) <--+-- RV32IMA + Sv32 MMU|     |
  W25Q64 8MiB Flash <==|                         |   8K 2W I$ + 8K 2W D$     |
                       | GD32 SD Bridge (IRQ 3)<-+   Hardware rdtime   |     |
  GD32F303 <-> TF Card | CLINT (1MHz) / PLIC     |          |          |     |
                       |                         +----------+----------+     |
                       |                                    |                |
                       |                       ddr3_wb_bridge (60 <-> 75MHz) |
                       |                                    |                |
                       |                       Gowin DDR3 IP (300 MHz)       |
                       +------------------------------------+----------------+
                                                            |
                                                 256 MiB DDR3 SDRAM
```

### Physical Memory Map

| Address Range | Size | Type | Peripheral / Memory | PLIC IRQ |
|---|---|---|---|---|
| `0x0000_0000` – `0x0000_3FFF` | 16 KiB | Cached RO | On-chip BootROM (reset vector `0x0000_0000`) | — |
| `0x1000_0000` – `0x1000_3FFF` | 16 KiB | Cached RW | On-chip BootSRAM | — |
| `0x4000_0000` – `0x4FFF_FFFF` | 256 MiB | Cached RW | DDR3 SDRAM (`MT41J128M16JT-125-K`) | — |
| `0xF000_0000` – `0xF000_FFFF` | 64 KiB | Uncached IO | CLINT (`1 MHz` `mtime` / `mtimecmp` / `msip`) | Local MTIP/MSIP |
| `0xF0C0_0000` – `0xF0FF_FFFF` | 4 MiB | Uncached IO | PLIC (`riscv,plic0`, 7 sources, M/S contexts) | Local MEIP/SEIP |
| `0xF100_0000` – `0xF100_00FF` | 256 B | Uncached IO | UART0 (`NS16550A`, `reg-shift=2`, 115200 8N1) | IRQ 1 |
| `0xF101_0000` – `0xF101_00FF` | 256 B | Uncached IO | SPI0 Flash Master (`W25Q64JVSSIQ`) | IRQ 2 |
| `0xF102_0000` – `0xF102_1FFF` | 8 KiB | Uncached IO | GD32 ARM-SD Bridge (4 KiB batched BSRAM buffer) | IRQ 3 |
| `0xF103_0000` – `0xF103_00FF` | 256 B | Uncached IO | GPIO / SysCtrl (LEDs, Keys, DDR3 calib status) | IRQ 4 |
| `0xF104_0000` – `0xF104_1FFF` | 8 KiB | Uncached IO | USB 1.1 Full-Speed CDC-ECM Virtual NIC (`usb0`) | IRQ 5 |

For detailed clock trees, pinouts, SPI framing, and register maps, see [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

---

## Repository Structure

```text
gw2a-riscv-linux-soc/
├── README.md                    # English README (this file)
├── README_CN.md                 # Chinese README (中文文档)
├── pcb.jpg                      # Real-hardware single-cable setup photo
├── LICENSE                      # MIT License (Linux drivers: GPL-2.0)
├── Makefile                     # Top-level build targets
├── docs/ARCHITECTURE.md         # Detailed hardware & protocol specification
├── rtl/
│   ├── cpu/VexRiscv_Linux.v     # VexRiscv 8 KiB 2-Way VIPT Cache + Sv32 MMU + utime
│   ├── soc/
│   │   ├── riscv_linux_soc.v    # Board-agnostic RISC-V Linux SoC
│   │   ├── wb_interconnect.v    # Wishbone B4 2-Master / 10-Slave arbiter
│   │   ├── ddr3_wb_bridge.v     # 128-bit read buffer + posted write + CDC bridge
│   │   ├── usb_fs_phy.v         # Pure-Verilog USB 1.1 FS Soft PHY (48 MHz DPLL/NRZI)
│   │   ├── usb_cdc_ecm_dev.v    # USB SIE + auto-enumeration ROM + CDC-ECM NIC
│   │   ├── gd32_sd_bridge.v     # 4 KiB batched SPI0 master for GD32 SD bridge
│   │   ├── clint.v / plic.v     # Standard RISC-V CLINT & PLIC
│   │   ├── uart_16550.v / spi_master.v / gpio_sysctrl.v / boot_rom.v / boot_sram.v
│   └── top/lichuang_g1_top.v    # Board top-level (3×rPLL + DDR3 IP + USB tri-state IO)
├── constraints/
│   ├── lichuang_g1.cst          # Schematic-verified pin constraints
│   └── lichuang_g1.sdc          # 60/75/48 MHz timing & setup over-constraint
├── gowin_ip/ddr3_memory_interface/  # Gowin DDR3 Memory Interface IP (256 MiB, 1:4)
├── firmware/
│   ├── bootrom/                 # RV32 BootROM (boots from W25Q64 0x200000 or SD fallback)
│   └── gd32_sd_bridge/          # Bare-metal GD32F303CBT6 firmware (4 KiB CMD18/CMD25)
├── linux/
│   ├── drivers/
│   │   ├── g1_sdbridge_blk.c    # Linux 6.6 block driver (/dev/g1sd, 4 KiB batch)
│   │   └── g1_usbnet.c          # Linux 6.6 USB CDC-ECM virtual NIC driver (usb0)
│   ├── mini_init/
│   │   ├── switch_init.c        # 38 KiB minimal C /init (mount ext4 + switch_root)
│   │   └── seedrng.c            # Early CRNG entropy seeder (prevents SSH/getrandom stall)
│   ├── toolchain/               # RV32IMA musl helper sources (libgcc_rv32.c / tf_shim.c)
│   ├── lichuang_g1.dts          # Hardware Device Tree (60 MHz)
│   ├── lichuang_g1_sim.dts      # Verilator Simulation Device Tree (50 MHz)
│   ├── linux_rv32_fragment.cfg  # Minimal IPv4 + ext4 + Unix98 PTY kernel config fragment
│   ├── build_userspace.sh       # Builds RV32IMA musl + BusyBox + Dropbear SSH
│   ├── build_rootfs.sh          # Packs mini initramfs, 32 MiB ext4 rootfs, & SSH overlay
│   ├── build_linux.sh           # Builds OpenSBI + DTB + Linux 6.6 + 8 MiB W25Q64 image
│   └── pack_boot_image.py       # G1LX Flash/SD boot image packer
├── sim/
│   ├── Makefile                 # make test-usb / make build / make run-linux
│   ├── sim_top.v / tb_soc.cpp   # Full-SoC Verilator simulator (256 MiB RAM + GD32 SD)
│   └── tb_usb_unit.cpp          # Bit-level USB 1.1 PHY + CDC-ECM protocol unit testbench
└── scripts/
    ├── gen_ddr3_ip.tcl          # Gowin DDR3 IP generation script
    └── synth_gowin.tcl          # Headless Gowin synthesis & timing-driven PnR script
```

---

## Quick Start & Full Build Instructions

### 1. Install Prerequisites (Ubuntu 24.04)

```bash
sudo apt update && sudo apt install -y \
    verilator gcc-riscv64-linux-gnu gcc-arm-none-eabi \
    device-tree-compiler bc bison flex libssl-dev libelf-dev \
    cpio gzip bzip2 curl make git e2fsprogs
```

### 2. Run Bit-Level USB 1.1 CDC-ECM Unit Test (~3 seconds)

```bash
make test-usb
```

This runs a full bit-level USB 1.1 host simulation in Verilator covering USB Reset, `GET_DESCRIPTOR`, `SET_ADDRESS`, `SET_CONFIGURATION`, `SET_INTERFACE(1,1)`, EP1 `NETWORK_CONNECTION(1)`, EP2 128B+ZLP Bulk OUT RX, and EP2 64B+ZLP Bulk IN TX.

### 3. Build Firmware, Userspace (BusyBox + Dropbear SSH), and Linux 6.6

```bash
# 1) Build RV32 BootROM & GD32 4 KiB SD bridge firmware
make bootrom
make gd32

# 2) Download & cross-compile RV32IMA musl + BusyBox + Dropbear SSH
make userspace

# 3) Assemble 38 KiB mini initramfs, 32 MiB ext4 rootfs, & SSH overlay tarball
make rootfs

# 4) Build OpenSBI v1.5.1 + DTB + Linux 6.6.63 & pack 8 MiB W25Q64 Flash image
make linux
```

Key outputs in `linux/out/`:
- `w25q64_linux_at_2m.bin` (**7.07 MiB** / 8 MiB — OpenSBI + DTB + 4.9 MiB Linux at `0x200000`, 949 KiB free)
- `rootfs_ext4.img` (32 MiB persistent `ext4` rootfs with BusyBox + Dropbear SSH)
- `g1_ssh_overlay.tar.gz` (869 KiB incremental overlay for updating an existing TF card without reformatting)

### 4. Boot Linux in Verilator Full-SoC Simulation

```bash
make run-linux
```

### 5. Synthesize & Place-and-Route with Gowin EDA

Place `lichuang_fpga` inside `$GOWIN_HOME/IDE/bin/` (or open `lichuang_fpga.gprj` in Gowin EDA GUI):

```bash
cd "$GOWIN_HOME/IDE/bin"
LD_LIBRARY_PATH=../lib ./gw_sh lichuang_fpga/scripts/synth_gowin.tcl
```

---

## Flashing Real Hardware

> **Hardware Note**:
> - **FPGA JTAG + UART**: Connect debugger in **FPGA mode** (`0403:6010`) to 8-pin header `U20`.
> - **GD32 SWD**: Connect debugger in **ARM / CMSIS-DAP mode** (`0d28:0204`) to 6-pin header `CN1`.
> - **Power Safety**: `USB2` VBUS, `U20` 5V, and expansion header `H5/H6` 5V share a single `+5V_IN` rail without isolation diodes. After flashing, unplug the debugger and power/SSH the board cleanly via a **single USB Type-C cable on `USB2`**.

### 1. Program W25Q64 Flash (Strict 2-Step Order)

> Gowin `programmer_cli --run 32` always starts erasing/programming from `0x000000`. Always program the 2 MiB-padded Linux image **first** (`--run 32`), then program the FPGA bitstream **second** (`--run 9`, which only erases `0x000000..0x0DDFFF` and auto-reloads the FPGA). Use ASCII paths (`/tmp/`).

```bash
cp lichuang_fpga/linux/out/w25q64_linux_at_2m.bin /tmp/w25q64_linux_at_2m.bin
cp lichuang_fpga/impl/pnr/lichuang_fpga.fs /tmp/lichuang_fpga.fs

# Detach ftdi_sio from FT2232H Channel 0 (close serial terminals first)
sudo modprobe -r ftdi_sio

# Step 1: Program Linux image at W25Q64 0x200000 (~3.5 min)
"$GOWIN_HOME/Programmer/bin/programmer_cli" \
    --cable-index 4 --channel 0 --device GW2A-18C \
    --run 32 --mcuFile /tmp/w25q64_linux_at_2m.bin

# Step 2: Program FPGA bitstream at 0x000000 (~30 s, auto-reboots FPGA)
"$GOWIN_HOME/Programmer/bin/programmer_cli" \
    --cable-index 4 --channel 0 --device GW2A-18C \
    --run 9 --fsFile /tmp/lichuang_fpga.fs

# Re-attach serial driver if needed
sudo modprobe ftdi_sio
```

### 2. Flash GD32F303 4 KiB SD Bridge Firmware (One-Time)

```bash
# Switch debugger to ARM mode on 6-pin CN1
uvx pyocd flash -t stm32f103rc -f 1m --base-address 0x08000000 --erase sector \
    firmware/gd32_sd_bridge/gd32_sd_bridge.bin
```

### 3. Write Persistent `ext4` Rootfs to MicroSD Card

```bash
# Option A: Fresh partition image (replace /dev/mmcblk0p1 with your TF card partition!)
sudo dd if=linux/out/rootfs_ext4.img of=/dev/mmcblk0p1 bs=1M status=progress conv=fsync
sudo resize2fs /dev/mmcblk0p1
sync

# Option B: Overlay SSH & networking onto an existing ext4 rootfs without wiping user files
sudo mkdir -p /mnt/g1_tf && sudo mount /dev/mmcblk0p1 /mnt/g1_tf
sudo tar xzf linux/out/g1_ssh_overlay.tar.gz --no-same-owner -C /mnt/g1_tf
sudo chown -R 1000:1000 /mnt/g1_tf/home/g1
sudo chmod 600 /mnt/g1_tf/etc/shadow /mnt/g1_tf/etc/random-seed
sync && sudo umount /mnt/g1_tf
```

---

## Single-Cable USB Virtual Ethernet & SSH Usage

1. Insert the prepared MicroSD card, **unplug the JTAG debugger**, and connect the board's **`USB2` Type-C port** to your Linux/macOS host with a standard USB-C data cable.
2. Wait ~8 seconds for Linux to boot. Your host automatically detects `1209:4731 Generic G1-USB-NIC` via mainline `cdc_ether` (Host MAC `02:47:31:00:00:01`, Board MAC `02:47:31:00:00:02`).
3. Assign a static IP in `192.168.7.0/24` to the new host USB interface:
   ```bash
   sudo ip addr add 192.168.7.1/24 dev <host_usb_iface>
   sudo ip link set <host_usb_iface> up
   ```
4. Connect via `ping`, `ssh`, and `scp`:
   ```bash
   ping 192.168.7.2
   ssh root@192.168.7.2       # Default password: lichuang (or user: g1 / lichuang)
   scp myfile.bin root@192.168.7.2:/root/
   ```
   Run `passwd` inside the board to change passwords, or add your SSH public key to `/root/.ssh/authorized_keys`.

---

## W25Q64 8 MiB Flash Layout

| Start | End | Size | Contents | Load Target |
|---|---|---|---|---|
| `0x000000` | `0x0DDFFF` | **887 KiB** | GW2A-18C FPGA Bitstream (`lichuang_fpga.fs`) | FPGA Config SRAM |
| `0x0DE000` | `0x1FFFFF` | 1.13 MiB | Reserved guard gap | — |
| `0x200000` | `0x200FFF` | **4 KiB** | `G1LX` Boot Header (`magic=0x47314C58`) | Parsed by BootROM |
| `0x201000` | `0x242FFF` | **264 KiB** | OpenSBI v1.5.1 (`fw_jump.bin`) | DDR3 `0x4000_0000` |
| `0x243000` | `0x243FFF` | **4 KiB** | Device Tree (`lichuang_g1.dtb`) | DDR3 `0x41F0_0000` |
| `0x244000` | `0x712B87` | **4.81 MiB** | Linux 6.6.63 (`-Os` + IPv4 + `g1_usbnet` + `g1_sdbridge` + 38 KiB `/init`) | DDR3 `0x4040_0000` |
| `0x712B88` | `0x7FFFFF` | **949 KiB** | Free space | — |

---

## Future Roadmap

With **49% LUTs**, **9 BSRAMs**, **20 DSPs**, and **1 rPLL** still unused:
- **Dual-Core SMP Linux**: Using `VexRiscvLitexSmpCluster_Cc2` (hardware coherent snoop, 4 KiB I$/D$ per core).
- **HDMI / DVI Framebuffer**: Using the remaining `rPLL` and onboard `LVDS_IOR*` pins (`USB3` HDMI connector) with Linux `simplefb`.

## Credits & License

- Most of the RTL implementation, USB 1.1 PHY / CDC-ECM controller, Linux kernel drivers, timing closure, and tooling in this project were developed with **Gemini** and verified on physical hardware.
- CPU core derived from [SpinalHDL VexRiscv](https://github.com/SpinalHDL/VexRiscv) / [pythondata-cpu-vexriscv-smp](https://github.com/litex-hub/pythondata-cpu-vexriscv-smp).
- The DDR3 memory controller (`gowin_ip/ddr3_memory_interface/`) uses the vendor Gowin DDR3 Memory Interface IP; all other SoC RTL, USB PHY/SIE/CDC-ECM logic, firmware, and Linux drivers are open source.
- RTL, firmware, and build scripts are licensed under the **MIT License**; Linux kernel drivers (`linux/drivers/*.c`) are licensed under **GPL-2.0**. See [LICENSE](LICENSE).
