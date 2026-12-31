#!/bin/bash
#
# https://github.com/P3TERX/Actions-OpenWrt
# File name: diy-part1.sh
# Description: OpenWrt DIY script part 1 (Before Update feeds)
#
# Copyright (c) 2019-2024 P3TERX <https://p3terx.com>
#
# This is free software, licensed under the MIT License.
# See /LICENSE for more information.
#

set -e

# The upstream LEDE feeds.conf.default already contains helloworld, packages,
# luci, routing, telephony and video. Keep those, then add the GDQ plugin
# feeds in a stable order. The first feed that provides a package wins, so
# append third-party feeds after the official ones to avoid replacing core
# packages such as base-files, firewall, dnsmasq and ffmpeg.
#
# - small      : passwall/passwall2/ssr-plus/openclash/mosdns and proxy cores
# - kenzo      : DDNS-GO, Lucky, DDNSTO, AliyunDrive, dockerman, themes, etc.
# - smallpkg   : GDQ extras not present in the two feeds above
#                (TurboACC, taskplan, eqosplus, ipsec-server, control-*, ...)
# Feed scan depth in LEDE is 5, so nested packages in smallpkg are indexed.
cat >> feeds.conf.default <<'EOF'
src-git kenzo https://github.com/kenzok8/openwrt-packages
src-git small https://github.com/kenzok8/small
src-git smallpkg https://github.com/kenzok8/small-package
EOF

# Two GDQ desktop apps are single-package repositories rather than feeds.
# Clone them directly into package/ so the normal package scanner picks them up.
for repo in luci-app-advancedplus luci-app-parentcontrol; do
	dest="package/$repo"
	if [ ! -d "$dest" ]; then
		git clone --depth 1 "https://github.com/sirpdboy/$repo.git" "$dest"
	fi
done
