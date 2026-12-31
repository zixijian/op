#!/bin/bash

set -euo pipefail

sudo -E timedatectl set-timezone "${TZ:-Asia/Shanghai}"

# Free runner-reserved storage before updating package indexes.
sudo rm -rf /usr/share/dotnet /usr/local/lib/android /opt/ghc /opt/hostedtoolcache/CodeQL
sudo rm -rf /usr/local/share/chromium /usr/local/share/powershell /usr/local/julia
sudo rm -rf /var/cache/apt/archives/*
sudo docker image prune --all --force >/dev/null 2>&1 || true
sudo apt-get -qq clean
sudo rm -rf /var/lib/apt/lists/*

root_free_kb="$(df -Pk / | awk 'NR == 2 { print $4 }')"
workspace_free_kb="$(df -Pk "${GITHUB_WORKSPACE:-$PWD}" | awk 'NR == 2 { print $4 }')"
if (( root_free_kb < 3072000 )); then
  echo "::error::Insufficient root filesystem space: $((root_free_kb / 1024)) MB free"
  df -hT /
  exit 1
fi
if (( workspace_free_kb < 10240000 )); then
  echo "::error::Insufficient build workspace: $((workspace_free_kb / 1024)) MB free"
  df -hT "${GITHUB_WORKSPACE:-$PWD}"
  exit 1
fi

if ! sudo -E apt-get -qq update -o Acquire::Retries=3; then
  echo "::error::APT package index update failed"
  df -hT /
  exit 1
fi

sudo -E apt-get -qq install --no-install-recommends \
  ack antlr3 asciidoc autoconf automake autopoint binutils bison build-essential \
  bzip2 ccache cmake cpio curl device-tree-compiler fastjar flex gawk gettext \
  gcc-multilib g++-multilib git gperf haveged help2man intltool libc6-dev-i386 \
  libelf-dev libfuse-dev libglib2.0-dev libgmp3-dev libltdl-dev libmpc-dev \
  libmpfr-dev libncurses5-dev libncursesw5-dev libpython3-dev libreadline-dev \
  libssl-dev libtool lrzsz mkisofs msmtp ninja-build p7zip p7zip-full patch \
  pkgconf python2.7 python3 python3-pyelftools python3-setuptools qemu-utils \
  rsync scons squashfs-tools subversion swig texinfo uglifyjs upx-ucl unzip vim \
  wget xmlto xxd zlib1g-dev

sudo -E apt-get -qq autoremove --purge
sudo -E apt-get -qq clean
sudo rm -rf /var/lib/apt/lists/*

echo "Disk usage after build environment setup:"
df -hT / "${GITHUB_WORKSPACE:-$PWD}"
