#!/usr/bin/env bash
# Installs the out-of-tree WireGuard module on NVIDIA Tegra kernel 4.9.337-tegra,
# asks for /etc/wireguard/wg0.conf in nano, then enables wg0 at boot.

set -Eeuo pipefail

readonly EXPECTED_KERNEL="4.9.337-tegra"
readonly KERNEL="$(uname -r)"
readonly KERNEL_BUILD_DIR="/lib/modules/${KERNEL}/build"
readonly SOURCE_DIR="/usr/src/wireguard-linux-compat"
readonly WIREGUARD_REPO="https://git.zx2c4.com/wireguard-linux-compat"
readonly WG_DIR="/etc/wireguard"
readonly WG_CONF="${WG_DIR}/wg0.conf"

if [[ "${EUID}" -ne 0 ]]; then
    echo "Run this script as root: sudo bash $0"
    exit 1
fi

if [[ "${KERNEL}" != "${EXPECTED_KERNEL}" ]]; then
    echo "This script is intended for ${EXPECTED_KERNEL}; the running kernel is ${KERNEL}."
    echo "Use a script matching the running kernel and its headers."
    exit 1
fi

if [[ ! -d "${KERNEL_BUILD_DIR}" ]]; then
    echo "Kernel build directory not found: ${KERNEL_BUILD_DIR}"
    echo "Install the kernel headers for ${KERNEL} first, then run this script again."
    exit 1
fi

export DEBIAN_FRONTEND=noninteractive

echo "[1/6] Updating package index and installing build dependencies..."
apt-get update
apt-get install -y build-essential git libelf-dev nano pkg-config wireguard-tools

echo "[2/6] Downloading WireGuard compatibility source..."
if [[ -d "${SOURCE_DIR}/.git" ]]; then
    git -C "${SOURCE_DIR}" fetch --tags --prune
    git -C "${SOURCE_DIR}" pull --ff-only
elif [[ -e "${SOURCE_DIR}" ]]; then
    echo "${SOURCE_DIR} exists but is not a Git checkout. Move it away and run the script again."
    exit 1
else
    git clone "${WIREGUARD_REPO}" "${SOURCE_DIR}"
fi

echo "[3/6] Building the WireGuard kernel module for ${KERNEL}..."
make -C "${KERNEL_BUILD_DIR}" M="${SOURCE_DIR}/src" modules

echo "[4/6] Installing and loading the kernel module..."
make -C "${KERNEL_BUILD_DIR}" M="${SOURCE_DIR}/src" modules_install
depmod -a
modprobe wireguard

echo "[5/6] Enter your WireGuard client configuration."
install -d -m 700 "${WG_DIR}"
touch "${WG_CONF}"
chmod 600 "${WG_CONF}"
echo "In nano: paste the complete config, press Ctrl+O, Enter to save, then Ctrl+X to continue."
nano -w "${WG_CONF}"

chmod 600 "${WG_CONF}"
if [[ ! -s "${WG_CONF}" ]]; then
    echo "${WG_CONF} is empty. WireGuard was not enabled. Run the script again after adding the config."
    exit 1
fi

echo "[6/6] Starting wg0 and enabling it at boot..."
if ip link show wg0 >/dev/null 2>&1; then
    echo "Interface wg0 is already up; leaving the existing connection untouched."
else
    wg-quick up wg0
fi
systemctl enable wg-quick@wg0.service

echo
echo "WireGuard is configured. wg0 will start automatically after reboot."
wg show wg0 || true
