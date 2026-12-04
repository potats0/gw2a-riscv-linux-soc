# 立创·逻辑派 FPGA-G1 (GW2A-LV18) RISC-V Linux SoC 架构文档

> English overview: see [../README_EN.md](../README_EN.md)

## 1. 目标平台硬件核实（基于官方原理图）

| 器件 | 型号 | 关键参数 | FPGA / MCU 关键引脚 |
|---|---|---|---|
| FPGA (`U7`) | `GW2A-LV18PG256C8/I7` | 20,736 LUT4 / 15,552 FF / 46 BSRAM / 24 DSP / 4 rPLL | — |
| 主时钟 (`X3`) | 50 MHz 晶振 | `T7_IOR29A_OSC50M` | `T7` (3.3V) |
| DDR3 (`U29`) | `MT41J128M16JT-125-K` | **256 MiB** (128M × 16-bit, 300 MHz / 600 MT/s) | Bank 4/5 & Bank 7 (1.5V SSTL15) |
| SPI Flash (`U30`) | `W25Q64JVSSIQ` | **8 MiB** SPI NOR Flash | CS=`M9`, CLK=`L10`, MISO=`P10`, MOSI=`R10` |
| Type-C USB (`USB2`) | 16-Pin Type-C | 硬件内置 5.1 kΩ CC 下拉 + `L15` 1.5 kΩ `D+` 上拉 | `D+`=`M14`, `D-`=`M15`, `DP_PULL`=`L15` |
| 调试串口 (`U20`) | 8-Pin JTAG/UART 座 | 115200 8N1 | TX=`F12`, RX=`F13` |
| 按键 & LED | `SW2`/`SW3`, 8×LED | 低电平有效按键（`SW3` 为 SoC 复位） | SW2=`D11`, SW3=`F10`; LED=`G11..L14` |
| ARM MCU (`U1`) | `GD32F303CBT6` | Cortex-M4 @ 120 MHz, 128 KB Flash, 32 KB SRAM | 8 根直连线见下表 |
| MicroSD (`CARD2`) | TF 卡槽 | 接在 GD32 **SPI2** | `PA15`(NSS), `PB3`(SCK), `PB4`(MISO), `PB5`(MOSI) |

### 1.1 时钟树架构（3 / 4 rPLL）

| rPLL 实例 | 输入时钟 | 倍频 / 分频 | VCO | 输出时钟 | 用途 | 实测 Fmax |
|---|---|---|---|---|---|---|
| `u_ddr_pll` | `osc_50m` (50 MHz) | `×6 / ÷1` | 600 MHz | `ddr_mem_clk` (**300 MHz**) → `ddr_user_clk` (**75 MHz**, 1:4) | DDR3 PHY 与控制器 | **131.05 MHz** (0 TNS) |
| `u_cpu_pll` | `osc_50m` (50 MHz) | `×6 / ÷5` | 960 MHz | `soc_clk` (**60.000 MHz**) | VexRiscv CPU + Wishbone SoC | **71.22 MHz** (+2.63 ns 真实余量, 0 TNS) |
| `u_usb_pll` | `soc_clk` (60 MHz) | `×4 / ÷5` | 768 MHz | `usb_clk` (**48.000 MHz**, 0 ppm) | USB 1.1 FS 软 PHY + SIE | **93.41 MHz** (0 TNS) |

*(尚余第 4 颗空闲 `rPLL`，可用于后续扩展 HDMI/DVI 显示输出。)*

### 1.2 GD32F303CBT6 ↔ GW2A-LV18 桥接引脚映射

| GD32 引脚 | 复用功能 | 本设计用途 | FPGA 引脚 |
|---|---|---|---|
| `PA4` | `SPI0_NSS` | SD 桥接 SPI 片选（FPGA 主机 → GD32 从机） | `E15` (`IOT44B`) |
| `PA5` | `SPI0_SCK` | SD 桥接 SPI 时钟（3 MHz 稳定通信） | `L12` (`IOT32B`) |
| `PA6` | `SPI0_MISO` | SD 桥接数据（GD32 → FPGA） | `L13` (`IOT38B`) |
| `PA7` | `SPI0_MOSI` | SD 桥接数据（FPGA → GD32） | `L16` (`IOT34A`) |
| `PA0` | GPIO | `BRIDGE_READY`（GD32 → FPGA：高电平表示命令完成/数据就绪） | `J12` (`IOT18B`) |
| `PA1` | GPIO | `BRIDGE_IRQ`（GD32 → FPGA：块传输完成中断信号） | `J11` (`IOT32A`) |
| `PA2` / `PA3` | `USART1` | 预留辅助串口 | `K11` / `D14` |

---

## 2. 处理器核与内存映射

### 2.1 CPU 核心：`VexRiscv_Linux_8K`
- **ISA**：`RV32IMA` (`rv32ima_zicsr_zifencei_zicntr`，不含 `C` 压缩指令)
- **特权级与 MMU**：M / S / U 模式，完整 **Sv32 MMU**（4-entry I-TLB + 4-entry D-TLB + 硬件二级页表遍历器）
- **L1 缓存**：**8 KiB 2-Way VIPT I-Cache** + **8 KiB 2-Way VIPT D-Cache**（64B Cache Line，16 字 Wishbone 突发填充；2-Way 结构使每路 4 KiB 与 Sv32 4 KiB 页大小对齐，从硬件根除 VIPT 虚拟别名冲突）
- **硬件时钟计数器 (`zicntr`)**：`clint.mtime[63:0]`（1 MHz）直连 `u_cpu.utime`，Linux 直接单周期执行 `rdtime`/`rdtimeh`，零 M-mode SBI 陷入开销
- **DDR3 桥接加速 (`ddr3_wb_bridge.v`)**：128-bit（4 字）读行缓冲 + **1 周期 Posted Write Buffer（后台写缓冲）** + 写命中读缓冲一致性更新 + 干净的 Toggle 跨时钟域握手（60 MHz ↔ 75 MHz）
- **Cacheability 规则**：
  - `physicalAddress[31] == 0` (`0x0000_0000` – `0x7FFF_FFFF`)：可缓存存储区（ROM / SRAM / DDR3）
  - `physicalAddress[31] == 1` (`0x8000_0000` – `0xFFFF_FFFF`)：不可缓存 MMIO 外设区

### 2.2 物理地址空间（Memory Map）

| 起始地址 | 结束地址 | 大小 | 属性 | 外设 / 存储器 | PLIC 中断 |
|---|---|---|---|---|---|
| `0x0000_0000` | `0x0000_3FFF` | 16 KiB | Cached RO | **BootROM**（片上 BSRAM，复位入口 `0x0000_0000`） | — |
| `0x1000_0000` | `0x1000_3FFF` | 16 KiB | Cached RW | **BootSRAM**（片上 BSRAM，BootROM 栈与缓冲） | — |
| `0x4000_0000` | `0x4FFF_FFFF` | **256 MiB** | Cached RW | **DDR3 主内存**（`MT41J128M16JT-125-K`） | — |
| `0xF000_0000` | `0xF000_FFFF` | 64 KiB | Uncached IO | **CLINT**（1 MHz `mtime` / `mtimecmp` / `msip`） | Local MTIP/MSIP |
| `0xF0C0_0000` | `0xF0FF_FFFF` | 4 MiB | Uncached IO | **PLIC**（标准 `riscv,plic0`，7 源，Ctx0=M / Ctx1=S） | Local MEIP/SEIP |
| `0xF100_0000` | `0xF100_00FF` | 256 B | Uncached IO | **UART0 (NS16550A)**（`reg-shift=2`, 115200 8N1） | **IRQ 1** |
| `0xF101_0000` | `0xF101_00FF` | 256 B | Uncached IO | **SPI0 Flash Master**（W25Q64 NOR Flash） | **IRQ 2** |
| `0xF102_0000` | `0xF102_1FFF` | 8 KiB | Uncached IO | **GD32 ARM-SD Bridge**（4 KiB 批量扇区缓冲） | **IRQ 3** |
| `0xF103_0000` | `0xF103_00FF` | 256 B | Uncached IO | **GPIO / SysCtrl**（LED / 按键 / DDR3 校准状态） | **IRQ 4** |
| `0xF104_0000` | `0xF104_1FFF` | 8 KiB | Uncached IO | **USB 1.1 CDC-ECM Virtual NIC**（2 KiB RX/TX 帧缓冲） | **IRQ 5** |

### 2.3 DDR3 运行时内存布局

| 地址 | 大小 | 内容 |
|---|---|---|
| `0x4000_0000` | 512 KiB | OpenSBI v1.5.1 `fw_jump.bin` (`FW_JUMP_ADDR=0x40400000`, `FW_JUMP_FDT_ADDR=0x41F00000`) |
| `0x4040_0000` | ~4.9 MiB | Linux 6.6.63 内核 `Image`（含 38 KiB 极简 C `initramfs_mini.cpio`） |
| `0x41F0_0000` | 64 KiB | 设备树 `lichuang_g1.dtb` |
| `0x4200_0000` | 224 MiB+ | Linux 可用内存（开机后约 237 MiB 可用） |

---

## 3. GD32F303 4 KiB 批量 ARM-SD 桥接协议 (`0xF102_0000`)

FPGA 侧 `gd32_sd_bridge.v` 作为 SPI0 主机（CPOL=0, CPHA=0），GD32F303 作为 SPI0 从机并通过 SPI2 访问板载 MicroSD 卡槽 `CARD2`，支持 **1–8 扇区（最高 4 KiB）批量 `CMD18`/`CMD25` 读写**（并在单扇区时兼容 BootROM）。

### 3.1 SPI 事务帧格式
1. **命令阶段（8 字节，FPGA → GD32）**：
   - `Byte 0`: `0xA5` (Magic)
   - `Byte 1`: `CMD` (`0x01`=GET_INFO, `0x02`=READ_SECTORS, `0x03`=WRITE_SECTORS)
   - `Byte 2..5`: `LBA[31:0]`（小端序）
   - `Byte 6`: `SEC_CNT`（`0` 或 `1` 表示 1 扇区，`2..8` 表示 2–8 扇区批量传输）
   - `Byte 7`: `XOR(Byte 0..6)`
2. **握手就绪**：GD32 收到命令拉低 `PA0 (BRIDGE_READY)`，执行 SPI2 SD 读写，完成后拉高 `PA0` 并触发 `PA1 (BRIDGE_IRQ)`。
3. **数据阶段**：
   - 读操作：`[Status(1B), Reserved(1B), CRC16(2B), Data(512 * N B)]`
   - 写操作：FPGA 发送 `[Data(512 * N B), CRC16(2B)]`，待 `BRIDGE_READY` 变高后读回 1 字节状态码。

### 3.2 MMIO 寄存器映射
- `+0x000` `CTRL`：`[0]` START、`[1]` IRQ_EN、`[3:2]` CMD、`[7:4]` SEC_CNT (1..8)、`[15:8]` CLK_DIV (0 自动采用硬件安全分频)
- `+0x004` `STATUS`：`[0]` BUSY、`[1]` DONE、`[2]` ERR、`[3]` GD32_READY、`[4]` GD32_IRQ、`[15:8]` RESP_CODE
- `+0x008` `LBA`：32-bit 逻辑块地址
- `+0x00C` `INFO_SECTORS`：最近一次 `GET_INFO` 返回的总扇区数
- `+0x010` `CAPS`：`0x0001_0008`（协议版本 1，最大批量 8 扇区 / 4 KiB）
- `+0x200..+0x3FF`：兼容扇区 0 窗口（512 B，供 BootROM 使用）
- `+0x1000..+0x1FFF`：4 KiB 完整批量 BSRAM 缓冲窗口（供 Linux `g1_sdbridge_blk.c` 使用）

---

## 4. USB 1.1 Full-Speed CDC-ECM 虚拟网卡 (`0xF104_0000`)

直接复用板载 Type-C 接口 `USB2`（`M14=D+`, `M15=D-`, `L15=1.5kΩ DP_PULL`），纯 Verilog 实现物理层软 PHY + 协议引擎 + 硬件自动枚举，Linux / macOS 宿主机通过标准 **`cdc_ether`** 免驱识别。

### 4.1 协议与硬件设计
- **物理层 (`usb_fs_phy.v`, 48.000 MHz)**：4× 过采样 DPLL 时钟恢复、NRZI 编解码、6-bit 位填充/去填充、SYNC (`0x80`)、EOP (`2×SE0 + 1×J`) 与 USB Reset 检测。
- **硬件自动枚举 (`usb_cdc_ecm_dev.v`, 48.000 MHz)**：
  - VID:PID = `1209:4731` (`Lichuang G1-USB-NIC`)
  - 宿主机侧 MAC（String 4 `iMACAddress`）：`02:47:31:00:00:01`
  - 板端侧 MAC（`g1_usbnet.c`）：`02:47:31:00:00:02`
  - **EP0 (Control, 64B)**：硬件常量 ROM 自动应答 `GET_DESCRIPTOR`、`SET_ADDRESS`、`SET_CONFIGURATION`、`SET_INTERFACE(1,1)`、`SET_ETHERNET_PACKET_FILTER (0x43)` 等全部标准/类请求。
  - **EP1 IN (Interrupt, 16B)**：配置完成后发送 8 字节 `NETWORK_CONNECTION(1)` 通知宿主机链路 `LOWER_UP`。
  - **EP2 OUT / IN (Bulk, 64B)**：直接传输原始以太网帧（14–1536 B），通过短包 (`< 64 B`) 或 ZLP（0 字节包）定界；未读完前自动回复硬件 NAK 流控。
- **跨时钟域缓冲**：2 KiB 双时钟域 BSRAM RX 缓冲 (`usb_clk` 写 / `soc_clk` 读) + 2 KiB 双时钟域 BSRAM TX 缓冲 (`soc_clk` 写 / `usb_clk` 读)，Toggle 握手传递帧就绪/发送完成事件并触发 PLIC **IRQ 5**。

### 4.2 MMIO 寄存器映射 (`0xF104_0000`, 8 KiB)
- `+0x000` `CTRL`：`[0]` CONNECT（默认 `1`，控制 `L15` 上拉）、`[1]` IRQ_EN、`[2]` RX_ACK (W1P)、`[3]` TX_START (W1P)
- `+0x004` `STATUS`：`[0]` RX_READY、`[1]` TX_BUSY、`[2]` CONFIGURED (`if1_alt==1`)、`[3]` CONNECT、`[15:8]` DEV_ADDR、`[31:16]` RX_LEN
- `+0x008` `TX_LEN`：`[11:0]` 待发送以太网帧长度 (`1..1536`)
- `+0x00C` `IRQ_STAT` (W1C)：`[0]` RX_DONE、`[1]` TX_DONE、`[2]` CFG_CHG
- `+0x010` `DBG_CNT` (RO)：`[15:0]` SETUP 包计数、`[31:16]` 有效令牌计数
- `+0x0800..+0x0FFF`：2 KiB RX 帧缓冲（32-bit 只读）
- `+0x1000..+0x17FF`：2 KiB TX 帧缓冲（32-bit 只写）
