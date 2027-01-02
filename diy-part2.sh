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

# APK metadata does not accept nginx's combined ">=1.5-1<2" dependency that
# the current packages feed generates from EXTRA_DEPENDS. Drop the second
# constraint so custom profiles selecting nginx can still package/install.
if [ -f feeds/packages/net/nginx/Makefile ]; then
	sed -i 's/ (>=1.5-1) (<2)/ (>=1.5-1)/g' feeds/packages/net/nginx/Makefile
fi

# Remove unselected feed packages whose upstream Makefiles reference missing
# packages or create Kconfig cycles. These are not part of the GDQ config.
for pkg in \
	package/feeds/smallpkg/geodata \
	package/feeds/smallpkg/luci-app-dogcom \
	package/feeds/smallpkg/luci-app-webdav \
	package/feeds/smallpkg/magpie \
	package/feeds/smallpkg/natflow \
	package/feeds/*/luci-app-msd_lite \
	package/feeds/*/luci-app-fchomo \
	package/feeds/*/luci-app-natmap \
	package/feeds/*/luci-app-ua2f \
	package/feeds/*/luci-app-torbp \
	package/feeds/packages/minieap \
	package/feeds/*/luci-app-minieap \
	package/feeds/*/clashoo \
	package/feeds/*/luci-app-clashoo \
	package/feeds/smallpkg/oaf \
	package/feeds/smallpkg/open-app-filter \
	package/feeds/smallpkg/qbittorrent \
	package/feeds/smallpkg/MentoHUST-OpenWrt-ipk \
	package/feeds/*/claude-code \
	package/feeds/*/luci-app-claude-code \
	package/feeds/*/codex \
	package/feeds/*/luci-app-codex; do
	if [ -L "$pkg" ]; then
		rm -f "$pkg"
	fi
done

# Drop the unselected smallpkg Docker/AI dashboard apps that pull
# luci-lib-taskd. Their packaging mixes +coreutils and coreutils subpackages
# and triggers upstream Kconfig select cycles; none are in the GDQ config.
for mk in feeds/smallpkg/*/Makefile; do
	[ -f "$mk" ] || continue
	if grep -q 'luci-lib-taskd' "$mk"; then
		link="package/feeds/smallpkg/$(basename "$(dirname "$mk")")"
		if [ -L "$link" ]; then
			rm -f "$link"
		fi
	fi
done

# kmod-oaf is provided by the official packages feed (open-app-filter) and
# was also duplicated by the obsolete smallpkg/oaf package. The duplicate
# definition made Kconfig emit "PACKAGE_kmod-oaf is selected by
# PACKAGE_kmod-oaf"; only the packages feed copy is kept (matching
# luci-app-oaf and its /etc/config/appfilter layout).

# qbittorrent is provided by both packages/qBittorrent and smallpkg/qbittorrent.
# The smallpkg link is removed above so there is only one Kconfig definition of
# PACKAGE_qbittorrent (the official packages feed one is kept). MentoHUST has
# the same duplicate-package situation with the core package/lean/mentohust.

# QCA NSS ECM is only used on TARGET_qualcommax and creates an
# iptables/ip6tables/strongswan Kconfig dependency cycle. Remove only the ECM
# package and keep the other QCA NSS definitions so mac80211/luci-app-eqos
# references to kmod-qca-nss-drv* still resolve without missing-dependency
# warnings.
rm -rf package/qca/qca-nss-ecm

# luci-app-ipsec-server: replace the Kconfig conditional dependency on
# strongswan-minimal with a direct dependency, breaking the
# strongswan-minimal <-> strongswan-mod-kdf recursive select cycle.
if [ -f feeds/smallpkg/luci-app-ipsec-server/Makefile ]; then
	sed -i 's#^\([[:space:]]*\)+(PACKAGE_strongswan-mod-kdf||PACKAGE_strongswan-mod-openssl||PACKAGE_strongswan-mod-wolfssl):strongswan-minimal#\1+strongswan-minimal#' feeds/smallpkg/luci-app-ipsec-server/Makefile
fi

# OpenAppFilter's out-of-tree kernel module uses timer APIs that were renamed
# in recent kernels: del_timer_sync() -> timer_delete_sync() (Linux 6.15+)
# and from_timer() -> timer_container_of() (Linux 6.16+).
if [ -f feeds/packages/net/open-app-filter/Makefile ]; then
	if ! grep -q 'timer_container_of' feeds/packages/net/open-app-filter/Makefile; then
		sed -i '/^define Build\/Compile$/,/^endef$/ s#^\t+\$(KERNEL_MAKE)#\tsed -i "s/del_timer_sync/timer_delete_sync/g; s/from_timer(/timer_container_of(/g" $(PKG_BUILD_DIR)/oaf/src/*.c\n\techo ccflags-y += -Wno-missing-prototypes -Wno-unused-variable -Wno-unused-function >> $(PKG_BUILD_DIR)/oaf/src/Makefile\n\t+$(KERNEL_MAKE)#' feeds/packages/net/open-app-filter/Makefile
	fi
fi

# Show the kernel that upstream LEDE selected for this build.
KERNEL_PATCHVER=$(sed -n 's/^KERNEL_PATCHVER:=//p' target/linux/x86/Makefile)
KERNEL_TESTING_PATCHVER=$(sed -n 's/^KERNEL_TESTING_PATCHVER:=//p' target/linux/x86/Makefile)
echo "GDQ build kernel: default=${KERNEL_PATCHVER}, testing=${KERNEL_TESTING_PATCHVER}"
