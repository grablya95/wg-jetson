#!/usr/bin/env bash
# WireGuard for NVIDIA Jetson / Tegra running kernel 4.9.337-tegra.
# Builds the compatible kernel module and wireguard-tools from source.
# Opens /etc/wireguard/wg0.conf in nano and enables wg0 at boot.

set -Eeuo pipefail

readonly EXPECTED_KERNEL="4.9.337-tegra"
readonly KERNEL="$(uname -r)"
readonly DEB_ARCH="$(dpkg --print-architecture)"
readonly KERNEL_BUILD_DIR="/lib/modules/${KERNEL}/build"

readonly MODULE_SOURCE_DIR="/usr/src/wireguard-linux-compat"
readonly MODULE_REPO="https://git.zx2c4.com/wireguard-linux-compat"

readonly WG_TOOLS_VERSION="1.0.20260223"
readonly WG_TOOLS_REPO="https://git.zx2c4.com/wireguard-tools"

readonly WG_DIR="/etc/wireguard"
readonly WG_CONF="${WG_DIR}/wg0.conf"

readonly DNS_WAIT_HELPER="/usr/local/sbin/wg-wait-endpoint-dns"
readonly WG_DROPIN_DIR="/etc/systemd/system/wg-quick@wg0.service.d"
readonly WG_DROPIN="${WG_DROPIN_DIR}/10-dns-wait.conf"

if [[ "${EUID}" -ne 0 ]]; then
    echo "Run this script with: sudo bash $0"
    exit 1
fi

if [[ "${KERNEL}" != "${EXPECTED_KERNEL}" ]]; then
    echo "This script requires ${EXPECTED_KERNEL}; current kernel: ${KERNEL}."
    exit 1
fi

if [[ "${DEB_ARCH}" != "arm64" ]]; then
    echo "This script requires arm64; current architecture: ${DEB_ARCH}."
    exit 1
fi

if [[ ! -d "${KERNEL_BUILD_DIR}" ]]; then
    echo "Kernel headers/build directory not found: ${KERNEL_BUILD_DIR}"
    echo "Install the matching Jetson kernel headers, then run this script again."
    exit 1
fi

export DEBIAN_FRONTEND=noninteractive

echo "[1/7] Updating APT and installing build/runtime dependencies..."
apt-get update
apt-get install -y --no-install-recommends \
    build-essential \
    curl \
    dpkg-dev \
    git \
    iproute2 \
    iptables \
    nano \
    pkg-config \
    resolvconf

# Ubuntu Bionic Jetson images can have libelf1 0.170-0.4ubuntu0.1 installed
# while their configured APT index offers only libelf-dev 0.170-0.4.
# Those exact-version dependencies conflict. Install the matching official
# Ubuntu Ports package in that specific case; otherwise use the normal APT path.
if ! apt-get install -y --no-install-recommends libelf-dev; then
    readonly LIBELF1_VERSION="$(dpkg-query -W -f='${Version}' libelf1 2>/dev/null || true)"

    if [[ "${DEB_ARCH}" == "arm64" && "${LIBELF1_VERSION}" == "0.170-0.4ubuntu0.1" ]]; then
        readonly LIBELF_DEV_DEB="/tmp/libelf-dev_${LIBELF1_VERSION}_${DEB_ARCH}.deb"
        readonly LIBELF_DEV_URL="https://old-releases.ports.ubuntu.com/pool/main/e/elfutils/libelf-dev_${LIBELF1_VERSION}_${DEB_ARCH}.deb"

        echo "Installing libelf-dev matching installed libelf1 ${LIBELF1_VERSION}..."
        curl --fail --location --retry 3 \
            --output "${LIBELF_DEV_DEB}" \
            "${LIBELF_DEV_URL}"
        apt-get install -y "${LIBELF_DEV_DEB}"
    else
        echo "Could not install libelf-dev; installed libelf1 version: ${LIBELF1_VERSION:-not installed}." >&2
        exit 1
    fi
fi

echo "[2/7] Getting WireGuard compatibility source..."
if [[ -d "${MODULE_SOURCE_DIR}/.git" ]]; then
    git -C "${MODULE_SOURCE_DIR}" fetch --tags --prune
    git -C "${MODULE_SOURCE_DIR}" pull --ff-only
elif [[ -e "${MODULE_SOURCE_DIR}" ]]; then
    echo "${MODULE_SOURCE_DIR} exists but is not a Git checkout."
    echo "Move it and run the script again."
    exit 1
else
    git clone "${MODULE_REPO}" "${MODULE_SOURCE_DIR}"
fi

echo "[3/7] Building WireGuard kernel module for ${KERNEL}..."
make -C "${KERNEL_BUILD_DIR}" M="${MODULE_SOURCE_DIR}/src" modules

echo "[4/7] Installing and loading the kernel module..."
make -C "${KERNEL_BUILD_DIR}" M="${MODULE_SOURCE_DIR}/src" modules_install
depmod -a
modprobe wireguard

echo "[5/7] Building and installing wireguard-tools ${WG_TOOLS_VERSION}..."
readonly TOOLS_BUILD_DIR="$(mktemp -d /tmp/wg-tools.XXXXXX)"
readonly TOOLS_SOURCE_DIR="${TOOLS_BUILD_DIR}/source"
readonly TOOLS_PACKAGE_ROOT="${TOOLS_BUILD_DIR}/pkg"
readonly TOOLS_PACKAGE_VERSION="${WG_TOOLS_VERSION}-1~jetson1"
readonly TOOLS_DEB="${TOOLS_BUILD_DIR}/wireguard-tools_${TOOLS_PACKAGE_VERSION}_${DEB_ARCH}.deb"

git clone --depth 1 --branch "v${WG_TOOLS_VERSION}" \
    "${WG_TOOLS_REPO}" "${TOOLS_SOURCE_DIR}"

make -C "${TOOLS_SOURCE_DIR}/src"

make -C "${TOOLS_SOURCE_DIR}/src" install \
    DESTDIR="${TOOLS_PACKAGE_ROOT}" \
    PREFIX=/usr \
    SYSTEMDUNITDIR=/lib/systemd/system \
    WITH_WGQUICK=yes \
    WITH_SYSTEMDUNITS=yes \
    WITH_BASHCOMPLETION=yes

install -d "${TOOLS_PACKAGE_ROOT}/DEBIAN"

cat > "${TOOLS_PACKAGE_ROOT}/DEBIAN/control" <<EOF
Package: wireguard-tools
Version: ${TOOLS_PACKAGE_VERSION}
Section: net
Priority: optional
Architecture: ${DEB_ARCH}
Maintainer: wg-jetson <noreply@example.invalid>
Depends: libc6 (>= 2.17), bash, iproute2, iptables, resolvconf
Description: WireGuard userspace tools
 This package provides the wg and wg-quick tools.
EOF

dpkg-deb --build "${TOOLS_PACKAGE_ROOT}" "${TOOLS_DEB}"
dpkg -i "${TOOLS_DEB}"
systemctl daemon-reload
wg --version

echo "[6/7] Enter the WireGuard configuration..."
install -d -m 700 "${WG_DIR}"
touch "${WG_CONF}"
chmod 600 "${WG_CONF}"

echo "In nano: paste the configuration, press Ctrl+O, Enter, then Ctrl+X."
nano -w "${WG_CONF}" </dev/tty >/dev/tty 2>&1

chmod 600 "${WG_CONF}"
chown root:root "${WG_CONF}"

if [[ ! -s "${WG_CONF}" ]]; then
    echo "${WG_CONF} is empty. wg0 was not enabled."
    exit 1
fi

echo "[7/7] Installing DNS readiness check and enabling wg0..."
cat > "${DNS_WAIT_HELPER}" <<'DNS_HELPER'
#!/usr/bin/env bash
set -Eeuo pipefail

config="${1:?Usage: wg-wait-endpoint-dns /path/to/wg.conf}"

if [[ ! -r "${config}" ]]; then
    echo "WireGuard config not readable: ${config}" >&2
    exit 1
fi

declare -a hosts=()

while IFS= read -r line; do
    line="${line%%#*}"

    if [[ "${line}" =~ ^[[:space:]]*Endpoint[[:space:]]*=[[:space:]]*(.*)$ ]]; then
        endpoint="${BASH_REMATCH[1]}"
        endpoint="${endpoint//[[:space:]]/}"

        if [[ "${endpoint}" == \[*\]:* ]]; then
            host="${endpoint#\[}"
            host="${host%%\]*}"
        else
            host="${endpoint%:*}"
        fi

        if [[ -n "${host}" ]]; then
            hosts+=("${host}")
        fi
    fi
done < "${config}"

if (("${#hosts[@]}" == 0)); then
    exit 0
fi

while true; do
    all_resolved=1

    for host in "${hosts[@]}"; do
        if ! getent ahosts "${host}" >/dev/null 2>&1; then
            all_resolved=0
            break
        fi
    done

    if ((all_resolved == 1)); then
        exit 0
    fi

    sleep 2
done
DNS_HELPER

chmod 0755 "${DNS_WAIT_HELPER}"
chown root:root "${DNS_WAIT_HELPER}"

install -d -m 0755 "${WG_DROPIN_DIR}"
cat > "${WG_DROPIN}" <<EOF
[Service]
ExecStartPre=${DNS_WAIT_HELPER} ${WG_CONF}
EOF
chmod 0644 "${WG_DROPIN}"
chown root:root "${WG_DROPIN}"

systemctl daemon-reload
systemctl enable wg-quick@wg0.service

if ip link show wg0 >/dev/null 2>&1; then
    echo "wg0 already exists; leaving the current interface untouched."
    echo "Autostart is enabled for the next boot."
else
    systemctl reset-failed wg-quick@wg0.service || true
    systemctl start wg-quick@wg0.service
fi

echo
echo "Done. WireGuard tools:"
wg --version
echo
echo "Service status:"
systemctl status wg-quick@wg0.service --no-pager -l

wg show wg0 || true

