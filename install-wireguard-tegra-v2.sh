#!/usr/bin/env bash
# WireGuard for NVIDIA Jetson / Tegra running kernel 4.9.337-tegra.
# Opens /etc/wireguard/wg0.conf in nano and enables wg0 at boot.

set -Eeuo pipefail

readonly EXPECTED_KERNEL="4.9.337-tegra"
readonly KERNEL="$(uname -r)"
readonly KERNEL_BUILD_DIR="/lib/modules/${KERNEL}/build"
readonly SOURCE_DIR="/usr/src/wireguard-linux-compat"
readonly WIREGUARD_REPO="https://git.zx2c4.com/wireguard-linux-compat"
readonly WG_DIR="/etc/wireguard"
readonly WG_CONF="${WG_DIR}/wg0.conf"

if [[ "${EUID}" -ne 0 ]]; then
    echo "Run this script with: sudo bash $0"
    exit 1
fi

if [[ "${KERNEL}" != "${EXPECTED_KERNEL}" ]]; then
    echo "This script requires ${EXPECTED_KERNEL}; current kernel: ${KERNEL}."
    exit 1
fi

if [[ ! -d "${KERNEL_BUILD_DIR}" ]]; then
    echo "Kernel headers/build directory not found: ${KERNEL_BUILD_DIR}"
    echo "Install the matching Jetson kernel headers, then run this script again."
    exit 1
fi

export DEBIAN_FRONTEND=noninteractive

echo "[1/6] Updating APT and installing dependencies..."
# --no-install-recommends is essential on Jetson: it prevents APT from pulling
# an unrelated Linux kernel package (for example, a Raspberry Pi kernel).
apt-get update
apt-get install -y --no-install-recommends \
    build-essential \
    curl \
    git \
    iproute2 \
    libelf-dev \
    nano \
    pkg-config \
    wireguard-tools

echo "[2/6] Getting WireGuard compatibility source..."
if [[ -d "${SOURCE_DIR}/.git" ]]; then
    git -C "${SOURCE_DIR}" fetch --tags --prune
    git -C "${SOURCE_DIR}" pull --ff-only
elif [[ -e "${SOURCE_DIR}" ]]; then
    echo "${SOURCE_DIR} exists but is not a Git checkout. Move it and run the script again."
    exit 1
else
    git clone "${WIREGUARD_REPO}" "${SOURCE_DIR}"
fi

echo "[3/6] Building WireGuard for ${KERNEL}..."
make -C "${KERNEL_BUILD_DIR}" M="${SOURCE_DIR}/src" modules

echo "[4/6] Installing and loading the module..."
make -C "${KERNEL_BUILD_DIR}" M="${SOURCE_DIR}/src" modules_install
depmod -a
modprobe wireguard

echo "[5/6] Enter the WireGuard configuration."
install -d -m 700 "${WG_DIR}"
touch "${WG_CONF}"
chmod 600 "${WG_CONF}"
echo "In nano: paste the configuration, press Ctrl+O, Enter, then Ctrl+X."
nano -w "${WG_CONF}" </dev/tty >/dev/tty 2>&1

chmod 600 "${WG_CONF}"
if [[ ! -s "${WG_CONF}" ]]; then
    echo "${WG_CONF} is empty. wg0 was not enabled."
    exit 1
fi

echo "[6/6] Starting wg0 and enabling autostart..."
if ip link show wg0 >/dev/null 2>&1; then
    echo "wg0 is already active; keeping the current connection."
else
    wg-quick up wg0
fi
systemctl enable wg-quick@wg0.service

echo
echo "Done. WireGuard will start automatically after reboot."
wg show wg0 || true
