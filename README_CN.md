# 立创·逻辑派 FPGA-G1 (GW2A-LV18) RISC-V Linux SoC

[English](README.md) | **中文**

基于 **立创·逻辑派 FPGA-G1（高云 `GW2A-LV18PG256C8/I7`）** 从零构建的完整 **带 Sv32 MMU 的 RISC-V Linux 6.6 SoC** 开源工程：集成 **60 MHz VexRiscv（8 KiB 2-Way VIPT I/D Cache + 硬件 `rdtime`）**、**256 MiB DDR3**、**8 MiB SPI Flash**、**GD32F303 4 KiB 批量 ARM-SD 桥接（持久化 `ext4` 根文件系统）** 以及 **纯 Verilog 手写免驱 USB 1.1 CDC-ECM 虚拟网卡 + Dropbear SSH** —— 单根 Type-C 线即可同时完成供电、高速联网与 SSH/SCP 登录，上电到挂载 TF 卡进入完整 Linux 仅需 **7.49 秒**。

> **说明：** 本项目的大部分工程实现（SoC RTL、纯 Verilog USB 1.1 软 PHY 与 CDC-ECM 虚拟网卡、Linux 内核驱动、时序收敛、构建脚本与文档）由 **Gemini** 协助完成，并在真实开发板上完成综合烧录与实机验证。

<p align="center">
  <img src="pcb.jpg" width="420" alt="立创·逻辑派 FPGA-G1 单根 Type-C 线运行 RISC-V Linux 6.6 实拍图" />
  <br />
  <em>单根 Type-C 线接入 <code>USB2</code> 运行 Linux 6.6 + USB CDC-ECM 虚拟网卡 + Dropbear SSH（下载器未接 USB 线）</em>
</p>

---

## 核心特性与实机基准数据

### 1. 硬件规格与综合布线结果（GW2A-LV18PG256C8/I7）

| 指标 | 实测规格 / 结果 | 占用 / 时序状态 |
|---|---|---|
| **CPU 核心** | **VexRiscv RV32IMA + Sv32 MMU + `zicntr` 硬件 `rdtime` @ `60.0 MHz`** | 真实 Fmax **71.22 MHz**（+2.63 ns 余量，**0.000 ns TNS**） |
| **L1 缓存** | **8 KiB 2-Way VIPT I-Cache + 8 KiB 2-Way VIPT D-Cache**（64B 行） | 16 字 Wishbone 突发填充，无 VIPT 别名冲突 |
| **主内存 (DDR3)** | **256 MiB MT41J128M16JT-125-K @ `300 MHz`**（600 MT/s, 1:4 → 75 MHz） | 128-bit 读行缓冲 + 1 周期写缓冲，Fmax **131.1 MHz**（0 TNS） |
| **USB 虚拟网卡** | **纯 Verilog USB 1.1 Full-Speed PHY + CDC-ECM 硬件自动枚举**（48 MHz） | Ubuntu/macOS 原生 `cdc_ether` **免驱识别**，Fmax **93.4 MHz**（0 TNS） |
| **TF 卡存储桥接** | **GD32F303CBT6 4 KiB (8 扇区) 批量 `CMD18`/`CMD25` SPI 桥接** | 实测读速 **229 KB/s**，支持持久化 `ext4` 根文件系统 |
| **Logic (LUT/ALU)** | `10,548 / 20,736` | **51%**（尚余近半逻辑资源） |
| **Register (FF/Latch)** | `7,195 / 16,173`（0 Latch） | **45%** |
| **BSRAM / DSP / rPLL** | `37 / 46` (81%) / `4 / 24` (17%) / `3 / 4` (75%) | 仍余 9 块 BSRAM、20 个 DSP、1 个 rPLL |

### 2. 实机运行实测表现

| 测试项 | 实测结果 |
|---|---|
| **开机至 `Run /init`** | **5.24 秒** |
| **开机至挂载 TF 卡 `ext4` 进 Shell** | **7.49 秒** |
| **USB 虚拟网卡 `ping 192.168.7.2`** | **4.18 ms** 平均往返延迟，**0% 丢包** |
| **SSH / SCP 登录** | 单根 Type-C 线直连 `USB2`，`Dropbear 2024.86`（Ed25519）秒级登录 |
| **DDR3 + Cache 压测** | 累计 >100 MiB 连续随机数据 MD5 校验 **0 bit 翻转**，0 条内核 WARNING |

---

## 系统框图

```text
                       +-----------------------------------------------------+
  USB Type-C (USB2)    |             GW2A-LV18 FPGA (60 MHz SoC)             |
  M14/M15/L15  <======>|  usb_fs_phy (48MHz) + usb_cdc_ecm_dev (0xF104_0000) |<-- IRQ 5
  (5V供电 + cdc_ether) |                         |                           |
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

---

## 目录结构

```text
gw2a-riscv-linux-soc/
├── README.md                    # English README
├── README_CN.md                 # 中文文档（本文件）
├── pcb.jpg                      # 单根 Type-C 线实机运行图
├── LICENSE                      # MIT License (Linux drivers: GPL-2.0)
├── Makefile                     # 顶层一键构建入口
├── docs/
│   └── ARCHITECTURE.md          # 完整内存映射、时钟树、SPI/USB 协议与寄存器手册
├── rtl/
│   ├── cpu/VexRiscv_Linux.v     # VexRiscv 8 KiB 2-Way VIPT Cache + Sv32 MMU + utime
│   ├── soc/
│   │   ├── riscv_linux_soc.v    # SoC 顶层（板级无关，FPGA 与 Verilator 共用）
│   │   ├── wb_interconnect.v    # Wishbone B4 2-Master 10-Slave 仲裁互联
│   │   ├── ddr3_wb_bridge.v     # 128-bit 读行缓冲 + Posted Write + 跨时钟域桥
│   │   ├── usb_fs_phy.v         # 纯 Verilog USB 1.1 Full-Speed 软 PHY (48 MHz)
│   │   ├── usb_cdc_ecm_dev.v    # USB SIE + 硬件自动枚举 + CDC-ECM 虚拟网卡
│   │   ├── gd32_sd_bridge.v     # 4 KiB 批量 GD32 ARM-SD SPI 桥接控制器
│   │   ├── clint.v / plic.v     # RISC-V 标准 CLINT (1 MHz) 与 PLIC (7 IRQs)
│   │   ├── uart_16550.v         # NS16550A 兼容串口控制器
│   │   ├── spi_master.v         # W25Q64 SPI NOR Flash 控制器
│   │   ├── gpio_sysctrl.v       # LED / 按键 / DDR3 校准状态寄存器
│   │   └── boot_rom.v / boot_sram.v
│   └── top/lichuang_g1_top.v    # 板级顶层（3×rPLL + DDR3 IP + USB 三态 IO）
├── constraints/
│   ├── lichuang_g1.cst          # 核对原理图的完整引脚约束
│   └── lichuang_g1.sdc          # 60/75/48 MHz 时序与过约束配置
├── gowin_ip/ddr3_memory_interface/  # MT41J128M16JT-125-K DDR3 IP 配置与网表
├── firmware/
│   ├── bootrom/                 # RV32 BootROM（优先从 W25Q64 加载，自动回退 TF 卡）
│   └── gd32_sd_bridge/          # GD32F303CBT6 裸机固件（4 KiB CMD18/CMD25 桥接）
├── linux/
│   ├── drivers/
│   │   ├── g1_sdbridge_blk.c    # Linux 6.6 块设备驱动 (/dev/g1sd, 4 KiB 批量)
│   │   └── g1_usbnet.c          # Linux 6.6 USB CDC-ECM 虚拟网卡驱动 (usb0)
│   ├── mini_init/
│   │   ├── switch_init.c        # 38 KiB 极简 C 引导（挂载 TF 卡并 switch_root）
│   │   └── seedrng.c            # 早期熵池初始化工具（消除 Dropbear/getrandom 阻塞）
│   ├── toolchain/               # RV32IMA musl 补丁源码 (libgcc_rv32.c / tf_shim.c)
│   ├── lichuang_g1.dts          # 实机设备树 (60 MHz)
│   ├── lichuang_g1_sim.dts      # Verilator 仿真设备树 (50 MHz)
│   ├── linux_rv32_fragment.cfg  # 精简网络内核配置碎片
│   ├── build_userspace.sh       # 一键下载编译 musl + BusyBox + Dropbear SSH
│   ├── build_rootfs.sh          # 打包极简 Flash initramfs + TF 卡 ext4 + SSH 覆盖包
│   ├── build_linux.sh           # 一键构建 OpenSBI + DTB + Linux 6.6 + 8 MiB Flash 镜像
│   └── pack_boot_image.py       # G1LX 启动镜像打包工具
├── sim/
│   ├── Makefile                 # make test-usb / make build / make run-linux
│   ├── sim_top.v / tb_soc.cpp   # Verilator 整机仿真（256 MiB RAM + GD32 SD 模型）
│   └── tb_usb_unit.cpp          # 位级 USB 1.1 PHY + CDC-ECM 协议单元测试
└── scripts/
    ├── gen_ddr3_ip.tcl          # 高云 DDR3 IP 重生成脚本
    └── synth_gowin.tcl          # 高云无头综合 + 时序驱动布局布线脚本
```

---

## 快速上手与完整复现指南

### 1. 安装依赖（Ubuntu 24.04）

```bash
sudo apt update && sudo apt install -y \
    verilator gcc-riscv64-linux-gnu gcc-arm-none-eabi \
    device-tree-compiler bc bison flex libssl-dev libelf-dev \
    cpio gzip bzip2 curl make git e2fsprogs
```

### 2. 运行 USB 协议位级单元测试（3 秒验证）

```bash
make test-usb
```

正常输出全部 `[PASS]`（覆盖 USB Reset、EP0 自动枚举、EP1 链路通知、EP2 128B+ZLP 收帧与 64B+ZLP 发帧）。

### 3. 一键构建用户态、Linux 内核与镜像

```bash
# 1) 编译 BootROM 与 GD32 4 KiB SD 桥接固件
make bootrom
make gd32

# 2) 下载并交叉编译 RV32IMA musl + 全网络 BusyBox + Dropbear SSH
make userspace

# 3) 打包 38 KiB 极简 Flash initramfs、32 MiB TF 卡 ext4 与 SSH 覆盖包
make rootfs

# 4) 编译 OpenSBI v1.5.1 + 设备树 + Linux 6.6.63 并打包 8 MiB W25Q64 镜像
make linux
```

生成产物全部位于 `linux/out/`：
- `w25q64_linux_at_2m.bin`（**7.07 MiB** / 8 MiB，含 `0x200000` 处的 OpenSBI + DTB + Linux 4.9 MiB，尚余 949 KiB）
- `rootfs_ext4.img`（32 MiB 持久化 `ext4` 根文件系统，含 BusyBox + Dropbear SSH）
- `g1_ssh_overlay.tar.gz`（869 KiB 增量覆盖包，可直接解压到已有 TF 卡）

### 4. Verilator 整机仿真启动 Linux

```bash
make run-linux
```

### 5. 高云 FPGA 综合与布局布线

将 `lichuang_fpga` 放在 `$GOWIN_HOME/IDE/bin/` 下（或修改脚本路径），执行：

```bash
cd "$GOWIN_HOME/IDE/bin"
LD_LIBRARY_PATH=../lib ./gw_sh lichuang_fpga/scripts/synth_gowin.tcl
```

*(也可直接用 Gowin EDA GUI 打开 `lichuang_fpga.gprj` 点击 Run All。)*

---

## 实机烧录步骤

> **下载座与供电提示**：
> - **FPGA 下载 + 串口**：接 8-pin `U20`，下载器切至 **FPGA 模式** (`0403:6010`)。
> - **GD32 下载**：接 6-pin `CN1`，下载器切至 **ARM / CMSIS-DAP 模式** (`0d28:0204`)。
> - **供电安全**：板载 `USB2` VBUS、`U20` 5V、排针 `H5/H6` 5V 内部直连 `+5V_IN`，烧录完建议**拔掉下载器，仅插单根 `USB2` Type-C 线**供电并 SSH 登录。

### 1. 烧录 W25Q64 Linux 镜像与 FPGA 比特流（严格两步顺序！）

> 高云 `programmer_cli` 不支持含中文的路径，请先复制到 `/tmp/`；且 `--run 32` 始终从 `0x000000` 开写，因此**必须先刷 `--run 32`，再刷 `--run 9`**！

```bash
cp lichuang_fpga/linux/out/w25q64_linux_at_2m.bin /tmp/w25q64_linux_at_2m.bin
cp lichuang_fpga/impl/pnr/lichuang_fpga.fs /tmp/lichuang_fpga.fs

# 卸载占用 FT2232H 通道 0 的 ftdi_sio（先关闭串口终端）
sudo modprobe -r ftdi_sio

# Step 1: 写入 Linux 镜像到 W25Q64 0x200000（约 3.5 分钟）
"$GOWIN_HOME/Programmer/bin/programmer_cli" \
    --cable-index 4 --channel 0 --device GW2A-18C \
    --run 32 --mcuFile /tmp/w25q64_linux_at_2m.bin

# Step 2: 写入 FPGA 比特流到 0x000000（约 30 秒，不动 0x200000 且自动重载 FPGA）
"$GOWIN_HOME/Programmer/bin/programmer_cli" \
    --cable-index 4 --channel 0 --device GW2A-18C \
    --run 9 --fsFile /tmp/lichuang_fpga.fs

# 恢复串口驱动（如需看串口日志）
sudo modprobe ftdi_sio
```

### 2. 烧录 GD32F303 4 KiB SD 桥接固件（仅首次需要）

```bash
# 下载器切 ARM 模式接 6-pin CN1
uvx pyocd flash -t stm32f103rc -f 1m --base-address 0x08000000 --erase sector \
    firmware/gd32_sd_bridge/gd32_sd_bridge.bin
```

### 3. 写入 TF 卡 `ext4` 根文件系统

```bash
# 方式 A：全新写入分区（以 /dev/mmcblk0p1 为例，务必确认设备名！）
sudo dd if=linux/out/rootfs_ext4.img of=/dev/mmcblk0p1 bs=1M status=progress conv=fsync
sudo resize2fs /dev/mmcblk0p1
sync

# 方式 B：保留已有 TF 卡文件，仅增量覆盖 SSH + 网络工具
sudo mkdir -p /mnt/g1_tf && sudo mount /dev/mmcblk0p1 /mnt/g1_tf
sudo tar xzf linux/out/g1_ssh_overlay.tar.gz --no-same-owner -C /mnt/g1_tf
sudo chown -R 1000:1000 /mnt/g1_tf/home/g1
sudo chmod 600 /mnt/g1_tf/etc/shadow /mnt/g1_tf/etc/random-seed
sync && sudo umount /mnt/g1_tf
```

---

## 单根 Type-C 线直连 SSH 使用指南

1. 插入准备好的 TF 卡，**拔掉下载器**，仅用一根 Type-C 数据线将板载 **`USB2`** 连接到 Ubuntu / Linux / macOS 电脑。
2. 等待 **~8 秒**启动完成后，电脑会免驱识别到 `1209:4731 Generic G1-USB-NIC` 并出现一张新网卡（例如 `enp...` 或 `usb0`，MAC `02:47:31:00:00:01`）。
3. 在电脑上将该网卡 IP 设为 `192.168.7.1/24`（或同网段任意地址如 `192.168.7.3/24`）：
   ```bash
   sudo ip addr add 192.168.7.1/24 dev <你的USB网卡名>
   sudo ip link set <你的USB网卡名> up
   ```
4. 直接 `ping`、`ssh` 与 `scp`：
   ```bash
   ping 192.168.7.2
   ssh root@192.168.7.2       # 默认密码: lichuang（也可用普通用户 g1 / lichuang）
   scp test.bin root@192.168.7.2:/root/
   ```
   登录后可随时执行 `passwd` 修改密码，或将电脑公钥写入 `/root/.ssh/authorized_keys` 实现免密登录。

---

## W25Q64 8 MiB Flash 存储布局

| 起始地址 | 结束地址 | 大小 | 内容 | 加载目标 |
|---|---|---|---|---|
| `0x000000` | `0x0DDFFF` | **887 KiB** | GW2A-18C FPGA 比特流 (`lichuang_fpga.fs`) | FPGA 配置 SRAM |
| `0x0DE000` | `0x1FFFFF` | 1.13 MiB | 安全保留区 | — |
| `0x200000` | `0x200FFF` | **4 KiB** | `G1LX` 启动头 (`magic=0x47314C58`) | BootROM 解析 |
| `0x201000` | `0x242FFF` | **264 KiB** | OpenSBI v1.5.1 (`fw_jump.bin`) | DDR3 `0x4000_0000` |
| `0x243000` | `0x243FFF` | **4 KiB** | 设备树 (`lichuang_g1.dtb`) | DDR3 `0x41F0_0000` |
| `0x244000` | `0x712B87` | **4.81 MiB** | Linux 6.6.63 (`-Os` + IPv4 + `g1_usbnet` + `g1_sdbridge` + 38 KiB `/init`) | DDR3 `0x4040_0000` |
| `0x712B88` | `0x7FFFFF` | **949 KiB** | 空闲余量 | — |

---

## 后续可扩展方向

当前片上尚余 **49% LUT**、**9 BSRAM**、**20 DSP** 与 **1 颗空闲 rPLL**，适合继续探索：
- **双核 SMP Linux**：基于 `VexRiscvLitexSmpCluster_Cc2`（每核 4K+4K Cache + 硬件缓存一致性），GW2A-18 资源足以容纳双核 SMP。
- **HDMI / DVI 帧缓冲显示**：利用剩余的 1 颗 `rPLL` 与板载 `LVDS_IOR*` 引脚（`USB3` HDMI 座）实现 DDR3 DMA 扫描与 Linux `simplefb`。

## 致谢与协议

- 本项目大部分 RTL、纯 Verilog USB 1.1 软 PHY 与 CDC-ECM 虚拟网卡、Linux 内核驱动、时序收敛及构建文档由 **Gemini** 协助完成，并经真实开发板验证。
- CPU 核心基于 [SpinalHDL VexRiscv](https://github.com/SpinalHDL/VexRiscv) / [pythondata-cpu-vexriscv-smp](https://github.com/litex-hub/pythondata-cpu-vexriscv-smp)。
- DDR3 控制器 (`gowin_ip/ddr3_memory_interface/`) 使用高云官方 DDR3 Memory Interface IP；其余 SoC 总线、外设、USB PHY/CDC-ECM、固件与 Linux 驱动均为开源实现。
- 本仓库 RTL、固件与脚本采用 **MIT License**，Linux 内核驱动 (`linux/drivers/*.c`) 采用 **GPL-2.0**，详见 [LICENSE](LICENSE)。
