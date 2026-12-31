# RA80v2 工程排查与实测结论

本文档记录将 CMCC PZ-L8 NSS 方案迁移至小米 AX3000 v2（RA80v2）过程中的实测结论、根因与踩坑（2026-11-22 至 2026-12-29）。相关背景见 [FINDINGS.md](FINDINGS.md)、[RECOVERY.md](RECOVERY.md) 与 [WIFILI.md](WIFILI.md)。凡属未完成真机全量验证或仅基于静态阅读的结论，均已显式标注。

- **硬件**：IPQ5018（2× Cortex-A53，256 MB RAM，128 MiB GigaDevice SPI NAND）+ Motorcomm YT9215 交换机（`chip_id=0x90020001`，MDIO `90000.mdio-1:1d`）+ QCN6122 5 GHz 射频（`b00a040.wifi`）+ IPQ5018 内置 2.4 GHz 射频（`c000000.wifi`）。
- **基线**：OpenWrt `v25.12.5`（Linux `6.12.94`，`backports-6.18.26`，`NSS.FW.12.5-210-MP.R`）。

端口映射（核对自原厂 `1.0.34` `etc/config/port_map`）：

```text
WAN  (丝印 WAN)   <- YT9215 Port 3 <-> Port 4 <-> IPQ5018 内置 GE PHY (addr 7) -> GMAC0 / dp1 (eth0)
LAN3 (丝印 LAN 3) <- YT9215 Port 2 \
LAN2 (丝印 LAN 2) <- YT9215 Port 1  +-- YT9215 Port 8 <-SGMII-> uniphy -> GMAC1 / dp2 (eth1, fixed-0:00)
LAN1 (丝印 LAN 1) <- YT9215 Port 0 /
```

闪存布局（112 MiB 合并分区，需大分区 U-Boot）：

```text
ubi_kernel  0x0a80000  length 0x1e00000 (30 MiB)
rootfs      0x2880000  length 0x5780000 (87.5 MiB)
```

---

## 1. 现有方案限制与放弃 DSA 的原因

与 PZ-L8 上的 QCA8337 一致，闭源 NSS 不认交换机私有标签（`tag_yt921x`），因此采用 **方案 B 无标签双通道直通**，用自研 `yt9215-ra80v2.c` 替代 DSA。`hzyitc/openwrt-redmi-ax3000` 仅支持 QCA8337，不适用于 RA80v2。

---

## 2. YT9215 交换机与有线数据面点亮

### 2.1 启动、探测与预初始化故障

| 阶段/症状 | 根因 | 修复 |
|---|---|---|
| 首次刷机无法开机 | DTS 缺 `&sleep_clk`（32 kHz）与 `&xo_board_clk`（`div=4, mult=1`），24 MHz 主晶振为 0，导致 `gcc` / `a53pll` / `qpic_nand` 全 `-EPROBE_DEFER` | 补齐两个时钟节点；`dtc` 报错的 `&thermal_zones` / `&ess_switch` 改写为完整节点路径 |
| `yt9215_ra80v2_probe()` 从未执行 | `&mdio1` 与子节点 `switch@1d` **重复声明 `reset-gpios`（GPIO 39）**，`of_mdiobus_link_mdiodev()` 报 `-EBUSY (-16)` | 仅在 `&mdio1` 保留 `reset-gpios` |
| Failsafe 下有线不通 | `qca-ssdk` 的 `AutoLoad,30,qca-ssdk` 缺 `,1`，未进入 `/etc/modules-boot.d/`，preinit 只加载了 `31-qca-nss-dp` | 改为 `AutoLoad,30,qca-ssdk,1` |
| 唤醒内部 PHY 0..4 偶发失败 | 连续写 MBUS `0xf0000` 丢失命令 | 唤醒循环内增加 `usleep_range(2000, 3000)` |

### 2.2 二层泛洪过滤掩码极性错误

线上排查与 `yt9215_regs` debugfs 调试耗时最久的问题是有线口广播/泛洪全丢。解包原厂 `1.0.34` 的 `lib/modules/4.4.60/yt_switch.ko` 提取 `tbl_reg_list`（共 `0xed = 237` 张表）后确认：

```text
0x180508  l2_unknown_ucast_filter_mask
0x18050c  l2_unknown_mcast_filter_mask
0x180510  l2_mcast_filter_mask
0x180514  l2_bcast_filter_mask
```

**极性是 `bit=1` 丢弃/过滤，`bit=0` 放行。** 硬件复位默认值为 `0x00000400`（仅屏蔽未使用的 CPU Port 10）。此前代码与调试脚本反复写入 `0x7ff`，将所有端口的广播、组播和未知单播 100% 丢弃。

验证：仅执行 `echo "0x180508..0x180514 0x0" > /sys/kernel/debug/yt9215_regs`，有线立即恢复。

排查期间曾被证伪的四个方向：

| 误判假设 | 被证伪的依据 |
|---|---|
| MIB 基址为 `0x200000 + p*0x100` | 读出 `0xdeadbeef`；真实基址为 `(p + 0xc01) << 8 = 0xc0100 + p*0x100` |
| `0x180500/04` 导致断流 | 原厂驱动从未写过这两个寄存器；已删除写入 |
| `qca-nss-ecm` 导致断流 | 停止 ECM 后 `RxBroad=0, RxUniCast=0` 不变 |
| `0x80000` 复位后短暂通网是缺隔离/配额 | 实际是复位把 `0x180508..14` 恢复为 `0x400`，随后调试脚本又写回 `0x7ff` 亲手断网 |

### 2.3 `1e2273d` 引入的回归与 SGMII 模式位

- **Port 8 SGMII 模式位（`0x8008c`）**：写成 `0x7a` 时 Port 8 MIB 全为 `0`；恢复为 **`0xfa`**（`0x80 | 0x7a`）后立刻恢复，`YT9215 Port 8 +0x5c`（`TxMulticast=106`）与 `switch0 port 2 RxMulti=106` 1:1 对应。逆向另见 `revsgmii` 分支掩码 `0x380` 置 `0x0`。
- **VLAN1 拆分 PVID**：`1e2273d` 修改 `0x188008/0c` 与拆分 PVID 导致 `switch0 port 2 RxBroad` 从 `132` 跌至 `0`。修复为关闭入向 VLAN 过滤 `0x180280=0x0`、`VLAN1_HIGH (0x18800c)=0x0`（或参考驱动 `0xffffffff0043ff80`），端口隔离统一交给 `0x180294+p*4`（`bit=1` 隔离、`bit=0` 允许）。
- **内部端口 `PORT_CTRL`（`0x80100+p*4`）**：`p=0..4` 掩码应为 `0xff`、值 `0xfa`，不可照搬 Port 8 置位 `BIT(9)`。
- **保留硬件默认与 RMW**：按原厂 `fal_tiger_init` RMW 保留 `0x281000..0x281054`、`0x301000`、`0x302000`、`0x2801d0`（`0x14a`），保留 `0x210010=0x41`，全局端口使能 `0x8002c |= 0x11fff`。完整寄存器表已沉淀至 [YT9215_REGISTERS.md](YT9215_REGISTERS.md)。

### 2.4 `qca-ssdk` Port 2 `netdev change notify` 返回 `-21`

- 第一轮：`dp2` 使用 `fixed-link`（虚拟 `phy_addr=0`），DTS `port@1` 缺 `phy_address` 默认 `0xff`，反查误得 `port 0`，报 `netdev change notify with incorrect port 0`；补 `phy_address = <0>;`。
- 第二轮（反汇编 `qca-ssdk.ko` 定位）：仍报 `hsl_phy_phydev_get[785]:ERROR:phy_addr 0 phydev is NULL` 与 `failed to get port 2 status return value is -21`（`SW_NOT_INITIALIZED`）。原因是 `400-mp-fix-force-port-netdev-notify.patch` 对 `PHY_F_FORCE` 端口调用 `hsl_port_phy_status_get()`，而 Port 2 无外部 PHY 驱动（`phy_type == MAX_PHY_CHIP == 8`），`0x42580` 分支又跳回 `hsl_port_phydev_get_status()` 去找不存在的 `phy_addr=0`。
- 修复（`93a6115`）：在 `_adpt_mp_port_phy_status_get()` 检测到 `PHY_F_FORCE` 时直接返回 `PORT_LINK_UP`、强制速率/双工及 `tx/rx_flowctrl = A_TRUE` 并返回 `SW_OK`。

### 2.5 `2.5G HSGMII` 评估（未采用）

YT9215 Port 8 与 IPQ5018 UNIPHY0/GMAC2 (`dp2`) 原生支持 `PORT_WRAPPER_SGMII_PLUS`（2.5G），但当前双通道设计已使 WAN 与 LAN 各独享 1 Gbps（LAN↔LAN 走交换机内部线速），升级 2.5G 存在跨速漏斗丢包风险且改动面大，决定维持 1G SGMII。

---

## 3. NSS 12.5 固件 ABI 不匹配与统计异常

[WIFILI.md](WIFILI.md) 已明确提醒 `NSS_FIRMWARE_VERSION_12_5` 会在 `nss_wifili_peer_ctrl_stats` 中引入 4 个 `uint32_t`（共 **16 字节**数组步长）。RA80v2 在实机上完整触发了该问题，同时暴露了另外两个统计缺陷。

### 3.1 观测症状

1. Wi-Fi 6 客户端详情（`radio1` HE160）已在线 **`12h 38m`**，但显示 **`已下载 391 KiB · 已上传 0 B`**、**`发送 5862 · 重传 28.8% · 失败 98.9%`**；
2. 流量统计页与下行口（`phy0-ap0` / `phy1-ap0` / `br-lan`）吞吐仅个位数 kb/s，WAN 口 `eth0` 正常；
3. 系统日志每 2–3 分钟刷屏 `hostapd: phy1-ap0: AP-STA-POLL-OK`。

### 3.2 三个根因

| 症状 | 根因 | 验证/修复 |
|---|---|---|
| 客户端下载/上传归零、下行接口个位数 kb/s、`AP-STA-POLL-OK` 刷屏 | `feed/qca-nss-{drv,ecm,clients}/Makefile` 均传了 `-DNSS_FIRMWARE_VERSION_12_5`，**唯独 `openwrt/0001-xiaomi-ra80v2-nss.patch`（`mac80211/Makefile`）和 `feed/nss-wifili-probe/Makefile` 漏传** | 反汇编 `ath11k.ko` 见 `add x26, x26, #0xc4`（196 B），而 `NSS.FW.12.5-210` 按 `0xd4`（212 B）填充 `wpcs[]`。`wpcs[0]` 为 AP self-peer，真实客户端从 `wpcs[1]` 起全偏移 `16×i` 字节，`peer_id` 变垃圾值被 `continue` 跳过。补齐 `NSS_CFLAGS` 宏定义（`e1a2a12`） |
| `tx_failed` 虚高至 **`98.9%`** | `991` 补丁从 `j = 0` 累加 `p->tx.dropped.drop_stats[j]`；高通 `enum hal_wbm_tqm_rel_reason` 中 **`j = 0` 是 `FRAME_ACKED`（正常收到 ACK 的成功帧）** | 改为从 `j = 1` 起算（`e1a2a12`） |
| `br-lan` 看不到无线卸载流量 | NSS 绕过 Linux 软网桥，`ath11k_nss_peer_stats_rx()` 只累加了 `phy0-ap0`/`phy1-ap0` 的 `tstats` | 通过 `rcu_read_lock()` + `netdev_master_upper_dev_get_rcu()` 同步累加母网桥 `tstats`（有线卸载仍未计入 `br-lan`） |

中间曾误猜 `p->rx.rx_recvd` 内部偏移错 8 字节；核对 `0022` 补丁后确认新增字段位于 `rx_ctrl_stats` 末尾，真正破坏 `peer_id` 的是跨元素 16 字节步长。同时增加 `rx_recvd` 为 0 时回退至 `ucast+mcast+bcast` 计数（**待 12.5 真机验证**）。

### 3.3 其他 NSS 运行时调整

- **移除 `SOJOURN_STATS_DISABLE`（`type=33`）**：`NSS.FW.12.5-210` 必回 `reply type=33 response=4 error=100`（与 `WIFILI.md` 一致），从 `991` 移除该调用（`4f87024`）。
- **修复双核绑核越界**：`S94qca-nss-drv` 原先将 `ppdu-end-interrupts-mac1` 绑到 **CPU 2**，IPQ5018 仅双核 0/1，触发 `Value too large for data type`。修改 `feed/qca-nss-drv/files/qca-nss-drv.init` 的 `cpus_to_bitmask()` 按核心数取模绑到 CPU 1。
- **防火墙 `drop_invalid` 必须保持关闭**：NSS 卸载绕过 Linux `conntrack`，空闲恢复、FIN/RST 及慢路径回退包易被误判为 `INVALID` 丢弃。

---

## 4. `ath11k` 无线卸载：保活断连与底噪补丁

### 4.1 所有客户端约 305–315 秒掉线重连

实测 2.4 GHz 与 5 GHz 所有终端每 5 分钟被 `hostapd` 以 `disassociated due to inactivity` 踢下线并重连。双根因均在 `991-ath11k-nss-wifili-offload.patch`：

1. **未上报 `NL80211_STA_INFO_INACTIVE_TIME`**：NSS 绕过 `ieee80211_rx()`，内核 `sta->deflink.rx_stats.last_rx` 永久停留在握手时刻；
2. **吞掉 `hostapd` 保活探测帧**：满 `ap_max_inactivity=300s` 后 `hostapd` 发送带 `REQ_TX_STATUS` 的 `nullfunc`/`qos_nullfunc` 探测帧，`ath11k_nss_dp_tx()` 直接 `dev_kfree_skb_any(skb); return 0;`，未回传 `IEEE80211_TX_STAT_ACK`。

修复：`struct ath11k_nss_peer` 新增 `last_rx`，在 create/authorize、非零收发统计、rxrate 与探测帧处刷新并填入 `sinfo->inactive_time`；对已授权在线 peer 的 `nullfunc` 使用 `ieee80211_tx_status_irqsafe()` 回传 `IEEE80211_TX_STAT_ACK`。实测修复后 Wi-Fi 6 客户端稳定在线 **`12h 38m`**。

后续（2027-01-01）核对 Linux `6.18` `net/mac80211/sta_info.c` 进一步发现：`sta_set_sinfo()` 与 `sta_set_link_sinfo()` 在调用驱动 `sta_statistics` 之后会**无条件覆盖** `sinfo->inactive_time = jiffies - ieee80211_sta_last_active()`，导致 `991` 填进去的 NSS 活跃时间被冲掉、活跃终端每 5 分钟仍刷 `AP-STA-POLL-OK`。新增 `openwrt/tree/package/kernel/mac80211/patches/subsys/400-mac80211-preserve-driver-inactive-time.patch`，在驱动已置位 `NL80211_STA_INFO_INACTIVE_TIME` 时保留 `min(驱动上报值, mac80211 主机值)`。

### 4.2 `996` 底噪校准补丁连踩的五个坑

为修正 QCN6122（5 GHz）底噪虚低至 `-116 / -110 dBm`（Vantage `wifi.js` 过滤 `dbm > -105`），移植 `WMI_PDEV_GET_NFCAL_POWER`（`996-ath11k-calibrated-noise-floor-from-nfcal-power.patch`）时连踩 5 坑：

| # | 踩坑 / 症状 | 根因与修复 |
|---|---|---|
| 1 | `mac.c` 编译报 `'sband'/'idx'/'survey' undeclared` | OpenWrt 默认 `patch -F 2` 将 hunk 误打进 `ath11k_mac_set_bitrate_mask_iter()`；改由 `run_static_check.py` 强制 `--fuzz=0` + Clang `aarch64` 语法检查 |
| 2 | `ar->nfcal_count` 恒为 `0` | 反汇编 `1019` `ath11k.ko` 确认外层 TLV 数组 Tag 是 **`0x12` (`ARRAY_STRUCT`)** 而非 `0x10`；内层 **`0x1ed`=频率**，**`0x1ec`=双天线底噪（步长 `2`）** |
| 3 | 修复 Tag 后 `nfcal` 仍从未触发（曾误疑 `ccache`） | 全模块反汇编证实 **`ar->chan_tx_pwr` 是从未赋值的死字段（读写 0 条，恒 0）**；3 处条件改为 `ar->rx_channel` |
| 4 | 双频瘫痪：`ce desc not available for wmi command 16411`（`-105`/`-110`），单线程 `hostapd` 卡死 95s 并拖垮 5G DFS | `wmi.h` 中 `WMI_TLV_CMD(grp_id)` 末尾带 `| 0x1`（`0x4001`），宏展开成 **`0x401b` (16411) / `0x4010` (16400)**，正确值应为字面量 **`0x401a` (16410) / `0x400f` (16399)** |
| 5 | 5 GHz 恢复 `-95 dBm`，2.4 GHz 反而变成 **`-105 dBm`** 占位值 | 两芯片行为相反：IPQ5018 2.4G 原生 `BSS_CHAN_INFO` 已有 +10 dB BDF 补偿（`-95`），而 `0x401a` 返回未补偿的 `-105`；加 `if (power <= -105 || power >= 0) continue;` 过滤 |

### 4.3 其他无线注意事项

- 早期 `radio0 channel='auto'` 触发的 ACS `get_survey` 会加剧 WMI `-110` 超时并连累共用 `hostapd` 的 5 GHz；
- 5 GHz HE160（chan 48 / seg0=50）需 60 s DFS-CAC（与 `WIFILI.md` 一致）；
- OpenWrt LuCI 默认无独立 **U-APSD** 开关（切勿为避坑关 WMM，否则退化 802.11a/g 54 Mbps）；已在 `scripts/setup.sh` 注入 `wireless.js` 复选框（后端 `hostapd.sh` 原生支持 `option uapsd`，`686eef9`）。

---

## 5. 内存预算与 ZRAM `zstd`

### 5.1 256 MB 内存去向与两处隐性放大

- 硬件 256 MB 进系统约 `173–176 MB`：主要预留为 `wcss@4b000000` 48 MB（`fw-memory-mode = <2>`）、`nss@40000000` 8 MB 及 tz/bootloader/smem；`coherent_pool` 由 `2M` 降至 `1M`（`MemTotal` 从 `175,856` 升至 `176,880 kB`）。
- **`0105` `kmalloc-4096` 翻倍放大**：64 位 Linux 6.12 下 `SKB_DATA_ALIGN(1792 + 64) + 320 = 2176 B > 2048 B`，所有 NSS 空缓冲池 skb 均落入 `kmalloc-4096`（约 `4.25 KB/buf` 不可换出 Slab）；`CONFIG_NSS_MEM_PROFILE_MEDIUM` 在 `START=10` 默认先按 `8704` 分配约 `36.1 MB`，且固件不归还。
- **`ath11k` 32 KB `page_frag_cache` 钉死（新增 `997`）**：`0105` 只修了 `qca-nss-drv`，`ath11k` 的 `dp_rx.c` / `ce.c` / `dbring.c` 仍调 `dev_alloc_skb()` 从共享 order-3 32 KB 页切分，单个驻留 buffer 钉死整页（最高 13× 放大）。在 `core.h` 末尾重定向为 `alloc_skb(len + NET_SKB_PAD, GFP_ATOMIC)` 后，内存占用实测压至约一半（`Slab` 上升 `3.36 MB` 是将原本隐形钉死的裸页转为 Slab 封顶管理）。同时移出在 NSS 下无效的 `luci-app-vantage-traffic`。

### 5.2 已回退的调优尝试

- **`NSS_MEM_PROFILE_MEDIUM` → `LOW` → 回退 `MEDIUM`**：`LOW` 会将连接表从 `2048` 砍到 `512`（仅省 ~0.38 MB）；保持 `MEDIUM`。`PBUF_HIGH_WATER` 最初锁在 `4096`，但在双频 `nss-wifili`（各常驻 `1023` RXDMA 槽）+ EDMA + `nss-pppoe-egress.qos`（`phy1-ap0` `limit=792p`）并发下实测打穿缓冲池（`wifili[0]_rx_desc_no_pb = 1.188 亿`、`n2h_payload_alloc_fails = 1.853 亿`、`n2h_rx_queue[0]_drops = 6,227`）。放开至 `8192` 后 5 分钟内所有分配失败与丢包全部归零（NSS 按需稳定在 `tot_payloads = 5,927`），为兼顾 256 MB 内存余量（稳保 `MemAvailable ≈ 22–23 MB`），最终定稿 **`PBUF_EMPTY_POOL=4096` / `PBUF_HIGH_WATER=6144`**。
- **缩减 `DP_REO_DST_RING_SIZE` / `MON_STATUS` → 回退**：32 个 REO 哈希桶全挤在 `ring[0]`，仅缩减非数据面环（`REO_STATUS` `2048→512`、`REFILL` `2048→1024`、`ERR_DST` `1024→512`）。
- **sysctl 回调**：`min_free_kbytes=16384` 与 `vfs_cache_pressure=200` 在 173 MB 总内存下过度激进，调整为 `min_free_kbytes=8192`、`vfs_cache_pressure=125`、`vm.panic_on_oom=0`、`vm.swappiness=100`（`bdee879`）。

### 5.3 启用 ZRAM `zstd` 的三个坑

1. 仅选 `kmod-lib-zstd` 或写顶层 `CONFIG_ZRAM_DEF_COMP_ZSTD=y`（**缺 `KERNEL_` 前缀**），均被 `make defconfig` 静默剔除，开机报 `compression algorithm 'zstd' is not supported`。
2. 改写 `target/linux/qualcommax/ipq50xx/config-default` 后，因 `setup.sh` 默认保留旧 `.config` 且增量编译未重编 `kmod-zram` 而未生效。
3. **`scripts/setup.sh` 的 `sed` 吞掉 `FILES:=`**：在 `other.mk` 的 `CONFIG_ZSMALLOC_STAT=n`（无续行符 `\`）后追加带尾部 `\` 的配置行，把下一行 **`FILES:= \`** 吞成同行，导致打出的 `kmod-zram` 不含 `zram.ko`/`zsmalloc.ko`、`/sys/class/zram-control` 消失、LuCI「ZRam 设置」标签页隐藏。

正解（`4f918f4`）：删除改 `other.mk` 的 `sed` 并还原文件，在顶层配置使用 OpenWrt `v25.12.5` 标准符号：

```text
CONFIG_KERNEL_ZRAM_BACKEND_LZO=y
CONFIG_KERNEL_ZRAM_BACKEND_LZ4=y
CONFIG_KERNEL_ZRAM_BACKEND_ZSTD=y
CONFIG_KERNEL_ZRAM_DEF_COMP_ZSTD=y
CONFIG_PACKAGE_kmod-lib-lzo=y
CONFIG_PACKAGE_kmod-lib-lz4=y
CONFIG_PACKAGE_kmod-lib-zstd=y
```

真机实测通过：`/dev/zram0` 86 MB，算法 `lzo-rle lzo lz4 [zstd]`。

---

## 6. 硬件 QoS：PPPoE + IGS 失效与出口整形方案

[WIFILI.md](WIFILI.md) 在 DHCP WAN 上测得 `igs_upload` 无收益但工作正常。在 RA80v2 的 **PPPoE WAN** 上，启用 `nss-edma.qos` 触发了闭源固件缺陷。

### 6.1 下行跌至 91.9 Mbps 与看门狗重启

- 开启 `nss-edma.qos`（`eth0`, `480000/48000`）后，下载从 `460–570 Mbps` 暴跌至 **`91.9 Mbps`**，单核 **`sirq 50%–52%`**，`pppoe_short_packet_length` 增至 **`342,461`**；关闭下行（`download='0'`）立刻恢复 **`413 Mbps`**。
- 排除了百兆协商、`nsstbl`/`nssfq_codel` 丢包（`dropped 0`）与 GRO（`ethtool -K eth0 gro off rx-gro-list off` 后仍 `95.8 Mbps`，`pppoe_short_packet_length` 单次 `+55,843`）。
- 核对 `qca-nss-clients`/`qca-nss-drv` 源码确认：`nss_mirred_init()` 仅发最简 `NSS_IF_SET_IGS_NODE` / `NSS_IF_SET_NEXTHOP` 消息，无封装偏移参数——属于闭源 `NSS.FW.12.5-210` 中 **`eth0 → IGS → pppoe`** 链路 Bug。
- **危险尝试**：将 `act_nssmirred` 挂到 `pppoe-wan` 入站（`NSS_DYNAMIC_INTERFACE_TYPE_PPPOE`）后，**SSH 卡死并触发硬件看门狗重启**。

### 6.2 `nss-pppoe-egress.qos`（绕过 WAN IGS）

新增 `feed/sqm-scripts-nss/files/nss-pppoe-egress.qos`（`PKG_RELEASE=6`，`6d95c56`）：上行挂物理 WAN `eth0` 出口，下行自动遍历 `br-lan` 成员口（`eth1` / `phy0-ap0` / `phy1-ap0`）各自挂出口 NSS 硬件整形，完全绕开 IGS/`ifb`。同时修复原脚本 `network.eth0.proto` 误判 `static(22B)`（回退查 `network.wan.proto` 得 `pppoe(32B)`）与 UCI section 匹配问题。

全 5 GHz（`phy1-ap0`）调优实测：

| 轮次 | 参数 (`MAXQLIMIT_MS` / `MINLIMIT` / `MIN_BURST_US`) | 关键结果 |
|---|---|---|
| 关 QoS 基线 | — | 南大 `575/29.9`；`bufferspeed.com` 评级 **`F`**（下载 `+79ms`, 上传 `+444ms`） |
| 默认 | `15 ms` / `64 p` / `1000 us` | `359 / 34 Mbps`（`eth0` `99.97%`、`phy1-ap0` `99.6%` 硬尾丢） |
| 轮 1 | `30 ms` / `256 p` / `4000 us` | `393 / 41.3 Mbps`；`bufferspeed.com` 评级 **`B`**（下载 `+25ms`, 上传 `+5ms`，丢包 `0.0%`） |
| 轮 2（定稿） | `20 ms` / `256 p` / `2000 us` | 国内 `ping 223.5.5.5` 空闲 `6–7ms`、满载 `8–14ms`（最大尖刺 `64ms → 25ms`）；**`pppoe_short_packet_length = 0`**（697 万包零异常） |

*注*：`bufferspeed.com` 海外节点曾因跨国出口拥塞给出误导性 `C`；NSS 内部实际缓冲可达配置 `limit` 的约 2 倍；LuCI「队列规则」只扫描 `sch_*.ko`，必须选 `fq_codel`（误选 `cake` 会报缺 `limit`）；测速须经 LAN/Wi-Fi 终端发起。

---

## 7. 现网排障与反 PCDN 记录

- **`pppoe-wan` 16–19 s 频繁断流**：曾误判运营商限速/缺 `noreceive`，实际根因是 `modem` 静态接口误绑到了 **`eth1`（`br-lan` 子口）**，破坏桥接与 NSS 加速。改回 `eth0`、留空网关并划入 `wan` 区域做 NAT 后稳定。
- **SmartDNS 与 IPv6 DNS 旁路**：`/etc/init.d/smartdns` 下载到 `conf.d/` 的规则不会自动加载，须写入 `conf_files` 且设 `enable_auto_update='1'`（否则重启清 crontab）；公网 IPv6 `/60` 下须另加 `forward_lan` `REJECT` 外网 `TCP/UDP 53`。
- **局域网终端 7.27 GB 上行偷跑与关 FullCone 验证**：通道为 IPv6 `UDP 1888` + 全局 FullCone 暴露的 IPv4 `UDP 28701`；清 ECM（`1023 → 15`）+ 关 FullCone + 63 条 SmartDNS 规则后，21 分钟内上传降 **99.8%**，且街霸 6 纯 IPv4 仍 P2P 直连成功（中途曾误将 NetBird IPv6 探测当成游戏对手）。
- **2026-12-31 `nf_conntrack` 32768 爆表 + `qcom_snand` 读页重试**：`20:28–20:33` 期间 `nf_conntrack` 满表持续 4.5 分钟（5 秒丢包 1500–3300 次，`dnsmasq`/`smartdns` 均报 `Operation not permitted`），期间 `20:31:28` 因内存/DMA 瞬时承压触发一次 `qcom_snand: failure in prep desc` / `ubi_io_read error -22`（UBI 重试恢复）。现网排查见单台手机通过 `UDP sport=9999` 挂 323 条随机目标端口 P2P 流；将 `30-ra80v2-min-free.conf` 中 `nf_conntrack_udp_timeout` 由 `60→20`、`udp_timeout_stream` 由 `180→60` 后，连接数由 `2592` 回落至 `~929`。
- **2026-12-31 5 GHz 9 台终端集体 `excessive missing ACKs`**：`23:31:46–23:32:14` 28 秒内 `phy1-ap0` 9 台终端集体掉线（2.4G 正常）。叠加根因为：① `PBUF_HIGH_WATER=4096` 在双频 + SQM 下被打穿（`rx_desc_no_pb = 1.188 亿`、`n2h_payload_alloc_fails = 1.853 亿`）；② QCN6122 `fw_stats/pdev_stats` 累计 `PDEV resets = 31`、`PDEV continuous xretry = 738`、`MPDUs SW flushed = 566,669`；③ 信道 157（80 MHz）存在强同频源（含本机 Wi-Fi Direct `-44 dBm` 及相邻 `-60/-64 dBm` AP）且 5G 关闭了 `uapsd='0'`，放大休眠终端重传并触发固件 `WMI_PEER_STA_KICKOUT_EVENTID`。提高 `PBUF_HIGH_WATER` 至 `6144` 止住 NSS pbuf 饥饿；空口侧建议切离拥挤信道或关闭同频 Wi-Fi Direct，并视终端表现恢复 `uapsd=1` 或调整 `disassoc_low_ack`。

---

## 8. 易踩坑点备忘

- **保留配置 `sysupgrade`**：`zram` (`S15`) 早于 `uci-defaults` 启动；旧 `/etc/sysctl.conf` 优先级高于 `/etc/sysctl.d/`（须覆盖回 `/rom/etc/sysctl.conf`）。
- **`/usr/lib/sqm/*.qos` 不在 `/etc/config/`**：刷机会覆盖，调优参数必须回写仓库。
- **禁止无故动 `WMM` 或装 `irqbalance`**：关 WMM 退化 54 Mbps；`irqbalance` 会打乱 `qca-nss-drv.init` 绑核。
- **日志误报**：`ssdk_dev_event` 中 7 条 `:INFO:` 系高通把 `SSDK_INFO` 映射为 `KERN_WARNING`。
