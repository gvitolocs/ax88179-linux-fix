#!/usr/bin/env bash
set -euo pipefail

# Build and install the official ASIX Linux driver (ax_usb_nic v4.1.0) via DKMS,
# applying our formally verified TX-timeout / NAPI / PAUSE flow-control patch.
#
# Usage:
#   sudo ./scripts/install-asix-dkms.sh
#   sudo ./scripts/install-asix-dkms.sh --uninstall

ASIX_REPO="https://github.com/ASIXElectronics/asix-usb-nic-linux-driver.git"
ASIX_COMMIT="42feb12"
PKG_NAME="ax-usb-nic"
PKG_VERSION="4.1.0-fix2"
SRC_DIR="/usr/src/${PKG_NAME}-${PKG_VERSION}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
PATCH_FILE="${REPO_ROOT}/patches/0001-asix-v4.1.0-fix-tx-timeout-napi-pause.patch"

if [[ "${EUID}" -ne 0 ]]; then
  echo "ERROR: run as root (sudo $0)" >&2
  exit 1
fi

if [[ "${1:-}" == "--uninstall" ]]; then
  echo "Removing ${PKG_NAME}/${PKG_VERSION} from DKMS..."
  dkms remove "${PKG_NAME}/${PKG_VERSION}" --all 2>/dev/null || true
  rm -rf "$SRC_DIR"
  rm -f /etc/modprobe.d/ax_usb_nic_blacklist.conf /etc/udev/rules.d/50-ax_usb_nic.rules
  depmod -a
  echo "Uninstalled. Re-enable mainline driver with: modprobe ax88179_178a"
  exit 0
fi

for cmd in git dkms make gcc; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "ERROR: missing required command '${cmd}'. Install build-essential, dkms, git, and linux-headers-$(uname -r)." >&2
    exit 1
  fi
done

# Install the arch headers meta package so headers follow every kernel upgrade.
# Without it, DKMS only builds for the single kernel installed at build time: on
# nespc an unattended 6.12.121 -> 6.12.122 upgrade left the new kernel with no
# ax_usb_nic module, and because the in-kernel driver is blacklisted and vendor
# mode is forced, that kernel booted with no network at all. Keep the existing
# per-kernel check below as well.
if command -v apt-get >/dev/null 2>&1; then
  echo "==> Ensuring kernel headers meta package is installed..."
  apt-get install -y "linux-headers-$(dpkg --print-architecture)" \
    || echo "WARNING: could not install the linux-headers meta package; future kernels may not auto-build ax_usb_nic" >&2
fi

if [[ ! -d "/lib/modules/$(uname -r)/build" ]]; then
  echo "ERROR: kernel headers missing at /lib/modules/$(uname -r)/build" >&2
  echo "Install with: apt-get install -y linux-headers-$(uname -r)" >&2
  exit 1
fi

if [[ ! -r "$PATCH_FILE" ]]; then
  echo "ERROR: patch file not found at ${PATCH_FILE}" >&2
  exit 1
fi

echo "==> Removing any prior ${PKG_NAME}/${PKG_VERSION} DKMS registration..."
dkms remove "${PKG_NAME}/${PKG_VERSION}" --all 2>/dev/null || true
rm -rf "$SRC_DIR"

echo "==> Cloning ASIX v4.1.0 (${ASIX_COMMIT}) into ${SRC_DIR}..."
git clone "$ASIX_REPO" "$SRC_DIR"
git -C "$SRC_DIR" checkout "$ASIX_COMMIT"

echo "==> Applying verified patch $(basename "$PATCH_FILE")..."
git -C "$SRC_DIR" apply "$PATCH_FILE"
rm -rf "${SRC_DIR}/.git"

echo "==> Writing ${SRC_DIR}/dkms.conf..."
cat > "${SRC_DIR}/dkms.conf" <<EOF
PACKAGE_NAME="${PKG_NAME}"
PACKAGE_VERSION="${PKG_VERSION}"
BUILT_MODULE_NAME[0]="ax_usb_nic"
DEST_MODULE_LOCATION[0]="/updates/dkms"
MAKE[0]="make -C \${kernel_source_dir} M=\${dkms_tree}/${PKG_NAME}/${PKG_VERSION}/build modules"
CLEAN="make -C \${kernel_source_dir} M=\${dkms_tree}/${PKG_NAME}/${PKG_VERSION}/build clean"
AUTOINSTALL="yes"
EOF

echo "==> Building and installing ax_usb_nic via DKMS..."
dkms add -m "$PKG_NAME" -v "$PKG_VERSION"
dkms build -m "$PKG_NAME" -v "$PKG_VERSION"
dkms install -m "$PKG_NAME" -v "$PKG_VERSION"

echo "==> Running dkms autoinstall for every kernel that has headers..."
for kdir in /lib/modules/*/; do
  [[ -d "${kdir}/build" ]] || continue
  kver="$(basename "$kdir")"
  echo "    - autoinstall for ${kver}"
  dkms autoinstall -m "$PKG_NAME" -v "$PKG_VERSION" -k "$kver" >/dev/null 2>&1 \
    || dkms autoinstall -m "$PKG_NAME" -v "$PKG_VERSION" >/dev/null 2>&1 \
    || echo "WARNING: dkms autoinstall failed for ${kver}" >&2
done

echo "==> Verifying ax_usb_nic is built for every installed kernel:"
missing=()
for kdir in /lib/modules/*/; do
  kver="$(basename "$kdir")"
  if find "$kdir" -name 'ax_usb_nic.ko*' -print 2>/dev/null | grep -q .; then
    echo "OK ${kver}"
  else
    echo "MISSING ${kver}"
    missing+=("$kver")
  fi
done

# Refuse to force vendor mode / blacklist the in-kernel driver while any installed
# kernel lacks ax_usb_nic: on such a kernel no driver would bind and the host would
# boot with no network at all (this is exactly what bricked nespc after the upgrade).
if (( ${#missing[@]} > 0 )); then
  echo "ERROR: ax_usb_nic is MISSING for installed kernel(s): ${missing[*]}" >&2
  echo "Not installing the blacklist or the vendor-mode udev rule (removing any" >&2
  echo "left from a previous run); the in-kernel ax88179_178a stays usable." >&2
  rm -f /etc/modprobe.d/ax_usb_nic_blacklist.conf /etc/udev/rules.d/50-ax_usb_nic.rules
  depmod -a
  exit 1
fi

echo "==> Installing clean LF ASIX blacklist, udev proprietary mode rule, and stability modprobe options..."
# Upstream ASIX v4.1.0 ships CRLF (\r\n) in ax_usb_nic_blacklist.conf and 50-ax_usb_nic.rules,
# which silently breaks modprobe blacklisting on Linux (parses "ax88179_178a\r").
cat > /etc/modprobe.d/ax_usb_nic_blacklist.conf <<'EOF'
blacklist ax88179_178a
install ax88179_178a /bin/false
EOF
chmod 0644 /etc/modprobe.d/ax_usb_nic_blacklist.conf
tr -d '\r' < "${SRC_DIR}/50-ax_usb_nic.rules" > /etc/udev/rules.d/50-ax_usb_nic.rules
chmod 0644 /etc/udev/rules.d/50-ax_usb_nic.rules
install -m 0644 "${REPO_ROOT}/modprobe/ax88179-stability.conf" /etc/modprobe.d/ax88179-stability.conf
depmod -a

echo "==> Done! Update initramfs if needed and switch driver cleanly (or reboot):"
echo "    sudo update-initramfs -u"
echo "    sudo modprobe -r ax88179_178a && sudo modprobe ax_usb_nic"
