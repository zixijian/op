# GDQ OpenWrt x86_64 云编译适配说明

本文记录对 `192.168.5.1` 上现有 GDQ 固件的分析、当前仓库的云编译适配方案、完整编译配置以及覆盖升级（sysupgrade）方法。文中不包含路由器宽带账号、密码或 SSH 私钥；原机中的第三方编译者署名与定制信息已剔除，自编固件只保留 GDQ 版本标识和系统固有信息。

## 0. 结论摘要

| 项目 | 结果 |
| --- | --- |
| 目标平台 | `x86/64`，`x86_64` Generic（`CONFIG_TARGET_x86_64_DEVICE_generic=y`） |
| 编译源码 | `coolsnowwolf/lede` master；本文核对时上游提交为 `bd19c6c57a42e104f1880ef613287c345b688db7`（2026-12-24） |
| 内核 | 跟随上游默认：**Linux 6.18.71**；上游同时提供 testing 7.3.11，本项目未启用 testing |
| 固件格式 | 仅构建 GPT/EFI 布局的 `combined-efi.img.gz`（BIOS/UEFI 均可引导） |
| 分区 | p1 16 MiB（FAT，内核/GRUB），p2 1024 MiB（squashfs rootfs），p3 保留原 930.5 GiB ext4 overlay |
| 覆盖升级 | 使用 `combined-efi.img.gz` 时 p1/p2 起始与大小和原 GDQ 一致，sysupgrade 逐分区写入 p1/p2，**保留 p3 的 /overlay 与 /etc/config** |
| 包管理器 | 跟随 LEDE 默认：**APK**（`CONFIG_USE_APK=y`，`apk-openssl`）；不再保留 opkg 覆盖 |
| 软件源 | 默认清华大学 TUNA 镜像：`https://mirrors.tuna.tsinghua.edu.cn/openwrt/releases/%V`（当前版本号 25.12.7） |
| 默认 shell | root 登录 shell 为 `/bin/bash`（`CONFIG_PACKAGE_bash=y`，基础 rootfs 与升级后均生效） |
| 默认密码 | 全新刷入首次启动：root 密码为 `root`；覆盖升级保留 `/etc/shadow`，不重置已有密码 |
| 版本标识 | 仅保留 `GDQ` / `GDQ Cloud Build` / `OpenWrt GDQ`，不包含任何第三方编译者署名 |
| 防火墙 | 跟随 LEDE 默认：**firewall4 + nftables**；代理透明代理改为 Nftables 模式 |
| IPv6 | `ipv6helper`、`luci-proto-ipv6`、`odhcp6c`、`odhcpd-ipv6only`、`6in4`、`ip6tables*` 及 sysctl 转发默认值 |
| Docker | 启用 `dockerd`、`docker`、`docker-compose`、`luci-app-dockerman`，数据目录 `/opt/docker/`，默认开机启用 |
| 散热控制 | 无风扇被动散热：默认关闭 turbo 并限制在 2.0 GHz，75°C 降到 1.6 GHz、85°C 降到 1.2 GHz，降至 60°C 以下恢复 2.0 GHz |
| 插件 | 路由器 68 个 `luci-app-*` 中 61 个同名保留，其余用等价/精简替代；2027-01-02 按用户要求恢复一批常用插件后，最终配置选中 81 个 LuCI 应用、5 个主题、371 个 `=y` 软件包 |
| 云编译 | `.github/workflows/X86_64-OpenWrt.yml`，增加 `make defconfig` 后的关键项强校验 |

---

## 1. 路由器现状分析

### 1.1 系统与硬件

- 管理地址 / LAN：`192.168.5.1`，通过 SSH 采集。
- 发行标识：
  - `DISTRIB_ID='OpenWrt'`
  - `DISTRIB_RELEASE='GDQ'`
  - `DISTRIB_TARGET='x86/64'`，`DISTRIB_ARCH='x86_64'`
  - `DISTRIB_REVISION='R24.2.2 GDQ V1 [2024]'`（原机附带的第三方编译者署名不属于 GDQ 固有信息，自编固件不再保留）
  - `BUILD_ID="r6486-bc21d2c7d"`
- 内核：`Linux 5.15.151 #0 SMP Mon Mar 11 10:08:15 2024 x86_64`。
- 硬件：Intel Celeron J4125，约 8 GiB 内存；系统盘为 1 TB `Kingchuxing`，`/dev/sda`。
- 采集时已连续运行约 33 天，根文件系统占用约 220 MiB。

### 1.2 分区、引导与 overlay

路由器采用 **GPT + Legacy BIOS** 引导：

```
/dev/sda1       512–33279          16 MiB    vfat     /boot（label kernel）
/dev/sda2      33280–2130431     1024 MiB    squashfs /rom
/dev/sda3    2131968–1953523711  930.5 GiB   ext4     /overlay
/dev/sda128       34–511            239 KiB   BIOS boot（GRUB core）
```

- `/proc/cmdline` 形如 `root=PARTUUID=...-02 rootwait console=ttyS0,115200n8 noinitrd swiotlb=65536`。
- GRUB 配置使用 `search -l kernel -s root`，且根分区参数为 `PARTUUID=<p2 GUID>`；这与上游 `grub-efi.cfg` 模板一致。
- `/overlay` 是独立的 `/dev/sda3`，约 915 GiB 可用、已用约 648 GiB；`/etc/config`、Docker 数据、插件数据都在这个分区。
- 这是“16 MiB kernel + 1024 MiB rootfs + 独立大 overlay”的 GDQ 定制布局，不是上游默认只有 p1/p2 的普通镜像布局。

### 1.3 网络与 IPv6 配置

- LAN：静态 `192.168.5.1/24`，接口 `eth0 eth2 eth3` 桥接，`ip6assign '60'`。
- WAN：`eth1`，PPPoE，并设置 `ipv6 'auto'`；另有 `wan6`（DHCPv6，`reqaddress force`、`reqprefix auto`）。
- 防火墙：原固件使用 **firewall（fw3，procd 旧版）**，存在 `fullcone`、IPv6 ICMP/DHCPv6 放行规则、ZeroTier 等自定义 include；未安装 firewall4。
- 内核模块/软件包层面具备 `ipv6helper`、`odhcp6c`、`odhcpd-ipv6only`、`ip6tables`、`kmod-nf-nat6` 等。
- `/etc/sysctl.d` 中已设置 `net.ipv6.conf.all.forwarding=1`、`net.ipv6.conf.default.forwarding=1`。
- 2026-12-31 复核时，`pppoe-wan` 已获得全局 IPv6 地址（`/64`），`br-lan` 获得全局 IPv6 前缀（`/60`），说明上游 PPPoE 线路当前正常下发 IPv6 前缀。升级后仍需确认为新固件重新拨号后 IPv6 地址、路由和 LAN RA/DHCPv6 正常。

### 1.4 Docker 状态

- 路由器上**没有安装 Docker**：`docker` / `dockerd` 命令不存在，`/usr/bin/dockerd` 不存在，也没有 `/etc/config/dockerd`。
- 但系统已挂载 `cgroup2`；旧配置里出现过 `luci-app-docker`/`luci-app-dockerman` 选项，却没有真正把 `dockerd` 编进固件，属于原配置失效项之一。
- 本次适配将 Docker 引擎、CLI、Compose、LuCI 管理页和所需内核模块全部显式选中，并默认启用服务。

### 1.5 已安装软件与插件盘点

- 已安装软件包：**822** 个（其中 `kmod-*` 254 个）。
- 已安装 LuCI 应用：**68** 个 `luci-app-*`。
- 已安装主题：8 个（argon-jerrykuku、atmaterial-ColorIcon、bootstrap、design、edge、ifit、kucat、neobird）。
- 代理/网络应用：passwall、ssr-plus、openclash、mosdns、smartdns、adguardhome、mwan3/mwan3helper、openvpn、ipsec-server、ocserv、softethervpn、wireguard、zerotier、frpc/frps、nps、tinyproxy 等。
- 下载/媒体/服务：alist、qbittorrent、transmission、aria2、rclone、samba4、ksmbd/cifsd、unblockmusic、vlmcsd、vsftpd、udpxy、upnp、uhttpd、ttyd、kodexplorer、verysync、uugamebooster 等。
- 路由器原始配置中的 `luci-app-autotimeset`、`luci-app-cifsd`、`luci-app-wireguard` 在当前上游/第三方源中已经改名或拆分。

### 1.6 原仓库配置存在的问题

原 `x86_64.config` 是旧版 GDQ 配置的变体，直接用于最新 LEDE 会遇到以下问题：

1. **引用了已经不存在的 LuCI 包/主题**
   - `luci-app-accesscontrol`、`luci-app-v2ray-server`、`luci-app-vssr`、`luci-app-webadmin`、`luci-app-wireguard`
   - `luci-theme-atmaterial`、`luci-theme-infinityfreedom`、`luci-theme-netgear`、`luci-theme-opentomcat`
   - `luci-app-docker`、`luci-i18n-docker-zh-cn`（已被新的 `luci-app-dockerman` 体系取代）
2. **代理插件的选项名过期**
   - passwall 旧选项 `Brook`、`ChinaDNS_NG`、`PDNSD`、`Trojan_GO`、`tuic_client` 等已移除；
   - passwall2 旧选项 `Brook`、`IPv6_Nat`、`Hysteria`、`NaiveProxy`、`tuic_client` 等已移除；
   - ssr-plus 当前由上游 `helloworld` 提供，需要按新源码的 `INCLUDE_*` 名称重写；
   - `luci-app-qbittorrent_static/dynamic` 在当前源中不是有效子选项。
3. **旧的 Shortcut-FE/TurboACC 路径失效**
   - `kmod-shortcut-fe`、`kmod-shortcut-fe-cm` 在当前源中不存在；
   - 当前 TurboACC 只提供 `INCLUDE_OFFLOADING`（`kmod-ipt-offload`）和 `INCLUDE_BBR_CCA`，与 6.18 内核匹配。
4. **Docker 实际上没有编进去**
   - 只选了旧 LuCI 包，没有显式 `dockerd`/`docker`/`docker-compose`。
5. **包管理器已切换为 LEDE 默认 APK**
   - 原 GDQ 使用 opkg；本仓库不再覆盖 `CONFIG_USE_APK`，跟随最新 LEDE 默认使用 APK + `apk-openssl`。
6. **防火墙跟随 LEDE 默认 firewall4**
   - 原 GDQ 使用 fw3/iptables；本仓库不再强制 firewall（fw3），由 LEDE 默认选择 firewall4 + nftables；passwall/passwall2/ssr-plus 对应改为 Nftables 透明代理。升级时原有 fw3 自定义规则和 Docker 兼容性需要额外检查。
7. **第三方源缺包**
   - 原 `diy-part1.sh` 只追加 kenzo/small；`luci-app-turboacc`、`luci-app-taskplan`、`luci-app-eqosplus`、`luci-app-ipsec-server` 等 GDQ 插件来自 `small-package`；
   - `luci-app-advancedplus`、`luci-app-parentcontrol` 不在上述聚合源中，需要单独拉取。
8. **配置里有冲突/重复项**
   - 同时存在 `luci-app-webadmin` 的 `=y` 与 `is not set`；
   - passwall 同时选 Iptables 与 Nftables，在当前 Kconfig 下不可能同时生效；
   - 多个 passwall 选项重复出现。

---

## 2. 仓库改动总览

| 文件 | 改动 |
| --- | --- |
| `x86_64.config` | 重写并清理为 GDQ 适配配置；APK、firewall4 等全局设置跟随 LEDE 默认，修正包名、代理选项、镜像类型、Docker、IPv6 和插件清单 |
| `diy-part1.sh` | 追加 `kenzo`、`small`、`smallpkg` 三个插件源；直接克隆 `sirpdboy/luci-app-advancedplus`、`sirpdboy/luci-app-parentcontrol` |
| `diy-part2.sh` | 默认 IP `192.168.5.1`、首次启动 root 密码设为 `root`、默认 root shell 改为 bash、默认主题、默认软件源改为清华 TUNA、打印上游内核版本 |
| `files/etc/banner` | 仅显示 OpenWrt GDQ / Cloud Build，不包含第三方署名 |
| `files/etc/uci-defaults/99-gdq-identity` | 将 `openwrt_release` / `os-release` 规范为 GDQ 版本标识，保留 target/arch 等固有字段 |
| `files/etc/sysctl.d/99-gdq-ipv6.conf` | 默认开启 IPv6 转发及 RA 接收，保证 LAN 客户端可用 IPv6 |
| `files/etc/uci-defaults/92-gdq-theme` | 首次启动/升级后仅当尚未设置主题或仍是 bootstrap 时切到 Argon，不覆盖用户主题 |
| `files/etc/uci-defaults/95-gdq-docker` | 首次启动/升级后启用 dockerd；补 `data_root`；在 firewall4 下补充 `docker -> wan` 转发 |
| `files/etc/uci-defaults/96-gdq-default-shell` | 首次启动/升级后将 root 登录 shell 设为 `/bin/bash`（若 bash 已安装） |
| `files/etc/config/gdq_thermal` | 无风扇温控参数：基线与高温/临界降频档位、温度阈值、采样间隔 |
| `files/usr/libexec/gdq-thermal` | 温控守护脚本：关闭 turbo、设置 CPU 上限并按温度自动降频/恢复 |
| `files/etc/init.d/gdq-thermal` | procd 服务入口，开机启动温控守护 |
| `files/etc/uci-defaults/97-gdq-thermal` | 首次启动/升级后启用温控服务，并把温控配置加入 sysupgrade 保留列表 |
| `.github/workflows/X86_64-OpenWrt.yml` | 校验 APK/firewall4/ccache/内核 debug 关闭/关键插件/Rust 选项；预装 Host LLVM 21；修复下载/ccache/工具链/Rust/Go 缓存键；清理磁盘与 `build_dir` 前保存 Rust 与 tools/toolchain 构建标记；`make -j$(nproc*2)` 并发构建并保留 verbose 重试；记录 LEDE/feed/独立插件仓库 commit 到 `/etc/gdq-feed-revisions` |

### 2.1 软件源顺序与去重策略

`feeds.conf.default` 中上游默认已包含 `packages`、`luci`、`routing`、`telephony`、`helloworld`、`video`。`diy-part1.sh` 在末尾追加：

```text
src-git kenzo    https://github.com/kenzok8/openwrt-packages
src-git small    https://github.com/kenzok8/small
src-git smallpkg https://github.com/kenzok8/small-package
```

OpenWrt 的 `scripts/feeds install -a` 按 feed 顺序安装，**先安装的源优先**，且核心源包不会被普通 feed 覆盖。因此：

- 官方 feed 提供 `base-files`、`firewall`、`dnsmasq`、`dockerd`、`luci` 基础应用等优先版本；
- `smallpkg` 只用于补充官方/kenzo/small 都没有的 GDQ 插件，不会把其自带的 `base-files`/`firewall`/`dnsmasq` 覆盖到核心包；
- `luci-app-advancedplus` 与 `luci-app-parentcontrol` 是单包仓库，直接浅克隆到 `package/`，由包扫描器识别。

`smallpkg` 中的 `luci-app-turboacc` 位于 `other/lean/luci-app-turboacc`，`luci-app-taskplan` 位于 `luci-app-autotimeset/luci-app-taskplan`；LEDE 的 feed 扫描深度为 5，可以索引到这些嵌套包。

### 2.2 为什么只构建 `combined-efi.img.gz`

当前配置：

```text
CONFIG_GRUB_EFI_IMAGES=y
# CONFIG_GRUB_IMAGES is not set
CONFIG_TARGET_KERNEL_PARTSIZE=16
CONFIG_TARGET_ROOTFS_PARTSIZE=1024
CONFIG_TARGET_ROOTFS_SQUASHFS=y
```

- 上游 `combined-efi.img.gz` 使用 GPT，带 BIOS boot 分区、p1=16 MiB、p2=1024 MiB；与本机 GDQ 的 p1/p2 的起点和大小一致。
- 本机 `sysupgrade` 的 `platform_check_image()` 比较的是“镜像中多出来的分区项”，不是“磁盘中多出来的分区项”：
  - 镜像分区表包含 p1/p2；
  - 路由器磁盘分区表包含 p1/p2/p3；
  - 因此检查通过，走“逐分区写入 p1/p2”的路径，**不会重写 GPT 表，也不会碰 p3**。
- 写入 p1/p2 后，x86 升级脚本会重装 GRUB，并利用原 GPT 表 p2 的 GUID 修正 grub.cfg 中的 `PARTUUID`，所以原有大 overlay 可以继续使用。
- 如果把 `CONFIG_GRUB_IMAGES=y`（MBR 镜像）也编出来，MBR 的 p1/p2 起点与 GPT 不同，旧固件的 sysupgrade 会判定分区布局变化并整盘写入，**p3 会被清掉**；因此本仓库只编 EFI/GPT 镜像，并在 workflow 中校验 `CONFIG_GRUB_IMAGES` 不能为 y。

> 注意：如果路由器上的 p1/p2 曾经被手工调整过（例如扩过 rootfs 分区），上述“逐分区写入”条件不成立，sysupgrade 会退化为整盘写入并清除 p3。升级前务必用 `partx -s /dev/sda` 确认 p1=16 MiB、p2=1024 MiB。

### 2.3 Docker 适配

选中（仅包选择；Docker 子选项和内核模块依赖跟随 dockerd 官方默认/自动依赖）：

```text
CONFIG_PACKAGE_dockerd=y
CONFIG_PACKAGE_docker=y
CONFIG_PACKAGE_docker-compose=y
CONFIG_PACKAGE_luci-app-dockerman=y
CONFIG_PACKAGE_kmod-br-netfilter=y
```

- `dockerd` 依赖官方 packages feed 的 `containerd`、`runc`、`tini`、`iptables`、`kmod-veth`、`kmod-nf-ipvs`、`fuse-overlayfs` 等，会随依赖自动选中；CGroup/可选特性/MACVLAN/ext4 存储等子选项使用 dockerd Config.in 的默认值（不再在 `x86_64.config` 中覆盖）。
- 显式保留 `kmod-br-netfilter`：LEDE 6.18 内核默认未构建 `CONFIG_BRIDGE_NETFILTER`，Docker 桥接网络过滤/端口发布需要该模块；缺少它会导致容器网络规则不生效或容器出网异常。
- 数据根目录默认 `/opt/docker/`，位于 `/overlay`（p3）上，避免占满 1 GiB 的 squashfs rootfs 分区。
- `95-gdq-docker` 会在首次启动或升级后执行 `/etc/init.d/dockerd enable`；若旧配置中没有 `data_root` 则补为 `/opt/docker/`；若存在名为 `wan` 的防火墙 zone 且没有 `docker -> wan` 转发，则追加 `config forwarding`，避免 firewall4 下容器无法出网。
- 防火墙跟随 LEDE 默认使用 firewall4；`dockerd` 依赖的官方 `iptables`（legacy）仍会随依赖安装，Docker 通过 iptables/legacy 兼容路径管理容器网络。由于 fw4 使用 nftables，Docker 的端口映射/网络规则与 fw4 规则可能分开管理，首次启用后需在 LuCI Docker 页面确认 `docker` zone，并实际测试容器互通与端口发布。

### 2.4 IPv6 适配

编译层面选中/由依赖拉入：

```text
CONFIG_PACKAGE_ipv6helper=y
CONFIG_PACKAGE_6in4=y
CONFIG_PACKAGE_ip6tables=y
CONFIG_PACKAGE_ip6tables-extra=y
CONFIG_PACKAGE_ip6tables-mod-nat=y
CONFIG_PACKAGE_kmod-ip6tables=y
CONFIG_PACKAGE_kmod-ipt-nat6=y
CONFIG_PACKAGE_odhcp6c=y
CONFIG_PACKAGE_odhcpd-ipv6only=y
CONFIG_PACKAGE_luci-proto-ipv6=y
CONFIG_PACKAGE_luci-proto-ppp=y
```

运行层面由 `files/etc/sysctl.d/99-gdq-ipv6.conf` 提供：

```text
net.ipv6.conf.all.forwarding=1
net.ipv6.conf.default.forwarding=1
net.ipv6.conf.all.accept_ra=2
net.ipv6.conf.default.accept_ra=2
```

说明：

- `ipv6helper` 本身会依赖 `luci-proto-ipv6`、`ip6tables`、`kmod-ipt-nat6`、`odhcpd-ipv6only`、`odhcp6c`、`6in4`，配置中再次显式列出是防止源变更时被静默丢弃。
- 原 GDQ 的 `/etc/config/network` 已经有 `lan.ip6assign=60`、`wan.ipv6=auto`、`wan6=dhcpv6`；升级保留配置后无需重填拨号信息。
- 2026-12-31 复核时原机 WAN/LAN 已有全球 IPv6 地址；升级后需确认新固件重新拨号后仍能取得前缀，并用 `ip -6 addr`、`ip -6 route`、`ifstatus wan6` 验证。

### 2.5 防火墙：跟随 LEDE 默认 firewall4

本配置不再写入 `CONFIG_PACKAGE_firewall=y` 或关闭 firewall4，完全由 LEDE 默认包集合决定（当前为 `firewall4` + `nftables-json` + 兼容的 `iptables`）：

```text
# make defconfig 后由 LEDE 默认生成（不在 x86_64.config 中硬编码）
CONFIG_PACKAGE_firewall4=y
# CONFIG_PACKAGE_firewall is not set
```

配套调整：

- `luci-app-passwall`、`luci-app-passwall2`、`luci-app-ssr-plus` 的透明代理从 Iptables 模式改为 **Nftables 模式**（`*_Nftables_Transparent_Proxy=y`）。
- `luci-app-openclash` 的 Makefile 会按 `PACKAGE_firewall4` 自动选择 `dnsmasq_full_nftset`、`kmod-nft-tproxy` 等 nftables 依赖，无需额外覆盖。
- `luci-app-timecontrol`、`luci-app-eqosplus` 本身就是 nftables 方案，与 firewall4 匹配。
- Docker 相关的 `iptables` 依赖仍会安装；Docker 使用 iptables 兼容层，fw4 使用 nftables，升级后需要实际验证 Docker 端口发布、容器出网和 `docker` firewall zone，不能假定与原 fw3 行为完全一致。
- 原机 `/etc/config/firewall` 中基于 fw3/iptables 的自定义 include、fullcone 选项、手工 iptables 规则不会自动转换；UCI 通用规则通常可读，但建议升级前导出一份 `/etc/config/firewall` 并逐项核对。

---

### 2.6 内核同步策略

- 编译时始终使用上游 `coolsnowwolf/lede` 的 `master`，不固定旧内核版本。
- 当前上游 `target/linux/x86/Makefile`：

  ```make
  KERNEL_PATCHVER:=6.18
  KERNEL_TESTING_PATCHVER:=7.3
  ```

  对应 `include/kernel-6.18` 为 6.18.71，`include/kernel-7.3` 为 7.3.11。
- 本配置没有设置 `CONFIG_TESTING_KERNEL`，即使用上游默认的**最新稳定内核 6.18.71**；这样与现有第三方插件（如 OAF、TurboACC、Docker 内核模块、无线/USB 驱动）的兼容性更好。
- 如果确实要追上游 testing 内核，在 `x86_64.config` 的 `# CONFIG_TESTING_KERNEL is not set` 处改为 `CONFIG_TESTING_KERNEL=y` 并重新验证所有插件；不建议在生产路由器上直接使用未经验证的 7.3。
- `diy-part2.sh` 在编译前打印当前上游内核版本；workflow 的校验步骤也会输出 default/testing 版本。

### 2.7 插件覆盖与替代关系

路由器 68 个 LuCI 应用中，除以下旧名称外，其余保留同名或等价能力；其中 qBittorrent、Samba4、OpenClash 已在 2.20 按要求恢复。最终配置共 81 个 LuCI 应用（含仓库原有额外插件和恢复项）：

| 原 GDQ 插件 | 适配后的包 | 说明 |
| --- | --- | --- |
| `luci-app-autotimeset` | `luci-app-taskplan` | 新上游目录已改名为 Task Plan，功能为计划任务/开机任务 |
| `luci-app-cifsd` | `luci-app-ksmbd` + `ksmbd-server` | CIFSd 已被内核 ksmbd 体系取代 |
| `luci-app-wireguard` | `luci-proto-wireguard` + `kmod-wireguard` + `wireguard-tools` | 新 LuCI 将 WireGuard 配置并入协议包 |
| `luci-app-accesscontrol` | 不保留 | 当前 LuCI 已移除；用 `luci-app-timecontrol` / `luci-app-parentcontrol` 覆盖上网时间控制需求 |
| `luci-app-vssr`、`luci-app-v2ray-server`、`luci-app-webadmin` | 不保留 | 当前源已移除；代理功能由 passwall/passwall2/ssr-plus 提供 |
| `luci-app-ipsec-vpnd` | `luci-app-ipsec-server` | 采用 GDQ 原机的 IPSec Server 方案，避免双份 IPSec 包冲突 |
| `luci-app-docker` + `luci-i18n-docker-zh-cn` | `luci-app-dockerman` | Docker 引擎与 LuCI 管理页分离，采用现代 dockerman |
| 旧主题 atmaterial / infinityfreedom / netgear / opentomcat | `luci-theme-atmaterial_new` / `edge` / `ifit` / `design` / `argon` | 保留当前源中仍维护的主题 |
| `luci-app-qbittorrent_static/dynamic` / `luci-app-qbittorrent` | `luci-app-qbittorrent` + `qbittorrent` + `luci-app-transmission` + `transmission` | 2.20 起恢复 qBittorrent（Qt6/rblibtorrent/boost）；Transmission 仍然保留 |
| `luci-app-samba4` | `luci-app-samba4` + `samba4-server` + `luci-app-ksmbd` + `ksmbd-server` | 2.20 起恢复 Samba4 及 VFS/VFSX/Quotas/Avahi/AD DC 等高级能力；原 ksmbd 也保留 |
| `luci-app-openclash` | `luci-app-openclash` + `luci-app-passwall` + `luci-app-ssr-plus` | 2.20 起恢复 OpenClash（ruby 编译链）；passwall/ssr-plus 仍然保留 |
| `luci-app-aliyundrive-webdav` | `luci-app-aliyundrive-webdav` + `luci-app-aliyundrive-fuse` | 2.17 起保留 Rust 实现的 webdav 页面，同时保留 Go 实现的 aliyundrive-fuse 作为轻量替代 |
| `kmod-shortcut-fe` / `kmod-shortcut-fe-cm` | 移除，改用 TurboACC Flow Offload + BBR | 6.18 内核与当前插件源已无 shortcut-fe 包 |
| `wget` | `wget-ssl` | 当前 packages feed 只提供 `wget-ssl` / `wget-nossl`；AdGuardHome 依赖 `wget-ssl` |

新增/补强的 GDQ 特色插件包括：

- 进阶设置：`luci-app-advancedplus`（单独克隆 sirpdboy 仓库）
- 家长控制：`luci-app-parentcontrol`（单独克隆）
- 上网时间控制：`luci-app-timecontrol`
- 计划任务：`luci-app-taskplan`
- 网络工具：`lucky`、`ddns-go`、`ddnsto`、`cdnspeedtest`、`aliddns`、`tencentddns`
- 云盘/下载：`alist`、`aliyundrive-fuse`、`aliyundrive-webdav`（2.17 起保留 Rust 实现）
- 网络服务：`ocserv`、`openvpn-openssl`、`ksmbd-server`、`tinyproxy`、`adguardhome`
- 控制类：`luci-app-control-timewol`、`luci-app-control-webrestriction`、`luci-app-control-weburl`
- QoS：`luci-app-eqosplus`
- IPSec：`luci-app-ipsec-server`
- 认证：`luci-app-mentohust` + `mentohust`
- 2.20 恢复的常用插件：AirPlay2、Aria2、FileBrowser、HD Idle、KodExplorer、miniDLNA、n2n、Onliner、OpenClash、qBittorrent、RAM Free、Samba4、SoftEtherVPN、Verysync

代理插件子选项已按当前 feed 的 Makefile 重写：

- passwall：启用 Nftables 透明代理，保留 Geoview、Hysteria、NaiveProxy、Shadowsocks Rust 客户端/服务端、ShadowsocksR Libev 客户端/服务端、Shadow TLS、Simple Obfs、Sing-box、V2ray Geodata、V2ray Plugin、Xray、Xray Plugin；继续显式关闭 HAProxy 与 SmartDNS。
- passwall2：已整体移除（不在原机），不再重复构建。
- ssr-plus：启用 Nftables 透明代理，保留 ChinaDNS-NG、MosDNS、Kcptun、NaiveProxy、Shadowsocks Rust 客户端/服务端、Shadow TLS、Simple Obfs、V2ray Plugin、ShadowsocksR Libev 客户端/服务端、Xray；继续显式关闭 Mihomo，并关闭当前 helloworld `dev` 分支默认开启但 GDQ 不需要的 Http_Proxy、GeoData。该分支已移除旧版 `DNS2SOCKS`、`DNS2SOCKS-Rust`、`DNS2TCP`、`DNSProxy`、`Hysteria`、`IPT2Socks`、`Redsocks2`、`Trojan`、`TUIC`、`V2ray` 等选项，配置已按 `dev` 分支对齐。

### 2.8 GDQ 版本标识、默认 shell 与 root 密码

**版本标识**

- 编译配置：`CONFIG_KERNEL_BUILD_USER="GDQ"`、`CONFIG_GRUB_TITLE="OpenWrt GDQ Cloud Build"`。
- 启动 banner：`files/etc/banner` 仅保留 OpenWrt 图形和 `OpenWrt GDQ | Cloud Build`。
- 系统标识：`files/etc/uci-defaults/99-gdq-identity` 在首次启动或升级后设置：

  ```text
  DISTRIB_RELEASE='GDQ'
  DISTRIB_REVISION='GDQ Cloud Build'
  DISTRIB_DESCRIPTION='OpenWrt GDQ'
  ```

  `DISTRIB_TARGET`、`DISTRIB_ARCH`、`DISTRIB_TAINTS` 等系统固有字段保持上游生成值，不写入任何第三方编译者、频道或个性化签名。
- `os-release` 同步设置 `NAME/PRETTY_NAME="OpenWrt GDQ"`、`VERSION="GDQ"`、`VERSION_ID="gdq"`、`OPENWRT_RELEASE="OpenWrt GDQ"`。

**默认 shell 为 bash**

- 配置显式选中 `CONFIG_PACKAGE_bash=y`（同时满足 timecontrol 等插件的依赖）。
- `diy-part2.sh` 将 `package/base-files/files/etc/passwd` 中 root 的登录 shell 由 `/bin/ash` 改为 `/bin/bash`，新刷固件首次启动即为 bash。
- `files/etc/uci-defaults/96-gdq-default-shell` 在首次启动/升级后检查并修正 `/etc/passwd`，因此从原 GDQ 覆盖升级后 root 也会切换到 `/bin/bash`。
- 验证：`getent passwd root` 或 `grep '^root:' /etc/passwd` 的最后一个字段应为 `/bin/bash`。

**root 密码逻辑**

- **全新刷入 / 清除配置后首次启动**：`diy-part2.sh` 把 `package/base-files/files/etc/shadow` 的 root 行写入固定哈希，默认密码为 `root`；首次登录后应立即改密。
- **覆盖升级**：OpenWrt 的 `lib/upgrade/keep.d/base-files-essential` 包含 `/etc/shadow`，sysupgrade 会保留原密码哈希，不会用新固件的默认值覆盖现有密码；如果原机密码为空，升级后仍保持为空。
- `diy-part2.sh` 同时把 `99-default-settings` 中原先把空密码写成固定哈希的逻辑改为 no-op，避免升级时重置 root 密码。
- 验证：首次安装后可用 `root` / `root` 登录；升级后确认 `/etc/shadow` 的 root 行 hash 与升级前一致，再立即修改默认密码。

### 2.9 内核安全更新核对（6.18.71）

当前 LEDE 上游默认内核为 **6.18.71**（`include/kernel-6.18`，对应 kernel.org 2026-12-23 发布的 6.18.71 longterm）。截至 2026-12-26，近期公开披露的高风险内核漏洞均已包含在 6.18.71 中：

| 漏洞 | 类型/影响 | 首个修复版本 | 6.18.71 是否包含 |
| --- | --- | --- | --- |
| [CVE-2026-139281](https://gmcsirt.gm/critical-vulnerability-in-the-linux-kernel-netfilter-connection-tracking-subsystem-cve-2026-139281/) | nf_conntrack IPv6 分片偏移截断，远程绕过状态防火墙，CVSS 9.1 | 6.18.65 | 是 |
| [CVE-2026-145930](https://cirt.gy/article/al2026_116-linux-dirty-wrap-vulnerability-allows-local-users-to-gain-root-privileges-december-17th-2026/) | kTLS “Dirty Wrap” 页缓存改写，本地提权到 root | 6.18.68 | 是 |
| [CVE-2026-146140](https://vuldb.com/sv/vuln/459738) | Bluetooth RFCOMM 监听 socket 释放后重用/UAF | 6.18.68 | 是 |
| [CVE-2026-157697](https://vuldb.com/zh/vuln/464361) | overlayfs `xattr_permission` 权限提升 | 6.18.71 | 是 |
| [CVE-2026-98232](https://blog.ostorlab.co/usb2shell-linux-kernel-root-cve-2026-98232.html) | USB2Shell，恶意 USB 设备触发 root 命令 | 6.18.54 | 是 |
| [CVE-2026-53131](https://lore.kernel.org/linux-cve-announce/2026062539-CVE-2026-53131-0b14@gregkh/t.atom) | netfilter 在无以太网 MAC 头时使用 `eth_hdr()` | 6.18.36 | 是 |

说明：

- 6.18.71 是 kernel.org 当前 6.18.y longterm 最新版本（2026-12-23 发布）；之后若再披露新的 0day，需要等上游发布 6.18.72+ 并由 LEDE 同步，重新云编译即可跟上。
- 云编译始终拉取最新 LEDE master，因此后续上游内核更新会自动进入固件；升级前可在 workflow 日志中查看 `Upstream x86 kernel: default=...`。
- 这些是**上游内核源码修复**；本仓库额外使用的第三方内核模块（如 OAF、无线/网卡驱动）不在该列表内，需由对应 feed 维护。
- 参考：[kernel.org releases.json](https://www.kernel.org/releases.json)、[ChangeLog-6.18.71](https://cdn.kernel.org/pub/linux/kernel/v6.x/ChangeLog-6.18.71)。

### 2.10 无风扇被动散热控制

本机没有物理风扇（`sensors` 只有 `acpitz`/`coretemp`，没有 hwmon PWM/fan tach；`/sys/class/thermal/cooling_device0` 的 `Fan` 是 ACPI 占位，不对应可控风扇）。因此固件不能控制风扇转速，但可以通过 **CPU 限频/关闭 turbo + 温度阈值降频** 降低被动散热压力。该功能已加入固件：

- 默认基线：`max_freq=2000000` kHz（2.0 GHz，J4125 基础频率），并写 `/sys/devices/system/cpu/intel_pstate/no_turbo=1` 关闭睿频；相对 2.7 GHz turbo 可明显降低峰值功耗和发热。
- 温度阶梯（读取 `thermal_zone0`/`thermal_zone1` 等 `thermal_zone*/temp` 的最大值）：
  - `>= 75°C`：降到 `1600000` kHz（1.6 GHz）；
  - `>= 85°C`：降到 `1200000` kHz（1.2 GHz）；
  - `<= 60°C`：恢复到 `2000000` kHz（2.0 GHz）。
- 采样间隔默认 10 秒；停止服务时会尝试恢复 `cpuinfo_max_freq` 和原 turbo 状态。
- 配置文件：`/etc/config/gdq_thermal`（已加入 sysupgrade 保留列表），重启后生效；改参数后执行：

  ```sh
  /etc/init.d/gdq-thermal restart
  ```

- 查看状态与温度：

  ```sh
  /etc/init.d/gdq-thermal enabled && echo enabled
  logread -e gdq-thermal
  sensors
  for p in /sys/devices/system/cpu/cpufreq/policy*; do
    echo "$(basename "$p") max=$(cat "$p/scaling_max_freq") cur=$(cat "$p/scaling_cur_freq")"
  done
  ```

- 如需恢复完整性能（例如冬天或非密闭机箱）：

  ```sh
  uci set gdq_thermal.main.enabled='0'
  uci commit gdq_thermal
  /etc/init.d/gdq-thermal stop
  ```

  或只调高 `max_freq`/`high_temp`。注意 `luci-app-cpufreq` 的 `cpufreq` 包在 LEDE 中限制 `arm||aarch64`，x86 不可用，因此采用本机自带脚本而不是该 LuCI 页面。

> 说明：温控只能降低 CPU 功耗，不能替代被动散热条件。夏天仍建议检查机箱通风、散热片/导热硅脂接触和放置环境；本脚本是面向无风扇 GDQ 的额外功能，不属于 LEDE 默认配置。

### 2.11 默认软件源：清华大学 TUNA 镜像

本仓库将嵌入式 APK 软件源默认指向清华大学 TUNA 镜像：

```text
CONFIG_VERSION_REPO="https://mirrors.tuna.tsinghua.edu.cn/openwrt/releases/%V"
```

- `%V` 由 LEDE 构建时替换为 `VERSION_NUMBER`（当前为 `25.12.7`）；最终 APK 源文件 `/etc/apk/repositories.d/distfeeds.list` 中的地址形如：

  ```text
  https://mirrors.tuna.tsinghua.edu.cn/openwrt/releases/25.12.7/packages/x86_64/base/packages.adb
  https://mirrors.tuna.tsinghua.edu.cn/openwrt/releases/25.12.7/packages/x86_64/luci/packages.adb
  https://mirrors.tuna.tsinghua.edu.cn/openwrt/releases/25.12.7/packages/x86_64/packages/packages.adb
  https://mirrors.tuna.tsinghua.edu.cn/openwrt/releases/25.12.7/packages/x86_64/routing/packages.adb
  https://mirrors.tuna.tsinghua.edu.cn/openwrt/releases/25.12.7/packages/x86_64/telephony/packages.adb
  ```

  已核对上述路径在 TUNA 均可访问（HTTP 200）。
- `diy-part2.sh` 还会把 `package/base-files/image-config.in` 的默认值和 `include/version.mk` 的兼容 fallback 一并改为 TUNA，避免配置项缺失时退回 PKU/腾讯源。
- Workflow 的校验步骤会检查 `.config` 中 `CONFIG_VERSION_REPO` 必须包含 `mirrors.tuna.tsinghua.edu.cn`。
- TUNA 是官方 OpenWrt 25.12.7 的软件源，而本固件是 LEDE 自定义构建；升级/安装用户态软件包通常可用，但不要用它升级内核模块，也不要期待它包含本仓库自行编译的第三方插件。若只需稳定运行已内置插件，可不执行 `apk upgrade`。
- 若 TUNA 同步延迟或版本号变化导致 404，可在构建时把 `%V` 换成具体存在的版本号，或在路由器上修改 `/etc/apk/repositories.d/distfeeds.list`。

### 2.12 最终优化点与确认结果

最终审计确认以下三个可优化点并已落实：

1. **Docker 与 firewall4 的桥接/转发兼容**
   - 问题：LEDE 6.18 默认未启用 `CONFIG_BRIDGE_NETFILTER`，官方 dockerd 包也不会自动拉入 `kmod-br-netfilter`；firewall4 下若没有 `docker` zone 到 `wan` 的转发，容器可能无法正常出网或端口发布规则不完整。
   - 方案：配置显式选中 `CONFIG_PACKAGE_kmod-br-netfilter=y`；`95-gdq-docker` 在首次启动/升级时自动补齐 `docker -> wan` forwarding（幂等，不重复添加）；workflow 校验该模块存在。Docker 数据目录仍在 overlay 的 `/opt/docker/`。

2. **APK + firewall4 升级后的旧配置残留清理**
   - 问题：原机是 opkg + fw3；切到 APK + firewall4 后，`default-settings` 仍会执行针对 `/etc/opkg/*` 和 `/etc/firewall.user` 的旧 sed，首次启动产生无害报错并残留旧源逻辑；旧 `/etc/opkg`、旧 ipk 文件也不会被 APK 识别。
   - 方案：`diy-part2.sh` 从 `99-default-settings` 中移除这些 opkg/fw3 专用命令；`99-gdq-identity` 仍最后执行并只写 GDQ 标识；旧 `/etc/opkg` 仅作迁移残留，建议升级后用 `apk` 并手工清理旧 opkg 配置和旧手动安装的 ipk 文件。

3. **第三方源不可复现/无法追溯**
   - 问题：`kenzo`、`small`、`smallpkg` 和两个 sirpdboy 单包仓库都跟随上游 HEAD，未来构建可能与本次验证版本不同。
   - 方案：workflow 在 `feeds update/install` 后将 LEDE 提交、所有 feed 仓库提交和两个单包仓库提交写入固件 `/etc/gdq-feed-revisions`，并随构建产物保存；发布前可据此把关键 feed 用 `^commit` 固定到验证过的版本，实现完全可复现构建。

### 2.13 2027-01-02 构建失败复盘与修复

对下载的 Action 日志（`/sdcard/logs_143765494704.zip`，run 提交 `150d5d1`，2027-01-01）逐步骤分析结果：

- **失败点**：`package/feeds/packages/nginx`（ssl 变体）在生成 APK 包时失败：

  ```text
  ERROR: info field 'depends' has invalid value: dependency format is invalid
  ```

  根因是当前 `packages` feed 的 `net/nginx/Makefile` 使用 `EXTRA_DEPENDS:=nginx-ssl-util (>=1.5-1) (<2)`，APK 打包器将其拼成非法依赖 `nginx-ssl-util>=1.5-1<2`。已修复：
  - `diy-part2.sh` 在编译前将 `feeds/packages/net/nginx/Makefile` 中的 ` (>=1.5-1) (<2)` 改为 ` (>=1.5-1)`（仅影响使用 nginx 的自定义配置）；
  - 默认 GDQ 配置同时移除了原机没有的 `luci-app-kodexplorer` 和 `nginx-ssl`，避免无意义地构建 nginx/php8 链。

- **超时原因**：本次运行从 14:04 到 19:30 共约 5 小时 26 分，仍停在编译阶段且后续还有大量重型包（qbittorrent、rclone、transmission、strongswan、openvpn、ocserv 等）；同时下载阶段耗时约 48 分钟，`make defconfig` 后 `CONFIG_CCACHE` 因缺少 `CONFIG_DEVEL` 被丢弃，缓存路径 `openwrt/.ccache` 从未生成，导致缓存保存失败，无法在重试时加速。
  - 已启用 `CONFIG_DEVEL=y` + `CONFIG_CCACHE=y`，并在 workflow 中再次强制检查 `CONFIG_CCACHE=y`（若被丢弃立即失败，避免浪费数小时）；
  - 恢复/保存 `openwrt/.ccache`（失败也会尝试保存，下一次重试可命中）；
  - 新增 `openwrt/dl` 下载缓存，降低重复下载约 48 分钟的开销；下载命令改为 `make -j24 download`，失败回退单线程；
  - 编译改为上游同款 `make -j24 -l"$(($(nproc) + 2))"`，失败回退 `make -j1 V=s`；
  - 编译步骤超时设为 295 分钟（总 job 超时 360 分钟），即使首次编译触顶也能在结束前执行缓存保存，下一次运行复用 ccache。

- **精简无用重型包**（原机并无这些包）：移除 `luci-app-airplay2`（连带 ffmpeg/bluez/shairport 等）、`luci-app-aria2`（连带 aria2）、`python3`、`luci-app-unblockmusic` 的 NodeJS 变体、`luci-app-kodexplorer`/`nginx-ssl`、`luci-app-softethervpn`、`luci-app-filebrowser`/`filebrowser`、`luci-app-verysync`、`luci-app-n2n`、`luci-app-store`、`luci-app-adbyby-plus`、`luci-app-ikoolproxy`、`luci-app-smartdns`（及 passwall 的 SmartDNS 选项）等非 GDQ 原机插件；保留原机已有的 airconnect、qbittorrent、transmission、rclone、strongswan、openvpn、ocserv、passwall 等。配置由 490 行/401 包变为 474 行/383 包，显著降低编译时间并减少 fw4/iptables 旧插件冲突。

- **上游重扫**：当前 `coolsnowwolf/lede` master 为 `2ef57e908042112dc4eeb59ff81712e7397dfd88`（2027-01-01），x86 默认内核仍为 6.18.71，版本号 25.12.7；本次上游变更仅涉及 CI workflow、`openssl` 升级 3.5.10 和 aliyun DDNS 脚本，不改变本配置结构。`diy-part2.sh` 的清华源补丁和验证步骤仍适用。

### 2.14 日志中的依赖缺失与 Kconfig 警告清理

`make defconfig` 阶段的警告逐项处理如下：

- **缺失依赖（全部来自未选中的 feed 包）**
  - `geodata` → 缺少 `xray-geodata`：删除未选中的 `package/feeds/smallpkg/geodata` 链接；
  - `luci-app-dogcom` → 缺少 `dogcom`：删除对应 feed 包链接；
  - `luci-app-webdav` → 缺少 `nginx-mod-dav-ext`：删除对应 feed 包链接；
  - `magpie` → 缺少 `libstdcpp6`/`libgcc1`（旧包名）：删除对应 feed 包链接；
  - `natflow` → 缺少 `urllogger`：删除对应 feed 包链接；
  - `luci-app-msd_lite` → 缺少 `luci-app-xupnpd`：该包原机没有，已从 `x86_64.config` 和 feed 链接中移除。
- **Kconfig 递归依赖**
  - `luci-app-ssr-plus` ↔ `clashoo`：`clashoo` 以虚拟包名 `mihomo` 与真实 `mihomo` 冲突导致；删除未选中的 `clashoo`/`luci-app-clashoo` 链接；
  - `luci-app-fchomo`、`luci-app-natmap`（natmap 自依赖）、`luci-app-ua2f`、`luci-app-torbp`、`minieap`：均为未选中包，删除 feed 链接；
  - `qbittorrent`：`packages/qBittorrent` 与 `smallpkg/qbittorrent` 重复提供同名包，生成两份 `config PACKAGE_qbittorrent` 并触发递归；删除 `package/feeds/smallpkg/qbittorrent`，保留官方 `packages/qBittorrent`；
  - `mentohust`：smallpkg 的 `MentoHUST-OpenWrt-ipk` 与核心 `package/lean/mentohust` 重名；删除 `package/feeds/smallpkg/MentoHUST-OpenWrt-ipk` 链接，保留核心包（配置中选择的 `mentohust` 与 `luci-app-mentohust` 不受影响）；
  - `luci-app-ipsec-server` ↔ `strongswan-minimal`/`strongswan-mod-kdf`：把条件依赖改为直接 `+strongswan-minimal`；
  - `iptables`/`ip6tables`/strongswan ↔ QCA NSS：仅 `package/qca/qca-nss-ecm`（高通平台专用）造成依赖环，删除该子目录即可断开；保留其余 `package/qca` 定义，避免 `mac80211` 和 `luci-app-eqos` 报缺少 `kmod-qca-nss-drv*` 的新警告；
  - `kmod-oaf` 自循环：`packages` 源的 `open-app-filter` 与 `smallpkg/oaf` 重复定义了 `kmod-oaf`，Kconfig 合并后出现“自己选中自己”。已删除重复的 `package/feeds/smallpkg/oaf`（及 `smallpkg/open-app-filter` 链接），保留官方 `packages/open-app-filter`；它与 `luci-app-oaf` 使用的 `/etc/config/appfilter` 布局一致。
- **`feeds install -a` 阶段的警告**：多数是逐个 feed 安装时其他 feed 尚未安装的瞬时扫描结果（例如 `libev`、`bc`、`pciutils`、`lm-sensors` 在 packages feed 安装前被引用），不是最终固件缺包；最终 `make defconfig`/编译阶段的真实缺包项已按上述方式清理。
- **编译阶段的 5 条空内核模块警告**：`kmod-crypto-kpp`、`kmod-lib-crc32c`、`kmod-nf-nat6`、`kmod-nft-nat6`、`kmod-thermal` 均为 LEDE 6.18 上游内核模块打包与内核 Kconfig 符号变化不同步导致的“空包”提示，不是本配置漏选依赖：
  - `kmod-crypto-kpp`：`target/linux/generic/config-6.18` 中 `CONFIG_CRYPTO_KPP=y`，KPP 已直接内建，不再生成 `kpp.ko`；
  - `kmod-lib-crc32c`：6.18 将 CRC32C 库并入内建路径，该包 `FILES` 本身也标注了 `libcrc32c.ko@lt6.18`，x86 配置中 `CONFIG_CRC32=y`、`CONFIG_CRYPTO_CRC32C=y`；
  - `kmod-nf-nat6` / `kmod-nft-nat6`：6.18 已将 IPv6 NAT 合并进 `nf_nat`/`nft_nat`，旧的 `CONFIG_NF_NAT_IPV6`、`CONFIG_NFT_MASQ_IPV6`/`CONFIG_NFT_REDIR_IPV6` 不再对应独立模块；实际提供 IPv6 NAT 的 `kmod-nft-nat` 仍会正常构建并安装 nft_nat/nft_masq/nft_redir；
  - `kmod-thermal`：x86 目标配置中 `CONFIG_THERMAL=y` 已内建，该包本身只有 KCONFIG 配置、没有 `.ko` 文件；`/sys/class/thermal` 与 cpufreq 温控仍然可用。
  - 因此未修改上游 `include/kernel.mk` 的打包逻辑，避免改变 x86 内核配置；这些警告不影响 IPv6/NAT、Docker、温控或加密功能，后续上游同步内核模块定义后会自动消失。
- **第三方 configure 编译警告**：如 `--disable-nls` 未识别、交叉工具未带 host triplet、`-Wdeprecated-declarations`、`-Wformat-nonliteral`、modpost 缺少 `MODULE_DESCRIPTION` 等，均来自上游第三方软件包自身的构建系统，不影响固件产物；日志中已无其他缺失依赖警告。

### 2.15 2027-01-02 第二次构建超时复盘与 Action 极速化

对 `/sdcard/logs_143919246967.zip`（提交 `1b890e7`，编译阶段 22:18→03:14 共 295 分钟触顶超时）逐项分析：

- **直接失败与超时原因**
  - 并行构建在 01:44 因 `package/feeds/packages/vim` 构建失败而退出，随后 workflow 的 `make -j1 V=s` 回退从头串行重建，白耗时约 87 分钟直到超时；
  - 并行构建错误地使用 `make -j24 -l6`：4 核 runner 上内核与重型主机包并存，`-l6` 负载限制与多级递归 make 造成长时间停顿；同时 x86 默认启用 `CONFIG_KERNEL_DEBUG_INFO=y`、`KERNEL_DEBUG_INFO_BTF=y`、`KERNEL_DEBUG_INFO_BTF_MODULES=y`、`KERNEL_KALLSYMS=y`、`KERNEL_FTRACE=y`、`KERNEL_KPROBES=y`，内核编译约 3 小时且生成巨量调试对象，最终把 146G 根分区写满到仅剩 316M；
  - 磁盘写满导致 `Save compiler cache` 打包 `.ccache` 时 `No space left on device`，缓存保存失败，下一轮仍无法命中 ccache；同时 `Load custom configuration` 使用 `mv` 移走 `x86_64.config`，使后续 `hashFiles('x86_64.config')` 为空，下载缓存保存键与恢复键不一致；
  - `Verify host m4` 和 `Verify host Bison data` 步骤重复触发了工具重建（约 20 分钟 + 2 分钟），且并非必要；
  - `make defconfig` 仍有一个 `luci-app-claude-code`/`taskd`/`coreutils` 递归依赖警告。

- **配置侧修复（最大化压缩编译量）**
  - 新增内核配置：`# CONFIG_KERNEL_DEBUG_INFO is not set`、`# CONFIG_KERNEL_DEBUG_INFO_BTF is not set`、`# CONFIG_KERNEL_KALLSYMS is not set`、`# CONFIG_KERNEL_FTRACE is not set`、`# CONFIG_KERNEL_KPROBES is not set`、`# CONFIG_KERNEL_BPF_EVENTS is not set`，大幅减少内核编译时间、磁盘占用和 ccache 体积；
  - 移除重型依赖链：`luci-app-aliyundrive-webdav`/`aliyundrive-webdav`（Rust 工具链，已在 2.17 恢复）、`luci-app-qbittorrent`（Qt6/rblibtorrent/boost）、`luci-app-samba4`/`autosamba`（samba4/python3/avahi/krb5）、`luci-app-openclash`（ruby）、`luci-app-passwall2` 及其全部选项、`luci-app-minidlna`/`minidlna`（ffmpeg 音频解码链）、`luci-app-passwall_INCLUDE_Haproxy`（haproxy）、passwall/ssr-plus 的全部 Rust 核心选项（Shadowsocks Rust、DNS2SOCKS-Rust、TUIC、Shadow TLS，其中 Shadowsocks Rust/Shadow TLS 已在 2.17 恢复；TUIC/DNS2SOCKS-Rust 因当前 helloworld `dev` 分支已移除对应选项而不再启用）、`vim-fuller`、`zsh`、`usbmuxd`、`libimobiledevice-utils`、`libusbmuxd-utils`；
  - 同时移除原机不存在的额外 LuCI 插件（`luci-app-commands`、`luci-app-eqos`、`luci-app-hd-idle`、`luci-app-onliner`、`luci-app-ramfree`、`luci-app-sqm`、`luci-app-wrtbwmon`），保留 `passwall`/`ssr-plus`、Docker、ksmbd、transmission、aliyundrive-fuse 等能力；
  - 配置由 **474 行 / 383 包 / 79 个 LuCI 应用** 缩减为 **444 行 / 345 包 / 66 个 LuCI 应用**（2.16 新增显式关闭项后为 458 行；2.17 恢复 Rust 相关项后为 464 行；2.18 按 helloworld `dev` 分支选项对齐后当前为 **457 行 / 345 个 `CONFIG_PACKAGE_*=y` / 67 个 LuCI 应用**），并清除了 Python3、Qt6、Ruby、Samba4、FFmpeg 音频、Vim 等重型编译链；Rust 编译链已在 2.17 恢复并改用 Host LLVM 加速。

- **Action 流程修复与加速**
  - `runs-on` 仍为 ubuntu-22.04，先删除 `/usr/local/lib/android`、`/usr/share/dotnet`、`/opt/ghc`、`/usr/local/.ghcup` 释放磁盘；
  - `Load custom configuration` 改为 `cp` 保留仓库内 `x86_64.config`，修复下载缓存 `hashFiles` 键；下载缓存、ccache、工具链缓存统一升级到 `actions/cache@v6`；
  - 新增工具链缓存（`staging_dir/host` + `staging_dir/toolchain-*`，按 LEDE 内核/GCC/binutils/musl 版本哈希），首次成功后后续运行可跳过工具与交叉编译器构建；
  - 移除 `Verify host m4` / `Verify host Bison data` 两个重复构建步骤；
  - 编译改为 `make -j$((nproc*2))`（不再使用 `-l6`）；失败回退改为 `make -j$((nproc*2)) V=s` 输出真实错误，不再串行重建；
  - ccache 设置 `CCACHE_MAXSIZE=3G`、`CCACHE_COMPRESS=true`、`CCACHE_COMPRESSLEVEL=6`，编译后先清理 `openwrt/build_dir` 和 `openwrt/tmp` 释放空间，再保存工具链和 ccache；同时输出 `ccache -s` 统计；
  - 配置校验新增“Kernel debug info/BTF 必须关闭”检查。

- **Kconfig 警告清理补充**
  - 删除未选中的 `claude-code`/`luci-app-claude-code`、`codex`/`luci-app-codex`，并批量移除 smallpkg 中所有依赖 `luci-lib-taskd` 的 Docker/AI 面板应用链接（它们混用 `+coreutils` 与 `coreutils` 子包，会反复触发上游 Kconfig select 循环）；
  - 使用本地快照复核 `make defconfig` 已无递归依赖报错，原日志中的 7 条缺失依赖也已消失。

### 2.16 2027-01-02 第三次构建失败复盘与收口

对 `/sdcard/logs_144035219039.zip`（提交 `6d4d6b6`）的分析结果：

- **好消息**：`Validate GDQ configuration` 阶段已无缺失依赖和 Kconfig 递归警告；磁盘充足（清理后剩余 94G）；工具链缓存（约 205MB）和 ccache（约 1GB 压缩）均成功保存，下一轮可命中恢复；下载缓存也已命中。
- **新的 4 小时 15 分耗时与失败原因**：
  - 工具链约 17 分钟、内核编译约 36 分钟，均在合理范围；
  - 真正拖慢的是 `feeds/packages/lang/rust` 主机工具链编译（约 2 小时 45 分）：虽然之前删除了 `CONFIG_PACKAGE_luci-app-passwall_INCLUDE_Shadowsocks_Rust_*` 等显式 `=y` 行，但 `luci-app-passwall`/`luci-app-ssr-plus` 在 x86_64 上对 `Shadowsocks_Rust_Client`、`Haproxy`、`SmartDNS`、`Mihomo` 等选项带有 `default y`，`make defconfig` 会自动重新选中它们；
  - 最终在 08:18 因 `open-app-filter` 内核模块失败：`app_filter.c:1568: error: implicit declaration of function 'del_timer_sync' [-Werror=implicit-function-declaration]`。Linux 6.15+ 已将 `del_timer_sync()` 重命名为 `timer_delete_sync()`，而 OpenAppFilter 2025-07-03 源码尚未适配 6.18 内核。

- **本次修复**
  - `x86_64.config` 显式写入 `# CONFIG_PACKAGE_luci-app-passwall_INCLUDE_Haproxy is not set`、`...INCLUDE_SmartDNS is not set`、`...INCLUDE_Shadowsocks_Rust_Client/Server is not set`、`...INCLUDE_Shadow_TLS is not set`，以及 ssr-plus 的 `INCLUDE_Mihomo`、`INCLUDE_DNS2SOCKS_RUST`、`INCLUDE_Tuic_Client`、`INCLUDE_Shadow_TLS`、`INCLUDE_Shadowsocks_Rust_Client/Server` 的 `is not set`，从根源上阻止 `make defconfig` 重新拉起 Rust、HAProxy、SmartDNS、Mihomo；
  - workflow 的配置校验新增代理重型选项回归检查：若 `shadowsocks-rust*`/`haproxy`/`smartdns`/`mihomo` 或上述 `INCLUDE_*` 再次被默认选中，构建立即失败并提示；
  - `diy-part2.sh` 在编译前向 `feeds/packages/net/open-app-filter/Makefile` 的 `Build/Compile` 注入补丁：将 `oaf/src/*.c` 中的 `del_timer_sync` 替换为 `timer_delete_sync`，并向 `oaf/src/Makefile` 追加 `-Wno-missing-prototypes -Wno-unused-variable -Wno-unused-function`，同时解决 6.18 编译错误和该模块大量编译警告；
  - 配置行数增至 458 行（新增默认项显式关闭），有效包仍为 345 个、66 个 LuCI 应用。

- **预期后续耗时**：下一次运行可直接恢复已保存的工具链/下载/ccache 缓存，跳过约 37 分钟的工具链构建和重复下载；无 Rust 主机工具链后，编译主体约内核 36 分钟 + 软件包约 10 分钟，总运行时间预计控制在约 50–60 分钟，远低于 295 分钟步骤超时。仍需注意上游若更新了内核/GCC/musl 版本，工具链缓存键会变化并触发一次约 37 分钟的重建。

### 2.17 2027-01-02 保留 Rust 工具链并复用 Host LLVM 与同类缓存

按“方案一”调整：保留 Rust 功能与 Rust 主机工具链，不再靠删除 Rust 包省时间；改为复用宿主 LLVM 并缓存主机工具链产物，同时把同类加速推广到工具链、主机包和 Go 软件包。

- **配置调整**
  - 恢复 `luci-app-aliyundrive-webdav`/`aliyundrive-webdav`、passwall 的 `Shadowsocks_Rust_Client/Server`、`Shadow_TLS`，以及 ssr-plus 的 `Shadowsocks_Rust_Client/Server`、`Shadow_TLS`（`TUIC_Client`、`DNS2SOCKS_RUST` 在后续 2.18 中因 helloworld `dev` 分支移除对应选项而删除）；
  - 显式启用 `CONFIG_RUST_USE_HOST_LLVM=y`、`CONFIG_RUST_DOWNLOAD_CI_LLVM=y`；
  - 继续用显式 `is not set` 关闭非 Rust 的 `Haproxy`、`SmartDNS`、`Mihomo`；
  - ssr-plus 的 Shadowsocks 客户端是 Kconfig `choice`（Libev 与 Rust 二选一），移除冲突的 `INCLUDE_Shadowsocks_Libev_Client=y` 并保留 Rust 客户端，消除 `changes choice state` 警告；Libev 客户端仍可在 passwall 中使用；
  - 当前配置为 457 行 / 345 个 `CONFIG_PACKAGE_*=y` / 67 个 LuCI 应用（2.18 对齐 `dev` 分支后的数字）。

- **Workflow 加速改动**
  - **预装 Host LLVM 21**：在 Free disk space 后通过 apt.llvm.org 安装 `llvm-21-dev`（依赖包含 `llvm-21-tools`/FileCheck、头文件及静态/共享库），步骤带 `continue-on-error`；Rust 1.100.1 的 `select-llvm.sh` 会执行版本、头文件、目标后端、组件和真实链接运行探测，成功日志为 `rust/select-llvm: using host shared LLVM ...` 或 `using host static LLVM ...`，不再从源码编译 LLVM。若探测失败，`CONFIG_RUST_DOWNLOAD_CI_LLVM=y` 会先尝试下载 Rust 预编译 CI LLVM，最后才回退源码编译。
  - **Rust 主机工具链缓存**：新增 `openwrt-rust-<os>-x86_64-<toolchain_hash>-<rust_hash>-llvm21`，缓存 `staging_dir/target-x86_64_musl/host`（Rust 实际安装前缀）、`staging_dir/hostpkg/stamp/.rust_installed`、`.rust-stamps`（Rust 构建标记）、`dl/rustc*` 与 `dl/cargo`；`Clean build directory` 删除 `build_dir` 前先保存 `.prepared*`/`.configured*`/`.built`，恢复后按时间顺序 touch 并更新 `.rust_installed`，使下一次 `make` 可直接跳过 Rust 主机编译与安装。Rust 缓存键包含整个 `feeds/packages/lang/rust` 内容、`CONFIG_RUST_*` 配置、工具链哈希与 LLVM 21 标识；命中缓存时不再重复上传。
  - **Go 编译缓存**：新增 `openwrt-gocache-<os>-x86_64-<run_id>-<run_attempt>` 缓存 `openwrt/.gocache`；编译前向 `.config` 写入绝对路径 `CONFIG_GOLANG_BUILD_CACHE_DIR="$(pwd)/.gocache"`，使 xray/sing-box/docker/frp/adguardhome 等 Go 包复用 `GOCACHE`。`GOMODCACHE` 位于 `dl/go-mod-cache`，已随下载缓存保存。
  - **校验与统计**：`Validate GDQ configuration` 新增对 `CONFIG_RUST_USE_HOST_LLVM`、`CONFIG_RUST_DOWNLOAD_CI_LLVM`、Shadowsocks-Rust、`shadow-tls`、aliyundrive-webdav 及 passwall/ssr-plus Rust 选项的必选检查，并拦截 `haproxy`/`smartdns`/`mihomo`/`Http_Proxy`/`GeoData` 等不需要的重型/默认选项；编译后输出 `ccache -s` 和 `.gocache` 大小。

- **预期效果**：首次运行 Rust 主机包不再从源码编译 LLVM，耗时将明显低于上一次日志中 Rust 主机编译的漫长等待；后续命中 Rust 缓存时可跳过整个 Rust host-compile；Go 软件包二次编译可复用缓存；工具链与下载缓存沿用上一轮已保存结果。实际耗时以新日志为准，重点观察 `rust/select-llvm` 输出和 `Save Rust host toolchain cache` 是否成功。

### 2.18 2027-01-02 第四次构建校验失败复盘（helloworld `dev` 分支选项变化）

对 `/sdcard/logs_144154030332.zip`（提交 `f782221`）的分析结果：

- **失败位置**：构建在 `Validate GDQ configuration` 阶段即退出，新增的 Rust 必选校验报错：
  - `Required option CONFIG_PACKAGE_luci-app-ssr-plus_INCLUDE_Tuic_Client was dropped by make defconfig`
  - `Required option CONFIG_PACKAGE_luci-app-ssr-plus_INCLUDE_DNS2SOCKS_RUST was dropped by make defconfig`
- **前置步骤正常**：Host LLVM 21 安装成功（`llvm-21-dev 21.1.8`，新增约 685MB），工具链/ccache/下载缓存均恢复成功，Rust 缓存为首次未命中，`Restore Rust build stamps` 正常跳过。
- **根因**：LEDE 的 `feeds.conf.default` 克隆 `fw876/helloworld` 时使用仓库默认分支 **`dev`**，而之前本地验证快照对应的是旧的 `master` 分支（v190）；`dev` 分支当前 `luci-app-ssr-plus`（v198.10）已移除 `INCLUDE_Tuic_Client`、`INCLUDE_DNS2SOCKS_RUST` 及 `DNS2SOCKS`、`DNS2TCP`、`DNSProxy`、`Hysteria`、`IPT2Socks`、`Redsocks2`、`Trojan`、`V2ray` 等旧选项，导致 `.config` 中这些符号被 `make defconfig` 当作未知项静默丢弃，进而触发新增的必选检查。
- **本次修复**
  - `x86_64.config` 按 helloworld `dev` 分支的 ssr-plus 选项对齐：删除 9 个已不存在的旧选项（`DNS2SOCKS`、`DNS2SOCKS_RUST`、`DNS2TCP`、`DNSPROXY`、`Hysteria`、`IPT2Socks`、`Redsocks2`、`Trojan`、`Tuic_Client`）；保留 `Shadowsocks_Rust_Client/Server`、`Shadow_TLS` 等 Rust 功能，以及 passwall 中的 Shadowsocks-Rust/ShadowTLS 选项；
  - `dev` 分支新增且默认在 x86_64 开启的 `INCLUDE_Mihomo`、`INCLUDE_Http_Proxy`、`INCLUDE_GeoData` 显式写入 `is not set`，避免额外拉入 Mihomo、3proxy、GeoIP/GeoSite 数据包；
  - workflow 必选检查移除 `Tuic_Client`/`DNS2SOCKS_RUST`，改为校验 `shadowsocks-rust-sslocal`/`shadowsocks-rust-ssserver`/`shadow-tls`、aliyundrive-webdav、passwall/ssr-plus 的 Rust/ShadowTLS 选项；重型/不需要选项回归检查扩展覆盖 `Http_Proxy`/`GeoData`；
  - 当前配置为 **457 行 / 345 个 `CONFIG_PACKAGE_*=y` / 67 个 LuCI 应用**。
- **本地验证**：将本地测试树的 `luci-app-ssr-plus/Makefile` 替换为 helloworld `dev` 分支版本后重新执行 `make defconfig`，无任何 choice/递归依赖警告；ssr-plus 最终选中项与 `dev` 分支完全一致，Mihomo/Http_Proxy/GeoData 保持关闭，新增必选符号全部为 `=y`。

### 2.19 2027-01-02 第五次构建失败复盘（工具链缓存缺少构建标记）

对 `/sdcard/logs_144165683418.zip`（提交 `f7d67d5`）的分析结果：

- **前置步骤全部通过**：`Validate GDQ configuration` 输出 `GDQ configuration validation passed.`；Host LLVM 21（`llvm-21-dev 21.1.8`）安装成功；ccache（约 1GB 压缩）、下载缓存（约 2GB）和旧工具链缓存（约 196MB）均成功恢复；Rust/Go 缓存首次未命中，属预期。
- **失败位置**：`Compile the firmware` 运行约 20 分钟后在工具链阶段失败：
  - `ERROR: toolchain/binutils failed to build.`
  - 具体为用主机 gcc 链接 binutils 时出现大量 `undefined reference to '__fprintf_chk'`、`__sprintf_chk`、`__memcpy_chk`、`fopen64` 等符号，`collect2: error: ld returned 1 exit status`。
- **根因**：工具链缓存只保存了 `staging_dir/host` 与 `staging_dir/toolchain-*`，没有保存 `build_dir` 中的 `.prepared`/`.configured`/`.built` 构建标记。恢复缓存后：
  - 顶层 `.tools_compile*`、`.toolchain_compile` 等缓存标记时间早于本次新克隆的 `tools`/`toolchain` 源码，`timestamp.pl` 判定需要重新进入 tools/toolchain 编译；
  - 各子包的 `.built` 标记因 `build_dir` 被清理而不存在，于是 `make` 在已有完整目标工具链目录之上重新配置、编译 binutils；
  - 此时已恢复的 `staging_dir/toolchain-x86_64_gcc-13.3.0_musl/lib` 中已包含目标 musl libc，而 binutils 主机链接命令带有 `-L.../toolchain.../lib`，`-lc` 误选到 musl libc 而非主机 glibc，导致 glibc 的 fortified 符号（`__*_chk`、`*64` 等）全部未定义。干净构建时 binutils 先于 musl 构建，`toolchain/lib` 尚无 musl libc，所以不会触发该问题。
- **本次修复**
  - 在 `Clean build directory` 删除 `build_dir` 前，把 `build_dir/host/` 和 `build_dir/toolchain-*/` 下所有 `.prepared*`/`.configured*`/`.built` 构建标记保存到 `openwrt/.build-stamps/build_dir/`，随工具链缓存一起保存和恢复；
  - 新增 `Restore host and toolchain build stamps` 步骤：恢复后按 `.prepared*` → `.configured*` → `.built` → staging 安装标记的顺序 touch（不 touch 顶层 `.tools_compile*`/`.toolchain_compile`，让顶层仍能检测源码变化并仅重编有变化的子包），使未变化的 tools/toolchain 子包直接跳过编译与安装；若命中不带 `.build-stamps` 的旧缓存，则主动删除已恢复的 staging 目录以回退干净重建，避免再次在已填充的目标 sysroot 上重编 binutils；
  - 工具链缓存键新增 `openwrt/tools`、`openwrt/toolchain` 整树内容哈希与 `toolchain-stamps-v1` 版本盐，任何工具链源码/补丁变化都会使旧缓存失效并从干净状态重建；缓存保存就绪检查新增 `.build-stamps` 必须存在；
  - 由于缓存键变化，下一次运行会先完整重建一次 tools 与 toolchain（约 37 分钟）并保存带构建标记的新缓存；之后运行命中新缓存时可跳过 tools/toolchain 重编，继续执行 Rust（Host LLVM）与内核/软件包构建。
- **本地验证**：workflow YAML 与 28 个 shell `run` 块语法检查通过；用模拟目录树验证构建标记保存/恢复路径及 mtime 顺序正确（`.prepared` < `.configured` < `.built` < staging 安装标记，顶层标记保持旧时间以触发必要的变更检测）。

### 2.20 2027-01-02 按要求恢复常用下载、媒体、文件服务与网络插件

按用户要求把下列插件重新加入默认 GDQ 配置，并核对当前 feed（`packages`、`luci`、`smallpkg`）的实际包名与依赖：

- **下载/媒体**：
  - `luci-app-aria2` + `aria2`（自动带 `ariang`，默认 OpenSSL/WebSocket/BitTorrent 支持）；
  - `luci-app-qbittorrent` + `qbittorrent`（Qt6/rblibtorrent/boost 链，继续保留 Transmission）；
  - `luci-app-minidlna` + `minidlna`（DLNA/UPnP，libffmpeg 链）；
  - `luci-app-airplay2`（`shairport-sync-openssl` + `alsa-utils`）；
  - `luci-app-verysync` + `verysync`（x86_64 预编译版本）。
- **文件/共享/网页**：
  - `filebrowser` + `luci-app-filebrowser-go`（当前 `luci-app-filebrowser` 与 `luci-app-filebrowser-go` 安装相同的 `menu.d`/`acl.d` 路径会冲突，选后者作为 FileBrowser 服务管理页）；
  - `luci-app-samba4` + `samba4-server` + `samba4-client` + `samba4-admin` + `samba4-utils`，并勾选 Samba4 高级能力：`CONFIG_SAMBA4_SERVER_WSDD2=y`、`CONFIG_SAMBA4_SERVER_NETBIOS=y`、`CONFIG_SAMBA4_SERVER_AVAHI=y`、`CONFIG_SAMBA4_SERVER_QUOTAS=y`、`CONFIG_SAMBA4_SERVER_VFS=y`、`CONFIG_SAMBA4_SERVER_VFSX=y`、`CONFIG_SAMBA4_SERVER_AD_DC=y`（ksmbd 继续保留）；
  - `luci-app-kodexplorer` + `luci-app-kodexplorer_depends=y`（select `nginx-ssl` 与 php8 系列模块；`diy-part2.sh` 的 nginx APK 依赖修补仍生效）。
- **网络/系统工具**：
  - `luci-app-n2n` + `n2n`；
  - `luci-app-softethervpn`（自动带 `softethervpn5-*` 系列包）；
  - `luci-app-openclash`（ruby/ruby-yaml 链，按 firewall4 自动选择 nftables 依赖；未启用 mihomo 包，避免触发重型选项回归检查）；
  - `luci-app-onliner`（自动带 `luci-app-wrtbwmon`/`wrtbwmon`）；
  - `luci-app-hd-idle` + `hd-idle`；
  - `luci-app-ramfree`。
- **校验与文档**：
  - workflow `Validate GDQ configuration` 必选列表新增上述 14 个 LuCI 应用及 `filebrowser`、`samba4-server` 和全部 `SAMBA4_SERVER_*` 高级选项，防止后续 `make defconfig` 静默丢失；
  - 当前配置为 **492 行 / 371 个 `CONFIG_PACKAGE_*=y` / 81 个 LuCI 应用**；
  - 这些插件会显著增加编译时间与磁盘占用（ruby、Qt6/rblibtorrent/boost、samba4/avahi/python3、nginx+php8、ffmpeg/minidlna、shairport-sync 等），工具链缓存命中后仍可能比精简配置多出较多编译时间。

### 2.21 2027-01-02 第六次构建失败复盘（OAF 第二个 6.18 API）与耗时分析

对 `/sdcard/logs_144204459576.zip`（提交 `c763213`）的分析结果：

- **前置步骤全部正常**：`Validate GDQ configuration` 通过（新恢复的 aria2、qBittorrent、OpenClash、Samba4、FileBrowser、KodExplorer、miniDLNA、AirPlay2、n2n、SoftEtherVPN、Onliner、HD Idle、RAM Free、Verysync 等全部通过校验）；Host LLVM 21 安装成功；下载缓存命中（新包源码在 Download package 阶段补齐，共 15.2 分钟）。
- **本次编译失败原因**：编译在约 2 小时 7 分后因 `package/feeds/packages/open-app-filter` 失败退出；首个非 verbose 构建隐藏了编译错误，随后的全量 `V=s` 重试又因 GitHub 日志管道写入 EAGAIN（`printf: write error: Resource temporarily unavailable`）提前失败，未输出真实错误。
  - 结合源码与 Linux 6.18 定时器头文件确认：在修掉第一次的 `del_timer_sync` 后，`af_client.c:577` 仍调用已被移除的 `from_timer(client, t, client_timer)`；Linux 6.16+ 已将其改名为 `timer_container_of()`（`af_client.c:626` 的 `del_timer_sync` 也在同一修复范围内）。
- **本次修复**
  - `diy-part2.sh` 的 OpenAppFilter 补丁同时替换 `del_timer_sync` → `timer_delete_sync` 和 `from_timer(` → `timer_container_of(`，并继续追加 `-Wno-missing-prototypes -Wno-unused-variable -Wno-unused-function`；
  - workflow 编译失败回退逻辑重写：不再全量 `make -j8 V=s` 重跑（既慢又容易触发日志管道写错误），而是从首次构建日志提取 `ERROR: <package> failed to build`，只对失败包执行 `make -j1 V=s <package>/compile`，重定向到临时文件后只打印错误上下文（240 行内），便于下一次快速定位真实编译错误。

#### 为什么 4 核 CPU 还是编译了很久

本次 `Compile the firmware` 总耗时约 **2 小时 15 分**（13:52:31→16:08:00），各阶段大致为：

| 阶段 | 耗时 | 原因 |
| --- | --- | --- |
| tools/compile | 约 10 分钟 | 工具链缓存键因新增构建标记改为新 key，本次必然冷启动 |
| toolchain/compile | 约 11 分钟 | 同上，binutils/GCC/musl 从头编译 |
| target/linux/compile | 约 8 分钟 | 已关闭 DEBUG_INFO/BTF 后的正常内核编译 |
| package/compile（首次并行） | 约 97 分钟 | 首次编译 Rust 主机工具链（本次完成后 Rust 缓存已保存 695MB）；同轮新增/恢复很多重型 C++/C 包：Qt6/qt6base/qt6tools、rblibtorrent、boost、qBittorrent、Samba4（含 AD DC/python3/avahi/krb5）、ruby/OpenClash、ffmpeg/minidlna、nginx+php8/KodExplorer、shairport-sync 等；4 vCPU 上 `make -j8` 属于 2 倍超订阅，且 GitHub 托管 runner 的 vCPU 为共享限速实例 |
| 失败后等待并行任务结束 | 约 6.7 分钟 | GNU make 失败后需等已启动的并行子任务收尾 |
| 全量 `V=s` 重试 | 约 1.8 分钟 | 重放全部目标并触发日志管道写错误，已废弃该回退方式 |

另外，本轮前 19 分钟属于准备阶段，其中新包源码下载（Qt6/Samba4/ffmpeg 等）占 15.2 分钟，属于新缓存内容的冷启动成本。

**下次运行会明显加快**：本轮已保存带 `.build-stamps` 的工具链缓存（约 205MB，命中后可跳过 tools/toolchain 约 21 分钟）、Rust 主机工具链缓存（约 695MB，跳过 Rust 首次编译）、ccache（约 1.15GB 压缩）、Go 缓存（约 1.3GB）和包含新包源码的下载缓存；剩余主要为重型包的 ccache 命中编译/链接与打包，不再重复前面的冷启动步骤。

---

## 3. 完整编译配置

完整文件为仓库根目录的 `x86_64.config`（共 492 行，371 个 `CONFIG_PACKAGE_*=y`），其全文见文末附录。核心配置如下：

```text
CONFIG_TARGET_x86=y
CONFIG_TARGET_x86_64=y
CONFIG_TARGET_x86_64_DEVICE_generic=y

# 默认软件源：清华 TUNA 镜像
CONFIG_VERSION_REPO="https://mirrors.tuna.tsinghua.edu.cn/openwrt/releases/%V"

CONFIG_TARGET_KERNEL_PARTSIZE=16
CONFIG_TARGET_ROOTFS_PARTSIZE=1024
CONFIG_KERNEL_BUILD_USER="GDQ"
CONFIG_GRUB_TITLE="OpenWrt GDQ Cloud Build"
# CONFIG_GRUB_CONSOLE is not set
CONFIG_GRUB_EFI_IMAGES=y
# CONFIG_GRUB_IMAGES is not set
CONFIG_TARGET_IMAGES_GZIP=y
# CONFIG_TARGET_ROOTFS_EXT4FS is not set
CONFIG_TARGET_ROOTFS_SQUASHFS=y

# 包管理器（APK）、防火墙（firewall4）、内核 testing 开关、Docker 子选项
# 均不在 .config 中覆写，由 LEDE 上游默认值决定。

CONFIG_PACKAGE_bash=y
CONFIG_PACKAGE_dockerd=y
CONFIG_PACKAGE_docker=y
CONFIG_PACKAGE_docker-compose=y
CONFIG_PACKAGE_luci-app-dockerman=y
```

说明：为满足 GDQ 覆盖升级与既定要求，仅保留必要的非 LEDE 默认项：16 MiB + 1024 MiB 分区、关闭 GRUB_CONSOLE、仅 EFI/GPT 镜像、GDQ 版本标识、root 默认密码 `root`、默认 shell bash、插件清单及少量插件特性选项。APK、firewall4、testing 内核开关、Docker 子选项、ImageBuilder/DEVEL 等全局设置均不覆写，由 LEDE 上游默认值决定；另加无风扇温控服务（`gdq_thermal`）和清华 TUNA 默认软件源。

配置按功能分区：

1. Target / Image：x86_64 Generic，GPT/EFI，16 MiB kernel + 1024 MiB rootfs。
2. 文件系统 / USB / 无线 / 固件驱动：保留原配置的大部分驱动和固件选择，覆盖常见 USB 网卡、Wi-Fi、NFS/CIFS/exFAT/ntfs3 等。
3. 应用与主题：81 个 LuCI 应用，5 个主题。
4. 3G/4G、SDCard、KVM、OpenSSL、常用工具、Shortcut/TurboACC、IPv6。
5. 本次新增的 Docker、IPv6 显式包、代理子选项和 GDQ 插件。

> 由于上游 feed 持续更新，个别包名和子选项可能随时间变化；workflow 的 `Validate GDQ configuration` 步骤会在 `make defconfig` 后检查关键符号，若缺失会直接失败，不会静默产出缺插件固件。

---

## 4. 云编译使用方法

1. 将当前仓库推送到 GitHub。
2. 打开 Actions → **X86_64-OpenWrt Builder** → Run workflow。
3. 工作流主要步骤：
   - 安装编译依赖、克隆最新 `coolsnowwolf/lede` master；
   - 运行 `diy-part1.sh` 写入插件源并克隆 advancedplus/parentcontrol；
   - `./scripts/feeds update -a`、`./scripts/feeds install -a`；
   - 载入 `x86_64.config`，运行 `diy-part2.sh` 和 `make defconfig`；
   - 执行 **Validate GDQ configuration**，逐项检查 APK、firewall4、Docker、IPv6、插件和 GPT 镜像约束；
   - 下载源码包并编译；
   - 上传固件 artifact，创建 Release 并清理旧 release/运行记录。
4. 编译产物在 `openwrt/bin/targets/x86/64/` 下，重点文件：

   ```text
   openwrt-x86-64-generic-squashfs-combined-efi.img.gz   ← 升级/安装使用这个
   openwrt-x86-64-generic-squashfs-rootfs.img.gz         ← 仅 rootfs 调试用，不要用于 sysupgrade
   sha256sums
   ```

   如果配置未变，`combined.img.gz`（MBR）不会再生成；这是有意为之。

5. 每次构建可在日志中确认：

   ```text
   Upstream x86 kernel: default=6.18, testing=7.3
   CONFIG_TARGET_KERNEL_PARTSIZE=16
   CONFIG_TARGET_ROOTFS_PARTSIZE=1024
   GDQ configuration validation passed.
   ```

---

## 5. 覆盖升级步骤（保留 p3 大 overlay）

> 以下命令在路由器上执行；升级前请先把备份下载到电脑。不要使用 `-n`（不保存配置）、不要用 `dd` 整盘写镜像、不要使用 MBR 的 `combined.img.gz` 或单独 `rootfs.img.gz`。

### 5.1 升级前检查与备份

```sh
# 1. 确认当前分区布局：p1=16M, p2=1G, p3=大 overlay
partx -s /dev/sda

# 2. 确认当前 overlay 挂载
mount | grep overlay
df -h /overlay

# 3. 备份配置（建议同时复制到电脑）
sysupgrade -b /tmp/gdq-backup-$(date +%Y%m%d-%H%M).tar.gz
ls -lh /tmp/gdq-backup-*.tar.gz
```

在电脑上：

```sh
mkdir -p gdq-backup
scp root@192.168.5.1:/tmp/gdq-backup-*.tar.gz ./gdq-backup/
scp <构建产物>/openwrt-x86-64-generic-squashfs-combined-efi.img.gz root@192.168.5.1:/tmp/
ssh root@192.168.5.1 'sha256sum /tmp/openwrt-x86-64-generic-squashfs-combined-efi.img.gz'
```

### 5.2 校验并升级

```sh
# 可选：先测试镜像与配置备份
sysupgrade -T /tmp/openwrt-x86-64-generic-squashfs-combined-efi.img.gz

# 正式升级；默认会备份配置并尝试保留分区
sysupgrade -v /tmp/openwrt-x86-64-generic-squashfs-combined-efi.img.gz
```

升级过程中路由器会重启，SSH 断开属正常现象。等待 2–5 分钟后重新连接 `192.168.5.1`。

### 5.3 升级后检查

```sh
uname -a                         # 应显示 6.18.x 内核
# 首次全新刷入默认 root/root；覆盖升级应保持原密码
cat /etc/openwrt_release
apk info | wc -l                 # 已安装软件包数量（APK）
partx -s /dev/sda                # 确认 p3 仍在
df -h /overlay                   # 应仍为约 930G 的 ext4 overlay
docker version                   # Docker 引擎 + CLI
docker info | head -40
ip -6 addr show
ip -6 route
ifstatus wan6
```

确认插件页面和 `/etc/config` 均保留；如果升级后配置异常，可在路由器上恢复备份：

```sh
sysupgrade -r /tmp/gdq-backup-YYYYMMDD-HHMM.tar.gz
```

### 5.4 如果分区布局已经被改过

如果 `partx -s /dev/sda` 显示 p1 不是 16 MiB 或 p2 不是 1024 MiB，则旧固件的 sysupgrade 会把镜像判为“分区布局变化”并整盘写入，p3 会被清除。此时：

1. 先完整备份 p3 上的重要数据（不只是 `/etc/config`）；
2. 升级后重新创建 p3/ext4 并挂载为 overlay，或改用全新安装流程；
3. 不要把“能进入系统”误认为 p3 数据仍在。

---

## 6. 验证清单

- [ ] 编译 workflow 的 **Validate GDQ configuration** 通过，输出 `GDQ configuration validation passed.`
- [ ] 编译日志中 Rust 配置阶段出现 `rust/select-llvm: using host shared LLVM` 或 `using host static LLVM`（或 CI LLVM 回退），未从源码编译 LLVM
- [ ] 固件 banner、`/etc/openwrt_release`、`/etc/os-release` 只显示 GDQ 版本标识，无第三方编译者署名
- [ ] root 默认 shell 为 `/bin/bash`（`grep '^root:' /etc/passwd` 末段为 `/bin/bash`）
- [ ] 全新刷入首次登录可用 `root` / `root`；覆盖升级后原 root 密码哈希保留、未被重置
- [ ] 内核为上游最新默认 `6.18.71`（或按需 testing，但需重新验证）
- [ ] `apk` 可用，未使用 opkg；`/etc/apk/` 正常
- [ ] `/etc/apk/repositories.d/distfeeds.list` 指向 `mirrors.tuna.tsinghua.edu.cn/openwrt/releases/...`，`apk update` 可正常索引
- [ ] `/etc/gdq-feed-revisions` 存在，能对应到本次 Release 的 LEDE/feed/插件提交
- [ ] Docker 的 `docker` firewall zone 与 `docker -> wan` forwarding 已生成，`kmod-br-netfilter` 已加载，容器可出网且端口发布正常
- [ ] `firewall4` 运行，未使用旧 firewall（fw3）
- [ ] `gdq-thermal` 已启用，`sensors` 温度正常，`scaling_max_freq` 在空闲/负载下按阈值变化
- [ ] Docker：`dockerd` 运行，`docker info` 正常，`luci-app-dockerman` 页面可打开，`/opt/docker` 在 overlay 上
- [ ] IPv6：WAN 拿到 IPv6 地址/前缀，LAN 客户端可获取 RA/DHCPv6，`net.ipv6.conf.all.forwarding=1`
- [ ] 路由器原有 68 个 LuCI 插件均有对应入口或等价替代（autotimeset→taskplan、cifsd→ksmbd、wireguard→proto、samba4→ksmbd、qbittorrent→transmission、openclash→passwall/ssr-plus、aliyundrive-webdav→aliyundrive-fuse）
- [ ] p3 大 overlay 与 `/etc/config` 保留，Docker 数据目录未落在 squashfs p2
- [ ] 代理插件（passwall/ssr-plus/mosdns）可启动，透明代理模式与 firewall4/nftables 匹配
- [ ] 升级后保存一份新的 `sysupgrade -b` 备份

---

## 7. 已知差异与注意事项

1. **内核跨度大**：5.15.151 → 6.18.71 属于大版本升级，部分旧内核模块的配置/名称会失效；本配置已移除 shortcut-fe 等旧模块，但历史 `/etc/modules.d` 中的旧模块名不会自动删除，如遇启动报错可按需清理。
2. **防火墙跟随 LEDE 默认 firewall4**：本配置不覆盖 firewall/firewall4，代理插件已改为 Nftables 模式。原机 fw3 自定义规则（iptables/fullcone/include）可能需要手工迁移；Docker 使用 iptables 兼容层，需实际验证端口映射、容器互通和 firewall zone。
3. **包管理器跟随 LEDE 默认 APK**：不写入 `CONFIG_USE_APK` 覆盖值，构建结果使用 APK + `apk-openssl`。从原 GDQ 覆盖升级时，旧 opkg 数据库和旧 ipk 文件不会变成 APK 已安装记录；升级后用 `apk` 命令，必要时手工清理旧 `/etc/opkg` 配置。
4. **testing 内核**：`CONFIG_TESTING_KERNEL` 未启用，因此不使用 7.3.11；若开启 testing，需重点验证 OAF、TurboACC、无线驱动、Docker 内核模块以及所有 kmod 包。
5. **第三方源的时效性**：`small`、`kenzo`、`smallpkg`、`sirpdboy` 的包和选项会变化；workflow 的强校验能发现关键项丢失，但无法替代完整的编译/上机测试。
6. **插件重命名/移除**：`luci-app-accesscontrol`、`vssr`、`v2ray-server`、`webadmin` 在当前上游已不存在；`luci-app-samba4`、`luci-app-qbittorrent`、`luci-app-openclash`、`luci-app-aliyundrive-webdav` 曾在精简阶段被移除，已在 2.17/2.20 按要求恢复；ksmbd、transmission、passwall/ssr-plus、aliyundrive-fuse 仍同时保留。
7. **Docker 首次使用**：路由器当前没有 Docker 数据；升级后拉取镜像、创建容器需要 WAN 正常。建议先确认 `/opt/docker` 落在 overlay 再拉镜像。
8. **安全**：全新刷入的默认 root 密码为 `root`，首次登录后请立即设置强密码并限制 WAN 管理访问；覆盖升级不会重置已有密码，但升级前应先确认原机已设置强密码。不要将路由器宽带账号密码、Wi-Fi 密码或 SSH 私钥提交到仓库。
9. **IPv6 运行状态**：2026-12-31 复核时原机已获得全局 IPv6；升级后请以 `ifstatus wan6`、`ip -6 addr`、`ip -6 route` 及 LAN 客户端获取地址/前缀情况为准。
10. **标识信息**：自编固件只保留 GDQ 版本标识，不再写入原机中的第三方编译者署名；`DISTRIB_TARGET`、`DISTRIB_ARCH`、内核版本、分区布局、软件包列表等固有信息保持真实值。
11. **软件源**：默认 APK 源为 TUNA 的 OpenWrt 官方 25.12.7 仓库；本固件的 LEDE 内核和第三方插件由固件自带，不建议用外部源批量 `apk upgrade`，以免用户态包版本与内核/插件不匹配。

---

## 8. 刷入影响、冲突点与恢复

### 8.1 对原固件运行的影响

- 这是**替换式升级**，不是双系统/双分区 A/B：sysupgrade 重启后原 GDQ 固件的 p1（内核/GRUB）和 p2（squashfs rootfs）被新固件覆盖，原固件不再运行；新内核和新 rootfs 接管系统。
- 在 p1/p2 分区布局未变的前提下，升级脚本只逐分区写 p1/p2，**不重写 GPT，不动 p3**；因此 `/overlay` 里的 `/etc/config`、插件数据、Docker 数据目录和用户文件会保留。
- 以下脚本会在首次启动或升级后修改部分系统文件，属于预期行为：
  - `99-gdq-identity`：把版本字段统一为 GDQ（位于 `99-default-settings` 之后执行，避免被覆盖）；
- root 密码：全新镜像在基础 `/etc/shadow` 中写入 `root` 的默认密码哈希；升级时 `/etc/shadow` 属于 `keep.d` 保留文件，现有密码不会被覆盖；
  - `96-gdq-default-shell`：把 root 的 shell 改为 `/bin/bash`；
  - `95-gdq-docker`：启用 `dockerd`，必要时补 `data_root`；
  - `92-gdq-theme`：仅在未设置主题或仍为 bootstrap 时切到 Argon，不覆盖已有主题。
- `dockerd` 首次启动会通过自身 init 脚本在 `/etc/config/network` 和 `/etc/config/firewall` 中**追加** `docker` 接口/桥/防火墙 zone；不会删除原有 LAN/WAN/转发规则，但会修改这两份配置。
- 上游 `99-default-settings` 仍可能在首次启动执行默认的时区/NTP 等调整；其中针对 opkg 源的 sed 在 APK 系统上可能只是无效或打印无害提示，这是 LEDE 上游默认脚本的遗留行为。

### 8.2 主要冲突与注意事项

| 项目 | 是否冲突 | 说明 / 处理 |
| --- | --- | --- |
| p1/p2 分区布局 | 条件性 | 原机 p1=16 MiB、p2=1024 MiB 时只写 p1/p2 并保留 p3；若曾手工改过 p1/p2，旧 sysupgrade 会整盘写入并清掉 p3。升级前必须 `partx -s /dev/sda` 核对 |
| firewall4/nftables | 部分兼容 | 新固件按 LEDE 默认使用 firewall4；通用 UCI 规则大体可读，但原 fw3 的 iptables/fullcone/自定义 include 需要重新核对和迁移 |
| Docker | 需实测兼容性 | 安装后新增 dockerd 服务、docker 网桥和 firewall zone；firewall4 下 Docker 通过 iptables 兼容层工作，需确认端口发布、容器出网和既有 fw 规则不被绕过 |
| 内核 5.15 → 6.18 | 有兼容风险 | 旧的自定义内核模块可能不存在（如 shortcut-fe 已移除）；旧 `/etc/modules.d` 里的失效模块会在启动日志报错，通常不阻止启动，但需清理 |
| TurboACC/Shortcut-FE | 配置不兼容 | 新 TurboACC 只保留 Flow Offload + BBR，旧 `/etc/config/turboacc` 中旧的 SFE/加速选项不会生效，需要在新页面重新勾选 |
| passwall/ssr-plus | 基本兼容 | 旧配置大多可读，但新版本选项有变化；透明代理已切 Nftables 模式以匹配 firewall4，升级后建议检查运行模式并测一次代理 |
| 插件改名/移除 | 部分需重配 | `autotimeset` 配置不会自动迁移到 `taskplan`；`cifsd` 的共享不会自动迁移到 `ksmbd`；`wireguard` 需在“网络→接口”中重新添加或迁移 peer；`accesscontrol`、`vssr`、`v2ray-server`、`webadmin` 已不存在 |
| APK 迁移 | 有迁移成本 | 新固件使用 APK；旧 `/etc/opkg/*`、旧 opkg 安装记录不会被 APK 识别，旧 overlay 中残留的手动 ipk 文件也不受 APK 管理；升级后统一使用 `apk`，不要再用 opkg 安装/升级，必要时手工清理旧 opkg 配置和残留包 |
| 旧 `/etc` 自定义脚本 | 条件性 | 引用旧二进制/旧模块的脚本可能报错（如旧 shortcut-fe、旧代理核心路径）；不影响启动但会影响对应功能，需按日志修复 |
| 登录密码 | 正常保留 | 全新刷入为 `root` / `root`；覆盖升级由 `/etc/shadow` 保留原密码，默认设置脚本已改为不重置密码；仍建议升级前确认已设置强密码 |
| 原机已有配置与插件 | 大部分保留 | 同名插件配置因在 `/overlay` 中会被保留；不兼容的配置只影响对应插件，不会导致整个固件无法启动 |

### 8.3 能否恢复

**可以恢复，但没有自动回滚/双启动槽。** 恢复依赖以下三类备份，缺一不可：

1. **原 GDQ 固件镜像**：请保留你下载的原版 GDQ 镜像（最好同时记录其文件名与校验值）。需要回退时，在能进入系统的情况下用原版镜像执行 `sysupgrade -v /tmp/original-gdq.img.gz`；若新固件无法启动，则需要显示器/键盘（或救援 U 盘）进入 GRUB/救援环境，用原版 combined 镜像写盘。
2. **升级前配置备份**：先执行 `sysupgrade -b /tmp/gdq-backup.tar.gz` 并下载到电脑；新固件异常时可 `sysupgrade -r /tmp/gdq-backup.tar.gz` 恢复配置。
3. **p3 上重要数据的独立备份**：p1/p2 布局匹配时 p3 不动；一旦布局不匹配导致整盘写入，p3 会丢失，只能靠事先备份恢复。

恢复时的注意点：

- 用原版镜像回退前，先确认原版镜像也是同样的 `16 MiB + 1024 MiB` GPT/EFI 分区布局；若原版布局不同，回退会整盘写入并清除 p3，必须先备份数据。
- 恢复旧固件后，如果 p3 中保留的是新固件产生的插件配置，旧插件可能读不懂新配置；此时应同时恢复升级前的配置备份。
- `sysupgrade -b` 只包含配置和指定文件，不包含 Docker 镜像、容器卷、下载文件等；这些需要另行备份到电脑或独立存储。
- 如果刷机失败导致无法联网，物理串口/显示器控制台是最后的恢复手段；建议不要在无法物理接触设备时直接升级。

## 附录：完整 `x86_64.config`

```text
# Target Config
CONFIG_TARGET_x86=y
CONFIG_TARGET_x86_64=y
CONFIG_TARGET_x86_64_DEVICE_generic=y

# Build performance (needed for ccache; does not change runtime behavior)
CONFIG_DEVEL=y
CONFIG_CCACHE=y

# Kernel compile speed / disk usage: no DWARF, BTF, kallsyms or tracing
# CONFIG_KERNEL_DEBUG_INFO is not set
# CONFIG_KERNEL_DEBUG_INFO_BTF is not set
# CONFIG_KERNEL_KALLSYMS is not set
# CONFIG_KERNEL_FTRACE is not set
# CONFIG_KERNEL_KPROBES is not set
# CONFIG_KERNEL_BPF_EVENTS is not set

# Default package repository: Tsinghua TUNA OpenWrt mirror
CONFIG_VERSION_REPO="https://mirrors.tuna.tsinghua.edu.cn/openwrt/releases/%V"

# Set Firmware Size
CONFIG_TARGET_KERNEL_PARTSIZE=16
CONFIG_TARGET_ROOTFS_PARTSIZE=1024
CONFIG_KERNEL_BUILD_USER="GDQ"
CONFIG_GRUB_TITLE="OpenWrt GDQ Cloud Build"

# Firmware Type
# CONFIG_GRUB_CONSOLE is not set
CONFIG_GRUB_EFI_IMAGES=y
# CONFIG_GRUB_IMAGES is not set
CONFIG_TARGET_IMAGES_GZIP=y
# CONFIG_TARGET_ROOTFS_EXT4FS is not set
CONFIG_TARGET_ROOTFS_SQUASHFS=y

# Docker Engine (official packages feed + luci-app-dockerman)
CONFIG_PACKAGE_dockerd=y
CONFIG_PACKAGE_docker=y
CONFIG_PACKAGE_docker-compose=y
CONFIG_PACKAGE_luci-app-dockerman=y
CONFIG_PACKAGE_kmod-br-netfilter=y

# File System Drivers
CONFIG_PACKAGE_kmod-fs-autofs4=y
CONFIG_PACKAGE_kmod-fs-btrfs=y
CONFIG_PACKAGE_kmod-fs-cifs=y
CONFIG_PACKAGE_kmod-fs-exfat=y
CONFIG_PACKAGE_kmod-fs-exportfs=y
CONFIG_PACKAGE_kmod-fs-ext4=y
CONFIG_PACKAGE_kmod-fs-f2fs=y
CONFIG_PACKAGE_kmod-fs-hfs=y
CONFIG_PACKAGE_kmod-fs-hfsplus=y
CONFIG_PACKAGE_kmod-fs-isofs=y
CONFIG_PACKAGE_kmod-fs-msdos=y
CONFIG_PACKAGE_kmod-fs-nfs=y
CONFIG_PACKAGE_kmod-fs-nfs-common=y
CONFIG_PACKAGE_kmod-fs-nfs-common-rpcsec=y
CONFIG_PACKAGE_kmod-fs-nfs-v3=y
CONFIG_PACKAGE_kmod-fs-nfs-v4=y
CONFIG_PACKAGE_kmod-fs-nfsd=y
CONFIG_PACKAGE_kmod-fs-ntfs3=y
CONFIG_PACKAGE_kmod-fs-smbfs-common=y
CONFIG_PACKAGE_kmod-fs-squashfs=y
CONFIG_PACKAGE_kmod-fs-udf=y
CONFIG_PACKAGE_kmod-fs-vfat=y
CONFIG_PACKAGE_kmod-fs-xfs=y
CONFIG_PACKAGE_kmod-fuse=y

# USB Storage Drivers
CONFIG_PACKAGE_kmod-usb-ohci=y
CONFIG_PACKAGE_kmod-usb-printer=y
CONFIG_PACKAGE_kmod-usb-roles=y
CONFIG_PACKAGE_kmod-usb-serial-ch341=y
CONFIG_PACKAGE_kmod-usb-serial-cp210x=y
CONFIG_PACKAGE_kmod-usb-serial-ftdi=y
CONFIG_PACKAGE_kmod-usb-serial-ipw=y
CONFIG_PACKAGE_kmod-usb-serial-pl2303=y
CONFIG_PACKAGE_kmod-usb-serial-qualcomm=y
CONFIG_PACKAGE_kmod-usb-serial-sierrawireless=y
CONFIG_PACKAGE_kmod-usb-storage=y
CONFIG_PACKAGE_kmod-usb-storage-extras=y
CONFIG_PACKAGE_kmod-usb-uhci=y
CONFIG_PACKAGE_kmod-usb-wdm=y
CONFIG_PACKAGE_kmod-usb-xhci-hcd=y
CONFIG_PACKAGE_kmod-usb2=y
CONFIG_PACKAGE_kmod-usb3=y
CONFIG_PACKAGE_kmod-usbip=y
CONFIG_PACKAGE_kmod-usbip-client=y
CONFIG_PACKAGE_kmod-usbip-server=y
CONFIG_PACKAGE_kmod-usbmon=y

# USB Net Drivers
CONFIG_PACKAGE_kmod-usb-audio=y
CONFIG_PACKAGE_kmod-usb-core=y
CONFIG_PACKAGE_kmod-usb-dwc2=y
CONFIG_PACKAGE_kmod-usb-dwc3=y
CONFIG_PACKAGE_kmod-usb-ehci=y
CONFIG_PACKAGE_kmod-usb-hid=y
CONFIG_PACKAGE_kmod-usb-net=y
CONFIG_PACKAGE_kmod-usb-net-asix=y
CONFIG_PACKAGE_kmod-usb-net-asix-ax88179=y
CONFIG_PACKAGE_kmod-usb-net-cdc-eem=y
CONFIG_PACKAGE_kmod-usb-net-cdc-ether=y
CONFIG_PACKAGE_kmod-usb-net-cdc-mbim=y
CONFIG_PACKAGE_kmod-usb-net-cdc-ncm=y
CONFIG_PACKAGE_kmod-usb-net-cdc-subset=y
CONFIG_PACKAGE_kmod-usb-net-dm9601-ether=y
CONFIG_PACKAGE_kmod-usb-net-hso=y
CONFIG_PACKAGE_kmod-usb-net-huawei-cdc-ncm=y
CONFIG_PACKAGE_kmod-usb-net-ipheth=y
CONFIG_PACKAGE_kmod-usb-net-kalmia=y
CONFIG_PACKAGE_kmod-usb-net-kaweth=y
CONFIG_PACKAGE_kmod-usb-net-mcs7830=y
CONFIG_PACKAGE_kmod-usb-net-pegasus=y
CONFIG_PACKAGE_kmod-usb-net-pl=y
CONFIG_PACKAGE_kmod-usb-net-qmi-wwan=y
CONFIG_PACKAGE_kmod-usb-net-rndis=y
CONFIG_PACKAGE_kmod-usb-net-rtl8150=y
CONFIG_PACKAGE_kmod-usb-net-rtl8152=y
CONFIG_PACKAGE_kmod-usb-net-sierrawireless=y
CONFIG_PACKAGE_kmod-usb-net-smsc95xx=y
CONFIG_PACKAGE_kmod-usb-net-sr9700=y

# USB Wireless Card Drivers
CONFIG_PACKAGE_kmod-ath=y
CONFIG_PACKAGE_kmod-ath10k=y
CONFIG_PACKAGE_kmod-ath10k-pci=y
CONFIG_PACKAGE_kmod-ath11k=y
CONFIG_PACKAGE_kmod-ath11k-pci=y
CONFIG_PACKAGE_kmod-ath5k=y
CONFIG_PACKAGE_kmod-ath9k=y
CONFIG_PACKAGE_kmod-ath9k-common=y
CONFIG_PACKAGE_kmod-brcmfmac=y
CONFIG_PACKAGE_kmod-brcmutil=y
CONFIG_PACKAGE_kmod-carl9170=y
CONFIG_PACKAGE_kmod-cfg80211=y
CONFIG_PACKAGE_kmod-iwlwifi=y
CONFIG_PACKAGE_kmod-mac80211=y
CONFIG_PACKAGE_kmod-mt76-connac=y
CONFIG_PACKAGE_kmod-mt76-core=y
CONFIG_PACKAGE_kmod-mt76-usb=y
CONFIG_PACKAGE_kmod-mt7601u=y
CONFIG_PACKAGE_kmod-mt7615-common=y
CONFIG_PACKAGE_kmod-mt7615e=y
CONFIG_PACKAGE_kmod-mt7663-usb-sdio=y
CONFIG_PACKAGE_kmod-mt7663u=y
CONFIG_PACKAGE_kmod-mt76x0-common=y
CONFIG_PACKAGE_kmod-mt76x02-common=y
CONFIG_PACKAGE_kmod-mt76x02-usb=y
CONFIG_PACKAGE_kmod-mt76x0u=y
CONFIG_PACKAGE_kmod-mt76x2-common=y
CONFIG_PACKAGE_kmod-mt76x2u=y
CONFIG_PACKAGE_kmod-mt7916-firmware=y
CONFIG_PACKAGE_kmod-mt7921-common=y
CONFIG_PACKAGE_kmod-mt7921-firmware=y
CONFIG_PACKAGE_kmod-mt7921e=y
CONFIG_PACKAGE_kmod-mt7922-firmware=y
CONFIG_PACKAGE_kmod-rsi91x=y
CONFIG_PACKAGE_kmod-rsi91x-usb=y
CONFIG_PACKAGE_kmod-rt2800-lib=y
CONFIG_PACKAGE_kmod-rt2800-usb=y
CONFIG_PACKAGE_kmod-rt2x00-lib=y
CONFIG_PACKAGE_kmod-rt2x00-usb=y
CONFIG_PACKAGE_kmod-rtl8192c-common=y
CONFIG_PACKAGE_kmod-rtl8192cu=y
CONFIG_PACKAGE_kmod-rtl8723bs=y
CONFIG_PACKAGE_kmod-rtlwifi=y
CONFIG_PACKAGE_kmod-rtlwifi-usb=y

# Wireless Card Firmware
CONFIG_PACKAGE_ath10k-board-qca9377=y
CONFIG_PACKAGE_ath10k-board-qca9984=y
CONFIG_PACKAGE_ath10k-board-qca99x0=y
CONFIG_PACKAGE_ath10k-firmware-qca6174=y
CONFIG_PACKAGE_ath10k-firmware-qca9377=y
CONFIG_PACKAGE_ath10k-firmware-qca9984=y
CONFIG_PACKAGE_ath10k-firmware-qca99x0=y
CONFIG_PACKAGE_ath11k-firmware-wcn6855=y
CONFIG_PACKAGE_ath9k-htc-firmware=y
CONFIG_PACKAGE_carl9170-firmware=y
CONFIG_PACKAGE_iwlwifi-firmware-ax200=y
CONFIG_PACKAGE_iwlwifi-firmware-ax201=y
CONFIG_PACKAGE_iwlwifi-firmware-ax210=y
CONFIG_PACKAGE_iwlwifi-firmware-iwl3160=y
CONFIG_PACKAGE_iwlwifi-firmware-iwl3168=y
CONFIG_PACKAGE_iwlwifi-firmware-iwl7260=y
CONFIG_PACKAGE_iwlwifi-firmware-iwl7265=y
CONFIG_PACKAGE_iwlwifi-firmware-iwl7265d=y
CONFIG_PACKAGE_iwlwifi-firmware-iwl8260c=y
CONFIG_PACKAGE_iwlwifi-firmware-iwl8265=y
CONFIG_PACKAGE_iwlwifi-firmware-iwl9000=y
CONFIG_PACKAGE_iwlwifi-firmware-iwl9260=y
CONFIG_PACKAGE_mt7601u-firmware=y
CONFIG_PACKAGE_mt7921bt-firmware=y
CONFIG_PACKAGE_mt7922bt-firmware=y
CONFIG_PACKAGE_p54-usb-firmware=y
CONFIG_PACKAGE_r8152-firmware=y
CONFIG_PACKAGE_rs9113-firmware=y
CONFIG_PACKAGE_rt2800-usb-firmware=y
CONFIG_PACKAGE_rt73-usb-firmware=y
CONFIG_PACKAGE_rtl8192cu-firmware=y

# Applications
CONFIG_PACKAGE_luci-app-adguardhome=y
CONFIG_PACKAGE_airconnect=y
CONFIG_PACKAGE_luci-app-alist=y
# CONFIG_PACKAGE_luci-app-amule is not set
CONFIG_PACKAGE_luci-app-argon-config=y
CONFIG_PACKAGE_luci-app-arpbind=y
CONFIG_PACKAGE_luci-app-autoreboot=y
CONFIG_PACKAGE_luci-app-cifs-mount=y
CONFIG_PACKAGE_luci-app-ddns=y
CONFIG_PACKAGE_luci-app-diskman=y
CONFIG_PACKAGE_luci-app-diskman_INCLUDE_btrfs_progs=y
CONFIG_PACKAGE_luci-app-diskman_INCLUDE_lsblk=y
CONFIG_PACKAGE_luci-app-filetransfer=y
CONFIG_PACKAGE_luci-app-firewall=y
CONFIG_PACKAGE_luci-app-frpc=y
CONFIG_PACKAGE_luci-app-frps=y
# CONFIG_PACKAGE_luci-app-guest-wifi is not set
# CONFIG_PACKAGE_luci-app-mjpg-streamer is not set
CONFIG_PACKAGE_luci-app-mosdns=y
# CONFIG_PACKAGE_luci-app-music-remote-center is not set
CONFIG_PACKAGE_luci-app-mwan3=y
CONFIG_PACKAGE_luci-app-mwan3helper=y
CONFIG_PACKAGE_luci-app-netdata=y
CONFIG_PACKAGE_luci-app-nfs=y
CONFIG_PACKAGE_luci-app-nlbwmon=y
CONFIG_PACKAGE_luci-app-nps=y
CONFIG_PACKAGE_luci-app-oaf=y
CONFIG_PACKAGE_luci-app-openvpn-server=y
CONFIG_PACKAGE_luci-app-passwall=y
CONFIG_PACKAGE_luci-app-poweroff=y
CONFIG_PACKAGE_luci-app-pptp-server=y
CONFIG_PACKAGE_luci-app-pushbot=y
CONFIG_PACKAGE_luci-app-rclone=y
# CONFIG_PACKAGE_luci-app-samba is not set
CONFIG_PACKAGE_luci-app-serverchan=y
CONFIG_PACKAGE_luci-app-socat=y
CONFIG_PACKAGE_luci-app-ssr-plus=y
CONFIG_PACKAGE_luci-app-syncdial=y
CONFIG_PACKAGE_luci-app-transmission=y
CONFIG_PACKAGE_luci-app-ttyd=y
CONFIG_PACKAGE_luci-i18n-ttyd-zh-cn=y
CONFIG_PACKAGE_luci-app-turboacc=y
CONFIG_PACKAGE_luci-app-udpxy=y
CONFIG_PACKAGE_luci-app-uhttpd=y
CONFIG_PACKAGE_luci-app-unblockmusic=y
CONFIG_PACKAGE_luci-app-unblockmusic_INCLUDE_UnblockNeteaseMusic_Go=y
CONFIG_PACKAGE_luci-app-upnp=y
CONFIG_PACKAGE_luci-app-usb-printer=y
CONFIG_PACKAGE_luci-app-uugamebooster=y
CONFIG_PACKAGE_luci-app-vlmcsd=y
CONFIG_PACKAGE_luci-app-vsftpd=y
# CONFIG_PACKAGE_luci-app-watchcat is not set
# CONFIG_PACKAGE_luci-app-wifischedule is not set
CONFIG_PACKAGE_luci-app-wol=y
CONFIG_PACKAGE_luci-app-xlnetacc=y
CONFIG_PACKAGE_luci-app-zerotier=y

# Restored GDQ extras (requested 2027-01-02)
CONFIG_PACKAGE_luci-app-airplay2=y
CONFIG_PACKAGE_luci-app-aria2=y
CONFIG_PACKAGE_aria2=y
CONFIG_PACKAGE_luci-app-filebrowser-go=y
CONFIG_PACKAGE_filebrowser=y
CONFIG_PACKAGE_luci-app-hd-idle=y
CONFIG_PACKAGE_hd-idle=y
CONFIG_PACKAGE_luci-app-kodexplorer=y
CONFIG_PACKAGE_luci-app-kodexplorer_depends=y
CONFIG_PACKAGE_luci-app-minidlna=y
CONFIG_PACKAGE_minidlna=y
CONFIG_PACKAGE_luci-app-n2n=y
CONFIG_PACKAGE_n2n=y
CONFIG_PACKAGE_luci-app-onliner=y
CONFIG_PACKAGE_luci-app-openclash=y
CONFIG_PACKAGE_luci-app-qbittorrent=y
CONFIG_PACKAGE_qbittorrent=y
CONFIG_PACKAGE_luci-app-ramfree=y
CONFIG_PACKAGE_luci-app-samba4=y
CONFIG_PACKAGE_samba4-server=y
CONFIG_PACKAGE_samba4-client=y
CONFIG_PACKAGE_samba4-admin=y
CONFIG_PACKAGE_samba4-utils=y
CONFIG_SAMBA4_SERVER_WSDD2=y
CONFIG_SAMBA4_SERVER_NETBIOS=y
CONFIG_SAMBA4_SERVER_AVAHI=y
CONFIG_SAMBA4_SERVER_QUOTAS=y
CONFIG_SAMBA4_SERVER_VFS=y
CONFIG_SAMBA4_SERVER_VFSX=y
CONFIG_SAMBA4_SERVER_AD_DC=y
CONFIG_PACKAGE_luci-app-softethervpn=y
CONFIG_PACKAGE_luci-app-verysync=y
CONFIG_PACKAGE_verysync=y

# Themes
CONFIG_PACKAGE_luci-theme-argon=y
CONFIG_PACKAGE_luci-theme-edge=y
CONFIG_PACKAGE_luci-theme-design=y

# 3G/4G Support
CONFIG_PACKAGE_comgt-ncm=y
CONFIG_PACKAGE_comgt=y
CONFIG_PACKAGE_kmod-mii=y
CONFIG_PACKAGE_kmod-usb-acm=y
CONFIG_PACKAGE_kmod-usb-serial=y
CONFIG_PACKAGE_kmod-usb-serial-option=y
CONFIG_PACKAGE_kmod-usb-serial-wwan=y
CONFIG_PACKAGE_luci-proto-3g=y
CONFIG_PACKAGE_luci-proto-ncm=y
CONFIG_PACKAGE_luci-proto-qmi=y
CONFIG_PACKAGE_qmi-utils=y
CONFIG_PACKAGE_umbim=y
CONFIG_PACKAGE_uqmi=y
CONFIG_PACKAGE_usb-modeswitch=y

# SDCard Support
CONFIG_PACKAGE_kmod-sdhci=y

# Mobile Net Sharing
CONFIG_PACKAGE_libplist=y

# KVM
CONFIG_PACKAGE_kmod-kvm-amd=y
CONFIG_PACKAGE_kmod-kvm-intel=y
CONFIG_PACKAGE_kmod-kvm-x86=y

# SSL
CONFIG_OPENSSL_ENGINE_CRYPTO=y
CONFIG_OPENSSL_ENGINE_DIGEST=y
CONFIG_OPENSSL_WITH_CAMELLIA=y
CONFIG_OPENSSL_WITH_COMPRESSION=y
CONFIG_OPENSSL_WITH_DTLS=y
CONFIG_OPENSSL_WITH_EC2M=y
CONFIG_OPENSSL_WITH_ERROR_MESSAGES=y
CONFIG_OPENSSL_WITH_GOST=y
CONFIG_OPENSSL_WITH_IDEA=y
CONFIG_OPENSSL_WITH_MDC2=y
CONFIG_OPENSSL_WITH_RFC3779=y
CONFIG_OPENSSL_WITH_SEED=y
CONFIG_OPENSSL_WITH_WHIRLPOOL=y
CONFIG_OPENVPN_openssl_ENABLE_DEF_AUTH=y
CONFIG_OPENVPN_openssl_ENABLE_FRAGMENT=y
CONFIG_OPENVPN_openssl_ENABLE_LZ4=y
CONFIG_OPENVPN_openssl_ENABLE_LZO=y
CONFIG_OPENVPN_openssl_ENABLE_MULTIHOME=y
CONFIG_OPENVPN_openssl_ENABLE_PF=y
CONFIG_OPENVPN_openssl_ENABLE_PORT_SHARE=y
CONFIG_OPENVPN_openssl_ENABLE_SERVER=y
CONFIG_OPENVPN_openssl_ENABLE_SMALL=y

# Software
CONFIG_PACKAGE_automount=y
CONFIG_PACKAGE_bsdtar=y
CONFIG_PACKAGE_ddns-scripts_cloudflare.com-v4=y
CONFIG_PACKAGE_ddns-scripts_freedns_42_pl=y
CONFIG_PACKAGE_ddns-scripts_godaddy.com-v1=y
CONFIG_PACKAGE_ddns-scripts_no-ip_com=y
CONFIG_PACKAGE_ddns-scripts_nsupdate=y
CONFIG_PACKAGE_ddns-scripts_route53-v1=y
CONFIG_PACKAGE_diffutils=y
CONFIG_PACKAGE_e2fsprogs=y
CONFIG_PACKAGE_f2fs-tools=y
CONFIG_PACKAGE_f2fsck=y
CONFIG_PACKAGE_fdisk=y
CONFIG_PACKAGE_gpiod-tools=y
CONFIG_PACKAGE_gzip=y
CONFIG_PACKAGE_hostapd-common=y
CONFIG_PACKAGE_htop=y
CONFIG_PACKAGE_iperf3=y
CONFIG_PACKAGE_lsblk=y
CONFIG_PACKAGE_lscpu=y
CONFIG_PACKAGE_nano-plus=y
CONFIG_PACKAGE_openssh-sftp-client=y
CONFIG_PACKAGE_openssh-sftp-server=y
CONFIG_PACKAGE_resize2fs=y
CONFIG_PACKAGE_snmpd=y
CONFIG_PACKAGE_tmux=y
CONFIG_PACKAGE_tree=y
CONFIG_PACKAGE_unzip=y
CONFIG_PACKAGE_usbutils=y
CONFIG_PACKAGE_whereis=y
CONFIG_PACKAGE_wireless-tools=y
CONFIG_PACKAGE_wpad-openssl=y
CONFIG_PACKAGE_curl=y

# Ipv6 Support
CONFIG_PACKAGE_6in4=y
CONFIG_PACKAGE_ipv6helper=y
CONFIG_PACKAGE_ip6tables=y
CONFIG_PACKAGE_ip6tables-extra=y
CONFIG_PACKAGE_ip6tables-mod-nat=y
# GDQ router plugins / additions
CONFIG_PACKAGE_luci-app-advancedplus=y
CONFIG_PACKAGE_luci-app-parentcontrol=y
CONFIG_PACKAGE_luci-app-lucky=y
CONFIG_PACKAGE_lucky=y
CONFIG_PACKAGE_luci-app-ddns-go=y
CONFIG_PACKAGE_ddns-go=y
CONFIG_PACKAGE_luci-app-ddnsto=y
CONFIG_PACKAGE_ddnsto=y
CONFIG_PACKAGE_luci-app-cloudflarespeedtest=y
CONFIG_PACKAGE_cdnspeedtest=y
CONFIG_PACKAGE_luci-app-control-timewol=y
CONFIG_PACKAGE_luci-app-control-webrestriction=y
CONFIG_PACKAGE_luci-app-control-weburl=y
CONFIG_PACKAGE_luci-app-taskplan=y
CONFIG_PACKAGE_luci-app-eqosplus=y
CONFIG_PACKAGE_luci-app-ipsec-server=y
CONFIG_PACKAGE_luci-app-mentohust=y
CONFIG_PACKAGE_mentohust=y
CONFIG_PACKAGE_luci-app-ocserv=y
CONFIG_PACKAGE_ocserv=y
CONFIG_PACKAGE_luci-app-openvpn=y
CONFIG_PACKAGE_openvpn-openssl=y
CONFIG_PACKAGE_luci-app-tencentddns=y
CONFIG_PACKAGE_luci-app-timecontrol=y
CONFIG_PACKAGE_luci-app-tinyproxy=y
CONFIG_PACKAGE_tinyproxy=y
CONFIG_PACKAGE_luci-app-aliddns=y
CONFIG_PACKAGE_luci-app-aliyundrive-fuse=y
CONFIG_PACKAGE_aliyundrive-fuse=y
CONFIG_PACKAGE_luci-app-aliyundrive-webdav=y
CONFIG_PACKAGE_aliyundrive-webdav=y
CONFIG_PACKAGE_adguardhome=y
CONFIG_PACKAGE_alist=y
CONFIG_PACKAGE_luci-app-ksmbd=y
CONFIG_PACKAGE_ksmbd-server=y

# Corrected available packages
CONFIG_PACKAGE_luci-theme-atmaterial_new=y
CONFIG_PACKAGE_luci-theme-ifit=y
CONFIG_PACKAGE_luci-proto-wireguard=y
CONFIG_PACKAGE_kmod-wireguard=y
CONFIG_PACKAGE_wireguard-tools=y
CONFIG_PACKAGE_wget-ssl=y
CONFIG_PACKAGE_bash=y
CONFIG_PACKAGE_dnsmasq-full=y
CONFIG_PACKAGE_ip-full=y
CONFIG_PACKAGE_ipset=y

# IPv6 support (explicit)
CONFIG_PACKAGE_kmod-ip6tables=y
CONFIG_PACKAGE_kmod-ipt-nat6=y
CONFIG_PACKAGE_odhcp6c=y
CONFIG_PACKAGE_odhcpd-ipv6only=y
CONFIG_PACKAGE_luci-proto-ipv6=y
CONFIG_PACKAGE_luci-proto-ppp=y

# Proxy plugin options (current feed schema)
CONFIG_PACKAGE_luci-app-passwall_Nftables_Transparent_Proxy=y
CONFIG_PACKAGE_luci-app-passwall_INCLUDE_Geoview=y
CONFIG_PACKAGE_luci-app-passwall_INCLUDE_Hysteria=y
CONFIG_PACKAGE_luci-app-passwall_INCLUDE_NaiveProxy=y
CONFIG_PACKAGE_luci-app-passwall_INCLUDE_Shadowsocks_Rust_Client=y
CONFIG_PACKAGE_luci-app-passwall_INCLUDE_Shadowsocks_Rust_Server=y
CONFIG_PACKAGE_luci-app-passwall_INCLUDE_ShadowsocksR_Libev_Client=y
CONFIG_PACKAGE_luci-app-passwall_INCLUDE_ShadowsocksR_Libev_Server=y
CONFIG_PACKAGE_luci-app-passwall_INCLUDE_Shadow_TLS=y
CONFIG_PACKAGE_luci-app-passwall_INCLUDE_Simple_Obfs=y
CONFIG_PACKAGE_luci-app-passwall_INCLUDE_SingBox=y
CONFIG_PACKAGE_luci-app-passwall_INCLUDE_V2ray_Geodata=y
CONFIG_PACKAGE_luci-app-passwall_INCLUDE_V2ray_Plugin=y
CONFIG_PACKAGE_luci-app-passwall_INCLUDE_Xray=y
CONFIG_PACKAGE_luci-app-passwall_INCLUDE_Xray_Plugin=y
CONFIG_PACKAGE_luci-app-ssr-plus_Nftables_Transparent_Proxy=y
CONFIG_PACKAGE_luci-app-ssr-plus_INCLUDE_ChinaDNS_NG=y
CONFIG_PACKAGE_luci-app-ssr-plus_INCLUDE_MosDNS=y
CONFIG_PACKAGE_luci-app-ssr-plus_INCLUDE_Kcptun=y
CONFIG_PACKAGE_luci-app-ssr-plus_INCLUDE_NaiveProxy=y
CONFIG_PACKAGE_luci-app-ssr-plus_INCLUDE_Shadowsocks_Rust_Client=y
CONFIG_PACKAGE_luci-app-ssr-plus_INCLUDE_Shadowsocks_Rust_Server=y
CONFIG_PACKAGE_luci-app-ssr-plus_INCLUDE_Shadowsocks_Simple_Obfs=y
CONFIG_PACKAGE_luci-app-ssr-plus_INCLUDE_Shadowsocks_V2ray_Plugin=y
CONFIG_PACKAGE_luci-app-ssr-plus_INCLUDE_ShadowsocksR_Libev_Client=y
CONFIG_PACKAGE_luci-app-ssr-plus_INCLUDE_ShadowsocksR_Libev_Server=y
CONFIG_PACKAGE_luci-app-ssr-plus_INCLUDE_Shadow_TLS=y
CONFIG_PACKAGE_luci-app-ssr-plus_INCLUDE_Xray=y
CONFIG_PACKAGE_luci-app-turboacc_INCLUDE_OFFLOADING=y
CONFIG_PACKAGE_luci-app-turboacc_INCLUDE_BBR_CCA=y

# Keep non-Rust heavy / unneeded upstream default-y options disabled.
# Rust (Shadowsocks-rust, ShadowTLS) stays enabled via passwall/ssr-plus.
# CONFIG_PACKAGE_luci-app-passwall_INCLUDE_Haproxy is not set
# CONFIG_PACKAGE_luci-app-passwall_INCLUDE_SmartDNS is not set
# CONFIG_PACKAGE_luci-app-ssr-plus_INCLUDE_Http_Proxy is not set
# CONFIG_PACKAGE_luci-app-ssr-plus_INCLUDE_GeoData is not set
# CONFIG_PACKAGE_luci-app-ssr-plus_INCLUDE_Mihomo is not set

# Rust host toolchain acceleration: reuse compatible host LLVM 21,
# and fall back to Rust's prebuilt CI LLVM before building LLVM from source.
CONFIG_RUST_USE_HOST_LLVM=y
CONFIG_RUST_DOWNLOAD_CI_LLVM=y
```
