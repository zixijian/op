#!/bin/bash
#
# https://github.com/P3TERX/Actions-OpenWrt
# File name: diy-part2.sh
# Description: OpenWrt DIY script part 2 (After Update feeds)
#
# Copyright (c) 2019-2024 P3TERX <https://p3terx.com>
#
# This is free software, licensed under the MIT License.
# See /LICENSE for more information.
#

set -e

# Modify default IP (GDQ management address)
sed -i 's/192.168.1.1/192.168.5.1/g' package/base-files/files/bin/config_generate

# First boot / fresh install: root password is "root".
# /etc/shadow is in keep.d/base-files-essential, so sysupgrade preserves the
# existing password on upgrades; this hash only applies to a fresh image.
ROOT_HASH='$1$GDQroot$sOvhaNUNnIP3/e/cr.2NW/'
sed -i "s|^root::\(.*\)|root:${ROOT_HASH}:\1|" package/base-files/files/etc/shadow

# Do not let the default-settings script set/reset a password on first boot or
# upgrade; keep its replacement a no-op for the root password lines.
sed -i 's/$1$V4UetPzk$CYXluq4wUazHjmCDBCqXF.//g' package/lean/default-settings/files/zzz-default-settings

# APK + firewall4 images have no /etc/opkg or fw3 /etc/firewall.user; remove
# the now-obsolete sed commands so first boot does not log harmless errors and
# no old opkg/Tencent repository logic is carried into the image.
sed -i '/\/etc\/opkg/d; /\/etc\/firewall\.user/d' package/lean/default-settings/files/zzz-default-settings

# Use bash as the root login shell in the base rootfs (also handled after
# upgrades by files/etc/uci-defaults/96-gdq-default-shell).
sed -i 's#^root:x:0:0:root:/root:/bin/ash$#root:x:0:0:root:/root:/bin/bash#' package/base-files/files/etc/passwd

# Keep the source default theme consistent when the LuCI collection is built.
# The actual per-install default is applied by files/etc/uci-defaults/92-gdq-theme,
# which also leaves an existing (upgraded) theme choice untouched.
sed -i 's/luci-theme-bootstrap/luci-theme-argon/g' feeds/luci/collections/luci/Makefile

# Default package/release repository: Tsinghua TUNA mirror.
# Keep both the Kconfig default and the legacy fallback in sync so a fresh
# build uses TUNA even if CONFIG_VERSION_REPO is not explicitly present.
sed -i 's#http://mirrors.pku.edu.cn/immortalwrt/releases/25.12.2#https://mirrors.tuna.tsinghua.edu.cn/openwrt/releases/%V#g; s#http://mirrors.pku.edu.cn/immortalwrt/releases/24.10.7#https://mirrors.tuna.tsinghua.edu.cn/openwrt/releases/%V#g' package/base-files/image-config.in
sed -i 's|http://mirrors.pku.edu.cn/immortalwrt/releases/\$(if \$(CONFIG_USE_APK),25.12.2,24.10.7)|https://mirrors.tuna.tsinghua.edu.cn/openwrt/releases/$(VERSION_NUMBER)|' include/version.mk

# Show the kernel that upstream LEDE selected for this build.
KERNEL_PATCHVER=$(sed -n 's/^KERNEL_PATCHVER:=//p' target/linux/x86/Makefile)
KERNEL_TESTING_PATCHVER=$(sed -n 's/^KERNEL_TESTING_PATCHVER:=//p' target/linux/x86/Makefile)
echo "GDQ build kernel: default=${KERNEL_PATCHVER}, testing=${KERNEL_TESTING_PATCHVER}"
