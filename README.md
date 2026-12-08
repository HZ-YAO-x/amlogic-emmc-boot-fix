# Amlogic 盒子 eMMC 固化后无法启动 · 通用排查与修复方案

> 适用：斐讯 N1 / S905、S905D、S905X、S905X2/X3、S912 等 Amlogic 盒子，用 Armbian（ophub 镜像）写入 eMMC / SD / USB 后出现「安装脚本报 SUCCESS，但拔掉安装盘就起不来」。
>
> 全部结论来自实机验证（Phicomm N1 + Armbian 25.11.0 + 内核 6.1.158-ophub），不是文档复述。

---

## TL;DR

`armbian-install` 报 `[SUCCESS]` 只代表**文件拷完了**，它不写 u-boot 环境变量。而 `parted mklabel msdos` 重建分区表时会把原厂的 **env 区**一起抹掉，引导器于是退回内置默认 env —— 默认的 `start_autoscript` 链**只走 USB，不调用 eMMC 分支**。

所以「装完就死」是必然结果，不是偶发故障。往 eMMC 塞多少脚本、叫多少种名字都没用，链子根本不会去读。

**修复只有两步：**

```bash
# 1) 插着安装盘启动，在会被执行的 autoscript 里写 env
setenv start_autoscript 'if mmcinfo; then run start_mmc_autoscript; fi; if usb start; then run start_usb_autoscript; fi; run start_emmc_autoscript'
mmc dev 1          # ← 少了这句，下一句会静默失败
saveenv

# 2) 往 eMMC boot 分区放通用 autoscript（三个文件名）
cp autoscript-universal.bin /mnt/emmc/{emmc,s905,aml}_autoscript
```

最难发现的坑：**`saveenv` 之前必须先 `mmc dev <n>`**，否则它返回成功但什么都不写。

---

## 目录

- [0. 先明确一件事](#0-先明确一件事)
- [1. 启动链原理](#1-启动链原理理解这个一切都能推出来)
- [2. 分层诊断决策树](#2-分层诊断决策树)
- [3. 核心技巧：没有串口时让 u-boot 回传状态](#3-核心技巧没有串口时让-u-boot-把状态回传给你)
- [4. 修复：env 层](#4-修复env-层最关键的一层)
- [5. 修复：文件层](#5-修复文件层通用-autoscript)
- [6. 保底方案](#6-保底方案前五节都不成立时)
- [7. 固化 SOP](#7-预防固化标准作业顺序sop)
- [8. 踩坑清单](#8-踩坑清单)
- [9. 速查命令](#9-速查命令)
- [附：实机关键数据](#附本次实机关键数据n1)

## 仓库内容

| 路径 | 说明 |
|---|---|
| `templates/env-init.script` | u-boot env 初始化脚本（含 `mmc dev`，固化后必做） |
| `templates/autoscript-universal.script` | 通用自启脚本，`mmc 1/0/2` 三重兜底 + 固定 MAC |
| `templates/diag-probe.script` | 诊断探针，把 u-boot 内部状态回传到 `/proc/cmdline` |
| `templates/install-autoscript.sh` | 一键：渲染占位符 → `mkimage` 封装 → 装成多个文件名 |

占位符 `<MMC_DEV>` / `<设备MAC>` 由 `install-autoscript.sh` 自动替换：

```sh
./install-autoscript.sh /mnt/emmc ./autoscript-universal.script 1 fc:7c:02:8c:40:fc \
    emmc_autoscript s905_autoscript aml_autoscript
```

---

## 0. 先明确一件事

`armbian-install` 返回 `[SUCCESS]` **只代表文件拷完了**，不代表能启动。它做完的是：

- `parted` 重建 MBR 分区表
- `dd` 写 4MB 引导器到目标盘偏移 0
- 拷 `/boot` 与整个 rootfs
- 更新 `uEnv.txt` 的 root UUID、fstab、`/etc/ophub-release` 的 `DISK_TYPE`

它**不做**的是：写 u-boot 环境变量。而这恰好是 Amlogic 老引导器决定「去哪个设备找启动脚本」的唯一依据。

---

## 1. 启动链原理（理解这个，一切都能推出来）

Amlogic 盒子的启动是四段式：

```
① BootROM（SoC 固化，不可改）
      ↓ 读目标介质偏移 0 的 4MB bootloader.img
② BL2 + 老版 u-boot（2015 版，实测是压缩的，strings 提取不到明文 env）
      ↓ 读「u-boot 环境变量」，读不到就用编译进二进制的默认 env
③ bootcmd → start_autoscript（决定去哪个设备找脚本）
      ↓ fatload <dev> <脚本>  →  autoscr
④ 脚本：fatload uEnv.txt → env import → fatload 内核/initrd/dtb → booti
```

老 u-boot 认得的脚本名和介质编号，实测（N1）如下：

| 设备 | u-boot 里的编号 | 脚本文件名 | 备注 |
|---|---|---|---|
| SD 卡槽 | `mmc 0` | `s905_autoscript` | N1 无卡槽，恒失败 |
| eMMC | `mmc 1` | `emmc_autoscript` | 目标设备 |
| USB | `usb 0` ~ `usb 3` | `s905_autoscript` | 插安装盘时走这条 |

关键的 `start_autoscript` 链（ophub 提供的标准版本）：

```
start_autoscript = if mmcinfo; then run start_mmc_autoscript; fi;
                   if usb start; then run start_usb_autoscript; fi;
                   run start_emmc_autoscript
```

### 为什么「装完就死」——两个致命点

**致命点 1：文件被删。** `armbian-install` 拷 boot 分区时执行了：

```sh
rm -f ${DIR_INSTALL}/s9*     # 删掉 s905_autoscript
rm -f ${DIR_INSTALL}/aml*    # 删掉 aml_autoscript
```

只留下 `emmc_autoscript`。而某些默认 env 的链子只找 `s905_autoscript`，于是「名字对不上 → 空转 → 掉进 storeboot（安卓 recovery）」。

**致命点 2（更隐蔽、更常见）：env 被抹掉。** `parted mklabel msdos` 重建分区表时，原厂那套分区布局（bootloader / reserved / **env** / logo）从分区表里消失，env 区被清空。

实测证据（N1）：

- 分区表里 p1 起始扇区 139264 = **68MB**，前 68MB 没有任何分区条目
- 0–2MB 有数据（引导器），**2–40MB 全零**，48–68MB 全零
- 前 68MB 搜不到任何 `bootcmd=` 字符串 → **eMMC 上没有有效 env**
- `boot0` / `boot1` 也全零（正常，ophub 方案不写 boot 分区）

于是 u-boot 用**内置默认 env**。而这份默认 env 的特点是：

> `start_emmc_autoscript` 这个变量**存在**，`start_usb_autoscript` 也存在，但默认的 `start_autoscript` 链**只走 USB**，根本不调用 mmc 那条。

这解释了一切矛盾现象：**插着安装盘能正常启动，拔掉就死**——因为它压根没去 eMMC 找过脚本。所以往 eMMC 的 boot 分区放多少脚本、叫多少种名字，都不会有任何效果。

---

## 2. 分层诊断决策树

按顺序做，**不要跳层**。前一层没确认就动下一层，必然白折腾。

```
现象：拔盘后不启动（黑屏 / 进 recovery / 完全无网络）

├─ L0 先确认「真的没起来」，别被假信号骗
│     ❌ ping 通 ≠ 设备在线（Windows 下 ARP 失败也会返回成功退出码）
│     ✅ 用 TCP 端口探测 + ARP 表交叉验证：
│        timeout 1 bash -c "exec 3<>/dev/tcp/<IP>/22"
│        arp -a | grep <IP>
│        全网段扫一遍，确认没有换 IP 的设备
│
├─ L1 文件层：boot 分区里的东西齐不齐
│     uEnv.txt 的 LINUX / INITRD / FDT 三个文件是否都存在且非零
│     uEnv.txt 的 root=UUID 是否等于 blkid 目标根分区的 UUID
│     fstab 是否用同一 UUID
│     ⚠️ 静态检查只能排除「文件缺失 / UUID 错」，不能证明「脚本被调用」
│
├─ L2 env 层（90% 的问题在这一层）
│     eMMC 上有没有有效 env？→ 前 68MB 搜 bootcmd=
│     有 → 读出来看 start_autoscript 链里有没有 emmc 分支
│     无 → 必然在用默认 env，直接跳到第 4 节修复
│
├─ L3 设备层：u-boot 到底能不能读目标分区
│     用第 3 节的「启动参数回传」实测 fatload 结果
│
└─ L4 引导器层：偏移 0 的 bootloader 本身是否正常
      boot0/boot1 全零属正常；用户区偏移 0 的有效性可用「插安装盘能否启动」间接证明
```

---

## 3. 核心技巧：没有串口时，让 u-boot 把状态回传给你

这是整套方法里最有价值的部分。**u-boot 脚本可以改 kernel bootargs，而 Linux 起来后 `/proc/cmdline` 会把它原样打印出来** —— 等于给自己开了一条从 bootloader 到 Linux 的诊断回传通道。

做法：在会被执行的 autoscript（通常是安装盘上的 `s905_autoscript`）**开头**插入探测代码，把结果拼进启动参数。

```bash
# 诊断探针（插在脚本最前面）
setenv dg "D:"
if printenv start_emmc_autoscript; then setenv dg "${dg}ENV=Y,"; else setenv dg "${dg}ENV=N,"; fi
if fatload mmc 0 1080000 uEnv.txt; then setenv dg "${dg}M0=Y,"; else setenv dg "${dg}M0=N,"; fi
if fatload mmc 1 1080000 uEnv.txt; then setenv dg "${dg}M1=Y,"; else setenv dg "${dg}M1=N,"; fi
if fatload usb 0 1080000 uEnv.txt; then setenv dg "${dg}U0=Y,"; else setenv dg "${dg}U0=N,"; fi
if mmc dev 1;           then setenv dg "${dg}DEV1=Y,"; else setenv dg "${dg}DEV1=N,"; fi
if saveenv;             then setenv dg "${dg}SV=Y,";   else setenv dg "${dg}SV=N,"; fi
setenv n1test HELLO42
```

然后把原来的 `setenv bootargs ${APPEND};` 改成：

```bash
setenv bootargs ${APPEND} dg=${dg}
```

重启后读回来：

```bash
cat /proc/cmdline | tr ' ' '\n' | grep dg
# D:ENV=N,M0=N,M1=Y,U0=Y,DEV1=Y,SV=Y,
```

每个字段的含义与对应结论：

| 字段 | 含义 | 判读 |
|---|---|---|
| `ENV=Y` | env 里已有 `start_emmc_autoscript` | 但**存在 ≠ 被调用**，要看链子 |
| `M1=Y` | u-boot 能 `fatload` eMMC 的 `uEnv.txt` | 设备号 = 1，FAT 可读，文件系统没问题 |
| `M0=N` | `mmc 0` 读不到 | N1 无 SD 卡槽，正常 |
| `DEV1=Y` | `mmc dev 1` 成功 | eMMC 可初始化 |
| `SV=N` | `saveenv` 失败 | **典型：没先 `mmc dev`** |
| `n1test` 跨重启还在 | env 写入成功并持久化 | 用唯一字符串验证，不要靠猜 |

> 如果 bootargs 这条路被堵（例如脚本不经过 bootargs 就 booti），替代回传通道：`fatwrite` 把结果写回安装盘的 FAT 分区、或直接接 HDMI 看脚本里的 `echo`。**HDMI 是最省事的，能接就接。**

---

## 4. 修复：env 层（最关键的一层）

目标：让 `start_autoscript` 链里包含 eMMC 分支，并且**写进 eMMC 持久化**。

### 4.1 env 内容（标准四段式）

```bash
setenv bootcmd 'run start_autoscript; run storeboot'
setenv start_autoscript 'if mmcinfo; then run start_mmc_autoscript; fi; if usb start; then run start_usb_autoscript; fi; run start_emmc_autoscript'
setenv start_emmc_autoscript 'if fatload mmc 1 1020000 emmc_autoscript; then autoscr 1020000; fi;'
setenv start_mmc_autoscript 'if fatload mmc 0 1020000 s905_autoscript; then autoscr 1020000; fi;'
setenv start_usb_autoscript 'for usbdev in 0 1 2 3; do if fatload usb ${usbdev} 1020000 s905_autoscript; then autoscr 1020000; fi; done'
setenv upgrade_step 2
```

### 4.2 必须注意的两个字

```bash
mmc dev 1          # ← 少了这一句，下一句会「静默失败」
saveenv
```

实测对比：

| 做法 | `saveenv` 返回 | 重启后 env 是否还在 |
|---|---|---|
| 直接 `saveenv` | 成功返回，但**什么都不写** | ❌ 不在 |
| 先 `mmc dev 1`，再 `saveenv` | 成功 | ✅ 在 |

老 u-boot 的 env 存在 MMC 的裸偏移上，写之前必须先把该设备初始化。**它不会报错**，这是最坑的地方——看起来一切都对，但每次启动都在用默认 env。

### 4.3 怎么把这段代码送进 u-boot 执行

只有「正在被执行的脚本」才有机会 `setenv` + `saveenv`。所以：

1. 插着安装盘启动 → 这条链是通的 → 它会 `fatload usb N s905_autoscript` 并 `autoscr`
2. 把上面两段（env 设置 + `mmc dev 1` + `saveenv`）**插到安装盘 `/boot/s905_autoscript` 的最前面**
3. 后面保留原有启动逻辑（这样本次仍能正常进系统）
4. 重启一次 → env 落盘
5. 再关机、拔盘、上电

封装命令（与出厂文件格式一致，实测复现无误）：

```sh
mkimage -A arm -O linux -T script -C none -n "env init" -d env-init.script env-init.bin
cp env-init.bin /boot/s905_autoscript     # FAT 分区，注意加 sync
sync
```

封装格式校验方法：拿出厂脚本的文本版重新 `mkimage` 一遍，与出厂二进制比对——**大小、数据 CRC、头部字段应完全一致**（本次验证：1351 字节、dcrc `1552c6cc`）。一致才说明你的 `mkimage` 与这颗 u-boot 兼容。

---

## 5. 修复：文件层（通用 autoscript）

env 修好之后，eMMC 上还需要一个「无论设备号编成几都能量到」的脚本。因为不同厂商的 u-boot 对 eMMC 的编号可能是 `mmc 0` 或 `mmc 1`，写死一个值就是在赌。

```bash
echo "=== autoboot start ==="
setenv ea 0x1080000
setenv ka 0x11000000
setenv ra 0x15000000
setenv fa 0x1000000
if fatload mmc 1 ${ea} uEnv.txt; then
	env import -t ${ea} ${filesize}
	setenv bootargs ${APPEND} mac=<设备MAC>
	if fatload mmc 1 ${ka} ${LINUX}; then
		if fatload mmc 1 ${ra} ${INITRD}; then
			if fatload mmc 1 ${fa} ${FDT}; then
				booti ${ka} ${ra} ${fa}
			fi
		fi
	fi
fi
# 对 mmc 0 / mmc 2 重复同样的块（booti 成功就不会返回，失败会继续往下走）
echo "=== autoboot FAILED ==="
```

要点：

- **多设备号兜底**：依次试 `mmc 1` / `mmc 0` / `mmc 2`，命中即启动
- **多命名兜底**：同一份内容存成 `emmc_autoscript`、`s905_autoscript`、`aml_autoscript` 三个名字，不管链子找哪个都能命中
- **不要依赖 `u-boot.emmc` 中转**：少一次交接就少一个失败点。内核若是 arm64 原生 `Image`（头部可见 `TEXT_OFFSET` 已是 `0x0108` 之类的补丁值），老 u-boot 的 `booti` 可直接启动
- **写进 `mac=`**：固化后首次启动常因 MAC 变化导致 DHCP 换 IP，把设备 MAC 硬编码进 bootargs，IP 才稳定
- **单行长度别超 200 字符**：老 u-boot 有行缓冲上限（`CONFIG_SYS_CBSIZE`），超长会被截断导致语法错误。多行嵌套 `if` 是安全的写法

---

## 6. 保底方案（前五节都不成立时）

| 层级 | 手段 | 风险 | 何时用 |
|---|---|---|---|
| L3 | 重写偏移 0 的 4MB bootloader | 中 | 引导器本身损坏（插安装盘也起不来） |
| L3 | 把主线 u-boot 作为 `u-boot.emmc` 放 FAT，由老 u-boot `go` 过去 | 低 | 需要主线 u-boot 的 distro_boot 能力时 |
| L4 | 恢复原厂分区表后重装 | 高 | 已确认 env / 分区结构彻底错乱 |
| L4 | USB Burning Tool 重刷原厂固件 | 高（需拆机短接） | 最终兜底，社区里「eMMC 分区问题」的标准答案 |

社区常说「是 eMMC 分区问题，建议重刷原厂固件」——这话**方向对、成本过高**。本质就是 env 区被抹 + 分区表丢失，用第 4 节的方式重建 env 就能解决，不必拆机。

---

## 7. 预防：固化标准作业顺序（SOP）

把顺序改一下，就能完全避开这个坑：

```
1. 从安装盘启动，确认正常工作
2. 记录设备 MAC（cat /sys/class/net/eth0/address）
3. armbian-install → 选机型 ID → 选文件系统
4. ★ 仍然插着安装盘，立刻执行 env 初始化（第 4 节：setenv + mmc dev + saveenv）
5. ★ 反过来验证：搜 eMMC 前 68MB 是否出现 bootcmd=，或用唯一标记跨重启验证
6. 预置通用 autoscript 到 eMMC boot 分区（第 5 节，三个文件名）
7. 关机 → 拔盘 → 上电
8. 验证 findmnt / 落在 mmcblkXp2，且 lsblk 里没有 sdX
9. 再重启一次，确认稳定（一次成功可能是巧合）
```

**第 4 步是整个流程里最容易漏的一步**，也是官方教程普遍缺失的一步——因为写文档的人用的是「原厂分区表还在」的机器，env 本来就有。

---

## 8. 踩坑清单

| 坑 | 事实 |
|---|---|
| `ping` 通就认为设备在线 | Windows 下 ARP 解析失败也返回成功退出码，必须用 TCP 端口 + ARP 表验证 |
| eMMC 的 `boot0` 全零 → 判断「没写引导器」 | 错。ophub 方案把引导器写在**用户区偏移 0**，boot0 本来就该是零 |
| 用户区偏移 0 前 512 字节全零 → 判断「没写进去」 | 错。源文件首个扇区本身就是空的（安卓 bootloader 结构），要从 sector 1 起逐字节比对 |
| 反复换脚本文件名 | 在 env 缺失时完全无效，因为链子不会去读 |
| `saveenv` 不报错就以为写进去了 | 必须先 `mmc dev <n>`，否则静默失败 |
| `uEnv.txt` 的 UUID 对了就以为能启动 | 只排除了 L1，L2 才是常见死因 |
| 只重启一次就宣布成功 | 至少重启两次，确认 env 持久化稳定 |
| `poweroff` 卡住 | 停掉 `cups` / `cups-browsed` / `rpcbind` 再关机，否则 systemd 会被 90 秒超时拖住 |

---

## 9. 速查命令

```sh
# 一眼判断当前从哪启动
findmnt -no SOURCE,FSTYPE /
cat /proc/cmdline
lsblk -o NAME,SIZE,FSTYPE,LABEL,MOUNTPOINT | grep -vE 'loop|zram'

# 判断 eMMC 上有没有有效 env
dd if=/dev/mmcblk2 bs=1M count=68 2>/dev/null | strings -t d -n 6 | grep -a 'bootcmd='

# 确认目标根分区 UUID 与 uEnv.txt 一致
blkid -s UUID -o value /dev/mmcblk2p2
grep -o 'root=UUID=[a-f0-9-]*' /boot/uEnv.txt

# 封装 autoscript（格式与出厂一致）
mkimage -A arm -O linux -T script -C none -n "name" -d in.script out.bin

# 干净关机（避免 shutdown 卡住）
systemctl stop cups cups-browsed rpcbind rpcbind.socket
sync; sync; systemctl poweroff
```

---

## 附：本次实机关键数据（N1）

| 项 | 值 |
|---|---|
| 机型 / 机型 ID | Phicomm-N1 / `101`（s905d） |
| 引导器 | `u-boot-2015-phicomm-n1.bin`（4MB，压缩） |
| eMMC 编号 | `mmc 1`（`mmc 0` = SD 卡槽，不可用） |
| 分区 | `p1` 511M vfat `BOOT_EMMC` @ sector 139264(68MB)，`p2` 6.5G ext4 `ROOTFS_EMMC` |
| 根 UUID | `0cf88f8e-aaf2-4bd9-a41e-a581ac4239bc` |
| MAC | `fc:7c:02:8c:40:fc` |
| env 设备 | MMC 裸偏移，**写入前必须 `mmc dev 1`** |

---

## License

MIT，见 [LICENSE](LICENSE)。
